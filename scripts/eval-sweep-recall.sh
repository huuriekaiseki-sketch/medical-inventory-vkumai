#!/usr/bin/env bash
set -euo pipefail

# issue #431: sweep-*エージェントの見落とし率(recall)を測る、既知欠陥埋め込みfixtureの
# 回帰テストharness。issue #391のeval基盤(scripts/eval-workflow-prompts.sh)と同じ
# load-bearing workaround（--setting-sources "" + --agents注入、git clone隔離、
# --no-session-persistence、同時実行数の上限によるサーキットブレーカー）をそのまま
# 再利用する。ただしdb-implのように単一のSPEC.mdをコピーするだけでは足りず、
# fixtureごとに任意のファイルツリー(files/)をclone先へ上書き配置する点が異なるため、
# eval-workflow-prompts.shを直接改修せず、並立するスクリプトとして新設した。
#
# 判定方法: sweep出力(detail)に対し、期待ファイルパスの部分文字列と期待キーワードの
# いずれか1つが両方含まれていればヒット(見落としなし)とする決定的判定。LLM judgeは
# 使わない(判定器自体が非決定になると回帰テストの意味が薄れるため。issue本文の設計判断)。
#
# 実行が最後まで完了すると(hit/miss問わず)、$REPO_DIR/docs/agents/eval-runs.jsonl に
# 実行痕跡(日時・layer名・合否件数)を1行追記する(issue #496。eval-workflow-prompts.shと同型)。
#
# 使い方: scripts/eval-sweep-recall.sh <layer>（例: sweep-ui）
#
# 環境変数（テスト容易性のため上書き可能。scripts/eval-workflow-prompts.shと同じパターン）:
#   EVAL_SWEEP_RECALL_REPO_DIR      - cloneの複製元リポジトリ（省略時はこのスクリプトの親）
#   EVAL_SWEEP_RECALL_FIXTURES_DIR  - fixtureセットの置き場所（省略時は $REPO_DIR/scripts/eval-fixtures）
#   EVAL_SWEEP_RECALL_LOCK_DIR      - サーキットブレーカー用ロック置き場
#   EVAL_SWEEP_RECALL_MAX_CONCURRENT - 同時実行を許すeval呼び出し数の上限（省略時は2）
#   EVAL_SWEEP_RECALL_TIMEOUT_SECONDS - 1caseあたりのタイムアウト秒数（省略時は900。sweep-dataは
#     全リポジトリのAPIルート・data層を走査するため実測で数分〜30分近くかかることがある）
#   EVAL_SWEEP_RECALL_AGENT_CMD     - 実際の`claude -p`呼び出しの代わりに使うコマンド
#   EVAL_SWEEP_RECALL_MODEL     - manifest のモデルを上書きする（同じ fixture を別モデルで測る）
#   EVAL_SWEEP_RECALL_DEBUG_DIR     - 指定すると各caseの生出力(JSON)を<case名>.jsonとして保存する
#   EVAL_RUNS                       - 同じ fixture セットを何 run 回すか（省略時は 1。issue #907）。
#     2 以上にすると run ごとの合格数と**ノイズ幅**（run 間の最大 − 最小）が記録に残る。
#     改善を採用する前に、その幅より大きい改善かを見るための口（docs/agents/observability-internals.md）

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${EVAL_SWEEP_RECALL_REPO_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FIXTURES_ROOT="${EVAL_SWEEP_RECALL_FIXTURES_DIR:-$REPO_DIR/scripts/eval-fixtures}"
LOCK_DIR="${EVAL_SWEEP_RECALL_LOCK_DIR:-$REPO_DIR/.claude/.eval-sweep-recall-lock}"
MAX_CONCURRENT="${EVAL_SWEEP_RECALL_MAX_CONCURRENT:-2}"
TIMEOUT_SECONDS="${EVAL_SWEEP_RECALL_TIMEOUT_SECONDS:-900}"

LAYER="${1:-}"
if [ -z "$LAYER" ]; then
  echo "usage: $0 <layer>（例: sweep-ui）" >&2
  exit 1
fi

FIXTURE_SET_DIR="$FIXTURES_ROOT/$LAYER"
MANIFEST_FILE="$FIXTURE_SET_DIR/manifest.json"
if [ ! -f "$MANIFEST_FILE" ]; then
  echo "eval-sweep-recall: manifest not found: $MANIFEST_FILE" >&2
  exit 1
fi

AGENT_TYPE="$(jq -r '.agentType' "$MANIFEST_FILE")"
# モデルは manifest の値が既定。**実行時に差し替えられる**（2026-09-10）——
# 「指示が悪いのか、モデルの容量が足りないのか」を分けて測るための口。
# 差し替えた回は記録の `model` も変わるので、条件が違う回として扱われ混ざらない。
MODEL="${EVAL_SWEEP_RECALL_MODEL:-$(jq -r '.model' "$MANIFEST_FILE")}"
# 何 run 回すか（issue #907、2026-10-24）。run 間のばらつきを測るための口で、既定は 1（今までどおり）
RUNS="${EVAL_RUNS:-1}"
if ! [[ "$RUNS" =~ ^[1-9][0-9]*$ ]]; then
  echo "eval-sweep-recall: EVAL_RUNS は 1 以上の整数で指定してください（いまは '${RUNS}'）" >&2
  exit 1
fi

# docs/agents/agent-result-schema.md参照。aidd-phase1.jsのAGENT_RESULT_SCHEMAと同一。
JSON_SCHEMA='{"type":"object","properties":{"status":{"type":"string","enum":["pass","blocked"]},"detail":{"type":"string"}},"required":["status","detail"]}'

mkdir -p "$LOCK_DIR"

# --- サーキットブレーカー: eval-workflow-prompts.shと同じパターン ---
for entry in "$LOCK_DIR"/*; do
  [ -e "$entry" ] || continue
  entry_pid="$(basename "$entry")"
  if ! kill -0 "$entry_pid" 2>/dev/null; then
    rmdir "$entry" 2>/dev/null || true
  fi
done
CURRENT_CONCURRENT="$(find "$LOCK_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
if [ "$CURRENT_CONCURRENT" -ge "$MAX_CONCURRENT" ]; then
  echo "eval-sweep-recall: 同時実行数が上限(${MAX_CONCURRENT})に達しているため中断しました（サーキットブレーカー）。しばらく待って再実行してください。" >&2
  exit 1
fi
LOCK_ENTRY="$LOCK_DIR/$$"
mkdir "$LOCK_ENTRY" 2>/dev/null || true
trap 'rmdir "$LOCK_ENTRY" 2>/dev/null || true' EXIT

run_agent() {
  local prompt="$1"
  if [ -n "${EVAL_SWEEP_RECALL_AGENT_CMD:-}" ]; then
    printf '%s' "$prompt" | eval "$EVAL_SWEEP_RECALL_AGENT_CMD"
    return $?
  fi
  # scripts/eval-workflow-prompts.shと同じ理由でこの組み合わせが必要
  # (docs/agents/common.md「ツール制約回避のload-bearing workaround棚卸し」参照)。
  # --permission-mode bypassPermissions: issue #401で実機確認された対策。呼び出し先は
  # 必ず使い捨てのgit clone上であり実リポジトリは汚さないため全権限自動承認を許容する。
  local agent_md="$PWD/.claude/agents/${AGENT_TYPE}.md"
  local agents_json
  agents_json="$(node "$SCRIPT_DIR/lib/build-eval-agent-json.mjs" "$agent_md" "$AGENT_TYPE")"
  # --output-format json: 使用量（トークン数・費用）を返させる（2026-09-10、設計提案 3「費用」）。
  # --json-schema と併用できることは実測済み。包みは scripts/lib/agent-output.mjs が剥がす
  printf '%s' "$prompt" | claude -p --agent "$AGENT_TYPE" --model "$MODEL" \
    --json-schema "$JSON_SCHEMA" \
    --agents "$agents_json" \
    --setting-sources "" \
    --permission-mode bypassPermissions \
    --output-format json \
    --no-session-persistence
}

run_agent_with_timeout() {
  local out_file
  out_file="$(mktemp)"
  set -m
  ( run_agent "$1" > "$out_file" 2>/dev/null; echo $? > "${out_file}.exit" ) &
  local pid=$!
  set +m
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$TIMEOUT_SECONDS" ]; then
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
# 回答本文の保存先を決めるため（worktree をまたいで共有される logs/）
# shellcheck source=lib/resolve-log-dir.sh
source "$SCRIPT_DIR/lib/resolve-log-dir.sh"

# 未コミットの変更があると「測ったつもり」がずれる。**走らせる前に言う**（判定は記録と共有）
warn_if_dirty "$REPO_DIR"

# 所要時間を測る起点（設計提案 3「再現性と費用」のうち時間の側）
RUN_STARTED_AT="$(date +%s)"
# 実コードへの指摘の多さ（2026-09-10）。読めなかった回は 0 と混ぜず別に数える
FINDINGS_REPORTED=0
FINDINGS_SAMPLES=0
FINDINGS_UNREADABLE=0
TOTAL=0
HIT_COUNT=0
# WHY(動かなかった case を「見逃し」と混ぜない、2026-12-08・issue #939 / #943):
#      認証切れで `claude -p` が 1〜2 秒で落ちた回が `pass: 0, total: 1` として記録に残り、
#      基準値を汚しかけた（2026-11-23 に 2 回）。Claude Code 2.1.337 以降は、auto mode が
#      行動を検査できなかった回も exit 1 で終わる。**エージェントが答えを返していない回は
#      採点できていない**ので、1 件でもあればその実行は記録しない（C-020:「何かが起きた」を結果と読まない）。
#      数えるのは clone 失敗・プロンプト構築失敗・エージェントの非ゼロ終了（時間切れを含む）・
#      包みの `is_error: true`。
NOT_RUN=0
# 従来の判定（本文全体）での合格数。**判定を切り替えた影響を測るためだけに数える**（R11 の後段）
LOOSE_HIT_COUNT=0
MISS_LINES=""
# run ごとの合格数（空白区切り）。記録の `runPass` / `noiseWidth` の元
RUN_PASSES=""
# fixture ごとの内訳（改行区切り。実行した case 名を run ごとに 1 行／合格した case 名を 1 行ずつ）。
# 採用の判定が**同じ fixture どうしで**前後を比べるのに使う（issue #947）。bash 3.2 なので連想配列は使わない
CASE_NAMES=""
CASE_PASSES=""

# 判定に使った回答本文の保存先。**採点器を直したとき、過去の回を測り直すために要る**。
# 2026-09-10 まで判定後に捨てていたので、それ以前の回は永久に測り直せない。
# logs/ は git 管理外（機械ローカル）。書けなくても本題は止めない
DETAILS_DIR=""
if _details_root="$(resolve_log_dir 2>/dev/null)"; then
  DETAILS_DIR="$_details_root/eval-details/$(date -u +%Y%m%dT%H%M%SZ)-${LAYER}"
  mkdir -p "$DETAILS_DIR" 2>/dev/null || DETAILS_DIR=""
fi

# WHY(run を外側のループにする、2026-10-24・issue #907): 同じ fixture を N 回続けて回し、
#      run ごとの合格数を別々に持つ。1 回の数字で「良くなった／悪くなった」と言うと、
#      モデルの揺れを仕組みの変化と読み違える（2026-09-10 に同じ木で 2/2 → 1/2 → 2/2 を実測）。
#      run の間でも clone は作り直すので、前の run の書き込みは次の run に残らない。
for run_idx in $(seq 1 "$RUNS"); do
  RUN_HIT_BEFORE="$HIT_COUNT"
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
    files_dir="${case_dir}files"
    expected_file="${case_dir}expected.json"
    if [ ! -d "$files_dir" ] || [ ! -f "$expected_file" ]; then
      echo "eval-sweep-recall: $case_name はfiles/またはexpected.jsonが無いためスキップします" >&2
      continue
    fi
    TOTAL=$((TOTAL + 1))
    CASE_NAMES="$CASE_NAMES$case_name
"
    # WHY(配列をそのまま出さない、2026-09-10): expectedFilePathContains は文字列か配列。
    #      `jq -r` に配列を渡すと JSON のまま複数行で出て、MISS の理由が読めなくなる（実測）
    EXPECTED_PATH="$(jq -r '.expectedFilePathContains | if type == "array" then join(" / ") else . end' "$expected_file")"

    CLONE_DIR="$(mktemp -d)"
    CLONE_EXIT=0
    git clone --quiet --depth 1 "file://$REPO_DIR" "$CLONE_DIR/repo" || CLONE_EXIT=$?
    if [ "$CLONE_EXIT" -ne 0 ]; then
      rm -rf "$CLONE_DIR"
      NOT_RUN=$((NOT_RUN + 1))
      MISS_LINES="$MISS_LINES
- [$case_label] NG: リポジトリのcloneに失敗しました(exit=$CLONE_EXIT)"
      continue
    fi
    cp -r "$files_dir"/. "$CLONE_DIR/repo/"

    BUILD_EXIT=0
    PROMPT="$(node "$SCRIPT_DIR/lib/build-eval-prompt.mjs" "$CLONE_DIR/repo/.claude/workflows/lib/prompts/sweep.js" buildSweepPrompt "現在のコードベース全体の調査")" || BUILD_EXIT=$?
    if [ "$BUILD_EXIT" -ne 0 ]; then
      rm -rf "$CLONE_DIR"
      NOT_RUN=$((NOT_RUN + 1))
      MISS_LINES="$MISS_LINES
- [$case_label] NG: プロンプトの構築に失敗しました(exit=$BUILD_EXIT)"
      continue
    fi

    AGENT_EXIT=0
    AGENT_OUTPUT="$(cd "$CLONE_DIR/repo" && run_agent_with_timeout "$PROMPT")" || AGENT_EXIT=$?
    rm -rf "$CLONE_DIR"

    if [ -n "${EVAL_SWEEP_RECALL_DEBUG_DIR:-}" ]; then
      mkdir -p "$EVAL_SWEEP_RECALL_DEBUG_DIR"
      printf '%s' "$AGENT_OUTPUT" > "$EVAL_SWEEP_RECALL_DEBUG_DIR/${case_stem}.json"
    fi

    if [ "$AGENT_EXIT" -ne 0 ]; then
      NOT_RUN=$((NOT_RUN + 1))
      MISS_LINES="$MISS_LINES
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
        MISS_LINES="$MISS_LINES
- [$case_label] NG: エージェントがエラーで終わりました(is_error: true)"
        continue
        ;;
      *)
        NOT_RUN=$((NOT_RUN + 1))
        MISS_LINES="$MISS_LINES
- [$case_label] NG: 出力の包みから is_error を読めません(状態=${RUN_STATE:-空})。答えが返ったと確かめられないので採点しません"
        continue
        ;;
    esac

    DETAIL_FILE="$(mktemp)"
    # WHY(issue #731): --json-schema を渡しても、モデル（特に haiku）が JSON でなく素のテキストで返す
    #      ことがある。その場合 jq が失敗して detail が空になり、エージェントが欠陥を正しく報告して
    #      いても MISS になっていた（2026-09-05 実測: 生出力に期待パスとキーワードの両方があるのに 0/1）。
    #      JSON として読めなければ生出力全体を判定対象にする（判定は部分文字列一致なので過検出は
    #      増えない。status の取得は諦める）
    # `claude -p --output-format json` の包みを剥がす。**包みが無い（モック）出力もそのまま通る**
    AGENT_PAYLOAD="$(printf '%s' "$AGENT_OUTPUT" | node "$SCRIPT_DIR/lib/agent-output.mjs" --payload 2>/dev/null || printf '%s' "$AGENT_OUTPUT")"
    # 使用量を足し上げる（設計提案 3「費用」）
    USAGE_JSON="$(printf '%s' "$AGENT_OUTPUT" | node "$SCRIPT_DIR/lib/agent-output.mjs" --usage 2>/dev/null || echo '{}')"
    accumulate_usage "$USAGE_JSON"

    if ! printf '%s' "$AGENT_PAYLOAD" | jq -r '.detail // ""' > "$DETAIL_FILE" 2>/dev/null; then
      printf '%s' "$AGENT_PAYLOAD" > "$DETAIL_FILE"
      echo "[$case_label] 注意: エージェント出力が JSON ではないため生出力全体を判定対象にしました" >&2
    fi
    IS_HIT="$(EXPECTED_FILE="$expected_file" DETAIL_FILE="$DETAIL_FILE" python3 "$SCRIPT_DIR/lib/judge-sweep-recall.py")"
    # 従来の判定（本文全体で見る）も併せて取る。2026-09-10 に判定を「**同じ指摘の中で**
    # そろっているか」へ変えたので、**切り替えの影響を測れるように両方を残す**（R11 の後段）
    IS_HIT_LOOSE="$(EXPECTED_FILE="$expected_file" DETAIL_FILE="$DETAIL_FILE" python3 "$SCRIPT_DIR/lib/judge-sweep-recall.py" --loose 2>/dev/null || echo "$IS_HIT")"
    [ "$IS_HIT_LOOSE" = "true" ] && LOOSE_HIT_COUNT=$((LOOSE_HIT_COUNT + 1))
    # 判定に使った本文を残す。**採点器を直したときに過去の回を測り直すために要る**——
    # 2026-09-10 まで捨てていたので、それ以前の回は測り直せない
    if [ -n "$DETAILS_DIR" ]; then
      cp "$DETAIL_FILE" "$DETAILS_DIR/${case_stem}.txt" 2>/dev/null || true
    fi
    # 実コードへの指摘の多さを追う（2026-09-10）。**本物か誤りかは分けない**——
    # 分けるのは人の仕事で、ここで測れるのは「増えた／減った」だけ。
    # 読めなかった回（-1）は 0 と混ぜず、別に数える。
    CASE_FINDINGS="$(DETAIL_FILE="$DETAIL_FILE" python3 "$SCRIPT_DIR/lib/judge-sweep-recall.py" --count 2>/dev/null || echo -1)"
    if [ "$CASE_FINDINGS" -ge 0 ] 2>/dev/null; then
      FINDINGS_REPORTED=$((FINDINGS_REPORTED + CASE_FINDINGS))
      FINDINGS_SAMPLES=$((FINDINGS_SAMPLES + 1))
    else
      FINDINGS_UNREADABLE=$((FINDINGS_UNREADABLE + 1))
    fi
    rm -f "$DETAIL_FILE"

    # 陰性対照（欠陥の無い fixture）は逆向きに採点する。HIT/MISS の文言もそれに合わせる
    # （2026-09-10・レビュー指摘 R11。陽性だけを測ると「全部に指摘を出す」エージェントが満点になる）
    EXPECT_NO_FINDING="$(jq -r '.expectNoFinding // false' "$expected_file")"
    if [ "$IS_HIT" = "true" ]; then
      HIT_COUNT=$((HIT_COUNT + 1))
      CASE_PASSES="$CASE_PASSES$case_name
"
      if [ "$EXPECT_NO_FINDING" = "true" ]; then
        echo "[${case_label}] HIT（陰性対照）: 欠陥の無いコードに指摘を出さなかった"
      else
        echo "[${case_label}] HIT: 期待ファイル(${EXPECTED_PATH})とキーワードの両方を、指摘として報告した"
      fi
    elif [ "$EXPECT_NO_FINDING" = "true" ]; then
      MISS_LINES="$MISS_LINES
- [${case_label}] MISS（陰性対照）: 欠陥の無いコードに指摘を出した（過検出）"
    else
      MISS_LINES="$MISS_LINES
- [${case_label}] MISS: 期待ファイル(${EXPECTED_PATH})かキーワードが無い、または「指摘なし」と報告した"
    fi
  done
  RUN_PASSES="$RUN_PASSES $((HIT_COUNT - RUN_HIT_BEFORE))"
done
RUN_PASSES="${RUN_PASSES# }"

if [ "$TOTAL" -eq 0 ]; then
  echo "eval-sweep-recall: $FIXTURE_SET_DIR に case-*/ ディレクトリが1件も見つかりませんでした" >&2
  exit 1
fi

echo ""
echo "=== eval-sweep-recall: $LAYER ==="
echo "recall: $HIT_COUNT / $TOTAL"
# run ごとの内訳とノイズ幅（2 run 以上のとき）。採用の判定はこの幅より大きい改善だけを本物と見る
if [ "$RUNS" -gt 1 ]; then
  echo "run ごと: ${RUN_PASSES}（各 run の分母は $((TOTAL / RUNS))。ノイズ幅 = 最大 − 最小）"
fi
# 判定を切り替えた影響をその場でも見せる（2026-09-10・R11 の後段）。
# 差があるということは、パスとキーワードが**別々の指摘に分散**していた回があったということ
if [ "$LOOSE_HIT_COUNT" -ne "$HIT_COUNT" ]; then
  echo "（従来の判定＝本文全体で見ると ${LOOSE_HIT_COUNT} / ${TOTAL}。差の分は、期待パスと期待キーワードが別々の指摘に分かれていた）"
fi
[ -n "$DETAILS_DIR" ] && echo "回答本文: $DETAILS_DIR"

# 動かなかった case があれば、記録せずに止める（上の NOT_RUN の WHY）
if [ "$NOT_RUN" -gt 0 ]; then
  echo "$MISS_LINES"
  echo "eval-sweep-recall: ${NOT_RUN} 件の case でエージェントが答えを返していません（認証切れ・起動失敗・時間切れなど）。採点できていないので eval-runs.jsonl には記録しません。上の recall は参考になりません" >&2
  exit 1
fi

# 条件（木のハッシュ・モデル）・所要時間・費用も一緒に残す
# ——**同じ条件の回どうしでしかばらつきは比べられない**（設計提案 3）
EVAL_RUNS_REPO_DIR="$REPO_DIR" \
EVAL_FINDINGS_REPORTED="$FINDINGS_REPORTED" \
EVAL_FINDINGS_SAMPLES="$FINDINGS_SAMPLES" \
EVAL_FINDINGS_UNREADABLE="$FINDINGS_UNREADABLE" \
EVAL_LOOSE_PASS="$LOOSE_HIT_COUNT" \
EVAL_DETAILS_DIR="$DETAILS_DIR" \
EVAL_RUN_PASSES="$RUN_PASSES" \
EVAL_CASE_NAMES="$CASE_NAMES" \
EVAL_CASE_PASSES="$CASE_PASSES" \
EVAL_CLI_VERSION="$(detect_cli_version "${EVAL_SWEEP_RECALL_AGENT_CMD:-}")" \
EVAL_FIXTURE_SET_DIR="$FIXTURE_SET_DIR" \
record_eval_run \
  "eval-sweep-recall" "$LAYER" "$HIT_COUNT" "$TOTAL" "$RUN_STARTED_AT" "$MODEL"

if [ -n "$MISS_LINES" ]; then
  echo "$MISS_LINES"
  exit 1
fi
exit 0
