import { describe, it, expect } from 'vitest'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import path from 'node:path'
import { extractDeclaration } from '../extract-declaration.js'

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const LIB_FILE = path.resolve(__dirname, '../budget-guard.js')
const WORKFLOW_FILES = [
  path.resolve(__dirname, '../../aidd-1-1-deep-task.js'),
  path.resolve(__dirname, '../../aidd-phase2.js'),
]

// aidd-1-1-deep-task.js / aidd-phase2.js（Workflow DSL、require不可）内にインライン複製された
// サーキットブレーカー判定（isDefaultCapExceeded）が、lib/budget-guard.js の正本と
// 一字一句ドリフトしていないかを検証する（router-risk-sync.test.js と同型のガード）。
// DEFAULT_TOKEN_CAPの値はworkflowごとに意図的に異なる（deep-task: 2M / phase2: 2.5M）ため
// 同期対象にしない。既存のisBudgetExhaustedはdeep-task側がbudgetをクロージャで参照する
// 適応版のため宣言単位の同期対象外（budget-guard.js冒頭コメント参照）。
//
// 注意: extractDeclarationは宣言後の最初の `{` を本体開始とみなすため、同期対象の関数は
// パラメータに分割代入 `({ ... })` を使ってはならない（引数部分だけが抽出され、本体の
// ドリフトを検知できない偽陰性になる。本テスト導入時のfault injectionで実測済み）。
describe('isDefaultCapExceededのインライン複製同期', () => {
  const libDecl = extractDeclaration(readFileSync(LIB_FILE, 'utf-8'), 'isDefaultCapExceeded')

  for (const file of WORKFLOW_FILES) {
    it(`${path.basename(file)} のisDefaultCapExceededがlib/budget-guard.jsと一致する`, () => {
      const workflowDecl = extractDeclaration(readFileSync(file, 'utf-8'), 'isDefaultCapExceeded')
      expect(workflowDecl).toBe(libDecl)
    })
  }
})

// 上限の検査が「いちばん重い段の後ろ」にもあること（issue #958）。
// WHY: 2026-07〜09 の実行記録 11 回を数えたら、Adversarial Verify の前までの累計は最大 1.66M で
//      上限 2M に届かず、その後の Adversarial Verify だけで 0.99M〜3.04M 使っていた。検査が
//      Adversarial Verify の前までにしか無かったので、合計が 2.9M〜5.4M になっても上限は 1 回も
//      発動しなかった。関数の同期だけ見ていても、この「置き場所の抜け」は見つからない。
// 限界: 見ているのは「2 つの phase() の間に検査の呼び出しがあるか」だけ。その検査が実際に return
//      するかは、blockedAt の集合を照らす graph-manifest-sync.test.js の側で見る。
describe('deep-task の上限検査の位置', () => {
  const source = readFileSync(WORKFLOW_FILES[0], 'utf-8')

  it('Adversarial Verify と Completeness Critic の間に上限の検査がある', () => {
    const start = source.indexOf("phase('Adversarial Verify')")
    const end = source.indexOf("phase('Completeness Critic')", start)
    expect(start).toBeGreaterThan(-1)
    expect(end).toBeGreaterThan(start)
    expect(source.slice(start, end)).toContain('isDefaultCapExceeded(budget, DEFAULT_TOKEN_CAP)')
  })
})
