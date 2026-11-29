/*
 * lib/demo/backend.ts: the demo's connection to its database.
 *
 * Why: request 262 (Anthony, 2026-11-27, Neon since 2026-11-29). The demo
 * build hands this file's demoFetch to every Supabase connection
 * (lib/auth/clients.ts). Database requests (/rest/v1/...) go to the demo's
 * own address, where the StellaXafe Cloudflare Worker answers them from a
 * Neon database holding the real Rhema database with made up data (the Worker's
 * src/rest.ts). Sign in has no server: a role picked on the first screen
 * becomes a session made here, and the Worker reads who it is from it.
 *
 * Never: send anything but the app's own database requests, and never keep a
 * real person's detail: the data is made up.
 */

// ===== 0. Every screen opens at the top =====
// A phone's browser puts a reloaded page back where it was scrolled. The
// demo always opens at the top (Anthony, 2026-11-28).
if (typeof window !== 'undefined') {
  try {
    history.scrollRestoration = 'manual'
  } catch {
    // Old browser: nothing to change.
  }
}

// ===== 1. Wake the database while the first screen shows =====
// Neon sleeps when nobody is using it; the first request after a rest takes
// a moment. This asks once, early, and tells how far it is (0 to 100).
let preparing: Promise<void> | null = null
let progressNow = 0
const listeners = new Set<(percent: number) => void>()

export function prepareDemo(onProgress: (percent: number) => void): Promise<void> {
  listeners.add(onProgress)
  onProgress(progressNow)
  if (!preparing) {
    const tell = (percent: number) => {
      progressNow = percent
      for (const listener of listeners) listener(percent)
    }
    preparing = (async () => {
      tell(25)
      // A few tries: a database that was asleep may answer the second time.
      for (let attempt = 0; attempt < 4; attempt++) {
        try {
          const answer = await fetch('/api/warm', { cache: 'no-store' })
          if (answer.ok) break
        } catch {
          // No network yet: try again.
        }
        tell(40 + attempt * 15)
        await new Promise((done) => setTimeout(done, 700))
      }
      tell(100)
    })()
  }
  return preparing
}

// ===== 2. Sign in: one demo session per made up person =====
// The token is not signed: nothing checks it but the Worker, which only reads
// who it is for. "amr" says an email code was just used, so the real PIN rules
// accept it (migration pin_reset_by_email_code).
const b64 = (value: object) =>
  btoa(JSON.stringify(value)).replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_')

export function demoSession(id: string, email: string) {
  const now = Math.floor(Date.now() / 1000)
  const exp = now + 30 * 24 * 3600
  const claims = {
    sub: id,
    email,
    role: 'authenticated',
    aud: 'authenticated',
    iat: now,
    exp,
    amr: [{ method: 'otp', timestamp: now }],
    session_id: id,
  }
  const user = { id, email, aud: 'authenticated', role: 'authenticated', app_metadata: {}, user_metadata: {} }
  return {
    access_token: `${b64({ alg: 'none', typ: 'JWT' })}.${b64(claims)}.demo`,
    refresh_token: `demo:${id}:${email}`,
    token_type: 'bearer',
    expires_in: exp - now,
    expires_at: exp,
    user,
  }
}

function claimsOf(headers: Headers): string | null {
  const token = (headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '')
  const parts = token.split('.')
  if (parts.length !== 3) return null
  try {
    const json = atob(parts[1].replace(/-/g, '+').replace(/_/g, '/'))
    return (JSON.parse(json) as { sub?: string }).sub ? json : null
  } catch {
    return null
  }
}

function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })
}

function auth(path: string, search: URLSearchParams, headers: Headers, body: string | null): Response {
  if (path === 'token') {
    // Refresh: the refresh token names the person ("demo:<id>:<email>").
    const sent = body ? (JSON.parse(body) as { refresh_token?: string }) : {}
    const [, id, email] = (sent.refresh_token ?? '').split(':')
    if (search.get('grant_type') === 'refresh_token' && id) return json(200, demoSession(id, email ?? ''))
    return json(400, { error: 'invalid_grant', error_description: 'Sign in again' })
  }
  if (path === 'user') {
    const claims = claimsOf(headers)
    if (!claims) return json(401, { msg: 'Not signed in' })
    const c = JSON.parse(claims) as { sub: string; email?: string }
    return json(200, { id: c.sub, email: c.email ?? '', aud: 'authenticated', role: 'authenticated' })
  }
  if (path === 'logout') return new Response(null, { status: 204 })
  return json(400, { msg: 'Sign in by email is not part of the demo. Pick a role on the first screen.' })
}

// ===== 3. demoFetch: what every Supabase connection calls =====
export const demoFetch: typeof fetch = async (input, init) => {
  const asked = input instanceof Request ? input : new Request(String(input), init)
  const url = new URL(asked.url)
  const headers = new Headers(init?.headers ?? asked.headers)
  if (url.pathname.includes('/auth/v1/')) {
    const method = (init?.method ?? asked.method ?? 'GET').toUpperCase()
    const body =
      init?.body !== undefined && init?.body !== null
        ? String(init.body)
        : method === 'GET' || method === 'HEAD'
          ? null
          : await asked.text()
    return auth(url.pathname.split('/auth/v1/')[1], url.searchParams, headers, body)
  }
  if (url.pathname.includes('/rest/v1/')) {
    // The same request, to this demo's own address.
    return fetch(url.pathname + url.search, { ...init, method: init?.method ?? asked.method, headers })
  }
  return json(400, { message: 'Files are not part of the demo.' })
}

// ===== 4. A live connection that never connects =====
// The real app listens for changes over a WebSocket. The demo has no such
// server, so the connection simply waits, quietly. Screens refresh on their own.
export class QuietSocket {
  static CONNECTING = 0
  static OPEN = 1
  static CLOSING = 2
  static CLOSED = 3
  readyState = 0
  binaryType = 'arraybuffer'
  onopen: (() => void) | null = null
  onclose: (() => void) | null = null
  onerror: (() => void) | null = null
  onmessage: (() => void) | null = null
  constructor(public url: string) {}
  send() {}
  close() {
    this.readyState = 3
  }
}
