/*
 * connect/src/index.js: the StellaXafe Google connector, at
 * connect.stellaxafe.com.
 *
 * Why: Anthony, 2026-12-01. One Google app (StellaXafe's) serves every
 * hospital's monthly Drive copy. Each hospital runs on its own Cloudflare
 * account, so without a middle piece every new hospital would need the
 * Google key copied into its Cloudflare, its GitHub, and its own address
 * added in Google. This is that middle piece: the Google key lives here,
 * once. Google has one return address, /drive/callback, and it never changes.
 *
 * How (three doors):
 *   GET  /drive/start?return=<hospital app address>&code=<one time code>
 *        Sends the admin's browser to Google. The hospital address must be in
 *        ALLOWED_RETURNS, or nothing happens.
 *   GET  /drive/callback
 *        Google sends the browser back here. The answer is traded for the
 *        long lived key, which is scrambled (AES-GCM) with a key made from the
 *        Google app's secret. The admin lands back in the hospital's Admin,
 *        Data with the scrambled key and the code after a "#" (the part a
 *        browser never sends to any server), as before.
 *   POST /drive/token  { key }
 *        The hospital's monthly job hands over the scrambled key and gets back
 *        a pass that works for one hour. The Google secret never leaves here.
 *
 * Nothing is stored. No database, no log of any key, token or email.
 *
 * Never: store, log or show a Google key or token in plain; send a result to
 * an address that is not in ALLOWED_RETURNS; ask Google for more than the
 * files the app makes and the email address.
 */

const SCOPE = 'openid email https://www.googleapis.com/auth/drive.file'
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const STATE_LIFE_MS = 15 * 60 * 1000
const MAX_BODY = 4096
const TEXT = new TextEncoder()

// ===== 1. Small tools =====
function b64u(bytes) {
  let text = ''
  for (const byte of bytes) text += String.fromCharCode(byte)
  return btoa(text).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}
function fromB64u(text) {
  const plain = text.replace(/-/g, '+').replace(/_/g, '/')
  const raw = atob(plain + '='.repeat((4 - (plain.length % 4)) % 4))
  return Uint8Array.from(raw, (ch) => ch.charCodeAt(0))
}
async function digest(label, secret) {
  return crypto.subtle.digest('SHA-256', TEXT.encode(`${label}:${secret}`))
}

// ===== 2. The hospital addresses that may be sent back to =====
// ALLOWED_RETURNS is a plain list in wrangler.jsonc, separated by commas.
// Adding a hospital is a line there, made by StellaXafe.
function allowedReturn(env, value) {
  let origin
  try {
    const url = new URL(value ?? '')
    if (url.protocol !== 'https:') return null
    origin = url.origin
  } catch {
    return null
  }
  const list = (env.ALLOWED_RETURNS ?? '').split(',').map((one) => one.trim())
  return list.includes(origin) ? origin : null
}

// ===== 3. The state: who started this, signed so it cannot be changed =====
async function signingKey(env) {
  return crypto.subtle.importKey('raw', await digest('stellaxafe-connect-state', env.GOOGLE_CLIENT_SECRET), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify'])
}
export async function makeState(env, origin, code, now = Date.now()) {
  const body = b64u(TEXT.encode(JSON.stringify({ r: origin, c: code, e: now + STATE_LIFE_MS })))
  const signature = new Uint8Array(await crypto.subtle.sign('HMAC', await signingKey(env), TEXT.encode(body)))
  return `${body}.${b64u(signature)}`
}
async function readState(env, state, now = Date.now()) {
  const [body, signature] = (state ?? '').split('.')
  if (!body || !signature) return null
  try {
    const good = await crypto.subtle.verify('HMAC', await signingKey(env), fromB64u(signature), TEXT.encode(body))
    if (!good) return null
    const found = JSON.parse(new TextDecoder().decode(fromB64u(body)))
    if (!UUID.test(found.c) || !allowedReturn(env, found.r) || !(found.e > now)) return null
    return found
  } catch {
    return null
  }
}

// ===== 4. Scramble and unscramble the Google key =====
export async function sealKey(plain, env) {
  const key = await crypto.subtle.importKey('raw', await digest('stellaxafe-drive-key', env.GOOGLE_CLIENT_SECRET), 'AES-GCM', false, ['encrypt'])
  const iv = crypto.getRandomValues(new Uint8Array(12))
  const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, key, TEXT.encode(plain)))
  const all = new Uint8Array(iv.length + sealed.length)
  all.set(iv)
  all.set(sealed, iv.length)
  let text = ''
  for (const byte of all) text += String.fromCharCode(byte)
  return btoa(text)
}
async function unsealKey(sealed, env) {
  const key = await crypto.subtle.importKey('raw', await digest('stellaxafe-drive-key', env.GOOGLE_CLIENT_SECRET), 'AES-GCM', false, ['decrypt'])
  const raw = Uint8Array.from(atob(sealed), (ch) => ch.charCodeAt(0))
  const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: raw.slice(0, 12) }, key, raw.slice(12))
  return new TextDecoder().decode(plain)
}

// ===== 5. Answers =====
function backTo(origin, how) {
  return Response.redirect(`${origin}/admin/?tab=data&drive=${how}`, 302)
}
function words(status, text) {
  return new Response(text, { status, headers: { 'content-type': 'text/plain', 'cache-control': 'no-store' } })
}
const json = (status, body) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } })

// ===== 6. Door one: off to Google =====
async function start(request, env) {
  const url = new URL(request.url)
  const origin = allowedReturn(env, url.searchParams.get('return'))
  if (!origin) return words(400, 'This hospital is not registered with the StellaXafe connector.')
  const code = url.searchParams.get('code') ?? ''
  if (!UUID.test(code)) return backTo(origin, 'expired')
  if (!env.GOOGLE_CLIENT_ID || !env.GOOGLE_CLIENT_SECRET) return backTo(origin, 'not-set-up')
  const google = new URL('https://accounts.google.com/o/oauth2/v2/auth')
  google.searchParams.set('client_id', env.GOOGLE_CLIENT_ID)
  google.searchParams.set('redirect_uri', `${url.origin}/drive/callback`)
  google.searchParams.set('response_type', 'code')
  google.searchParams.set('scope', SCOPE)
  // A key that keeps working month after month, asked for every time.
  google.searchParams.set('access_type', 'offline')
  google.searchParams.set('prompt', 'consent')
  google.searchParams.set('state', await makeState(env, origin, code))
  return Response.redirect(google.toString(), 302)
}

// ===== 7. Door two: back from Google =====
async function callback(request, env, post) {
  const url = new URL(request.url)
  if (!env.GOOGLE_CLIENT_ID || !env.GOOGLE_CLIENT_SECRET) return words(503, 'Not set up.')
  const state = await readState(env, url.searchParams.get('state'))
  // Not made here, changed, or run out: nowhere safe to send the person.
  if (!state) return words(400, 'This link has expired. Start again from the hospital app.')
  const answer = url.searchParams.get('code') ?? ''
  if (!answer) return backTo(state.r, 'failed')

  const traded = await post('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      code: answer,
      client_id: env.GOOGLE_CLIENT_ID,
      client_secret: env.GOOGLE_CLIENT_SECRET,
      redirect_uri: `${url.origin}/drive/callback`,
      grant_type: 'authorization_code',
    }).toString(),
  })
  if (!traded.ok) return backTo(state.r, 'failed')
  const tokens = await traded.json()
  if (!tokens.refresh_token) return backTo(state.r, 'failed')

  // The account's email, from the sign in answer Google just gave us.
  let email = null
  try {
    email = JSON.parse(new TextDecoder().decode(fromB64u((tokens.id_token ?? '').split('.')[1] ?? ''))).email ?? null
  } catch {
    email = null
  }
  const handover = b64u(TEXT.encode(JSON.stringify({ code: state.c, key: await sealKey(tokens.refresh_token, env), email })))
  return Response.redirect(`${state.r}/admin/?tab=data#drive-link=${handover}`, 302)
}

// ===== 8. Door three: a pass for one hour =====
async function token(request, env, post) {
  if (!env.GOOGLE_CLIENT_ID || !env.GOOGLE_CLIENT_SECRET) return json(503, { error: 'not-set-up' })
  const text = await request.text()
  if (text.length > MAX_BODY) return json(413, { error: 'too-big' })
  let key
  try {
    key = JSON.parse(text).key
    if (typeof key !== 'string') throw new Error('no key')
  } catch {
    return json(400, { error: 'bad-request' })
  }
  let refresh
  try {
    refresh = await unsealKey(key, env)
  } catch {
    return json(400, { error: 'bad-key' })
  }
  const traded = await post('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      client_id: env.GOOGLE_CLIENT_ID,
      client_secret: env.GOOGLE_CLIENT_SECRET,
      refresh_token: refresh,
      grant_type: 'refresh_token',
    }).toString(),
  })
  if (!traded.ok) return json(502, { error: 'google-refused' })
  const answer = await traded.json()
  if (!answer.access_token) return json(502, { error: 'google-refused' })
  return json(200, { access_token: answer.access_token, expires_in: answer.expires_in ?? 3600 })
}

// ===== 9. The doors =====
export async function handle(request, env, post = fetch) {
  const { pathname } = new URL(request.url)
  if (pathname === '/health') return json(200, { ok: true })
  if (pathname === '/drive/start' && request.method === 'GET') return start(request, env)
  if (pathname === '/drive/callback' && request.method === 'GET') return callback(request, env, post)
  if (pathname === '/drive/token' && request.method === 'POST') return token(request, env, post)
  return words(404, 'Not found')
}

export default { fetch: (request, env) => handle(request, env) }
