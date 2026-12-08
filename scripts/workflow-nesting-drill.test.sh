#!/usr/bin/env bash
# scripts/workflow-nesting-drill.sh の「記録する／しない」の分岐のテスト。
#
# WHY(2026-12-08、/code-review の指摘): 「対照（1 段）が通らなかった回は記録しない」分岐を
#      足したとき、このスクリプトは本物の `claude -p` を呼ぶのでテストを置けず、`bash -n` だけだった。
#      分岐の条件を書き間違えても気づけない（C-020）。呼び出しを差し替える口
#      （WORKFLOW_NESTING_DRILL_AGENT_CMD）を足し、模擬の応答で 3 通りを確かめる。
#
# 測らないもの: 本物の Workflow の入れ子の上限（それはドリル本体を人が回して測る）。
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRILL="$SCRIPT_DIR/workflow-nesting-drill.sh"

fail=0
ok() { echo "  OK: $1"; }
ng() { echo "  NG: $1"; [ -n "${2:-}" ] && echo "      $2"; fail=1; }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else ng "$3" "期待 [$2] / 実際 [$1]"; fi; }
assert_contains() { if grep -qF -- "$2" <<<"$1"; then ok "$3"; else ng "$3" "期待 $2 / 実際 $1"; fi; }

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
RUNS="$WORKDIR/eval-runs.jsonl"
MOCK="$WORKDIR/mock-agent.sh"

# 模擬の応答。起動する Workflow 名（drill-wrapper = 2 段、drill-router = 1 段）で答えを変える
write_mock() {
  local deep_answer="$1" shallow_answer="$2"
  {
    echo '#!/usr/bin/env bash'
    echo 'case "$1" in'
    echo "  drill-wrapper) echo '${deep_answer}' ;;"
    echo "  *) echo '${shallow_answer}' ;;"
    echo 'esac'
  } > "$MOCK"
  chmod +x "$MOCK"
}

run_drill() {
  rm -f "$RUNS"
  OUT="$(EVAL_RUNS_FILE="$RUNS" WORKFLOW_NESTING_DRILL_AGENT_CMD="$MOCK" bash "$DRILL" 2>&1)"
  EXIT_CODE=$?
}

lines() { if [ -f "$RUNS" ]; then wc -l < "$RUNS" | tr -d ' '; else echo 0; fi; }

echo "=== scenario 1: 期待どおり（2 段は入れ子で失敗・1 段は通る）→ 記録する ==="
write_mock 'status: failed / nesting depth exceeded' 'status: completed / leaf: true'
run_drill
assert_eq "$EXIT_CODE" "0" "exit 0"
assert_eq "$(lines)" "1" "1 行記録される"
assert_contains "$(cat "$RUNS" 2>/dev/null)" '"pass": 2, "total": 2' "2 / 2 として記録"

echo "=== scenario 2: 1 段は通るが 2 段が失敗しない（上限が変わった）→ 不合格として記録する ==="
# 対照: 測れていて期待と違う回は、今までどおり記録に残す（止めすぎていない）
write_mock 'status: completed / leaf: true' 'status: completed / leaf: true'
run_drill
assert_eq "$EXIT_CODE" "1" "exit 1"
assert_eq "$(lines)" "1" "1 行記録される"
assert_contains "$(cat "$RUNS" 2>/dev/null)" '"pass": 0, "total": 2' "0 / 2 として記録"

echo "=== scenario 3: 対照（1 段）も通らない（認証切れなどで動いていない）→ 記録しない ==="
write_mock 'Failed to authenticate: OAuth session expired' 'Failed to authenticate: OAuth session expired'
run_drill
assert_eq "$EXIT_CODE" "1" "exit 1"
assert_contains "$OUT" "eval-runs.jsonl に記録しません" "記録しない理由を出す"
assert_eq "$(lines)" "0" "記録が増えない"

if [ "$fail" -ne 0 ]; then
  echo "FAILED"
  exit 1
fi
echo "ALL PASSED"
