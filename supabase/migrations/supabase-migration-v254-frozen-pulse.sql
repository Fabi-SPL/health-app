-- v254: a strap buzz makes the strap repeat its last heart rate for 15 s to over 2 min during exercise.
-- Those repeats were counted as a real, low pulse. Inside a logged workout a run of 25 s or more of the
-- same live value is now a gap: minutes rebuild from the clean seconds, whole lost minutes bridge between
-- their clean neighbours, and the live screen says it has no reading instead of showing the old number.
-- Longest same-value run without a buzz across the rides on file: 23 s.

CREATE OR REPLACE FUNCTION public.hr_frozen_spans(p_user_id uuid, p_from timestamptz, p_to timestamptz)
 RETURNS TABLE(f timestamptz, t timestamptz, bpm int)
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH w AS (
    SELECT s.id, GREATEST(s.started_at, p_from) a, LEAST(coalesce(s.ended_at, now()), p_to) b
      FROM workout_sessions s
     WHERE s.user_id = p_user_id AND s.started_at < p_to AND coalesce(s.ended_at, now()) > p_from
  ), r AS (
    SELECT w.id, h.recorded_at at, h.heart_rate::int hr,
           lag(h.heart_rate::int) OVER o prev, lag(h.recorded_at) OVER o pat
      FROM w JOIN realtime_health h ON h.user_id = p_user_id AND h.source = 'whoop_ble'
       AND h.heart_rate > 30 AND h.recorded_at >= w.a AND h.recorded_at <= w.b
    WINDOW o AS (PARTITION BY w.id ORDER BY h.recorded_at)
  ), g AS (
    SELECT *, sum(CASE WHEN hr = prev AND at - pat < interval '5 s' THEN 0 ELSE 1 END) OVER (PARTITION BY id ORDER BY at) k FROM r
  )
  SELECT min(at), max(at), min(hr) FROM g GROUP BY id, k HAVING max(at) - min(at) >= interval '25 s' ORDER BY 1;
$function$;

CREATE OR REPLACE FUNCTION public.workout_minute_hr(p_user_id uuid, p_from timestamp with time zone, p_to timestamp with time zone)
 RETURNS TABLE(m timestamp with time zone, hr numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH z AS MATERIALIZED (SELECT * FROM hr_frozen_spans(p_user_id, p_from, p_to)),
  c AS MATERIALIZED (
    SELECT date_trunc('minute', h.recorded_at) m,
           avg(h.heart_rate) FILTER (WHERE z.f IS NULL)::numeric hr, avg(h.heart_rate)::numeric raw
      FROM realtime_health h
      LEFT JOIN z ON h.source = 'whoop_ble' AND h.recorded_at BETWEEN z.f AND z.t
     WHERE h.user_id = p_user_id AND h.heart_rate BETWEEN 30 AND 230
       AND h.recorded_at >= p_from AND h.recorded_at < p_to
     GROUP BY 1)
  SELECT c.m,
         CASE WHEN c.hr IS NOT NULL THEN c.hr
              WHEN a.hr IS NULL OR b.hr IS NULL THEN coalesce(a.hr, b.hr, c.raw)
              ELSE a.hr + (b.hr - a.hr) * (extract(epoch FROM c.m - a.m) / extract(epoch FROM b.m - a.m))::numeric END
    FROM c
    LEFT JOIN LATERAL (SELECT x.m, x.hr FROM c x WHERE c.hr IS NULL AND x.hr IS NOT NULL AND x.m < c.m ORDER BY x.m DESC LIMIT 1) a ON true
    LEFT JOIN LATERAL (SELECT x.m, x.hr FROM c x WHERE c.hr IS NULL AND x.hr IS NOT NULL AND x.m > c.m ORDER BY x.m LIMIT 1) b ON true
   ORDER BY 1;
$function$;

-- ===== patched from the live definitions =====

CREATE OR REPLACE FUNCTION public.workout_live(p_id uuid)
 RETURNS TABLE(elapsed_sec integer, hr_now integer, hr_avg integer, hr_peak integer, kcal integer, zone text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  s record; v_rest int; v_max int; v_pct numeric;
BEGIN
  SELECT * INTO s FROM workout_sessions WHERE workout_sessions.id = p_id;
  IF s.id IS NULL THEN RETURN; END IF;
  IF auth.uid() IS NOT NULL AND s.user_id <> auth.uid() THEN RETURN; END IF;

  elapsed_sec := GREATEST(0, extract(epoch FROM (coalesce(s.ended_at, now()) - s.started_at))::int);

  -- v254: frozen stretches are no reading: not in the average or the peak, and hr_now is NULL while one
  -- runs or when the last reading is over 30 s old
  SELECT round(avg(w.hr))::int INTO hr_avg FROM workout_minute_hr(s.user_id, s.started_at, coalesce(s.ended_at, now())) w;
  WITH z AS MATERIALIZED (SELECT * FROM hr_frozen_spans(s.user_id, s.started_at, coalesce(s.ended_at, now()))),
  r AS MATERIALIZED (
    SELECT h.recorded_at at, h.heart_rate hr, EXISTS (SELECT 1 FROM z WHERE h.source = 'whoop_ble' AND h.recorded_at BETWEEN z.f AND z.t) frozen
      FROM realtime_health h
     WHERE h.user_id = s.user_id AND h.heart_rate > 30
       AND h.recorded_at >= s.started_at AND h.recorded_at <= coalesce(s.ended_at, now()))
  SELECT (SELECT max(r.hr)::int FROM r WHERE NOT r.frozen),
         (SELECT CASE WHEN r.frozen OR (s.ended_at IS NULL AND r.at < now() - interval '30 s') THEN NULL ELSE r.hr::int END
            FROM r ORDER BY r.at DESC LIMIT 1)
    INTO hr_peak, hr_now;

  -- v223: heart-rate calories (Keytel), not the daily load coefficient
  kcal := coalesce((workout_energy(s.user_id, s.started_at, coalesce(s.ended_at, now()))).kcal, 0);

  SELECT coalesce(b.median, 50)::int INTO v_rest FROM personal_baselines b
   WHERE b.user_id = s.user_id AND b.metric = 'resting_hr' AND b.window_days = 30 AND b.n_obs >= 3;
  v_max := round(hr_max_est(s.user_id));  -- v252: Tanaka, the same max HR as strain and battery

  -- Karvonen reserve, so the zones mean the same thing at any fitness level.
  v_pct := CASE WHEN hr_now IS NULL OR v_max IS NULL OR v_max <= v_rest THEN NULL
                ELSE (hr_now - v_rest)::numeric / (v_max - v_rest) END;
  zone := CASE
    WHEN v_pct IS NULL   THEN 'no signal'
    WHEN v_pct < 0.35    THEN 'warm-up'
    WHEN v_pct < 0.55    THEN 'zone 2 — base'
    WHEN v_pct < 0.70    THEN 'zone 3 — tempo'
    WHEN v_pct < 0.85    THEN 'zone 4 — threshold'
    ELSE                      'zone 5 — max'
  END;

  RETURN NEXT;
END $function$
;

CREATE OR REPLACE FUNCTION public.workout_recompute(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE s record; t record; e record; b record; v_hr_avg int; v_hr_peak int; v_load numeric; v_weight numeric; v_dur int;
BEGIN
  SELECT * INTO s FROM workout_sessions w WHERE w.id = p_id;
  IF s.id IS NULL OR s.ended_at IS NULL THEN RETURN; END IF;
  SELECT * INTO t FROM workout_types WHERE key = s.type_key;
  v_dur := GREATEST(1, extract(epoch FROM (s.ended_at - s.started_at))::int);

  SELECT round(avg(w.hr))::int INTO v_hr_avg FROM workout_minute_hr(s.user_id, s.started_at, s.ended_at) w;
  SELECT max(r.heart_rate)::int INTO v_hr_peak
    FROM realtime_health r
   WHERE r.user_id = s.user_id AND r.heart_rate > 30 AND r.recorded_at >= s.started_at AND r.recorded_at <= s.ended_at
     AND NOT EXISTS (SELECT 1 FROM hr_frozen_spans(s.user_id, s.started_at, s.ended_at) z
                      WHERE r.source = 'whoop_ble' AND r.recorded_at BETWEEN z.f AND z.t);
  v_load := body_load_bpmh(s.user_id, s.started_at, s.ended_at);
  SELECT * INTO e FROM workout_energy(s.user_id, s.started_at, s.ended_at);
  SELECT * INTO b FROM workout_detect_bounds(s.user_id, coalesce(s.logged_started_at, s.started_at), coalesce(s.logged_ended_at, s.ended_at));

  IF e.kcal IS NULL OR e.hr_minutes < GREATEST(3, v_dur / 120) THEN
    -- strap was off for most of it: rebuild from the type's MET and bodyweight, as v174 did
    SELECT weight_kg INTO v_weight FROM user_body_profile WHERE user_id = s.user_id;
    e.kcal := round((t.met_base + t.met_per_load * coalesce(s.load_level, 5)) * coalesce(v_weight, 75) * (v_dur / 3600.0))::int;
    e.kcal_active := round(e.kcal * 0.85)::int;
    e.method := 'met';
  END IF;

  UPDATE workout_sessions w SET
    duration_sec = v_dur, hr_avg = v_hr_avg, hr_peak = v_hr_peak, load_bpmh = v_load,
    kcal = e.kcal, kcal_active = e.kcal_active, kcal_method = e.method,
    kcal_source = CASE WHEN e.method = 'met' THEN 'estimate' ELSE 'hr' END,
    detected_start = b.d_start, detected_end = b.d_end,
    environment = coalesce(w.environment, t.default_environment)
  WHERE w.id = p_id;

  UPDATE activities a SET started_at = s.started_at, ended_at = s.ended_at, hr_avg = v_hr_avg, hr_peak = v_hr_peak,
         metadata = coalesce(a.metadata, '{}'::jsonb) || jsonb_build_object('kcal', e.kcal, 'kcal_active', e.kcal_active,
                    'kcal_method', e.method, 'distance_km', s.distance_km), updated_at = now()
   WHERE a.id = s.activity_id;
END $function$
;

CREATE OR REPLACE FUNCTION public.body_load_bpmh(p_user_id uuid, p_from timestamp with time zone, p_to timestamp with time zone)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
  SELECT COALESCE(sum(GREATEST(0, m.hr
           - COALESCE((SELECT median FROM personal_baselines
                       WHERE user_id=p_user_id AND metric='resting_hr' AND window_days=30 AND n_obs>=3), 50)
         )) / 60.0, 0)
  FROM workout_minute_hr(p_user_id, p_from, p_to) m;  -- v254: frozen workout minutes bridged
$function$
;

CREATE OR REPLACE FUNCTION public.compute_load_metrics(p_user_id uuid, p_date date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin'::text))::date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_hrmax numeric;
  v_rest numeric;
  v_today date := (now() AT TIME ZONE 'Europe/Berlin')::date;
BEGIN
  v_hrmax := hr_max_est(p_user_id);
  SELECT median INTO v_rest FROM personal_baselines
   WHERE user_id = p_user_id AND metric = 'resting_hr' AND window_days = 30 AND n_obs >= 3;
  v_rest := COALESCE(v_rest, 50);

  WITH wm AS (
    -- v254: inside a workout, minutes with a frozen pulse come bridged
    SELECT DISTINCT ON (x.m) x.m, x.hr
      FROM workout_sessions s, LATERAL workout_minute_hr(p_user_id, s.started_at, coalesce(s.ended_at, now())) x
     WHERE s.user_id = p_user_id AND s.started_at >= ((p_date - 27)::timestamp AT TIME ZONE 'Europe/Berlin')
       AND s.started_at < ((p_date + 1)::timestamp AT TIME ZONE 'Europe/Berlin')
     ORDER BY x.m, s.started_at
  ), raw_mins AS (
    SELECT (date_trunc('minute', recorded_at) AT TIME ZONE 'Europe/Berlin')::date AS d,
           date_trunc('minute', recorded_at) AS mi, avg(heart_rate) AS hr, avg(dfa_alpha1) AS dfa
    FROM realtime_health
    WHERE user_id = p_user_id AND heart_rate BETWEEN 30 AND 230
      AND recorded_at >= ((p_date - 27)::timestamp AT TIME ZONE 'Europe/Berlin')
      AND recorded_at <  ((p_date + 1)::timestamp AT TIME ZONE 'Europe/Berlin')
    GROUP BY 1, 2
  ), mins AS (
    SELECT r.d, r.mi, coalesce(wm.hr, r.hr) AS hr, r.dfa FROM raw_mins r LEFT JOIN wm ON wm.m = r.mi
  ), z AS (
    -- v252: zones on heart-rate reserve (Karvonen), like the workout zones. On % of max HR his ordinary
    -- sitting heart rate (80-100) already counted as zone 1, so a desk day read 15-17. 35-50% (light
    -- activity, walking) counts half; 50% and up are Edwards' five weights.
    SELECT d, dfa,
           CASE WHEN p >= 0.9 THEN 5 WHEN p >= 0.8 THEN 4 WHEN p >= 0.7 THEN 3
                WHEN p >= 0.6 THEN 2 WHEN p >= 0.5 THEN 1 WHEN p >= 0.35 THEN 0.5 ELSE 0 END AS w
    FROM (SELECT d, dfa, (hr - v_rest) / NULLIF(v_hrmax - v_rest, 0) AS p FROM mins) q
  ), day AS (
    SELECT d, count(*) AS cov_min, sum(w) AS trimp,
           COALESCE(sum(w) FILTER (WHERE w >= 1), 0) AS trimp_hi,
           (percentile_cont(0.5) WITHIN GROUP (ORDER BY dfa) FILTER (WHERE dfa > 0 AND w >= 0.5))::numeric AS dfa_med
    FROM z GROUP BY d
  ), cal AS (
    SELECT g::date AS d FROM generate_series(p_date - 27, p_date, interval '1 day') g
  ), dead AS (
    -- v205: night minutes (22-08) with the strap switched off for lack of battery. Nothing can be recorded
    -- then and asleep they add no strain, so they no longer count against coverage. On 2026-10-10 the strap
    -- was flat until 09:24 and today's strain stayed blank until about 17:30.
    SELECT (m AT TIME ZONE 'Europe/Berlin')::date AS d, count(*) AS dead_min
    FROM strap_outages o,
         generate_series(date_trunc('minute', o.started_at), COALESCE(o.ended_at, now()) - interval '1 minute', interval '1 minute') m
    WHERE o.user_id = p_user_id AND o.cause = 'strap_battery_empty'
      AND o.started_at < ((p_date + 1)::timestamp AT TIME ZONE 'Europe/Berlin')
      AND COALESCE(o.ended_at, now()) > ((p_date - 27)::timestamp AT TIME ZONE 'Europe/Berlin')
      AND (extract(hour FROM m AT TIME ZONE 'Europe/Berlin') >= 22 OR extract(hour FROM m AT TIME ZONE 'Europe/Berlin') < 8)
    GROUP BY 1
  ), s AS (
    SELECT c.d, COALESCE(dy.cov_min, 0) AS cov_min, dy.trimp, dy.trimp_hi, dy.dfa_med,
           CASE WHEN c.d = v_today
                THEN COALESCE(dy.cov_min, 0) >= 0.5 * GREATEST(0, EXTRACT(epoch FROM (now() - (c.d::timestamp AT TIME ZONE 'Europe/Berlin'))) / 60
                                                             - COALESCE(dd.dead_min, 0))
                ELSE COALESCE(dy.cov_min, 0) >= 0.5 * (1440 - COALESCE(dd.dead_min, 0)) END AS strain_ok,
           CASE WHEN COALESCE(dy.cov_min, 0) >= 720 THEN dy.trimp_hi END AS load
    FROM cal c LEFT JOIN day dy USING (d) LEFT JOIN dead dd USING (d)
  ), w AS (
    SELECT s.*,
           count(load) OVER w7 AS n7, avg(load) OVER w7 AS m7, stddev_samp(load) OVER w7 AS sd7,
           count(load) OVER w28 AS n28, avg(load) OVER w28 AS m28
    FROM s
    WINDOW w7 AS (ORDER BY d ROWS BETWEEN 6 PRECEDING AND CURRENT ROW),
           w28 AS (ORDER BY d ROWS BETWEEN 27 PRECEDING AND CURRENT ROW)
  ), r AS (
    SELECT d, trimp, strain_ok, dfa_med,
           CASE WHEN strain_ok THEN 21 * (1 - exp(-trimp / 200.0)) END AS ss,
           CASE WHEN strain_ok THEN 21 * (1 - exp(-trimp_hi / 200.0)) END AS sp,
           GREATEST(0, LEAST(0.5, (1.5 - COALESCE(dfa_med, 1.2)) / 1.5)) AS dfa_frac,
           CASE WHEN n7 >= 6 AND sd7 > 0 THEN (m7 / sd7)::numeric END AS tm,
           CASE WHEN n7 >= 6 AND sd7 > 0 THEN (m7 * 7 * (m7 / sd7))::numeric END AS ts,
           CASE WHEN n7 >= 5 AND n28 >= 20 AND m28 > 0 THEN (m7 / m28)::numeric END AS acwr
    FROM w WHERE d = p_date
  )
  UPDATE health_metrics hm SET
    edwards_trimp     = CASE WHEN r.strain_ok THEN r.trimp END,
    strain_score      = round(r.ss, 1),
    strain_physical   = round(r.sp, 1),
    strain_autonomic  = CASE WHEN r.strain_ok THEN round(GREATEST(0, r.ss - r.sp) * r.dfa_frac, 1) END,
    strain_stress     = CASE WHEN r.strain_ok THEN round(GREATEST(0, r.ss - r.sp) * (1 - r.dfa_frac), 1) END,
    training_monotony = round(r.tm, 2),
    training_strain   = round(r.ts),
    acwr              = round(r.acwr, 2)
  FROM r
  WHERE hm.user_id = p_user_id AND hm.metric_date = p_date;
END;$function$
;
