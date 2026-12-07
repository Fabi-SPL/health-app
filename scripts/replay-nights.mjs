#!/usr/bin/env node
// Replays the server sleep stager over past nights inside one rolled-back transaction and reports
// which nights a candidate change moves, plus the invariants every night must hold.
//
//   node scripts/replay-nights.mjs                        current live stager, invariants only
//   node scripts/replay-nights.mjs candidate.sql          diff live vs candidate (candidate never commits)
//   node scripts/replay-nights.mjs candidate.sql --expect YYYY-MM-DD,YYYY-MM-DD
//   node scripts/replay-nights.mjs --backtest [truth.json]  score v250 vs backup across labeled set (default supabase/local-seed/replay-truth.json)
//
// Env: SUPABASE_URL (default https://db.speed-running-life.com), SUPABASE_SERVICE_KEY or LUCID_MCP_JSON
// (path to an .mcp.json holding --service-key), LUCID_USER_ID, REPLAY_FROM / REPLAY_TO (dates).
// Output is aggregate per night only. Nothing personal lives in this file; never commit its output.
import fs from 'fs';

const args = process.argv.slice(2);
const backtestIdx = args.indexOf('--backtest');
const candidate = backtestIdx < 0 && args[0] && !args[0].startsWith('--') ? fs.readFileSync(args[0], 'utf8') : null;
const expectIdx = args.indexOf('--expect');
const expected = new Set(expectIdx >= 0 ? args[expectIdx + 1].split(',') : []);

const url = (process.env.SUPABASE_URL || 'https://db.speed-running-life.com') + '/pg/query';
let key = process.env.SUPABASE_SERVICE_KEY;
if (!key) {
  const j = JSON.parse(fs.readFileSync(process.env.LUCID_MCP_JSON || 'C:/Programs/Claude/ee-personal-app/.mcp.json', 'utf8'));
  const a = j.mcpServers['supabase-hetzner'].args;
  key = a[a.indexOf('--service-key') + 1];
}
const user = process.env.LUCID_USER_ID;
if (!user || !/^[0-9a-f-]{36}$/.test(user)) { console.error('set LUCID_USER_ID'); process.exit(2); }

async function runSql(query) {
  const r = await fetch(url, { method: 'POST', headers: { apikey: key, Authorization: 'Bearer ' + key, 'content-type': 'application/json' }, body: JSON.stringify({ query }) });
  const t = await r.text();
  if (!/^\s*[[{]/.test(t)) { console.error('HTTP ' + r.status + ' not JSON: ' + JSON.stringify(t.slice(0, 300))); process.exit(1); }
  const rows = JSON.parse(t);
  if (!r.ok || !Array.isArray(rows)) { console.error('HTTP ' + r.status + ' ' + t.slice(0, 500)); process.exit(1); }
  return rows;
}

if (backtestIdx >= 0) {
  const truthPath = args[backtestIdx + 1] && !args[backtestIdx + 1].startsWith('--')
    ? args[backtestIdx + 1]
    : 'supabase/local-seed/replay-truth.json';
  const truthDoc = JSON.parse(fs.readFileSync(truthPath, 'utf8'));
  const byNight = Object.fromEntries((truthDoc.nights || []).map((n) => [n.night, n]));
  const dates = Object.keys(byNight).sort();
  if (!dates.length) { console.error('No nights in ' + truthPath); process.exit(2); }
  const minD = dates[0], maxD = dates[dates.length - 1];

  const rows = await runSql(`
    SELECT hm.metric_date::text AS night,
           (hm.metric_date - 1)::text AS evening,
           hm.resting_hr AS rhr,
           round(hm.hrv_avg::numeric, 1) AS hrv,
           to_char(hm.sleep_start AT TIME ZONE 'Europe/Berlin', 'HH24:MI') AS hm_onset,
           extract(epoch FROM hm.sleep_start)::bigint AS hm_ep,
           (SELECT to_char(s.sleep_onset_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')
              FROM smart_wake_sessions s
             WHERE s.user_id = hm.user_id AND s.sleep_onset_at IS NOT NULL
               AND s.armed_at >= ((hm.metric_date - 1)::timestamp + interval '12 hours') AT TIME ZONE 'Europe/Berlin'
               AND s.armed_at <  (hm.metric_date::timestamp + interval '10 hours') AT TIME ZONE 'Europe/Berlin'
             ORDER BY s.armed_at DESC LIMIT 1) AS old_alm_onset,
           (SELECT extract(epoch FROM s.sleep_onset_at)::bigint
              FROM smart_wake_sessions s
             WHERE s.user_id = hm.user_id AND s.sleep_onset_at IS NOT NULL
               AND s.armed_at >= ((hm.metric_date - 1)::timestamp + interval '12 hours') AT TIME ZONE 'Europe/Berlin'
               AND s.armed_at <  (hm.metric_date::timestamp + interval '10 hours') AT TIME ZONE 'Europe/Berlin'
             ORDER BY s.armed_at DESC LIMIT 1) AS old_alm_ep,
           to_char(public.detect_live_sleep_onset(
             hm.user_id,
             ((hm.metric_date - 1)::text || ' 20:00:00')::timestamp AT TIME ZONE 'Europe/Berlin',
             (hm.metric_date::text || ' 11:00:00')::timestamp AT TIME ZONE 'Europe/Berlin',
             'Europe/Berlin'
           ) AT TIME ZONE 'Europe/Berlin', 'HH24:MI') AS new_alm_onset,
           extract(epoch FROM public.detect_live_sleep_onset(
             hm.user_id,
             ((hm.metric_date - 1)::text || ' 20:00:00')::timestamp AT TIME ZONE 'Europe/Berlin',
             (hm.metric_date::text || ' 11:00:00')::timestamp AT TIME ZONE 'Europe/Berlin',
             'Europe/Berlin'
           ))::bigint AS new_alm_ep,
           bk.alcohol_impact AS old_alc,
           round(bk.alcohol_drinks_est::numeric, 1) AS old_est,
           bk.illness_v2_tier AS old_ill_tier,
           bk.illness_v2_score AS old_ill_score,
           hm.alcohol_impact AS new_alc,
           round(hm.alcohol_drinks_est::numeric, 1) AS new_est,
           hm.illness_v2_tier AS new_ill_tier,
           hm.illness_v2_score AS new_ill_score,
           na.deviation_sigma AS dev_sigma,
           na.passive_verdict,
           na.verdict,
           na.rr_sleep_pct,
           na.resp_clean,
           na.deep_sleep_flag
      FROM health_metrics hm
      LEFT JOIN health_metrics_v250_backup bk ON bk.user_id = hm.user_id AND bk.metric_date = hm.metric_date
      LEFT JOIN night_assessments_v250 na ON na.user_id = hm.user_id AND na.metric_date = hm.metric_date
     WHERE hm.user_id = '${user}'::uuid
       AND hm.metric_date BETWEEN date '${minD}' AND date '${maxD}'
       AND hm.sleep_complete IS TRUE
     ORDER BY hm.metric_date;
  `);

  const cm = { oldCard: { tp: 0, fn: 0, fp: 0, tn: 0 }, oldAlc: { tp: 0, fn: 0, fp: 0, tn: 0 }, newPass: { tp: 0, ambig: 0, ill: 0, fn: 0, fp: 0, tn: 0 }, newLive: { tp: 0, fn: 0, fp: 0, tn: 0 }, illHitOld: 0, illHitNew: 0, sickN: 0 };
  const oldOnsetErr = [], newOnsetErr = [];
  let newOnsetMiss = 0, flipped = 0, lowRr = 0, stuckRr = 0;

  for (const r of rows) {
    if (r.rr_sleep_pct != null && Number(r.rr_sleep_pct) < 40) lowRr++;
    if (r.resp_clean === false) stuckRr++;
    if ((Number(r.old_alc) >= 1) !== (Number(r.new_alc) >= 1)) flipped++;
    if (r.old_alm_ep != null && r.hm_ep != null) oldOnsetErr.push(Math.abs(Math.round((Number(r.old_alm_ep) - Number(r.hm_ep)) / 60)));
    if (r.new_alm_ep == null) newOnsetMiss++;
    else if (r.hm_ep != null) newOnsetErr.push(Math.abs(Math.round((Number(r.new_alm_ep) - Number(r.hm_ep)) / 60)));

    const meta = byNight[r.night];
    if (!meta || meta.truth === 'uncertain') continue;
    const isDrk = meta.truth === 'drinking';
    if (meta.truth === 'sick') {
      cm.sickN++;
      if (r.old_ill_tier === 'yellow' || r.old_ill_tier === 'red') cm.illHitOld++;
      if (r.new_ill_tier === 'yellow' || r.new_ill_tier === 'red') cm.illHitNew++;
    }
    const oc = Number(r.old_est || 0) > 0;
    const oa = Number(r.old_alc || 0) >= 1;
    const nl = Number(r.new_alc || 0) >= 1;
    if (isDrk) {
      oc ? cm.oldCard.tp++ : cm.oldCard.fn++;
      oa ? cm.oldAlc.tp++ : cm.oldAlc.fn++;
      nl ? cm.newLive.tp++ : cm.newLive.fn++;
      if (r.passive_verdict === 'off_baseline_likely_alcohol') cm.newPass.tp++;
      else if (r.passive_verdict === 'off_baseline_ambiguous') cm.newPass.ambig++;
      else if (r.passive_verdict === 'off_baseline_likely_illness') cm.newPass.ill++;
      else cm.newPass.fn++;
    } else {
      oc ? cm.oldCard.fp++ : cm.oldCard.tn++;
      oa ? cm.oldAlc.fp++ : cm.oldAlc.tn++;
      nl ? cm.newLive.fp++ : cm.newLive.tn++;
      if (r.passive_verdict === 'off_baseline_likely_alcohol') cm.newPass.fp++;
      else cm.newPass.tn++;
    }
  }
  const pct = (a, p) => { if (!a.length) return null; const s = [...a].sort((x, y) => x - y); return s[Math.floor((s.length - 1) * p)]; };
  console.log(JSON.stringify({
    window: { from: minD, to: maxD, complete_nights: rows.length },
    confusion: cm,
    history_flips: flipped,
    low_sleep_rr_nights: lowRr,
    stuck_resp_nights: stuckRr,
    onset_vs_scorer_min: {
      old_live: { n: oldOnsetErr.length, median: pct(oldOnsetErr, 0.5), p90: pct(oldOnsetErr, 0.9), max: Math.max(...oldOnsetErr) },
      new_v250: { n: newOnsetErr.length, misses: newOnsetMiss, median: pct(newOnsetErr, 0.5), p90: pct(newOnsetErr, 0.9), max: Math.max(...newOnsetErr) },
    },
    recalled_onset_checks: rows
      .filter((r) => byNight[r.night]?.recalled_onset_cet)
      .map((r) => ({ evening: r.evening, recalled: byNight[r.night].recalled_onset_cet, hm: r.hm_onset, old_live: r.old_alm_onset, new_v250: r.new_alm_onset })),
  }, null, 2));
  process.exit(0);
}
const from = process.env.REPLAY_FROM || new Date(Date.now() - 62 * 864e5).toISOString().slice(0, 10);
const to = process.env.REPLAY_TO || new Date().toISOString().slice(0, 10);
for (const d of [from, to]) if (!/^\d{4}-\d{2}-\d{2}$/.test(d)) { console.error('bad date ' + d); process.exit(2); }

const summary = (fn) => `
  select d.d::date::text night, x.*
    from generate_series(date '${from}', date '${to}', interval '1 day') d(d),
    lateral (
      with m as (select * from ${fn}('${user}'::uuid, d.d::date)),
      b as (select n_stage, count(*) len from (
              select n_stage, row_number() over (order by n_m_ts) - row_number() over (partition by n_stage order by n_m_ts) g
                from m where not n_pre_onset) r group by n_stage, g)
      select count(*) mins,
             count(*) filter (where n_stage <> 'awake' and not n_pre_onset) asleep,
             count(*) filter (where n_stage = 'deep') deep,
             count(*) filter (where n_stage = 'rem') rem,
             count(distinct n_m_ts) uniq,
             to_char(min(n_m_ts) filter (where not n_pre_onset) at time zone 'Europe/Berlin', 'MM-DD HH24:MI') onset,
             to_char(max(n_m_ts) at time zone 'Europe/Berlin', 'MM-DD HH24:MI') last,
             (select min(len) from b where n_stage = 'deep') min_deep_bout
        from m) x
   order by 1`;

let q = 'begin;\ncreate temp table r_live as ' + summary('sleep_night_minutes') + ';\n';
if (candidate) q += candidate.trim().replace(/;\s*$/, '') + ';\ncreate temp table r_cand as ' + summary('sleep_night_minutes') + ';\n';
else q += 'create temp table r_cand as select * from r_live;\n';
q += `select l.*, row_to_json(c) cand from r_live l join r_cand c using (night) order by night;\nrollback;\n`;

const r = await fetch(url, { method: 'POST', headers: { apikey: key, Authorization: 'Bearer ' + key, 'content-type': 'application/json' }, body: JSON.stringify({ query: q }) });
const t = await r.text();
if (!/^\s*[[{]/.test(t)) { console.error('HTTP ' + r.status + ' not JSON: ' + JSON.stringify(t.slice(0, 300))); process.exit(1); }
const rows = JSON.parse(t);
if (!r.ok || !Array.isArray(rows)) { console.error('HTTP ' + r.status + ' ' + t.slice(0, 500)); process.exit(1); }

const fields = ['mins', 'asleep', 'deep', 'rem', 'onset', 'last'];
let changed = 0, unexpected = 0, broken = 0;
for (const l of rows) {
  const c = l.cand;
  const diff = fields.filter((f) => String(l[f]) !== String(c[f]));
  const bad = [];
  if (+c.uniq !== +c.mins) bad.push('duplicate minutes');
  if (+c.asleep > 0 && +c.deep / +c.asleep > 0.30) bad.push('deep > 30 %');
  if (+c.asleep > 0 && +c.rem / +c.asleep > 0.35) bad.push('rem > 35 %');
  if (c.min_deep_bout != null && +c.min_deep_bout < 8) bad.push('deep bout ' + c.min_deep_bout + ' min');
  if (+c.mins > 17 * 60) bad.push('more minutes than the window');
  if (diff.length) {
    changed++;
    if (candidate && !expected.has(l.night)) unexpected++;
    console.log(`${l.night} CHANGED ${diff.map((f) => `${f} ${l[f]} -> ${c[f]}`).join(', ')}${expected.has(l.night) ? ' (expected)' : ''}`);
  }
  if (bad.length) { broken++; console.log(`${l.night} INVARIANT ${bad.join(', ')}`); }
}
console.log(`${rows.length} nights ${from}..${to}: ${changed} changed, ${unexpected} unexpected, ${broken} invariant failures`);
process.exit(unexpected || broken ? 1 : 0);
