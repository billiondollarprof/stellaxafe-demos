/*
 * src/worker.js: one Cloudflare Worker for every StellaXafe hospital demo.
 *
 * Why: Anthony, 2026-11-27 (request 262): "any hospital that we are doing
 * demo for, we just show them on that same StellaXafe". Each demo is a
 * folder under sites/, and the address picks the folder:
 *   mascap-web.stellaxafe.com  ->  sites/mascap-web/   (the website)
 *   mascap-app.stellaxafe.com  ->  sites/mascap-app/   (the app)
 * A new hospital is a new folder plus its two addresses in wrangler.jsonc.
 *
 * The app demos (<name>-app) also need a database. On 2026-11-29 Anthony chose
 * Neon (a hosted PostgreSQL, one account, one database per hospital): the
 * real Rhema database with made up data. This Worker answers the app's
 * /rest/v1 requests from that database (src/rest.ts), as the signed in
 * person, so the real access rules (RLS) decide what each role may do.
 *
 * Never: hold a secret in this file (the Neon address is a Worker secret,
 * NEON_DATABASE_URL), run SQL the app did not ask for in its normal shapes, or
 * keep anything a visitor types outside the demo database. Every answer
 * carries "noindex", so no demo shows up on Google.
 */
import { Pool } from '@neondatabase/serverless'
import { handleRest } from './rest.ts'

// ===== 1. The address decides the folder =====
// "mascap-web.stellaxafe.com" -> "mascap-web". Anything else (the
// workers.dev address) shows the list of demos.
function folderFor(host) {
  const first = host.split('.')[0]
  return /^[a-z0-9-]+$/.test(first) && host.endsWith('.stellaxafe.com') ? first : null
}

// ===== 1b. The demo database (Neon), one per hospital =====
// "mascap-app" -> the database "mascap". The one Worker secret holds the
// address of the Neon project; each hospital is its own database in it.
function databaseFor(folder) {
  return folder.replace(/-app$/, '').replace(/-/g, '_')
}

function poolFor(env, folder) {
  const address = new URL(env.NEON_DATABASE_URL)
  address.pathname = '/' + databaseFor(folder)
  return new Pool({ connectionString: address.toString(), max: 1 })
}

// What src/rest.ts needs: one query, and one transaction.
function dbOver(pool) {
  return {
    query: (sql, params) => pool.query(sql, params),
    transaction: async (run) => {
      const client = await pool.connect()
      try {
        await client.query('begin')
        const result = await run({ query: (sql, params) => client.query(sql, params) })
        await client.query('commit')
        return result
      } catch (error) {
        try {
          await client.query('rollback')
        } catch {
          // The connection is gone already.
        }
        throw error
      } finally {
        client.release()
      }
    },
  }
}

// The demo's sign in gives each person a token whose middle part says who
// they are. Nothing here checks a signature: the database holds made up
// data only, and a forged token can only be somebody in that demo.
function claimsOf(headers) {
  const token = (headers.get('authorization') || '').replace(/^Bearer\s+/i, '')
  const parts = token.split('.')
  if (parts.length !== 3) return null
  try {
    const text = atob(parts[1].replace(/-/g, '+').replace(/_/g, '/'))
    return JSON.parse(text).sub ? text : null
  } catch {
    return null
  }
}

const NO_INDEX = { 'X-Robots-Tag': 'noindex, nofollow', 'Cache-Control': 'no-store' }

async function demoApi(request, env, ctx, folder, url) {
  if (!env.NEON_DATABASE_URL) {
    return Response.json({ message: 'The demo database is not connected yet.' }, { status: 503, headers: NO_INDEX })
  }
  const pool = poolFor(env, folder)
  try {
    // Wake the database before the first screen is used (Neon sleeps when idle).
    if (url.pathname === '/api/warm') {
      await pool.query('select 1')
      return Response.json({ ok: true }, { headers: NO_INDEX })
    }
    const method = request.method.toUpperCase()
    const body = method === 'GET' || method === 'HEAD' ? null : await request.text()
    if (body && body.length > 200000) {
      return Response.json({ message: 'Too big for the demo' }, { status: 413, headers: NO_INDEX })
    }
    const answer = await handleRest(dbOver(pool), claimsOf(request.headers), {
      method,
      path: url.pathname.split('/rest/v1/')[1] ?? '',
      search: url.searchParams,
      headers: request.headers,
      body,
    })
    return new Response(answer.body, { status: answer.status, headers: { ...(answer.headers || {}), ...NO_INDEX } })
  } catch (error) {
    return Response.json({ message: String(error && error.message ? error.message : error).slice(0, 300) }, { status: 502, headers: NO_INDEX })
  } finally {
    ctx.waitUntil(pool.end())
  }
}

// ===== 2. Serve the file from that folder =====
export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url)
    // On a computer (wrangler dev), LOCAL_FOLDER picks the demo instead.
    const folder = env.LOCAL_FOLDER || folderFor(url.hostname)
    // The app demos ask the server for the time (the real app's Worker does
    // this). Everything else under /api/ is not part of a demo.
    if (url.pathname === '/api/time') {
      return Response.json({ now: Date.now() }, { headers: { 'Cache-Control': 'no-store', 'X-Robots-Tag': 'noindex, nofollow' } })
    }
    // The app demos: the database requests and the wake-up ping.
    if (folder && folder.endsWith('-app') && (url.pathname.startsWith('/rest/v1/') || url.pathname === '/api/warm')) {
      return demoApi(request, env, ctx, folder, url)
    }
    if (url.pathname.startsWith('/api/')) {
      return Response.json({ error: 'Not part of the demo' }, { status: 404, headers: { 'X-Robots-Tag': 'noindex, nofollow' } })
    }
    let path = url.pathname
    if (path.endsWith('/')) path += 'index.html'
    const target = new URL(folder ? `/${folder}${path}` : '/index.html', url.origin)
    let response = await env.ASSETS.fetch(new Request(target, request))
    // An address inside the demo that is not a file gets the demo's page.
    if (response.status === 404 && folder) {
      response = await env.ASSETS.fetch(new Request(new URL(`/${folder}/index.html`, url.origin), request))
    }
    const out = new Response(response.body, response)
    out.headers.set('X-Robots-Tag', 'noindex, nofollow')
    out.headers.set('X-Content-Type-Options', 'nosniff')
    out.headers.set('Referrer-Policy', 'strict-origin-when-cross-origin')
    out.headers.set('X-Frame-Options', 'SAMEORIGIN')
    // The demo's big files are kept by the browser for a day, so the app
    // never downloads them twice while a visitor looks around.
    if (path.includes('/demo/')) out.headers.set('Cache-Control', 'public, max-age=86400')
    return out
  },
}
