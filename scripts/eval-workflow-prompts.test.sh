#!/bin/bash
# WHY: eval-workflow-prompts.shはclaude -pのサブプロセス実行を含み実課金が発生するため、
# EVAL_WORKFLOW_PROMPTS_AGENT_CMDでモックに差し替えてfixture突合ロジック・サーキットブレーカーを
# 実課金なしで回帰テストする。verify-claims.test.shと同じパターン(issue #391)。
#
# 実行: bash scripts/eval-workflow-prompts.test.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SCRIPT_DIR/eval-workflow-prompts.sh"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# --- テスト用の最小fixtureセットを用意する ---
FIXTURES_DIR="$WORKDIR/fixtures"
mkdir -p "$FIXTURES_DIR/sample/case-a" "$FIXTURES_DIR/sample/case-b"
cat > "$FIXTURES_DIR/sample/manifest.json" <<'EOF'
{
  "agentType": "implementer",
  "promptModule": "scripts/eval-fixtures/dummy-prompt.js",
  "promptFn": "buildDummyPrompt",
  "model": "sonnet",
  "jsonSchema": { "type": "object", "properties": { "status": { "type": "string" } }, "required": ["status"] }
}
EOF
echo "spec-a" > "$FIXTURES_DIR/sample/case-a/spec.md"
echo '{ "status": "pass" }' > "$FIXTURES_DIR/sample/case-a/expected.json"
echo "spec-b" > "$FIXTURES_DIR/sample/case-b/spec.md"
echo '{ "status": "pass" }' > "$FIXTURES_DIR/sample/case-b/expected.json"
# WHY: promptFnは固定のspecPath文字列("SPEC.md")しか受け取らず、spec.mdの中身の違いは
# プロンプト文字列に反映されない（実際にファイル内容を読むのは本物のclaude -pサブプロセスの
# 中身であり、mockからは見えない）。そのためmockはcase-a/case-bを区別できず、両者に対して
# 常に同一の応答を返す。ケースごとに異なる判定を検証したい場合は、mockの応答ではなく
# expected.json側を書き換えて不一致を作る（scenario 2参照）。

# clone元となるダミーrepo(promptModuleを含む)
DUMMY_REPO="$WORKDIR/dummy-repo"
mkdir -p "$DUMMY_REPO/scripts/eval-fixtures"
(
  cd "$DUMMY_REPO"
  git init -q
  git config user.email "test@example.com"
  git config user.name "test"
  echo "export function buildDummyPrompt(specPath) { return 'prompt-for-' + specPath }" > scripts/eval-fixtures/dummy-prompt.js
  git add -A
  git commit -q -m "init"
)

MOCK_AGENT="$WORKDIR/mock-agent.sh"
MOCK_CALL_LOG="$WORKDIR/call.log"
MOCK_RESPONSE_FILE="$WORKDIR/mock-response.json"
cat > "$MOCK_AGENT" <<'MOCK_EOF'
#!/usr/bin/env bash
# WHY: プロンプト本文には改行を含まないためcat単独でappendすると呼び出し回数を
# wc -lで数えられない。1呼び出しにつき1行のマーカーを追記して回数を数えられるようにする。
cat /dev/stdin > /dev/null
echo "called" >> "$MOCK_CALL_LOG"
cat "$MOCK_RESPONSE_FILE"
MOCK_EOF
chmod +x "$MOCK_AGENT"

fail=0
assert_eq() {
  local actual="$1" expected="$2" label="$3"
  if [ "$actual" = "$expected" ]; then
    echo "  OK: $label"
  else
    echo "  NG: $label (expected=$expected actual=$actual)"
    fail=1
  fi
}
assert_contains() {
  local haystack="$1" needle="$2" label="$3"
  if grep -qF -- "$needle" <<<"$haystack"; then
    echo "  OK: $label"
  else
    echo "  NG: $label (expected to find: $needle / actual: $haystack)"
    fail=1
  fi
}

run_eval() {
  set +e
  OUT="$(
    EVAL_WORKFLOW_PROMPTS_REPO_DIR="$DUMMY_REPO" \
    EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR="$FIXTURES_DIR" \
    EVAL_WORKFLOW_PROMPTS_LOCK_DIR="$WORKDIR/lock" \
    EVAL_WORKFLOW_PROMPTS_MAX_CONCURRENT=2 \
    EVAL_WORKFLOW_PROMPTS_AGENT_CMD="$MOCK_AGENT" \
    MOCK_CALL_LOG="$MOCK_CALL_LOG" \
    MOCK_RESPONSE_FILE="$MOCK_RESPONSE_FILE" \
    bash "$SCRIPT" sample 2>"$WORKDIR/stderr.tmp"
  )"
  EXIT_CODE=$?
  ERR="$(cat "$WORKDIR/stderr.tmp")"
  set -e
}

echo "=== scenario 1: 全fixtureが期待通り → exit 0 ==="
rm -f "$MOCK_CALL_LOG"
echo '{ "status": "pass" }' > "$MOCK_RESPONSE_FILE"
run_eval
assert_eq "$EXIT_CODE" "0" "全fixture合格でexit 0"
assert_eq "$(wc -l < "$MOCK_CALL_LOG" | tr -d ' ')" "2" "case-a/case-bそれぞれ1回ずつ、計2回エージェントが呼ばれる"

echo "=== scenario 2: 1件のstatusが期待と不一致 → exit 1、報告に不一致が含まれる ==="
rm -f "$MOCK_CALL_LOG"
echo '{ "status": "blocked" }' > "$FIXTURES_DIR/sample/case-b/expected.json"
echo '{ "status": "pass" }' > "$MOCK_RESPONSE_FILE"
run_eval
assert_eq "$EXIT_CODE" "1" "case-bはblocked期待だがmockはpassを返すため不一致でexit 1"
assert_contains "$OUT" "case-b" "不一致fixtureの名前が報告に含まれる"
echo '{ "status": "pass" }' > "$FIXTURES_DIR/sample/case-b/expected.json"

echo "=== scenario 3: エージェント呼び出し自体が失敗(non-zero exit) → 失敗として報告、スクリプト自体はクラッシュしない ==="
rm -f "$MOCK_CALL_LOG"
cat > "$MOCK_AGENT" <<'MOCK_EOF'
#!/usr/bin/env bash
cat /dev/stdin > /dev/null
exit 1
MOCK_EOF
chmod +x "$MOCK_AGENT"
run_eval
assert_eq "$EXIT_CODE" "1" "エージェント呼び出し失敗時もスクリプトはexit 1で正常終了する(クラッシュしない)"
assert_contains "$OUT" "エージェント実行が失敗" "失敗理由が報告に含まれる"
# 元に戻す
cat > "$MOCK_AGENT" <<'MOCK_EOF'
#!/usr/bin/env bash
# WHY: プロンプト本文には改行を含まないためcat単独でappendすると呼び出し回数を
# wc -lで数えられない。1呼び出しにつき1行のマーカーを追記して回数を数えられるようにする。
cat /dev/stdin > /dev/null
echo "called" >> "$MOCK_CALL_LOG"
cat "$MOCK_RESPONSE_FILE"
MOCK_EOF
chmod +x "$MOCK_AGENT"

echo "=== scenario 4: 同時実行数が上限に達している → サーキットブレーカーでexit 1、エージェントを呼ばない ==="
rm -f "$MOCK_CALL_LOG"
echo '{ "status": "pass" }' > "$MOCK_RESPONSE_FILE"
LOCK_DIR="$WORKDIR/lock-full"
mkdir -p "$LOCK_DIR"
sleep 60 & DUMMY_PID_1=$!
sleep 60 & DUMMY_PID_2=$!
mkdir -p "$LOCK_DIR/$DUMMY_PID_1" "$LOCK_DIR/$DUMMY_PID_2"
set +e
OUT="$(
  EVAL_WORKFLOW_PROMPTS_REPO_DIR="$DUMMY_REPO" \
  EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR="$FIXTURES_DIR" \
  EVAL_WORKFLOW_PROMPTS_LOCK_DIR="$LOCK_DIR" \
  EVAL_WORKFLOW_PROMPTS_MAX_CONCURRENT=2 \
  EVAL_WORKFLOW_PROMPTS_AGENT_CMD="$MOCK_AGENT" \
  MOCK_CALL_LOG="$MOCK_CALL_LOG" \
  MOCK_RESPONSE_FILE="$MOCK_RESPONSE_FILE" \
  bash "$SCRIPT" sample 2>"$WORKDIR/stderr4.tmp"
)"
EXIT_CODE=$?
set -e
kill "$DUMMY_PID_1" "$DUMMY_PID_2" 2>/dev/null || true
wait "$DUMMY_PID_1" "$DUMMY_PID_2" 2>/dev/null || true
assert_eq "$EXIT_CODE" "1" "同時実行数上限時はexit 1"
assert_contains "$OUT$( [ -f "$WORKDIR/stderr4.tmp" ] && cat "$WORKDIR/stderr4.tmp" )" "サーキットブレーカー" "サーキットブレーカーが働いた旨が報告される"
if [ -f "$MOCK_CALL_LOG" ]; then
  echo "  NG: サーキットブレーカー発動時はエージェントを呼ばないはずだが呼び出しログが存在する"
  fail=1
else
  echo "  OK: サーキットブレーカー発動時はエージェントを呼ばない(呼び出しログが作られない)"
fi

echo "=== scenario 5: claude -p呼び出しに--setting-sources \"\"と--no-session-persistenceが付いている(静的確認) ==="
RUN_AGENT_BLOCK="$(awk '/^run_agent\(\)/,/^}/' "$SCRIPT")"
assert_contains "$RUN_AGENT_BLOCK" '--setting-sources ""' "claude -p呼び出しに--setting-sources \"\"が付いている(Stop hook再帰発火防止)"
assert_contains "$RUN_AGENT_BLOCK" '--no-session-persistence' "claude -p呼び出しに--no-session-persistenceが付いている"
# --setting-sources ""は.claude/agents/*.mdのファイル探索によるカスタムagent型解決も無効化して
# しまい、これが無いと`--agent 'implementer' not found`で失敗する(issue #391で実機確認した
# 実バグの再発防止。最終レビュー指摘3)。
assert_contains "$RUN_AGENT_BLOCK" '--agents "$agents_json"' "claude -p呼び出しに--agentsでagent定義が注入されている(--setting-sources \"\"によるカスタムagent型未検出の回避)"
# issue #401: --permission-mode bypassPermissionsが無いと、headless実行では承認者不在のため
# Write/Bashの権限確認が解決されずstatus: failになる(db-implのcase-1-db-changeで実機確認)。
# プロンプトの判定基準とは無関係な理由でstatus不一致になる交絡要因だったため、使い捨てclone
# 前提で全権限を自動承認するようにした。
assert_contains "$RUN_AGENT_BLOCK" '--permission-mode bypassPermissions' "claude -p呼び出しに--permission-mode bypassPermissionsが付いている(headless実行でのWrite/Bash権限確認スタック防止、issue #401)"

echo "=== scenario 6: git cloneが失敗する → 当該fixtureをNGとして継続実行し、全体をabortしない(レビュー指摘1) ==="
rm -f "$MOCK_CALL_LOG"
echo '{ "status": "pass" }' > "$FIXTURES_DIR/sample/case-b/expected.json"
echo '{ "status": "pass" }' > "$MOCK_RESPONSE_FILE"
BROKEN_REPO_DIR="$WORKDIR/no-such-repo"
set +e
OUT="$(
  EVAL_WORKFLOW_PROMPTS_REPO_DIR="$BROKEN_REPO_DIR" \
  EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR="$FIXTURES_DIR" \
  EVAL_WORKFLOW_PROMPTS_LOCK_DIR="$WORKDIR/lock-clone-fail" \
  EVAL_WORKFLOW_PROMPTS_MAX_CONCURRENT=2 \
  EVAL_WORKFLOW_PROMPTS_AGENT_CMD="$MOCK_AGENT" \
  MOCK_CALL_LOG="$MOCK_CALL_LOG" \
  MOCK_RESPONSE_FILE="$MOCK_RESPONSE_FILE" \
  bash "$SCRIPT" sample 2>"$WORKDIR/stderr6.tmp"
)"
EXIT_CODE=$?
ERR="$(cat "$WORKDIR/stderr6.tmp")"
set -e
assert_eq "$EXIT_CODE" "1" "cloneが失敗するfixtureセットはexit 1"
assert_contains "$OUT$ERR" "case-a" "cloneに失敗したcase-aがNGとして報告される(スキップされていない)"
assert_contains "$OUT$ERR" "case-b" "case-aで落ちずcase-bまで継続実行される(全体abortしていない)"
assert_contains "$OUT$ERR" "cloneに失敗しました" "cloneの失敗理由が報告に含まれる"
if [ -f "$MOCK_CALL_LOG" ]; then
  echo "  NG: cloneに失敗した以上エージェントは呼ばれないはずだが呼び出しログが存在する"
  fail=1
else
  echo "  OK: cloneに失敗した場合はエージェントを呼ばない"
fi

echo "=== scenario 7: プロンプト構築(build-eval-prompt.mjs)が失敗する → 当該fixtureをNGとして継続実行(レビュー指摘1) ==="
rm -f "$MOCK_CALL_LOG"
BROKEN_MANIFEST_FIXTURES_DIR="$WORKDIR/fixtures-broken-manifest"
mkdir -p "$BROKEN_MANIFEST_FIXTURES_DIR/sample/case-a" "$BROKEN_MANIFEST_FIXTURES_DIR/sample/case-b"
# WHY: promptFnにdummy-prompt.jsが実際にはexportしていない関数名を指定し、
# build-eval-prompt.mjsが`is not exported`でexit 1する状況を再現する。
cat > "$BROKEN_MANIFEST_FIXTURES_DIR/sample/manifest.json" <<'EOF'
{
  "agentType": "implementer",
  "promptModule": "scripts/eval-fixtures/dummy-prompt.js",
  "promptFn": "thisFunctionDoesNotExist",
  "model": "sonnet",
  "jsonSchema": { "type": "object", "properties": { "status": { "type": "string" } }, "required": ["status"] }
}
EOF
echo "spec-a" > "$BROKEN_MANIFEST_FIXTURES_DIR/sample/case-a/spec.md"
echo '{ "status": "pass" }' > "$BROKEN_MANIFEST_FIXTURES_DIR/sample/case-a/expected.json"
echo "spec-b" > "$BROKEN_MANIFEST_FIXTURES_DIR/sample/case-b/spec.md"
echo '{ "status": "pass" }' > "$BROKEN_MANIFEST_FIXTURES_DIR/sample/case-b/expected.json"
set +e
OUT="$(
  EVAL_WORKFLOW_PROMPTS_REPO_DIR="$DUMMY_REPO" \
  EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR="$BROKEN_MANIFEST_FIXTURES_DIR" \
  EVAL_WORKFLOW_PROMPTS_LOCK_DIR="$WORKDIR/lock-build-fail" \
  EVAL_WORKFLOW_PROMPTS_MAX_CONCURRENT=2 \
  EVAL_WORKFLOW_PROMPTS_AGENT_CMD="$MOCK_AGENT" \
  MOCK_CALL_LOG="$MOCK_CALL_LOG" \
  MOCK_RESPONSE_FILE="$MOCK_RESPONSE_FILE" \
  bash "$SCRIPT" sample 2>"$WORKDIR/stderr7.tmp"
)"
EXIT_CODE=$?
ERR="$(cat "$WORKDIR/stderr7.tmp")"
set -e
assert_eq "$EXIT_CODE" "1" "プロンプト構築が失敗するfixtureセットはexit 1"
assert_contains "$OUT$ERR" "case-a" "構築に失敗したcase-aがNGとして報告される(スキップされていない)"
assert_contains "$OUT$ERR" "case-b" "case-aで落ちずcase-bまで継続実行される(全体abortしていない)"
assert_contains "$OUT$ERR" "プロンプトの構築に失敗しました" "プロンプト構築の失敗理由が報告に含まれる"
if [ -f "$MOCK_CALL_LOG" ]; then
  echo "  NG: プロンプト構築に失敗した以上エージェントは呼ばれないはずだが呼び出しログが存在する"
  fail=1
else
  echo "  OK: プロンプト構築に失敗した場合はエージェントを呼ばない"
fi

echo "=== scenario 8: case-*/ディレクトリが1件もない → 0/0合格の誤ったexit 0にせずexit 1にする(レビュー指摘2) ==="
EMPTY_FIXTURES_DIR="$WORKDIR/fixtures-empty"
mkdir -p "$EMPTY_FIXTURES_DIR/sample"
cat > "$EMPTY_FIXTURES_DIR/sample/manifest.json" <<'EOF'
{
  "agentType": "implementer",
  "promptModule": "scripts/eval-fixtures/dummy-prompt.js",
  "promptFn": "buildDummyPrompt",
  "model": "sonnet",
  "jsonSchema": { "type": "object", "properties": { "status": { "type": "string" } }, "required": ["status"] }
}
EOF
set +e
OUT="$(
  EVAL_WORKFLOW_PROMPTS_REPO_DIR="$DUMMY_REPO" \
  EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR="$EMPTY_FIXTURES_DIR" \
  EVAL_WORKFLOW_PROMPTS_LOCK_DIR="$WORKDIR/lock-empty" \
  EVAL_WORKFLOW_PROMPTS_MAX_CONCURRENT=2 \
  EVAL_WORKFLOW_PROMPTS_AGENT_CMD="$MOCK_AGENT" \
  MOCK_CALL_LOG="$MOCK_CALL_LOG" \
  MOCK_RESPONSE_FILE="$MOCK_RESPONSE_FILE" \
  bash "$SCRIPT" sample 2>"$WORKDIR/stderr8.tmp"
)"
EXIT_CODE=$?
ERR="$(cat "$WORKDIR/stderr8.tmp")"
set -e
assert_eq "$EXIT_CODE" "1" "case-*/が1件も無い場合はexit 1(0/0合格のexit 0にしない)"
assert_contains "$ERR" "case-*/ ディレクトリが1件も見つかりません" "設定ミスを示すエラーメッセージがstderrに出る"

echo "=== scenario 9: タイムアウト時にプロセスグループごとkillする実装になっている(静的確認、issue #391 Task6) ==="
RUN_AGENT_WITH_TIMEOUT_BLOCK="$(awk '/^run_agent_with_timeout\(\)/,/^}/' "$SCRIPT")"
assert_contains "$RUN_AGENT_WITH_TIMEOUT_BLOCK" 'kill -- "-$pid"' "タイムアウト時にプロセスグループ全体をkillする実装になっている(単一PIDのkillに退行するとimplementerの子プロセスが停止せず残る)"

echo "=== scenario 10: 実行完了時に \$REPO_DIR/docs/agents/eval-runs.jsonlへ実行痕跡を追記する(issue #496) ==="
rm -f "$MOCK_CALL_LOG"
rm -f "$DUMMY_REPO/docs/agents/eval-runs.jsonl"
echo '{ "status": "pass" }' > "$MOCK_RESPONSE_FILE"
run_eval
assert_eq "$EXIT_CODE" "0" "全fixture合格でexit 0(前提の再確認)"
EVAL_RUNS_LINE="$(tail -n 1 "$DUMMY_REPO/docs/agents/eval-runs.jsonl" 2>/dev/null || echo "")"
assert_contains "$EVAL_RUNS_LINE" '"script": "eval-workflow-prompts"' "eval-runs.jsonlにscript名が記録される"
assert_contains "$EVAL_RUNS_LINE" '"fixtureSet": "sample"' "eval-runs.jsonlにfixtureSet名が記録される"
# 条件（設計提案 3）: 同じ条件の回どうしでしかばらつきは比べられない
assert_contains "$EVAL_RUNS_LINE" '"workflowsTree"' "プロンプトの木を記録（条件）"
assert_contains "$EVAL_RUNS_LINE" '"elapsedSeconds"' "所要時間を記録"
assert_contains "$EVAL_RUNS_LINE" '"pass": 2, "total": 2' "eval-runs.jsonlに合否件数が記録される"

echo "=== scenario 11: 1件失敗(NG)でも実行完了時にeval-runs.jsonlへ追記される(pass/fail問わず記録) ==="
rm -f "$MOCK_CALL_LOG"
rm -f "$DUMMY_REPO/docs/agents/eval-runs.jsonl"
echo '{ "status": "blocked" }' > "$FIXTURES_DIR/sample/case-b/expected.json"
echo '{ "status": "pass" }' > "$MOCK_RESPONSE_FILE"
run_eval
assert_eq "$EXIT_CODE" "1" "1件不一致でexit 1(前提の再確認)"
EVAL_RUNS_LINE="$(tail -n 1 "$DUMMY_REPO/docs/agents/eval-runs.jsonl" 2>/dev/null || echo "")"
assert_contains "$EVAL_RUNS_LINE" '"pass": 1, "total": 2' "失敗ケースを含んでいてもeval-runs.jsonlへ追記される"
echo '{ "status": "pass" }' > "$FIXTURES_DIR/sample/case-b/expected.json"

echo "=== scenario 11b: エージェントが答えを返さなかった回は eval-runs.jsonl に記録しない（issue #939 / #943） ==="
# WHY(2026-12-08): 認証切れで `claude -p` が 1〜2 秒で落ちた回が `pass: 0, total: 1` として残り、
#      基準値を汚しかけた（2026-11-23）。動いていない回は「不合格」ではない（C-020）。
#      scenario 11（答えが返って不合格 → 記録する）が対照。
ORIGINAL_MOCK_AGENT="$(cat "$MOCK_AGENT")"
# (a) 非ゼロ終了（認証エラー、2.1.337 以降の「検査できなかった」exit 1）
rm -f "$DUMMY_REPO/docs/agents/eval-runs.jsonl"
cat > "$MOCK_AGENT" <<'MOCK_EOF'
#!/usr/bin/env bash
cat /dev/stdin > /dev/null
echo "Failed to authenticate: OAuth session expired" >&2
exit 1
MOCK_EOF
chmod +x "$MOCK_AGENT"
run_eval
assert_eq "$EXIT_CODE" "1" "非ゼロ終了の回は exit 1"
assert_contains "$ERR" "eval-runs.jsonl には記録しません" "記録しない理由を標準エラーに出す"
if [ -e "$DUMMY_REPO/docs/agents/eval-runs.jsonl" ]; then
  echo "  NG: エージェントが非ゼロ終了した回が記録されている: $(cat "$DUMMY_REPO/docs/agents/eval-runs.jsonl")"
  fail=1
else
  echo "  OK: 非ゼロ終了の回は記録されない"
fi
# (b) 終了コードは 0 だが、包みが is_error: true
rm -f "$DUMMY_REPO/docs/agents/eval-runs.jsonl"
cat > "$MOCK_AGENT" <<'MOCK_EOF'
#!/usr/bin/env bash
cat /dev/stdin > /dev/null
echo '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"Failed to authenticate"}'
MOCK_EOF
chmod +x "$MOCK_AGENT"
run_eval
assert_eq "$EXIT_CODE" "1" "is_error: true の回は exit 1"
assert_contains "$OUT" "is_error: true" "is_error で止めたことを報告に出す"
if [ -e "$DUMMY_REPO/docs/agents/eval-runs.jsonl" ]; then
  echo "  NG: is_error: true の回が記録されている: $(cat "$DUMMY_REPO/docs/agents/eval-runs.jsonl")"
  fail=1
else
  echo "  OK: is_error: true の回は記録されない"
fi
# (c) 対照: 包みがあって is_error: false なら今までどおり採点して記録する（止めすぎていない）
rm -f "$DUMMY_REPO/docs/agents/eval-runs.jsonl"
cat > "$MOCK_AGENT" <<'MOCK_EOF'
#!/usr/bin/env bash
cat /dev/stdin > /dev/null
echo '{"type":"result","subtype":"success","is_error":false,"structured_output":{"status":"pass"}}'
MOCK_EOF
chmod +x "$MOCK_AGENT"
run_eval
assert_eq "$EXIT_CODE" "0" "is_error: false の包みは合格として扱う"
assert_contains "$(cat "$DUMMY_REPO/docs/agents/eval-runs.jsonl" 2>/dev/null || echo "")" '"pass": 2, "total": 2' "is_error: false の回は記録される"
# (d) 包みはあるのに is_error が真偽値で読めない（本体側で包みの形が変わった）
# WHY(2026-12-08、/code-review の指摘): (b) の判定は「読めなければエラーではない」側に倒れていた。
#      読めない回は「答えが返ったと確かめられない」ので、同じく記録しない（C-020）。
rm -f "$DUMMY_REPO/docs/agents/eval-runs.jsonl"
cat > "$MOCK_AGENT" <<'MOCK_EOF'
#!/usr/bin/env bash
cat /dev/stdin > /dev/null
echo '{"type":"result","subtype":"error_during_execution","error":true,"result":"Failed to authenticate"}'
MOCK_EOF
chmod +x "$MOCK_AGENT"
run_eval
assert_eq "$EXIT_CODE" "1" "is_error を読めない包みの回は exit 1"
assert_contains "$OUT" "is_error を読めません" "読めなかったことを報告に出す（エラーと決めつけない）"
if [ -e "$DUMMY_REPO/docs/agents/eval-runs.jsonl" ]; then
  echo "  NG: is_error を読めない回が記録されている: $(cat "$DUMMY_REPO/docs/agents/eval-runs.jsonl")"
  fail=1
else
  echo "  OK: is_error を読めない回は記録されない"
fi
printf '%s\n' "$ORIGINAL_MOCK_AGENT" > "$MOCK_AGENT"
chmod +x "$MOCK_AGENT"

echo "=== scenario 12: EVAL_RUNS=2 で同じ fixture を 2 run 回し、run ごとの合格数とノイズ幅を記録する（issue #907） ==="
# WHY(2026-10-24): 1 回の数字で「良くなった」と言うと、モデルの揺れを仕組みの変化と読み違える。
#      run ごとの合格数を別に残し、pass / total は合算（読む側の pass / total が壊れない）
rm -f "$MOCK_CALL_LOG"
rm -f "$DUMMY_REPO/docs/agents/eval-runs.jsonl"
echo '{ "status": "pass" }' > "$MOCK_RESPONSE_FILE"
set +e
OUT="$(
  EVAL_WORKFLOW_PROMPTS_REPO_DIR="$DUMMY_REPO" \
  EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR="$FIXTURES_DIR" \
  EVAL_WORKFLOW_PROMPTS_LOCK_DIR="$WORKDIR/lock" \
  EVAL_WORKFLOW_PROMPTS_AGENT_CMD="$MOCK_AGENT" \
  EVAL_RUNS=2 \
  MOCK_CALL_LOG="$MOCK_CALL_LOG" \
  MOCK_RESPONSE_FILE="$MOCK_RESPONSE_FILE" \
  bash "$SCRIPT" sample 2>/dev/null
)"
EXIT_CODE=$?
set -e
assert_eq "$EXIT_CODE" "0" "2 run とも合格で exit 0"
assert_eq "$(wc -l < "$MOCK_CALL_LOG" | tr -d ' ')" "4" "2 case × 2 run = 4 回エージェントが呼ばれる"
assert_contains "$OUT" "--- run 1/2 ---" "run の区切りを出す"
assert_contains "$OUT" "[run2 case-a] OK" "run 番号を付けて case を出す"
assert_contains "$OUT" "4 / 4 件 合格" "合計は全 run の合算"
assert_contains "$OUT" "run ごと: 2 2" "run ごとの内訳を出す"
EVAL_RUNS_LINE="$(tail -n 1 "$DUMMY_REPO/docs/agents/eval-runs.jsonl" 2>/dev/null || echo "")"
assert_contains "$EVAL_RUNS_LINE" '"pass": 4, "total": 4' "記録の pass / total も合算"
assert_contains "$EVAL_RUNS_LINE" '"runs": 2' "run 数を記録"
assert_contains "$EVAL_RUNS_LINE" '"runPass": [2, 2]' "run ごとの合格数を記録"
assert_contains "$EVAL_RUNS_LINE" '"casePass": {"case-a": 2, "case-b": 2}' "fixture ごとの合格数（全 run の合算）を記録（issue #947）"
assert_contains "$EVAL_RUNS_LINE" '"noiseWidth": 0' "ノイズ幅（最大 − 最小）を記録"
assert_contains "$EVAL_RUNS_LINE" '"split": "train"' "held-out でないセットは train"
# 不正な EVAL_RUNS は走らせる前に止める
set +e
ERR_OUT="$(
  EVAL_WORKFLOW_PROMPTS_REPO_DIR="$DUMMY_REPO" \
  EVAL_WORKFLOW_PROMPTS_FIXTURES_DIR="$FIXTURES_DIR" \
  EVAL_WORKFLOW_PROMPTS_LOCK_DIR="$WORKDIR/lock" \
  EVAL_WORKFLOW_PROMPTS_AGENT_CMD="$MOCK_AGENT" \
  EVAL_RUNS=0 \
  MOCK_CALL_LOG="$MOCK_CALL_LOG" \
  MOCK_RESPONSE_FILE="$MOCK_RESPONSE_FILE" \
  bash "$SCRIPT" sample 2>&1
)"
EXIT_CODE=$?
set -e
assert_eq "$EXIT_CODE" "1" "EVAL_RUNS=0 は exit 1"
assert_contains "$ERR_OUT" "EVAL_RUNS は 1 以上の整数" "理由を出す"

if [ "$fail" -ne 0 ]; then
  echo "FAILED"
  exit 1
fi
echo "ALL PASSED"
