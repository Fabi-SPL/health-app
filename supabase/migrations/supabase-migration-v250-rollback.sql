-- Rollback for v250 algorithm rework. Restores pre-v250 functions, cron #52 schedule,
-- and drops additive v250 objects (backup tables *_v250_backup are preserved for data restore).
BEGIN;

DROP VIEW IF EXISTS public.v_insights_nights_v250;
DROP FUNCTION IF EXISTS public.stamp_alcohol_assessment(uuid, integer);
DROP FUNCTION IF EXISTS public.correct_night_label(date, text, text, uuid);
DROP FUNCTION IF EXISTS public.find_night_twins(uuid, date, integer);
DROP FUNCTION IF EXISTS public.compute_plain_insights(uuid);
DROP FUNCTION IF EXISTS public.log_replay_accuracy(uuid, integer);
DROP FUNCTION IF EXISTS public.assess_night_v250(uuid, date, text, boolean);
DROP FUNCTION IF EXISTS public.is_clean_baseline_night(uuid, date);
DROP TABLE IF EXISTS public.replay_accuracy_log;
DROP TABLE IF EXISTS public.night_assessments_v250;

DO $cron$
BEGIN
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobid = 52) THEN
    UPDATE cron.job
       SET schedule = '30 7 * * *',
           command  = 'SELECT stamp_alcohol_assessment(''372210e5-1dda-41b3-b759-5ff72293b8ff''::uuid)'
     WHERE jobid = 52;
  END IF;
END $cron$;

-- Restore assess_overnight_alcohol
CREATE OR REPLACE FUNCTION public.assess_overnight_alcohol(p_user_id uuid, p_target_date date, p_user_tz text DEFAULT 'Europe/Berlin'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  core_start timestamptz := ((p_target_date - 1)::text || ' 22:00:00')::timestamp AT TIME ZONE p_user_tz;
  core_end   timestamptz := (p_target_date::text       || ' 07:00:00')::timestamp AT TIME ZONE p_user_tz;
  eve_start  timestamptz := ((p_target_date - 1)::text || ' 21:00:00')::timestamp AT TIME ZONE p_user_tz;
  eve_end    timestamptz := (p_target_date::text       || ' 01:00:00')::timestamp AT TIME ZONE p_user_tz;
  detected   boolean;
  manual     boolean;
  asleep_min bigint;
  avg_hr     numeric;
  avg_hrv    numeric;
  eve_min_hr numeric;
  base_rhr   numeric;
  base_hrv   numeric;
  ss         timestamptz;
  se         timestamptz;
  late_hr    numeric;
  delta_hr   numeric;
  delta_hrv  numeric;
  est_hr     numeric;
  est_hrv    numeric;
  est        numeric;
  late_elev  numeric;
  conf       text;
  note       text := NULL;
BEGIN
  SELECT detect_overnight_alcohol(p_user_id, p_target_date, p_user_tz) INTO detected;
  manual := drinking_flagged_night(p_user_id, p_target_date);   -- v207: the night the tap belongs to

  IF NOT detected AND NOT manual THEN
    RETURN jsonb_build_object('detected', false, 'manual', false, 'drinks_est', NULL, 'confidence', NULL);
  END IF;

  SELECT count(DISTINCT date_trunc('minute', recorded_at)), AVG(heart_rate), AVG(hrv_rmssd)
    INTO asleep_min, avg_hr, avg_hrv
  FROM realtime_health
  WHERE user_id = p_user_id AND recorded_at >= core_start AND recorded_at < core_end
    AND heart_rate IS NOT NULL AND heart_rate > 30
    AND sleep_stage IS NOT NULL AND sleep_stage <> 'awake';

  SELECT MIN(heart_rate) INTO eve_min_hr
  FROM realtime_health
  WHERE user_id = p_user_id AND recorded_at >= eve_start AND recorded_at < eve_end
    AND heart_rate IS NOT NULL AND heart_rate > 30;

  -- Same de-polluted sober baseline as v153.
  SELECT COALESCE(percentile_cont(0.5) WITHIN GROUP (ORDER BY resting_hr) FILTER (WHERE resting_hr IS NOT NULL), 50),
         COALESCE(percentile_cont(0.5) WITHIN GROUP (ORDER BY hrv_avg)    FILTER (WHERE hrv_avg    IS NOT NULL), 50)
    INTO base_rhr, base_hrv
  FROM health_metrics hm
  WHERE hm.user_id = p_user_id
    AND hm.metric_date < p_target_date AND hm.metric_date >= p_target_date - 21
    AND COALESCE(hm.excluded, false) = false AND hm.alcohol_impact IS NULL
    AND NOT EXISTS (SELECT 1 FROM alcohol_flags af
                    WHERE af.user_id = p_user_id AND af.flag_date = hm.metric_date AND af.manual_drinking);

  IF asleep_min IS NULL OR asleep_min < 120 OR avg_hr IS NULL OR avg_hrv IS NULL THEN
    RETURN jsonb_build_object('detected', detected, 'manual', manual,
      'drinks_est', CASE WHEN manual THEN 1.0 ELSE NULL END,
      'confidence', 'low', 'note', 'insufficient asleep data');
  END IF;

  delta_hr  := GREATEST(avg_hr - base_rhr, 0);
  delta_hrv := GREATEST(base_hrv - avg_hrv, 0);
  est_hr  := delta_hr  / 2.4;   -- Grosicki males: +2.4 bpm per drink
  est_hrv := delta_hrv / 3.3;   -- Grosicki males: -3.3 ms RMSSD per drink
  est := (est_hr + est_hrv) / 2.0;

  -- Pietilä persistence check: last 2h of the sleep window still elevated -> heavy night.
  SELECT o_sleep_start, o_sleep_end INTO ss, se FROM detect_sleep_window(p_user_id, p_target_date);
  IF se IS NOT NULL THEN
    SELECT AVG(heart_rate) INTO late_hr
    FROM realtime_health
    WHERE user_id = p_user_id AND recorded_at >= se - interval '2 hours' AND recorded_at < se
      AND heart_rate IS NOT NULL AND heart_rate > 30
      AND sleep_stage IS NOT NULL AND sleep_stage <> 'awake';
    late_elev := late_hr - base_rhr;
    IF late_elev IS NOT NULL THEN
      IF late_elev > 6 THEN est := GREATEST(est, 4.0);      -- persists all night
      ELSIF late_elev < 3 THEN est := LEAST(est, 3.5);      -- normalized by morning
      END IF;
    END IF;
  END IF;

  est := ROUND(LEAST(GREATEST(est, 0.5), 12.0) * 2) / 2;

  IF detected AND abs(est_hr - est_hrv) <= 2.0 AND asleep_min >= 240 THEN conf := 'high';
  ELSIF detected AND abs(est_hr - est_hrv) > 5.0 THEN
    conf := 'low'; note := 'HR and HRV estimates disagree — staging likely unreliable this night';
    est := ROUND(LEAST(GREATEST(LEAST(est_hr, est_hrv), 0.5), 12.0) * 2) / 2;
  ELSIF detected THEN conf := 'medium';
  ELSE conf := 'low'; note := 'manual flag only, detector silent';
  END IF;

  -- Illness confound gate (Altini 2021): booze holds the evening HR floor up, sickness doesn't.
  IF (eve_min_hr IS NULL OR eve_min_hr <= base_rhr + 18) AND conf <> 'low' THEN
    conf := CASE conf WHEN 'high' THEN 'medium' ELSE 'low' END;
    note := 'evening HR floor not held — could be illness, not alcohol';
  END IF;

  RETURN jsonb_build_object(
    'detected', detected, 'manual', manual,
    'drinks_est', est, 'confidence', conf, 'note', note,
    'signals', jsonb_build_object(
      'delta_rhr_bpm', ROUND(delta_hr,1), 'delta_rmssd_ms', ROUND(delta_hrv,1),
      'est_from_hr', ROUND(est_hr,1), 'est_from_hrv', ROUND(est_hrv,1),
      'late_night_hr_elev', ROUND(late_elev,1), 'asleep_min', asleep_min,
      'eve_min_hr', eve_min_hr, 'base_rhr', base_rhr, 'base_hrv', ROUND(base_hrv,1)));
END;
$function$;

-- Restore clean_skin_temp_day
CREATE OR REPLACE FUNCTION public.clean_skin_temp_day(p_user_id uuid, p_date date)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  day_start timestamptz := ((p_date::text            || ' 00:00:00')::timestamp) AT TIME ZONE 'Europe/Berlin';
  day_end   timestamptz := (((p_date + 1)::text      || ' 00:00:00')::timestamp) AT TIME ZONE 'Europe/Berlin';
  lo    constant numeric := 28.0;   -- physiological floor
  hi    constant numeric := 39.0;   -- physiological ceiling
  slew  constant numeric := 2.5;    -- day-baseline jump above this = suspect
  raw_med numeric;
  n_gated int;
  base    numeric;
  d_rhr numeric; d_hrv numeric; rhrmed numeric; rhrmad numeric; hrvmed numeric; hrvmad numeric;
  rhr_hi boolean; hrv_lo boolean;
BEGIN
  -- Layer 1 (defensive re-gate) + robust median of the day's plausible readings.
  SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY skin_temp)::numeric, 1),
         count(*)
    INTO raw_med, n_gated
  FROM realtime_health
  WHERE user_id = p_user_id
    AND recorded_at >= day_start AND recorded_at < day_end
    AND skin_temp IS NOT NULL
    AND skin_temp >= lo AND skin_temp <= hi;

  IF n_gated = 0 OR raw_med IS NULL THEN
    RETURN NULL;   -- every reading gated out -> no skin temp for the day
  END IF;

  -- Cross-day slew. Baseline = median of trailing-14-day already-plausible daily skin_temp.
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY skin_temp)
    INTO base
  FROM health_metrics
  WHERE user_id = p_user_id
    AND metric_date < p_date AND metric_date >= p_date - 14
    AND skin_temp IS NOT NULL AND skin_temp >= lo AND skin_temp <= hi;

  IF base IS NOT NULL AND abs(raw_med - base) > slew THEN
    IF raw_med > base THEN
      -- v153 (finding #25): an upward jump is either a real fever OR a stuck-high glitch.
      -- Corroborate with the day's RHR/HRV. Reject as glitch ONLY when BOTH are normal.
      -- Otherwise preserve the elevation (clamped to base+slew: non-destructive, capped so a
      -- stuck sensor cannot write a wild value, but a genuine febrile day is NOT erased).
      SELECT resting_hr, hrv_avg INTO d_rhr, d_hrv
        FROM health_metrics WHERE user_id = p_user_id AND metric_date = p_date;
      SELECT median, mad INTO rhrmed, rhrmad
        FROM personal_baselines WHERE user_id = p_user_id AND metric='resting_hr' AND window_days=30;
      SELECT median, mad INTO hrvmed, hrvmad
        FROM personal_baselines WHERE user_id = p_user_id AND metric='hrv_avg' AND window_days=30;
      rhrmad := GREATEST(COALESCE(rhrmad,3),3);
      hrvmad := GREATEST(COALESCE(hrvmad,4),4);
      rhr_hi := (d_rhr IS NOT NULL AND rhrmed IS NOT NULL AND (d_rhr - rhrmed)/rhrmad >= 1.0);
      hrv_lo := (d_hrv IS NOT NULL AND d_hrv > 0 AND hrvmed IS NOT NULL AND (hrvmed - d_hrv)/hrvmad >= 1.0);
      IF rhr_hi OR hrv_lo THEN
        RETURN base + slew;   -- corroborated fever/illness: preserve, capped at base+slew
      ELSE
        RETURN NULL;          -- RHR & HRV both normal -> stuck-high glitch (v152 behavior kept)
      END IF;
    ELSE
      RETURN NULL;            -- downward jump: keep the v152 stuck-forward-fill rejection
    END IF;
  END IF;

  RETURN raw_med;
END;
$function$;

-- Restore compute_personal_baselines
CREATE OR REPLACE FUNCTION public.compute_personal_baselines(p_user_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  metrics text[] := ARRAY['hrv_avg','resting_hr','sleep_hours','deep_sleep_min',
                          'rem_sleep_min','recovery_score','sleep_score'];
  m   text;
  win int;
  rows_written int := 0;
BEGIN
  FOREACH m IN ARRAY metrics LOOP
    FOREACH win IN ARRAY ARRAY[30,90] LOOP
      EXECUTE format($q$
        WITH d AS (
          SELECT %1$I::numeric AS v
          FROM health_metrics
          WHERE user_id = $1
            AND %1$I IS NOT NULL AND %1$I > 0
            AND metric_date >= CURRENT_DATE - $2
            AND metric_date < CURRENT_DATE
        ),
        s AS (
          SELECT
            percentile_cont(0.5)  WITHIN GROUP (ORDER BY v) AS med,
            avg(v)              AS mean,
            stddev_samp(v)      AS sd,
            count(*)            AS n,
            percentile_cont(0.10) WITHIN GROUP (ORDER BY v) AS p10,
            percentile_cont(0.25) WITHIN GROUP (ORDER BY v) AS p25,
            percentile_cont(0.50) WITHIN GROUP (ORDER BY v) AS p50,
            percentile_cont(0.75) WITHIN GROUP (ORDER BY v) AS p75,
            percentile_cont(0.90) WITHIN GROUP (ORDER BY v) AS p90
          FROM d
        ),
        madc AS (
          SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(v - (SELECT med FROM s))) AS madv
          FROM d
        )
        INSERT INTO personal_baselines
          (user_id, metric, window_days, median, mad, mean, sd, p10,p25,p50,p75,p90, n_obs, computed_at)
        SELECT $1, %2$L, $2, s.med, madc.madv, s.mean, s.sd, s.p10,s.p25,s.p50,s.p75,s.p90,
               COALESCE(s.n,0), now()
        FROM s, madc
        ON CONFLICT (user_id, metric, window_days) DO UPDATE SET
          median=EXCLUDED.median, mad=EXCLUDED.mad, mean=EXCLUDED.mean, sd=EXCLUDED.sd,
          p10=EXCLUDED.p10, p25=EXCLUDED.p25, p50=EXCLUDED.p50, p75=EXCLUDED.p75, p90=EXCLUDED.p90,
          n_obs=EXCLUDED.n_obs, computed_at=now()
      $q$, m, m) USING p_user_id, win;
      rows_written := rows_written + 1;
    END LOOP;
  END LOOP;
  RETURN rows_written;
END;
$function$;

-- Restore detect_live_sleep_onset
CREATE OR REPLACE FUNCTION public.detect_live_sleep_onset(p_user_id uuid, p_since timestamp with time zone, p_now timestamp with time zone DEFAULT now(), p_user_tz text DEFAULT 'Europe/Berlin'::text)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  rhr numeric; night_p05 int; adj int; thresh numeric; onset timestamptz; alc_add int := 0;
BEGIN
  rhr := COALESCE(
    (SELECT baseline_resting_hr FROM current_state WHERE user_id=p_user_id),
    (SELECT median FROM personal_baselines WHERE user_id=p_user_id AND metric='resting_hr' AND window_days=30),
    50);

  SELECT round(percentile_cont(0.05) WITHIN GROUP (ORDER BY heart_rate))::int
    INTO night_p05
  FROM realtime_health
  WHERE user_id=p_user_id AND recorded_at >= p_since AND recorded_at < p_now
    AND heart_rate IS NOT NULL AND heart_rate > 30;

  IF night_p05 IS NULL THEN RETURN NULL; END IF;
  adj := 12 + GREATEST(0, night_p05 - 54);
  -- v246: on a drinking night asleep heart rate sits 5-15 bpm higher, so the +15 cap kept onset 73 min late
  -- (median, 11 drinking nights) and never found it on 2. +8 more on those nights only; sober nights unchanged.
  IF public.is_alcohol_mode(p_user_id, public.night_of(p_since)) THEN alc_add := 8; END IF;
  thresh := LEAST(rhr + 15 + alc_add, GREATEST(rhr + 11, LEAST(80, night_p05 + adj)));

  WITH mb AS (
    SELECT date_trunc('minute', recorded_at) AS m_ts,
           avg(heart_rate)::numeric AS hr_avg,
           avg(COALESCE(accel_mag_mg, 0))::numeric AS accel_avg
    FROM realtime_health
    WHERE user_id=p_user_id AND recorded_at >= p_since AND recorded_at < p_now
      AND heart_rate IS NOT NULL AND heart_rate > 30
    GROUP BY 1
  ),
  smoothed AS (
    SELECT m_ts, accel_avg,
           avg(hr_avg) OVER (ORDER BY m_ts ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING) AS hr_smooth
    FROM mb
  ),
  flagged AS (
    SELECT m_ts,
           CASE WHEN hr_smooth < thresh
                 AND (accel_avg IS NULL OR accel_avg < 40) THEN 1 ELSE 0 END AS is_low
    FROM smoothed
  ),
  sustained AS (
    SELECT m_ts,
      SUM(is_low) OVER (ORDER BY m_ts ROWS BETWEEN CURRENT ROW AND 9 FOLLOWING) AS fwd,
      COUNT(*)    OVER (ORDER BY m_ts ROWS BETWEEN CURRENT ROW AND 9 FOLLOWING) AS n,
      max(m_ts)   OVER (ORDER BY m_ts ROWS BETWEEN CURRENT ROW AND 9 FOLLOWING) AS last_ts,
      SUM(is_low) OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '59 minutes' FOLLOWING) AS hr_low,
      COUNT(*)    OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '59 minutes' FOLLOWING) AS hr_n
    FROM flagged
  )
  SELECT MIN(m_ts) INTO onset
  FROM sustained
  WHERE fwd = 10 AND n = 10 AND last_ts - m_ts <= interval '15 minutes'
    AND hr_n >= 45 AND hr_low >= 0.8 * hr_n;

  RETURN onset;
END;$function$;

-- Restore drunk_confirm_nights
CREATE OR REPLACE FUNCTION public.drunk_confirm_nights(p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid, p_days integer DEFAULT 3)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_med numeric; v_fmed numeric; v_auto numeric; r record; v_delta numeric; v_fd numeric; v_label text; v_src text;
        v_n int := 0; v_said text; v_tap boolean; v_open boolean; v_ill boolean;
BEGIN
  v_auto := coalesce((SELECT (cfg#>>'{drunk,hr_floor,auto_open_at}')::numeric FROM public.biostate_config WHERE user_id = p_user), 60);
  -- a first-half HR for every night in the window, before the sober median that reads it
  INSERT INTO public.drink_nights AS n (user_id, night, first_half_hr)
  SELECT p_user, h.metric_date, public.sleep_first_half_hr(p_user, h.metric_date)
    FROM public.health_metrics h
   WHERE h.user_id = p_user AND h.metric_date > current_date - p_days AND h.metric_date <= current_date AND h.night_data = 'complete'
  ON CONFLICT (user_id, night) DO UPDATE SET first_half_hr = EXCLUDED.first_half_hr, updated_at = now();

  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY h.resting_hr),
         percentile_cont(0.5) WITHIN GROUP (ORDER BY d.first_half_hr) INTO v_med, v_fmed
    FROM public.health_metrics h
    LEFT JOIN public.drink_nights d ON d.user_id = h.user_id AND d.night = h.metric_date
   WHERE h.user_id = p_user AND h.metric_date >= current_date - 35 AND h.night_data = 'complete' AND h.resting_hr > 0
     AND coalesce(d.label, 'sober') = 'sober';

  FOR r IN
    SELECT h.metric_date night, h.resting_hr rhr, d.label, d.label_source, d.opened_at, d.peak, d.first_half_hr fh
      FROM public.health_metrics h
      LEFT JOIN public.drink_nights d ON d.user_id = h.user_id AND d.night = h.metric_date
     WHERE h.user_id = p_user AND h.metric_date > current_date - p_days AND h.metric_date <= current_date
       AND h.night_data = 'complete' AND h.resting_hr > 0
  LOOP
    v_delta := r.rhr - v_med;
    v_fd := r.fh - v_fmed;
    v_tap := public.drinking_tapped_night(p_user, r.night);
    v_open := r.opened_at IS NOT NULL OR coalesce(r.peak, 0) >= v_auto;
    SELECT lower(t.corrected_state) INTO v_said FROM public.state_truth_log t
     WHERE t.user_id = p_user AND t.detector = 'drunk' AND public.night_of(t.ts) = r.night AND t.corrected_state IS NOT NULL
     ORDER BY t.ts DESC LIMIT 1;
    -- still raised on the next one or two nights, with no drinking evening in between: illness or surgery, not alcohol
    v_ill := EXISTS (SELECT 1 FROM public.health_metrics h2
                       LEFT JOIN public.drink_nights d2 ON d2.user_id = h2.user_id AND d2.night = h2.metric_date
                      WHERE h2.user_id = p_user AND h2.metric_date IN (r.night + 1, r.night + 2)
                        AND h2.resting_hr - v_med >= 2.5 AND coalesce(d2.peak, 0) < v_auto
                        AND NOT public.drinking_tapped_night(p_user, h2.metric_date));
    v_label := CASE
      WHEN v_tap THEN 'drinking'
      WHEN v_said = 'sober' THEN 'sober'
      WHEN v_said IS NOT NULL THEN 'drinking'
      WHEN v_fd IS NULL THEN CASE                                          -- no first half (data gap): resting HR
             WHEN v_open AND v_delta >= 2.5 THEN 'drinking'
             WHEN NOT v_open AND v_delta >= 3.5 AND coalesce(r.peak, 0) >= 30 THEN 'drinking'
             WHEN v_open OR v_delta >= 3.5 THEN 'uncertain'
             ELSE 'sober' END
      WHEN v_open AND v_fd >= 2.5 OR NOT v_open AND v_fd >= 4 AND coalesce(r.peak, 0) >= 30
        THEN CASE WHEN v_ill THEN 'uncertain' ELSE 'drinking' END
      WHEN NOT v_open AND v_fd >= 4 THEN 'uncertain'
      ELSE 'sober' END;
    v_src := CASE WHEN v_tap THEN 'tap' WHEN v_said IS NOT NULL THEN 'correction' ELSE 'overnight' END;
    INSERT INTO public.drink_nights AS n (user_id, night, label, label_source, rhr, rhr_delta, first_half_delta)
    VALUES (p_user, r.night, v_label, v_src, r.rhr, v_delta, v_fd)
    ON CONFLICT (user_id, night) DO UPDATE SET rhr = EXCLUDED.rhr, rhr_delta = EXCLUDED.rhr_delta,
      first_half_delta = EXCLUDED.first_half_delta, updated_at = now(),
      label = CASE WHEN n.label_source IN ('fabi', 'breath') THEN n.label ELSE EXCLUDED.label END,
      label_source = CASE WHEN n.label_source IN ('fabi', 'breath') THEN n.label_source ELSE EXCLUDED.label_source END;
    v_n := v_n + 1;
  END LOOP;
  RETURN jsonb_build_object('nights', v_n, 'sober_rhr_median', v_med, 'sober_first_half_median', v_fmed);
END $function$;

-- Restore drunk_daily
CREATE OR REPLACE FUNCTION public.drunk_daily(p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_before jsonb; v_confirm jsonb; v_flipped int := 0; r record;
BEGIN
  SELECT coalesce(jsonb_object_agg(d::date::text, public.drinking_flagged_night(p_user, d::date)), '{}') INTO v_before
    FROM generate_series(current_date - 2, current_date, interval '1 day') d;
  -- an evening the phone missed gets its peak once the strap history lands, so the morning judges it like any other
  FOR r IN SELECT d::date night FROM generate_series(current_date - 1, current_date, interval '1 day') d LOOP
    BEGIN
      PERFORM public.drunk_replay_peak(p_user, r.night);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'drunk_daily: replay % failed: %', r.night, SQLERRM;
    END;
  END LOOP;
  v_confirm := public.drunk_confirm_nights(p_user, 3);
  -- a night the morning changed gets re-scored under the right rules, same as a tap would
  FOR r IN SELECT d::date night FROM generate_series(current_date - 2, current_date, interval '1 day') d
            WHERE public.drinking_flagged_night(p_user, d::date) IS DISTINCT FROM (v_before->>(d::date::text))::boolean
  LOOP
    BEGIN
      PERFORM public.recompute_health_metrics(p_user, r.night);
      v_flipped := v_flipped + 1;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'drunk_daily: recompute % failed: %', r.night, SQLERRM;
    END;
  END LOOP;
  RETURN jsonb_build_object('confirm', v_confirm, 'rescored', v_flipped,
                            'baseline', public.refresh_drunk_baseline(p_user, 35),
                            'fit', public.fit_drunk_scale(p_user, true));
END $function$;

-- Restore drunk_now
CREATE OR REPLACE FUNCTION public.drunk_now(p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid, p_end timestamp with time zone DEFAULT now(), p_persist boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c jsonb;
  e0 numeric; e1 numeric; tau numeric; k numeric; hyst numeric; lookback int; stale int;
  ev_from int; ev_to int; suspect_at numeric; act_el numeric; auto_open boolean; auto_at numeric; vr_at numeric;
  ppp numeric; v_basis text; v_vr boolean := false; v_closed boolean := false; v_src text; v_latched text;
  v_night date; v_flag boolean; v_open boolean; v_gated boolean; v_reason text;
  v_base numeric[]; v_sleep tstzrange[]; v_work tstzrange[];
  v_last timestamptz; v_age numeric; v_cov numeric; v_conf numeric;
  r record; v_slot int; v_h int; v_el numeric; v_L numeric; v_dt numeric; v_pt timestamptz;
  v_A numeric := 0; v_stage int := 0; v_raw int; v_asleep boolean := false; v_active boolean := false;
  v_slept boolean := false; show_at numeric; v_status text; v_word text;
  v_peak numeric := 0; v_peak_at timestamptz; v_first20 timestamptz; v_A30 numeric;
  v_bts timestamptz[]; v_bpm numeric[]; v_bk text[]; v_cap numeric; v_anc_kind text; sn_w0 numeric;
  v_used int := 0; v_capped int := 0; v_waiting int := 0; v_mouth int := 0; v_bi int := 1; v_bn int := 0; v_hit boolean;
  v_anc_at timestamptz; v_anc_pm numeric; v_anc_pts numeric; v_anc_L numeric; v_anc_live boolean := false; v_anc_h numeric;
  v_Ahr numeric := 0; v_Ahr_prev numeric := 0; v_sn numeric := 1; v_spa numeric := 0; v_saa numeric := 0; v_Lraw numeric := 0; v_half numeric; anc_wait int; anc_hold numeric;
  v_last_bkt timestamptz; v_last_med numeric; v_last_floor numeric; v_last_base numeric; v_last_el numeric;
  v_labels text[] := ARRAY['sober','buzzed','tipsy','drunk','wasted'];
  v_note text := 'Estimate from your heart rate against your own sober evenings. Not a blood alcohol test. Never use it to decide whether you can drive.';
  v_out jsonb;
BEGIN
  SELECT cfg->'drunk'->'hr_floor' INTO c FROM public.biostate_config WHERE user_id = p_user;
  c := coalesce(c, '{}'::jsonb);
  e0 := coalesce((c->>'e0')::numeric, 8);          e1 := coalesce((c->>'e1')::numeric, 30);
  tau := coalesce((c->>'tau_min')::numeric, 45);   k := coalesce((c->>'elim_per_h')::numeric, 12);
  hyst := coalesce((c->>'hysteresis')::numeric, 4);
  lookback := coalesce((c->>'lookback_h')::int, 10); stale := coalesce((c->>'stale_min')::int, 15);
  ev_from := coalesce((c->>'evidence_from_h')::int, 16); ev_to := coalesce((c->>'evidence_to_h')::int, 8);
  show_at := coalesce((c->>'show_at')::numeric, 20);
  suspect_at := coalesce((c->>'suspect_at')::numeric, 40); act_el := coalesce((c->>'active_el')::numeric, 45);
  auto_open := coalesce((c->>'auto_open')::boolean, false); auto_at := coalesce((c->>'auto_open_at')::numeric, 60);
  vr_at := coalesce((c->>'vr_open_at')::numeric, 30);
  -- 12 points/h falling = 0.15 promille/h elimination until breath readings replace it
  ppp := coalesce((c->>'promille_per_point')::numeric, 0.0125);
  anc_wait := coalesce((c->>'breath_min_wait')::int, 15); anc_hold := coalesce((c->>'breath_hold_h')::numeric, 6);
  sn_w0 := coalesce((c->>'night_scale_prior_w')::numeric, 400);   -- one pseudo-reading at intensity 20 saying "scale 1"
  v_basis := CASE WHEN c ? 'promille_per_point' THEN 'breath' ELSE 'prior' END;

  -- the tap belongs to the night it was made for (v207), not to today's calendar date
  v_night := public.night_of(p_end);
  v_flag := public.drinking_tapped_night(p_user, v_night);
  -- his word beats the detector both ways: a 'not drinking' tap or a 'sober' correction keeps the automatic gate shut
  v_closed := NOT v_flag AND (
    coalesce((SELECT NOT a.manual_drinking FROM public.alcohol_flags a
               WHERE a.user_id = p_user AND public.night_of(a.created_at) = v_night
               ORDER BY a.created_at DESC LIMIT 1), false)
    OR EXISTS (SELECT 1 FROM public.state_truth_log t
                WHERE t.user_id = p_user AND t.detector = 'drunk' AND lower(coalesce(t.corrected_state, '')) = 'sober'
                  AND t.ts <= p_end AND t.ts > p_end - interval '3 hours'));
  SELECT n.opened_by INTO v_latched FROM public.drink_nights n
   WHERE n.user_id = p_user AND n.night = v_night AND n.opened_at <= p_end;
  SELECT coalesce(v.vr_live_until > p_end, false) INTO v_vr FROM public.vrc_settings v WHERE v.user_id = p_user;
  v_vr := coalesce(v_vr, false);

  SELECT array_agg(floor_bpm ORDER BY slot) INTO v_base
    FROM public.drunk_floor_baseline WHERE user_id = p_user;
  IF coalesce(array_length(v_base, 1), 0) < 48 THEN
    RETURN jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v244', 'ts', p_end,
      'gated', NOT v_flag, 'alcohol_mode', v_flag, 'stage', NULL, 'label', 'unknown', 'confidence', 0,
      'reason', 'no_baseline', 'note', v_note);
  END IF;

  -- asleep: last nights' scored sleep, plus tonight's live onset from the alarm session
  SELECT array_agg(tstzrange(s0, s1, '[)')) INTO v_sleep FROM (
    SELECT h.sleep_start s0, h.sleep_end s1 FROM public.health_metrics h
     WHERE h.user_id = p_user AND h.metric_date BETWEEN public.night_of(p_end - make_interval(hours => lookback)) - 1 AND v_night
       AND h.sleep_start IS NOT NULL AND h.sleep_start <= p_end
    UNION ALL
    SELECT s.sleep_onset_at,
           coalesce(s.fired_at, CASE WHEN s.status IN ('done','cancelled','fired','expired') THEN s.updated_at END, 'infinity')
      FROM public.smart_wake_sessions s
     WHERE s.user_id = p_user AND s.sleep_onset_at IS NOT NULL
       AND s.sleep_onset_at <= p_end AND s.sleep_onset_at > p_end - interval '36 hours'
  ) x WHERE s1 > s0;

  SELECT array_agg(tstzrange(w0, w1, '[)')) INTO v_work FROM (
    SELECT coalesce(w.detected_start, w.started_at) - interval '10 minutes' w0,
           coalesce(w.detected_end, w.ended_at, w.started_at + make_interval(secs => coalesce(w.duration_sec, 3600)))
             + interval '45 minutes' w1
      FROM public.workout_sessions w
     WHERE w.user_id = p_user AND w.started_at <= p_end AND w.started_at > p_end - make_interval(hours => lookback + 6)
  ) x WHERE w1 > w0;
  v_sleep := coalesce(v_sleep, '{}'); v_work := coalesce(v_work, '{}');

  -- v244: every blow counts by its kind (breath_reading_kinds): anchor sets the meter, ceiling can only pull it down
  -- (under 10 min after a sip or wait unknown, until a second blow confirms it), mouth is ignored.
  SELECT array_agg(x.ts ORDER BY x.ts), array_agg(x.promille ORDER BY x.ts), array_agg(x.kind ORDER BY x.ts) INTO v_bts, v_bpm, v_bk
    FROM public.breath_reading_kinds(p_user, p_end - make_interval(hours => lookback), p_end, anc_wait) x;
  v_bn := coalesce(array_length(v_bts, 1), 0);

  -- forward pass over the last lookback hours; same input gives the same answer (replayable)
  FOR r IN SELECT * FROM public.drunk_hr_floor(p_user, p_end - make_interval(hours => lookback), p_end) ORDER BY bkt LOOP
    v_slot := (extract(hour from r.bkt AT TIME ZONE 'Europe/Berlin') * 2
               + (extract(minute from r.bkt AT TIME ZONE 'Europe/Berlin') >= 30)::int)::int;
    v_h := extract(hour from r.bkt AT TIME ZONE 'Europe/Berlin')::int;
    v_el := r.floor_bpm - v_base[v_slot + 1];
    v_asleep := (r.bkt <@ ANY(v_sleep)) AND v_el < e0;
    v_active := v_el > act_el OR (r.bkt <@ ANY(v_work));
    v_dt := CASE WHEN v_pt IS NULL THEN 5 ELSE extract(epoch from r.bkt - v_pt) / 60 END;
    v_pt := r.bkt;
    v_L := CASE WHEN (v_h >= ev_from OR v_h < ev_to) AND NOT v_asleep
                THEN greatest(0, least(1, (v_el - e0) / (e1 - e0))) * 100 ELSE 0 END;
    v_Lraw := v_L;
    -- heart-rate-only track: the fit and the morning comparison need the meter that never saw a reading
    v_Ahr_prev := v_Ahr;
    IF NOT v_active THEN
      IF v_L > v_Ahr THEN v_Ahr := v_Ahr + (v_L - v_Ahr) * (1 - exp(-least(v_dt, 60) / tau));
      ELSE v_Ahr := greatest(v_L, v_Ahr - k * v_dt / 60); END IF;
    END IF;
    v_hit := false;
    WHILE v_bi <= v_bn AND v_bts[v_bi] <= r.bkt LOOP
      v_cap := CASE WHEN v_hit THEN v_anc_pts ELSE v_A END;
      IF v_bk[v_bi] = 'mouth' THEN
        IF public.night_of(v_bts[v_bi]) = v_night THEN v_mouth := v_mouth + 1; END IF;
      ELSIF v_bk[v_bi] = 'anchor' OR v_bpm[v_bi] / ppp < v_cap THEN
        v_anc_at := v_bts[v_bi]; v_anc_pm := v_bpm[v_bi]; v_anc_pts := v_bpm[v_bi] / ppp; v_anc_L := v_Lraw; v_anc_kind := v_bk[v_bi];
        -- v242/v244: tonight's readings re-fit tonight's heart-rate scale, shrunk toward 1 by one pseudo-reading so no single blow takes over
        IF v_bpm[v_bi] > 0 AND v_Ahr >= 8 AND public.night_of(v_bts[v_bi]) = v_night THEN
          v_spa := v_spa + v_bpm[v_bi] * v_Ahr; v_saa := v_saa + v_Ahr * v_Ahr;
          v_sn := greatest(0.5, least(2, (v_spa + sn_w0 * ppp) / (v_saa + sn_w0) / ppp));
        END IF;
        IF public.night_of(v_bts[v_bi]) = v_night THEN
          IF v_bk[v_bi] = 'anchor' THEN v_used := v_used + 1; ELSE v_capped := v_capped + 1; END IF;
        END IF;
        v_hit := true;
      ELSIF public.night_of(v_bts[v_bi]) = v_night THEN v_waiting := v_waiting + 1;
      END IF;
      v_bi := v_bi + 1;
    END LOOP;
    IF v_hit THEN
      v_A := v_anc_pts;
    ELSIF NOT v_active THEN
      IF v_anc_at IS NOT NULL AND r.bkt - v_anc_at < make_interval(hours => anc_hold::int) THEN
        -- v243: what he blew leaves at the elimination rate; new drinking is the smoothed heart-only track's rise,
        -- scaled to tonight's breath. (v241-v242 measured the rise against one noisy minute, so a low early reading flattened the night.)
        IF v_Ahr > v_Ahr_prev THEN v_A := v_A + (v_Ahr - v_Ahr_prev) * v_sn;
        ELSE v_A := greatest(0, v_A - k * v_dt / 60); END IF;
      ELSIF v_L > v_A THEN v_A := v_A + (v_L - v_A) * (1 - exp(-least(v_dt, 60) / tau));
      ELSE v_A := greatest(v_L, v_A - k * v_dt / 60); END IF;
    END IF;
    v_raw := least(4, floor(v_A / 20))::int;
    IF NOT v_asleep THEN                                  -- stage frozen while asleep: no change, no push
      IF v_raw > v_stage THEN v_stage := v_raw;
      ELSIF v_A < 20 * v_stage - hyst THEN v_stage := least(4, floor((v_A + hyst) / 20))::int; END IF;
    END IF;
    IF public.night_of(r.bkt) = v_night THEN
      -- only sleep that began this night (21:00-08:00) ends it; a lie-in past 08:00 belongs to the night before
      IF v_asleep AND (v_h >= 21 OR v_h < ev_to) THEN v_slept := true; END IF;
      IF v_A > v_peak THEN v_peak := v_A; v_peak_at := r.bkt; END IF;
      IF v_first20 IS NULL AND v_A >= 20 THEN v_first20 := r.bkt; END IF;
    END IF;
    IF r.bkt <= p_end - interval '30 minutes' THEN v_A30 := v_A; END IF;
    v_last_bkt := r.bkt; v_last_med := r.med; v_last_floor := r.floor_bpm;
    v_last_base := v_base[v_slot + 1]; v_last_el := v_el;
  END LOOP;

  -- a reading newer than the last heart-rate minute still counts now: the page shows it the moment he logs it
  v_hit := false;
  WHILE v_bi <= v_bn LOOP
      v_cap := CASE WHEN v_hit THEN v_anc_pts ELSE v_A END;
      IF v_bk[v_bi] = 'mouth' THEN
        IF public.night_of(v_bts[v_bi]) = v_night THEN v_mouth := v_mouth + 1; END IF;
      ELSIF v_bk[v_bi] = 'anchor' OR v_bpm[v_bi] / ppp < v_cap THEN
        v_anc_at := v_bts[v_bi]; v_anc_pm := v_bpm[v_bi]; v_anc_pts := v_bpm[v_bi] / ppp; v_anc_L := v_Lraw; v_anc_kind := v_bk[v_bi];
        -- v242/v244: tonight's readings re-fit tonight's heart-rate scale, shrunk toward 1 by one pseudo-reading so no single blow takes over
        IF v_bpm[v_bi] > 0 AND v_Ahr >= 8 AND public.night_of(v_bts[v_bi]) = v_night THEN
          v_spa := v_spa + v_bpm[v_bi] * v_Ahr; v_saa := v_saa + v_Ahr * v_Ahr;
          v_sn := greatest(0.5, least(2, (v_spa + sn_w0 * ppp) / (v_saa + sn_w0) / ppp));
        END IF;
        IF public.night_of(v_bts[v_bi]) = v_night THEN
          IF v_bk[v_bi] = 'anchor' THEN v_used := v_used + 1; ELSE v_capped := v_capped + 1; END IF;
        END IF;
        v_hit := true;
      ELSIF public.night_of(v_bts[v_bi]) = v_night THEN v_waiting := v_waiting + 1;
      END IF;
      v_bi := v_bi + 1;
  END LOOP;
  IF v_hit THEN
    v_A := v_anc_pts;
    v_raw := least(4, floor(v_A / 20))::int;
    IF v_raw > v_stage THEN v_stage := v_raw;
    ELSIF v_A < 20 * v_stage - hyst THEN v_stage := least(4, floor((v_A + hyst) / 20))::int; END IF;
    IF v_A > v_peak THEN v_peak := v_A; v_peak_at := v_anc_at; END IF;
  END IF;
  v_anc_live := v_anc_at IS NOT NULL AND p_end - v_anc_at < make_interval(hours => anc_hold::int);
  v_anc_h := CASE WHEN v_anc_live THEN extract(epoch from p_end - v_anc_at) / 3600 END;

  SELECT max(recorded_at),
         count(DISTINCT date_trunc('minute', recorded_at)) FILTER (WHERE recorded_at > p_end - interval '30 minutes')
    INTO v_last, v_cov
    FROM public.realtime_health
   WHERE user_id = p_user AND recorded_at <= p_end AND recorded_at > p_end - interval '3 hours'
     AND heart_rate BETWEEN 30 AND 220;
  v_age := round((extract(epoch from p_end - v_last) / 60)::numeric, 1);
  v_cov := least(1, coalesce(v_cov, 0) / 30.0);

  -- a peak no sober evening reached. vr_open_at can set a lower bar in VR, but holds at the same 60 until sober VR
  -- evenings are measured (v238). Nothing here writes alcohol_flags; drink_nights.opened_at makes the night count (v237).
  v_src := CASE WHEN v_flag THEN 'tap'
                WHEN v_closed OR NOT auto_open THEN NULL
                WHEN v_latched IS NOT NULL THEN v_latched
                WHEN v_peak >= auto_at THEN 'heart_rate'
                WHEN v_vr AND v_A >= vr_at AND NOT v_slept THEN 'vr' END;
  v_open := v_src IS NOT NULL;
  v_asleep := v_asleep AND v_last_bkt > p_end - interval '15 minutes';
  -- gated = the phone stays silent: not tapped, asleep, or awake again after tonight's sleep (no wake-up ping).
  -- An automatic detection never pushes; only the app card and the avatar show it.
  v_gated := NOT v_flag OR v_asleep OR v_slept;
  v_reason := CASE WHEN v_last IS NULL OR v_age > stale THEN 'no_live_signal'
                   WHEN v_asleep THEN 'asleep'
                   WHEN v_slept THEN 'after_sleep'
                   WHEN v_flag THEN 'drinking_tonight'
                   WHEN v_open THEN 'auto_opened'
                   ELSE 'not_flagged' END;
  -- v240: what the screens say is separate from what acts. Heart rate cannot prove sober, so no branch here says it.
  -- A tapped night keeps the ladder word: the notifier's training label reads it there and nowhere else.
  v_status := CASE WHEN v_open THEN 'drinking'
                   WHEN v_closed OR v_asleep OR v_slept THEN 'none'
                   WHEN v_A >= suspect_at THEN 'likely'
                   WHEN v_A >= show_at THEN 'unsure'
                   ELSE 'none' END;
  v_word := CASE v_status WHEN 'drinking' THEN CASE WHEN v_stage = 0 AND NOT v_flag THEN 'no rise yet' ELSE v_labels[v_stage + 1] END
                          WHEN 'likely' THEN 'probably drinking'
                          WHEN 'unsure' THEN 'can''t tell yet'
                          ELSE 'no drinking seen' END;
  -- a fresh breath reading that itself read sober can say sober; heart rate never can, and neither can an older reading worn down by elimination (v244)
  IF v_anc_live AND v_anc_h < 1.5 AND v_anc_pm < 0.05 AND v_A * ppp < 0.05 THEN
    v_word := 'sober';
    IF NOT v_open THEN v_status := 'none'; END IF;
  END IF;
  v_conf := round((v_cov * CASE WHEN v_anc_live THEN greatest(0.6, 0.95 - 0.1 * v_anc_h) WHEN v_flag THEN 0.75 WHEN v_open THEN 0.6 WHEN v_status = 'likely' THEN 0.5
                                WHEN v_status = 'unsure' THEN 0.3 ELSE 0.45 END)::numeric, 2);

  -- ACE Q tolerance 0.05 at the reading, wider with every hour since and with any rise heart rate added on top
  v_half := CASE WHEN v_anc_live THEN least(25 * ppp, 0.05 + 0.05 * v_anc_h
              + 0.5 * greatest(0, v_A - greatest(0, v_anc_pts - k * v_anc_h)) * ppp) END;
  IF v_anc_live THEN
    v_note := CASE WHEN v_anc_kind = 'ceiling' THEN 'Capped by your breath reading at ' ELSE 'Anchored to your breath reading at ' END
              || to_char(v_anc_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')
              || CASE WHEN v_anc_kind = 'ceiling' THEN ' (soon after a sip, a second blow confirms it)' ELSE '' END
              || ', then moved by your heart rate. Not a blood alcohol test. Never use it to decide whether you can drive.';
  END IF;

  IF v_reason = 'no_live_signal' THEN
    -- a backlog that has not landed yet is never scored as now
    v_out := jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v244', 'ts', p_end,
      'gated', v_gated, 'alcohol_mode', v_flag, 'stage', NULL, 'label', 'unknown', 'status', 'unknown', 'confidence', 0,
      'detected', v_open, 'source', v_src, 'vr', v_vr,
      'reason', v_reason, 'data_age_min', v_age, 'as_of', v_last,
      'last_intensity', round(v_A), 'peak_tonight', round(v_peak), 'note', v_note);
  ELSE
    v_out := jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v244', 'ts', p_end,
      'gated', v_gated, 'alcohol_mode', v_flag, 'reason', v_reason,
      'detected', v_open, 'source', v_src, 'vr', v_vr,
      'promille', round(v_A * ppp, 2), 'promille_basis', CASE WHEN v_anc_live THEN 'breath_anchor' ELSE v_basis END,
      'promille_range', CASE WHEN v_anc_live THEN jsonb_build_array(round(greatest(0, v_A * ppp - v_half), 2), round(v_A * ppp + v_half, 2))
                             ELSE jsonb_build_array(round(greatest(0, v_A - 25) * ppp, 2), round(least(100, v_A + 25) * ppp, 2)) END,
      'breath', CASE WHEN v_anc_live THEN jsonb_build_object('at', v_anc_at, 'promille', v_anc_pm, 'minutes_ago', round(v_anc_h * 60), 'kind', v_anc_kind) END,
      'hr_intensity', round(v_Ahr), 'night_scale', round(v_sn, 2), 'night_readings', jsonb_build_object('counted', v_used, 'capped', v_capped, 'not_yet', v_waiting, 'mouth', v_mouth), 'hr_promille', round(v_Ahr * ppp, 2),
      'stage', v_stage, 'label', v_word, 'status', v_status, 'intensity', least(100, round(v_A)),
      'raw_stage', v_raw, 'raw_label', v_labels[coalesce(v_raw, 0) + 1],
      'range', jsonb_build_array(least(100, greatest(0, round(v_A) - 25)), least(100, round(v_A) + 25)),
      'trend', CASE WHEN v_A30 IS NULL THEN NULL WHEN v_A - v_A30 > 5 THEN 'rising'
                    WHEN v_A30 - v_A > 5 THEN 'falling' ELSE 'steady' END,
      'peak_tonight', round(v_peak), 'peak_at', v_peak_at, 'first_buzzed_at', v_first20,
      'clear_by_if_you_stop', CASE WHEN v_A > 5 THEN p_end + make_interval(secs => ((v_A - 5) / k * 3600)::double precision) END,
      'suspected', v_A >= suspect_at,
      'asleep', v_asleep, 'slept_tonight', v_slept,
      'confidence', v_conf,
      'hr', round(v_last_med, 1), 'floor_hr', round(v_last_floor, 1),
      'baseline_hr', round(v_last_base, 1), 'hr_rise', round(v_last_el, 1), 'elevation_bpm', round(v_last_el, 1),
      'quality', jsonb_build_object('score', v_cov, 'coverage_frac', v_cov),
      'data_age_min', v_age, 'as_of', v_last,
      'note', v_note);
  END IF;

  IF p_persist THEN
    INSERT INTO public.biostate_state(user_id, detector, updated_at, committed_stage, committed_value, committed_at,
                                      raw_stage, raw_since, confidence, experimental, payload)
    VALUES (p_user, 'drunk', now(), (v_out->>'stage')::int, round(v_A, 1), p_end,
            (v_out->>'raw_stage')::int, v_first20, v_conf, true, v_out)
    ON CONFLICT (user_id, detector) DO UPDATE SET updated_at = now(), committed_stage = EXCLUDED.committed_stage,
      committed_value = EXCLUDED.committed_value, committed_at = EXCLUDED.committed_at, raw_stage = EXCLUDED.raw_stage,
      raw_since = EXCLUDED.raw_since, confidence = EXCLUDED.confidence, payload = EXCLUDED.payload;
  END IF;
  RETURN v_out;
END $function$;

-- Restore health_signal_baseline
CREATE OR REPLACE FUNCTION public.health_signal_baseline(p_user_id uuid, p_signal text, p_date date, p_win integer, p_embargo integer DEFAULT 0)
 RETURNS TABLE(med numeric, rsd numeric, n integer)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE m numeric; mad numeric; cnt int;
BEGIN
  EXECUTE format($q$
    SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v), count(*)
    FROM (SELECT %I AS v FROM health_metrics
          WHERE user_id=$1 AND metric_date < $2 - $4 AND metric_date >= $2 - $3 AND %I > 0
            AND COALESCE(excluded,false)=false AND sleep_complete IS NOT FALSE) t
  $q$, p_signal, p_signal)
  INTO m, cnt USING p_user_id, p_date, p_win, p_embargo;

  IF m IS NULL THEN RETURN; END IF;

  EXECUTE format($q$
    SELECT 1.4826 * percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(%I - $5))
    FROM health_metrics
    WHERE user_id=$1 AND metric_date < $2 - $4 AND metric_date >= $2 - $3 AND %I > 0
      AND COALESCE(excluded,false)=false AND sleep_complete IS NOT FALSE
  $q$, p_signal, p_signal)
  INTO mad USING p_user_id, p_date, p_win, p_embargo, m;

  med := m; rsd := NULLIF(mad,0); n := cnt; RETURN NEXT;
END;$function$;

-- Restore illness_cusum_ensemble
CREATE OR REPLACE FUNCTION public.illness_cusum_ensemble(p_user_id uuid, p_date date)
 RETURNS TABLE(tier text, score numeric, signals jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  k numeric := 0.8; h numeric := 5.0;
  min_n constant int := 10;
  gap_reset constant int := 3;
  skin_max_rsd constant numeric := 0.5;
  d date; row_hm record; bl record; z numeric;
  s_rhr numeric:=0; s_rmssd numeric:=0; s_resp numeric:=0; s_pnn numeric:=0; s_skin numeric:=0;
  p_rhr int:=0; p_rmssd int:=0; p_skin int:=0;
  a_rhr boolean:=false; a_rmssd boolean:=false; a_resp boolean:=false; a_pnn boolean:=false; a_skin boolean:=false;
  skin_mand boolean:=false; is_alc boolean; gap int:=0; last_present boolean:=false;
  mand_alarms int; mand_persist int; bonus_alarms int; n_eps int;
  v_tier text; v_score numeric; v_sig jsonb; v_note text;
BEGIN
  FOR d IN SELECT generate_series(p_date - 15, p_date, '1 day')::date LOOP
    SELECT resting_hr, hrv_avg, respiratory_rate, pnn50_avg, skin_temp, COALESCE(alcohol_impact,0) AS alc
      INTO row_hm FROM health_metrics
     WHERE user_id=p_user_id AND metric_date=d AND COALESCE(excluded,false)=false
       AND sleep_complete IS NOT FALSE;

    last_present := FOUND AND (COALESCE(row_hm.resting_hr,0) > 0 OR COALESCE(row_hm.hrv_avg,0) > 0);
    IF NOT last_present THEN
      gap := gap + 1;
      IF gap >= gap_reset THEN
        s_rhr:=0; s_rmssd:=0; s_resp:=0; s_pnn:=0; s_skin:=0; p_rhr:=0; p_rmssd:=0; p_skin:=0;
      END IF;
      CONTINUE;
    END IF;
    gap := 0;

    a_rhr:=false; a_rmssd:=false; a_resp:=false; a_pnn:=false; a_skin:=false;
    is_alc := row_hm.alc >= 1;
    IF NOT is_alc THEN
      BEGIN is_alc := detect_overnight_alcohol(p_user_id, d, 'Europe/Berlin');
      EXCEPTION WHEN OTHERS THEN is_alc := false; END;
    END IF;

    SELECT * INTO bl FROM health_signal_baseline(p_user_id,'resting_hr',d,28,0);
    IF bl.rsd IS NOT NULL AND bl.n >= min_n AND row_hm.resting_hr > 0 THEN
      z := CASE WHEN is_alc THEN 0 ELSE (row_hm.resting_hr - bl.med)/GREATEST(bl.rsd, 1.5) END;
      s_rhr := GREATEST(0, s_rhr + z - k); a_rhr := s_rhr > h;
    END IF;

    SELECT * INTO bl FROM health_signal_baseline(p_user_id,'hrv_avg',d,28,0);
    IF bl.rsd IS NOT NULL AND bl.n >= min_n AND row_hm.hrv_avg > 0 THEN
      z := CASE WHEN is_alc THEN 0 ELSE (bl.med - row_hm.hrv_avg)/GREATEST(bl.rsd, 3.0) END;
      s_rmssd := GREATEST(0, s_rmssd + z - k); a_rmssd := s_rmssd > h;
    END IF;

    SELECT * INTO bl FROM health_signal_baseline(p_user_id,'skin_temp',d,28,0);
    skin_mand := bl.rsd IS NOT NULL AND bl.n >= min_n AND bl.rsd <= skin_max_rsd;
    IF bl.rsd IS NOT NULL AND bl.n >= min_n AND row_hm.skin_temp > 0 THEN
      z := CASE WHEN is_alc THEN 0 ELSE (row_hm.skin_temp - bl.med)/GREATEST(bl.rsd, 0.15) END;
      s_skin := GREATEST(0, s_skin + z - k); a_skin := s_skin > h;
    END IF;

    SELECT * INTO bl FROM health_signal_baseline(p_user_id,'respiratory_rate',d,74,14);
    IF bl.rsd IS NOT NULL AND bl.n >= min_n AND row_hm.respiratory_rate BETWEEN 10 AND 24 THEN
      z := CASE WHEN is_alc THEN 0 ELSE (row_hm.respiratory_rate - bl.med)/GREATEST(bl.rsd, 0.8) END;
      s_resp := GREATEST(0, s_resp + z - k); a_resp := s_resp > h;
    END IF;

    SELECT * INTO bl FROM health_signal_baseline(p_user_id,'pnn50_avg',d,28,0);
    IF bl.rsd IS NOT NULL AND bl.n >= min_n AND row_hm.pnn50_avg > 0 THEN
      z := CASE WHEN is_alc THEN 0 ELSE (bl.med - row_hm.pnn50_avg)/GREATEST(bl.rsd, 2.0) END;
      s_pnn := GREATEST(0, s_pnn + z - k); a_pnn := s_pnn > h;
    END IF;

    p_rhr   := CASE WHEN a_rhr   THEN p_rhr+1   ELSE 0 END;
    p_rmssd := CASE WHEN a_rmssd THEN p_rmssd+1 ELSE 0 END;
    p_skin  := CASE WHEN a_skin  THEN p_skin+1  ELSE 0 END;
  END LOOP;

  SELECT count(*) INTO n_eps FROM illness_ground_truth_labels WHERE user_id=p_user_id;

  IF NOT last_present THEN
    v_tier := NULL; v_score := NULL;
    v_sig := jsonb_build_object('no_data', true, 'tuning', 'v3: no complete night with RHR/HRV');
    v_note := 'No usable night: nothing to score.';
  ELSE
    mand_alarms  := a_rhr::int + a_rmssd::int + CASE WHEN skin_mand THEN a_skin::int ELSE 0 END;
    bonus_alarms := a_pnn::int + a_resp::int + CASE WHEN skin_mand THEN 0 ELSE a_skin::int END;
    mand_persist := GREATEST(CASE WHEN a_rhr THEN p_rhr ELSE 0 END,
                             CASE WHEN a_rmssd THEN p_rmssd ELSE 0 END,
                             CASE WHEN a_skin AND skin_mand THEN p_skin ELSE 0 END);
    v_score := round(LEAST(100, 100*(s_rhr+s_rmssd+s_skin)/(3*h*2)), 1);
    IF mand_alarms >= 2 AND mand_persist >= 3 THEN v_tier := 'red';
    ELSIF mand_alarms >= 1 OR mand_alarms + bonus_alarms >= 2 THEN v_tier := 'yellow';
    ELSE v_tier := 'green'; END IF;
    v_sig := jsonb_build_object(
      'cusum', jsonb_build_object('rhr',round(s_rhr,2),'rmssd',round(s_rmssd,2),'skin_temp',round(s_skin,2),
                                  'resp',round(s_resp,2),'pnn50',round(s_pnn,2)),
      'alarms', jsonb_build_object('rhr',a_rhr,'rmssd',a_rmssd,'skin_temp',a_skin,'resp',a_resp,'pnn50',a_pnn),
      'skin_temp_mandatory', skin_mand, 'alcohol_night', is_alc,
      'mandatory_alarms', mand_alarms, 'persistence', mand_persist,
      'tuning', 'v3: partial nights skipped, no-data null, gap reset 3, min_n 10, alcohol zeroed, skin mandatory only if robust SD<=0.5C, resp 10..24');
    v_note := CASE WHEN n_eps = 0 THEN 'baseline-only, no validated episodes yet'
                   ELSE format('n=%s labeled episodes, directional only', n_eps) END;
  END IF;

  UPDATE health_metrics SET illness_v2_score=v_score, illness_v2_tier=v_tier,
         illness_v2_note=v_note, illness_v2_signals=v_sig
   WHERE user_id=p_user_id AND metric_date=p_date;

  tier:=v_tier; score:=v_score; signals:=v_sig; RETURN NEXT;
END;
$function$;

-- Restore illness_risk_now
CREATE OR REPLACE FUNCTION public.illness_risk_now(p_user_id uuid, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE d date; rhrmed numeric; rhrmad numeric; hrvmed numeric; hrvmad numeric;
  cur_rhr numeric; cur_hrv numeric; cur_alc numeric; prev_rhr numeric; prev_hrv numeric; prev_alc numeric; prev_date date;
  rhr_unreliable boolean; hrv_unreliable boolean;
  cur_rd numeric; cur_hd numeric; prev_rd numeric; prev_hd numeric;
  cur_comb numeric; prev_comb numeric; padj boolean; sustained boolean; spike boolean; escalate boolean;
  risk numeric; level text; note text; was_alc boolean; prev_was_alc boolean;
  v2_tier text; v2_alarms text;
  -- calibrated 2026-07-10 (finding #5/#23/#26): floor MAD so integer RHR jitter is not multi-sigma,
  -- require BOTH RHR and HRV elevated (min of the two, not the mean), risk banded to match level.
  c_watch constant numeric := 1.75;   -- both signals >=1.75 MAD-units off => "watch"
  c_spike constant numeric := 2.5;    -- one very sharp night => escalate to "elevated"
  c_sust  constant numeric := 1.75;   -- two adjacent nights both >=c_sust => "elevated"
BEGIN
  IF p_date IS NULL THEN SELECT max(metric_date) INTO d FROM health_metrics WHERE user_id=p_user_id AND sleep_hours>0; ELSE d := p_date; END IF;
  SELECT median,mad INTO rhrmed,rhrmad FROM personal_baselines WHERE user_id=p_user_id AND metric='resting_hr' AND window_days=30;
  SELECT median,mad INTO hrvmed,hrvmad FROM personal_baselines WHERE user_id=p_user_id AND metric='hrv_avg' AND window_days=30;
  rhrmad:=GREATEST(COALESCE(rhrmad,3),3); hrvmad:=GREATEST(COALESCE(hrvmad,4),4);
  rhrmed:=COALESCE(rhrmed,50); hrvmed:=COALESCE(hrvmed,50.65);

  SELECT resting_hr,hrv_avg,COALESCE(alcohol_impact,0) INTO cur_rhr,cur_hrv,cur_alc FROM health_metrics WHERE user_id=p_user_id AND metric_date=d;
  SELECT resting_hr,hrv_avg,COALESCE(alcohol_impact,0),metric_date INTO prev_rhr,prev_hrv,prev_alc,prev_date
    FROM health_metrics WHERE user_id=p_user_id AND metric_date<d AND sleep_hours>0 ORDER BY metric_date DESC LIMIT 1;

  IF cur_rhr IS NULL OR cur_hrv IS NULL THEN RETURN jsonb_build_object('risk',0,'level','no_data','note','No night to score.'); END IF;

  -- #26: implausible resting readings are data errors, not illness. Zero their contribution.
  rhr_unreliable := (cur_rhr < 30 OR cur_rhr > 85);
  hrv_unreliable := (cur_hrv <= 0 OR cur_hrv > 200);
  IF rhr_unreliable AND hrv_unreliable THEN
    RETURN jsonb_build_object('date',d,'risk',0,'level','no_data','note','Readings out of range tonight — no clean resting signal to score.','rhr',cur_rhr,'hrv',cur_hrv,'sustained',false,'was_alcohol',false);
  END IF;

  was_alc:=(cur_alc>=1);
  IF NOT was_alc THEN BEGIN was_alc:=detect_overnight_alcohol(p_user_id,d,'Europe/Berlin'); EXCEPTION WHEN OTHERS THEN was_alc:=false; END; END IF;
  prev_was_alc:=(prev_alc>=1);

  -- deviations (0 if the signal is unreliable so a garbage reading can neither alarm nor corroborate)
  cur_rd := CASE WHEN rhr_unreliable THEN 0 ELSE GREATEST(0,(cur_rhr-rhrmed)/rhrmad) END;
  cur_hd := CASE WHEN hrv_unreliable THEN 0 ELSE GREATEST(0,(hrvmed-cur_hrv)/hrvmad) END;
  cur_comb := LEAST(cur_rd, cur_hd);          -- BOTH must be elevated (min), not the mean
  IF was_alc THEN cur_comb:=0; END IF;

  IF prev_rhr IS NOT NULL AND prev_hrv IS NOT NULL AND NOT (prev_rhr<30 OR prev_rhr>85) AND NOT (prev_hrv<=0 OR prev_hrv>200) THEN
    prev_rd := GREATEST(0,(prev_rhr-rhrmed)/rhrmad);
    prev_hd := GREATEST(0,(hrvmed-prev_hrv)/hrvmad);
    prev_comb := LEAST(prev_rd, prev_hd);
    IF prev_was_alc THEN prev_comb:=0; END IF;
  ELSE prev_comb:=0; END IF;

  -- #26: only "sustained" if the prior scored night is within 2 calendar days (no wear-gap bridging)
  padj := (prev_date IS NOT NULL AND (d - prev_date) <= 2);
  sustained := (padj AND cur_comb>=c_sust AND prev_comb>=c_sust);
  spike := (cur_comb >= c_spike);
  escalate := (sustained OR spike);

  -- #23: risk is banded to the level so the number can never contradict the label
  IF cur_comb < c_watch THEN
    level:='clear'; risk:=LEAST(24, round(cur_comb*14));
  ELSIF NOT escalate THEN
    level:='watch'; risk:=LEAST(49, GREATEST(25, round(cur_comb*18)));
  ELSE
    level:='elevated'; risk:=LEAST(100, GREATEST(50, round(cur_comb*28)));
  END IF;

  IF was_alc THEN note:='Signals up but that reads as alcohol, not illness. Skipped.';
  ELSIF rhr_unreliable OR hrv_unreliable THEN note:='Could not get a clean resting read tonight (RHR/HRV out of range) — nothing to flag from this one.';
  ELSIF level='clear' THEN note:='All clear. RHR and HRV at your normal.';
  ELSIF level='watch' THEN note:='Something is off tonight (RHR '||round(cur_rhr)||' vs '||round(rhrmed)||', HRV '||round(cur_hrv)||' vs '||round(hrvmed)||'). Could be a hard day or the start of something. Keep an eye.';
  ELSIF spike AND NOT sustained THEN note:='One sharp night — RHR up and HRV down together (RHR '||round(cur_rhr)||' vs '||round(rhrmed)||', HRV '||round(cur_hrv)||' vs '||round(hrvmed)||'). Not a trend yet; if it holds tomorrow, treat it as real.';
  ELSE note:='Two nights of elevated RHR + suppressed HRV, not a blip. Your body may be fighting something. Rest, hydrate, no booze, no hard training.'; END IF;

  -- v198: surface the multi-night CuSum drift (illness_cusum_ensemble) in the one card the app shows.
  -- A slow 3-5 night rise never trips the 1-2 night rule above, and illness_v2 is shown nowhere today.
  SELECT illness_v2_tier,
         (SELECT string_agg(key, ',') FROM jsonb_each_text(illness_v2_signals->'alarms') WHERE value = 'true')
    INTO v2_tier, v2_alarms
    FROM health_metrics WHERE user_id=p_user_id AND metric_date=d;
  IF NOT was_alc AND v2_tier = 'red' AND level <> 'elevated' THEN
    level:='elevated'; risk:=GREATEST(risk,50);
    note:='Several nights in a row off your baseline ('||COALESCE(v2_alarms,'multi-signal')||'). Treat it as real: rest, no booze, no hard training.';
  ELSIF NOT was_alc AND v2_tier = 'yellow' AND level = 'clear' THEN
    level:='watch'; risk:=GREATEST(risk,25);
    note:='Tonight looks normal, but the last few nights have been drifting ('||COALESCE(v2_alarms,'one signal')||'). Keep an eye.';
  END IF;

  RETURN jsonb_build_object('date',d,'risk',risk,'level',level,'note',note,'rhr',cur_rhr,'hrv',cur_hrv,'sustained',sustained,'was_alcohol',was_alc,'v2_tier',v2_tier);
END;$function$;

-- Restore nightly_autonomic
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
BEGIN
  SELECT sleep_start, sleep_end, hrv_avg, sleep_hours, COALESCE(sleep_complete, false)
    INTO s, e, v_hrv, v_sleep_h, v_ok
  FROM health_metrics WHERE user_id = p_user_id AND metric_date = p_date;

  IF NOT FOUND OR NOT v_ok OR s IS NULL OR e IS NULL OR e <= s THEN
    RETURN NEXT;   -- no observed night: one all-NULL row, the caller writes NULLs
    RETURN;
  END IF;

  -- Beat-to-beat metrics
  WITH beats AS (
    SELECT r.recorded_at, b.ord, b.rr::float8 AS rr
    FROM realtime_health r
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
  IF COALESCE(o_n_segments, 0) < 12 THEN       -- under 1 h of clean beats: not a night value
    o_rmssd_rr := NULL; o_sdnn := NULL; o_pnn50 := NULL; o_sd1 := NULL; o_sd2 := NULL;
  END IF;
  o_sd_ratio := CASE WHEN o_sd1 > 0 THEN round(o_sd2 / o_sd1, 2) END;

  SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY respiratory_rate)::numeric, 1)
    INTO o_resp
  FROM realtime_health
  WHERE user_id = p_user_id AND recorded_at >= s AND recorded_at < e
    AND respiratory_rate BETWEEN 6 AND 30;

  -- Nocturnal HR dip
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY hr), count(*)
    INTO v_day_hr, v_day_n
  FROM (SELECT avg(heart_rate) hr FROM realtime_health
        WHERE user_id = p_user_id AND recorded_at >= s - interval '14 hours' AND recorded_at < s - interval '1 hour'
          AND heart_rate BETWEEN 30 AND 220
        GROUP BY date_trunc('minute', recorded_at) HAVING count(*) >= 20) m;
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY hr)
    INTO v_night_hr
  FROM (SELECT avg(heart_rate) hr FROM realtime_health
        WHERE user_id = p_user_id AND recorded_at >= s AND recorded_at < e
          AND heart_rate BETWEEN 30 AND 220
        GROUP BY date_trunc('minute', recorded_at) HAVING count(*) >= 20) m;
  IF v_day_n >= 240 AND v_day_hr > 0 AND v_night_hr > 0 THEN
    o_hr_dip := round((100 * (v_day_hr - v_night_hr) / v_day_hr)::numeric, 1);
  END IF;

  SELECT round(dfa_core_median, 2) INTO o_dfa
  FROM dfa_nocturnal_nightly
  WHERE user_id = p_user_id AND night_date = p_date AND quality_flag = 'ok';

  -- Sleep debt, 7 nights ending this morning
  SELECT round(mu, 2) INTO v_base FROM personal_priors WHERE user_id = p_user_id AND param = 'optimal_sleep_hours';
  v_base := COALESCE(v_base, 8.0);
  SELECT CASE WHEN count(*) >= 3
              THEN round(sum(LEAST(2, GREATEST(0, v_base - sleep_hours))) * 7.0 / count(*), 1) END
    INTO o_debt_h
  FROM health_metrics
  WHERE user_id = p_user_id AND sleep_hours > 0 AND sleep_complete IS NOT FALSE AND excluded IS NOT TRUE
    AND metric_date BETWEEN p_date - 6 AND p_date;

  -- VO2max (Uth), RHR from complete nights only
  SELECT age INTO v_age FROM user_body_profile WHERE user_id = p_user_id;
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY resting_hr) INTO v_rhr_med
  FROM health_metrics
  WHERE user_id = p_user_id AND resting_hr > 0 AND sleep_complete IS TRUE AND excluded IS NOT TRUE
    AND metric_date BETWEEN p_date - 29 AND p_date;
  IF v_age > 0 AND v_rhr_med > 0 THEN
    o_vo2 := round((15.3 * (208 - 0.7 * v_age) / v_rhr_med)::numeric, 1);
  END IF;

  -- Cognitive capacity on nightly inputs vs his own prior 30 complete nights
  SELECT avg(sleep_hours), stddev_samp(sleep_hours), avg(ln(hrv_avg)), stddev_samp(ln(hrv_avg)),
         percentile_cont(0.5) WITHIN GROUP (ORDER BY sdnn_avg) FILTER (WHERE sdnn_avg > 0)
    INTO sh_mu, sh_sd, lh_mu, lh_sd, sdnn_med
  FROM health_metrics
  WHERE user_id = p_user_id AND sleep_complete IS TRUE AND excluded IS NOT TRUE
    AND sleep_hours > 0 AND hrv_avg > 0
    AND metric_date >= p_date - 30 AND metric_date < p_date;

  IF v_sleep_h > 0 AND v_hrv > 0 AND sh_sd > 0.1 AND lh_sd > 0 THEN
    c_sleep := GREATEST(0, LEAST(100, 50 + ((v_sleep_h - sh_mu) / sh_sd) * 25));
    c_rmssd := GREATEST(0, LEAST(100, 50 + ((ln(v_hrv) - lh_mu) / GREATEST(lh_sd, 0.01)) * 25));
    c_sdnn  := CASE WHEN o_sdnn > 0 AND sdnn_med > 0 THEN LEAST(100, LEAST(o_sdnn / sdnn_med, 1.5) * 100) ELSE 50 END;
    c_dfa   := CASE WHEN o_dfa IS NULL THEN 50
                    WHEN o_dfa BETWEEN 0.9 AND 1.2 THEN 100
                    -- app had no branch above 1.2: 1.4 gave 233 points. Held at 100 here (needs a citation).
                    WHEN o_dfa >= 0.75 THEN 60 + (LEAST(o_dfa, 0.9) - 0.75) / 0.15 * 40
                    ELSE GREATEST(0, o_dfa / 0.75 * 60) END;
    cap := c_sleep * 0.45 + c_rmssd * 0.25 + c_sdnn * 0.15 + c_dfa * 0.15;
    o_cog := round(cap::numeric);
    o_cog_label := CASE WHEN cap >= 80 THEN 'Full' WHEN cap >= 50 THEN 'Reduced' ELSE 'Low' END;
  END IF;

  RETURN NEXT;
END;
$function$;

-- Restore recompute_health_metrics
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
  result_row          health_metrics;
  has_open_alert      boolean;
  has_recent_backfill boolean;
  is_alcohol          boolean;
  st_clean            numeric;
  is_low_conf         boolean;
  ok                  boolean;
  na                  record;
  v_need              numeric;
BEGIN
  -- v197: the nightly autonomic columns are server-owned; the guard trigger only lets this transaction write them.
  PERFORM set_config('lucid.server_write', 'on', true);
  target_date := COALESCE(p_target_date, (now() AT TIME ZONE 'Europe/Berlin')::date);

  -- v209: his drinking tap counts here too, not only the detector. The detector reads the night's stages, which
  -- the server writes only after this point, so a flagged night could stage as a drinking night and still miss
  -- alcohol_impact (body battery, illness gate, sleep-need priors all read it).
  is_alcohol := drinking_flagged_night(p_user_id, target_date)
                OR COALESCE(detect_overnight_alcohol(p_user_id, target_date), false);
  st_clean := clean_skin_temp_day(p_user_id, target_date);

  SELECT * INTO win FROM detect_sleep_window(p_user_id, target_date);

  IF win.o_sleep_start IS NULL OR COALESCE(win.o_asleep_min, 0) < 60 THEN
    -- ===== NO-SCORE PATH (no usable sleep window) =====
    SELECT EXISTS (
      SELECT 1 FROM ble_freshness_alerts
      WHERE user_id = p_user_id AND state = 'open'
        AND detected_at >= NOW() - INTERVAL '3 hours'
    ) INTO has_open_alert;

    SELECT EXISTS (
      SELECT 1 FROM bridge_logs
      WHERE user_id = p_user_id
        AND created_at >= NOW() - INTERVAL '60 minutes'
        AND (
          (key = 'history_sync_gap_check'   AND value::text LIKE '%decision=download%')
          OR key = 'history_sync_request_sent'
          OR key = 'history_sync_complete'
          OR key = 'history_sync_batch_start'
        )
    ) INTO has_recent_backfill;

    -- v193: only a recent night can still be filled by a sync; an old date was blocked for no reason.
    IF (has_open_alert OR has_recent_backfill)
       AND target_date >= (now() AT TIME ZONE 'Europe/Berlin')::date - 4 THEN
      RAISE NOTICE 'recompute_health_metrics: sync in flight for %, deferring (alert=% backfill=%)',
        p_user_id, has_open_alert, has_recent_backfill;
      SELECT * INTO result_row FROM health_metrics
      WHERE user_id = p_user_id AND metric_date = target_date;
      IF result_row.metric_date IS NULL THEN RETURN NULL; END IF;
      RETURN result_row;
    END IF;

    -- v190: a night with no usable window still says why. An empty row read as "didn't sleep".
    SELECT * INTO q FROM sleep_window_quality(p_user_id, target_date, NULL, NULL, COALESCE(win.o_asleep_min, 0));

    INSERT INTO health_metrics (user_id, metric_date, source, alcohol_impact, skin_temp,
                                sleep_complete, sleep_incomplete_reason, sleep_coverage_pct,
                                sleep_max_gap_min, sleep_measured_min)
    VALUES (p_user_id, target_date, 'pg_recompute', CASE WHEN is_alcohol THEN 1.0 ELSE NULL END, st_clean,
            false, q.o_reason, q.o_coverage_pct, q.o_max_gap_min, win.o_asleep_min)
    ON CONFLICT (user_id, metric_date) DO UPDATE SET
      alcohol_impact = CASE WHEN is_alcohol THEN 1.0 ELSE health_metrics.alcohol_impact END,
      skin_temp      = COALESCE(EXCLUDED.skin_temp, health_metrics.skin_temp),
      sleep_complete = false,
      sleep_incomplete_reason = EXCLUDED.sleep_incomplete_reason,
      sleep_coverage_pct = EXCLUDED.sleep_coverage_pct,
      sleep_max_gap_min = EXCLUDED.sleep_max_gap_min,
      sleep_measured_min = EXCLUDED.sleep_measured_min,
      -- v193: a night that no longer has a window must not keep an older run's bedtime (one past night kept 19:00).
      sleep_start = NULL, sleep_end = NULL, sleep_hours = NULL,
      deep_sleep_min = NULL, rem_sleep_min = NULL, light_sleep_min = NULL, awake_min = NULL,
      sleep_efficiency_pct = NULL, sleep_score = NULL, recovery_score = NULL,
      readiness_score = NULL, readiness_level = NULL, hrv_avg = NULL, resting_hr = NULL,
      -- v197: no observed night, no nightly autonomic values (the phone's daytime snapshot is not a night).
      respiratory_rate = NULL, sdnn_avg = NULL, pnn50_avg = NULL, dfa_alpha1_avg = NULL,
      poincare_sd1 = NULL, poincare_sd2 = NULL, poincare_ratio = NULL, nocturnal_hr_dip = NULL,
      sleep_debt_hours = NULL, vo2max_estimate = NULL, cognitive_capacity_score = NULL, cognitive_label = NULL;

    -- v207: the stage chart shows the stages behind these totals once the night is over. Never fails the recompute.
    BEGIN
      PERFORM stamp_sleep_stages(p_user_id, target_date);
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'stamp_sleep_stages failed for %: %', target_date, SQLERRM;
    END;

    SELECT * INTO result_row FROM health_metrics
    WHERE user_id = p_user_id AND metric_date = target_date;
    RETURN result_row;
  END IF;

  -- ===== SCORED PATH =====
  is_low_conf := COALESCE(win.o_asleep_min, 0) < 240;

  -- v171/v172: was the night actually observed? A window the stager found is not the same
  -- thing as a night we watched. The gate clamps edge dropouts out first.
  SELECT * INTO q FROM sleep_window_quality(
    p_user_id, target_date, win.o_sleep_start, win.o_sleep_end, win.o_asleep_min);
  ok := COALESCE(q.o_complete, true);

  IF ok THEN
    -- v176: NULL here means genuine cold start (<5 prior nights of bedtime), and
    -- compute_sleep_score renormalises rather than substituting a fake 50.
    consistency := sleep_consistency_score(p_user_id, target_date);
    -- v231: sleep duration is scored against the need the alarm used that night (its session's target_h,
    -- else compute_sleep_need for the morning), the same number as the plan and the alarm.
    SELECT s.target_h INTO v_need FROM smart_wake_sessions s
     WHERE s.user_id = p_user_id AND s.target_h IS NOT NULL
       AND s.armed_at >= ((target_date - 1)::timestamp + interval '12 hours') AT TIME ZONE 'Europe/Berlin'
       AND s.armed_at <  (target_date::timestamp + interval '8 hours') AT TIME ZONE 'Europe/Berlin'
     ORDER BY s.armed_at DESC LIMIT 1;
    IF v_need IS NULL THEN
      SELECT c.target_h INTO v_need FROM compute_sleep_need(p_user_id, target_date) c;
    END IF;
    s_score := compute_sleep_score(
      win.o_total_min, win.o_asleep_min, win.o_deep_min, win.o_rem_min,
      win.o_efficiency_pct, consistency, v_need);
    r_score := compute_recovery_score(
      p_user_id, win.o_hrv_avg, win.o_resting_hr, s_score, target_date);
  ELSE
    s_score := NULL; r_score := NULL;
  END IF;

  INSERT INTO health_metrics (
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
    -- v188: HRV and RHR are measured, not inferred. A night that was cut off
    -- cannot give a sleep score or a recovery score, but the hours that WERE
    -- recorded are a real reading. Nulling them threw away the only vitals a
    -- short/interrupted night produces. >=90 min of sleep is the floor.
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
    -- v183: the column existed and was NULL on every row for 90 days while this very
    -- function was already computing the value and throwing it away.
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
                          THEN CASE WHEN is_alcohol THEN 1.0 ELSE health_metrics.alcohol_impact END
                          ELSE EXCLUDED.alcohol_impact END,
    skin_temp = COALESCE(EXCLUDED.skin_temp, health_metrics.skin_temp),
    sleep_coverage_pct = EXCLUDED.sleep_coverage_pct,
    sleep_max_gap_min = EXCLUDED.sleep_max_gap_min,
    sleep_measured_min = EXCLUDED.sleep_measured_min,
    sleep_complete = EXCLUDED.sleep_complete,
    sleep_incomplete_reason = EXCLUDED.sleep_incomplete_reason,
    sleep_consistency_pct = COALESCE(EXCLUDED.sleep_consistency_pct, health_metrics.sleep_consistency_pct);

  -- v197: nightly autonomic metrics from the strap's own beats inside the window (NULL when not observed).
  SELECT * INTO na FROM nightly_autonomic(p_user_id, target_date);
  UPDATE health_metrics SET
    respiratory_rate = na.o_resp, sdnn_avg = na.o_sdnn, pnn50_avg = na.o_pnn50, dfa_alpha1_avg = na.o_dfa,
    poincare_sd1 = na.o_sd1, poincare_sd2 = na.o_sd2, poincare_ratio = na.o_sd_ratio, nocturnal_hr_dip = na.o_hr_dip,
    sleep_debt_hours = na.o_debt_h, vo2max_estimate = na.o_vo2,
    cognitive_capacity_score = na.o_cog, cognitive_label = na.o_cog_label
  WHERE user_id = p_user_id AND metric_date = target_date;

  -- v207: the stage chart shows the stages behind these totals once the night is over. Never fails the recompute.
  BEGIN
    PERFORM stamp_sleep_stages(p_user_id, target_date);
  EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'stamp_sleep_stages failed for %: %', target_date, SQLERRM;
  END;

  SELECT * INTO result_row FROM health_metrics
  WHERE user_id = p_user_id AND metric_date = target_date;
  RETURN result_row;
END;
$function$;

-- Restore stamp_alcohol_assessment
CREATE OR REPLACE FUNCTION public.stamp_alcohol_assessment(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE d date; a jsonb;
BEGIN
  FOR d IN SELECT metric_date FROM health_metrics
           WHERE user_id = p_user_id AND metric_date >= (now() AT TIME ZONE 'Europe/Berlin')::date - 3
             AND (alcohol_impact IS NOT NULL
                  OR drinking_flagged_night(p_user_id, metric_date))   -- v207
             AND alcohol_assessed_at IS NULL
  LOOP
    a := assess_overnight_alcohol(p_user_id, d);
    UPDATE health_metrics SET
      alcohol_drinks_est = (a->>'drinks_est')::numeric,
      alcohol_confidence = a->>'confidence',
      alcohol_assessed_at = now()
    WHERE user_id = p_user_id AND metric_date = d;
  END LOOP;
END;
$function$;

-- Restore drinking_flagged_night
CREATE OR REPLACE FUNCTION public.drinking_flagged_night(p_user_id uuid, p_night date)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT public.drinking_tapped_night(p_user_id, p_night) OR (
    EXISTS (SELECT 1 FROM drink_nights n
             WHERE n.user_id = p_user_id AND n.night = p_night
               AND (n.label = 'drinking' AND n.label_source IN ('fabi', 'breath', 'overnight', 'correction')
                    OR (n.opened_at IS NOT NULL AND n.label IS DISTINCT FROM 'sober')))
    AND NOT coalesce((SELECT NOT a.manual_drinking FROM alcohol_flags a
                       WHERE a.user_id = p_user_id AND public.night_of(a.created_at) = p_night
                       ORDER BY a.created_at DESC LIMIT 1), false)
    AND coalesce((SELECT lower(t.corrected_state) FROM state_truth_log t
                   WHERE t.user_id = p_user_id AND t.detector = 'drunk' AND public.night_of(t.ts) = p_night
                     AND t.corrected_state IS NOT NULL
                   ORDER BY t.ts DESC LIMIT 1), '') <> 'sober')
$function$;

COMMIT;
