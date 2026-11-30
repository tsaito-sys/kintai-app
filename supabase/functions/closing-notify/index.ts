// 月の締め「提出の Slack 通知」Edge Function
//
// リクエスト: POST { month: 'YYYY-MM-01' }
//   ・呼び出したユーザー本人の、その月の締めだけを通知できる
//   ・通知するのは状態が提出済（submitted）で、まだ通知していない提出だけ
//     （承認済・差し戻し・取り下げ済は送らない。承認済になった後に未通知で残った分も送らない）
//   ・投稿文の氏名・勤務日数・合計・初めてか再提出かは、ブラウザから受け取らず DB から読む
//   ・送れたら kintai_closing.slack_notified_submitted_at に「通知した提出の submitted_at」を入れる
//     （submitted_at と同じなら通知済。再提出で submitted_at が変わると、自動で未通知に戻る）
//   ・送ってから印を付ける（slack-report と同じ）。ほぼ同時に 2 回呼ぶと 2 回送られることがある
// 成功時: 200 { notified_submitted_at }
//         送れたが印を付けられなかったとき 200 { notified_submitted_at: null, warning }
// 失敗時: 4xx/5xx { error: 画面に出す日本語メッセージ, code: 機械判定用 }
//
// 必要な secret: SLACK_CLOSING_WEBHOOK_URL（締めの通知用の Slack Incoming Webhook の URL）
//   未設定ならエラー（作業報告の SLACK_WEBHOOK_URL には送らない）
//   SUPABASE_URL / SUPABASE_ANON_KEY / SUPABASE_SERVICE_ROLE_KEY は Supabase が自動設定
//
// ※ CORS・slackEscape・slackErrorMessage・fail・json は slack-report/index.ts からのコピー。
//    直すときは両方を直す
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
}

const SLACK_TIMEOUT_MS = 10_000
// 締めの対象は 2026年11月分から（DB の kintai_closing_month_chk と同じ）
const FIRST_MONTH = '2026-11-01'
// 投稿文に入れるアプリの URL（公開の場所を変えたら、ここを直して再デプロイする）
const APP_URL = 'https://tsaito-sys.github.io/kintai-app/'

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: CORS })
  }
  if (req.method !== 'POST') return fail(405, 'method_not_allowed', 'POST で呼び出してください')

  try {
    // ── 1. 呼び出し元の確認（JWT） ──
    const authHeader = req.headers.get('Authorization')
    if (!authHeader) return fail(401, 'unauthorized', 'ログインしてください')

    const caller = createClient(
      Deno.env.get('SUPABASE_URL')!,
      Deno.env.get('SUPABASE_ANON_KEY')!,
      { global: { headers: { Authorization: authHeader } } }
    )
    const { data: { user }, error: authErr } = await caller.auth.getUser()
    if (authErr || !user) return fail(401, 'unauthorized', 'ログインの有効期限が切れています。再ログインしてください')

    // ── 2. 入力 ──
    let body: { month?: unknown }
    try { body = await req.json() } catch { return fail(400, 'bad_request', 'リクエストの形式が不正です') }
    const ym = parseMonth(body?.month)
    if (!ym) return fail(400, 'bad_request', '対象の月が正しくありません')

    const webhookUrl = Deno.env.get('SLACK_CLOSING_WEBHOOK_URL')
    if (!webhookUrl) {
      return fail(500, 'webhook_not_configured', 'Slack の送信先（SLACK_CLOSING_WEBHOOK_URL）が未設定です。管理者に連絡してください')
    }

    // サービスロール（RLS・列権限を通らない）。読み書きは本人の行に限定してから使う
    const admin = createClient(
      Deno.env.get('SUPABASE_URL')!,
      Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
      { auth: { autoRefreshToken: false, persistSession: false } }
    )

    // ── 3. 締め（本人のその月だけ） ──
    const { data: c, error: cErr } = await admin
      .from('kintai_closing')
      .select('id, status, work_days, total_work_min, submitted_at, created_at, slack_notified_submitted_at')
      .eq('user_id', user.id)
      .eq('month', ym.month)
      .maybeSingle()
    if (cErr) return fail(500, 'db_error', '締めの読み込みに失敗しました: ' + cErr.message)
    if (!c) return fail(404, 'not_found', 'この月の締めが見つかりません。画面を読み直してください')
    if (c.status !== 'submitted') {
      return fail(409, 'not_submitted', '提出済（承認待ち）ではないため通知できません。画面を読み直してください')
    }
    if (sameInstant(c.slack_notified_submitted_at, c.submitted_at)) {
      return fail(409, 'already_notified', 'この提出は Slack に通知済みです', { notified_submitted_at: c.slack_notified_submitted_at })
    }

    // ── 4. 初めての提出か再提出か ──
    //   最新の提出の履歴の from_status が NULL なら初めて（差し戻し・取り下げの後は再提出）。
    //   履歴が読めないときは、created_at と submitted_at で決める（初めての提出は同じ値になる）
    let resubmit = !sameInstant(c.created_at, c.submitted_at)
    const { data: log, error: logErr } = await admin
      .from('kintai_closing_log')
      .select('from_status')
      .eq('closing_id', c.id)
      .eq('action', 'submit')
      .order('id', { ascending: false })
      .limit(1)
      .maybeSingle()
    if (logErr) console.error('[closing-notify] log read error', logErr)
    else if (log) resubmit = log.from_status !== null

    // ── 5. 氏名（検証済みの user.id から） ──
    const { data: prof, error: profErr } = await admin
      .from('profiles').select('name').eq('id', user.id).maybeSingle()
    if (profErr) return fail(500, 'db_error', '氏名の読み込みに失敗しました: ' + profErr.message)
    const name = (prof?.name ?? '').trim()
    if (!name) return fail(400, 'no_name', '氏名が未登録です。プロフィールで氏名を登録してください')

    // ── 6. Slack へ送信 ──
    const hours = (Number(c.total_work_min) / 60).toFixed(2)
    const text =
      `― ${slackEscape(name.replace(/\s+/g, ' '))} ―\n` +   // 氏名中の改行などは半角スペース1つに
      `${ym.y}年${ym.m}月分の勤怠を${resubmit ? '再提出' : '提出'}しました。\n` +
      `勤務 ${c.work_days}日・合計 ${hours} h\n` +
      `承認はこちら：${APP_URL}`

    let slackRes: Response
    try {
      slackRes = await fetch(webhookUrl, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ text }),
        signal: AbortSignal.timeout(SLACK_TIMEOUT_MS),
      })
    } catch (e) {
      const timeout = e instanceof DOMException && e.name === 'TimeoutError'
      return fail(502, timeout ? 'slack_timeout' : 'slack_unreachable',
        timeout ? 'Slack が応答しません（タイムアウト）。時間をおいて再度お試しください'
                : 'Slack に接続できませんでした。時間をおいて再度お試しください')
    }
    const slackBody = (await slackRes.text()).trim()
    if (!slackRes.ok) {
      console.error('[closing-notify] Slack error', slackRes.status, slackBody)
      return fail(502, 'slack_error', slackErrorMessage(slackRes.status, slackBody), { slack_status: slackRes.status, slack_body: slackBody })
    }

    // ── 7. 送信できたときだけ、通知した提出の印を付ける ──
    //   送っている間に差し戻し → 再提出が起きたら submitted_at が変わるので、印は付けない（0 行）。
    //   状態は条件にしない（送った直後に承認されても submitted_at は変わらないので、印を付けてよい）。
    //   updated_at は変えない（状態の変化ではないため）
    const { data: upd, error: updErr } = await admin
      .from('kintai_closing')
      .update({ slack_notified_submitted_at: c.submitted_at })
      .eq('id', c.id)
      .eq('user_id', user.id)
      .eq('submitted_at', c.submitted_at)
      .select('slack_notified_submitted_at')
      .maybeSingle()
    if (updErr) {
      // Slack には送れているので 200 で返し、記録できなかったことだけ伝える
      console.error('[closing-notify] update error', updErr)
      return json({ notified_submitted_at: null, warning: 'Slack には送信しましたが、通知済の記録に失敗しました' })
    }
    if (!upd) {
      return json({ notified_submitted_at: null, warning: 'Slack には送信しましたが、送信中に締めの状態が変わったため通知済にしていません' })
    }
    return json({ notified_submitted_at: upd.slack_notified_submitted_at })

  } catch (e) {
    console.error(e)
    return fail(500, 'internal_error', 'サーバーエラー: ' + (e instanceof Error ? e.message : String(e)))
  }
})

// 'YYYY-MM-01' を検証して { month, y, m } に。形式違い・存在しない日付・2026年10月以前は null
function parseMonth(s: unknown) {
  if (typeof s !== 'string') return null
  const r = /^(\d{4})-(\d{2})-01$/.exec(s)
  if (!r) return null
  const y = +r[1], m = +r[2]
  if (m < 1 || m > 12) return null
  if (s < FIRST_MONTH) return null
  return { month: s, y, m }
}

// timestamptz の文字列 2 つが同じ時刻なら true（どちらかが空・不正なら false）
function sameInstant(a: unknown, b: unknown) {
  if (typeof a !== 'string' || typeof b !== 'string') return false
  const ta = Date.parse(a), tb = Date.parse(b)
  if (Number.isNaN(ta) || Number.isNaN(tb)) return false
  // ミリ秒より細かい桁（PostgreSQL はマイクロ秒まで持つ）も比べるため、文字列が同じかも見る
  return a === b || (ta === tb && microPart(a) === microPart(b))
}
function microPart(s: string) {
  return /\.(\d+)/.exec(s)?.[1]?.padEnd(6, '0').slice(0, 6) ?? '000000'
}

// Slack の制御文字（< > &）を無効化する。<!channel> などのメンションやリンク記法も無効になる
function slackEscape(s: string) {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
}

// Incoming Webhook のエラー応答を日本語に
// https://api.slack.com/messaging/webhooks#handling_errors
function slackErrorMessage(status: number, body: string) {
  const map: Record<string, string> = {
    invalid_token:          'Slack の Webhook URL が無効です（URL の誤りか、Webhook が削除されています）',
    no_service:             'Slack の Webhook が無効化または削除されています',
    no_team:                'Slack のワークスペースが見つかりません（Webhook URL を確認してください）',
    team_disabled:          'Slack のワークスペースが無効化されています',
    channel_not_found:      '投稿先の Slack チャンネルが見つかりません',
    channel_is_archived:    '投稿先の Slack チャンネルはアーカイブされています',
    action_prohibited:      'Slack の管理者設定により投稿できません',
    posting_to_general_channel_denied: 'この Slack チャンネルには投稿権限がありません',
    invalid_payload:        'Slack への送信内容が不正です',
    too_many_attachments:   'Slack への送信内容が不正です',
    rate_limited:           'Slack の送信回数制限に達しました。少し待ってから再度お試しください',
  }
  if (status === 429) return map.rate_limited
  return (map[body] ?? `Slack への送信に失敗しました（${status}）`) + (body ? ` [${body}]` : '')
}

function fail(status: number, code: string, error: string, extra: Record<string, unknown> = {}) {
  return json({ error, code, ...extra }, status)
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, 'Content-Type': 'application/json' },
  })
}
