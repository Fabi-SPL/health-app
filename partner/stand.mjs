// node stand.mjs [port] : the real door program with a made up database behind it, for the app's tests. Every code opens one situation.
import { createServer } from 'node:http'
import { randomBytes } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { createDoor } from './door.mjs'

const S = JSON.parse(readFileSync(new URL('../ios/Fabi/Shared/samples.json', import.meta.url))), day = id => S.days.find(d => d.id === id), copy = x => JSON.parse(JSON.stringify(x))
const CODES = { GOODDAY001: 'good', GOODDAY002: 'good', SIGNOUT001: 'out', DOWN000001: 'down', NONIGHT001: 'nonight', NIGHT00001: 'night', GONE000001: 'gone', COMING0001: 'coming', DROPPED001: 'dropped', LOSTANS001: 'lost', HANGING001: 'hang', EVENING001: 'evening', NUMBER0001: 'number', NOREADING1: 'noread', HELLO00001: 'hello' }
const OUT = ['evening', 'number', 'noread']
const phones = new Map(), lost = new Set(), hung = new Map(), port = +(process.argv[2] || 7430), iso = s => new Date(s * 1000).toISOString().replace('Z', '+00:00')

const heart = (p, t) => { if (!p.tap) return null; const e = t - p.tap.at, held = p.kind !== 'good'; return { kind: p.tap.kind, sent_at: iso(p.tap.at), state: held ? 'waiting' : e > 40 ? 'tapped_back' : e > 1.5 ? 'delivered' : 'waiting', delivered_at: held || e <= 1.5 ? null : iso(p.tap.at + 1.5), tapped_back_at: held || e <= 40 ? null : iso(p.tap.at + 40) } }
const now = p => {
  const id = OUT.includes(p.kind) ? 'evening' : { night: 'night', gone: 'off' }[p.kind] || 'good', n = copy(day(id).now), e = (Date.now() - p.t0) / 1000, t = +(n.at + e).toFixed(1), out = { ...n, at: t, heart: heart(p, t) }
  if (n.pulse && !['coming', 'dropped'].includes(p.kind)) { out.beats = Array.from({ length: 9 }, (_, i) => [+(t - 8.6 + i).toFixed(1), Math.round(n.pulse + 2 * Math.sin((t - 8.6 + i) / 4))]); out.pulse = out.beats.at(-1)[1] }
  if (p.kind === 'dropped') { out.pulse = null; out.beats = null; out.last = 78; out.seen_at = iso(t - 380) }
  if (p.kind === 'hello' && e > 8) out.hello = iso(n.at + 8)
  if (p.kind === 'coming') { out.pulse = null; out.beats = null; out.heart = { kind: 'long', sent_at: iso(t - 34), state: 'delivered', delivered_at: iso(t - 30), tapped_back_at: null } }
  return out
}
const dayOf = p => {
  if (p.kind === 'night') { const d = copy(day('night').day); Object.assign(d.live, { settled: false, asleep_min: 34, deep: null, light: null, dreaming: null, awake: null, parts: null }); return d }
  if (p.kind === 'nonight') return { ...copy(day('good').day), night: null, recovery: null, pulse_day: null, energy: null, energy_day: null, strain: null, tonight: null, week: copy(day('good').day.week).map((w, i) => i > 4 ? { ...w, asleep_min: null, from: null, to: null, strain: null } : w) }
  if (OUT.includes(p.kind)) { const at = day('evening').now.at; return { ...copy(day('evening').day), drink: p.kind === 'noread' ? { look: 'levels', at: iso(at - 3000) } : { ...S.drink, look: p.kind === 'number' ? 'number' : 'levels', at: iso(at - 120), blew_at: iso(at - 1080) } } }
  return copy(day(p.kind === 'gone' ? 'off' : 'good').day)
}
const answer = ({ p_key, p_what, p_args = {} }) => {
  if (p_what === 'sign_in') { const kind = CODES[p_args.code]; if (!kind) return { error: 'code' }; if (kind === 'lost' && !lost.has(p_args.bind)) { lost.add(p_args.bind); return null } if (kind === 'hang') { const n = (hung.get(p_args.bind) || 0) + 1; hung.set(p_args.bind, n); if (n < 3) return undefined } const key = randomBytes(32).toString('hex'); phones.set(key + ':' + p_args.bind, { kind, t0: Date.now(), pings: copy(S.pings) }); return { key } }
  const p = phones.get(p_key), e = p && (Date.now() - p.t0) / 1000
  if (!p || (p.kind === 'out' && e > 25)) return { error: 'signed_out' }
  if (p.kind === 'down' && e > 25) return null
  if (p_what === 'now') return now(p)
  if (p_what === 'day') return dayOf(p)
  if (p_what === 'touch') { const n = now(p); const e = p.tap && n.at - p.tap.at; console.log('touch', p.kind, p_args.kind, JSON.stringify(p_args.presses), p.tap ? e.toFixed(1) : ''); if (!Array.isArray(p_args.presses)) return { error: 'bad' }; if (p.tap && (e < 10 || (e > 30 && e < 180))) return { ...n, answer: 'too_soon' }; p.tap = { kind: p_args.kind, at: n.at }; return { ...now(p), answer: 'waiting' } }
  if (p_what === 'settings') { for (const k of ['asleep', 'rough', 'back', 'hello', 'rough_under_min', 'tz']) if (p_args[k] !== undefined) p.pings[k] = p_args[k]; if ('rough_at' in p_args) p.pings.rough_at = p_args.rough_at; return p.pings }
  if (p_what === 'sign_out') phones.delete(p_key)
  return { ok: true }
}
const db = createServer((q, r) => { let b = ''; q.on('data', c => { b += c }); q.on('end', () => { const a = answer(JSON.parse(b)); if (a === undefined) return; r.writeHead(a ? 200 : 500, { 'content-type': 'application/json' }); r.end(JSON.stringify(a ?? { message: 'down' })) }) })
db.listen(port + 1, '127.0.0.1', () => createDoor({ db: 'http://127.0.0.1:' + (port + 1), apikey: 'x', jwt: 'x', log: () => {}, limits: { ip: 1e5, key: 1e5, signIn: 1e4, signInAll: 1e4, wrong: 1e4, busy: 1e4 } }).listen(port, '127.0.0.1', () => console.log('stand on ' + port)))
