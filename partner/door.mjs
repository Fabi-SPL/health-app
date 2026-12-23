// The only thing her phone talks to. Checks shape, size and speed, then asks the database one function: partner_call.
// Holds no health data, writes no health data to its log, knows one login that can run that one function.
import { createServer } from 'node:http'
import { createHash } from 'node:crypto'
import { invite, privacy } from './pages.mjs'

const { DOOR_DB = 'http://127.0.0.1:8100', DOOR_APIKEY = '', DOOR_JWT = '', DOOR_PORT = '7420' } = process.env
const KEY = /^[0-9a-f]{64}$/, MAX_BODY = 2048
const ROUTES = {
  'GET /v1/now': 'now', 'GET /v1/day': 'day', 'GET /v1/settings': 'settings', 'POST /v1/settings': 'settings',
  'POST /v1/touch': 'touch', 'POST /v1/device': 'device', 'POST /v1/sign-out': 'sign_out', 'POST /v1/sign-in': 'sign_in',
}
const CODE = { signed_out: 401, stopped: 403, code: 401, bad: 400 }

// at most n in the last ms, per name. Old names are swept, so the table cannot grow without end.
export const limiter = (n, ms, now = Date.now) => {
  const m = new Map()
  const allow = k => { const t = now(), a = (m.get(k) || []).filter(x => x > t - ms); if (a.length >= n) { m.set(k, a); return false } a.push(t); m.set(k, a); if (m.size > 5000) for (const [x, v] of m) { if (v.at(-1) <= t - ms) m.delete(x) } return true }
  allow.full = k => (m.get(k) || []).filter(x => x > now() - ms).length >= n
  return allow
}

export const createDoor = ({ db = DOOR_DB, apikey = DOOR_APIKEY, jwt = DOOR_JWT, fetch: go = fetch, log = console.log, limits = {} } = {}) => {
  const perIp = limiter(limits.ip ?? 240, 6e4), perKey = limiter(limits.key ?? 150, 6e4), signIn = limiter(limits.signIn ?? 8, 6e5), signInAll = limiter(limits.signInAll ?? 60, 6e5), wrong = limiter(limits.wrong ?? 20, 6e5), dead = new Map()
  const call = async (key, what, args) => {
    const r = await go(db + '/rest/v1/rpc/partner_call', { method: 'POST', headers: { apikey, authorization: 'Bearer ' + jwt, 'content-type': 'application/json' }, body: JSON.stringify({ p_key: key, p_what: what, p_args: args }), signal: AbortSignal.timeout(12000) })
    const t = await r.text(); let j = null; try { j = JSON.parse(t) } catch { /* not json: treated as down */ }
    if (r.status === 400 || (r.status === 422)) return { error: 'bad' } // a value the database refused, like a made up time zone
    if (!r.ok || !j) throw new Error('db ' + r.status)
    return j
  }
  return createServer((req, res) => {
    const t0 = Date.now(), url = (req.url || '/').split('?')[0], fwd = String(req.headers['x-forwarded-for'] || '').split(',').pop().trim(), ip = fwd || req.socket.remoteAddress || '?'
    const end = (s, body, type = 'application/json') => {
      if (res.headersSent) return
      const html = type.startsWith('text/html'), out = typeof body === 'string' ? body : JSON.stringify(body)
      res.writeHead(s, { 'content-type': type, 'content-length': Buffer.byteLength(out), 'cache-control': 'no-store', 'x-content-type-options': 'nosniff', 'referrer-policy': 'no-referrer', 'x-robots-tag': 'noindex', 'strict-transport-security': 'max-age=31536000',
        ...(html ? { 'content-security-policy': "default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-" + invite.scriptHash + "'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" } : {}) })
      res.end(req.method === 'HEAD' ? undefined : out)
      if (s !== 200 || ROUTES[req.method + ' ' + url] !== 'now') log(`${req.method} ${ROUTES[req.method + ' ' + url] ? url : html ? url : '(other)'} ${s} ${Date.now() - t0}ms`)
    }
    if (!perIp(ip)) return end(429, { error: 'slow_down' })
    if (req.method === 'GET' && url === '/privacy') return end(200, privacy, 'text/html; charset=utf-8')
    if (req.method === 'GET' && url === '/hi') return end(200, invite.page, 'text/html; charset=utf-8')
    if (req.method === 'GET' && url === '/up') return end(200, { ok: true })
    const what = ROUTES[req.method + ' ' + url]
    if (!what) return end(404, { error: 'nothing' })
    const key = String(req.headers.authorization || '').replace(/^Bearer /, ''), id = createHash('sha256').update(key).digest('base64')
    if (what === 'sign_in') { if (!signIn(ip) || !signInAll('all')) return end(429, { error: 'slow_down' }) }
    else {
      if (wrong.full(ip)) return end(429, { error: 'slow_down' })
      if (!KEY.test(key) || (dead.get(id) || 0) > Date.now()) { wrong(ip); return end(401, { error: 'signed_out' }) }
      if (!perKey(id)) return end(429, { error: 'slow_down' })
    }
    const parts = []; let size = 0
    req.on('error', () => {})
    req.on('data', c => { size += c.length; if (size > MAX_BODY) { end(413, { error: 'bad' }); req.destroy() } else parts.push(c) })
    req.on('end', async () => {
      if (size > MAX_BODY) return
      let args = {}
      if (req.method === 'POST' && size) { try { args = JSON.parse(Buffer.concat(parts).toString('utf8')) } catch { return end(400, { error: 'bad' }) } if (!args || typeof args !== 'object' || Array.isArray(args)) return end(400, { error: 'bad' }) }
      try {
        const j = await call(what === 'sign_in' ? null : key, what, args), s = j.error ? CODE[j.error] || 400 : 200
        if (j.error === 'signed_out') { wrong(ip); dead.set(id, Date.now() + 3e4); if (dead.size > 2000) dead.clear() }
        end(s, j.error ? { error: j.error } : j)
      } catch (e) { log('down: ' + String(e.message || e).slice(0, 120)); end(503, { error: 'down' }) }
    })
  })
}

if (process.argv[1]?.endsWith('door.mjs')) {
  if (!DOOR_APIKEY || !DOOR_JWT) { console.error('no login for the database'); process.exit(1) }
  const s = createDoor(); s.requestTimeout = 15000; s.headersTimeout = 8000; s.maxConnections = 200
  s.listen(+DOOR_PORT, '127.0.0.1', () => console.log('door on 127.0.0.1:' + DOOR_PORT))
  for (const k of ['SIGTERM', 'SIGINT']) process.on(k, () => { s.close(() => process.exit(0)); setTimeout(() => process.exit(0), 3000) })
}
