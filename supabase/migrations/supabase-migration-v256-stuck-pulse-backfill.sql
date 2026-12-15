-- v256: a stuck stretch stays out of the numbers when the strap hands over its stored copy.
-- v254 skipped the live rows only. The strap stores the same stuck value, so the history download after a
-- workout put it back into average, calories and strain. Found per source now, and no source counts inside one.
-- The app leaves stored history until a workout is over, so the summary is redone once those rows arrive.

CREATE OR REPLACE FUNCTION public.hr_frozen_spans(p_user_id uuid, p_from timestamp with time zone, p_to timestamp with time zone)
 RETURNS TABLE(f timestamp with time zone, t timestamp with time zone, bpm integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH w AS (
    SELECT s.id, GREATEST(s.started_at, p_from) a, LEAST(coalesce(s.ended_at, now()), p_to) b
      FROM workout_sessions s
     WHERE s.user_id = p_user_id AND s.started_at < p_to AND coalesce(s.ended_at, now()) > p_from
  ), r AS (
    SELECT w.id, h.source, h.recorded_at at, h.heart_rate::int hr,
           lag(h.heart_rate::int) OVER o prev, lag(h.recorded_at) OVER o pat
      FROM w JOIN realtime_health h ON h.user_id = p_user_id AND h.source IN ('whoop_ble', 'whoop_ble_backfill')
       AND h.heart_rate > 30 AND h.recorded_at >= w.a AND h.recorded_at <= w.b
    WINDOW o AS (PARTITION BY w.id, h.source ORDER BY h.recorded_at)
  ), g AS (
    SELECT *, sum(CASE WHEN hr = prev AND at - pat < interval '5 s' THEN 0 ELSE 1 END) OVER (PARTITION BY id, source ORDER BY at) k FROM r
  ), s AS (
    SELECT min(at) f, max(at) t, min(hr) bpm FROM g GROUP BY id, source, k HAVING max(at) - min(at) >= interval '25 s'
  ), e AS (
    SELECT *, CASE WHEN f <= max(t) OVER (ORDER BY f, t ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) THEN 0 ELSE 1 END n FROM s
  ), i AS (
    SELECT *, sum(n) OVER (ORDER BY f, t) grp FROM e
  )
  SELECT min(f), max(t), min(bpm) FROM i GROUP BY grp ORDER BY 1;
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
      LEFT JOIN z ON h.recorded_at BETWEEN z.f AND z.t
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
    SELECT h.recorded_at at, h.heart_rate hr, EXISTS (SELECT 1 FROM z WHERE h.recorded_at BETWEEN z.f AND z.t) frozen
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
END $function$;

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
                      WHERE r.recorded_at BETWEEN z.f AND z.t);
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
END $function$;

CREATE OR REPLACE FUNCTION public.recompute_backfilled_workouts(p_user_id uuid)
 RETURNS integer
 LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE s record; n int := 0;
BEGIN
  -- one session at a time, so the (user_id, recorded_at) index is used instead of a scan of the whole table;
  -- 20 min look-back on a 10 min job, so a batch that lands during a run is picked up by the next one
  FOR s IN
    SELECT w.id, w.started_at, w.ended_at FROM workout_sessions w
     WHERE w.user_id = p_user_id AND w.ended_at BETWEEN now() - interval '3 days' AND now()
  LOOP
    IF EXISTS (SELECT 1 FROM realtime_health h
                WHERE h.user_id = p_user_id AND h.recorded_at BETWEEN s.started_at AND s.ended_at
                  AND h.created_at > GREATEST(s.ended_at, now() - interval '20 minutes')) THEN
      PERFORM workout_recompute(s.id);
      n := n + 1;
    END IF;
  END LOOP;
  RETURN n;
END $function$;

REVOKE ALL ON FUNCTION public.recompute_backfilled_workouts(uuid) FROM PUBLIC, anon, authenticated;

SELECT cron.schedule('recompute_backfilled_workouts', '4,14,24,34,44,54 * * * *',
  $$SELECT public.recompute_backfilled_workouts('372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid)$$);
