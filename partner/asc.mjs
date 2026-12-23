// The two things the build of her app asks App Store Connect for: raw calls, and one App Store profile per bundle signed by the one stored certificate.
//   node asc.mjs raw GET "/v1/apps?limit=1"
//   node asc.mjs profile <bundleId> <certificateId> --install
import { createSign } from 'node:crypto'
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

const { ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH } = process.env
if (!ASC_KEY_ID || !ASC_ISSUER_ID || !ASC_KEY_PATH) { console.error('needs ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH'); process.exit(2) }
const b64 = o => Buffer.from(JSON.stringify(o)).toString('base64url'), iat = Math.floor(Date.now() / 1000), text = `${b64({ alg: 'ES256', kid: ASC_KEY_ID, typ: 'JWT' })}.${b64({ iss: ASC_ISSUER_ID, iat, exp: iat + 1140, aud: 'appstoreconnect-v1' })}`
const jwt = `${text}.${createSign('SHA256').update(text).sign({ key: readFileSync(ASC_KEY_PATH, 'utf8'), dsaEncoding: 'ieee-p1363' }).toString('base64url')}`
const api = async (method, path, body) => {
  const r = await fetch('https://api.appstoreconnect.apple.com' + path, { method, headers: { authorization: 'Bearer ' + jwt, 'content-type': 'application/json' }, body: body && JSON.stringify(body) }), t = await r.text()
  if (!r.ok) { let e; try { e = JSON.parse(t).errors.map(x => `${x.status} ${x.code}: ${x.title} ${x.detail || ''}`).join('\n') } catch { e = t.slice(0, 400) } throw new Error(`${method} ${path.split('?')[0]} failed\n${e}`) }
  return t ? JSON.parse(t) : {}
}
const [cmd, a, b, c] = process.argv.slice(2)
try {
  if (cmd === 'raw') console.log(JSON.stringify(await api(a, b, c && JSON.parse(c))))
  else if (cmd === 'profile') {
    const name = `${a} appstore ci`, bundle = (await api('GET', `/v1/bundleIds?filter[identifier]=${a}&limit=200`)).data.find(x => x.attributes.identifier === a); if (!bundle) throw new Error('bundle id not registered: ' + a)
    let keep = null
    for (const p of (await api('GET', `/v1/profiles?filter[name]=${encodeURIComponent(name)}&limit=200`)).data) {
      if (!keep && p.attributes.profileState === 'ACTIVE' && (await api('GET', `/v1/profiles/${p.id}/certificates`)).data.some(x => x.id === b)) keep = p
      else await api('DELETE', `/v1/profiles/${p.id}`)
    }
    keep ||= (await api('POST', '/v1/profiles', { data: { type: 'profiles', attributes: { name, profileType: 'IOS_APP_STORE' }, relationships: { bundleId: { data: { type: 'bundleIds', id: bundle.id } }, certificates: { data: [{ type: 'certificates', id: b }] } } } })).data
    if (c === '--install') for (const d of ['Library/MobileDevice/Provisioning Profiles', 'Library/Developer/Xcode/UserData/Provisioning Profiles']) { mkdirSync(join(homedir(), d), { recursive: true }); writeFileSync(join(homedir(), d, keep.attributes.uuid + '.mobileprovision'), Buffer.from(keep.attributes.profileContent, 'base64')) }
    console.log(name, keep.attributes.profileState, keep.attributes.expirationDate)
  } else { console.error('raw | profile'); process.exit(2) }
} catch (e) { console.error(e.message); process.exit(1) }
