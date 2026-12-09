// Find の重複除去（issue #960）。正本はこのファイル。aidd-1-1-deep-task.js は Workflow DSL で
// require できないため同じ関数をインラインで持ち、find-dedup-sync.test.js が一字一句の一致を見る。
//
// WHY: 重複の判定は「タイトルの先頭 30 字が同じ」。先頭が同じで中身が別の指摘も落ちるが、
//      これまでは落とした件数しかログに出ず、何を落としたかは残らなかった。判定を変える前に、
//      まず落としたものを残して、別の指摘が落ちている実例があるかを後から数えられるようにする。
//      **判定そのものは変えていない**（変えると Adversarial Verify に回る件数が動く。issue #796 で
//      Find を締めて recall が 11/17 → 5/17 に落ちた前例があるので、実例を見てから決める）。
//
// 限界:
// - 残るのは落とした側のタイトル・lens・severity と、残した側のタイトル・lens だけ。description は
//   残さない（実行記録が膨らむため）。タイトルが似ていて本文が別、という場合は実行記録の
//   resultPreview か transcript まで見に行く必要がある
// - 「別の指摘が落ちたか」をこの関数は判定しない。記録するだけで、読むのは人
// - title が文字列でない指摘が来ると従来どおり例外になる（FINDING_SCHEMA が title を必須にしている）
export function dedupeFindings(findings) {
  const firstByKey = new Map()
  const kept = []
  const dropped = []
  for (const f of findings) {
    const key = f.title.slice(0, 30)
    const first = firstByKey.get(key)
    if (first) {
      dropped.push({ title: f.title, lens: f.lens, severity: f.severity, keptTitle: first.title, keptLens: first.lens })
      continue
    }
    firstByKey.set(key, f)
    kept.push(f)
  }
  return { kept, dropped }
}
