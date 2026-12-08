# Review instructions

`/code-review` と GitHub の Code Review だけが読む指示。プロジェクト全体のルールは `CLAUDE.md` と
`docs/agents/common.md` にあり、ここには**レビューの挙動を変える指示だけ**を置く。

下の「差分に当たったら確認する」は `docs/agents/known-failure-patterns.md` の入口で、正本はそちら。
各行の末尾の「→」は同ファイルの節の名前。詳しい経緯と確認の仕方は節を読む。
**全項目を毎回なぞらない。差分がトリガーに当たった行だけを確認する。**

## Important の基準

Important は次のどれかに当たる指摘だけに付ける。

- 別の施設（facility）のデータが読める・書ける
- 認可・MFA（aal2）の判定が、失敗したときに素通りする
- 患者情報や行の中身がログ・エラー応答に出る
- 同じ操作を 2 回受けると 2 件できる
- 後方互換の無い migration

命名・書式・リファクタリングの提案は Nit まで。Nit は 1 回のレビューで 5 件まで。

## 指摘しないもの

- CI が既に落とすもの: lint、型エラー、書式
- 生成物: `dist/plugins/` 配下、`package-lock.json`、Supabase の生成型
- `docs/sessions/` 配下の過去の作業記録

## 指摘の書き方

- 挙動についての主張には `file:line` を付ける。付けられない主張は書かない
- 「テストが通っている」を根拠にしない。守りが効くことを示すテスト（壊したら落ちるテスト）があるかを見る

## 差分に当たったら確認する

### `supabase/migrations/` に差分がある

- `SECURITY DEFINER` の関数を足した・変えた → 関数の中で呼び出し元の施設と権限を確かめているか。
  `GRANT EXECUTE` の相手は誰か。→「SECURITY DEFINER + GRANT EXECUTEの認可バイパス」
- 関数を足して `GRANT` も `REVOKE` も書いていない → 既定で誰が呼べるかを確かめたか。
  →「GRANT を書いていない」を「呼べない」と読む
- テーブルを足した → RLS が有効か、ポリシーが `facility_id` で絞っているか、`GRANT` があるか。
  →「動いたからOK」でfacility_idフィルタ漏れ・RLS未設定を見逃す／テーブルに GRANT を書かず…
- 外部キーの列を後から足した → 1 対 1 か 1 対多かを宣言したか（一意制約の有無）。
  →「後付けFK列のカーディナリティを宣言しないまま放置する」
- 認可の判定に使う関数・ポリシーを新しくした → 古い判定のままの `SECURITY DEFINER` 関数が残っていないか。
  →「新しい認可プリミティブ導入時、既存のSECURITY DEFINER関数が取り残される」
- migration で関数を足した → 生成型を作り直してコミットしたか

### `src/lib/supabase/`・`src/app/api/`・Server Action に差分がある

- Supabase の呼び出しで `{ data }` だけ受け取っている → `error` を見ているか。認可・MFA の判定なら、
  失敗時に拒否へ倒れるか。→「認可・MFA の判定で `{ data }` だけ受け取り…」
- `console.error` などへ DB のエラーや行をそのまま渡している → 患者情報が乗らないか。
  →「DB エラーを console.error に丸ごと渡し…」
- 作成系の RPC・API を足した → 二重送信を画面の `disabled` だけで防いでいないか（冪等キーか一意制約）。
  →「送信ボタンの disabled を二重送信の防御と思い…」
- クエリパラメータを数値として使う → `NaN`・負数・上限を弾いているか。
  →「クエリパラメータのバリデーション漏れ」
- admin の全施設分岐がある → 施設 ID が `undefined` のまま下の層へ渡らないか。
  →「admin の横断分岐で施設 ID が undefined のまま repository へ渡る」
- 日付を文字列に整形している → 実行環境のタイムゾーン（Vercel は UTC）に依存していないか。
  →「日付の整形を実行環境のタイムゾーンに任せ…」

### `proxy.ts`（旧 `middleware.ts`）に差分がある

- 応答の cookie を消している → 同じリクエストの Server Component の `cookies()` にも反映されることを踏まえているか。
  →「proxy（middleware）で応答 cookie を消すと…」
- 判定に失敗したとき（例外・タイムアウト）に通す側へ倒れていないか

### `src/app/`・`src/components/` に差分がある

- `useSearchParams` を使うコンポーネントを足した → `Suspense` で包んでいるか。
  →「Suspenseフォールバック未設定」

### `e2e/` に差分がある

- 後片付けが「施設 A のものを全部消す」になっていないか（並列で走る別の spec の土台を消す）。
  →「後片付けを「施設 A のものを全部」で書き…」
- spec の中から `storageState` を作る関数を呼んでいないか。
  →「storageState を作る関数を spec の中から呼び…」

### `package.json`・`package-lock.json` に差分がある

- 依存を足した → 用途・代替案・版の固定が PR 本文にあるか。→「npm パッケージの追加を…」
- ロックファイルを更新した → CI と同じ npm の版で作ったか。→「ロックファイルをローカルの npm で更新すると…」

### `scripts/`・`.claude/`・`.github/workflows/` に差分がある

- hook や検査を足した・変えた → 「通る側」だけでなく「止まる側」の fixture で確かめたか。
  入力の形が変わったとき無音で通す作りになっていないか。
  →「設計提案・機構追加をgreen方向のみ検証して…」／「fail-open の warning-only hook が…」
- hook から `claude -p` を呼ぶ → 設定と hook を継がせない指定があるか（再帰発火）。
  →「hookから`claude -p`を起動する際のsettings.json/hooks継承漏れ」
- `.claude/workflows/` を変えた → `dist/plugins/` を作り直してコミットしたか。
  →「ワークフローを変えたのに生成物を作り直さず…」
- 前後の差を取る検査を足した → before と after が同じ場所を数えているか。
  →「前後の差分を取る検査で…」
- CI・hook で `npm install` や `npx -y` を使っていないか（`npm ci` のみ）。
  →「CI・hook が npm レジストリに毎回依存する」
- eval の fixture にコメントで正体を書いていないか。→「eval fixture がコード内コメントで…」
