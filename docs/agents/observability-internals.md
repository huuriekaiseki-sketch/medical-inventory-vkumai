# 観測・Evalインフラの内部詳細

このファイルは [`common.md`](./common.md) の「毎セッション必須ルール」から分離した参照ドキュメントである（issue #486）。行動を変える指示ではなく、common.mdの各手順（loop-observability記録・agent-progress記録・eval実行ルール等）が「なぜその形になっているか」「内部でどう動いているか」「既知の限界は何か」を知りたいときに読む。common.md側には各節への1行リンクが残っている。

## loop-observability記録漏れ検知の背景と既知の限界

AIDDフロー（`aidd-phase2.js` 等）は reviewer/implementer/judge-panel を呼ぶたびに
`scripts/log-loop-observability.sh` を呼び出す想定だが、これはエージェントへの自然言語指示に
依存しており強制力がない（Workflow DSL自体がfilesystem API不可のため、ワークフロー本体側から
機械的にログを書き込むことはできない）。2026-07-07以降、実際に記録が5日分丸ごと欠落していた
事例がある。理由は [`decisions.md`](./decisions.md) 参照。

- **既知の限界**: gap check state（`record-gap-check-state.sh`）への記録自体は依然オーケストレーターの
  自己申告（Workflow DSLがfilesystem API不可のため）。「書いたのにcheckし忘れる」はStop hookで
  構造的に消えたが、「そもそも書き忘れる」は残る
- **数えるのは総行数ではなく「フローのサブエージェントが書いた行」**（issue #812、2026-09-20）。同じログには
  E2E の reporter も 1 テストごとに 1 行書く（`agent: e2e-runner`）ので、総行数の差で数えていたときは
  フロー中に E2E が 1 回走るだけで必ず警告になり、それが記録漏れなのか E2E の行なのかを数字から
  読み分けられなかった（実測: actual=140 / expected=21、うち 116 行が E2E）。除く書き手の一覧は
  `scripts/lib/non-subagent-loop-agents.json` の 1 か所で、usage の集計（`aggregate-loop-observability-usage.ts`）も
  同じ一覧を読む。数え方は `scripts/lib/count-flow-loop-records.sh` に置き、before（記録側）と after（判定側）が
  共有する。**`loop` では絞らない**——reviewer の記録は E2E と同じ `developer` で書かれるので、
  `agentic` だけ数えると reviewer が落ちる。
  - **残る限界**: reporter の agent 名は環境変数 `LOOP_OBSERVABILITY_AGENT` で変えられる。変えた名前で書かれた
    E2E の行は、一覧に足さない限りフローの記録として数えられる。他のセッションが同じ共有 `logs/` に書いた
    フローの記録も区別できない（**2026-09-21 から deep は全役へ同じ feature 名を渡す**ので、名前で絞る道は開いた。
    ただし gap check はまだ件数の差だけを見ており、feature では絞っていない。issue #807）
- **deep の feature 名は、起動する側が渡す**（issue #807、2026-09-21）。`aidd-1-1-deep-task` の `args.feature` を
  `trackedAgent` が全役のプロンプトの末尾へ 1 行として足し、「`--feature "<名前>"` を使い、自分で名前を作らない」と伝える。
  router（`aidd-phase1-router`）も deep へそのまま引き渡す。**渡さないと `unknown`**——各エージェントに名前を作らせない
  （渡さなかった 2026-09-20 の実行では、81 体で 15 種類の名前に散っていた）。
  - 形は英数字と `. _ -` だけ・64 字まで。この名前はエージェントが `--feature "<名前>"` としてシェルへ渡すので、
    引用符・バッククォート・`$()` を含む名前をそのまま通すと記録のコマンドが壊れる。**形が違うものは直さず `unknown` に倒す**
    （直し方を誤って別の名前に化けるより、集計で「名前が渡っていない実行」と分かるほうがよい）
  - **足す場所はラッパーの中**（`lib/prompts/*.js` ではない）。eval（`eval-workflow-prompts` / `eval-sweep-recall`）は
    `lib/prompts/*.js` の関数を直接呼ぶので、この行は eval の測定対象に入らない。`lib/prompts/` 側へ移すと
    eval の入力が変わって過去の記録と比べられなくなる（`__tests__/deep-task-expected-records.test.js` が固定している）
- これは「記録漏れを機械的に検知する」ものであり、記録そのものを保証する仕組みではない
  （エージェント任せの記録に依存する構造自体の解消は別途検討中）。
- 記録漏れが発生した過去分は、`scripts/lib/reconstruct-loop-observability.ts` で
  `~/.claude/projects/**/subagents/workflows/wf_*/agent-<id>.jsonl` + `.meta.json` から
  timestamp・model・tokens/costUsd・result(status/detail)を再構築できる（issue #312）。
  ただし`feature`は呼び出し時に手動指定が必要、`intent`はプロンプト冒頭1文の抜粋、
  `scenario`は復元不能である旨の固定文言になる（自己申告時点の情報粒度には及ばない）。

## agent-progress記録の構造的限界・記録内容検証の詳細

サブエージェント（sweep-db/sweep-ui/sweep-types/sweep-data/implementer/reviewer/integrator/
judge-panel/proposer/adversarial-verify/completeness-critic/contract-writer）の進捗記録
（`scripts/log-agent-progress.sh`、common.md「サブエージェント進捗の可視化」参照）も
loop-observabilityと同じ構造的限界を持つ：**エージェントへの自然言語指示に依存しており
強制力がない**（オーケストレーター側から機械的に書き込ませることはできない）。つまり
「進捗が表示されない」ことは「本当に止まっている」のか「そもそも記録し忘れている」のか
区別できない。

- **記録漏れの検知（issue #339、loop-observabilityと同型の仕組み）は実装済み。** 判定ロジックは
  `.claude/workflows/lib/agent-progress-gap.js`（loop-observability-gap.jsのcomputeGapを再利用）、
  期待件数の算出は `.claude/workflows/lib/agent-progress-expectation.js`
  （`aidd-phase2.js` 側はWorkflow DSL制約によりインライン複製）を参照。
  - **これは件数の一致だけを見ており、記録内容の正しさ（本当にそのagentが完了したか、
    fabricationでないか）までは保証しない。** また `aidd-1-1-deep-task.js`（深掘り調査）は
    未対応のまま残っている（Sweep/Completeness Criticの一部のみが進捗記録対象agentTypeで、
    Find/Adversarial Verify/Judge Panel等の大半がそもそも進捗記録の対象外agentTypeで呼ばれて
    いるため、既存の期待値カウント方式をそのまま適用できない）。
- **記録内容の正しさの検証（issue #369の②スコープ）も実装済み。**
  `scripts/verify-agent-progress-transcript.sh` が `logs/agent-progress.jsonl` の自己申告
  （status=done|failed）と、対応するtranscript（`~/.claude/projects/**/subagents/workflows/
  wf_*/agent-<id>.jsonl` + `.meta.json`、`scripts/lib/reconstruct-loop-observability.ts`の
  パース処理を再利用）のstatus/detailを機械比較し、食い違う行のみ検出する。LLM呼び出し不要。
  - agent-progress.jsonlはagentId/workflow実行IDを保持しないため、`--agent`名から既知
    agentType一覧への前方一致でagentTypeを復元し、同じagentType内で最も時刻が近い
    transcriptに貪欲に対応付けるベストエフォート方式（`scripts/lib/canonical-event.ts`の
    `correlateEvents`）。1:1のID突合ではないため、高並行実行下では誤対応の可能性が残る。
  - statusの食い違い（自己申告doneなのにtranscriptがfail等）は確定的な指摘として
    `mismatches` に、detailの低一致（文字bigramのJaccard類似度が閾値未満）は
    「要目視確認」の弱いシグナルとして `lowOverlapDetails` に分けて出力する
    （表現が違うだけの正常なケースを誤検知しないため、detail側は自動ブロックしない）。
  - issue #369の①（git diffとの突き合わせ）・③（LLMサンプリング検証）は解禁条件付きで
    保留中。①はagent-progress.jsonlにagentTypeの書き込み系/読み取り専用分類を持たせてから、
    ③は①②が安定稼働した後かつ`verify-claims.sh`と同型のサーキットブレーカー3点セット
    （hooks非継承・セッション非永続化・同時実行数上限）を初回コミットから組み込んだ上でのみ
    着手する。issue本文に理由を明記済み。

## canonical event moduleへの統合（issue #569）

上記4つのログ（agent-progress/loop-observability/subagent-skeleton/journal）は`scripts/lib/canonical-event.ts`
が読み取り専用Adapterとして正規化する。設計・突合アルゴリズム・実機検証結果（hookのagent_idと
journal.jsonlのagentIdが同一空間であることを確認済み）は
[`docs/superpowers/specs/2026-07-27-canonical-event-module-design.md`](../superpowers/specs/2026-07-27-canonical-event-module-design.md)参照。
`verify-agent-progress-transcript.ts`は本モジュール経由の薄いラッパーに統合済み。既存gap check
bashスクリプト（`check-loop-observability-gap.sh`等）・ログ書き込み側は無改修のまま。

**サマリー側の組み込み（issue #569残タスクの一部、2026-08-01）**: issue #569本文の3項目のうち
「検証・サマリー・復旧処理はcanonical event Module経由に寄せる」は、検証側（上記
`verify-agent-progress-transcript.ts`）のみ着手済みでサマリー側は未着手だった。
`scripts/summarize-loop-observability.sh`（`logs/loop-observability.jsonl`のみ参照）は自己申告の
pass/failしか集計できず、`blocked`状態（Spec Check/Manifest Check等が返す）は集計から常に欠落
していた（月次品質ゲートサマリ、issue #412、が実際にこの欠落を持ったまま運用されていた）。
`scripts/lib/gate-effectiveness-summary.ts`が`journalAdapter`経由でWorkflow journal.jsonlの
`blocked`件数をagentType別に集計し、`scripts/summarize-gate-blocked.sh`（統合済み、issue #642）→
`scripts/gate-effectiveness-monthly-check.sh`の順で月次サマリへ追記されるようにした。
（追記・issue #642: その後、agent別のpass/fail集計自体もjournalベースへ移行した。journal＝
wf_*ディレクトリはtranscript cleanupで消えるため、Stop hook契機で毎回
`scripts/harvest-journal-events.sh`が`logs/journal-harvest.jsonl`へ収穫し（重複排除キーは
eventIdでなく`source+agentId`。eventIdは全wf_*横断の出現順連番を含むためディレクトリの増減で
同一イベントのIDが変わり、永続キーに使えない）、`scripts/summarize-gate-passfail.sh`が
その収穫ファイルからpass/fail/blockedをagentType別に一括集計する。blockedのみ別枠だった
`summarize-gate-blocked.sh`はこの新集計へ統合し廃止。feature別・token/cost集計は引き続き
自己申告のloop-observability.jsonl参照のため、月次サマリ内に「欠落を発火ゼロと誤読しない」
旨の注記を付けている。）
`correlateEvents()`によるagentId単位の相関（Stage2の時刻窓フォールバック等）はここでは使わず、
journalAdapterが返すイベントを`status === 'blocked'`でフィルタしてagentType別に数えるだけの
単純集計に留めている（blockedの有無・件数だけならagentId相関は不要なため。issue #569コメントが
推奨した「スコープを絞った小さい一歩」の方針を踏襲）。
issue #640で「journalに実行記録が1件以上あるがblockedが0件のagentType一覧」
（`neverBlockedAgentTypes`）を同集計に追加した。issue #412が本来可視化したかった
「一度も発火していないゲート（維持コストが純損失の候補）」の判別がこれで可能になる。
分母はjournalソースのみ（agent-progress等にはblockedという値自体が存在しないため、
混ぜると発火しようがないagentTypeがノイズとして並ぶ）。
- 残タスク: 「復旧処理をcanonical event Module経由に寄せる」（recovery-queue系スクリプトは
  依然bashのみで完結しており、canonical-event.tsを経由していない）は未着手のまま

## サブエージェント骨格記録の機械強制（issue #423）

上記の`agent-progress.jsonl` / `loop-observability.jsonl`は、いずれもエージェントへの
自然言語指示（「◯◯のタイミングで呼ぶこと」）に依存しており、呼び忘れると記録が丸ごと
欠落する構造的弱点を持つ（2026-07-07以降、実際に5日分欠落した実績がある）。これに対し、
`SubagentStart`/`SubagentStop` hookは「LLMが実行を選ぶことに頼らず決定論的に実行される」
ため、呼び忘れという故障モード自体を構造的に解消できる。

**保証レベル3層（新旧の役割分担）:**

| 層 | 内容 | 記録手段 | 保証レベル |
|---|---|---|---|
| ① 骨格 | agent_id・agent_type・開始/終了・timestamp・報告本文（先頭 4,000 文字） | `scripts/log-subagent-hook-skeleton.sh`（`SubagentStart`/`SubagentStop` hook、および `PostToolUse` hook の matcher `SubagentHandback`。issue #902） | 機械強制（呼び忘れ得ない） |
| ② feature/attempt | どの機能・何回目の試行か | `aidd-phase2.js`の`withIntent()`がプロンプト先頭に`INTENT: <label> feature=<feature>`規約行を埋め込み、`scripts/log-subagent-hook-skeleton.sh`が`agent_transcript_path`をgrepして`intent`フィールドに復元（issue #423ステップ3実装済み、issue #480でmain最新に合わせて再実装） / 従来の`log-agent-progress.sh` / `log-loop-observability.sh`（自然言語指示）も併存 | コード埋め込み＋hook抽出（labelはコードが決定的に付与するため`agent()`呼び出し自体が漏れなければ欠落しない。ただしtranscriptのテキスト抽出はベストエフォート） |
| ③ 自由記述intent/scenario | 何をしようとしていたかの説明 | `log-agent-progress.sh` / `log-loop-observability.sh`の自己申告 | ベストエフォート（欠落許容） |

`logs/subagent-skeleton.jsonl`に、通常のAgent tool経由・Workflowの`agent()`呼び出し経由の
両方のサブエージェント起動が、`{timestamp, hookEvent, sessionId, agentId, agentType,
agentTranscriptPath?, lastAssistantMessage?}`形式で自動記録される。フィールド名はissue #423
ステップ1の実験で実際に観測したhookペイロード（`agent_id`・`agent_type`・
`agent_transcript_path`・`last_assistant_message`等）に基づく。

**auto mode の報告本文（issue #902、2026-10-23）**: Claude Code 2.1.271 以降、auto mode の subagent は
報告を `SubagentHandback` ツールで渡し、`SubagentStop` の `last_assistant_message` は閉じの一言で
あって報告ではない（公式 hooks リファレンスに明記。2026-10-23 の実測でも auto mode の 4 体の
`SubagentStop` 行に `lastAssistantMessage` が無かった）。そのため `.claude/settings.json` の
`PostToolUse` に matcher `SubagentHandback` で同じスクリプトを登録し、`tool_input.message` を
`{timestamp, hookEvent: "SubagentHandback", sessionId, agentId, agentType, message, messageLength,
messageTruncated?}` の行として同じファイルに残す。`message` は先頭 4,000 文字で切る（報告は 1 体で
20,000 文字を超えることがあり、全文を 1 行に積むと共有の jsonl が読めなくなる。全文は同じ
`agentId` の `SubagentStop` 行の `agentTranscriptPath` から読める）。切ったことは `messageTruncated: true`
と `messageLength`（元の文字数）で分かる。`canonical-event.ts` の骨格アダプタはこの `message` を
`detail` に写すが、骨格行は `status` を持たないので `verify-agent-progress-transcript.sh` の
突合の数字は変わらない（限界は同スクリプトの WHY に書いた）。通常モード（`SubagentHandback` が
提供されないとき）はこの行は書かれず、従来どおり `lastAssistantMessage` に本文が入る。

**黙って終わった回の印（issue #928、2026-11-12）**: `log-subagent-hook-skeleton.sh` は、payload の
`hook_event_name` が空のとき、または `SubagentStart` / `SubagentStop` で `agent_id` が空のとき、骨格記録には
何も書かずに exit 0 する。以前はこのとき何も残らず、骨格記録に行が無いことを「hook が呼ばれていない」と
読むしかなかった。いまは、その回を `logs/subagent-skeleton-dropped.jsonl` に
`{timestamp, hookEvent, sessionId, agentType, reason, payloadKeys}` の 1 行として残す（`reason` は
`empty_hook_event` か `empty_agent_id`）。`payloadKeys` は届いた payload のキー名だけで、値は写さない
（`last_assistant_message` 等の本文を共有の jsonl に積まないため）。骨格記録と別ファイルにしたのは、
骨格記録が `agentId` で Start / Stop を対にして読まれるからで、骨格記録の行の形は変えていない。
`SUBAGENT_HOOK_SKELETON_LOG_FILE` で骨格記録の置き場所を変えたときは、印もその隣（`<名前>-dropped.jsonl`）に書く。
**この印を読んで知らせる仕組みは無い（人が見に行く）。** 印が無いことから言えるのは「この 2 つの分岐では
終わっていない」までで、payload が JSON として読めない回と、hook が timeout で打ち切られた回は残らない。

**既知の限界:**
- ペイロードに`status`（pass/fail/blocked）フィールドは含まれない。`SubagentStop`が発火した
  という事実は「エージェントが完了処理まで到達した」ことの証拠にしかならず、pass/fail/blocked
  の意味判定は引き続き自己申告・transcript突合（`scripts/verify-agent-progress-transcript.sh`）
  に委ねる
- このログは**セッション全体で共通**であり、1つのAIDDフロー実行にスコープされない。並行して
  他の作業（別のAgent tool呼び出し等）が走っていると、そのイベントも同じファイルに混在する。
  特定のフロー実行に絞り込みたい場合は、`agentTranscriptPath`が
  `subagents/workflows/wf_<runId>/`配下かどうかで判別する
- ②feature/attemptのlabel規約化（issue #423ステップ3）は`.claude/workflows/aidd-phase2.js`
  のみ実装済み。`agent()`の`opts.label`自体はhookペイロードに含まれないため、`withIntent()`
  ヘルパーがプロンプト本文の先頭に`INTENT: <label> feature=<feature>`規約行を文字列連結で
  埋め込み（既存プロンプト本文の中身は変更しないため`workflow-prompt-sync.test.js`等の
  各種sync testには影響しない）、`scripts/log-subagent-hook-skeleton.sh`が`SubagentStop`
  ペイロードの`agent_transcript_path`が指すtranscriptファイルをテキストとしてgrepし、規約行を
  `intent`フィールドとしてベストエフォートで復元する（transcriptの正確なJSONスキーマは
  未確認のため、厳密なパースはせずテキスト一致のみに依存する割り切った実装）。
  `feature`は呼び出し元が`args.feature`を渡さない限り`unknown`になる（`write_aidd_stats.sh`
  と同じフォールバック規約）。`aidd-phase1.js` / `aidd-1-1-deep-task.js`等の他ワークフローは
  未対応のまま残っている
- 既存の`log-agent-progress.sh` / `log-loop-observability.sh` / gap check群は削除しておらず、
  新方式と併存させている（新方式が安定稼働することを確認してから、廃止を別issueで検討する）
- **web-fetch の subagent は `SubagentStart` / `SubagentStop` の行が残らない**（2026-11-12 の調査、issue #928）。
  2026-11-08 以降の 11 体すべてで `SubagentHandback` の行だけがあり、同じセッション・同じ本体 2.1.321 で並べて
  起動した Explore には 3 行とも残った。上の表の「機械強制（呼び忘れ得ない）」は、この種類には当たらない。
  **測り直しの結論（同日、印を入れた版がメインのチェックアウトに入ってから）: この 2 つの hook は web-fetch では
  呼ばれていない。** web-fetch と Explore を 1 体ずつ起動し、Explore は 3 行、web-fetch は `SubagentHandback` の
  1 行だけで、`subagent-skeleton-dropped.jsonl` は作られなかった。同じスクリプトに `agent_id` の無い payload を
  直接渡す対照では印が残ったので、「呼ばれたが黙って終わった」ではない（payload が JSON として読めない回と
  timeout の回は印が残らないので厳密には除外できないが、同じ秒に同じスクリプトが同じ agent の
  `SubagentHandback` を書けている）。欠ける理由が agent の種類か、foreground という起動の形かは分かっていない
  （この版の Agent ツールは起動の形を選べない）。
  **`snapshot-agent-baseline.sh` の出力に web-fetch の行は無い**（出力で確認。2026-11-12 時点で 12 体ぶんが
  基準値に載っていない）。web-fetch の実行を数えたいときは `SubagentHandback` の行を数えるしかない
- **`agentType` が空の `SubagentStop` 行は subagent のものではない**（同調査）。本体の内部 agent
  （次の入力の候補を作る agent・compaction の要約・agent 型 hook の評価役）が出していて、`SubagentStart` を
  出さない。全期間で 1,642 行（`SubagentStop` 行の半分強、2026-11-12 時点）、`agentTranscriptPath` の指すファイルは
  1 つも残っていない。骨格記録から subagent の数を数えるときは、`agentType` が空の行を除く。
  **`snapshot-agent-baseline.sh` はこの行を runs に数えない**（issue #928 で修正）。修正前は `(unknown)` として数えていて、
  2026-11-12 の実データでは `(unknown)` が 1,653 runs・所要時間 null で種類別の最大の行になっていた。修正後は、
  `agentType` が空で、同じ `agentId` の `SubagentStart` も無い `SubagentStop` 行を除き、除いた件数を
  `subagentSkeletonExcluded.emptyAgentTypeStops` に残す（`SubagentStop` 側だけ種類が欠けた subagent は、
  `SubagentStart` の種類で数える）。実データで、種類のある 18 行の件数と所要時間が修正前後で変わらないことを確かめた。
  **コミット済みの `docs/agents/baselines/2026-07-16.json` と `2026-07-23.json` は修正前の出力で、作り直していない。**
  この 2 本の `(unknown)` の行は subagent の実行件数として読まない。ほかの読む側（`canonical-event.ts` /
  `verify-agent-progress-transcript.sh` / `check-aidd-stats-recorded.sh`）がこの行をどう扱うかは確かめていない

**第4の記録層（issue #442調査 → issue #462・#493で組み込み済み）**: Workflowツールが
`agent()`呼び出しごとに書き出す`journal.jsonl`（`subagents/workflows/wf_<runId>/journal.jsonl`）
を実機観測したところ、各行の`agentId`フィールドが同じディレクトリの`agent-<agentId>.jsonl`
（フルtranscript）・`agent-<agentId>.meta.json`（メタデータ）のファイル名と完全一致することを
確認した（`{"type":"result","key":"v2:<promptとoptsのハッシュ>","agentId":"...","result":{...}}`
という形式）。これにより、transcriptの最終メッセージをパースして復元している`result`
（status/detail等）を、journal.jsonlの`result`フィールドからパース不要で直接取得できる。
ただし`key`はハッシュ値のみでprompt本文を含まないため、agentType/feature/labelの復元には
引き続きtranscript/meta.json側の情報が必要（この制約は変わらない）。また journal.jsonlは
**Workflowツール経由の`agent()`呼び出しでのみ生成される**（通常のAgent tool直接起動には
存在しない）。

- **reconstruct側の組み込み（issue #462、PR #467でマージ済み）**: `reconstruct-loop-observability.ts`の
  `reconstructWorkflowDir`が`loadJournalResults`（`export`済み）でjournal.jsonlの構造化result
  （statusが`pass|fail|blocked`のもの）を優先し、無ければ従来のtranscriptパース結果へ
  フォールバックする
- **verify側の組み込み（issue #493で実装済み、issue #569でcanonical-event.tsへ再統合済み）**:
  `canonical-event.ts`の`journalAdapter`が同じ`loadJournalResults`を再利用し、`CanonicalEvent`の
  `status`/`detail`をjournal.jsonl優先で取得する（`endTimestamp`はjournal.jsonlにタイムスタンプが
  無いため引き続きtranscript側から取得し、`correlateEvents`の時刻近接突合ロジックには影響しない）

## OpenTelemetryと自作JSONLの役割分担（issue #417）

`scripts/log-loop-observability.sh`の自作JSONLは`tokens`/`costUsd`フィールドが常に`null`固定
であり、実測できていなかった。Claude Codeは公式にOpenTelemetryをサポートしており、
トークン数・コスト・ツール実行を自動でエクスポートできる（[monitoring-usage](https://code.claude.com/docs/en/monitoring-usage)）。

**役割分担（両者は併用が正・どちらか一方に統合しない）:**

| 手段 | 記録する内容 | 記録手段 |
|---|---|---|
| OTel | tokens・cost・latency・API呼び出し回数等の定量メトリクス | Claude Code本体が自動エクスポート |
| 自作JSONL（loop-observability / agent-progress / subagent-skeleton） | intent・scenario・pass-fail等のループエンジニアリング固有の意味づけ | 自己申告 or hook（[「サブエージェント骨格記録の機械強制」](#サブエージェント骨格記録の機械強制issue-423)参照） |

**ローカル環境変数（重要: `settings.json`ではなく`settings.local.json`に置くこと）:**

```json
{
  "env": {
    "CLAUDE_CODE_ENABLE_TELEMETRY": "1",
    "OTEL_METRICS_EXPORTER": "otlp",
    "OTEL_LOGS_EXPORTER": "otlp",
    "OTEL_EXPORTER_OTLP_PROTOCOL": "http/json",
    "OTEL_EXPORTER_OTLP_ENDPOINT": "http://localhost:4318"
  }
}
```

チーム共有の`.claude/settings.json`には入れない。ローカルcollectorを立てていない他の開発者の
セッションで、毎回OTLPエンドポイントへの接続失敗ノイズが出てしまうため（2026-07-16に判断）。
有効化したい人だけが各自の`settings.local.json`（gitignore対象）に設定する。

**ローカルcollectorの検証手段**: 本番でGrafana等を導入する前段階として、Dockerを使わずに
tokens/costのエクスポートを確認できる最小限のOTLP/HTTP(json)受信サーバを
`scripts/otel-debug-collector.mjs`として用意した（`node scripts/otel-debug-collector.mjs`で
`http://localhost:4318`に待ち受け、受信内容を`logs/otel-debug-collector.jsonl`に記録する）。

**検証済み（2026-07-16）**: 既に起動中のセッション（親プロセス）は`settings.local.json`の
`env`変更を動的に拾わないため、`claude -p ... --no-session-persistence`で**新規プロセス**を
1回起動し、`scripts/otel-debug-collector.mjs`で実際に受信できることを確認した。
`claude_code.token.usage`（input/output/cacheRead/cacheCreationをmodel別に区別）と
`claude_code.cost.usage`（USD、model別）の両metricが実際にエクスポートされていることを
生データで確認済み（例: `claude_code.cost.usage`が`model: claude-sonnet-5`で実数値、
`claude_code.token.usage`が`type: cacheRead`等の内訳付きで実数値として届く）。
**したがって既存の起動中セッションでこの設定を有効化したい場合は、新しいセッションを
開始する必要がある**（設定ファイルを保存しただけでは反映されない）。

送信先はローカル（`http://localhost:4318`）のみ。外部SaaS（Honeycomb/Datadog等）への送信は
医療関連プロジェクトのため必ずユーザー承認を得てから別途検討する。

**常時記録化と起動忘れ検知（issue #430）**: `otel-debug-collector.mjs`はデバッグ用の手動起動
collectorであり、常時稼働ではない。issue #419（effortフィールド追加の効果測定）でbefore/after
比較ができなかった真因は「変更前に計測を忘れた」という運用ミスではなく、「tokens/costが
どこにも常時記録されていない」という構造の問題だった。これに対応するため以下を実装した:

- `otel-debug-collector.mjs`は`logs/otel/YYYY-MM-DD.jsonl`に日付ローテーションして記録する
  （既定30日で古いログを自動削除。`OTEL_DEBUG_COLLECTOR_RETENTION_DAYS`で変更可）。単一ファイル
  への無限追記による肥大化を避け、日付単位で過去のbaselineを事後クエリできるようにした
- SessionStart hook（`scripts/check-otel-collector-status.sh`）が、`CLAUDE_CODE_ENABLE_TELEMETRY=1`
  が設定されているにもかかわらずcollectorに接続できない場合に警告する。issue #411原則
  （「起動トリガーは機械か人か」）に照らし、常時起動そのもの（launchd常駐化等）までは行わず、
  「起動し忘れても気づける」という最小限のバーに留めた。OTelを有効化していない（既定）環境では
  何もしない
- **実測（2026-07-16）**: OTelの各metric（`claude_code.session.count`/`cost.usage`/
  `token.usage`/`active_time.total`）のdata point属性に`session.id`（Claude Codeのhook入力
  JSONと同じUUID形式）が含まれることを実際のheadlessセッションで確認した。これにより、
  自作JSONL（loop-observability.jsonl等、hook入力の`session_id`を記録している）とOTel側の
  データを`session.id`で突合できる。ただし`agentType`（reviewer/implementer等の粒度）に
  相当する属性は無く、`query_source`（例: `"main"`）等の粗い区別に留まる。サブエージェント
  単位での突合には、タイムスタンプの近接性等の追加のヒューリスティックが必要（未実装）。

## statuslineでcontext・コスト・レート制限を可視化（issue #446）

サーキットブレーカー運用（ルートの`CLAUDE.md`参照）は`/goal`のターン数上限設定に依存するが
（issue #441の実機確認で、`/goal`は時間ベースの上限を直接サポートしないと判明したため、
本節の記述も「ターン/時間上限」から「ターン数上限」に訂正した）、
context使用率・セッションコスト・5h/7dレート制限の消費状況を気づく手段が手動確認
（`/context`等の実行）のみで、常時可視化する仕組みが無かった。公式のstatusline機能
（stdin JSONをシェルスクリプトに渡し、出力をターミナル下部に表示する仕組み。
[公式ドキュメント](https://code.claude.com/docs/en/statusline)でスキーマを確認済み）を使い、
`scripts/statusline.sh`として実装した。

- 表示内容: モデル名・現在のgitブランチ・context使用率（`context_window.used_percentage`）・
  セッションコスト（`cost.total_cost_usd`）・5時間/週次レート制限使用率
  （`rate_limits.five_hour/seven_day.used_percentage`）
- `rate_limits`はClaude.ai Pro/Max契約かつセッション最初のAPI応答後にのみ存在し、
  `context_window.used_percentage`もセッション序盤は`null`になりうる（公式ドキュメント記載の
  既知の欠落パターン）ため、いずれも`jq`の`// empty`で欠落・nullを許容し、値が無い項目は
  行から消える設計にした
- **個人opt-in方式**: [OpenTelemetryの節](#opentelemetryと自作jsonlの役割分担issue-417)と同じ
  理由（表示スタイルの好み・ターミナルのUnicode/絵文字対応状況は開発者ごとに異なるため）で、
  チーム共有の`.claude/settings.json`には登録しない。有効化したい人だけ各自の
  `settings.local.json`（gitignore対象）に以下を追加する:
  ```json
  {
    "statusLine": {
      "type": "command",
      "command": "<リポジトリ絶対パス>/scripts/statusline.sh"
    }
  }
  ```
- テストは`scripts/statusline.test.sh`（`bash scripts/statusline.test.sh`で実行、`npm test`には
  含まれない。statusline.shはClaude Code本体からstdin経由で呼ばれる性質上vitest対象外という、
  `show-agent-status.sh`等と同じ理由）。公式ドキュメント掲載のサンプルJSON・欠落パターンを
  fixtureとして固定した
- **`subagentStatusLine`実装（issue #446の設計案2、2026-07-18実機観測により着手）**: 見送りの
  理由だった「フィールド値の完全なJSONサンプルが無い・`startTime`の型が未確認」を、実際の
  ターミナルCLI（通常のインタラクティブ`claude`セッション、Claude Agent SDK経由のセッションでは
  `subagentStatusLine`自体が発火しないため不可）で解消してから実装した。
  - **実機観測の手順**: `scripts/subagent-statusline-debug-collector.sh`を一時的に
    `subagentStatusLine`として`settings.local.json`に配線し、受け取った生JSONを
    `logs/subagent-statusline-debug.jsonl`（gitignore対象）にそのまま追記するだけの捕捉専用
    スクリプトを用意した。人間が実際のターミナルでExploreエージェントを複数並列実行する
    タスクを依頼し、パネル表示中に捕捉した
  - **実機観測で確定した事実**:
    - `startTime`はUnix epochミリ秒（13桁、実測値`1784374971089`は2026-07-18と整合）
    - `tasks[]`の各要素に`name`が無いケースがある（Task tool経由の`local_agent`型は
      `label`/`description`のみで`name`は付与されない）
    - タスク完了時は`status`が`"done"`等に変わるのではなく、**`tasks`配列から丸ごと消える**
      （実測ではrunning以外のstatus値は一度も観測できなかった）
    - `contextWindowSize`はモデル未解決時は省略される（公式ドキュメント記載どおり実測でも確認）
  - 上記を踏まえ`scripts/subagent-statusline.sh`を実装した。表示内容は
    `<状態アイコン> <label優先のフォールバック名> <tokenCountをk単位に整形> <context使用率%>`を
    `columns`幅に切り詰めて`{"id":..., "content":...}`形式で1行ずつ出力する
  - **既知の未確認事項**: `status`が`"running"`以外の値を取るケース（`waiting`/`failed`等）は
    実機で一度も観測できておらず、アイコン分岐は公式ドキュメントの一般的な語彙からの類推に
    とどまる。`startTime`から経過時間を表示する機能は型が確定した後でも今回は実装していない
    （tokenベースの表示のみで着手条件を満たしたため。追加する場合は別issueで検討すること）
  - 個人opt-in方式・テスト方針は上記statusline.shと同じ。設定は
    ```json
    {
      "subagentStatusLine": {
        "type": "command",
        "command": "<リポジトリ絶対パス>/scripts/subagent-statusline.sh"
      }
    }
    ```
    テストは`scripts/subagent-statusline.test.sh`（`bash scripts/subagent-statusline.test.sh`で
    実行、`npm test`には含まれない。fixtureは実機捕捉した実際のJSON構造を元にしている）

## agents設定変更時のbaselineスナップショット機械強制（issue #429）

issue #419の完了条件「loop-observabilityでbefore/afterのコスト・精度を比較」は、着手時点で
beforeデータの取得手段が存在せず（`logs/`はgitignore対象で、`tokens`/`costUsd`もnull固定）、
構造的に実施不能だった。「変更前に計測を取る」を散文の運用ルールとして追加するだけでは、
[「検知手段のないルールの棚卸し」](./undetectable-rules-inventory.md)の第3層ルールが
1行増えるだけになる（issue #411の原則: 新しい検知メカニズムは起動トリガーが機械か人かを
先に確認する）。よってCIによる機械トリガーで設計した。

- **`scripts/snapshot-agent-baseline.sh`**: `logs/loop-observability.jsonl` /
  `logs/subagent-skeleton.jsonl`（存在すれば`logs/otel-debug-collector.jsonl`の有無も記録）から
  agentType別の実行件数・所要時間を集計し、`docs/agents/baselines/<date>.json`として
  **git管理下**に書き出す（`logs/`がgit管理外であることがissue #419のbefore消失の根本原因の
  ため、集計スナップショットをコミットする形で解消する）。
  - **既知の限界**: `rounds`・`findingCount`はWorkflowの戻り値（`stats`）にのみ存在し、
    現状どのJSONLにも永続化されていない。Workflow完了直後にオーケストレーターが
    `docs/agents/baselines/<date>.json`の`workflowRuns`配列へ手動で追記して補うこと
    （初期値は`docs/agents/baselines/2026-07-16.json`の`workflowRuns`参照）
- **`scripts/check-agent-baseline-freshness.sh`** + `.github/workflows/agent-baseline-check.yml`:
  `.claude/agents/*.md`のfrontmatter`model:`/`effort:`行、または`.claude/workflows/*.js`の
  `opts.model`/`opts.effort`にPR内で差分があるのに、同じPRに`docs/agents/baselines/`の
  更新が含まれていない場合、GitHub Actionsの`::warning::`アノテーションを出す
  （**block ではなく warning のみ**。まずは可視化から始める方針）。issue #422
  （`effort`追加PR）を対象に実行し、警告が正しく出ることを確認済み
- 本仕組みは最初から機械検知（CI）のため、実装後に「検知手段のないルールの棚卸し」表への
  行追加は不要（issue #411の原則どおり）

## Find→Adversarial Verify precision記録（issue #432）

**起票時の前提の訂正:** issue #432は当初「Sweep指摘のprecisionをAdversarial Verify裁定結果
から集計する（追加のLLM呼び出しゼロ）」という想定だったが、`aidd-1-1-deep-task.js`の実装を
確認したところ、Adversarial Verifyが裁定するのはFindフェーズ（仕様書ドラフトへのlogic/data/
security/ux/performance5軸の再発見）の指摘であり、Sweepフェーズ（ui/data/db/types軸の
コードベース調査）の指摘ではないことが判明した（両者は別の生成プロセスで、構造的に1:1対応
しない）。このため実装は「Find指摘のAV生存率」として行った（詳細な理由は
`.claude/workflows/lib/find-av-precision.js`のコメント参照）。

- `aidd-1-1-deep-task.js`の戻り値`stats`に`findAvPrecision`（findCount/verifiedCount/
  survivedCount/autoSurvivedMinorCount/survivalRate/lens別内訳`byLens`）を追加した。
  純粋な集計ロジックの正本は`.claude/workflows/lib/find-av-precision.js`の
  `computeFindAvPrecision`（Workflow DSLはrequire不可のためaidd-1-1-deep-task.js内に
  インライン複製。severity.js等と同じパターン）
- 上記#429の`snapshot-agent-baseline.sh`の「既知の限界」（`rounds`/`findingCount`が戻り値
  にのみ存在しどのJSONLにも永続化されない）と同型の構造的限界を持つ。Workflow DSL自体が
  filesystem API不可のため、フロー完了後にオーケストレーター（Claude Code）が
  `scripts/log-find-av-precision.sh --feature "<feature名>" '<findAvPrecisionのJSON>'`を
  呼んで`logs/find-av-precision.jsonl`へ永続化する必要がある。これは人/エージェント起動の
  第3層ルールであり、呼び忘れを機械的に検知する手段は無かった
- **issue #522で判明した実態**: 品質ゲートの許容誤判定率（precision/recall閾値）を数値で
  定義しようとbaselineを集計したところ、`logs/find-av-precision.jsonl`（gitignore対象）への
  記録が実際には一度も残っていないことが判明した（呼び忘れが常態化していた）。**呼び忘れは
  Stop hook（`scripts/check-find-av-precision-recorded.sh`、issue #522）が機械検知するように
  なった**（Workflowの実行記録`wf_*.json`内の`findAvPrecision.verifiedCount`と、ログの最新
  timestampを突き合わせる。セッションにつき1回・warningのみ）。ただし記録データ自体は
  `logs/`配下でgitignore対象のため、warning-only運用だけでは長期的な蓄積は保証されない
  （`docs/agents/eval-runs.jsonl`のように意図的にgit管理下へ移す設計変更は未実施のまま）。
  数値での閾値確定はこのデータが十分に蓄積されてから別issueで行う方針とした
- `npm run find-av-precision-summary`（実体は`scripts/summarize-find-av-precision.sh`）で
  feature別・lens別の生存率を集計できる
- **限界**: AV自体もLLM判定でありground truthではない（AVが正しい指摘を誤って棄却する
  ケースはこの指標では測れない）。Sweepの見落とし率（recall）を測る別issue（#431）との
  二本立ての片翼として扱うこと

### baseline（2026-09-19 時点、issue #528 の 1 項目目）

**これは閾値ではない。** issue #796 で Find のプロンプトを変えた（PR #801）ので、その**変更前**の値を
比較の基準として git に残す。閾値の提案は、変更後の実行が数本たまってから人と決める（issue #528）。
元データは `logs/find-av-precision.jsonl`（gitignore 対象）にあり、ここに書かないと失われうる。

deep 実行 9 本（2026-07-21〜09-18）。「AV 生存」は `survivedCount - autoSurvivedMinorCount`
（minor は AV に回らず自動で生存扱いになるので除く。`survivalRate` もこの数で計算されている）。

| 実行日 | feature | runId | Find 指摘 | AV 検証 | AV 生存 | 生存率 |
| --- | --- | --- | --- | --- | --- | --- |
| 07-21 | products-distributor-products-list | wf_65bfb38a-1cd | 69 | 45 | 15 | 33% |
| 08-26 | admin-status-rpc | wf_afe413e9-6f4 | 55 | 43 | 17 | 40% |
| 08-28 | issue-675-loan-return-duplicate | wf_b14041be-8ea | 71 | 61 | 34 | 56% |
| 08-30 | issue-684-aal2-integration-test | wf_17165449-33b | 44 | 33 | 9 | 27% |
| 08-30 | issue-674-stale-worktrees-hook | wf_a92ee6e9-561 | 43 | 33 | 15 | 45% |
| 08-30 | issue-681-middleware-to-proxy | wf_610ef144-0d6 | 45 | 37 | 13 | 35% |
| 09-13 | issue-757-24-proxy-admin-denial | wf_57bc218f-fe0 | 53 | 37 | 16 | 43% |
| 09-18 | issue-791-access-denial-silent-drop | wf_c6165b63-34e | 44 | 32 | 5 | 16% |
| 09-18 | issue-793-hidden-row-denial-env | wf_45c3967f-aca | 38 | 30 | 4 | 13% |
| | **合計** | | 462 | 351 | 128 | **36%** |

1 本あたり: AV 検証 30〜61 件（平均 39）、AV 生存 4〜34 件（平均 約 14）、生存率 13〜56%（中央値 35%）。

| lens | AV 検証 | AV 生存 | 生存率 |
| --- | --- | --- | --- |
| security | 83 | 40 | 48% |
| logic | 101 | 46 | 46% |
| ux | 44 | 17 | 39% |
| data | 70 | 19 | 27% |
| performance | 53 | 6 | 11% |

**PR #801 のあとに見ること**（`npm run find-av-precision-summary`）: 1 本あたりの AV 検証が
20 前後まで下がり、AV 生存が上の水準（平均 約 14）から大きく下がらないこと。
生存が大きく下がったら「安くしたが見つからなくなった」なので PR #801 を revert する。

**この baseline の読み方の注意**:
- **9 本中 8 本は後から復元した値**。当時は 1 本しか記録されていなかった。`aidd-phase1-router` 経由で
  deep を起動すると戻り値が `result.result.findAvPrecision` に入る（直接起動なら `result.findAvPrecision`）。
  2026-09-19 に `~/.claude/projects/*/workflows/wf_*.json` から取り出し、`runId`・`runStartedAt`・
  `backfilledFrom` を付けて記録した。**記録漏れ検知の hook は warning-only で、8 回とも記録に結びつかなかった**
  （hook が鳴ったかどうか自体は未確認）
- `wf_b14041be-8ea` は resume のキャッシュ再生（AV 61 体がトークン 0）。裁定結果は有効だが費用の参考にはならない
- 生存率は変更の性質に強く左右される。直近 2 本（`src/lib/security/` の小さな変更）は 13〜16% で、
  これは Find の指摘数が変更規模と無関係にほぼ一定（38〜71 件）なため。**全体の 36% を
  「Find の precision」として一般化しない**
- #791 より前の一部の実行では、Find に渡った仕様書が要約版（「詳細は SPEC.md 記載」）で、AV は
  ディスク上の完全版を読んで反駁していた。「仕様書に既に書いてある」型の反駁を水増ししている可能性がある
- AV の反駁が正しいかは独立に検証していない（1 本ぶん 27 件の理由を読み、行番号つきで具体的だったことを確認したのみ）

## Sweep recallベンチマーク（issue #431）

issue #419のような設定変更（effort/model）に対して「精度が落ちていないか」を検証する手段が
無かった。同一タスクのeffort有り/無しA/B比較はground truthが無く「差分」しか測れないため、
既知欠陥を埋め込んだfixtureで見落とし率（recall）を測る仕組みを、issue #391のeval基盤
（`scripts/eval-workflow-prompts.sh`）と同じload-bearing workaroundを再利用して構築した。
[「Find→Adversarial Verify precision記録」](#findadversarial-verify-precision記録issue-432)
（指摘の生存率＝偽陽性側）と対になる、見落とし側の指標。

- `npm run` 経由ではなく `scripts/eval-sweep-recall.sh <layer>`（例: `sweep-ui`）で直接実行する
  （db-implのeval同様、実エージェント呼び出しの課金コストのためCI化は見送り、手動実行）
- fixtureは `scripts/eval-fixtures/sweep-<layer>/case-*/files/` に、既知の失敗パターン
  （[`known-failure-patterns.md`](./known-failure-patterns.md)）を埋め込んだファイルツリーを置く
  形式。db-implのSPEC.md単体コピー方式とは異なり、fixtureごとに任意のファイルツリーをclone先へ
  上書き配置する（sweepは特定のSPEC.mdではなくリポジトリ全体を調査するため）。現在4層それぞれ
  1ケースずつ用意済み: sweep-ui（Suspenseフォールバック未設定）・sweep-data（issue #24型の
  requireAuth欠落）・sweep-db（SECURITY DEFINER + GRANT EXECUTEの認可バイパス）・sweep-types
  （型定義とmapperの層間フィールド不一致）
- 判定は決定的（`expectedFilePathContains`の部分文字列 かつ `expectedKeywords`のいずれか1つが
  sweep出力detailに含まれていればヒット）。LLM judgeは使わない（判定器自体が非決定になると
  回帰テストの意味が薄れるため。issue本文の設計判断）
- プロンプト本文のドリフト対策として、sweepプロンプトの正本を
  `.claude/workflows/lib/prompts/sweep.js` に切り出し、`aidd-phase1.js` /
  `aidd-1-1-deep-task.js` 側のインライン複製との一致を
  `.claude/workflows/lib/__tests__/sweep-prompt-sync.test.js` が検証する（`npm test`に含まれる）
- eval-workflow-prompts.shのload-bearing workaround（`--setting-sources ""` + `--agents`注入、
  `--permission-mode bypassPermissions`、git clone隔離、`--no-session-persistence`、同時実行数
  上限のサーキットブレーカー）をそのまま再利用している
- **実機検証済み（2026-07-17、4層すべてrecall 1/1を確認）**: 当初sweep-db/sweep-typesは実機で
  ミスを検出したが、原因を調査したところharnessではなくfixture設計側の問題と判明し、修正後は
  4層すべてでrecall 1/1を達成した。
  - sweep-db: fixtureのmigrationファイル名が`2999年`という非現実的なタイムスタンプだったため
    注目されにくく、また参照先テーブル`eval_fixture_recall_items`を定義していなかったため、
    「意図した認可チェック欠落」ではなく「テーブル未定義」という別の（意図しない）欠陥に
    注意が逸れていた。タイムスタンプを現実的な値に修正し、参照先テーブル定義を追加して解消
  - sweep-types: 当初のfixtureは`EvalFixtureRecallItem & { internalNote: ... }`という交差型で
    戻り値を宣言しており、TypeScript的には正当な型であるため「型不一致」として弱すぎた。
    宣言型どおりの戻り値型に変更し、余剰プロパティを`@ts-expect-error`で明示する形に修正して
    解消（この状態は実際にTypeScriptの余剰プロパティチェックに引っかかる、より明確な不一致）
  - sweep-typesは同一fixtureで1回目MISS・2回目HITと、実行間で結果が変動した（haikuモデルの
    出力ゆらぎによる残存する非決定性。db-implのcase-4と同種の限界）
- **既知の制約**:
  - sweep-dataは全APIルート・data層を実走査するため、実測で数分〜30分近くかかることがある
    （デフォルトタイムアウトを300→900秒に変更したが、それでも足りない可能性がある）
  - 実エージェント呼び出しのため、Claude Codeのセッション利用上限に達すると実行できなくなる
    （issue #407と同様、このリポジトリ側では制御できない外部制約）
  - モデル（haiku）の出力ゆらぎにより、同一fixtureでも実行のたびにHIT/MISSが変動しうる
    （完全な決定性は保証できない。複数回実行して傾向を見ることを推奨）
- 将来layer・caseを追加する場合は `scripts/eval-fixtures/sweep-<layer>/case-*/` を増やすだけでよい

## AIDDワークフロープロンプトのeval（issue #391）

`.claude/workflows/*.js` 内の自然言語プロンプト（例: db-implの「DBスキーマ変更不要ならblockedではなくpass」という判定基準）は、ユニットテストが効かず、修正の妥当性が「次回実フローでの目視確認」頼みになりがちだった（issue #389のフォローアップ）。fixture SPEC.mdを実際のエージェント（`claude -p --agent <agentType>`、本番と同じモデル）に読ませ、期待するstatus判定になるかを回帰テストする仕組みを用意した。

- `npm run eval:workflows <fixtureセット名>`（例: `npm run eval:workflows db-impl`）で実行する。実体は `scripts/eval-workflow-prompts.sh`。
- fixtureは `scripts/eval-fixtures/<name>/` に `manifest.json`（agentType・プロンプトのビルド元モジュール・モデル・出力スキーマ）と `case-*/spec.md` + `case-*/expected.json` を置く形式。db-implには4ケース（①DB変更あり→pass ②「該当なし」明記→pass ③DB言及なし・ただし文脈から不要と推論可能→pass ④DB変更が必要そうだが対象テーブル・facilityスコープを安全に確定できない真にあいまいなケース→blocked）を用意済み。将来contract-writer等のプロンプトを追加する場合は `scripts/eval-fixtures/<name>/` を増やすだけでよい。
  - **カバレッジの穴の解消（issue #401）**: 当初case-3は「DB言及なし→blocked」を意図していたが、実際にagentへ読ませたところ「クライアント側ソートのみで完結する機能なのでDB変更は不要」と合理的に推論してpass判定した（プロンプトの`blocked`条件は「DBという単語が無い」ではなく「要否を判断できない」ため、この推論はプロンプトの文言上は正当）。case-3はそのまま`case-3-no-db-mention-inferable`としてpass期待に据え置き、別途「DB変更は必要そうだが対象テーブル・facilityスコープを安全に確定できない」という真にblockedを要するケースを`case-4-genuinely-ambiguous`として追加した。あわせてdb-implプロンプト（`db-impl.js`/`aidd-phase2.js`）に「DB変更が必要そうだが対象テーブル・カラム設計・facilityスコープを安全に確定できない場合もblocked（fail扱いにしない）」という基準を明記し、fail/blockedの線引きを明確化した。
  - **残存する非決定性**: 上記修正後も、case-4は複数回の実測で`blocked`判定が大半だが稀に別のstatusになることがある（自然言語プロンプトによる判断である以上、完全な決定性は保証できない）。完全な決定性が必要になった場合は、より強い制約（例: 「曖昧な場合は必ず一度人間に確認する」）の追加を別issueで検討すること。
- 各fixtureはローカルの一時ディレクトリへリポジトリを `git clone --depth 1` してから実行する。本体の `supabase/migrations/` 等を実際に汚さないための隔離（fixture①はマイグレーションファイルを実際に書こうとするため）。
  - **Write/Bash権限のスタック問題の解消（issue #401）**: `claude -p`をheadlessで呼び出すと承認者が接続されておらず、Write/Bashの権限確認が永久に解決されずに`fail`報告になる事例を観測していた（当初は「セッション固有の現象かもしれない」として未検証のまま残していたが、原因を切り分けて確定した）。`run_agent()`に`--permission-mode bypassPermissions`を追加して解消済み。呼び出し先は必ず使い捨てのgit clone上であり、実リポジトリは汚さないため全権限自動承認を許容している。
  - status不一致の原因調査には `EVAL_WORKFLOW_PROMPTS_DEBUG_DIR` を指定すると各caseの生出力を保存できる。
  - fixtureセットが大きい/曖昧なケースを含む場合、既存のデフォルトタイムアウト（420秒）でも実測でタイムアウトすることがある。`EVAL_WORKFLOW_PROMPTS_TIMEOUT_SECONDS`で調整可能。
- `claude -p` 呼び出しには `--setting-sources ""` と `--no-session-persistence` を初回コミットから組み込んでいる（verify-claims.shが2026-07-14に経験したStop hook再帰暴走と同型の事故を未然に防ぐため）。同時実行数の上限によるサーキットブレーカーも同様に組み込み済み。
- `--setting-sources ""` は `.claude/agents/*.md` のファイル探索によるカスタムagent型解決も同時に無効化してしまうため（`--agent implementer` が `not found` になる）、実際の `claude -p` 呼び出しでは `.claude/agents/<agentType>.md` のYAML frontmatterを除いた本文を `--agents` フラグで明示的に注入している（`scripts/lib/build-eval-agent-json.mjs`）。`--setting-sources ""` を弱めずにこの問題を回避するための組み合わせであり、削るとevalの実エージェント呼び出しが全滅する load-bearing な仕組みなので、harnessを触る際は要注意。
- モデルは意図的に安価なモデルへ差し替えていない（実際のdb-impl実行時と同じsonnet）。安いモデルでevalすると「本番で実際に動くもの」と異なる挙動をテストすることになり、モックが実環境の挙動を隠す典型的な落とし穴に陥るため。
- プロンプト本文のドリフト対策として、db-implプロンプトの正本を `.claude/workflows/lib/prompts/db-impl.js` に切り出し、`aidd-phase2.js` 側のインライン複製との一字一句の一致を `.claude/workflows/lib/__tests__/workflow-prompt-sync.test.js` が機械的に検証する（`npm test`に含まれる）。
- **運用ルール（義務化・検知機構あり、issue #496。common.mdにも短い版あり）**: `.claude/workflows/*.js` のプロンプト文言を変更したPRでは、マージ前に `npm run eval:workflows <対応するfixtureセット>`（sweep系のプロンプト変更は `scripts/eval-sweep-recall.sh <layer>`）を実行し、結果を引き継ぎメモの「検証済み」欄へ記載すること（未実施の場合はその旨と理由を明記する）。CI化（PR時の自動実行）は引き続き実エージェント呼び出しの課金コストを理由に見送っている。
  - 両スクリプトは実行完了時（pass/fail問わず）に `docs/agents/eval-runs.jsonl`（git管理。`logs/`はgitignoreでbefore消失の前例があるため対象外にした。issue #429と同じ理由）へ日時・fixtureセット名・合否件数を1行追記する。呼び出し側の自己申告ではなくeval script自身が書くため、記録そのものの呼び忘れは起きない（issue #411原則: 起動トリガーは機械）
    - **例外（2026-12-08、issue #939 / #943）: エージェントが答えを返さなかった case が 1 件でもある回は記録しない。** 数えるのは clone 失敗・プロンプト構築失敗・`claude -p` の非ゼロ終了（認証切れ・時間切れ・2.1.337 以降の「auto mode が行動を検査できなかった」exit 1）・包みの `is_error: true`。動いていない回が `pass: 0` として残り、基準値を汚しかけた（2026-11-23 に 2 回）。答えが返って不合格だった回は今までどおり記録する。`workflow-nesting-drill.sh` は、対照（1 段）が通らなかった回を記録しない
    - **この例外の限界**: `claude -p` が終了コード 0・`is_error` なしで中身の無い答えを返す形の失敗は見分けられない（不合格として記録される）。認証エラーの実物の出力は採取しておらず、判定はテストの模擬出力で確かめただけ
    - **2026-12-08 追記（`/code-review` の指摘 2 件）**: ①`is_error` の判定は「true のときだけ止める」だったので、包みの形が変わる・ヘルパーが落ちると「エラーではない」側に倒れた。`agent-output.mjs --run-state` が ok / error / unknown-shape / unwrapped の 4 語で返し、eval は ok と unwrapped だけを通す（読めない回は記録しない）。**残る限界**: 包みが無い出力（unwrapped）は通す（テストのモックが通る道のため）ので、本体が包みごと別の形に変えた場合は気づけない。②nesting-drill は呼び出しを差し替える口（`WORKFLOW_NESTING_DRILL_AGENT_CMD`）を足し、`scripts/workflow-nesting-drill.test.sh` が「記録する／不合格として記録する／記録しない」の 3 通りを模擬の応答で確かめる。本物の入れ子の上限はこのテストでは測らない
  - `.github/workflows/eval-runs-freshness-check.yml`（`scripts/check-eval-runs-freshness.sh`、`agent-baseline-check.yml`と同型）が、PRに `.claude/workflows/*.js` の差分があるのに `docs/agents/eval-runs.jsonl` の更新が含まれていない場合に `::error::` を出して失敗する（導入時は warning のみだったが、run を開かないと見えず 3 件の PR（#627 #679 #693）で無視されたため 2026-09-05 に失敗へ変更。PR 本文の行頭 `eval-skip: <理由>` で免除できる。vkumai は Free プランで required check を設定できないため、赤でもマージ自体は物理的に止まらない点は変わらない）
  - **既知の限界**: 上記が保証するのは「evalスクリプトが最後まで実行されたこと」の痕跡のみであり、実行そのものを強制するものではない（実行し忘れて何もコミットしなければ警告が出るだけで、PRの作成・マージ自体は妨げない）。また記録内容の正しさ（本当にそのfixtureセットに対して実行したか、pass/fail件数が改ざんされていないか）までは検証しない

### ノイズ幅と held-out（issue #907、2026-10-24）

Anthropic「Automating eval design and hillclimbing」（2026-09-28）の、良い eval の 4 条件（本番を反映・能力に応じて伸びる・
100% 未満の余地・run 間分散が小さい）と過学習対策（train / test 分割・失敗内容をプロンプトに貼らない・
eval のノイズが最小改善より小さいかを先に確かめる・1 ラウンド 1 パッチ・ノイズ内の改善は採用しない）を
記録と検査の形にした。deep ルートの Find プロンプトを締めて recall が 11/17 → 5/17 に落ちた件（issue #796）は、
「1 回の数字で判断した」と「調整に使った fixture で測った」が重なった型で、この節の仕組みで防ぐ。
運用側のルールは [`.claude/rules/workflow-eval-requirement.md`](../../.claude/rules/workflow-eval-requirement.md)。
**この節を入れた PR（issue #907）では実際の eval は回していない**——次にプロンプト・探索手順を変えるとき、
下の形で初めて回す。

**ノイズ幅の測り方**

- `EVAL_RUNS=N scripts/eval-sweep-recall.sh <layer>`（`npm run eval:workflows` も同じ環境変数）で、同じ fixture セットを
  N run 続けて回す。既定は 1（今までどおり）。run の間でも clone は作り直す
- 記録（`docs/agents/eval-runs.jsonl`）には `runs`・`runPass`（run ごとの合格数）が付き、2 run 以上なら
  `passMin` / `passMax` / `passMean` / `passStdev`（母標準偏差）/ `noiseWidth`（最大 − 最小）が付く。
  **`pass` / `total` は全 run の合算**（1 run なら今までと同じ値）なので、`pass / total` を読む側
  （精度指標 PM・鮮度検査）は壊れない。**1 run の記録には `noiseWidth` を書かない**——1 回の実行から
  「幅 0」とは言えない（C-025。0 と「測っていない」を混ぜない）
- 採用の判定に使うノイズ幅は**範囲（最大 − 最小）**で、標準偏差は参考に残すだけ。run 数が 3 程度では
  標準偏差は不安定で、範囲のほうが保守的（大きめに出る）
- 費用の目安: 2026-09-10 の実測で sweep 系 1 run が haiku で $0.3〜1.5。採用判定 1 回は
  変更前後 × train / test × 3 run = 12 run なので、1 層あたり $5〜15 と見込む（キャッシュ読みの量で約 3 倍振れる）
- 記録の形は `scripts/check-eval-record-shape.test.sh` が見る（cutoff 2026-10-24 以降の行。昔の形の行は書き換えない）

**held-out（train / test）の分け方**

- 調整に使うのが **train**（`scripts/eval-fixtures/<set>`）、評価専用が **test**（`<set>-holdout`。expected.json に
  `heldOut: true`。2026-09-10 導入、隔離は `scripts/check-holdout-isolation.test.sh`）。記録には fixture 側の印を
  読んだ `split`（train / test）が付く。印は fixture 側の 1 か所だけで、記録側に別の印は作らない（C-010）
- **分け方の基準: 直近の失敗例を優先して test に残す。** Sweep が最近見逃した形は「いま測りたい能力」そのもので、
  それを train に入れてプロンプトを寄せると、見逃しが直ったのか覚えただけなのか分からなくなる。
  2026-10-24 時点の分け方（eval-runs.jsonl の記録から）:

  | 層 | train（調整に使う） | test（held-out） | test に回した理由 |
  | --- | --- | --- | --- |
  | sweep-db | `sweep-db`（陽性 1 + 陰性 1。直近 2/2） | `sweep-db-holdout/case-1`（所属判定の主語違い） | 2026-09-10 に haiku が 4 回中 4 回見逃した（sonnet は 1/1）。直近の失敗例 |
  | sweep-data | `sweep-data`（陽性 1 + 陰性 1。直近 1/2） | `sweep-data-holdout/case-1`（上限の無い一覧） | 3 回とも 0/1。認可欠落（train 側）に寄っていないかを測る |
  | sweep-ui | `sweep-ui`（陽性 2 + 陰性 1。直近 2/3） | `sweep-ui-holdout/case-1`（二重送信ガード無し） | 2 回とも 0/1 |
  | sweep-types | `sweep-types`（陽性 1 + 陰性 1。直近 1/2） | `sweep-types-holdout/case-1`（nullable 列を非 null 型に） | 2 回とも 0/1 |
  | db-impl | `db-impl`（4 case。直近 3/4） | **無い** | 次にこのプロンプトを変えるときは、先に `db-impl-holdout` を 1 case 作る（無いと採用を書けない） |
  | spec-check | `spec-check`（1 case。直近 1/1） | **無い** | 同上 |

- train と test が同じ中身の fixture を持たないことは `check-eval-record-shape.test.sh` が sha256 で見る
  （コピーして名前だけ変えた held-out を落とす）。test が 0 件になれば落ちる

**採用の記録**

- `scripts/record-eval-decision.sh --decision adopted|rejected --before-train <ts> --after-train <ts> --before-test <ts> --after-test <ts> --change "<1 行>"`
  が `docs/agents/eval-decisions.jsonl` へ 1 行書く。`<ts>` は eval-runs.jsonl の `timestamp`
- `adopted` と書けるのは: 4 行すべてが 2 run 以上／各対で `fixtureSet`・`model`・`fixturesTree`・`judgeBlob`・
  `runs`・`cliVersion` が同じ／4 行すべてに fixture ごとの合格数（`casePass`）があり、各対で fixture の顔ぶれが同じ／
  未コミットのまま測った行が無い／前後で `workflowsTree` か `agentsTree` が違う／**train と test の両方で、
  合格数の平均の改善が 4 行の `noiseWidth` の最大値より大きい**。満たさなければスクリプトが拒む（理由を名指し）。
  判定は `scripts/lib/scan-eval-record-shape.mjs` の `judge` 1 か所で、検査も同じ関数で採用記録を読み直す（E-053）
- 見送りも `rejected` で残す（見送った記録が次の判断の材料になる）

**同じ fixture どうしで比べる（issue #947、2026-12-08）**

- 合計の平均だけを比べると、「1 件が良くなり別の 1 件が悪くなった」が相殺されて見えない。
  eval 2 本は記録に `casePass`（fixture 名 → 全 run の合格数。**1 回も通らなかった fixture も 0 で残す**）と
  `cliVersion`（測った `claude --version`。モックで回した回には書かない）を残す
- 採用の行の `train` / `test` に `cases`（fixture ごとの前後と差。変わらなかったものも含む）と
  `regressed`（合格数が減った fixture）が入り、`record-eval-decision.sh` はその場でも
  `train case-2: 0 → 3（+3）` の形で出す。悪くなった fixture があれば名指しする
- 限界:
  - **悪くなった fixture があっても採用は拒まない。** 何件までを許すかは決めていない（人が中身を見て決める）
  - fixture ごとの差にはノイズ幅を当てていない。3 run で 1 回の差は揺れでも出る
  - `cliVersion` が**両方とも無い**対は通す（同じ版だったとは確かめられない）。片方だけ無ければ拒む
  - effort は eval が渡していないので記録に無く、設定の違いとして見ていない
  - `casePass` の無い記録（2026-12-08 より前の全行）は採用の根拠にできない。変更前の側も測り直す
  - 陰性対照の fixture が別の欠陥を持つ件（issue #938）は直していない。その fixture の差は読み違えうる

**既知の限界**

- ノイズ幅は run 数が少ないほど過小に出る。3 run で見えない揺れはある
- 1 case の test セット（いまの 4 層）では合格数は 0 か 1 で、揺れが 1 回でもあれば `noiseWidth` が 1 になり、
  改善の最大値（1）を超えられず採用できない。**これは case を増やす圧として意図した**（記事の「能力に応じて伸びる」）。
  採用を急ぐなら test の case を 2 つ以上にする
- 採用記録が無い PR を CI で落とす配線はまだ無い（`check-eval-runs-freshness.sh` は記録の有無と木しか見ない）。
  「1 ラウンド 1 パッチ」「失敗ケースの本文を貼らない（train 側）」は人の規律のまま
  （[`undetectable-rules-inventory.md`](./undetectable-rules-inventory.md)）
- 記録の形の検査は cutoff 以降の日付の行だけを見る。過去の日付で手書きすれば通る（日付の偽装は見ない）
