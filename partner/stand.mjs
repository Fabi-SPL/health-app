// node stand.mjs [port] : the real door program with a made up database behind it, for the app's tests. Every code opens one situation.
import { createServer } from 'node:http'
import { randomBytes } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { createDoor } from './door.mjs'

const S = JSON.parse(readFileSync(new URL('../ios/Fabi/Shared/samples.json', import.meta.url))), day = id => S.days.find(d => d.id === id), copy = x => JSON.parse(JSON.stringify(x))
const CODES = { GOODDAY001: 'good', GOODDAY002: 'good', STOPPED001: 'stop', SIGNOUT001: 'out', PAUSED0001: 'pause', DOWN000001: 'down', NONIGHT001: 'nonight', NIGHT00001: 'night', GONE000001: 'gone', COMING0001: 'coming', HIDDEN0001: 'hidden', HIDDEN0002: 'hidesome', HIDDEN0003: 'hidetimes', LOSTANS001: 'lost', HANGING001: 'hang' }
const HIDE = { hidden: ['pulse', 'sleep', 'score', 'stages', 'times', 'recovery', 'hrv', 'rest', 'breath', 'energy', 'strain'], hidesome: ['recovery', 'stages', 'strain'], hidetimes: ['times'] }
const phones = new Map(), lost = new Set(), hung = new Map(), port = +(process.argv[2] || 7430), iso = s => new Date(s * 1000).toISOString().replace('Z', '+00:00')

const heart = (p, t) => { if (!p.tap) return null; const e = t - p.tap.at, held = !['good', 'hidden', 'hidesome'].includes(p.kind); return { kind: p.tap.kind, sent_at: iso(p.tap.at), state: held ? 'waiting' : e > 40 ? 'tapped_back' : e > 1.5 ? 'delivered' : 'waiting', delivered_at: held || e <= 1.5 ? null : iso(p.tap.at + 1.5), tapped_back_at: held || e <= 40 ? null : iso(p.tap.at + 40) } }
const now = p => {
  const id = { night: 'night', hidetimes: 'night', gone: 'off', pause: 'pause' }[p.kind] || 'good', n = copy(day(id).now), e = (Date.now() - p.t0) / 1000, t = +(n.at + e).toFixed(1), out = { ...n, at: t, heart: heart(p, t) }
  if (n.pulse && p.kind !== 'coming') { out.beats = Array.from({ length: 9 }, (_, i) => [+(t - 8.6 + i).toFixed(1), Math.round(n.pulse + 2 * Math.sin((t - 8.6 + i) / 4))]); out.pulse = out.beats.at(-1)[1] }
  out.hidden = HIDE[p.kind] ?? []
  if (p.kind === 'hidden') { out.pulse = null; out.beats = null }
  if (p.kind === 'coming') { out.pulse = null; out.beats = null; out.heart = { kind: 'long', sent_at: iso(t - 34), state: 'delivered', delivered_at: iso(t - 30), tapped_back_at: null } }
  return out
}
const dayOf = p => {
  if (p.kind === 'pause') return day('pause').day
  if (p.kind === 'hidden') { const { state, his_tz, made_at, asleep, week } = copy(day('good').day); return { state, his_tz, made_at, asleep, week: week.map(w => ({ day: w.day })), hidden: HIDE.hidden } }
  if (p.kind === 'hidesome') { const d = copy(day('good').day); delete d.recovery.score; for (const k of ['deep', 'light', 'dreaming', 'awake', 'parts']) delete d.night[k]; delete d.strain; for (const w of d.week) delete w.strain; return { ...d, hidden: HIDE.hidesome } }
  if (p.kind === 'hidetimes') { const { asleep_since, tonight, pulse_day, energy_day, ...d } = copy(day('night').day); return { ...d, live: { settled: d.live.settled }, night: null, week: d.week.map(({ from, to, ...w }) => w), hidden: HIDE.hidetimes } }
  if (p.kind === 'night') { const d = copy(day('night').day); Object.assign(d.live, { settled: false, asleep_min: 34, deep: null, light: null, dreaming: null, awake: null, parts: null }); return d }
  if (p.kind === 'nonight') return { ...copy(day('good').day), night: null, recovery: null, pulse_day: null, energy: null, energy_day: null, strain: null, tonight: null, week: copy(day('good').day.week).map((w, i) => i > 4 ? { ...w, asleep_min: null, from: null, to: null, strain: null } : w) }
  return copy(day(p.kind === 'gone' ? 'off' : 'good').day)
}
const answer = ({ p_key, p_what, p_args = {} }) => {
  if (p_what === 'sign_in') { const kind = CODES[p_args.code]; if (!kind) return { error: 'code' }; if (kind === 'lost' && !lost.has(p_args.bind)) { lost.add(p_args.bind); return null } if (kind === 'hang') { const n = (hung.get(p_args.bind) || 0) + 1; hung.set(p_args.bind, n); if (n < 3) return undefined } const key = randomBytes(32).toString('hex'); phones.set(key + ':' + p_args.bind, { kind, t0: Date.now(), pings: copy(S.pings) }); return { key } }
  const p = phones.get(p_key), e = p && (Date.now() - p.t0) / 1000
  if (!p || (p.kind === 'out' && e > 25)) return { error: 'signed_out' }
  if (p.kind === 'stop' && e > 25) return { error: 'stopped' }
  if (p.kind === 'down' && e > 25) return null
  if (p_what === 'now') return now(p)
  if (p_what === 'day') return dayOf(p)
  if (p_what === 'touch') { const n = now(p); if (p.kind === 'pause') return { ...n, answer: 'paused' }; if (p.tap && n.at - p.tap.at < 180) return { ...n, answer: 'too_soon' }; p.tap = { kind: p_args.kind, at: n.at }; return { ...now(p), answer: 'waiting' } }
  if (p_what === 'settings') { for (const k of ['asleep', 'rough', 'back', 'rough_under_min', 'tz']) if (p_args[k] !== undefined) p.pings[k] = p_args[k]; if ('rough_at' in p_args) p.pings.rough_at = p_args.rough_at; return p.pings }
  if (p_what === 'sign_out') phones.delete(p_key)
  return { ok: true }
}
const db = createServer((q, r) => { let b = ''; q.on('data', c => { b += c }); q.on('end', () => { const a = answer(JSON.parse(b)); if (a === undefined) return; r.writeHead(a ? 200 : 500, { 'content-type': 'application/json' }); r.end(JSON.stringify(a ?? { message: 'down' })) }) })
db.listen(port + 1, '127.0.0.1', () => createDoor({ db: 'http://127.0.0.1:' + (port + 1), apikey: 'x', jwt: 'x', log: () => {}, limits: { ip: 1e5, key: 1e5, signIn: 1e4, signInAll: 1e4, wrong: 1e4, busy: 1e4 } }).listen(port, '127.0.0.1', () => console.log('stand on ' + port)))
