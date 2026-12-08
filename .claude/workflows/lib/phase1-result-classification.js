// docs/agents/agent-result-schema.md 参照。
// Sweep結果（status: 'pass'|'blocked'、またはagent()自体が失敗した場合のnull）を分類する。
// nullは、権限不足・対象コード不在等でagent自身がstatus:'blocked'と自己申告した場合とは異なり、
// エージェント呼び出し自体が致命的エラー・スキップで結果を返せなかったケースを指す
// （Workflowツールの仕様。agent()はretry後の致命的APIエラー・ユーザースキップ時にnullを返す）。
// 従来はnullも`?? '指摘なし'`で丸められ、Sweepが全滅してもfindingCount:0の偽の正常完了に
// 見えていた（issue #521）。
// aidd-phase1.js（Workflow DSL、require不可）にも同一ロジックをインラインで複製している。
// このファイルはvitestでの単体テスト用の正本。

export function describeSweepResult(result) {
  if (result === null) return '(実行失敗: エージェントが結果を返しませんでした。手動で再実行してください)'
  return result.detail ?? '指摘なし'
}

// WHY(issue #954): Sweep のプロンプト（lib/prompts/sweep.js）は detail の 1 行目に `FINDINGS: <件数>` を
//      書かせる。判定が `detail === '指摘なし'` の全文一致のままだと、指示どおりの「指摘なし」
//      （`FINDINGS: 0` で始まる）が一致せず、指摘ありに数えられていた。1 行目の件数を先に読む。
// WHY(行が無いときは全文で見る): FINDINGS 行を書かない返答・行を足す前の記録も読めるようにする。
// WHY(文字列でなければ true): 読めないものを「指摘なし」と読まない（迷ったら指摘ありの側）。
// 限界: 件数は自己申告。`FINDINGS: 0` と書いて本文に指摘を並べた返答は「指摘なし」になる。
export function hasReportedFindings(detail) {
  if (typeof detail !== 'string') return true
  const counted = detail.trimStart().match(/^FINDINGS:\s*(\d+)/)
  if (counted) return Number(counted[1]) > 0
  return detail.trim() !== '指摘なし'
}

export function classifyPhase1Results(results) {
  return {
    findingCount: results.filter(r => r?.status === 'pass' && hasReportedFindings(r?.detail)).length,
    blockedCount: results.filter(r => r?.status === 'blocked').length,
    failedCount:  results.filter(r => r === null).length,
  }
}
