-- Rollback for v257: restores prior stamp_sleep_stages, recompute_health_metrics,
-- alertness_curve, energy_read, and refresh_current_state_from_realtime, and drops sleep_stage_segments.

DROP FUNCTION IF EXISTS public.sleep_stage_segments(uuid, date);
DROP TABLE IF EXISTS public.sleep_stage_segments_cache;
DROP TABLE IF EXISTS public.night_recompute_marks;

CREATE OR REPLACE FUNCTION public.stamp_sleep_stages(p_user_id uuid, p_target_date date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  win_start timestamptz := ((p_target_date - 1)::text || ' 19:00:00')::timestamp AT TIME ZONE 'Europe/Berlin';
  win_end   timestamptz := (p_target_date::text     || ' 12:00:00')::timestamp AT TIME ZONE 'Europe/Berlin';
  last_m    timestamptz;
  n_set     int := 0;
  n_back    int := 0;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id THEN RETURN 0; END IF;

  SELECT max(n_m_ts) INTO last_m FROM sleep_night_minutes(p_user_id, p_target_date, 'Europe/Berlin');
  IF last_m > now() - interval '45 minutes' THEN RETURN 0; END IF;

  WITH st AS (SELECT n_m_ts AS m, n_stage AS stage FROM sleep_night_minutes(p_user_id, p_target_date, 'Europe/Berlin'))
  UPDATE realtime_health r
     SET sleep_stage_app = CASE WHEN r.sleep_stage_src IS NULL THEN r.sleep_stage ELSE r.sleep_stage_app END,
         sleep_stage_src = 'server',
         sleep_stage     = st.stage
    FROM st
   WHERE r.user_id = p_user_id
     AND r.recorded_at >= win_start AND r.recorded_at < win_end
     AND date_trunc('minute', r.recorded_at) = st.m
     AND (r.sleep_stage IS DISTINCT FROM st.stage OR r.sleep_stage_src IS NULL);
  GET DIAGNOSTICS n_set = ROW_COUNT;

  WITH st AS (SELECT n_m_ts AS m FROM sleep_night_minutes(p_user_id, p_target_date, 'Europe/Berlin'))
  UPDATE realtime_health r
     SET sleep_stage = r.sleep_stage_app, sleep_stage_src = NULL, sleep_stage_app = NULL
   WHERE r.user_id = p_user_id
     AND r.recorded_at >= win_start AND r.recorded_at < win_end
     AND r.sleep_stage_src = 'server'
     AND NOT EXISTS (SELECT 1 FROM st WHERE st.m = date_trunc('minute', r.recorded_at));
  GET DIAGNOSTICS n_back = ROW_COUNT;

  RETURN n_set + n_back;
END;
$function$;

CREATE OR REPLACE FUNCTION public.recompute_health_metrics(p_user_id uuid, p_target_date date DEFAULT NULL::date)
 RETURNS health_metrics
 LANGUAGE plpgsql
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  target_date         date;
  win                 record;
  q                   record;
  s_score             numeric;
  r_score             numeric;
  consistency         numeric;
  result_row          public.health_metrics;
  has_open_alert      boolean;
  has_recent_backfill boolean;
  is_alcohol          boolean;
  st_clean            numeric;
  is_low_conf         boolean;
  ok                  boolean;
  na                  record;
  v_need              numeric;
  v_a250              public.night_assessments_v250;
  v_a250_alc          boolean;
BEGIN
  PERFORM set_config('lucid.server_write', 'on', true);
  target_date := COALESCE(p_target_date, (now() AT TIME ZONE 'Europe/Berlin')::date);

  is_alcohol := public.drinking_flagged_night(p_user_id, target_date)
                OR COALESCE(public.detect_overnight_alcohol(p_user_id, target_date), false);
  st_clean := public.clean_skin_temp_day(p_user_id, target_date);

  SELECT * INTO win FROM public.detect_sleep_window(p_user_id, target_date);

  IF win.o_sleep_start IS NULL OR COALESCE(win.o_asleep_min, 0) < 60 THEN
    SELECT EXISTS (
      SELECT 1 FROM public.ble_freshness_alerts
      WHERE user_id = p_user_id AND state = 'open' AND detected_at >= NOW() - INTERVAL '3 hours'
    ) INTO has_open_alert;

    SELECT EXISTS (
      SELECT 1 FROM public.bridge_logs
      WHERE user_id = p_user_id AND created_at >= NOW() - INTERVAL '60 minutes'
        AND ((key = 'history_sync_gap_check' AND value::text LIKE '%decision=download%')
          OR key IN ('history_sync_request_sent','history_sync_complete','history_sync_batch_start'))
    ) INTO has_recent_backfill;

    IF (has_open_alert OR has_recent_backfill)
       AND target_date >= (now() AT TIME ZONE 'Europe/Berlin')::date - 4 THEN
      SELECT * INTO result_row FROM public.health_metrics
      WHERE user_id = p_user_id AND metric_date = target_date;
      IF result_row.metric_date IS NULL THEN RETURN NULL; END IF;
      RETURN result_row;
    END IF;

    SELECT * INTO q FROM public.sleep_window_quality(p_user_id, target_date, NULL, NULL, COALESCE(win.o_asleep_min, 0));

    INSERT INTO public.health_metrics (user_id, metric_date, source, alcohol_impact, skin_temp,
                                       sleep_complete, sleep_incomplete_reason, sleep_coverage_pct,
                                       sleep_max_gap_min, sleep_measured_min)
    VALUES (p_user_id, target_date, 'pg_recompute', CASE WHEN is_alcohol THEN 1.0 ELSE NULL END, st_clean,
            false, q.o_reason, q.o_coverage_pct, q.o_max_gap_min, win.o_asleep_min)
    ON CONFLICT (user_id, metric_date) DO UPDATE SET
      alcohol_impact = CASE WHEN is_alcohol THEN 1.0 ELSE public.health_metrics.alcohol_impact END,
      skin_temp      = EXCLUDED.skin_temp,
      sleep_complete = false,
      sleep_incomplete_reason = EXCLUDED.sleep_incomplete_reason,
      sleep_coverage_pct = EXCLUDED.sleep_coverage_pct,
      sleep_max_gap_min = EXCLUDED.sleep_max_gap_min,
      sleep_measured_min = EXCLUDED.sleep_measured_min,
      sleep_start = NULL, sleep_end = NULL, sleep_hours = NULL,
      deep_sleep_min = NULL, rem_sleep_min = NULL, light_sleep_min = NULL, awake_min = NULL,
      sleep_efficiency_pct = NULL, sleep_score = NULL, recovery_score = NULL,
      readiness_score = NULL, readiness_level = NULL, hrv_avg = NULL, resting_hr = NULL,
      respiratory_rate = NULL, sdnn_avg = NULL, pnn50_avg = NULL, dfa_alpha1_avg = NULL,
      poincare_sd1 = NULL, poincare_sd2 = NULL, poincare_ratio = NULL, nocturnal_hr_dip = NULL,
      sleep_debt_hours = NULL, vo2max_estimate = NULL, cognitive_capacity_score = NULL, cognitive_label = NULL;

    BEGIN PERFORM public.stamp_sleep_stages(p_user_id, target_date); EXCEPTION WHEN OTHERS THEN NULL; END;

    SELECT * INTO result_row FROM public.health_metrics WHERE user_id = p_user_id AND metric_date = target_date;
    RETURN result_row;
  END IF;

  is_low_conf := COALESCE(win.o_asleep_min, 0) < 240;

  SELECT * INTO q FROM public.sleep_window_quality(
    p_user_id, target_date, win.o_sleep_start, win.o_sleep_end, win.o_asleep_min);
  ok := COALESCE(q.o_complete, true);

  IF ok THEN
    consistency := public.sleep_consistency_score(p_user_id, target_date);
    SELECT s.target_h INTO v_need FROM public.smart_wake_sessions s
     WHERE s.user_id = p_user_id AND s.target_h IS NOT NULL
       AND s.armed_at >= ((target_date - 1)::timestamp + interval '12 hours') AT TIME ZONE 'Europe/Berlin'
       AND s.armed_at <  (target_date::timestamp + interval '8 hours') AT TIME ZONE 'Europe/Berlin'
     ORDER BY s.armed_at DESC LIMIT 1;
    IF v_need IS NULL THEN
      SELECT c.target_h INTO v_need FROM public.compute_sleep_need(p_user_id, target_date) c;
    END IF;
    s_score := public.compute_sleep_score(
      win.o_total_min, win.o_asleep_min, win.o_deep_min, win.o_rem_min,
      win.o_efficiency_pct, consistency, v_need);
    r_score := public.compute_recovery_score(
      p_user_id, win.o_hrv_avg, win.o_resting_hr, s_score, target_date);
  ELSE
    s_score := NULL; r_score := NULL;
  END IF;

  INSERT INTO public.health_metrics (
    user_id, metric_date, source,
    sleep_start, sleep_end, sleep_hours,
    deep_sleep_min, rem_sleep_min, light_sleep_min, awake_min,
    sleep_efficiency_pct, sleep_score, recovery_score,
    hrv_avg, resting_hr,
    readiness_level, readiness_score, alcohol_impact, skin_temp,
    sleep_coverage_pct, sleep_max_gap_min, sleep_measured_min,
    sleep_complete, sleep_incomplete_reason, sleep_consistency_pct
  )
  VALUES (
    p_user_id, target_date, 'pg_recompute',
    COALESCE(q.o_start_used, win.o_sleep_start),
    COALESCE(q.o_end_used,   win.o_sleep_end),
    CASE WHEN ok THEN ROUND(win.o_asleep_min / 60.0, 1) END,
    win.o_deep_min, win.o_rem_min, win.o_light_min, win.o_awake_min,
    CASE WHEN ok THEN win.o_efficiency_pct END, s_score, r_score,
    CASE WHEN ok OR COALESCE(win.o_asleep_min, 0) >= 90 THEN win.o_hrv_avg END,
    CASE WHEN ok OR COALESCE(win.o_asleep_min, 0) >= 90 THEN win.o_resting_hr END,
    CASE WHEN NOT ok        THEN 'incomplete'
         WHEN is_low_conf   THEN 'low_confidence'
         WHEN r_score >= 67 THEN 'green'
         WHEN r_score >= 34 THEN 'yellow'
         ELSE 'red' END,
    r_score,
    CASE WHEN is_alcohol THEN 1.0 ELSE NULL END,
    st_clean,
    q.o_coverage_pct, q.o_max_gap_min, win.o_asleep_min,
    ok, q.o_reason,
    CASE WHEN consistency IS NULL THEN NULL ELSE round(consistency) END
  )
  ON CONFLICT (user_id, metric_date) DO UPDATE SET
    source = 'pg_recompute',
    sleep_start = EXCLUDED.sleep_start,
    sleep_end = EXCLUDED.sleep_end,
    sleep_hours = EXCLUDED.sleep_hours,
    deep_sleep_min = EXCLUDED.deep_sleep_min,
    rem_sleep_min = EXCLUDED.rem_sleep_min,
    light_sleep_min = EXCLUDED.light_sleep_min,
    awake_min = EXCLUDED.awake_min,
    sleep_efficiency_pct = EXCLUDED.sleep_efficiency_pct,
    sleep_score = EXCLUDED.sleep_score,
    recovery_score = EXCLUDED.recovery_score,
    hrv_avg = EXCLUDED.hrv_avg,
    resting_hr = EXCLUDED.resting_hr,
    readiness_level = EXCLUDED.readiness_level,
    readiness_score = EXCLUDED.readiness_score,
    alcohol_impact = CASE WHEN is_low_conf
                          THEN CASE WHEN is_alcohol THEN 1.0 ELSE public.health_metrics.alcohol_impact END
                          ELSE EXCLUDED.alcohol_impact END,
    skin_temp = EXCLUDED.skin_temp,
    sleep_coverage_pct = EXCLUDED.sleep_coverage_pct,
    sleep_max_gap_min = EXCLUDED.sleep_max_gap_min,
    sleep_measured_min = EXCLUDED.sleep_measured_min,
    sleep_complete = EXCLUDED.sleep_complete,
    sleep_incomplete_reason = EXCLUDED.sleep_incomplete_reason,
    sleep_consistency_pct = COALESCE(EXCLUDED.sleep_consistency_pct, public.health_metrics.sleep_consistency_pct);

  SELECT * INTO na FROM public.nightly_autonomic(p_user_id, target_date);
  UPDATE public.health_metrics SET
    respiratory_rate = na.o_resp, sdnn_avg = na.o_sdnn, pnn50_avg = na.o_pnn50, dfa_alpha1_avg = na.o_dfa,
    poincare_sd1 = na.o_sd1, poincare_sd2 = na.o_sd2, poincare_ratio = na.o_sd_ratio, nocturnal_hr_dip = na.o_hr_dip,
    sleep_debt_hours = na.o_debt_h, vo2max_estimate = na.o_vo2,
    cognitive_capacity_score = na.o_cog, cognitive_label = na.o_cog_label
  WHERE user_id = p_user_id AND metric_date = target_date;

  BEGIN PERFORM public.stamp_sleep_stages(p_user_id, target_date); EXCEPTION WHEN OTHERS THEN NULL; END;

  IF ok THEN
    BEGIN
      v_a250 := public.assess_night_v250(p_user_id, target_date, 'Europe/Berlin', true);
      v_a250_alc := v_a250.verdict IN ('breath_confirmed', 'label_confirmed_alcohol', 'off_baseline_likely_alcohol');
      UPDATE public.health_metrics
         SET alcohol_drinks_est  = CASE WHEN v_a250_alc THEN v_a250.drinks_est ELSE NULL END,
             alcohol_confidence  = CASE WHEN v_a250_alc THEN v_a250.confidence ELSE NULL END,
             alcohol_impact      = CASE WHEN v_a250_alc THEN 1.0 ELSE NULL END,
             alcohol_assessed_at = now()
       WHERE user_id = p_user_id AND metric_date = target_date;
      PERFORM public.illness_cusum_ensemble(p_user_id, target_date);
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'v250 post-recompute assessment failed for %: %', target_date, SQLERRM;
    END;
  END IF;

  SELECT * INTO result_row FROM public.health_metrics
  WHERE user_id = p_user_id AND metric_date = target_date;
  RETURN result_row;
END;
$function$;

CREATE OR REPLACE FUNCTION public.alertness_curve(p_user uuid, p_from timestamptz, p_to timestamptz, p_step_min int DEFAULT 15)
RETURNS TABLE(at timestamptz, alertness numeric, s numeric, c numeric, w numeric, asleep boolean, phase_h numeric)
LANGUAGE plpgsql STABLE AS $function$
DECLARE
  v_start timestamptz := date_bin('5 minutes', p_from, '2000-01-01'::timestamptz) - interval '7 days';
  v_rhr numeric; v_mid numeric; v_phase numeric;
  v_S numeric := 7; v_was_asleep boolean := false; v_last_wake timestamptz;
  v_h numeric; v_C numeric; v_W numeric; r record;
BEGIN
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY resting_hr) INTO v_rhr
  FROM health_metrics WHERE user_id = p_user AND resting_hr IS NOT NULL
    AND metric_date BETWEEN (p_from AT TIME ZONE 'Europe/Berlin')::date - 30 AND (p_from AT TIME ZONE 'Europe/Berlin')::date;
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY mid) INTO v_mid FROM (
    SELECT mod((extract(epoch FROM ((sleep_end - make_interval(secs => sleep_hours * 3600)) AT TIME ZONE 'Europe/Berlin')::time) / 3600.0
                + sleep_hours / 2.0)::numeric, 24) mid
    FROM health_metrics WHERE user_id = p_user AND sleep_end < p_from AND sleep_hours > 2 AND coalesce(excluded, false) = false
    ORDER BY metric_date DESC LIMIT 14) x;
  v_phase := 16.8 + (coalesce(v_mid, 3.0) - 3.0);

  FOR r IN
    WITH b AS (SELECT g AS t FROM generate_series(v_start, p_to, interval '5 minutes') g),
    win AS (SELECT sleep_start, sleep_end FROM health_metrics
            WHERE user_id = p_user AND sleep_start IS NOT NULL AND sleep_end > v_start AND sleep_start < p_to),
    last_end AS (SELECT max(sleep_end) e FROM health_metrics WHERE user_id = p_user AND sleep_end <= p_to),
    tr AS (SELECT date_bin('5 minutes', t.at, v_start) t,
                  avg(CASE WHEN t.stage IN ('light_rem', 'deep') THEN 1.0 WHEN t.stage = 'awake' THEN 0.0 END) frac
           FROM smart_wake_trace t JOIN smart_wake_sessions ss ON ss.id = t.session_id
           WHERE ss.user_id = p_user AND t.at >= v_start AND t.at < p_to AND t.stage IN ('light_rem', 'deep', 'awake')
           GROUP BY 1),
    m AS (SELECT date_bin('5 minutes', recorded_at, v_start) t,
                 avg(CASE WHEN lower(coalesce(sleep_stage, '')) IN ('light', 'deep', 'rem') THEN 1.0 ELSE 0.0 END) frac,
                 avg(heart_rate) hr
          FROM realtime_health
          WHERE user_id = p_user AND source = 'whoop_ble' AND recorded_at >= v_start AND recorded_at < p_to
          GROUP BY 1)
    SELECT b.t,
           CASE
             WHEN EXISTS (SELECT 1 FROM win WHERE b.t >= win.sleep_start AND b.t < win.sleep_end) THEN coalesce(tr.frac > 0.5, m.frac >= 0.5, true)
             WHEN b.t > coalesce((SELECT e FROM last_end), v_start) + interval '6 hours'
               THEN coalesce(tr.frac > 0.5, m.frac >= 0.5 AND m.hr < coalesce(v_rhr, 55) + 15, false)
             ELSE false
           END AS sl
    FROM b LEFT JOIN m ON m.t = b.t LEFT JOIN tr ON tr.t = b.t ORDER BY b.t
  LOOP
    IF r.sl THEN
      v_S := 14.3 - (14.3 - v_S) * exp(-0.381 * 5 / 60.0);
    ELSE
      IF v_was_asleep THEN v_last_wake := r.t; END IF;
      v_S := 2.4 + (v_S - 2.4) * exp(-0.0353 * 5 / 60.0);
    END IF;
    v_was_asleep := r.sl;
    v_h := extract(epoch FROM (r.t AT TIME ZONE 'Europe/Berlin')::time) / 3600.0;
    v_C := 2.5 * cos(2 * pi() * (v_h - v_phase) / 24.0);
    v_W := CASE WHEN NOT r.sl AND v_last_wake IS NOT NULL
                THEN -5.72 * exp(-1.51 * extract(epoch FROM (r.t - v_last_wake)) / 3600.0) ELSE 0 END;
    IF r.t >= p_from AND mod((extract(epoch FROM r.t) / 60)::bigint, p_step_min) = 0 THEN
      at := r.t; s := round(v_S, 2); c := round(v_C, 2); w := round(v_W, 2);
      alertness := round(v_S + v_C + v_W, 2); asleep := r.sl; phase_h := round(v_phase, 2);
      RETURN NEXT;
    END IF;
  END LOOP;
END;
$function$;

CREATE OR REPLACE FUNCTION public.energy_read(p_user uuid, p_day date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $function$
DECLARE
  v_night record; v_need numeric; v_hab numeric; v_bal numeric; v_first timestamptz; v_before numeric;
  v_low numeric; v_low_at timestamptz; v_below7 int := 0; v_second numeric := 0; v_rec numeric; v_off numeric; v_line text; v_to timestamptz;
  a_at timestamptz[]; a_al numeric[]; a_sl boolean[]; i int; v_h numeric;
BEGIN
  SELECT sleep_start, sleep_end, sleep_hours, recovery_score INTO v_night
  FROM health_metrics WHERE user_id = p_user AND metric_date = p_day;
  IF v_night.sleep_start IS NULL THEN RETURN jsonb_build_object('day', p_day, 'status', 'no_night'); END IF;
  v_rec := v_night.recovery_score;
  SELECT target_h INTO v_need FROM smart_wake_sessions
  WHERE user_id = p_user AND (armed_at AT TIME ZONE 'Europe/Berlin')::date = p_day - 1 ORDER BY armed_at DESC LIMIT 1;
  v_need := coalesce(v_need, 8.0);
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM (sleep_end AT TIME ZONE 'Europe/Berlin')::time) / 3600.0)
    INTO v_hab FROM (SELECT sleep_end FROM health_metrics WHERE user_id = p_user AND metric_date < p_day AND metric_date >= p_day - 14
                     AND sleep_hours > 2 AND coalesce(excluded, false) = false) x;
  SELECT sum(coalesce(s.target_h, 8.0) - h.sleep_hours) INTO v_bal
  FROM health_metrics h LEFT JOIN LATERAL (SELECT target_h FROM smart_wake_sessions s WHERE s.user_id = p_user
       AND (s.armed_at AT TIME ZONE 'Europe/Berlin')::date = h.metric_date - 1 ORDER BY armed_at DESC LIMIT 1) s ON true
  WHERE h.user_id = p_user AND h.metric_date BETWEEN p_day - 14 AND p_day - 1 AND h.sleep_hours > 2;

  v_to := least(now(), (p_day + 1)::timestamp AT TIME ZONE 'Europe/Berlin');
  SELECT array_agg(a.at ORDER BY a.at), array_agg(a.alertness ORDER BY a.at), array_agg(a.asleep ORDER BY a.at)
    INTO a_at, a_al, a_sl FROM alertness_curve(p_user, v_night.sleep_start, v_to, 5) a;

  v_before := 0;
  FOR i IN 1 .. coalesce(array_length(a_at, 1), 0) - 1 LOOP
    IF a_sl[i] THEN v_before := v_before + 5 / 60.0; END IF;
    IF v_before >= 5.5 AND NOT a_sl[i] AND NOT a_sl[i + 1]
       AND extract(hour FROM a_at[i] AT TIME ZONE 'Europe/Berlin') BETWEEN 5 AND 13 THEN v_first := a_at[i]; EXIT; END IF;
  END LOOP;
  v_first := coalesce(v_first, v_night.sleep_end);
  v_before := 0;
  FOR i IN 1 .. coalesce(array_length(a_at, 1), 0) LOOP
    IF a_at[i] < v_first AND a_sl[i] THEN v_before := v_before + 5 / 60.0; END IF;
    IF a_at[i] >= v_first AND a_at[i] < v_night.sleep_end + interval '1 hour' AND a_sl[i] THEN v_second := v_second + 5 / 60.0; END IF;
    v_h := extract(epoch FROM (a_at[i] AT TIME ZONE 'Europe/Berlin')::time) / 3600.0;
    IF a_at[i] >= v_first AND NOT a_sl[i] AND v_h < 21 AND (a_at[i] AT TIME ZONE 'Europe/Berlin')::date = p_day THEN
      IF v_low IS NULL OR a_al[i] < v_low THEN v_low := a_al[i]; v_low_at := a_at[i]; END IF;
      IF a_al[i] < 7 THEN v_below7 := v_below7 + 5; END IF;
    END IF;
  END LOOP;
  v_off := round((v_hab - extract(epoch FROM (v_first AT TIME ZONE 'Europe/Berlin')::time) / 3600.0)::numeric, 1);

  v_line := concat_ws(' · ',
    CASE WHEN v_off >= 1 THEN format('Up %s h before your usual %s', v_off, to_char(make_time(floor(v_hab)::int, round((v_hab - floor(v_hab)) * 60)::int % 60, 0), 'HH24:MI')) END,
    format('%s of %s h slept by %s', round(v_before, 1), round(v_need, 1), to_char(v_first AT TIME ZONE 'Europe/Berlin', 'HH24:MI')),
    CASE WHEN v_second >= 0.5 THEN format('back asleep %s h until %s', round(v_second, 1), to_char(v_night.sleep_end AT TIME ZONE 'Europe/Berlin', 'HH24:MI')) END,
    CASE WHEN v_bal > 1 THEN format('%s h short over 14 nights', round(v_bal, 1))
         WHEN v_bal < -1 THEN format('14 nights: %s h over need', round(-v_bal, 1)) ELSE '14 nights on target' END,
    CASE WHEN v_below7 > 0 THEN format('%s min foggy, worst %s', v_below7, to_char(v_low_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')) END);

  RETURN jsonb_build_object(
    'day', p_day, 'status', 'ok', 'model', 'three_process_v253',
    'first_wake', to_char(v_first AT TIME ZONE 'Europe/Berlin', 'HH24:MI'),
    'habitual_wake_h', round(v_hab::numeric, 2), 'clock_offset_h', v_off,
    'slept_before_first_wake_h', round(v_before, 2), 'back_asleep_h', round(v_second, 2), 'need_h', round(v_need, 2),
    'balance_14n_h', round(v_bal, 2), 'lowest_alertness', v_low,
    'lowest_at', to_char(v_low_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI'), 'foggy_min', v_below7,
    'recovery', v_rec, 'line', v_line,
    'note', 'Wellness estimate from strap timing, not a diagnosis. Tired for 2+ weeks with sleep on target: see a doctor.');
END;
$function$;

CREATE OR REPLACE FUNCTION public.refresh_current_state_from_realtime()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_user UUID := NEW.user_id;
  v_now TIMESTAMPTZ := NEW.recorded_at;

  v_last_15m_start TIMESTAMPTZ := v_now - INTERVAL '15 minutes';
  v_last_1h_start  TIMESTAMPTZ := v_now - INTERVAL '1 hour';
  v_last_7d_start  TIMESTAMPTZ := v_now - INTERVAL '7 days';

  v_cog_15m NUMERIC;
  v_cog_label TEXT;
  v_illness_1h NUMERIC;
  v_baseline_hrv NUMERIC;
  v_baseline_rhr INTEGER;
  v_baseline_rr NUMERIC;

  v_stage TEXT;
  v_readiness TEXT;
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.current_state
    WHERE user_id = v_user AND updated_at > v_now - INTERVAL '5 seconds'
  ) THEN
    RETURN NEW;
  END IF;

  v_stage := CASE lower(coalesce(NEW.sleep_stage, ''))
               WHEN 'awake'     THEN
                 CASE WHEN NEW.heart_rate IS NULL
                        OR NEW.heart_rate >= COALESCE(
                             (SELECT baseline_resting_hr + 10 FROM public.current_state WHERE user_id = v_user), 62)
                      THEN 'awake' ELSE 'light' END
               WHEN 'light'     THEN 'light'
               WHEN 'deep'      THEN 'deep'
               WHEN 'rem'       THEN 'rem'
               WHEN 'light_rem' THEN 'light'
               WHEN 'sws'       THEN 'deep'
               ELSE NULL
             END;

  IF v_stage IN ('light','deep','rem')
     AND (v_now AT TIME ZONE 'Europe/Berlin')::time >= '12:00'
     AND (v_now AT TIME ZONE 'Europe/Berlin')::time <  '21:00'
     AND NEW.heart_rate >= COALESCE((SELECT baseline_resting_hr + 15 FROM public.current_state WHERE user_id = v_user), 66)
     AND EXISTS (SELECT 1 FROM public.health_metrics h
                 WHERE h.user_id = v_user AND h.sleep_end IS NOT NULL
                   AND h.sleep_end > v_now - INTERVAL '14 hours'
                   AND h.sleep_end < v_now - INTERVAL '30 minutes') THEN
    v_stage := 'awake';
  END IF;

  v_readiness := CASE lower(coalesce(NEW.readiness, ''))
                   WHEN 'green'  THEN 'green'
                   WHEN 'yellow' THEN 'yellow'
                   WHEN 'red'    THEN 'red'
                   ELSE NULL
                 END;

  SELECT AVG(cognitive_capacity) INTO v_cog_15m
  FROM public.realtime_health
  WHERE user_id = v_user AND recorded_at >= v_last_15m_start
    AND cognitive_capacity IS NOT NULL AND cognitive_capacity > 0;

  SELECT cognitive_label INTO v_cog_label
  FROM public.realtime_health
  WHERE user_id = v_user AND recorded_at >= v_last_15m_start
    AND cognitive_label IS NOT NULL
  GROUP BY cognitive_label ORDER BY COUNT(*) DESC LIMIT 1;

  IF v_cog_label IS NOT NULL AND v_cog_label NOT IN ('Full','Good','Reduced','Low') THEN
    v_cog_label := NULL;
  END IF;

  SELECT MAX(illness_risk) INTO v_illness_1h
  FROM public.realtime_health
  WHERE user_id = v_user AND recorded_at >= v_last_1h_start
    AND illness_risk IS NOT NULL;

  SELECT AVG(hrv_rmssd),
         (percentile_cont(0.05) WITHIN GROUP (ORDER BY heart_rate))::INTEGER,
         AVG(respiratory_rate)
  INTO v_baseline_hrv, v_baseline_rhr, v_baseline_rr
  FROM public.realtime_health
  WHERE user_id = v_user AND recorded_at >= v_last_7d_start
    AND sleep_stage IN ('deep','rem','light')
    AND hrv_rmssd IS NOT NULL AND hrv_rmssd > 0;

  INSERT INTO public.current_state (
    user_id, updated_at,
    strap_connected, last_ble_sample_at, battery_pct,
    current_hr, current_hrv_rmssd, current_sdnn, current_dfa_alpha1, current_respiratory_rate,
    current_cognitive_capacity, current_cognitive_label, current_readiness,
    current_illness_risk, current_sleep_stage,
    current_hmm_state, current_hmm_state_id,
    baseline_hrv_avg, baseline_resting_hr, baseline_respiratory_rate,
    current_activity_state
  ) VALUES (
    v_user, v_now,
    TRUE, v_now, NEW.battery_pct,
    NEW.heart_rate, NEW.hrv_rmssd, NEW.sdnn, NEW.dfa_alpha1, NEW.respiratory_rate,
    v_cog_15m::INTEGER, v_cog_label, v_readiness,
    v_illness_1h, v_stage,
    NEW.hmm_state, NEW.hmm_state_id,
    v_baseline_hrv, v_baseline_rhr, v_baseline_rr,
    CASE
      WHEN v_stage IN ('deep','rem','light') THEN 'sleeping'
      WHEN NEW.heart_rate > 110 THEN 'active'
      ELSE 'resting'
    END
  )
  ON CONFLICT (user_id) DO UPDATE SET
    updated_at = EXCLUDED.updated_at,
    strap_connected = TRUE,
    last_ble_sample_at = EXCLUDED.last_ble_sample_at,
    battery_pct = EXCLUDED.battery_pct,
    current_hr = EXCLUDED.current_hr,
    current_hrv_rmssd = EXCLUDED.current_hrv_rmssd,
    current_sdnn = COALESCE(EXCLUDED.current_sdnn, current_state.current_sdnn),
    current_dfa_alpha1 = COALESCE(EXCLUDED.current_dfa_alpha1, current_state.current_dfa_alpha1),
    current_respiratory_rate = COALESCE(EXCLUDED.current_respiratory_rate, current_state.current_respiratory_rate),
    current_cognitive_capacity = COALESCE(EXCLUDED.current_cognitive_capacity, current_state.current_cognitive_capacity),
    current_cognitive_label = COALESCE(EXCLUDED.current_cognitive_label, current_state.current_cognitive_label),
    current_readiness = COALESCE(EXCLUDED.current_readiness, current_state.current_readiness),
    current_illness_risk = COALESCE(EXCLUDED.current_illness_risk, current_state.current_illness_risk),
    current_sleep_stage = EXCLUDED.current_sleep_stage,
    current_hmm_state = COALESCE(EXCLUDED.current_hmm_state, current_state.current_hmm_state),
    current_hmm_state_id = COALESCE(EXCLUDED.current_hmm_state_id, current_state.current_hmm_state_id),
    baseline_hrv_avg = COALESCE(EXCLUDED.baseline_hrv_avg, current_state.baseline_hrv_avg),
    baseline_resting_hr = COALESCE(EXCLUDED.baseline_resting_hr, current_state.baseline_resting_hr),
    baseline_respiratory_rate = COALESCE(EXCLUDED.baseline_respiratory_rate, current_state.baseline_respiratory_rate),
    current_activity_state = EXCLUDED.current_activity_state;

  RETURN NEW;

EXCEPTION WHEN OTHERS THEN
  PERFORM public.log_trigger_failure(v_user, 'refresh_current_state_from_realtime',
                                     SQLSTATE, SQLERRM);
  RETURN NEW;
END;
$function$;
