// connect/connect.test.mjs: the StellaXafe Google connector. Run: node --test connect/
import test from 'node:test'
import assert from 'node:assert/strict'
import { handle, makeState, sealKey } from './src/index.js'

const env = {
  GOOGLE_CLIENT_ID: 'client-id',
  GOOGLE_CLIENT_SECRET: 'client-secret',
  ALLOWED_RETURNS: 'https://h.test,https://other.test',
}
const CODE = '11111111-2222-3333-4444-555555555555'
const idToken = `x.${Buffer.from(JSON.stringify({ email: 'hospital@example.com' })).toString('base64url')}.y`
const ask = (path, init) => handle(new Request(`https://connect.test${path}`, init), env, init?.post)

test('start sends the admin to Google, asking only for files it makes and the email', async () => {
  const res = await ask(`/drive/start?return=https://h.test&code=${CODE}`)
  const to = new URL(res.headers.get('Location'))
  assert.equal(to.host, 'accounts.google.com')
  assert.equal(to.searchParams.get('scope'), 'openid email https://www.googleapis.com/auth/drive.file')
  assert.equal(to.searchParams.get('redirect_uri'), 'https://connect.test/drive/callback')
  assert.equal(to.searchParams.get('access_type'), 'offline')
})

test('start refuses a hospital that is not on the list, and sends nothing to Google', async () => {
  for (const bad of ['https://evil.test', 'http://h.test', 'https://h.test.evil.test', 'javascript:1', '']) {
    const res = await ask(`/drive/start?return=${encodeURIComponent(bad)}&code=${CODE}`)
    assert.equal(res.status, 400, bad)
    assert.equal(res.headers.get('Location'), null)
  }
})

test('start sends a bad code back to the hospital, and says when Google is not set up', async () => {
  const bad = await ask('/drive/start?return=https://h.test&code=nope')
  assert.match(bad.headers.get('Location'), /^https:\/\/h\.test\/admin\/.*drive=expired/)
  const none = await handle(new Request(`https://connect.test/drive/start?return=https://h.test&code=${CODE}`), { ALLOWED_RETURNS: env.ALLOWED_RETURNS })
  assert.match(none.headers.get('Location'), /drive=not-set-up/)
})

test('callback hands the scrambled key back to that hospital only, never the key plain', async () => {
  const state = await makeState(env, 'https://h.test', CODE)
  const calls = []
  const post = async (url) => (calls.push(url), Response.json({ refresh_token: 'the-real-key', id_token: idToken }))
  const res = await handle(new Request(`https://connect.test/drive/callback?code=g&state=${encodeURIComponent(state)}`), env, post)
  assert.deepEqual(calls, ['https://oauth2.googleapis.com/token'])
  const where = res.headers.get('Location')
  assert.ok(where.startsWith('https://h.test/admin/?tab=data#drive-link='))
  const handed = JSON.parse(Buffer.from(where.split('#drive-link=')[1], 'base64url'))
  assert.equal(handed.code, CODE)
  assert.equal(handed.email, 'hospital@example.com')
  assert.ok(!where.includes('the-real-key'))
  assert.ok(!Buffer.from(where.split('#drive-link=')[1], 'base64url').toString().includes('the-real-key'))
  assert.ok(handed.key.length > 20)
})

test('callback refuses a changed, foreign or run out state, and calls nobody', async () => {
  const good = await makeState(env, 'https://h.test', CODE)
  const [body, sig] = good.split('.')
  const changed = Buffer.from(JSON.stringify({ r: 'https://evil.test', c: CODE, e: Date.now() + 1e6 })).toString('base64url') + '.' + sig
  const old = await makeState(env, 'https://h.test', CODE, Date.now() - 3600_000)
  const other = await makeState({ ...env, GOOGLE_CLIENT_SECRET: 'another' }, 'https://h.test', CODE)
  let called = 0
  const post = async () => (called++, Response.json({}))
  for (const state of [changed, old, other, 'x.y', '', body]) {
    const res = await handle(new Request(`https://connect.test/drive/callback?code=g&state=${encodeURIComponent(state)}`), env, post)
    assert.equal(res.status, 400)
    assert.equal(res.headers.get('Location'), null)
  }
  assert.equal(called, 0)
})

test('callback says failed when the admin says no, or Google refuses', async () => {
  const state = encodeURIComponent(await makeState(env, 'https://h.test', CODE))
  const no = await handle(new Request(`https://connect.test/drive/callback?error=access_denied&state=${state}`), env)
  assert.match(no.headers.get('Location'), /drive=failed/)
  const refused = await handle(new Request(`https://connect.test/drive/callback?code=g&state=${state}`), env, async () => new Response('no', { status: 400 }))
  assert.match(refused.headers.get('Location'), /drive=failed/)
  const nokey = await handle(new Request(`https://connect.test/drive/callback?code=g&state=${state}`), env, async () => Response.json({ id_token: idToken }))
  assert.match(nokey.headers.get('Location'), /drive=failed/)
})

test('token turns the scrambled key into a one hour pass, and the secret never leaves', async () => {
  const sealed = await sealKey('the-real-key', env)
  let sent
  const post = async (url, init) => ((sent = init.body), Response.json({ access_token: 'pass-1', expires_in: 3599 }))
  const res = await handle(new Request('https://connect.test/drive/token', { method: 'POST', body: JSON.stringify({ key: sealed }) }), env, post)
  assert.equal(res.status, 200)
  const body = await res.json()
  assert.equal(body.access_token, 'pass-1')
  assert.ok(sent.includes('refresh_token=the-real-key'))
  assert.ok(!JSON.stringify(body).includes('client-secret'))
})

test('token refuses garbage, a key from another app, a big body and the wrong method', async () => {
  const mine = (body) => handle(new Request('https://connect.test/drive/token', { method: 'POST', body }), env, async () => Response.json({ access_token: 'x' }))
  assert.equal((await mine('not json')).status, 400)
  assert.equal((await mine(JSON.stringify({ key: 'AAAA' }))).status, 400)
  const foreign = await sealKey('k', { GOOGLE_CLIENT_SECRET: 'another' })
  assert.equal((await mine(JSON.stringify({ key: foreign }))).status, 400)
  assert.equal((await mine('x'.repeat(5000))).status, 413)
  assert.equal((await ask('/drive/token')).status, 404)
})

test('token says so when Google refuses the key', async () => {
  const sealed = await sealKey('revoked', env)
  const res = await handle(new Request('https://connect.test/drive/token', { method: 'POST', body: JSON.stringify({ key: sealed }) }), env, async () => new Response('no', { status: 400 }))
  assert.equal(res.status, 502)
})
