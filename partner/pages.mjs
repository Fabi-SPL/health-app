// Two small pages next to the door: how she gets in, and the privacy text Apple asks for.
import { createHash } from 'node:crypto'
const css = `:root{color-scheme:dark}*{box-sizing:border-box}body{margin:0;background:#120A0D;color:#FFF3F5;font:17px/1.5 -apple-system,system-ui,sans-serif;-webkit-text-size-adjust:100%}main{max-width:520px;margin:0 auto;padding:calc(env(safe-area-inset-top) + 40px) 24px 60px}h1{font-size:34px;line-height:1.15;letter-spacing:-.02em;margin:18px 0 8px}h2{font-size:19px;margin:32px 0 6px}p{margin:0 0 12px;color:#D9C6CB}b{color:#FFF3F5}ol{list-style:none;margin:28px 0 0;padding:0;counter-reset:n}li{counter-increment:n;background:#2A181D;border-radius:20px;padding:18px 18px 18px 58px;margin:0 0 12px;position:relative;color:#D9C6CB}li:before{content:counter(n);position:absolute;left:16px;top:17px;width:28px;height:28px;border-radius:14px;background:#FF4F68;color:#fff;font-weight:700;text-align:center;line-height:28px}a{color:#FF8FA0}.go{display:block;margin:14px 0 0;background:#FF4F68;color:#fff;font-weight:650;text-align:center;text-decoration:none;border-radius:16px;padding:14px}small{display:block;margin:12px 0 0;font-size:14px;line-height:1.45;color:#A38C93}small b{font:600 14px/1.45 ui-monospace,Menlo,monospace;white-space:nowrap}`
const heart = `<svg viewBox="0 0 24 24" width="54" height="54" aria-hidden="true"><path fill="#FF4F68" d="M12 21C5.500 16.300 2 12.800 2 8.700 2 5.600 4.400 3.200 7.400 3.200c1.800 0 3.500.900 4.600 2.300 1.100-1.400 2.800-2.300 4.600-2.300 3 0 5.400 2.400 5.400 5.500 0 4.100-3.500 7.600-10 12.300z"/></svg>`
const shell = (title, body) => `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"><meta name="robots" content="noindex,nofollow"><meta name="format-detection" content="telephone=no"><title>${title}</title><style>${css}</style></head><body><main>${body}</main></body></html>`
// The code sits behind the # of the link, so it never reaches a server or its log.
const script = `var c=(location.hash||'').slice(1).replace(/[^A-Za-z0-9]/g,'').toUpperCase().slice(0,12);if(c){document.getElementById('c').textContent=c.slice(0,5)+(c.length>5?' '+c.slice(5):'');document.getElementById('go').href='fabinow://code/'+c}else{document.getElementById('w').hidden=true}`
export const invite = {
  scriptHash: createHash('sha256').update(script).digest('base64'),
  page: shell('Fabi', `${heart}<h1>Fabi, on your phone</h1><p>His pulse, his sleep, his day. And a heart to tap that he feels on his wrist.</p>
<ol><li><b>Install TestFlight</b><br>Apple's own app for apps that are not in the store. <a href="https://apps.apple.com/app/testflight/id899247664">Get it here</a>.</li>
<li><b>Install Fabi Now</b><br>Open the invite Apple sent to your mail and tap install.</li>
<li><b>Tap here, on your iPhone</b><br>It lets your phone in. Works once and for 14 days.<span id="w"><a class="go" id="go" href="fabinow://code/">Let me in</a><small>Nothing happens? Open the app, tap "The link does not open" and type <b id="c"></b></small></span></li>
<li><b>Allow notifications</b><br>That is how you hear that he tapped back.</li></ol><script>${script}</script>`),
}
export const privacy = shell('Privacy', `${heart}<h1>Privacy</h1><p>Fabi Now is a private app for one person. It shows how Fabi is doing to his partner, because he wants her to see it.</p>
<h2>What it shows</h2><p>His pulse, sleep, recovery and strain from his own wristband.</p>
<h2>What it keeps about you</h2><p>The taps you send, for up to 30 days in the list of pings, your notification settings, your time zone, the public half of a key made on your phone and the address Apple uses to reach it. No name, no mail address, no location, no contacts.</p>
<h2>Where it goes</h2><p>To one server that belongs to Fabi, in Germany, over an encrypted connection. Nobody else gets it. No ads, no tracking, no analytics.</p>
<h2>Notifications</h2><p>They go through Apple. What goes through Apple has no health value in it, your phone looks that up itself.</p>
<h2>Without his link</h2><p>The app shows made up sample days and sends nothing.</p>
<h2>Delete it</h2><p>Sign out in the settings and the key of your phone is gone from the server. For everything else ask him${process.env.DOOR_MAIL ? ' or write to ' + process.env.DOOR_MAIL : ''}.</p>`)
