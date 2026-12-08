import { describe, it, expect } from 'vitest'
import { describeSweepResult, classifyPhase1Results, hasReportedFindings } from '../phase1-result-classification.js'

// issue #954: Sweep のプロンプトは detail の 1 行目に `FINDINGS: <件数>` を書かせる。
// 判定が `detail === '指摘なし'` の全文一致のままだと、指示どおりの「指摘なし」が指摘ありに数えられる。
describe('hasReportedFindings（issue #954）', () => {
  it('プロンプトどおりの「指摘なし」（1 行目 FINDINGS: 0）は指摘なし', () => {
    expect(hasReportedFindings('FINDINGS: 0\n指摘なし')).toBe(false)
  })

  it('FINDINGS: 0 だけの返答も指摘なし', () => {
    expect(hasReportedFindings('FINDINGS: 0')).toBe(false)
  })

  it('1 行目の件数が 1 以上なら指摘あり', () => {
    expect(hasReportedFindings('FINDINGS: 2\n- RLS が無い\n- 型が合わない')).toBe(true)
  })

  it('前後の空白・コロンの後の空白の有無は問わない', () => {
    expect(hasReportedFindings('  FINDINGS:0\n指摘なし')).toBe(false)
    expect(hasReportedFindings('\nFINDINGS:  3\n本文')).toBe(true)
  })

  it('FINDINGS 行が無い返答は今までどおり全文で見る（「指摘なし」だけなら指摘なし）', () => {
    expect(hasReportedFindings('指摘なし')).toBe(false)
    expect(hasReportedFindings(' 指摘なし\n')).toBe(false)
    expect(hasReportedFindings('型不整合が1件あります')).toBe(true)
  })

  it('本文の途中にある FINDINGS: 0 は件数の行として読まない（1 行目だけを見る）', () => {
    expect(hasReportedFindings('RLS が無い\nFINDINGS: 0')).toBe(true)
  })

  it('detail が文字列でないときは指摘ありに倒す（読めないものを「指摘なし」と読まない）', () => {
    expect(hasReportedFindings(undefined)).toBe(true)
    expect(hasReportedFindings(null)).toBe(true)
  })
})

describe('describeSweepResult', () => {
  it('null（agent()自体の実行失敗）は実行失敗の文言を返す', () => {
    expect(describeSweepResult(null)).toBe('(実行失敗: エージェントが結果を返しませんでした。手動で再実行してください)')
  })

  it('detailが「指摘なし」ならそのまま返す', () => {
    expect(describeSweepResult({ status: 'pass', detail: '指摘なし' })).toBe('指摘なし')
  })

  it('detailに指摘本文があればそのまま返す', () => {
    expect(describeSweepResult({ status: 'pass', detail: '型不整合が1件あります' })).toBe('型不整合が1件あります')
  })

  it('status:blocked（agent自身の自己申告）でもdetailをそのまま返す（実行失敗とは区別する）', () => {
    expect(describeSweepResult({ status: 'blocked', detail: '対象コードが存在しません' })).toBe('対象コードが存在しません')
  })
})

describe('classifyPhase1Results', () => {
  it('全結果がpassかつ指摘ありならfindingCountに計上される', () => {
    const results = [
      { status: 'pass', detail: 'UI指摘' },
      { status: 'pass', detail: '指摘なし' },
      { status: 'pass', detail: 'DB指摘' },
      { status: 'pass', detail: '指摘なし' },
    ]
    expect(classifyPhase1Results(results)).toEqual({ findingCount: 2, blockedCount: 0, failedCount: 0 })
  })

  it('issue #954: プロンプトどおりの形（1 行目 FINDINGS: N）で返った結果を件数で数える', () => {
    const results = [
      { status: 'pass', detail: 'FINDINGS: 1\n- UI指摘' },
      { status: 'pass', detail: 'FINDINGS: 0\n指摘なし' },
      { status: 'pass', detail: 'FINDINGS: 0\n指摘なし' },
      { status: 'pass', detail: 'FINDINGS: 0\n指摘なし' },
    ]
    expect(classifyPhase1Results(results)).toEqual({ findingCount: 1, blockedCount: 0, failedCount: 0 })
  })

  it('status:blockedはblockedCountに計上され、findingCountには計上されない', () => {
    const results = [
      { status: 'blocked', detail: '対象コードなし' },
      { status: 'pass', detail: '指摘なし' },
    ]
    expect(classifyPhase1Results(results)).toEqual({ findingCount: 0, blockedCount: 1, failedCount: 0 })
  })

  it('issue #521: nullはfailedCountに計上され、blockedCount・findingCountのどちらにも計上されない', () => {
    const results = [null, { status: 'pass', detail: '指摘なし' }]
    expect(classifyPhase1Results(results)).toEqual({ findingCount: 0, blockedCount: 0, failedCount: 1 })
  })

  it('issue #521: 4体全滅(全てnull)でもfindingCount:0を装わずfailedCountで実態を表す', () => {
    const results = [null, null, null, null]
    expect(classifyPhase1Results(results)).toEqual({ findingCount: 0, blockedCount: 0, failedCount: 4 })
  })

  it('pass/blocked/failed/指摘ありが混在するケース', () => {
    const results = [
      { status: 'pass', detail: 'UI指摘' },
      { status: 'blocked', detail: '権限不足' },
      null,
      { status: 'pass', detail: '指摘なし' },
    ]
    expect(classifyPhase1Results(results)).toEqual({ findingCount: 1, blockedCount: 1, failedCount: 1 })
  })
})
