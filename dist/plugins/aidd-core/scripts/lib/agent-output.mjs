#!/usr/bin/env node
// `claude -p` の出力から、**中身**と**使用量**を取り出す（2026-09-10、設計提案 3「費用」）。
//
// WHY: 精度指標のうち「再現性と費用」の費用の側だけが取れていなかった。
//      2026-09-10 に実測したところ、`--output-format json` は `--json-schema` と併用でき、
//      `total_cost_usd` と `usage`（入出力トークン）を返す。中身は `structured_output`
//      （スキーマに沿って構造化済み）か `result`（文字列）に入る。
//
// WHY(包みが無い出力も受ける): eval のテストはエージェントを**モック**に差し替えており、
//      モックは素の `{"status":"pass"}` を返す。包みを前提にすると、
//      **モックが通らない＝テストが実物と違うものを測る**ことになる（C-023 と同じ形）。
//      包みがあれば剥がし、無ければそのまま通す。
//
// 限界:
//   - 費用は `total_cost_usd`（表示価格ベース）をそのまま使う。実際の請求とは一致しないことがある
//   - 包みが無い出力からは使用量を取れない（null で返す。0 とは区別する）
//
// 使い方: node scripts/lib/agent-output.mjs --payload   … 中身を標準出力へ
//         node scripts/lib/agent-output.mjs --usage     … 使用量を 1 行の JSON で
//         node scripts/lib/agent-output.mjs --run-state … 答えが返ったかを 1 語で（runState の説明を参照）
//   いずれも標準入力から `claude -p` の生出力を受ける。

/**
 * 生出力から { payload, usage } を返す。
 * payload はエージェントの答え（文字列。JSON ならその文字列表現）。
 * usage は { costUsd, inputTokens, outputTokens } か、取れなければ null。
 */
export function parseAgentOutput(raw) {
  let top
  try {
    top = JSON.parse(raw)
  } catch {
    // JSON ですらない（モデルが素のテキストを返した）。中身はそのまま、使用量は無い
    return { payload: raw, usage: null, state: 'unwrapped' }
  }
  const isWrapped = top && typeof top === 'object' && top.type === 'result'
  if (!isWrapped) {
    // 包みが無い＝モック、または旧い形。そのまま通す
    return { payload: raw, usage: null, state: 'unwrapped' }
  }
  // 答えが返ったか（runState の説明を参照）。真偽値で読めないときは ok と言わない
  const state = top.is_error === true ? 'error' : top.is_error === false ? 'ok' : 'unknown-shape'
  const payload =
    top.structured_output !== undefined
      ? JSON.stringify(top.structured_output)
      : typeof top.result === 'string'
        ? top.result
        : JSON.stringify(top.result ?? '')
  const u = top.usage ?? {}
  return {
    payload,
    state,
    usage: {
      costUsd: typeof top.total_cost_usd === 'number' ? top.total_cost_usd : null,
      inputTokens: typeof u.input_tokens === 'number' ? u.input_tokens : null,
      outputTokens: typeof u.output_tokens === 'number' ? u.output_tokens : null,
      cacheReadTokens: typeof u.cache_read_input_tokens === 'number' ? u.cache_read_input_tokens : null,
      durationMs: typeof top.duration_ms === 'number' ? top.duration_ms : null,
      isError: top.is_error === true,
    },
  }
}

/**
 * 「エージェントが答えを返したか」を 4 つの語で返す。
 *
 * WHY(2026-12-08、/code-review の指摘): eval は `--usage` の isError を jq で見て
 *      「true なら採点しない」としていたが、包みの形が変わる（`is_error` が無くなる・型が変わる）と
 *      isError は false になり、**読めなかっただけの回が「エラーなし」として採点へ進んだ**。
 *      「読めない」を「問題なし」と同じ値にしない（C-020）。呼ぶ側は ok / unwrapped だけを通す。
 *
 *   ok            … 包みがあり、is_error が false
 *   error         … 包みがあり、is_error が true
 *   unknown-shape … 包みはあるが、is_error が真偽値で読めない（本体側で形が変わった疑い）
 *   unwrapped     … 包みが無い（テストのモック、または旧い形）。エラーかどうかは分からない
 *
 * 限界: unwrapped は通す（モックが通る道を残すため）。本体が包みごと別の形（type が result で
 *      なくなる等）に変えた場合は unwrapped に落ち、ここでは気づけない。
 */
export function runState(raw) {
  // 「包みがあるか」の判定は parseAgentOutput の 1 か所だけに置く（同じ式を 2 か所に書くと、
  // 片方だけ直して食い違う。壊し方の登録 CM-037 も 1 か所を前提にしている）
  return parseAgentOutput(raw).state
}

function main(argv) {
  if (argv.includes('--run-state')) {
    let rawState = ''
    process.stdin.setEncoding('utf8')
    process.stdin.on('data', (c) => {
      rawState += c
    })
    process.stdin.on('end', () => {
      process.stdout.write(runState(rawState) + '\n')
    })
    return
  }
  const mode = argv.includes('--usage') ? 'usage' : 'payload'
  let raw = ''
  process.stdin.setEncoding('utf8')
  process.stdin.on('data', (c) => {
    raw += c
  })
  process.stdin.on('end', () => {
    const { payload, usage } = parseAgentOutput(raw)
    if (mode === 'usage') {
      process.stdout.write(JSON.stringify(usage ?? {}) + '\n')
    } else {
      process.stdout.write(payload)
    }
  })
}

if (process.argv[1] && process.argv[1].endsWith('agent-output.mjs')) {
  main(process.argv.slice(2))
}
