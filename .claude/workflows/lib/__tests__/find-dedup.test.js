import { describe, it, expect } from 'vitest'
import { dedupeFindings } from '../find-dedup.js'

// issue #960: Find の重複除去は「タイトルの先頭 30 字が同じ」で落とす。落とした件数は
// ログに出ていたが、何を落としたかは残らず、先頭が同じ別の指摘が落ちていても後から追えなかった。
// 判定そのものは変えない（変えるかどうかは、落ちた実例が溜まってから決める）。
describe('dedupeFindings', () => {
  it('重複が無ければ全件を残し、dropped は空', () => {
    const findings = [
      { title: '発注数量の上限チェックが無い', lens: 'logic', severity: 'important' },
      { title: '返却日の境界値が未定義', lens: 'data', severity: 'minor' },
    ]
    const { kept, dropped } = dedupeFindings(findings)
    expect(kept).toEqual(findings)
    expect(dropped).toEqual([])
  })

  it('先頭 30 字が同じ指摘は 2 件目以降を落とし、何を落としたかを残す', () => {
    const head = 'あ'.repeat(30)
    const first = { title: `${head}（在庫が負になる）`, lens: 'logic', severity: 'critical', description: 'a' }
    const second = { title: `${head}（監査ログが残らない）`, lens: 'security', severity: 'important', description: 'b' }
    const { kept, dropped } = dedupeFindings([first, second])
    expect(kept).toEqual([first])
    expect(dropped).toEqual([
      {
        title: second.title,
        lens: 'security',
        severity: 'important',
        keptTitle: first.title,
        keptLens: 'logic',
      },
    ])
  })

  it('落とした側のタイトルが残した側と違うことが、記録から分かる', () => {
    // WHY: 「同じ指摘の言い換え」と「先頭が同じだけの別の指摘」を後から見分けられることが目的
    const head = 'RLS ポリシーが facility_id を見ていない問題について、'
    const { dropped } = dedupeFindings([
      { title: `${head}読み取り側`, lens: 'security', severity: 'critical' },
      { title: `${head}書き込み側`, lens: 'data', severity: 'critical' },
    ])
    expect(dropped).toHaveLength(1)
    expect(dropped[0].title).not.toBe(dropped[0].keptTitle)
  })

  it('3 件重なったら 2 件を落とし、どちらも最初に残した 1 件を指す', () => {
    const head = 'x'.repeat(30)
    const { kept, dropped } = dedupeFindings([
      { title: `${head}1`, lens: 'logic', severity: 'minor' },
      { title: `${head}2`, lens: 'ux', severity: 'minor' },
      { title: `${head}3`, lens: 'data', severity: 'minor' },
    ])
    expect(kept).toHaveLength(1)
    expect(dropped.map(d => d.title)).toEqual([`${head}2`, `${head}3`])
    expect(dropped.every(d => d.keptTitle === `${head}1`)).toBe(true)
  })

  it('30 字目までが同じで 31 字目が違っても落ちる／30 字目が違えば残る（判定は従来どおり）', () => {
    const base = 'y'.repeat(29)
    const { kept: k1 } = dedupeFindings([{ title: `${base}A1` }, { title: `${base}A2` }])
    expect(k1).toHaveLength(1)
    const { kept: k2 } = dedupeFindings([{ title: `${base}A` }, { title: `${base}B` }])
    expect(k2).toHaveLength(2)
  })

  it('残す順序は入力の順序のまま（lens の対応付けを崩さない）', () => {
    const findings = [{ title: 'c' }, { title: 'a' }, { title: 'b' }, { title: 'a' }]
    expect(dedupeFindings(findings).kept.map(f => f.title)).toEqual(['c', 'a', 'b'])
  })
})
