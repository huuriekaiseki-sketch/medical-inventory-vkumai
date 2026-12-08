import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import path from 'node:path'
import { extractDeclaration } from '../extract-declaration.js'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const WORKFLOW_FILE = path.resolve(__dirname, '../../aidd-phase1.js')
const LIB_FILE = path.resolve(__dirname, '../phase1-result-classification.js')

// aidd-phase1.js（Workflow DSL、require不可）内にインライン複製されたSweep結果分類ロジックが、
// lib/phase1-result-classification.js の正本と一字一句ドリフトしていないかを検証する
// （issue #521。router-risk-sync.test.js / workflow-prompt-sync.test.js と同型のガード）。
const DECLARATIONS = ['describeSweepResult', 'classifyPhase1Results', 'hasReportedFindings']

describe('aidd-phase1.jsのSweep結果分類ロジック同期(issue #521)', () => {
  const workflowSource = readFileSync(WORKFLOW_FILE, 'utf-8')
  const libSource = readFileSync(LIB_FILE, 'utf-8')

  for (const name of DECLARATIONS) {
    it(`${name} がaidd-phase1.jsとlib/phase1-result-classification.jsで一致する`, () => {
      const workflowDecl = extractDeclaration(workflowSource, name)
      const libDecl = extractDeclaration(libSource, name)
      expect(workflowDecl).toBe(libDecl)
    })
  }
})

// issue #954: deep ルートの Sweep ループも同じ判定を使う。片方だけ直すと、同じ返答を
// phase1 は「指摘なし」、deep は「新しい指摘」と読む食い違いが残る。
describe('aidd-1-1-deep-task.jsの「指摘の有無」判定の同期(issue #954)', () => {
  const DEEP_FILE = path.resolve(__dirname, '../../aidd-1-1-deep-task.js')
  const deepSource = readFileSync(DEEP_FILE, 'utf-8')
  const libSource = readFileSync(LIB_FILE, 'utf-8')

  it('hasReportedFindings がaidd-1-1-deep-task.jsとlib/phase1-result-classification.jsで一致する', () => {
    expect(extractDeclaration(deepSource, 'hasReportedFindings')).toBe(extractDeclaration(libSource, 'hasReportedFindings'))
  })

  it('isNew が全文一致（=== \'指摘なし\'）ではなく hasReportedFindings で判定している', () => {
    // WHY: 関数を置いただけで呼んでいない、という形（配線漏れ）を落とす
    const isNewStart = deepSource.indexOf('const isNew = (axis, r) =>')
    expect(isNewStart).toBeGreaterThan(-1)
    const isNewBody = deepSource.slice(isNewStart, isNewStart + 400)
    expect(isNewBody).toContain('hasReportedFindings(r.detail)')
    expect(isNewBody).not.toContain("=== '指摘なし'")
  })
})
