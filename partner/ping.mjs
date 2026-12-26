// Sends her pings. Every 2 seconds, so his tap back is with her while she still looks at the heart: ask the database which are due, hand them to Apple, say what became of them.
// What goes through Apple is one letter for the kind. The words and the number are put in by her own phone.
import { readFileSync } from 'node:fs'
import { createPrivateKey, sign } from 'node:crypto'
import { connect } from 'node:http2'

const { PING_DB = 'http://127.0.0.1:8100', PING_APIKEY = '', PING_JWT = '', PING_KEY_ID = '', PING_TEAM_ID = '', PING_KEY_FILE = '', PING_TOPIC = 'com.fabi.fabi' } = process.env
const HOST = { production: 'https://api.push.apple.com', sandbox: 'https://api.sandbox.push.apple.com' }
const LIFE = { back: 600, hello: 600, asleep: 1800, rough: 7200 }

export const packet = (p, now = Date.now()) => ({
  headers: { 'apns-topic': PING_TOPIC, 'apns-push-type': 'alert', 'apns-priority': '10', 'apns-expiration': String(Math.floor(now / 1000) + LIFE[p.kind]), 'apns-collapse-id': p.kind, 'apns-id': p.id },
  body: JSON.stringify({ aps: { alert: { title: 'Fabi', body: 'Open to see how he is' }, ...(p.quiet ? {} : { sound: 'default' }), 'mutable-content': 1, 'thread-id': p.kind, 'interruption-level': p.quiet ? 'passive' : 'active' }, k: p.kind[0] }),
})

export const signer = ({ keyId, teamId, key }) => { let made = 0, tok = ''; return (now = Date.now()) => { if (now - made > 40 * 6e4) { const b = o => Buffer.from(JSON.stringify(o)).toString('base64url'), s = `${b({ alg: 'ES256', kid: keyId })}.${b({ iss: teamId, iat: Math.floor(now / 1000) })}`; tok = `${s}.${sign('sha256', Buffer.from(s), { key, dsaEncoding: 'ieee-p1363' }).toString('base64url')}`; made = now } return tok } }

export const post = (origin, path, headers, body) => new Promise(done => {
  let status = 0, data = '', over = false; const c = connect(origin), end = r => { if (over) return; over = true; clearTimeout(t); try { c.close() } catch { /* gone */ } done(r) }, t = setTimeout(() => { try { c.destroy() } catch { /* gone */ } end({ status: 0, reason: 'timeout' }) }, 15000)
  c.on('error', e => end({ status: 0, reason: e.code || e.message })); const r = c.request({ ':method': 'POST', ':path': path, ...headers }); r.setEncoding('utf8')
  r.on('response', h => { status = h[':status'] }); r.on('data', x => { data += x }); r.on('error', e => end({ status: 0, reason: e.code || e.message })); r.on('end', () => { let reason = ''; try { reason = JSON.parse(data).reason || '' } catch { /* 200 has no body */ } end({ status, reason }) }); r.end(body)
})

// 200: sent. A phone Apple does not know: forget it. A busy or broken line: leave it open, the next round tries again until it is too old.
export const outcome = r => r.status === 200 ? ['sent', false] : r.status === 410 || ['BadDeviceToken', 'DeviceTokenNotForTopic', 'Unregistered', 'ExpiredToken'].includes(r.reason) ? ['failed', true] : r.status === 0 || r.status === 429 || r.status >= 500 || /ProviderToken/.test(r.reason) ? [null, false] : ['failed', false]

export const round = async ({ rpc, send, log }) => {
  const due = await rpc('partner_pings_due'); if (!Array.isArray(due)) throw new Error('no list')
  for (const p of due) {
    if (!p.token) { await rpc('partner_ping_done', { p_id: p.id, p_outcome: 'no_device' }); log(p.kind + ' no phone'); continue }
    const r = await send(p), [o, dead] = outcome(r); log(`${p.kind} ${r.status} ${r.reason || ''}`.trim())
    if (o) await rpc('partner_ping_done', { p_id: p.id, p_outcome: o, ...(dead ? { p_dead: p.token } : {}) })
  }
  return due.length
}

if (process.argv[1]?.endsWith('ping.mjs')) {
  const auth = signer({ keyId: PING_KEY_ID, teamId: PING_TEAM_ID, key: createPrivateKey(readFileSync(PING_KEY_FILE || process.env.CREDENTIALS_DIRECTORY + '/apns.p8')) })
  const rpc = async (f, body = {}) => { const r = await fetch(`${PING_DB}/rest/v1/rpc/${f}`, { method: 'POST', headers: { apikey: PING_APIKEY, authorization: 'Bearer ' + PING_JWT, 'content-type': 'application/json' }, body: JSON.stringify(body), signal: AbortSignal.timeout(12000) }); if (!r.ok) throw new Error(f + ' ' + r.status); return r.json() }
  const send = p => { const { headers, body } = packet(p); return post(HOST[p.env] || HOST.production, '/3/device/' + p.token, { authorization: 'bearer ' + auth(), ...headers }, body) }
  let bad = 0; const loop = async () => { try { await round({ rpc, send, log: console.log }); if (bad) console.log('back after', bad); bad = 0 } catch (e) { if (!bad++ || bad % 30 === 0) console.log('round failed', bad, String(e.message).slice(0, 120)) } setTimeout(loop, bad ? Math.min(20000 * bad, 120000) : 2000) }
  console.log('ping sender up'); loop()
}
