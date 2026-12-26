-- v264: the whole day, every minute, one recipe.
-- strap_records   the strap's own one-second records exactly as it stored them (motion, skin contact, raw temperature)
-- body_minutes    one row per minute: pulse, beats, HRV and breathing worked out the same way for live and refilled time
-- body_days       how complete each day is, and why seconds are missing
-- Additive. Nothing here feeds sleep stages, scores or the alarm.

SET lock_timeout = '2s';

CREATE TABLE IF NOT EXISTS public.strap_records (
  user_id    uuid        NOT NULL,
  minute     timestamptz NOT NULL,
  n          smallint    NOT NULL,
  hr         real,
  beats      smallint,
  motion_mg  real,
  contact    real,
  temp_raw   real,
  recs       bytea       NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, minute)
);

CREATE TABLE IF NOT EXISTS public.body_minutes (
  user_id    uuid        NOT NULL,
  minute     timestamptz NOT NULL,
  sec        smallint    NOT NULL,
  live_sec   smallint    NOT NULL,
  hr         real,
  hr_min     smallint,
  hr_max     smallint,
  beats      smallint    NOT NULL DEFAULT 0,
  rmssd      real,
  resp       real,
  motion_mg  real,
  contact    real,
  temp_raw   real,
  PRIMARY KEY (user_id, minute)
);

CREATE TABLE IF NOT EXISTS public.body_days (
  user_id       uuid     NOT NULL,
  day           date     NOT NULL,
  day_sec       integer  NOT NULL,
  pulse_pct     numeric  NOT NULL,
  live_pct      numeric  NOT NULL,
  beats_pct     numeric  NOT NULL,
  hrv_pct       numeric  NOT NULL,
  resp_pct      numeric  NOT NULL,
  motion_pct    numeric  NOT NULL,
  longest_hole  integer  NOT NULL,
  hole_at       timestamptz,
  hole_cause    text,
  computed_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, day)
);

ALTER TABLE public.strap_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.body_minutes  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.body_days     ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "own strap records read" ON public.strap_records;
DROP POLICY IF EXISTS "own body minutes read"  ON public.body_minutes;
DROP POLICY IF EXISTS "own body days read"     ON public.body_days;
CREATE POLICY "own strap records read" ON public.strap_records FOR SELECT TO authenticated USING (auth.uid() = user_id);
CREATE POLICY "own body minutes read"  ON public.body_minutes  FOR SELECT TO authenticated USING (auth.uid() = user_id);
CREATE POLICY "own body days read"     ON public.body_days     FOR SELECT TO authenticated USING (auth.uid() = user_id);
REVOKE ALL ON public.strap_records, public.body_minutes, public.body_days FROM anon, authenticated, PUBLIC;
GRANT SELECT ON public.strap_records, public.body_minutes, public.body_days TO authenticated;
GRANT ALL    ON public.strap_records, public.body_minutes, public.body_days TO service_role;

-- 93-byte records back to back. Bad ones are skipped, never an error, so one broken record cannot block the phone's queue.
CREATE OR REPLACE FUNCTION public.strap_records_store(p_user uuid, p_recs bytea)
 RETURNS integer
 LANGUAGE plv8
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  const SIZE = 93, now = Date.now() / 1000;
  const dv = b => new DataView(b.buffer, b.byteOffset, b.byteLength);
  const minutes = new Map();
  const add = (bytes, fresh) => {
    const v = dv(bytes);
    let kept = 0;
    for (let o = 0; o + SIZE <= bytes.length; o += SIZE) {
      const t = v.getUint32(o + 4, true);
      if (t < 1700000000 || t > now + 86400) continue;
      const m = t - t % 60;
      if (!minutes.has(m)) { if (!fresh) continue; minutes.set(m, new Map()); }
      minutes.get(m).set(t * 65536 + v.getUint16(o + 8, true), bytes.slice(o, o + SIZE));
      kept++;
    }
    return kept;
  };
  const taken = add(p_recs, true);
  if (!minutes.size) return 0;

  plv8.execute("SELECT pg_advisory_xact_lock(hashtext('strap_records'), hashtext($1::text))", [p_user]);
  const old = plv8.execute(
    "SELECT recs FROM strap_records WHERE user_id = $1 AND minute IN (SELECT to_timestamp(x) FROM unnest($2::float8[]) x)",
    [p_user, [...minutes.keys()]]);
  for (const r of old) add(r.recs, false);

  const mid = a => { if (!a.length) return null; a.sort((x, y) => x - y); return a[a.length >> 1]; };
  for (const [m, recs] of minutes) {
    const keys = [...recs.keys()].sort((a, b) => a - b);
    const out = new Uint8Array(keys.length * SIZE);
    let hrSum = 0, hrN = 0, beats = 0, on = 0, moved = 0, pairs = 0, prev = null;
    const temps = [];
    keys.forEach((k, i) => {
      const b = recs.get(k), v = dv(b);
      out.set(b, i * SIZE);
      const t = v.getUint32(4, true), hr = b[14];
      if (hr >= 25 && hr <= 220) { hrSum += hr; hrN++; }
      for (let j = 0; j < Math.min(b[15], 4); j++) if (v.getUint16(16 + 2 * j, true) > 0) beats++;
      if (b[48] > 0) { on++; temps.push(v.getUint16(65, true)); }
      const g = [v.getFloat32(33, true), v.getFloat32(37, true), v.getFloat32(41, true)];
      const ok = g.every(x => Number.isFinite(x) && Math.abs(x) < 9);
      if (ok && prev && t - prev.t <= 1) {
        moved += Math.hypot(g[0] - prev.g[0], g[1] - prev.g[1], g[2] - prev.g[2]);
        pairs++;
      }
      prev = ok ? { t, g } : null;
    });
    plv8.execute(
      "INSERT INTO strap_records (user_id, minute, n, hr, beats, motion_mg, contact, temp_raw, recs) " +
      "VALUES ($1, to_timestamp($2::float8), $3, $4, $5, $6, $7, $8, $9) " +
      "ON CONFLICT (user_id, minute) DO UPDATE SET n = EXCLUDED.n, hr = EXCLUDED.hr, beats = EXCLUDED.beats, " +
      "motion_mg = EXCLUDED.motion_mg, contact = EXCLUDED.contact, temp_raw = EXCLUDED.temp_raw, recs = EXCLUDED.recs, updated_at = now()",
      [p_user, m, keys.length, hrN ? hrSum / hrN : null, beats, pairs ? 1000 * moved / pairs : null, on / keys.length, mid(temps), out]);
  }
  return taken;
$function$;

CREATE OR REPLACE FUNCTION public.strap_records_in(p_b64 text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not signed in' USING ERRCODE = '42501'; END IF;
  IF length(p_b64) > 2000000 THEN RAISE EXCEPTION 'too large' USING ERRCODE = '22023'; END IF;
  RETURN public.strap_records_store(auth.uid(), decode(p_b64, 'base64'));
END;
$function$;

-- HRV (last 30 beats) and breathing (last 60 beats) follow HRVEngine.swift beat for beat, so a refilled minute reads
-- the same as a live one. Averages over the minute; no value is carried over from an earlier minute.
-- A minute the strap handed over in full is read from strap_records alone: every second, on the strap's own clock.
CREATE OR REPLACE FUNCTION public.refresh_body_minutes(p_user uuid, p_from timestamptz, p_to timestamptz)
 RETURNS integer
 LANGUAGE plv8
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  const FS = 4, F0 = 0.1, STEP = 0.005, BINS = 81, MAXN = 480;
  const from = plv8.execute("SELECT extract(epoch FROM date_trunc('minute', $1::timestamptz))::float8 AS e", [p_from])[0].e;
  const to   = plv8.execute("SELECT extract(epoch FROM date_trunc('minute', $1::timestamptz))::float8 AS e", [p_to])[0].e;
  if (!(to > from)) return 0;

  const C = new Float64Array(BINS * MAXN), S = new Float64Array(BINS * MAXN);
  for (let b = 0; b < BINS; b++) for (let i = 0; i < MAXN; i++) {
    const a = 2 * Math.PI * (F0 + b * STEP) * i / FS;
    C[b * MAXN + i] = Math.cos(a); S[b * MAXN + i] = Math.sin(a);
  }
  const breathing = w => {
    let total = 0; for (const r of w) total += r;
    const n = Math.min(MAXN, Math.floor(total / 1000 * FS));
    if (n < 16) return null;
    const cum = [0]; for (const r of w) cum.push(cum[cum.length - 1] + r / 1000);
    const y = new Float64Array(n);
    let j = 0, sy = 0, sxy = 0;
    for (let i = 0; i < n; i++) {
      const t = i / FS;
      while (j < cum.length - 2 && cum[j + 1] < t) j++;
      const span = cum[j + 1] - cum[j], fr = span > 0 ? Math.min(1, Math.max(0, (t - cum[j]) / span)) : 0;
      const a = w[Math.min(j, w.length - 1)], b = w[Math.min(j + 1, w.length - 1)];
      y[i] = a + (b - a) * fr; sy += y[i]; sxy += i * y[i];
    }
    const sx = (n - 1) * n / 2, sxx = (n - 1) * n * (2 * n - 1) / 6, den = n * sxx - sx * sx;
    if (!den) return null;
    const k = (n * sxy - sx * sy) / den, c = (sy - k * sx) / n;
    for (let i = 0; i < n; i++) y[i] -= c + k * i;
    let best = 0, at = -1, sum = 0;
    for (let b = 0; b < BINS; b++) {
      let re = 0, im = 0; const o = b * MAXN;
      for (let i = 0; i < n; i++) { re += y[i] * C[o + i]; im += y[i] * S[o + i]; }
      const p = re * re + im * im; sum += p;
      if (p > best) { best = p; at = b; }
    }
    if (at <= 1 || at >= BINS - 2 || best / (sum / BINS) < 2.5) return null;
    const bpm = (F0 + at * STEP) * 60;
    return bpm >= 8 && bpm <= 25 ? bpm : null;
  };

  const strap = plv8.execute(
    "SELECT extract(epoch FROM minute)::float8 AS m, n, hr, beats, motion_mg, contact, temp_raw, CASE WHEN n >= 50 THEN recs END AS recs " +
    "FROM strap_records WHERE user_id = $1 AND minute >= to_timestamp($2) AND minute < to_timestamp($3)", [p_user, from - 180, to]);
  const full = new Set(), T = [], H = [], B = [];
  for (const s of strap) {
    if (!s.recs) continue;
    full.add(s.m);
    const v = new DataView(s.recs.buffer, s.recs.byteOffset, s.recs.byteLength);
    for (let o = 0; o + 93 <= s.recs.length; o += 93) {
      const rr = [];
      for (let j = 0; j < Math.min(s.recs[o + 15], 4); j++) { const x = v.getUint16(o + 16 + 2 * j, true); if (x > 0) rr.push(x); }
      T.push(v.getUint32(o + 4, true) + v.getUint16(o + 8, true) / 32768 % 1); H.push(s.recs[o + 14]); B.push(rr);
    }
    s.recs = null;
  }

  const M = new Map();
  const get = m => { let x = M.get(m); if (!x) { x = { live: 0, old: 0, hs: 0, hn: 0, lo: 999, hi: 0, beats: 0, rm: [], br: [] }; M.set(m, x); } return x; };
  let buf = [], n = 0, last = -1e12;

  const cur = plv8.prepare(
    "SELECT extract(epoch FROM recorded_at)::float8 AS t, heart_rate AS hr, rr_intervals AS rr, source = 'whoop_ble' AS live " +
    "FROM realtime_health WHERE user_id = $1 AND recorded_at >= to_timestamp($2) AND recorded_at < to_timestamp($3) " +
    "AND source IN ('whoop_ble', 'whoop_ble_backfill', 'whoop_ble_history', 'whoop_v25_ppg', 'app_log_recovery') ORDER BY recorded_at",
    ['uuid', 'float8', 'float8']).cursor([p_user, from - 180, to]);
  let rows;
  while ((rows = cur.fetch(5000)) && rows.length) for (const r of rows) {
    const m = Math.floor(r.t / 60) * 60;
    if (r.hr >= 25 && r.hr <= 220) { const x = get(m); if (r.live) x.live++; else x.old++; }
    if (!full.has(m)) { T.push(r.t); H.push(r.hr); B.push(r.rr); }
  }
  cur.close();

  const order = T.map((_, i) => i).sort((a, b) => T[a] - T[b]);
  for (const i of order) {
    const t = T[i], hr = H[i], rr = B[i], x = get(Math.floor(t / 60) * 60);
    if (hr >= 25 && hr <= 220) { x.hs += hr; x.hn++; if (hr < x.lo) x.lo = hr; if (hr > x.hi) x.hi = hr; }
    if (!rr || !rr.length) continue;
    if (t - last > 60) { buf = []; n = 0; }
    last = t;
    for (const v0 of rr) {
      const v = Number(v0);
      if (!(v >= 250 && v <= 2400)) continue;
      x.beats++;
      if (buf.length) {
        const s = buf.slice(-5).sort((a, b) => a - b), md = s[s.length >> 1];
        if (Math.abs(v - md) / md > 0.20) continue;
      }
      buf.push(v); if (buf.length > 120) buf.shift();
      n++;
      if (buf.length >= 30 && n % 10 === 0) {
        const w = buf.slice(-30); let q = 0;
        for (let i = 1; i < w.length; i++) q += (w[i] - w[i - 1]) ** 2;
        x.rm.push(Math.sqrt(q / (w.length - 1)));
        const b = breathing(buf.slice(-60)); if (b !== null) x.br.push(b);
      }
    }
  }
  for (const s of strap) get(s.m).strap = s;

  const avg = a => a.length ? a.reduce((p, c) => p + c, 0) / a.length : null;
  const A = { m: [], sec: [], live: [], hr: [], lo: [], hi: [], beats: [], rm: [], br: [], mo: [], co: [], te: [] };
  for (const [m, x] of M) {
    if (m < from || m >= to) continue;
    const s = x.strap, worn = s && s.hr !== null;
    const live = Math.min(60, x.live), sec = Math.max(Math.min(60, x.live + x.old), worn ? Math.min(60, s.n) : 0);
    if (!sec && !s) continue;
    A.m.push(m); A.sec.push(sec); A.live.push(live);
    A.hr.push(x.hn ? x.hs / x.hn : (s ? s.hr : null));
    A.lo.push(x.hn ? x.lo : null); A.hi.push(x.hn ? x.hi : null);
    A.beats.push(x.beats);
    A.rm.push(avg(x.rm)); A.br.push(avg(x.br));
    A.mo.push(s ? s.motion_mg : null); A.co.push(s ? s.contact : null); A.te.push(s ? s.temp_raw : null);
  }
  if (!A.m.length) return 0;
  plv8.execute(
    "INSERT INTO body_minutes (user_id, minute, sec, live_sec, hr, hr_min, hr_max, beats, rmssd, resp, motion_mg, contact, temp_raw) " +
    "SELECT $1, to_timestamp(u.m), u.sec, u.live, u.hr, u.lo, u.hi, u.beats, u.rm, u.br, u.mo, u.co, u.te FROM unnest(" +
    "$2::float8[], $3::int[], $4::int[], $5::float8[], $6::int[], $7::int[], $8::int[], $9::float8[], $10::float8[], $11::float8[], $12::float8[], $13::float8[]) " +
    "AS u(m, sec, live, hr, lo, hi, beats, rm, br, mo, co, te) " +
    "ON CONFLICT (user_id, minute) DO UPDATE SET sec = EXCLUDED.sec, live_sec = EXCLUDED.live_sec, hr = EXCLUDED.hr, " +
    "hr_min = EXCLUDED.hr_min, hr_max = EXCLUDED.hr_max, beats = EXCLUDED.beats, rmssd = EXCLUDED.rmssd, resp = EXCLUDED.resp, " +
    "motion_mg = EXCLUDED.motion_mg, contact = EXCLUDED.contact, temp_raw = EXCLUDED.temp_raw " +
    "WHERE (body_minutes.sec, body_minutes.live_sec, body_minutes.beats, body_minutes.rmssd, body_minutes.resp, body_minutes.motion_mg) " +
    "IS DISTINCT FROM (EXCLUDED.sec, EXCLUDED.live_sec, EXCLUDED.beats, EXCLUDED.rmssd, EXCLUDED.resp, EXCLUDED.motion_mg)",
    [p_user, A.m, A.sec, A.live, A.hr, A.lo, A.hi, A.beats, A.rm, A.br, A.mo, A.co, A.te]);
  return A.m.length;
$function$;

-- A day in Berlin time (23, 24 or 25 h). Today counts up to now.
CREATE OR REPLACE FUNCTION public.refresh_body_days(p_user uuid, p_from date, p_to date)
 RETURNS integer
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH d AS (
    SELECT g::date AS day, g AT TIME ZONE 'Europe/Berlin' AS a,
           LEAST((g + interval '1 day') AT TIME ZONE 'Europe/Berlin', date_trunc('minute', now())) AS b
      FROM generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') g
  ), m AS (
    SELECT d.day, d.a, d.b, x.minute, x.sec, x.live_sec, x.beats, x.rmssd, x.resp, x.motion_mg
      FROM d JOIN body_minutes x ON x.user_id = p_user AND x.minute >= d.a AND x.minute < d.b
  ), s AS (
    SELECT day, sum(sec) sec, sum(live_sec) live, count(*) FILTER (WHERE beats >= 10) bt,
           count(rmssd) hv, count(resp) rp, count(motion_mg) mo
      FROM m GROUP BY day
  ), e AS (
    SELECT day, minute FROM m WHERE sec > 0
    UNION ALL SELECT day, a - interval '1 minute' FROM d WHERE b > a
    UNION ALL SELECT day, b FROM d WHERE b > a
  ), h AS (
    SELECT DISTINCT ON (day) day, at, mins FROM (
      SELECT day, minute + interval '1 minute' AS at,
             (extract(epoch FROM lead(minute) OVER (PARTITION BY day ORDER BY minute) - minute) / 60)::int - 1 AS mins
        FROM e) z
     WHERE mins IS NOT NULL ORDER BY day, mins DESC, at
  ), ins AS (
    INSERT INTO body_days (user_id, day, day_sec, pulse_pct, live_pct, beats_pct, hrv_pct, resp_pct, motion_pct, longest_hole, hole_at, hole_cause)
    SELECT p_user, d.day, t.secs,
           round(100.0 * COALESCE(s.sec, 0)  / t.secs, 1), round(100.0 * COALESCE(s.live, 0) / t.secs, 1),
           round(6000.0 * COALESCE(s.bt, 0)  / t.secs, 1), round(6000.0 * COALESCE(s.hv, 0) / t.secs, 1),
           round(6000.0 * COALESCE(s.rp, 0)  / t.secs, 1), round(6000.0 * COALESCE(s.mo, 0) / t.secs, 1),
           h.mins, CASE WHEN h.mins > 0 THEN h.at END,
           CASE WHEN h.mins > 0 THEN (
             SELECT o.cause FROM strap_outages o
              WHERE o.user_id = p_user AND o.started_at < h.at + make_interval(mins => h.mins) AND o.ended_at > h.at
              ORDER BY LEAST(o.ended_at, h.at + make_interval(mins => h.mins)) - GREATEST(o.started_at, h.at) DESC LIMIT 1) END
      FROM d CROSS JOIN LATERAL (SELECT extract(epoch FROM d.b - d.a)::int AS secs) t
      LEFT JOIN s USING (day) JOIN h USING (day)
     WHERE t.secs > 0
    ON CONFLICT (user_id, day) DO UPDATE SET day_sec = EXCLUDED.day_sec, pulse_pct = EXCLUDED.pulse_pct, live_pct = EXCLUDED.live_pct,
      beats_pct = EXCLUDED.beats_pct, hrv_pct = EXCLUDED.hrv_pct, resp_pct = EXCLUDED.resp_pct, motion_pct = EXCLUDED.motion_pct,
      longest_hole = EXCLUDED.longest_hole, hole_at = EXCLUDED.hole_at, hole_cause = EXCLUDED.hole_cause, computed_at = now()
    RETURNING 1)
  SELECT count(*)::int FROM ins;
$function$;

-- Every 15 min the last 3 h, every hour the last 2 days, at 12:11 UTC the last 15 days: whatever the strap hands over late is counted.
CREATE OR REPLACE FUNCTION public.body_tick(p_user uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_first boolean := extract(minute FROM now()) < 15;
  v_back interval := CASE WHEN v_first AND extract(hour FROM now()) = 12 THEN interval '15 days'
                          WHEN v_first THEN interval '2 days' ELSE interval '3 hours' END;
  v_today date := (now() AT TIME ZONE 'Europe/Berlin')::date;
  v_at timestamptz := now() - v_back;
BEGIN
  WHILE v_at < now() LOOP
    PERFORM public.refresh_body_minutes(p_user, v_at, LEAST(v_at + interval '1 day', now()));
    v_at := v_at + interval '1 day';
  END LOOP;
  PERFORM public.refresh_body_days(p_user, ((now() - v_back) AT TIME ZONE 'Europe/Berlin')::date, v_today);
END;
$function$;

REVOKE ALL ON FUNCTION public.strap_records_store(uuid, bytea), public.refresh_body_minutes(uuid, timestamptz, timestamptz),
  public.refresh_body_days(uuid, date, date), public.body_tick(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.strap_records_in(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.strap_records_in(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.strap_records_store(uuid, bytea), public.refresh_body_minutes(uuid, timestamptz, timestamptz),
  public.refresh_body_days(uuid, date, date), public.body_tick(uuid) TO service_role;

-- One number per day (body_days) and one row in health_watch when a finished day still has a hole after a day and a half.
-- The old daily check counted live minutes only and called full days low.
CREATE OR REPLACE FUNCTION public.ble_daily_coverage_monitor(p_threshold numeric DEFAULT 55)
 RETURNS health_coverage_daily
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_user uuid := '372210e5-1dda-41b3-b759-5ff72293b8ff';
  v_day date := (now() AT TIME ZONE 'Europe/Berlin')::date - 1;
  v_start timestamptz := (v_day::timestamp AT TIME ZONE 'Europe/Berlin');
  v_end   timestamptz := ((v_day + 1)::timestamp AT TIME ZONE 'Europe/Berlin');
  v_live int; v_waking int; v_backfill int; v_full int;
  v_cov numeric; v_wcov numeric;
  v_row public.health_coverage_daily;
BEGIN
  SELECT count(DISTINCT date_trunc('minute', recorded_at)) INTO v_live
  FROM public.realtime_health
  WHERE user_id = v_user AND source = 'whoop_ble' AND heart_rate > 30
    AND recorded_at >= v_start AND recorded_at < v_end;

  SELECT count(DISTINCT date_trunc('minute', recorded_at)) INTO v_waking
  FROM public.realtime_health
  WHERE user_id = v_user AND source = 'whoop_ble' AND heart_rate > 30
    AND recorded_at >= v_start AND recorded_at < v_end
    AND (recorded_at AT TIME ZONE 'Europe/Berlin')::time >= TIME '08:00';

  SELECT count(*) INTO v_backfill
  FROM public.realtime_health
  WHERE user_id = v_user AND source = 'whoop_ble_backfill'
    AND recorded_at >= v_start AND recorded_at < v_end;

  -- Minutes the strap handed over later count: a day that is full in the end is no alarm.
  SELECT count(DISTINCT date_trunc('minute', recorded_at)) INTO v_full
  FROM public.realtime_health
  WHERE user_id = v_user AND heart_rate > 30
    AND recorded_at >= v_start AND recorded_at < v_end;

  v_cov := round(v_live / 1440.0 * 100, 1);
  v_wcov := round(v_waking / 960.0 * 100, 1);  -- 08:00-24:00 = 960 min

  INSERT INTO public.health_coverage_daily
    (day, user_id, live_minutes, coverage_pct, waking_minutes, waking_coverage_pct, backfill_rows, computed_at)
  VALUES (v_day, v_user, v_live, v_cov, v_waking, v_wcov, v_backfill, now())
  ON CONFLICT (day) DO UPDATE SET
    live_minutes = EXCLUDED.live_minutes,
    coverage_pct = EXCLUDED.coverage_pct,
    waking_minutes = EXCLUDED.waking_minutes,
    waking_coverage_pct = EXCLUDED.waking_coverage_pct,
    backfill_rows = EXCLUDED.backfill_rows,
    computed_at = now()
  RETURNING * INTO v_row;

  INSERT INTO public.bridge_logs(user_id, source, category, key, value, content, created_at)
  VALUES (v_user, 'server', 'coverage_monitor', 'daily_coverage',
          format('day=%s live_min=%s coverage=%s%% waking=%s%% backfill_rows=%s',
                 v_day, v_live, v_cov, v_wcov, v_backfill),
          format('day=%s live_min=%s coverage=%s%% waking=%s%% backfill_rows=%s',
                 v_day, v_live, v_cov, v_wcov, v_backfill), now());

  IF v_full / 14.4 < p_threshold THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.notification_queue
      WHERE user_id = v_user AND type = 'ble_coverage'
        AND (context_data->>'day') = v_day::text
    ) THEN
      INSERT INTO public.notification_queue(user_id, type, scheduled_for, title, body, context_data)
      VALUES (v_user, 'ble_coverage', now(),
        'Biometric coverage low',
        format('%s: %s of 1440 min have a pulse, refilled ones included.', v_day, v_full),
        jsonb_build_object('day', v_day::text, 'coverage_pct', v_cov, 'live_minutes', v_live, 'full_minutes', v_full, 'waking_pct', v_wcov));
    END IF;
  END IF;

  RETURN v_row;
END $function$;

CREATE OR REPLACE VIEW public.health_watch AS
SELECT 'night_short'::text AS kind,
    h.metric_date::timestamp with time zone AS at,
    format('night %s scored complete with %s h asleep'::text, h.metric_date, h.sleep_hours) AS detail
   FROM health_metrics h
  WHERE h.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND h.metric_date >= ((now() AT TIME ZONE 'Europe/Berlin'::text)::date - 3) AND h.night_data = 'complete'::text AND h.sleep_hours < 4::numeric
UNION ALL
 SELECT 'night_backfill_missing'::text AS kind,
    o.started_at AS at,
    format('%s min silent from %s, %s min came back, ended %s'::text, o.minutes, to_char((o.started_at AT TIME ZONE 'Europe/Berlin'::text), 'MM-DD HH24:MI'::text), COALESCE(o.recovered_min, 0), to_char((o.ended_at AT TIME ZONE 'Europe/Berlin'::text), 'MM-DD HH24:MI'::text)) AS detail
   FROM strap_outages o
  WHERE o.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND o.night AND o.started_at > (now() - '3 days'::interval) AND o.ended_at < (now() - '02:00:00'::interval) AND o.minutes >= 30 AND COALESCE(o.recovered_min, 0)::numeric < (o.minutes::numeric * 0.8)
UNION ALL
 SELECT 'alarm_session_open'::text AS kind,
    s.armed_at AS at,
    format('session %s still %s'::text, s.id, s.status) AS detail
   FROM smart_wake_sessions s
  WHERE s.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND (s.status <> ALL (ARRAY['done'::text, 'cancelled'::text, 'fired'::text, 'expired'::text])) AND s.armed_at < (now() - '18:00:00'::interval) AND s.armed_at > (now() - '3 days'::interval)
UNION ALL
 SELECT 'phone_asleep_daytime'::text AS kind,
    min(b.created_at) AS at,
    format('%s strap events with sleep=true between 13:00 and 20:00'::text, count(*)) AS detail
   FROM bridge_logs b
  WHERE b.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND b.created_at > (now() - '24:00:00'::interval) AND (b.key = ANY (ARRAY['evt_ble_disconnected'::text, 'history_drain_skipped'::text])) AND b.value ~~ '%sleep=true%'::text AND EXTRACT(hour FROM (b.created_at AT TIME ZONE 'Europe/Berlin'::text)) >= 13::numeric AND EXTRACT(hour FROM (b.created_at AT TIME ZONE 'Europe/Berlin'::text)) <= 19::numeric
 HAVING count(*) > 0
UNION ALL
 SELECT 'cron_failed'::text AS kind,
    max(d.start_time) AS at,
    format('%s failed %s times: %s'::text, j.jobname, count(*), "left"(max(d.return_message), 160)) AS detail
   FROM cron.job_run_details d
     JOIN cron.job j USING (jobid)
  WHERE d.start_time > (now() - '24:00:00'::interval) AND d.status = 'failed'::text
  GROUP BY j.jobname
UNION ALL
 SELECT 'client_error'::text AS kind,
    max(e.created_at) AS at,
    format('%s x %s: %s'::text, count(*), e.area, "left"(max(e.message), 160)) AS detail
   FROM client_error_log e
  WHERE e.created_at > (now() - '24:00:00'::interval)
  GROUP BY e.area
UNION ALL
 SELECT 'day_not_full'::text AS kind,
    COALESCE(b.hole_at, b.day::timestamp without time zone AT TIME ZONE 'Europe/Berlin') AS at,
    format('%s has %s %% of its pulse seconds, longest hole %s min, cause %s'::text, b.day, b.pulse_pct, b.longest_hole, COALESCE(b.hole_cause, 'unknown'::text)) AS detail
   FROM body_days b
  WHERE b.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND b.day >= ((now() AT TIME ZONE 'Europe/Berlin'::text)::date - 4) AND b.day <= ((now() AT TIME ZONE 'Europe/Berlin'::text)::date - 2) AND (b.longest_hole >= 15 OR b.pulse_pct < 90::numeric);

SELECT cron.schedule('body_minutes_tick', '11,26,41,56 * * * *', $$SELECT public.body_tick('372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid)$$);

NOTIFY pgrst, 'reload schema';
