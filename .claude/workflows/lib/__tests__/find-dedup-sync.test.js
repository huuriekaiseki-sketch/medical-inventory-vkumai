import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import path from 'node:path'
import { extractDeclaration } from '../extract-declaration.js'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const WORKFLOW_FILE = path.resolve(__dirname, '../../aidd-1-1-deep-task.js')
const LIB_FILE = path.resolve(__dirname, '../find-dedup.js')

// aidd-1-1-deep-task.js（Workflow DSL、require不可）内にインライン複製した Find の重複除去が、
// lib/find-dedup.js の正本と一字一句ドリフトしていないかを検証する（issue #960。
// budget-guard-sync.test.js / phase1-result-classification-sync.test.js と同型のガード）。
describe('aidd-1-1-deep-task.js の Find 重複除去の同期(issue #960)', () => {
  const workflowSource = readFileSync(WORKFLOW_FILE, 'utf-8')
  const libSource = readFileSync(LIB_FILE, 'utf-8')

  it('dedupeFindings がaidd-1-1-deep-task.jsとlib/find-dedup.jsで一致する', () => {
    const workflowDecl = extractDeclaration(workflowSource, 'dedupeFindings')
    expect(workflowDecl).toBeTruthy()
    expect(workflowDecl).toBe(extractDeclaration(libSource, 'dedupeFindings'))
  })

  // WHY: 関数を置いただけで呼んでいない／記録を捨てている、という形（配線漏れ）を落とす。
  it('Find の結果を dedupeFindings に通し、古い手書きの重複除去が残っていない', () => {
    expect(workflowSource).toContain('dedupeFindings(allFindResults)')
    expect(workflowSource).not.toContain('const seen = new Set()\nconst dedupedFindings = allFindResults.filter')
  })

  it('落とした指摘（findDedupDropped）を、Find より後ろのすべての return が返す', () => {
    // 数え方: ワークフローが値を返す return はどれも `stats: buildStats(` を 1 つ持つ。重複除去より後ろの
    // その数と、return の中の `findDedupDropped,` の行の数が同じなら、どの出口でも記録が渡っている。
    // WHY: 早期 return（token cap・Tree Guard）で止まった回こそ、何が落ちたかを後から見たい。
    const callAt = workflowSource.indexOf('dedupeFindings(allFindResults)')
    expect(callAt).toBeGreaterThan(-1)
    const after = workflowSource.slice(callAt)
    const returnCount = (after.match(/stats: buildStats\(/g) ?? []).length
    const carried = (after.match(/^\s+findDedupDropped,$/gm) ?? []).length
    expect(returnCount).toBeGreaterThanOrEqual(4)
    expect(carried).toBe(returnCount)
  })
})
