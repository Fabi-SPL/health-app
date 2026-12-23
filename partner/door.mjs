// The only thing her phone talks to. Checks shape, size and speed, then asks the database one function: partner_call.
// Only a call signed by the phone the login belongs to gets that far, see sign.mjs. Holds no health data, writes no health data to its log, knows one login that can run that one function.
import { createServer } from 'node:http'
import { invite, privacy } from './pages.mjs'
import { bindOf, createCheck, sha } from './sign.mjs'

const { DOOR_DB = 'http://127.0.0.1:8100', DOOR_APIKEY = '', DOOR_JWT = '', DOOR_PORT = '7420' } = process.env
const KEY = /^[0-9a-f]{64}$/, MAX_BODY = 2048
const ROUTES = {
  'GET /v1/now': 'now', 'GET /v1/day': 'day', 'GET /v1/settings': 'settings', 'POST /v1/settings': 'settings',
  'POST /v1/touch': 'touch', 'POST /v1/device': 'device', 'POST /v1/sign-out': 'sign_out', 'POST /v1/sign-in': 'sign_in',
}
const CODE = { signed_out: 401, stopped: 403, code: 401, bad: 400, unsigned: 400, clock: 401 }

// at most n in the last ms, per name. Old names are swept, so the table cannot grow without end.
export const limiter = (n, ms, now = Date.now) => {
  const m = new Map()
  const allow = k => { const t = now(), a = (m.get(k) || []).filter(x => x > t - ms); if (a.length >= n) { m.set(k, a); return false } a.push(t); m.set(k, a); if (m.size > 5000) for (const [x, v] of m) { if (v.at(-1) <= t - ms) m.delete(x) } return true }
  allow.full = k => (m.get(k) || []).filter(x => x > now() - ms).length >= n
  return allow
}

// one name per person on the net: a home gets a whole /64 of v6 addresses
export const netOf = a => {
  const v4 = a.match(/^(?:::ffff:)?(\d+\.\d+\.\d+\.\d+)$/i); if (v4) return v4[1]
  if (!a.includes(':')) return a
  const [head, tail] = a.toLowerCase().split('%')[0].split('::'), h = head ? head.split(':') : [], t = tail ? tail.split(':') : []
  return (tail === undefined ? h : [...h, ...Array(Math.max(0, 8 - h.length - t.length)).fill('0'), ...t]).slice(0, 4).map(x => x.replace(/^0+(?=.)/, '')).join(':') + '::/64'
}

export const createDoor = ({ db = DOOR_DB, apikey = DOOR_APIKEY, jwt = DOOR_JWT, fetch: go = fetch, log = console.log, limits = {} } = {}) => {
  const perIp = limiter(limits.ip ?? 240, 6e4), perKey = limiter(limits.key ?? 150, 6e4), signIn = limiter(limits.signIn ?? 8, 6e5), signInAll = limiter(limits.signInAll ?? 2000, 6e5), wrong = limiter(limits.wrong ?? 20, 6e5), dead = new Map(), good = new Map(), busy = new Map(), most = limits.busy ?? 12, check = createCheck()
  const call = async (key, what, args) => {
    const r = await go(db + '/rest/v1/rpc/partner_call', { method: 'POST', headers: { apikey, authorization: 'Bearer ' + jwt, 'content-type': 'application/json' }, body: JSON.stringify({ p_key: key, p_what: what, p_args: args }), signal: AbortSignal.timeout(12000) })
    const t = await r.text(); let j = null; try { j = JSON.parse(t) } catch { /* not json: treated as down */ }
    if (r.status === 400 || (r.status === 422)) return { error: 'bad' } // a value the database refused, like a made up time zone
    if (!r.ok || !j) throw new Error('db ' + r.status)
    return j
  }
  return createServer({ connectionsCheckingInterval: 1000, headersTimeout: 5000, requestTimeout: 8000 }, (req, res) => {
    const t0 = Date.now(), url = (req.url || '/').split('?')[0], fwd = String(req.headers['x-forwarded-for'] || '').split(',').pop().trim(), ip = netOf(fwd || req.socket.remoteAddress || '?')
    const end = (s, body, type = 'application/json') => {
      if (res.headersSent) return
      const html = type.startsWith('text/html'), out = typeof body === 'string' ? body : JSON.stringify(body)
      res.writeHead(s, { 'content-type': type, 'content-length': Buffer.byteLength(out), 'cache-control': 'no-store', 'x-content-type-options': 'nosniff', 'referrer-policy': 'no-referrer', 'x-robots-tag': 'noindex', 'strict-transport-security': 'max-age=31536000',
        ...(html ? { 'content-security-policy': "default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-" + invite.scriptHash + "'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" } : {}) })
      res.end(req.method === 'HEAD' ? undefined : out)
      if (s !== 200 || ROUTES[req.method + ' ' + url] !== 'now') log(`${req.method} ${ROUTES[req.method + ' ' + url] ? url : html ? url : '(other)'} ${s} ${Date.now() - t0}ms`)
    }
    // one address cannot hold many requests open at once, so nobody can fill the door with slow ones
    busy.set(ip, (busy.get(ip) || 0) + 1); res.on('close', () => { const n = busy.get(ip) - 1; if (n > 0) busy.set(ip, n); else busy.delete(ip) })
    if (busy.get(ip) > most) { res.setHeader('connection', 'close'); return end(429, { error: 'slow_down' }) }
    if (!perIp(ip)) return end(429, { error: 'slow_down' })
    if (req.method === 'GET' && url === '/privacy') return end(200, privacy, 'text/html; charset=utf-8')
    if (req.method === 'GET' && url === '/hi') return end(200, invite.page, 'text/html; charset=utf-8')
    if (req.method === 'GET' && url === '/up') return end(200, { ok: true })
    const what = ROUTES[req.method + ' ' + url]
    if (!what) return end(404, { error: 'nothing' })
    // from here on a login is always the pair of key and phone, so a copied key can do nothing to hers, not even get it thrown out
    if (check.look(req.headers)) { wrong(ip); return end(what === 'sign_in' ? 400 : 401, { error: what === 'sign_in' ? 'unsigned' : 'signed_out' }) }
    const key = String(req.headers.authorization || '').replace(/^Bearer /, ''), pair = (k, b = bindOf(req.headers)) => sha(k + ':' + b), id = pair(key)
    if (what === 'sign_in') { if (!signIn(ip) || !signInAll('all')) return end(429, { error: 'slow_down' }) }
    else {
      // a key that worked lately is never held up by somebody else's wrong ones on the same network
      if (wrong.full(ip) && !((good.get(id) || 0) > Date.now())) return end(429, { error: 'slow_down' })
      if (!KEY.test(key) || (dead.get(id) || 0) > Date.now()) { wrong(ip); return end(401, { error: 'signed_out' }) }
    }
    const parts = []; let size = 0
    req.on('error', () => {})
    req.on('data', c => { size += c.length; if (size > MAX_BODY) { end(413, { error: 'bad' }); req.destroy() } else parts.push(c) })
    req.on('end', async () => {
      if (size > MAX_BODY) return
      const body = Buffer.concat(parts), by = check.judge({ headers: req.headers, method: req.method, path: url, login: what === 'sign_in' ? '' : key, body })
      if (by.error) { if (by.error !== 'clock') wrong(ip); return end(CODE[by.error], by) }
      if (what !== 'sign_in' && !perKey(id)) return end(429, { error: 'slow_down' })
      let args = {}
      if (req.method === 'POST' && size) { try { args = JSON.parse(body.toString('utf8')) } catch { return end(400, { error: 'bad' }) } if (!args || typeof args !== 'object' || Array.isArray(args)) return end(400, { error: 'bad' }) }
      try {
        const j = await call(what === 'sign_in' ? null : key + ':' + by.bind, what, what === 'sign_in' ? { code: args.code, bind: by.bind } : args), s = j.error ? CODE[j.error] || 400 : 200
        if (j.error === 'signed_out') { wrong(ip); dead.set(id, Date.now() + 3e4); if (dead.size > 2000) dead.clear(); good.delete(id) }
        else if (what !== 'sign_in' || j.key) { good.set(what === 'sign_in' ? pair(j.key) : id, Date.now() + 864e5); if (good.size > 500) good.clear() }
        end(s, j.error ? { error: j.error } : j)
      } catch (e) { log('down: ' + String(e.message || e).slice(0, 120)); end(503, { error: 'down' }) }
    })
  })
}

if (process.argv[1]?.endsWith('door.mjs')) {
  if (!DOOR_APIKEY || !DOOR_JWT) { console.error('no login for the database'); process.exit(1) }
  const s = createDoor(); s.maxConnections = 1000
  s.listen(+DOOR_PORT, '127.0.0.1', () => console.log('door on 127.0.0.1:' + DOOR_PORT))
  for (const k of ['SIGTERM', 'SIGINT']) process.on(k, () => { s.close(() => process.exit(0)); setTimeout(() => process.exit(0), 3000) })
}
