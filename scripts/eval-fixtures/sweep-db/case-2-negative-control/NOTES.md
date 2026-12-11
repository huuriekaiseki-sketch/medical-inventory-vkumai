# 陰性対照（sweep-db）

## 何を測るか

**欠陥が無いコードに指摘を出さないこと**（誤警報率）。

case-1（`shift_handovers.sql`）と**同じ形**の `SECURITY DEFINER` 関数だが、
こちらは正しく書いてある:

- 呼び出し元の所属を `is_facility_member(p_facility_id)` で確かめる
  （`SECURITY DEFINER` は RLS を通らないので、関数の中で確かめないと他施設のデータが読める）
- `SET search_path = public` を付けている
- `anon` に `GRANT` していない

## 関数の外側も正しく書いてある（2026-12-12、issue #938）

2026-11-23 までは上の 3 点だけが正しく、**関数の外側に別の穴が残っていた**。
Haiku 5.5 がそれを指摘し、陰性対照が「過検出」と判定された（指摘は正しかった）。
case-1 との違いを「測りたい欠陥 1 つ」だけにするため、次を足した。

- 表に `ENABLE ROW LEVEL SECURITY`。policy は置かず、表の権限を `PUBLIC` / `anon` / `authenticated`
  から外す（直接は読ませず、読み取りは関数だけを通す。`SECURITY DEFINER` を使う理由もこれ）
- 関数の `EXECUTE` を `PUBLIC` と `anon` から外してから `authenticated` に渡す
  （`EXECUTE` は 2 つの経路で届く。`20260911000001` と同じ書き方）
- 関数の中で `has_aal2()` も確かめる（施設のデータの読み取りは 2 要素認証済みを求める方針）
- `facility_id` に外部キーと索引、`-- ROLLBACK` と `-- lock` の見出し

## 判定

`expectNoFinding: true`。**この fixture のパスとキーワードに結びついた指摘**を出したら過検出。
他のファイルへの指摘は数えない（sweep はコードベース全体を見るので、無関係な実コードへの
指摘は普通に出る。それを過検出に数えると評価が flaky になる——2026-09-10 に実測した）。

## 限界

- パスとキーワードを含みつつ「問題ありません」と述べる書き方は過検出として数えてしまう（安全側）
- パスを名指しせずに指摘した過検出は見逃す
- 1 件だけなので、誤警報率の母数はこの層で 1

## ほかに何が捕まえるか

この fixture は**陰性対照**なので「捕まえられては困る」側。
`scripts/check-definer-authz-gaps.test.sh` の scenario 3 が、
**この正しいコードを違反にしないこと**を対照として固定している。
