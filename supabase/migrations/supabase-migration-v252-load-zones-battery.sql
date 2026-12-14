-- v252: one max heart rate (Tanaka) for zones, strain and battery; strain on heart-rate-reserve zones so sitting
-- no longer counts as exercise; body battery drains above light activity and its morning charge is measured
-- against his own usual night. Rollback: supabase-migration-v252-rollback.sql

CREATE OR REPLACE FUNCTION public.hr_max_est(p_user_id uuid)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- v252: one max heart rate for every zone, strain and battery. Tanaka (208 - 0.7 x age); 220 - age read
  -- 6 bpm high at his age and only the workout zones used it. Another account gets the 30-year default.
  SELECT (208 - 0.7 * coalesce((SELECT age FROM user_body_profile
                                WHERE user_id = p_user_id AND p_user_id = coalesce(auth.uid(), p_user_id)), 30))::numeric;
$function$;

CREATE OR REPLACE FUNCTION public.workout_hr_ref(p_user_id uuid, OUT rest_hr numeric, OUT max_hr numeric, OUT thr_hr numeric)
 RETURNS record
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- v227: the app reads this for the zone colours; another account gets the defaults, never his values.
  -- v252: max HR from hr_max_est. Same resting HR and max HR the live zones use (workout_live), so a zone means one thing everywhere.
  SELECT r.v, m.v, r.v + 0.30 * (m.v - r.v)
    FROM (SELECT coalesce((SELECT median FROM personal_baselines
                            WHERE user_id = p_user_id AND p_user_id = coalesce(auth.uid(), p_user_id) AND metric = 'resting_hr' AND window_days = 30 AND n_obs >= 3), 50)::numeric v) r,
         (SELECT hr_max_est(p_user_id) v) m;
$function$;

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

  SELECT round(avg(r.heart_rate))::int, max(r.heart_rate)::int,
         (array_agg(r.heart_rate ORDER BY r.recorded_at DESC))[1]::int
    INTO hr_avg, hr_peak, hr_now
    FROM realtime_health r
   WHERE r.user_id = s.user_id AND r.heart_rate > 30
     AND r.recorded_at >= s.started_at
     AND r.recorded_at <= coalesce(s.ended_at, now());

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
END $function$;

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

  WITH mins AS (
    SELECT (date_trunc('minute', recorded_at) AT TIME ZONE 'Europe/Berlin')::date AS d,
           date_trunc('minute', recorded_at) AS mi, avg(heart_rate) AS hr, avg(dfa_alpha1) AS dfa
    FROM realtime_health
    WHERE user_id = p_user_id AND heart_rate BETWEEN 30 AND 230
      AND recorded_at >= ((p_date - 27)::timestamp AT TIME ZONE 'Europe/Berlin')
      AND recorded_at <  ((p_date + 1)::timestamp AT TIME ZONE 'Europe/Berlin')
    GROUP BY 1, 2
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
END;$function$;

CREATE OR REPLACE FUNCTION public.body_battery_intraday_drain(p_user_id uuid, p_at timestamp with time zone DEFAULT now())
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  floor_hr numeric; wake timestamptz; waking_h numeric; bpm_hours numeric;
BEGIN
  SELECT median INTO floor_hr FROM personal_baselines
   WHERE user_id=p_user_id AND metric='resting_hr' AND window_days=30 AND n_obs>=3;
  floor_hr := COALESCE(floor_hr, 50);
  -- v252: exertion counts above the bottom of light activity (30% of heart-rate reserve, ~92 bpm), not above
  -- resting HR. Sitting sits ~30 bpm over resting, so every waking hour drained like exercise and the
  -- battery hit 5 by mid-afternoon.
  floor_hr := floor_hr + 0.30 * (hr_max_est(p_user_id) - floor_hr);

  SELECT sleep_end INTO wake FROM health_metrics
   WHERE user_id=p_user_id AND metric_date = (p_at AT TIME ZONE 'Europe/Berlin')::date;
  -- fallback if no detected wake yet (or it's in the future): assume a 14h day
  IF wake IS NULL OR wake > p_at THEN wake := p_at - interval '14 hours'; END IF;

  waking_h := GREATEST(0, EXTRACT(epoch FROM (p_at - wake)) / 3600.0);

  -- exertion in bpm-hours, time-weighted: one value per minute that has data, whatever the row rate.
  SELECT COALESCE(sum(GREATEST(0, m.hr - floor_hr)), 0) / 60.0
    INTO bpm_hours
  FROM (
    SELECT date_trunc('minute', recorded_at) AS mi, avg(heart_rate) AS hr
    FROM realtime_health
    WHERE user_id=p_user_id AND heart_rate > 30
      AND recorded_at >= wake AND recorded_at <= p_at
    GROUP BY 1
  ) m;

  -- 2 pts per waking hour + 0.35 per bpm-hour above light activity: a usual day ends 35-45, an hour's ride costs ~12.
  RETURN round((2.0 * waking_h + 0.35 * COALESCE(bpm_hours,0))::numeric, 1);
END;$function$;

CREATE OR REPLACE FUNCTION public.body_battery_daily_adjustment(p_user_id uuid, p_date date)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
  -- v252: the breakdown's fixed centres sit above his usual night (deep 143, REM 136, score 95), so the sum
  -- read -8 to -35 every morning. It is now measured against his own last 14 scored nights: a usual night
  -- adds 0, a better one adds, a worse one takes. Fewer than 5 scored nights: the raw sum, as before.
  WITH today AS (SELECT COALESCE(sum(points), 0) AS v FROM body_battery_breakdown(p_user_id, p_date)),
  prior AS (
    SELECT (SELECT COALESCE(sum(b.points), 0) FROM body_battery_breakdown(p_user_id, h.metric_date) b) AS v
      FROM health_metrics h
     WHERE h.user_id = p_user_id AND h.metric_date BETWEEN p_date - 14 AND p_date - 1 AND h.sleep_end IS NOT NULL
  )
  SELECT GREATEST(-35, LEAST(35, (SELECT v FROM today)
         - CASE WHEN (SELECT count(*) FROM prior) >= 5
                THEN (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v) FROM prior)::numeric ELSE 0 END));
$function$;
