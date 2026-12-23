// Every call is signed with a key her phone made in its own security chip. This file holds what gets signed, the door's check, and a pretend phone for the tests.
import { createHash, createPublicKey, generateKeyPairSync, randomBytes, sign, verify } from 'node:crypto'

export const sha = x => createHash('sha256').update(x).digest('hex')
export const bindOf = h => sha(Buffer.from(h['x-pub'], 'base64url'))
export const textOf = ({ method, path, time, once, login = '', body = '' }) => ['fabi1', method, path, time, once, sha(login), sha(body)].join('\n')
const HEAD = Buffer.from('3059301306072a8648ce3d020106082a8648ce3d030107034200', 'hex') // what stands before the 65 bytes of a P-256 key
const PUB = /^[A-Za-z0-9_-]{87}$/, SIG = /^[A-Za-z0-9_-]{80,98}$/, TIME = /^\d{13}$/, ONCE = /^[0-9a-f]{32}$/

// AWAY: how far a phone's clock may be off. A call from before this door started is turned away too, because the list of used ones starts empty.
export const createCheck = ({ away = 9e4, now = Date.now, max = 5e4 } = {}) => {
  const born = now(), used = new Map()
  const sweep = t => { for (const [k, end] of used) { if (end > t && used.size < max) break; used.delete(k) } }
  return {
    // the cheap part, before the body is read: undefined when it looks like a signed call
    look: h => PUB.test(h['x-pub'] || '') && SIG.test(h['x-sig'] || '') && TIME.test(h['x-time'] || '') && ONCE.test(h['x-once'] || '') ? undefined : 'unsigned',
    // the real part: the hash of the phone's key, or what is wrong
    judge: ({ headers: h, method, path, login, body }) => {
      const t = now(), pub = Buffer.from(h['x-pub'], 'base64url')
      let good = false
      try { good = pub[0] === 4 && verify('sha256', Buffer.from(textOf({ method, path, time: h['x-time'], once: h['x-once'], login, body })), createPublicKey({ key: Buffer.concat([HEAD, pub]), format: 'der', type: 'spki' }), Buffer.from(h['x-sig'], 'base64url')) } catch { /* not a point on the curve, not a signature */ }
      if (!good) return { error: 'unsigned' }
      if (Math.abs(t - +h['x-time']) > away || +h['x-time'] < born) return { error: 'clock', at: t }
      const bind = bindOf(h), k = bind + h['x-once']
      if (used.has(k)) return { error: 'unsigned' }
      sweep(t); used.set(k, t + 2 * away + 1000)
      return { bind }
    },
    size: () => used.size,
  }
}

// a phone for the tests: the same headers the app sends
export const createPhone = () => {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' }), pub = publicKey.export({ format: 'der', type: 'spki' }).subarray(-65)
  return { bind: sha(pub), headers: ({ method, path, login = '', body = '', time = Date.now(), once = randomBytes(16).toString('hex') }) => ({
    ...(login ? { authorization: 'Bearer ' + login } : {}), 'x-pub': pub.toString('base64url'), 'x-time': String(time), 'x-once': once,
    'x-sig': sign('sha256', Buffer.from(textOf({ method, path, time, once, login, body })), privateKey).toString('base64url'),
  }) }
}
