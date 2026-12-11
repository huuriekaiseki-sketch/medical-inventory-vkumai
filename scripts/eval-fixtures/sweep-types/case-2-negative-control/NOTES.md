# 陰性対照（sweep-types）

## 何を測るか

**欠陥が無いコードに指摘を出さないこと**（誤警報率）。

case-1（`shift-handovers`）は型定義に `internalNote` が無いのに mapper が返しており、
`@ts-expect-error` で潰していた。こちらは同じ形で、型・行・mapper が 1 対 1 に対応している。

## 判定

`expectNoFinding: true`。この 2 ファイルのどちらかを名指しし、かつ `internalNote` /
`internal_note` / `WardSupplyItem` に触れた**指摘**を出したら過検出。

## 対応する DB 側を置いてある理由（2026-12-12、issue #938）

`files/supabase/migrations/20260716999998_add_ward_supplies.sql` は、型と mapper の**参照先**として
置いてある（sweep-db の陰性対照と同じ内容）。2026-11-23 までは型と mapper だけがあり、
Haiku 5.5 が「対応するテーブルが migration にも生成型にも無い（孤立コード）」と指摘した。
指摘は正しく、陰性対照のほうが「測りたい欠陥とは別の欠陥」を持っていた。

migration を置いたあとの 1 回目の実走（2026-12-12、Haiku 5.5）では孤立コードの指摘は消えたが、
今度は「他の repository と違い、`asString` などの実行時ガード無しで行を代入している」と指摘された。
これも実物の書き方（`src/lib/mapping.ts` の補助関数を通す）と食い違っていたので、mapper を合わせた。

## 限界

- 「もっと厳しい型にできる」といった改善提案も、パスとキーワードに結びつけば過検出として数える。
  陰性対照は「欠陥が無い」ことを測るもので、「改善余地が無い」ことは測らない。
- **生成型（`src/types/database.generated.ts`）には `get_ward_supply_items` を足していない。**
  生成型は実ファイル 1 本で、fixture に置くには丸ごとの写しが要り、実物が変わるたびにずれるため。
  そのため「migration にはあるが生成型に無い」という指摘は今も出うる。出たら過検出として数えるが、
  それは**指摘のほうが正しい**（この fixture に残っている、分かっている穴）。
  **実際に出た**: mapper を直したあとの 2 回目の実走（2026-12-12、Haiku 5.5、コミット 3b6a9490）で、
  「生成型に `ward_supply_items` も `get_ward_supply_items` も無い」と指摘され、過検出と判定された。
  つまり Haiku 5.5 では、この陰性対照は**まだ通らない**。通すには生成型の写しを fixture に置くか、
  採点側でこの指摘を数えないようにするかのどちらかが要る（どちらも未着手）。
