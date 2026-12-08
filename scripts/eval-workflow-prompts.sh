#!/usr/bin/env bash
set -euo pipefail

# AIDDワークフロー内の自然言語プロンプト（.claude/workflows/*.js）を、fixture SPEC.md →
# 実エージェント実行 → 期待status判定のassertで回帰テストするharness(issue #391)。
# 設計: docs/superpowers/specs/2026-07-15-workflow-prompt-eval-design.md
#
# 使い方: scripts/eval-workflow-prompts.sh <fixtureセット名>（例: db-impl）
#
# fixtureセットは scripts/eval-fixtures/<name>/ に以下の形式で置く:
#   manifest.json         { agentType, promptModule, promptFn, model, jsonSchema }
#   case-*/spec.md        fixtureのSPEC.md本文
#   case-*/expected.json  { "status": "pass"|"fail"|"blocked" }
#
# 各fixtureは本体リポジトリを汚さないよう、一時ディレクトリへのlocal clone上で実行する
# （fixtureによっては実際にsupabase/migrations/へファイルを書こうとするため）。
#
# 実行が最後まで完了すると(pass/fail問わず)、$REPO_DIR/docs/agents/eval-runs.jsonl に
# 実行痕跡(日時・fixtureセット名・合否件数)を1行追記する(issue #496)。呼び忘れ検知が
# 効かなかったこと自体への対策のため、eval scriptが自分で書く(呼び出し側の自己申告に
# 依存しない)。
#
# サーキットブレーカー・hooks非継承・セッション非永続化は、verify-claims.shが2026-07-14に
# 経験したStop hook再帰暴走と同型の事故を未然に防ぐため、初回コミットから組み込んでいる。
#
# テスト容易性のため、以下を環境変数で上書き可能にしている（テストはscripts/eval-workflow-prompts.test.sh参照）:
#   EVAL_WORKFLOW_PROMPTS_REPO_DIR      - cloneの複製元リポジトリ（省略時はこのスクリプトの親）
#   EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR  - fixtureセットの置き場所（省略時は $REPO_DIR/scripts/eval-fixtures）
#   EVAL_WORKFLOW_PROMPTS_LOCK_DIR      - サーキットブレーカー用ロック置き場
#   EVAL_WORKFLOW_PROMPTS_MAX_CONCURRENT - 同時実行を許すeval呼び出し数の上限（省略時は2）
#   EVAL_WORKFLOW_PROMPTS_TIMEOUT_SECONDS - 1fixtureあたりのタイムアウト秒数（省略時は420。実装作業を伴うため
#                                         verify-claims.shより長め。特に「本当に要否判断不能」なfixture
#                                         （例: case-4-genuinely-ambiguous）はdocs/agents/decisions.md・
#                                         domain.md・既存migration一覧を読み込んで判断するため300秒では
#                                         実測でタイムアウトすることがあった。issue #401）
#   EVAL_WORKFLOW_PROMPTS_AGENT_CMD     - 実際の`claude -p`呼び出しの代わりに使うコマンド
#   EVAL_WORKFLOW_PROMPTS_MODEL     - manifest のモデルを上書きする（同じ fixture を別モデルで測る）
#   EVAL_WORKFLOW_PROMPTS_DEBUG_DIR     - 指定すると各caseの生出力を<case名>.raw.txtとして保存
#                                         する（status不一致の原因調査用。issue #401）
#   EVAL_RUNS                       - 同じ fixture セットを何 run 回すか（省略時は 1。issue #907）。
#     2 以上にすると run ごとの合格数と**ノイズ幅**（run 間の最大 − 最小）が記録に残る。
#     改善を採用する前に、その幅より大きい改善かを見るための口（docs/agents/observability-internals.md）

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${EVAL_WORKFLOW_PROMPTS_REPO_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FIXTURES_ROOT="${EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR:-$REPO_DIR/scripts/eval-fixtures}"
LOCK_DIR="${EVAL_WORKFLOW_PROMPTS_LOCK_DIR:-$REPO_DIR/.claude/.eval-lock}"
MAX_CONCURRENT="${EVAL_WORKFLOW_PROMPTS_MAX_CONCURRENT:-2}"
TIMEOUT_SECONDS="${EVAL_WORKFLOW_PROMPTS_TIMEOUT_SECONDS:-420}"

FIXTURE_SET="${1:-}"
if [ -z "$FIXTURE_SET" ]; then
  echo "usage: $0 <fixture-set-name>" >&2
  exit 1
fi

FIXTURE_SET_DIR="$FIXTURES_ROOT/$FIXTURE_SET"
MANIFEST_FILE="$FIXTURE_SET_DIR/manifest.json"
if [ ! -f "$MANIFEST_FILE" ]; then
  echo "eval-workflow-prompts: manifest not found: $MANIFEST_FILE" >&2
  exit 1
fi

AGENT_TYPE="$(jq -r '.agentType' "$MANIFEST_FILE")"
PROMPT_MODULE="$(jq -r '.promptModule' "$MANIFEST_FILE")"
PROMPT_FN="$(jq -r '.promptFn' "$MANIFEST_FILE")"
# モデルは manifest の値が既定。**実行時に差し替えられる**（2026-09-10）——
# 「指示が悪いのか、モデルの容量が足りないのか」を分けて測るための口。
# 差し替えた回は記録の `model` も変わるので、条件が違う回として扱われ混ざらない。
MODEL="${EVAL_WORKFLOW_PROMPTS_MODEL:-$(jq -r '.model' "$MANIFEST_FILE")}"
JSON_SCHEMA="$(jq -c '.jsonSchema' "$MANIFEST_FILE")"
# 何 run 回すか（issue #907、2026-10-24）。run 間のばらつきを測るための口で、既定は 1（今までどおり）
RUNS="${EVAL_RUNS:-1}"
if ! [[ "$RUNS" =~ ^[1-9][0-9]*$ ]]; then
  echo "eval-workflow-prompts: EVAL_RUNS は 1 以上の整数で指定してください（いまは '${RUNS}'）" >&2
  exit 1
fi

mkdir -p "$LOCK_DIR"

# --- サーキットブレーカー: 同時実行中のeval呼び出し数が上限を超えたら中断する ---
# 死んだプロセスのロックエントリ(前回異常終了で残った分)を先に掃除する(verify-claims.shと同じパターン)。
for entry in "$LOCK_DIR"/*; do
  [ -e "$entry" ] || continue
  entry_pid="$(basename "$entry")"
  if ! kill -0 "$entry_pid" 2>/dev/null; then
    rmdir "$entry" 2>/dev/null || true
  fi
done
CURRENT_CONCURRENT="$(find "$LOCK_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
if [ "$CURRENT_CONCURRENT" -ge "$MAX_CONCURRENT" ]; then
  echo "eval-workflow-prompts: 同時実行数が上限(${MAX_CONCURRENT})に達しているため中断しました（サーキットブレーカー）。しばらく待って再実行してください。" >&2
  exit 1
fi
LOCK_ENTRY="$LOCK_DIR/$$"
mkdir "$LOCK_ENTRY" 2>/dev/null || true
trap 'rmdir "$LOCK_ENTRY" 2>/dev/null || true' EXIT

run_agent() {
  local prompt="$1"
  if [ -n "${EVAL_WORKFLOW_PROMPTS_AGENT_CMD:-}" ]; then
    printf '%s' "$prompt" | eval "$EVAL_WORKFLOW_PROMPTS_AGENT_CMD"
    return $?
  fi
  # --setting-sources ""はhook再帰防止(verify-claims.shが2026-07-14に経験した再帰暴走と同型の
  # 事故を防ぐ)に必要だが、これを付けると.claude/agents/*.mdのファイル探索によるカスタムagent型
  # 解決も同時に無効化されてしまい、`--agent implementer`が
  # `--agent 'implementer' not found`で失敗する(issue #391で実機確認)。--setting-sourcesは
  # 弱めず、代わりにagent定義自体を--agentsフラグで明示的に注入することで解決する。
  # 呼び出し時点のcwdは常にfixture用clone($CLONE_DIR/repo)配下になっている
  # (run_agent_with_timeoutの呼び出し元 `cd "$CLONE_DIR/repo" && run_agent_with_timeout ...` 参照)。
  local agent_md="$PWD/.claude/agents/${AGENT_TYPE}.md"
  local agents_json
  agents_json="$(node "$SCRIPT_DIR/lib/build-eval-agent-json.mjs" "$agent_md" "$AGENT_TYPE")"
  # --permission-mode bypassPermissions: issue #401で実機確認した交絡要因の対策。これが無いと
  # headlessな`claude -p`呼び出しでは承認者が接続されておらずWrite/Bashの権限確認が永久に
  # 解決されず（例: db-implのcase-1-db-changeが「Write権限が承認されないためマイグレーションを
  # 一度も作成できなかった」という理由でstatus: failになる）、プロンプトの判定基準そのものとは
  # 無関係な理由でstatus不一致になっていた（docs/agents/common.mdに「未検証の既知ギャップ」として
  # 記録されていたものを実機確認・解消）。呼び出し先は必ず使い捨てのgit clone
  # ($CLONE_DIR/repo、eval-workflow-prompts.sh本体側で用意)であり実リポジトリは汚さないため、
  # 全権限の自動承認は許容する。
  # --output-format json: 使用量（トークン数・費用）を返させる（2026-09-10、設計提案 3「費用」）。
  # 2026-09-10 に実測して --json-schema と併用できることを確認した。中身は structured_output に入る。
  # 包みは scripts/lib/agent-output.mjs が剥がす（**モックが返す素の形も通す**）。
  printf '%s' "$prompt" | claude -p --agent "$AGENT_TYPE" --model "$MODEL" \
    --json-schema "$JSON_SCHEMA" \
    --agents "$agents_json" \
    --setting-sources "" \
    --permission-mode bypassPermissions \
    --output-format json \
    --no-session-persistence
}

# ポータブルなタイムアウト実装（verify-claims.shと同じパターン）
run_agent_with_timeout() {
  local out_file
  out_file="$(mktemp)"
  # run_agentはclaude -p(実際にファイルを書き込みうるagentType)をさらにforkする。
  # verify-claims.shのrun_verifier_with_timeoutは読み取り専用ツールしか使わないagentが
  # 前提のため単一PID killで安全だったが、それをそのまま踏襲すると、タイムアウト時にラッパー
  # サブシェルだけ死んでclaude本体が孤児化し、$CLONE_DIRをrm -rfした後もファイル書き込みを
  # 続ける事故になりうる。setsidはmacOS(この開発環境)に存在しないため、bashのjob control
  # (`set -m`)でバックグラウンドジョブを専用プロセスグループのリーダーにし、タイムアウト時は
  # プロセスグループごとkillする。この関数は呼び出し元で`$(...)`(サブシェル)越しに呼ばれる
  # ため、ここでのset -m/set +mはそのサブシェル内に閉じ、呼び出し元スクリプト全体には影響しない。
  set -m
  ( run_agent "$1" > "$out_file" 2>/dev/null; echo $? > "${out_file}.exit" ) &
  local pid=$!
  set +m
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$TIMEOUT_SECONDS" ]; then
      # プロセスグループ全体をkill。"-$pid"が使えない環境向けに単一PID killへフォールバックする。
      kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      cat "$out_file" 2>/dev/null || true
      rm -f "$out_file" "${out_file}.exit"
      return 124
    fi
    sleep 1
    waited=$((waited + 1))
  done
  wait "$pid" 2>/dev/null || true
  local status
  status="$(cat "${out_file}.exit" 2>/dev/null || echo 1)"
  cat "$out_file"
  rm -f "$out_file" "${out_file}.exit"
  return "$status"
}

# 記録と使用量の足し上げは共通（scripts/lib/record-eval-run.sh）。
# **ループより前に読み込む**——accumulate_usage をループの中で呼ぶため
# shellcheck source=lib/record-eval-run.sh
source "$SCRIPT_DIR/lib/record-eval-run.sh"

# 未コミットの変更があると「測ったつもり」がずれる。**走らせる前に言う**（判定は記録と共有）
warn_if_dirty "$REPO_DIR"

# 所要時間を測る起点（設計提案 3「再現性と費用」のうち時間の側）
RUN_STARTED_AT="$(date +%s)"
TOTAL=0
PASS_COUNT=0
# エージェントが答えを返さなかった case の数（記録の直前の WHY を参照）
NOT_RUN=0
FAIL_LINES=""
# run ごとの合格数（空白区切り）。記録の `runPass` / `noiseWidth` の元
RUN_PASSES=""
# fixture ごとの内訳（改行区切り）。eval-sweep-recall.sh と同じ（issue #947）
CASE_NAMES=""
CASE_PASSES=""

# WHY(run を外側のループにする、2026-10-24・issue #907): eval-sweep-recall.sh と同じ。
#      1 回の数字で判断せず、run ごとの合格数を別々に残してノイズ幅を測る
for run_idx in $(seq 1 "$RUNS"); do
  RUN_PASS_BEFORE="$PASS_COUNT"
  if [ "$RUNS" -gt 1 ]; then
    echo "--- run ${run_idx}/${RUNS} ---"
  fi

  for case_dir in "$FIXTURE_SET_DIR"/case-*/; do
    [ -d "$case_dir" ] || continue
    case_name="$(basename "$case_dir")"
    # 複数 run のときだけ run 番号を付ける（1 run の出力・保存名は今までどおり）
    case_label="$case_name"
    case_stem="$case_name"
    if [ "$RUNS" -gt 1 ]; then
      case_label="run${run_idx} ${case_name}"
      case_stem="${case_name}.run${run_idx}"
    fi
    spec_file="${case_dir}spec.md"
    expected_file="${case_dir}expected.json"
    if [ ! -f "$spec_file" ] || [ ! -f "$expected_file" ]; then
      echo "eval-workflow-prompts: $case_name はspec.mdまたはexpected.jsonが無いためスキップします" >&2
      continue
    fi
    TOTAL=$((TOTAL + 1))
    CASE_NAMES="$CASE_NAMES$case_name
"
    EXPECTED_STATUS="$(jq -r '.status' "$expected_file")"

    CLONE_DIR="$(mktemp -d)"
    # git clone/プロンプト構築の失敗を`set -e`で全体abortさせず、当該fixtureのNGとして
    # 記録した上で次のfixtureへ進む(エージェント呼び出し失敗・status不一致と同じ扱いに揃える)。
    # ガードしないと1fixtureの事故(cloneミス等)で残り全fixtureの結果が失われ、かつ
    # $CLONE_DIRがrm -rfされずリークする。
    CLONE_EXIT=0
    git clone --quiet --depth 1 "file://$REPO_DIR" "$CLONE_DIR/repo" || CLONE_EXIT=$?
    if [ "$CLONE_EXIT" -ne 0 ]; then
      rm -rf "$CLONE_DIR"
      NOT_RUN=$((NOT_RUN + 1))
      FAIL_LINES="$FAIL_LINES
- [$case_label] NG: リポジトリのcloneに失敗しました(exit=$CLONE_EXIT)"
      continue
    fi
    cp "$spec_file" "$CLONE_DIR/repo/SPEC.md"

    BUILD_EXIT=0
    PROMPT="$(node "$SCRIPT_DIR/lib/build-eval-prompt.mjs" "$CLONE_DIR/repo/$PROMPT_MODULE" "$PROMPT_FN" "SPEC.md")" || BUILD_EXIT=$?
    if [ "$BUILD_EXIT" -ne 0 ]; then
      rm -rf "$CLONE_DIR"
      NOT_RUN=$((NOT_RUN + 1))
      FAIL_LINES="$FAIL_LINES
- [$case_label] NG: プロンプトの構築に失敗しました(exit=$BUILD_EXIT)"
      continue
    fi

    AGENT_EXIT=0
    AGENT_OUTPUT="$(cd "$CLONE_DIR/repo" && run_agent_with_timeout "$PROMPT")" || AGENT_EXIT=$?
    if [ -n "${EVAL_WORKFLOW_PROMPTS_DEBUG_DIR:-}" ]; then
      mkdir -p "$EVAL_WORKFLOW_PROMPTS_DEBUG_DIR"
      printf '%s' "$AGENT_OUTPUT" > "$EVAL_WORKFLOW_PROMPTS_DEBUG_DIR/$case_stem.raw.txt"
    fi
    rm -rf "$CLONE_DIR"

    if [ "$AGENT_EXIT" -ne 0 ]; then
      NOT_RUN=$((NOT_RUN + 1))
      FAIL_LINES="$FAIL_LINES
- [$case_label] NG: エージェント実行が失敗しました(exit=$AGENT_EXIT)"
      continue
    fi
    # 終了コードが 0 でも、包みが `is_error: true` なら答えは返っていない（同じく採点しない）
    # WHY(読めない回を通さない、2026-12-08): 以前は「isError が true のときだけ止める」で、
    #      ヘルパーが落ちた・包みの形が変わった回は「エラーではない」側に倒れて採点へ進んだ。
    #      通すのは「エラーなしと読めた（ok）」と「包みが無い（unwrapped。モックと旧い形）」だけにする。
    RUN_STATE="$(printf '%s' "$AGENT_OUTPUT" | node "$SCRIPT_DIR/lib/agent-output.mjs" --run-state 2>/dev/null)" || RUN_STATE="unreadable"
    case "$RUN_STATE" in
      ok|unwrapped) ;;
      error)
        NOT_RUN=$((NOT_RUN + 1))
        FAIL_LINES="$FAIL_LINES
- [$case_label] NG: エージェントがエラーで終わりました(is_error: true)"
        continue
        ;;
      *)
        NOT_RUN=$((NOT_RUN + 1))
        FAIL_LINES="$FAIL_LINES
- [$case_label] NG: 出力の包みから is_error を読めません(状態=${RUN_STATE:-空})。答えが返ったと確かめられないので採点しません"
        continue
        ;;
    esac

    # `claude -p --output-format json` の包みを剥がす。**包みが無い（モック）出力もそのまま通る**
    AGENT_PAYLOAD="$(printf '%s' "$AGENT_OUTPUT" | node "$SCRIPT_DIR/lib/agent-output.mjs" --payload 2>/dev/null || printf '%s' "$AGENT_OUTPUT")"
    # 使用量を足し上げる（設計提案 3「費用」）。取れなければ 0 のまま
    USAGE_JSON="$(printf '%s' "$AGENT_OUTPUT" | node "$SCRIPT_DIR/lib/agent-output.mjs" --usage 2>/dev/null || echo '{}')"
    accumulate_usage "$USAGE_JSON"

    ACTUAL_STATUS="$(printf '%s' "$AGENT_PAYLOAD" | jq -r '.status' 2>/dev/null || echo "")"
    if [ "$ACTUAL_STATUS" = "$EXPECTED_STATUS" ]; then
      PASS_COUNT=$((PASS_COUNT + 1))
      CASE_PASSES="$CASE_PASSES$case_name
"
      echo "[$case_label] OK: status=$ACTUAL_STATUS (期待通り)"
    else
      FAIL_LINES="$FAIL_LINES
- [$case_label] NG: status=$ACTUAL_STATUS (期待値=$EXPECTED_STATUS)"
    fi
  done
  RUN_PASSES="$RUN_PASSES $((PASS_COUNT - RUN_PASS_BEFORE))"
done
RUN_PASSES="${RUN_PASSES# }"

# case-*/が1件もマッチしなかった場合(非nullglobのbashでは`for`が展開されない
# 文字列そのままで1回だけ回るため`[ -d "$case_dir" ]`で弾かれTOTALが0のまま残る)、
# fixtureセット名の誤り等の設定ミスを「0/0件合格」という誤ったexit 0で握りつぶさない。
if [ "$TOTAL" -eq 0 ]; then
  echo "eval-workflow-prompts: $FIXTURE_SET_DIR に case-*/ ディレクトリが1件も見つかりませんでした（spec.md/expected.jsonが揃っているケースが無いか、fixtureセット名が間違っている可能性があります）" >&2
  exit 1
fi

echo ""
echo "=== eval-workflow-prompts: $FIXTURE_SET ==="
echo "$PASS_COUNT / $TOTAL 件 合格"
# run ごとの内訳とノイズ幅（2 run 以上のとき）。採用の判定はこの幅より大きい改善だけを本物と見る
if [ "$RUNS" -gt 1 ]; then
  echo "run ごと: ${RUN_PASSES}（各 run の分母は $((TOTAL / RUNS))。ノイズ幅 = 最大 − 最小）"
fi

# WHY(動かなかった case があれば記録しない、2026-12-08・issue #939 / #943):
#      eval-sweep-recall.sh と同じ作りで、認証切れ・起動失敗の回が「不合格」として記録に残る。
#      Claude Code 2.1.337 以降は、auto mode が行動を検査できなかった回も exit 1 で終わる。
#      **エージェントが答えを返していない回は採点できていない**ので、1 件でもあればその実行は
#      記録しない（C-020）。数えるのは clone 失敗・プロンプト構築失敗・エージェントの非ゼロ終了
#      （時間切れを含む）・包みの `is_error: true`。status の不一致は「答えが返って不合格」なので記録する。
if [ "$NOT_RUN" -gt 0 ]; then
  echo "$FAIL_LINES"
  echo "eval-workflow-prompts: ${NOT_RUN} 件の case でエージェントが答えを返していません（認証切れ・起動失敗・時間切れなど）。採点できていないので eval-runs.jsonl には記録しません。上の合格数は参考になりません" >&2
  exit 1
fi

# issue #496: 実行完了の痕跡をgit管理下のJSONLへ残す。実行有無の機械検知
# (scripts/check-eval-runs-freshness.sh)がこのファイルの更新有無を見るため、
# 答えが返った回は pass/fail問わず1行追記する（動かなかった case がある回は上で止める）。
# 条件（木のハッシュ・モデル）・所要時間・費用も一緒に残す
# ——**同じ条件の回どうしでしかばらつきは比べられない**（設計提案 3）
EVAL_RUNS_REPO_DIR="$REPO_DIR" \
EVAL_RUN_PASSES="$RUN_PASSES" \
EVAL_CASE_NAMES="$CASE_NAMES" \
EVAL_CASE_PASSES="$CASE_PASSES" \
EVAL_CLI_VERSION="$(detect_cli_version "${EVAL_WORKFLOW_PROMPTS_AGENT_CMD:-}")" \
EVAL_FIXTURE_SET_DIR="$FIXTURE_SET_DIR" \
record_eval_run \
  "eval-workflow-prompts" "$FIXTURE_SET" "$PASS_COUNT" "$TOTAL" "$RUN_STARTED_AT" "$MODEL"

if [ -n "$FAIL_LINES" ]; then
  echo "$FAIL_LINES"
  exit 1
fi
exit 0
