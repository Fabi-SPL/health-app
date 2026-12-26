-- v265: a day that gets its data late is scored on the full data.
-- 1. Day load was closed at 05:10 UTC; hours the strap handed over after that never reached it.
-- 2. Nights without a live breathing value stayed empty although the beats hold it.
-- Needs v264 (body_minutes). Undo: supabase-migration-v265-rollback.sql
SET lock_timeout = '2s';

CREATE OR REPLACE FUNCTION public.nightly_autonomic(p_user_id uuid, p_date date)
 RETURNS TABLE(o_resp numeric, o_rmssd_rr numeric, o_sdnn numeric, o_pnn50 numeric, o_sd1 numeric, o_sd2 numeric, o_sd_ratio numeric, o_n_segments integer, o_hr_dip numeric, o_dfa numeric, o_debt_h numeric, o_vo2 numeric, o_cog numeric, o_cog_label text)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  s timestamptz; e timestamptz; v_hrv numeric; v_sleep_h numeric; v_ok boolean;
  v_day_hr float8; v_day_n int; v_night_hr float8;
  v_base numeric; v_age numeric; v_rhr_med float8;
  sh_mu float8; sh_sd float8; lh_mu float8; lh_sd float8; sdnn_med float8;
  c_sleep float8; c_rmssd float8; c_sdnn float8; c_dfa float8; cap float8;
  v_resp_uniq int; v_resp_sd numeric;
BEGIN
  SELECT sleep_start, sleep_end, hrv_avg, sleep_hours, COALESCE(sleep_complete, false)
    INTO s, e, v_hrv, v_sleep_h, v_ok
  FROM public.health_metrics WHERE user_id = p_user_id AND metric_date = p_date;

  IF NOT FOUND OR NOT v_ok OR s IS NULL OR e IS NULL OR e <= s THEN
    RETURN NEXT;
    RETURN;
  END IF;

  -- Beat-to-beat metrics
  WITH beats AS (
    SELECT r.recorded_at, b.ord, b.rr::float8 AS rr
    FROM public.realtime_health r
    CROSS JOIN LATERAL unnest(r.rr_intervals) WITH ORDINALITY b(rr, ord)
    WHERE r.user_id = p_user_id AND r.recorded_at >= s AND r.recorded_at < e
      AND cardinality(r.rr_intervals) > 0
  ), seq AS (
    SELECT rr, floor(extract(epoch FROM recorded_at) / 300) AS seg,
           rr - lag(rr) OVER w AS dd, lag(rr) OVER w AS prv
    FROM beats WHERE rr BETWEEN 300 AND 2000
    WINDOW w AS (ORDER BY recorded_at, ord)
  ), segs AS (
    SELECT sqrt(avg(dd * dd)) AS rmssd, stddev_samp(rr) AS sdnn,
           100.0 * avg((abs(dd) > 50)::int) AS pnn50, sqrt(var_samp(dd) / 2) AS sd1
    FROM seq WHERE prv IS NOT NULL AND abs(dd) <= 0.2 * prv
    GROUP BY seg HAVING count(*) >= 150
  )
  SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY rmssd)::numeric, 1),
         round(percentile_cont(0.5) WITHIN GROUP (ORDER BY sdnn)::numeric, 1),
         round(percentile_cont(0.5) WITHIN GROUP (ORDER BY pnn50)::numeric, 1),
         round(percentile_cont(0.5) WITHIN GROUP (ORDER BY sd1)::numeric, 1),
         round(percentile_cont(0.5) WITHIN GROUP (ORDER BY sqrt(GREATEST(0, 2 * sdnn * sdnn - sd1 * sd1)))::numeric, 1),
         count(*)::int
    INTO o_rmssd_rr, o_sdnn, o_pnn50, o_sd1, o_sd2, o_n_segments
  FROM segs;
  IF COALESCE(o_n_segments, 0) < 12 THEN
    o_rmssd_rr := NULL; o_sdnn := NULL; o_pnn50 := NULL; o_sd1 := NULL; o_sd2 := NULL;
  END IF;
  o_sd_ratio := CASE WHEN o_sd1 > 0 THEN round(o_sd2 / o_sd1, 2) END;

  -- v250 stuck-respiratory-rate guard: reject flat cached constants (distinct < 8 or sd <= 0.05).
  SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY respiratory_rate)::numeric, 1),
         count(DISTINCT round(respiratory_rate::numeric, 1))::int,
         stddev_pop(respiratory_rate)::numeric
    INTO o_resp, v_resp_uniq, v_resp_sd
  FROM public.realtime_health
  WHERE user_id = p_user_id AND recorded_at >= s AND recorded_at < e
    AND respiratory_rate BETWEEN 8 AND 28
    AND source IS DISTINCT FROM 'whoop_ble_backfill';
  IF COALESCE(v_resp_uniq, 0) < 8 OR COALESCE(v_resp_sd, 0) <= 0.05 THEN
    o_resp := NULL;
  END IF;
  -- v265: hours handed over late carry no live breathing value; take it from the beats (0.2 lower bias, 63 nights, median miss 0.2).
  IF o_resp IS NULL THEN
    SELECT CASE WHEN count(resp) >= 120 THEN round((percentile_cont(0.5) WITHIN GROUP (ORDER BY resp))::numeric - 0.2, 1) END
      INTO o_resp FROM public.body_minutes WHERE user_id = p_user_id AND minute >= s AND minute < e;
  END IF;

  -- Nocturnal HR dip
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY hr), count(*)
    INTO v_day_hr, v_day_n
  FROM (SELECT avg(heart_rate) hr FROM public.realtime_health
        WHERE user_id = p_user_id AND recorded_at >= s - interval '14 hours' AND recorded_at < s - interval '1 hour'
          AND heart_rate BETWEEN 30 AND 220
        GROUP BY date_trunc('minute', recorded_at) HAVING count(*) >= 20) m;
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY hr)
    INTO v_night_hr
  FROM (SELECT avg(heart_rate) hr FROM public.realtime_health
        WHERE user_id = p_user_id AND recorded_at >= s AND recorded_at < e
          AND heart_rate BETWEEN 30 AND 220
        GROUP BY date_trunc('minute', recorded_at) HAVING count(*) >= 20) m;
  IF v_day_n >= 240 AND v_day_hr > 0 AND v_night_hr > 0 THEN
    o_hr_dip := round((100 * (v_day_hr - v_night_hr) / v_day_hr)::numeric, 1);
  END IF;

  SELECT round(dfa_core_median, 2) INTO o_dfa
  FROM public.dfa_nocturnal_nightly
  WHERE user_id = p_user_id AND night_date = p_date AND quality_flag = 'ok';

  -- Sleep debt, 7 nights ending this morning
  SELECT round(mu, 2) INTO v_base FROM public.personal_priors WHERE user_id = p_user_id AND param = 'optimal_sleep_hours';
  v_base := COALESCE(v_base, 8.0);
  SELECT CASE WHEN count(*) >= 3
              THEN round(sum(LEAST(2, GREATEST(0, v_base - sleep_hours))) * 7.0 / count(*), 1) END
    INTO o_debt_h
  FROM public.health_metrics
  WHERE user_id = p_user_id AND sleep_hours > 0 AND sleep_complete IS NOT FALSE AND excluded IS NOT TRUE
    AND metric_date BETWEEN p_date - 6 AND p_date;

  -- VO2max (Uth), clean complete nights only
  SELECT age INTO v_age FROM public.user_body_profile WHERE user_id = p_user_id;
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY resting_hr) INTO v_rhr_med
  FROM public.health_metrics
  WHERE user_id = p_user_id AND resting_hr > 0 AND sleep_complete IS TRUE AND excluded IS NOT TRUE
    AND public.is_clean_baseline_night(p_user_id, metric_date)
    AND metric_date BETWEEN p_date - 29 AND p_date;
  IF v_age > 0 AND v_rhr_med > 0 THEN
    o_vo2 := round((15.3 * (208 - 0.7 * v_age) / v_rhr_med)::numeric, 1);
  END IF;

  -- Cognitive capacity on nightly inputs vs prior 30 complete nights
  SELECT avg(sleep_hours), stddev_samp(sleep_hours), avg(ln(hrv_avg)), stddev_samp(ln(hrv_avg)),
         percentile_cont(0.5) WITHIN GROUP (ORDER BY sdnn_avg) FILTER (WHERE sdnn_avg > 0)
    INTO sh_mu, sh_sd, lh_mu, lh_sd, sdnn_med
  FROM public.health_metrics
  WHERE user_id = p_user_id AND sleep_complete IS TRUE AND excluded IS NOT TRUE
    AND sleep_hours > 0 AND hrv_avg > 0
    AND metric_date >= p_date - 30 AND metric_date < p_date;

  IF v_sleep_h > 0 AND v_hrv > 0 AND sh_sd > 0.1 AND lh_sd > 0 THEN
    c_sleep := GREATEST(0, LEAST(100, 50 + ((v_sleep_h - sh_mu) / sh_sd) * 25));
    c_rmssd := GREATEST(0, LEAST(100, 50 + ((ln(v_hrv) - lh_mu) / GREATEST(lh_sd, 0.01)) * 25));
    c_sdnn  := CASE WHEN o_sdnn > 0 AND sdnn_med > 0 THEN LEAST(100, LEAST(o_sdnn / sdnn_med, 1.5) * 100) ELSE 50 END;
    c_dfa   := CASE WHEN o_dfa IS NULL THEN 50
                    WHEN o_dfa BETWEEN 0.9 AND 1.2 THEN 100
                    WHEN o_dfa >= 0.75 THEN 60 + (LEAST(o_dfa, 0.9) - 0.75) / 0.15 * 40
                    ELSE GREATEST(0, o_dfa / 0.75 * 60) END;
    cap := c_sleep * 0.45 + c_rmssd * 0.25 + c_sdnn * 0.15 + c_dfa * 0.15;
    o_cog := round(cap::numeric);
    o_cog_label := CASE WHEN cap >= 80 THEN 'Full' WHEN cap >= 50 THEN 'Reduced' ELSE 'Low' END;
  END IF;

  RETURN NEXT;
END;
$function$;

CREATE TABLE IF NOT EXISTS public.day_load_marks (
  user_id uuid NOT NULL,
  day date NOT NULL,
  sec int NOT NULL,
  computed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, day)
);
ALTER TABLE public.day_load_marks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.day_load_marks FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.recompute_late_days(p_user uuid, p_days integer DEFAULT 14)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_today date := (now() AT TIME ZONE 'Europe/Berlin')::date;
  d date; a timestamptz; b timestamptz; v_sec int; v_prev int; v_old numeric; v_new numeric; v_done int := 0; v_msg text;
BEGIN
  FOR d IN SELECT g::date FROM generate_series(v_today - p_days, v_today - 1, interval '1 day') g LOOP
    a := d::timestamp AT TIME ZONE 'Europe/Berlin';
    b := (d + 1)::timestamp AT TIME ZONE 'Europe/Berlin';
    SELECT COALESCE(sum(sec), 0) INTO v_sec FROM body_minutes WHERE user_id = p_user AND minute >= a AND minute < b;
    SELECT sec INTO v_prev FROM day_load_marks WHERE user_id = p_user AND day = d;
    CONTINUE WHEN v_sec = 0 OR v_sec < v_prev + 60;
    -- still downloading: wait for the next round
    CONTINUE WHEN EXISTS (SELECT 1 FROM realtime_health WHERE user_id = p_user AND recorded_at >= a AND recorded_at < b
                             AND created_at > now() - interval '10 minutes');
    SELECT strain_score INTO v_old FROM health_metrics WHERE user_id = p_user AND metric_date = d;
    PERFORM compute_load_metrics(p_user, d);
    SELECT strain_score INTO v_new FROM health_metrics WHERE user_id = p_user AND metric_date = d;
    INSERT INTO day_load_marks (user_id, day, sec) VALUES (p_user, d, v_sec)
    ON CONFLICT (user_id, day) DO UPDATE SET sec = EXCLUDED.sec, computed_at = now();
    IF v_new IS DISTINCT FROM v_old THEN
      v_msg := 'date=' || d || ' strain=' || COALESCE(v_old::text, 'none') || '->' || COALESCE(v_new::text, 'none') || ' sec=' || v_sec;
      INSERT INTO bridge_logs (user_id, source, category, key, value, content)
      VALUES (p_user, 'server', 'late_day_recompute', 'late_day_recompute', v_msg, '[SERVER] late_day_recompute: ' || v_msg);
      v_done := v_done + 1;
    END IF;
  END LOOP;
  -- the night is scored a few minutes before its late minutes are counted, so an empty breathing value gets a second look
  PERFORM set_config('lucid.server_write', 'on', true);
  UPDATE health_metrics h SET respiratory_rate = n.o_resp
    FROM (SELECT m.metric_date, x.o_resp FROM health_metrics m CROSS JOIN LATERAL nightly_autonomic(p_user, m.metric_date) x
           WHERE m.user_id = p_user AND m.metric_date BETWEEN v_today - p_days AND v_today
             AND m.sleep_complete AND m.respiratory_rate IS NULL) n
   WHERE h.user_id = p_user AND h.metric_date = n.metric_date AND n.o_resp IS NOT NULL;
  RETURN v_done;
END;
$function$;
REVOKE ALL ON FUNCTION public.recompute_late_days(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.recompute_late_days(uuid, integer) TO service_role;

SELECT cron.schedule('recompute_late_days', '20 * * * *', $$SELECT public.recompute_late_days('372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid)$$);
