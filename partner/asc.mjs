// What the build of this app asks App Store Connect for: raw calls, one App Store profile per bundle signed by the one stored certificate, and handing a finished build to the testers.
//   node asc.mjs raw GET "/v1/apps?limit=1"
//   node asc.mjs profile <bundleId> <certificateId> --install
//   node asc.mjs testers <appId> <buildNumber>     waits until Apple has processed it, puts it into every outside group and asks for the review if one is due
import { createSign } from 'node:crypto'
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

const { ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH } = process.env
if (!ASC_KEY_ID || !ASC_ISSUER_ID || !ASC_KEY_PATH) { console.error('needs ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH'); process.exit(2) }
const b64 = o => Buffer.from(JSON.stringify(o)).toString('base64url'), key = readFileSync(ASC_KEY_PATH, 'utf8')
let made = 0, jwt = '' // a token lives 19 minutes, a build can take longer
const auth = () => { const n = Math.floor(Date.now() / 1000); if (n - made > 900) { const t = `${b64({ alg: 'ES256', kid: ASC_KEY_ID, typ: 'JWT' })}.${b64({ iss: ASC_ISSUER_ID, iat: n, exp: n + 1140, aud: 'appstoreconnect-v1' })}`; jwt = `${t}.${createSign('SHA256').update(t).sign({ key, dsaEncoding: 'ieee-p1363' }).toString('base64url')}`; made = n } return 'Bearer ' + jwt }
const api = async (method, path, body) => {
  const r = await fetch('https://api.appstoreconnect.apple.com' + path, { method, headers: { authorization: auth(), 'content-type': 'application/json' }, body: body && JSON.stringify(body) }), t = await r.text()
  if (!r.ok) { let e; try { e = JSON.parse(t).errors.map(x => `${x.status} ${x.code}: ${x.title} ${x.detail || ''}`).join('\n') } catch { e = t.slice(0, 400) } throw new Error(`${method} ${path.split('?')[0]} failed\n${e}`) }
  return t ? JSON.parse(t) : {}
}
const [cmd, a, b, c] = process.argv.slice(2)
try {
  // a tester is only ever printed as a state, never with a name or a mail address
  if (cmd === 'raw') console.log(JSON.stringify(await api(a, b, c && JSON.parse(c)), (k, v) => k === 'email' ? undefined : v?.type === 'betaTesters' ? { type: v.type, id: v.id, attributes: { state: v.attributes?.state } } : v))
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
  } else if (cmd === 'testers') {
    let build = null
    for (let i = 0; i < 80 && build?.attributes.processingState !== 'VALID'; i++) {
      if (i) await new Promise(x => setTimeout(x, 30000))
      build = (await api('GET', `/v1/builds?filter[app]=${a}&filter[version]=${b}&limit=1&fields[builds]=processingState,version`).catch(e => { console.log('asking again:', e.message.split('\n')[0]); return { data: [] } })).data[0]
      if (['INVALID', 'FAILED'].includes(build?.attributes.processingState)) throw new Error('Apple could not use build ' + b)
    }
    if (build?.attributes.processingState !== 'VALID') throw new Error(`build ${b} is still not ready`)
    console.log('build', b, 'is ready')
    const news = (await api('GET', `/v1/builds/${build.id}/betaBuildLocalizations`)).data.find(x => x.attributes.locale === 'en-US'), whatsNew = 'New: hold his heart and his wrist buzzes about as long as you hold it. Tap it a few times and he feels every tap.'
    if (news) await api('PATCH', `/v1/betaBuildLocalizations/${news.id}`, { data: { type: 'betaBuildLocalizations', id: news.id, attributes: { whatsNew } } })
    else await api('POST', '/v1/betaBuildLocalizations', { data: { type: 'betaBuildLocalizations', attributes: { locale: 'en-US', whatsNew }, relationships: { build: { data: { type: 'builds', id: build.id } } } } })
    const out = (await api('GET', `/v1/apps/${a}/betaGroups`)).data.filter(g => !g.attributes.isInternalGroup)
    for (const g of out) { await api('POST', `/v1/betaGroups/${g.id}/relationships/builds`, { data: [{ type: 'builds', id: build.id }] }); console.log('in the outside group') }
    if (out.length) {
      const state = async () => (await api('GET', `/v1/builds/${build.id}/buildBetaDetail`)).data.attributes.externalBuildState
      let s = await state()
      // a build that is up stays up: a question from Apple is printed, not a failed run
      if (s === 'READY_FOR_BETA_SUBMISSION') try { await api('POST', '/v1/betaAppReviewSubmissions', { data: { type: 'betaAppReviewSubmissions', relationships: { build: { data: { type: 'builds', id: build.id } } } } }); s = await state() } catch (e) { console.log('::warning::not sent to Apple for review yet. ' + e.message.replace(/\n/g, ' ')) }
      console.log('outside testers:', s)
    }
  } else { console.error('raw | profile | testers'); process.exit(2) }
} catch (e) { console.error(e.message); process.exit(1) }
