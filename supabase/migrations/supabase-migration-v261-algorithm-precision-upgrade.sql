-- Migration v261: Evidence-backed algorithm precision upgrade (shadow-first).
-- 1. Lipponen & Tarvainen (2019) adaptive quartile-deviation HRV beat cleaning on asleep segments
--    (shadow column health_metrics.hrv_clean_lt) + detect_sleep_window asleep-only o_hrv_avg filter.
-- 2. Plews & Buchheit (2012, 2013) 7-day rolling ln(rMSSD) Smallest Worthwhile Change (SWC = 0.5 * SD_clean)
--    + de-polluted sober-healthy baseline shadow readiness (health_metrics.recovery_score_v261_shadow)
--    and Whole-Life v261 shadow score (life_state_daily.life_score_v261_shadow, ln_rmssd_7d_swc).
-- 3. Sleep stager orthostatic-walk wake-cut + daytime stage hygiene (clean_daytime_sleep_stages) so
--    morning awake lie-downs and afternoons never read asleep, plus stage-cache sync.
-- 4. Smart alarm vagal-withdrawal surfacing gate (blocks REM & rising-RMSSD/falling-HR troughs while
--    keeping v258 compute_sleep_need target duration intact) + v233 wake_now_preview live surfacing.
-- 5. Sleep-onset lights-out pre-bed quiet-reading p75 baseline guard (evaluate_sleep_lights_onset).
-- 6. Sprint/cardio wrist-PPG beat-lock & AFE-freeze confidence flag (workout_ppg_diagnostics,
--    health_metrics.strain_ppg_confidence, strain_occluded_min) + plain-words V3 surfacing.
-- Zero personal night dates in this tracked file. Rollback: supabase-migration-v261-rollback.sql.

BEGIN;

-- ── 1. Shadow & diagnostic columns ───────────────────────────────────────────

ALTER TABLE public.health_metrics
  ADD COLUMN IF NOT EXISTS hrv_clean_lt numeric,
  ADD COLUMN IF NOT EXISTS recovery_score_v261_shadow numeric,
  ADD COLUMN IF NOT EXISTS strain_ppg_confidence numeric,
  ADD COLUMN IF NOT EXISTS strain_occluded_min integer,
  ADD COLUMN IF NOT EXISTS algo_driver_line text;

ALTER TABLE public.life_state_daily
  ADD COLUMN IF NOT EXISTS life_score_v261_shadow integer,
  ADD COLUMN IF NOT EXISTS ln_rmssd_7d_swc numeric;

-- ── 2. Lipponen & Tarvainen (2019) adaptive quartile-deviation HRV cleaner ──

CREATE OR REPLACE FUNCTION public.compute_nightly_hrv_lt(
  p_user_id uuid,
  p_start timestamp with time zone,
  p_end timestamp with time zone
)
RETURNS TABLE(hrv_lt_ms numeric, rejected_pct numeric, clean_segments integer)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
  WITH raw_beats AS (
    SELECT r.recorded_at,
           b.ord,
           b.rr::float8 AS rr,
           COALESCE(r.sleep_stage, r.sleep_stage_app, 'light') AS stg,
           sum(b.rr::float8) OVER (PARTITION BY r.recorded_at ORDER BY b.ord) AS cum_ms,
           sum(b.rr::float8) OVER (PARTITION BY r.recorded_at) AS tot_ms
    FROM public.realtime_health r
    CROSS JOIN LATERAL unnest(r.rr_intervals) WITH ORDINALITY b(rr, ord)
    WHERE r.user_id = p_user_id
      AND r.recorded_at >= p_start
      AND r.recorded_at < p_end
      AND r.rr_intervals IS NOT NULL
      AND cardinality(r.rr_intervals) > 0
      AND b.rr BETWEEN 300 AND 2000
  ),
  timed AS (
    SELECT stg, rr,
           extract(epoch FROM recorded_at) - (tot_ms - cum_ms) / 1000.0 AS t_s,
           floor(extract(epoch FROM recorded_at) / 300)::bigint AS seg5m
    FROM raw_beats
  ),
  diffs AS (
    SELECT stg, seg5m, rr,
           rr - lag(rr) OVER (ORDER BY t_s) AS drr,
           t_s - lag(t_s) OVER (ORDER BY t_s) AS dt
    FROM timed
  ),
  seg_stats AS (
    SELECT seg5m,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY rr) AS med_rr,
           GREATEST(35.0, 2.6 * (
             percentile_cont(0.75) WITHIN GROUP (ORDER BY drr) FILTER (WHERE dt BETWEEN 0.25 AND 2.5) -
             percentile_cont(0.25) WITHIN GROUP (ORDER BY drr) FILTER (WHERE dt BETWEEN 0.25 AND 2.5)
           )) AS th1
    FROM diffs
    WHERE drr IS NOT NULL
    GROUP BY seg5m
  ),
  seg_rmssd AS (
    SELECT d.seg5m,
           count(*)::int AS n_all,
           count(*) FILTER (
             WHERE d.dt <= (s.med_rr / 1000.0) * 1.42
               AND abs(d.rr - s.med_rr) <= GREATEST(0.22 * s.med_rr, COALESCE(s.th1, 60.0) * 1.3)
               AND abs(d.drr) <= COALESCE(s.th1, 60.0)
               AND d.stg <> 'awake'
           )::int AS n_clean,
           sqrt(avg(d.drr * d.drr) FILTER (
             WHERE d.dt <= (s.med_rr / 1000.0) * 1.42
               AND abs(d.rr - s.med_rr) <= GREATEST(0.22 * s.med_rr, COALESCE(s.th1, 60.0) * 1.3)
               AND abs(d.drr) <= COALESCE(s.th1, 60.0)
               AND d.stg <> 'awake'
           )) AS rmssd_lt
    FROM diffs d
    JOIN seg_stats s ON s.seg5m = d.seg5m
    WHERE d.drr IS NOT NULL
    GROUP BY d.seg5m
  )
  SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY rmssd_lt) FILTER (WHERE n_clean >= 60))::numeric, 1) AS hrv_lt_ms,
         round(100.0 * (1.0 - COALESCE(sum(n_clean)::numeric / NULLIF(sum(n_all), 0), 1.0)), 1) AS rejected_pct,
         count(*) FILTER (WHERE n_clean >= 60)::int AS clean_segments
  FROM seg_rmssd;
$function$;

REVOKE ALL ON FUNCTION public.compute_nightly_hrv_lt(uuid, timestamptz, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.compute_nightly_hrv_lt(uuid, timestamptz, timestamptz) TO authenticated, service_role;

-- ── 3. Plews & Buchheit (2012, 2013) + De-Polluted Baseline Shadow Recovery ─

CREATE OR REPLACE FUNCTION public.compute_recovery_score_v261(
  p_user_id uuid,
  p_hrv_avg numeric,
  p_resting_hr numeric,
  p_sleep_score numeric,
  p_date date DEFAULT CURRENT_DATE
)
RETURNS numeric
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  a_lh float8[];
  a_lr float8[];
  a_ss float8[];
  lh_med float8;
  lh_rsd float8;
  lh_sd float8;
  swc float8;
  lr_med float8;
  lr_rsd float8;
  ss_med float8;
  lnh7_now float8;
  lnh7_sd float8;
  lnh7_drop float8 := 0;
  swc_ratio float8 := 0;
  cv_collapse float8 := 0;
  v_debt float8 := 0;
  hz float8;
  rz float8;
  ssd float8;
  z float8;
BEGIN
  IF p_hrv_avg IS NULL OR p_resting_hr IS NULL OR p_hrv_avg <= 0 OR p_resting_hr <= 0 THEN
    RETURN NULL;
  END IF;

  -- Prefer strictly de-polluted sober-healthy nights in the last 45 days; widen to 120 clean nights or 30 raw nights if sparse.
  SELECT array_agg(ln(COALESCE(hrv_clean_lt, hrv_avg)::float8)),
         array_agg(ln(resting_hr::float8)),
         array_agg(sleep_score::float8) FILTER (WHERE sleep_score IS NOT NULL),
         stddev_samp(ln(COALESCE(hrv_clean_lt, hrv_avg)::float8))
    INTO a_lh, a_lr, a_ss, lh_sd
  FROM (
    SELECT hrv_clean_lt, hrv_avg, resting_hr, sleep_score
    FROM public.health_metrics hm
    WHERE hm.user_id = p_user_id
      AND COALESCE(hm.hrv_clean_lt, hm.hrv_avg) > 0 AND hm.resting_hr > 0
      AND hm.source IS DISTINCT FROM 'whoop_backfill'
      AND hm.excluded IS NOT TRUE
      AND hm.sleep_complete IS NOT FALSE
      AND hm.metric_date >= p_date - 45 AND hm.metric_date < p_date
      AND public.is_clean_baseline_night(p_user_id, hm.metric_date)
    ORDER BY hm.metric_date DESC
  ) clean45;

  IF COALESCE(array_length(a_lh, 1), 0) < 7 THEN
    SELECT array_agg(ln(COALESCE(hrv_clean_lt, hrv_avg)::float8)),
           array_agg(ln(resting_hr::float8)),
           array_agg(sleep_score::float8) FILTER (WHERE sleep_score IS NOT NULL),
           stddev_samp(ln(COALESCE(hrv_clean_lt, hrv_avg)::float8))
      INTO a_lh, a_lr, a_ss, lh_sd
    FROM (
      SELECT hrv_clean_lt, hrv_avg, resting_hr, sleep_score
      FROM public.health_metrics hm
      WHERE hm.user_id = p_user_id
        AND COALESCE(hm.hrv_clean_lt, hm.hrv_avg) > 0 AND hm.resting_hr > 0
        AND hm.source IS DISTINCT FROM 'whoop_backfill'
        AND hm.excluded IS NOT TRUE
        AND hm.sleep_complete IS NOT FALSE
        AND hm.metric_date >= p_date - 120 AND hm.metric_date < p_date
        AND public.is_clean_baseline_night(p_user_id, hm.metric_date)
      ORDER BY hm.metric_date DESC
      LIMIT 14
    ) clean120;
  END IF;

  IF COALESCE(array_length(a_lh, 1), 0) < 7 THEN
    RETURN public.compute_recovery_score(p_user_id, p_hrv_avg, p_resting_hr, p_sleep_score, p_date);
  END IF;

  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v) INTO lh_med FROM unnest(a_lh) v;
  SELECT 1.4826 * percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(v - lh_med)) INTO lh_rsd FROM unnest(a_lh) v;
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v) INTO lr_med FROM unnest(a_lr) v;
  SELECT 1.4826 * percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(v - lr_med)) INTO lr_rsd FROM unnest(a_lr) v;

  swc := GREATEST(0.045, 0.5 * GREATEST(COALESCE(lh_sd, 0.09), 0.09));

  -- 7-day rolling ln(rMSSD) mean & SD ending today (Plews & Buchheit NFOR / SWC framework)
  SELECT avg(v), COALESCE(stddev_samp(v), lh_rsd)
    INTO lnh7_now, lnh7_sd
  FROM (
    SELECT ln(p_hrv_avg::float8) AS v
    UNION ALL
    SELECT ln(COALESCE(hm.hrv_clean_lt, hm.hrv_avg)::float8)
    FROM public.health_metrics hm
    WHERE hm.user_id = p_user_id
      AND hm.metric_date >= p_date - 6 AND hm.metric_date < p_date
      AND COALESCE(hm.hrv_clean_lt, hm.hrv_avg) > 0
      AND hm.excluded IS NOT TRUE AND hm.sleep_complete IS NOT FALSE
  ) w7;

  IF lnh7_now IS NOT NULL THEN
    lnh7_drop := lh_med - lnh7_now;
    swc_ratio := lnh7_drop / swc;
    IF lnh7_drop > 0.3 * swc THEN
      cv_collapse := GREATEST(0.0, (GREATEST(COALESCE(lh_sd, 0.08), 0.08) * 0.55 - COALESCE(lnh7_sd, 0.08)) / GREATEST(COALESCE(lh_sd, 0.08), 0.08));
    END IF;
  END IF;

  SELECT COALESCE(l.debt_fast_h::float8, 0.0) INTO v_debt
  FROM public.life_state_daily l
  WHERE l.user_id = p_user_id AND l.metric_date = p_date;

  hz := GREATEST(-3.0, LEAST(3.0, (ln(p_hrv_avg::float8) - lh_med) / GREATEST(lh_rsd, 0.10)));
  rz := GREATEST(-3.0, LEAST(3.0, (ln(p_resting_hr::float8) - lr_med) / GREATEST(lr_rsd, 0.03)));

  IF p_sleep_score IS NOT NULL AND COALESCE(array_length(a_ss, 1), 0) >= 5 THEN
    SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v) INTO ss_med FROM unnest(a_ss) v;
    ssd := GREATEST(-4.0, LEAST(2.0, (p_sleep_score::float8 - ss_med) / 15.0));
    z := 0.70781095 + 0.56 * hz - 0.30 * rz + 0.42 * ssd;
  ELSE
    z := 0.61726892 + 0.52 * hz - 0.40 * rz;
  END IF;

  z := z - (0.24 * GREATEST(0.0, swc_ratio - 0.85) + 0.10 * GREATEST(0.0, v_debt - 2.2) + 0.30 * cv_collapse);

  RETURN ROUND(LEAST(99, GREATEST(1, 100.0 / (1.0 + exp(-z))))::numeric);
END;
$function$;

REVOKE ALL ON FUNCTION public.compute_recovery_score_v261(uuid, numeric, numeric, numeric, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.compute_recovery_score_v261(uuid, numeric, numeric, numeric, date) TO authenticated, service_role;

-- ── 4. Sprint / Cardio Wrist-PPG Lock & Post-Effort Hyperemia Diagnostics ───

CREATE OR REPLACE FUNCTION public.workout_ppg_diagnostics(
  p_user_id uuid,
  p_from timestamp with time zone,
  p_to timestamp with time zone
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_mins int := 0;
  v_active_mins int := 0;
  v_occluded_mins int := 0;
  v_frozen_mins int := 0;
  v_rr_cov numeric := 0;
  v_hr_avg int;
  v_hr_peak int;
  v_rebound_peak int;
  v_conf numeric := 1.0;
  v_flag text := 'good';
  v_line text := NULL;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id THEN
    RETURN jsonb_build_object('error', 'forbidden');
  END IF;

  WITH mins AS (
    SELECT date_trunc('minute', r.recorded_at) AS mi,
           count(*)::int AS rows,
           avg(r.heart_rate)::numeric AS hr,
           max(r.heart_rate)::int AS hr_max,
           coalesce(stddev_pop(r.heart_rate), 0)::numeric AS hr_sd,
           count(DISTINCT r.heart_rate)::int AS uniq_hr,
           avg((r.rr_intervals IS NOT NULL AND cardinality(r.rr_intervals) > 0)::int)::numeric AS rr_f
    FROM public.realtime_health r
    WHERE r.user_id = p_user_id
      AND r.recorded_at >= p_from
      AND r.recorded_at <= p_to + interval '2 minutes'
      AND r.heart_rate BETWEEN 35 AND 230
    GROUP BY 1
  ),
  seq AS (
    SELECT m.*,
           lag(m.hr) OVER (ORDER BY m.mi) AS prev_hr,
           lag(m.rr_f) OVER (ORDER BY m.mi) AS prev_rr
    FROM mins m
  )
  SELECT count(*) FILTER (WHERE mi <= p_to)::int,
         count(*) FILTER (WHERE mi <= p_to AND hr >= 98)::int,
         count(*) FILTER (WHERE mi <= p_to AND hr >= 98 AND rr_f < 0.10)::int,
         count(*) FILTER (WHERE mi <= p_to AND rows >= 50 AND (hr_sd = 0 OR uniq_hr <= 1))::int,
         round(COALESCE(avg(rr_f) FILTER (WHERE mi <= p_to AND hr >= 98), avg(rr_f), 0)::numeric, 3),
         round(avg(hr) FILTER (WHERE mi <= p_to))::int,
         max(hr_max) FILTER (WHERE mi <= p_to)::int,
         max(hr_max) FILTER (WHERE prev_rr < 0.05 AND (hr_max - COALESCE(prev_hr, hr_max)) >= 14)::int
    INTO v_mins, v_active_mins, v_occluded_mins, v_frozen_mins, v_rr_cov, v_hr_avg, v_hr_peak, v_rebound_peak
  FROM seq;

  IF COALESCE(v_mins, 0) = 0 THEN
    RETURN jsonb_build_object('minutes', 0, 'confidence', null, 'flag', 'no_data');
  END IF;

  IF v_active_mins >= 4 THEN
    v_conf := round(GREATEST(0.10, LEAST(1.00,
      0.55 * LEAST(1.0, COALESCE(v_rr_cov, 0) / 0.45)
      + 0.45 * (1.0 - LEAST(1.0, (v_frozen_mins::numeric + 0.5 * v_occluded_mins::numeric) / GREATEST(v_active_mins, 1)))
    ))::numeric, 2);
  ELSE
    v_conf := 0.95;
  END IF;

  IF v_conf < 0.45 OR v_frozen_mins >= 3 THEN
    v_flag := 'low_ppg_lock';
    v_line := format('Wrist PPG lost beat lock (%s%% RR, %sm clamped%s) — sprint HR understated',
                     round(COALESCE(v_rr_cov, 0) * 100),
                     v_frozen_mins + GREATEST(0, v_occluded_mins - v_frozen_mins),
                     CASE WHEN v_rebound_peak IS NOT NULL THEN format(', post-stop rebound %s bpm', v_rebound_peak)
                          WHEN v_hr_peak IS NOT NULL THEN format(', peak %s bpm', v_hr_peak)
                          ELSE '' END);
  ELSIF v_conf < 0.70 THEN
    v_flag := 'partial_ppg_lock';
    v_line := format('Partial wrist-PPG lock (%s%% RR during effort%s)',
                     round(COALESCE(v_rr_cov, 0) * 100),
                     CASE WHEN v_hr_peak IS NOT NULL THEN format(', peak %s bpm', v_hr_peak) ELSE '' END);
  END IF;

  RETURN jsonb_build_object(
    'minutes', v_mins,
    'active_minutes', v_active_mins,
    'occluded_minutes', v_occluded_mins,
    'frozen_minutes', v_frozen_mins,
    'rr_coverage', v_rr_cov,
    'hr_avg', v_hr_avg,
    'hr_peak', v_hr_peak,
    'post_stop_rebound_bpm', v_rebound_peak,
    'confidence', v_conf,
    'flag', v_flag,
    'note', v_line
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.workout_ppg_diagnostics(uuid, timestamptz, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.workout_ppg_diagnostics(uuid, timestamptz, timestamptz) TO authenticated, service_role;

-- ── 5. Daytime stage hygiene (clears afternoon asleep labels outside naps/nights) ─

CREATE OR REPLACE FUNCTION public.clean_daytime_sleep_stages(
  p_user_id uuid,
  p_from date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin')::date - 21),
  p_to date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin')::date)
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  n_fixed int := 0;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id THEN RETURN 0; END IF;

  PERFORM set_config('lucid.bulk_stage_stamp', 'on', true);

  UPDATE public.realtime_health r
     SET sleep_stage = 'awake',
         sleep_stage_src = 'server_day_guard'
   WHERE r.user_id = p_user_id
     AND r.recorded_at >= (p_from::text || ' 12:00:00')::timestamp AT TIME ZONE 'Europe/Berlin'
     AND r.recorded_at <= (p_to::text   || ' 23:59:59')::timestamp AT TIME ZONE 'Europe/Berlin'
     AND extract(hour FROM r.recorded_at AT TIME ZONE 'Europe/Berlin') BETWEEN 12 AND 19
     AND r.sleep_stage IN ('light', 'deep', 'rem')
     AND NOT EXISTS (
       SELECT 1 FROM public.health_metrics hm
       WHERE hm.user_id = p_user_id
         AND hm.metric_date BETWEEN p_from AND p_to + 1
         AND hm.sleep_start IS NOT NULL AND hm.sleep_end IS NOT NULL
         AND r.recorded_at >= hm.sleep_start AND r.recorded_at < hm.sleep_end
     )
     AND NOT EXISTS (
       SELECT 1 FROM public.nap_sessions ns
       WHERE ns.user_id = p_user_id
         AND ns.armed_at >= r.recorded_at - interval '4 hours'
         AND r.recorded_at BETWEEN ns.armed_at AND COALESCE(ns.stopped_at, ns.fired_at, ns.hard_cap_at)
     );
  GET DIAGNOSTICS n_fixed = ROW_COUNT;

  PERFORM set_config('lucid.bulk_stage_stamp', 'off', true);
  RETURN n_fixed;
END;
$function$;

REVOKE ALL ON FUNCTION public.clean_daytime_sleep_stages(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.clean_daytime_sleep_stages(uuid, date, date) TO authenticated, service_role;

-- ── 6. Updated sleep_night_minutes & detect_sleep_window ─────────────────────
CREATE OR REPLACE FUNCTION public.sleep_night_minutes(p_user_id uuid, p_target_date date, p_user_tz text DEFAULT 'Europe/Berlin'::text)
 RETURNS TABLE(n_m_ts timestamp with time zone, n_stage text, n_hr numeric, n_hrv numeric, n_pre_onset boolean, n_alcohol boolean)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  win_start timestamptz := ((p_target_date - 1)::text || ' 19:00:00')::timestamp AT TIME ZONE p_user_tz;
  win_end   timestamptz := (p_target_date::text     || ' 12:00:00')::timestamp AT TIME ZONE p_user_tz;
  sleep_thresh int := 65;
  wake_thresh  int := 79;
  deep_ceiling int := 54;
  rem_sd_min   numeric := 3.0;
  bridge_max   int := 20;
  rhr_floor    int := 35;
  resp_thresh  numeric := 21.0;
  resp_sleep_thresh numeric := 21.0;
  is_alcohol   boolean := false;
  night_p05    int := NULL;   -- v151: night's own HR floor, drives adaptive thresholds
  adj          int := 0;      -- v151: scaled margin above the floor
  calm_low_run int := 0;      -- v169: longest sustained calm-low block (min); false-onset gate
  gap_fill_max int := 45;     -- v170: max missing-minute run counted as sleep (BLE dropout, not blackout)
  deep_cap     numeric := 0.20;  -- v176: physiological deep cap, pre-smoothing
  deep_time_k  numeric := 1.8;   -- v176: bpm-equivalent penalty per hour since onset
  min_rem_bout int := 5;         -- v176
  min_deep_bout int := 8;        -- v224: was 5 (v176); a 5-7 min deep island is noise at this resolution
  deep_res_max numeric := -1.0;  -- v224: deep needs smoothed HR at least this far under the local trend
  trend_win    int := 45;        -- v224: +/- minutes of the local HR trend
  deep_latency int := 15;        -- v224: no deep in the first N min after onset (N3 latency ~15-30 min)
  rem_latency  int := 60;        -- v224: no REM in the first N min after onset (healthy REM latency 70-120 min)
  deep_time_k2 numeric := 1.2;   -- v224: bpm of trend residual per hour since onset, front-loads deep
  deep_bridge  int := 2;         -- v224: light runs this short between two deep runs join them
  rem_bridge   int := 5;         -- v224: same for REM
  rem_cap      numeric := 0.17;  -- v224: REM share cap before smoothing (adult REM 20-25%)
  rem_time_k   numeric := 0.5;   -- v224: bpm of residual per hour, REM grows toward morning
  rem_density  numeric := 0.30;  -- v176: REM fraction over +/-5 min that sustains a REM bout
  deep_density numeric := 0.50;  -- v176: deep fraction over +/-3 min that sustains a deep bout
  eff_ceiling  int := 97;        -- v176
  prepend_hole_max int := 10;    -- v190: longest data hole the pre-onset prepend may cross
  personal_rhr numeric := NULL;  -- v193: his median sleeping RHR over the prior 60 complete nights
  plaus_margin int := 12;        -- v193: how far above it a short island may sit and still be sleep
  alc_floor_min int := 30;      -- v207: drinking nights judge waking against the floor of the surrounding +/- this many minutes
  alc_prepend_max int := 45;    -- v207: drinking nights may prepend this many calm minutes before onset as time in bed
  nap_end_before timestamptz := (p_target_date::text || ' 01:00:00')::timestamp AT TIME ZONE p_user_tz;  -- v225
  nap_awake_min int := 60;       -- v225: observed awake minutes after a short island that make it an evening nap
BEGIN
  -- v207: a night is a drinking night when he flagged it OR the detector fires. The flag used to be
  -- read only by the alarm, so a flagged night was staged with sober rules.
  is_alcohol := drinking_flagged_night(p_user_id, p_target_date)
                OR COALESCE(detect_overnight_alcohol(p_user_id, p_target_date, p_user_tz), false);

  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY hm.resting_hr) INTO personal_rhr
  FROM health_metrics hm
  WHERE hm.user_id = p_user_id
    AND hm.metric_date <  p_target_date
    AND hm.metric_date >= p_target_date - 60
    AND hm.sleep_complete IS TRUE
    AND NOT COALESCE(hm.excluded, false)
    AND hm.resting_hr BETWEEN 35 AND 90
  HAVING count(*) >= 7;
  IF is_alcohol THEN
    sleep_thresh := 75;
    wake_thresh  := 89;
    deep_ceiling := 62;
    rhr_floor    := 40;
    plaus_margin := plaus_margin + 10;
    resp_thresh  := 99;
  END IF;

  -- v151: ADAPTIVE FLOOR. The absolute sleep_thresh goes blind whenever the sleeping HR
  -- floor is elevated for ANY reason (alcohol the flag missed, heat, stress, illness).
  -- Track the night's OWN 5th-percentile HR + a fixed margin instead. Sober nights are
  -- byte-identical; only elevated nights lift.
  SELECT round(percentile_cont(0.05) WITHIN GROUP (ORDER BY heart_rate))::int
    INTO night_p05
  FROM realtime_health
  WHERE user_id = p_user_id
    AND recorded_at >= win_start AND recorded_at < win_end
    AND heart_rate IS NOT NULL AND heart_rate > 30;

  IF night_p05 IS NOT NULL THEN
    adj := 12 + GREATEST(0, night_p05 - 54);
    sleep_thresh := GREATEST(sleep_thresh, LEAST(80, night_p05 + adj));
    wake_thresh  := GREATEST(wake_thresh,  LEAST(94, night_p05 + adj + 14));
    deep_ceiling := GREATEST(deep_ceiling, night_p05 + 4);
  END IF;

  -- v169: FALSE-ONSET GATE. Real sleep contains a SUSTAINED block that is both LOW and
  -- STABLE. Under 15 min of that means there is no real sleep in the window -> emit nothing
  -- rather than manufacture one from the awake evening.
  -- v226: drinking nights too. The gate is relative to the night's own floor, so raised HR does not
  -- trip it: all five drinking nights past-night..10-25 hold a calm block of 22-52 min.
  IF true THEN
    WITH mb AS (
      SELECT date_trunc('minute', recorded_at) AS m,
             AVG(heart_rate)::numeric AS hr,
             COALESCE(stddev_samp(heart_rate), 0)::numeric AS sd
      FROM realtime_health
      WHERE user_id = p_user_id
        AND recorded_at >= win_start AND recorded_at < win_end
        AND heart_rate IS NOT NULL AND heart_rate > 30
      GROUP BY date_trunc('minute', recorded_at)
    ),
    sm AS (
      SELECT m, AVG(hr) OVER (ORDER BY m ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING) AS hrs, sd
      FROM mb
    ),
    fl AS (
      SELECT m, CASE WHEN hrs < night_p05 + 6 AND sd < 4 THEN 1 ELSE 0 END AS islow
      FROM sm
    ),
    lg AS (
      SELECT m, islow, LAG(islow, 1, islow) OVER (ORDER BY m) AS prev FROM fl
    ),
    gp AS (
      SELECT m, islow, SUM(CASE WHEN islow != prev THEN 1 ELSE 0 END) OVER (ORDER BY m) AS gid FROM lg
    )
    SELECT COALESCE(MAX(cnt), 0) INTO calm_low_run
    FROM (SELECT gid, COUNT(*) AS cnt FROM gp WHERE islow = 1 GROUP BY gid) z;

    IF calm_low_run < 15 THEN
      RETURN;   -- no sustained sleep block -> no window
    END IF;
  END IF;

  RETURN QUERY
  WITH minute_buckets AS (
    SELECT
      date_trunc('minute', recorded_at) AS m_ts,
      AVG(heart_rate)::numeric AS hr_avg,
      stddev_samp(heart_rate)::numeric AS hr_sd,
      -- v227: strap-history rows carry no rolling RMSSD (0 or junk); those minutes take the beat-to-beat value below
      AVG(hrv_rmssd) FILTER (WHERE hrv_rmssd > 0 AND source IS DISTINCT FROM 'whoop_ble_backfill')::numeric AS hrv_avg,
      AVG(respiratory_rate) FILTER (WHERE respiratory_rate > 0 AND respiratory_rate < 24)::numeric AS resp_avg
    FROM realtime_health
    WHERE user_id = p_user_id
      AND recorded_at >= win_start
      AND recorded_at <  win_end
      AND heart_rate IS NOT NULL
      AND heart_rate > 30
    GROUP BY date_trunc('minute', recorded_at)
  ),
  -- v224: per-minute RMSSD from the strap's beat-to-beat intervals (hrv_rmssd is a slow rolling value)
  rr_minutes AS (
    SELECT y.m_ts, sqrt(avg(y.d * y.d))::numeric AS rmssd
    FROM (
      SELECT date_trunc('minute', x.recorded_at) AS m_ts,
             x.rr - lag(x.rr) OVER (PARTITION BY date_trunc('minute', x.recorded_at) ORDER BY x.recorded_at, x.k) AS d
      FROM (SELECT r.recorded_at, u.rr::numeric AS rr, u.k
              FROM realtime_health r, unnest(r.rr_intervals) WITH ORDINALITY u(rr, k)
             WHERE r.user_id = p_user_id AND r.recorded_at >= win_start AND r.recorded_at < win_end
               AND r.rr_intervals IS NOT NULL) x
      WHERE x.rr BETWEEN 300 AND 2000) y
    WHERE abs(y.d) < 250
    GROUP BY y.m_ts
    HAVING count(*) >= 20
  ),
  imu_minutes AS (
    -- v185.1: real motion evidence, scale-invariant. The accelerometer LSB/g
    -- is disputed between RE sources (8192 vs 4096), so absolute movement_score
    -- can't be trusted until a real night calibrates it. Instead: a sleeping
    -- night's median |accel| IS 1 g in whatever units the strap speaks, so
    -- movement = |mag / night_median - 1| needs no scale at all.
    -- A minute only counts as covered when >= 20 of its seconds reported.
    WITH sec AS (
      SELECT recorded_at,
             sqrt((accel_x::float8)^2 + (accel_y::float8)^2 + (accel_z::float8)^2) AS mag
      FROM whoop_imu
      WHERE user_id = p_user_id
        AND recorded_at >= win_start
        AND recorded_at <  win_end
    ), ref AS (
      SELECT NULLIF(percentile_cont(0.5) WITHIN GROUP (ORDER BY mag), 0) AS g1 FROM sec
    )
    SELECT
      date_trunc('minute', s.recorded_at) AS m_ts,
      AVG(abs(s.mag / r.g1 - 1))::numeric AS imu_move_avg,
      MAX(abs(s.mag / r.g1 - 1))::numeric AS imu_move_max,
      COUNT(*)                            AS imu_n
    FROM sec s CROSS JOIN ref r
    WHERE r.g1 IS NOT NULL
    GROUP BY date_trunc('minute', s.recorded_at)
  ),
  smoothed AS (
    SELECT m_ts, hr_avg, COALESCE(hr_sd, 0) AS hr_sd, hrv_avg,
      AVG(hr_avg) OVER (ORDER BY m_ts ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING) AS hr_smooth,
      AVG(resp_avg) OVER (ORDER BY m_ts ROWS BETWEEN 7 PRECEDING AND 7 FOLLOWING) AS resp_smooth
    FROM minute_buckets
  ),
  flagged AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth,
      CASE WHEN hr_smooth < sleep_thresh THEN 1 ELSE 0 END AS raw_is_sleep
    FROM smoothed
  ),
  with_lag AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth, raw_is_sleep,
      LAG(raw_is_sleep, 1, raw_is_sleep) OVER (ORDER BY m_ts) AS prev_is_sleep
    FROM flagged
  ),
  runs AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth, raw_is_sleep,
      SUM(CASE WHEN raw_is_sleep != prev_is_sleep THEN 1 ELSE 0 END)
        OVER (ORDER BY m_ts) AS run_id
    FROM with_lag
  ),
  run_lengths AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth, raw_is_sleep, run_id,
      COUNT(*) OVER (PARTITION BY run_id) AS run_length
    FROM runs
  ),
  bridged AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth,
      CASE
        WHEN raw_is_sleep = 1 THEN 1
        WHEN run_length < bridge_max THEN 1
        ELSE 0
      END AS is_sleep
    FROM run_lengths
  ),
  islands AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth, is_sleep,
      SUM(CASE WHEN is_sleep = 0 THEN 1 ELSE 0 END)
        OVER (ORDER BY m_ts) AS gap_id
    FROM bridged
  ),
  sleep_islands AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth,
      gap_id - 1 AS island_id
    FROM islands
    WHERE is_sleep = 1
  ),
  -- v193: an island only becomes the night if it looks like HIS sleep. 10-08 picked a 2 h couch
  -- block at HR 70-77 (his sleeping RHR is ~53) because the strap went silent at 00:00 and cut
  -- the real night to 88 min. Spans of 4 h+ always qualify, so elevated drinking nights survive.
  longest_island AS (
    SELECT island_id
    FROM sleep_islands
    GROUP BY island_id
    HAVING personal_rhr IS NULL
        OR MAX(m_ts) - MIN(m_ts) >= interval '4 hours'
        -- v225: a short island that ends before 01:00 and is followed by an hour of him observed awake is the
        -- evening, not the night. 10-25: a calm couch block 19:00-22:12 (HR 65-72, drinking flag on) became the
        -- night after the app died at 01:34; he slept 01:35-11:00 and the alarm closed the night at 01:02.
        OR (percentile_cont(0.10) WITHIN GROUP (ORDER BY hr_smooth) <= personal_rhr + plaus_margin
            AND NOT (MAX(m_ts) < nap_end_before
                     AND (SELECT count(*) FROM bridged b
                           WHERE b.is_sleep = 0 AND b.m_ts > MAX(sleep_islands.m_ts)) >= nap_awake_min))
    ORDER BY COUNT(*) DESC
    LIMIT 1
  ),
  island_minutes AS (
    SELECT s.m_ts, s.hr_avg, s.hr_sd, s.hrv_avg, s.hr_smooth, sm.resp_smooth
    FROM sleep_islands s
    JOIN longest_island li ON s.island_id = li.island_id
    JOIN smoothed sm ON sm.m_ts = s.m_ts
  ),
  island_fwd AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth,
      AVG(CASE WHEN resp_smooth < resp_thresh THEN 1.0 ELSE 0.0 END)
        FILTER (WHERE resp_smooth IS NOT NULL)
        OVER (ORDER BY m_ts ROWS BETWEEN CURRENT ROW AND 19 FOLLOWING) AS fwd_low_frac
    FROM island_minutes
  ),
  onset_anchor AS (
    SELECT COALESCE(
      -- v250: strap-memory rows carry no respiration, so a minute with none in its next 20 is judged on heart rate alone.
      -- 11-13: the whole night came back from the strap, live data resumed 08:27 and onset jumped to 08:42.
      MIN(m_ts) FILTER (WHERE COALESCE(fwd_low_frac >= 0.6, true) AND hr_smooth < sleep_thresh),
      MIN(m_ts)
    ) AS real_onset
    FROM island_fwd
  ),
  sleep_minutes AS (
    SELECT im.m_ts, im.hr_avg, im.hr_sd, im.hrv_avg, im.hr_smooth,
           CASE WHEN COUNT(*) OVER (ORDER BY im.m_ts ROWS BETWEEN CURRENT ROW AND 14 FOLLOWING) >= 12
                THEN AVG(im.hr_smooth) OVER (ORDER BY im.m_ts ROWS BETWEEN CURRENT ROW AND 14 FOLLOWING)
           END AS fwd15_hr,
           LEAD(im.hr_avg, 1) OVER (ORDER BY im.m_ts) AS next_hr,
           LEAD(im.hr_avg, 2) OVER (ORDER BY im.m_ts) AS next2_hr
    FROM island_minutes im, onset_anchor oa
    WHERE im.m_ts >= oa.real_onset
  ),
  night_floor AS (
    SELECT percentile_cont(0.10) WITHIN GROUP (ORDER BY hr_smooth) AS floor_hr
    FROM sleep_minutes
  ),
  wake_tail AS (
    SELECT sm.m_ts, sm.hr_avg, sm.hr_smooth, nf.floor_hr,
      AVG(CASE WHEN sm.hr_smooth >= nf.floor_hr + 9 THEN 1.0 ELSE 0.0 END)
        OVER (ORDER BY sm.m_ts ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) AS tail_hi,
      COUNT(*)
        OVER (ORDER BY sm.m_ts ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) AS tail_n,
      AVG(sm.hr_avg)
        OVER (ORDER BY sm.m_ts ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) AS tail_avg_hr,
      (GREATEST(sm.hr_avg, COALESCE(sm.next_hr, 0), COALESCE(sm.next2_hr, 0)) >= GREATEST(95, nf.floor_hr + 36)
       AND sm.hr_avg >= nf.floor_hr + 16
       AND COALESCE(sm.next_hr, 0) >= nf.floor_hr + 24) AS ortho_burst,
      MIN(sm.fwd15_hr)
        OVER (ORDER BY sm.m_ts ROWS BETWEEN 3 FOLLOWING AND UNBOUNDED FOLLOWING) AS min_15m_resleep_hr
    FROM sleep_minutes sm CROSS JOIN night_floor nf
  ),
  wake_anchor AS (
    SELECT COALESCE(
      MIN(m_ts) FILTER (
        WHERE m_ts >= (SELECT MIN(m_ts) FROM sleep_minutes) + interval '4 hours'
          AND (
            (tail_hi >= 0.55 AND tail_n >= 15 AND hr_smooth >= floor_hr + 9)
            OR (m_ts >= (SELECT MIN(m_ts) FROM sleep_minutes) + interval '5 hours 30 minutes'
                AND ortho_burst
                AND tail_n <= 75
                AND tail_avg_hr >= floor_hr + 8.5
                AND COALESCE(min_15m_resleep_hr, 999) >= floor_hr + 4.8)
          )
      ),
      (SELECT MAX(m_ts) FROM sleep_minutes) + interval '1 minute'
    ) AS real_wake
    FROM wake_tail
  ),
  core_minutes AS (
    SELECT sm.* FROM sleep_minutes sm, wake_anchor wa
    WHERE sm.m_ts < wa.real_wake
  ),
  onset0 AS (
    SELECT MIN(m_ts) AS ms FROM core_minutes
  ),
  pre_cand AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth, is_presleep,
      AVG(is_presleep::numeric) OVER (ORDER BY m_ts ROWS BETWEEN 4 PRECEDING AND 4 FOLLOWING) AS ps_frac,
      LEAD(m_ts, 1, ms0) OVER (ORDER BY m_ts) AS next_ts
    FROM (
      SELECT sm.m_ts, sm.hr_avg, sm.hr_sd, sm.hrv_avg, sm.hr_smooth, o.ms AS ms0,
        CASE WHEN sm.hr_smooth < wake_thresh AND sm.resp_smooth IS NOT NULL
                  AND sm.resp_smooth < resp_sleep_thresh THEN 1 ELSE 0 END AS is_presleep
      FROM smoothed sm, onset0 o
      WHERE sm.m_ts <  o.ms
        -- v207: on a drinking night only the last alc_prepend_max minutes may join, earlier evening minutes are still the night out
        AND sm.m_ts >= o.ms - CASE WHEN is_alcohol THEN make_interval(mins => alc_prepend_max) ELSE interval '4 hours' END
    ) q
  ),
  -- v190: the prepend walks back minute by minute, so it must stop at a data hole. Rows are
  -- only the minutes that reported; a 16-row chain could span 70 minutes of nothing and pull
  -- an awake 23:44 in as bedtime (08-07).
  pre_break AS (
    SELECT MAX(m_ts) AS bk FROM pre_cand
    WHERE ps_frac < 0.5 OR next_ts - m_ts > make_interval(mins => prepend_hole_max)
  ),
  prepend_minutes AS (
    SELECT pc.m_ts, pc.hr_avg, pc.hr_sd, pc.hrv_avg, pc.hr_smooth
    FROM pre_cand pc, pre_break pb
    WHERE pc.is_presleep = 1
      AND (pb.bk IS NULL OR pc.m_ts > pb.bk)
  ),
  final_minutes AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth FROM core_minutes
    UNION ALL
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth FROM prepend_minutes
  ),
  fm_enriched AS (
    -- v185: 'moving' is accelerometer-based when the minute has IMU coverage,
    -- HR-jitter otherwise -- so nights before the IMU stream existed (and any
    -- BLE gap) stage exactly as v184 did. Thresholds are first-guess until a
    -- night of real IMU data lands; recalibrate from the histogram then.
    SELECT fm.m_ts, fm.hr_avg, fm.hr_sd, fm.hrv_avg, fm.hr_smooth,
           sm.resp_smooth, nf.floor_hr,
           CASE WHEN COALESCE(im.imu_n, 0) >= 20
                THEN (im.imu_move_avg >= 0.05 OR im.imu_move_max >= 0.30)
                ELSE fm.hr_sd >= 3
           END AS moving,
           COALESCE(im.imu_n >= 20 AND im.imu_move_avg >= 0.15, false) AS moving_hard,
           -- v207: alcohol holds sleeping HR up early in the night and lets it fall as it clears. Against the whole
           -- night's floor the early minutes read as floor+14 = awake (past-night: 61 of 70 awake minutes). On a drinking night
           -- the floor is the lowest smoothed HR within +/- alc_floor_min minutes, never below the night's floor.
           -- Sober nights keep the night's floor exactly.
           CASE WHEN is_alcohol
                THEN GREATEST(nf.floor_hr, MIN(fm.hr_smooth) OVER (ORDER BY fm.m_ts
                       RANGE BETWEEN make_interval(mins => alc_floor_min) PRECEDING AND make_interval(mins => alc_floor_min) FOLLOWING))
                ELSE nf.floor_hr END AS wake_floor,
           -- v224: deep and REM are judged against the night's own local HR trend, not one ceiling for the whole
           -- night. Sleeping HR drifts down for ~4 h, so a fixed ceiling put deep mid-night and none in cycle 1.
           fm.hr_smooth - AVG(fm.hr_smooth) FILTER (WHERE fm.hr_smooth < wake_thresh) OVER (ORDER BY fm.m_ts
             RANGE BETWEEN make_interval(mins => trend_win) PRECEDING AND make_interval(mins => trend_win) FOLLOWING) AS hr_res,
           rr.rmssd / NULLIF(AVG(rr.rmssd) OVER (ORDER BY fm.m_ts
             RANGE BETWEEN make_interval(mins => trend_win) PRECEDING AND make_interval(mins => trend_win) FOLLOWING), 0) AS rmssd_rel
    FROM final_minutes fm
    LEFT JOIN smoothed sm ON sm.m_ts = fm.m_ts
    LEFT JOIN imu_minutes im ON im.m_ts = fm.m_ts
    LEFT JOIN rr_minutes rr ON rr.m_ts = fm.m_ts
    CROSS JOIN night_floor nf
  ),
  -- v184: hi_frac is taken on the RAW minute, not the 5-min smoothed value. Smoothing
  -- twice (hr_smooth, then a 5-min majority of it) turned a 2-minute roll-over into
  -- 5-7 minutes of 'awake'. v185: mov_ct now counts real accelerometer minutes
  -- when the IMU stream covers them, HR jitter only as fallback.
  awake_flagged AS (
    SELECT fe.*,
      AVG(CASE WHEN hr_avg >= COALESCE(wake_floor, 999) + 9 THEN 1.0 ELSE 0.0 END)
        OVER (ORDER BY m_ts ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING) AS hi_frac,
      SUM(CASE WHEN moving THEN 1 ELSE 0 END)
        OVER (ORDER BY m_ts ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING) AS mov_ct
    FROM fm_enriched fe
  ),
  staged1 AS (
    SELECT aw.*,
      CASE
        -- v184: a soft-awake call (floor+9) needs movement in 2 of 5 minutes, or an
        -- unambiguous floor+14. Calm, elevated, steady-breathing minutes are sleep.
        WHEN hr_smooth > wake_thresh
          OR (hi_frac >= 0.5 AND (mov_ct >= 2 OR hr_smooth >= COALESCE(wake_floor, 999) + 14))
          -- v185: a sustained movement burst with any HR lift is awake, even
          -- when the 5-min smoothed HR never clears wake_thresh (short wakings)
          OR (moving_hard AND hr_avg >= COALESCE(wake_floor, 999) + 6) THEN 'awake'
        WHEN hr_smooth < deep_ceiling + 6 AND COALESCE(hr_res, 0) <= deep_res_max AND hr_sd < 3
             AND NOT moving
             AND COALESCE(rmssd_rel, 1) >= 0.9
             AND COALESCE(resp_smooth, 0) < 20 THEN 'deepcand'
        WHEN hr_sd > rem_sd_min AND COALESCE(hr_res, 0) >= -0.5 THEN 'rem'
        -- v224: REM also when HR sits above its local trend with beat-to-beat variability under it (sympathetic REM)
        WHEN COALESCE(hr_res, 0) >= 1.5 AND COALESCE(rmssd_rel, 1) < 0.95 AND NOT moving THEN 'rem'
        ELSE 'light'
      END AS s1
    FROM awake_flagged aw
  ),
  asleep_ct AS (
    SELECT count(*) FILTER (WHERE s1 <> 'awake') AS asleep_n,
           MIN(m_ts) AS onset_ts
    FROM staged1
  ),
  -- v176: rank deepcand minutes by HR PLUS a penalty for how late in the night they fall.
  -- Ranking on raw HR alone put slow-wave sleep in the wrong half of the night, because
  -- sleeping HR keeps drifting down until morning. deep_time_k is expressed in bpm per hour
  -- since onset, so it competes on the same scale as the HR it corrects.
  onset_v224 AS (
    SELECT COALESCE((SELECT real_onset FROM onset_anchor), (SELECT onset_ts FROM asleep_ct)) AS on1
  ),
  ranked AS (
    SELECT s.*,
      CASE WHEN s1 = 'deepcand' AND s.m_ts >= (SELECT on1 FROM onset_v224) + make_interval(mins => deep_latency)
        THEN row_number() OVER (PARTITION BY (s1 = 'deepcand' AND s.m_ts >= (SELECT on1 FROM onset_v224) + make_interval(mins => deep_latency))
                                ORDER BY (COALESCE(s.hr_res, 0) + deep_time_k2
                                          * (EXTRACT(epoch FROM (s.m_ts - (SELECT onset_ts FROM asleep_ct))) / 3600.0)) ASC,
                                         hr_sd ASC)
      END AS deep_rank,
      -- v224: REM is capped like deep and ranked by how far HR sits above its trend, later in the night first
      CASE WHEN s1 = 'rem' AND s.m_ts >= (SELECT on1 FROM onset_v224) + make_interval(mins => rem_latency)
        THEN row_number() OVER (PARTITION BY (s1 = 'rem' AND s.m_ts >= (SELECT on1 FROM onset_v224) + make_interval(mins => rem_latency))
                                ORDER BY (COALESCE(s.hr_res, 0) + rem_time_k
                                          * (EXTRACT(epoch FROM (s.m_ts - (SELECT onset_ts FROM asleep_ct))) / 3600.0)) DESC,
                                         hr_sd DESC)
      END AS rem_rank
    FROM staged1 s
  ),
  classified AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth,
      CASE
        WHEN s1 = 'awake' THEN 'awake'
        WHEN s1 = 'rem' AND rem_rank <= floor(rem_cap * (SELECT asleep_n FROM asleep_ct)) THEN 'rem'
        WHEN s1 = 'rem'   THEN 'light'
        WHEN s1 = 'light' THEN 'light'
        WHEN s1 = 'deepcand'
             AND deep_rank <= floor(deep_cap * (SELECT asleep_n FROM asleep_ct)) THEN 'deep'
        ELSE 'light'
      END AS stage
    FROM ranked
  ),
  -- v176: HYSTERESIS. The per-minute classifier has no memory, so a REM threshold crossing
  -- lasting one minute became a REM "bout". Re-decide each minute from the local density of
  -- its neighbours instead: a minute is REM if >= rem_density of the +/-5 min around it is
  -- REM, deep if > deep_density of the +/-3 min around it is deep. Deep wins ties. 'awake' is
  -- never rewritten -- brief awakenings are real and the efficiency denominator needs them.
  sm_frac AS (
    SELECT c.*,
      AVG(CASE WHEN stage = 'deep' THEN 1.0 ELSE 0.0 END) FILTER (WHERE stage <> 'awake')
        OVER (ORDER BY m_ts ROWS BETWEEN 3 PRECEDING AND 3 FOLLOWING) AS f_deep,
      AVG(CASE WHEN stage = 'rem'  THEN 1.0 ELSE 0.0 END) FILTER (WHERE stage <> 'awake')
        OVER (ORDER BY m_ts ROWS BETWEEN 5 PRECEDING AND 5 FOLLOWING) AS f_rem
    FROM classified c
  ),
  smoothed_stage AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth,
      CASE
        WHEN stage = 'awake' THEN 'awake'
        WHEN COALESCE(f_deep, 0) >  deep_density THEN 'deep'
        WHEN COALESCE(f_rem,  0) >= rem_density  THEN 'rem'
        ELSE 'light'
      END AS stage
    FROM sm_frac
  ),
  -- v176: MINIMUM BOUT. Anything that survives smoothing but still lasts under 5 minutes is
  -- not a sleep cycle, it is noise. Demote to light.
  -- v224: a light run of 1-2 min inside one deep bout (or 1-3 min inside REM) is the same bout, not two
  sm_bouts AS (
    SELECT q.*, SUM(CASE WHEN q.stage IS DISTINCT FROM q.prev0 THEN 1 ELSE 0 END) OVER (ORDER BY q.m_ts) AS sb
    FROM (SELECT ss.*, LAG(ss.stage) OVER (ORDER BY ss.m_ts) AS prev0 FROM smoothed_stage ss) q
  ),
  sm_ctx AS (
    SELECT sb, stage, len, LAG(stage) OVER (ORDER BY sb) AS pst, LEAD(stage) OVER (ORDER BY sb) AS nst
    FROM (SELECT sb, MIN(stage) AS stage, COUNT(*) AS len FROM sm_bouts GROUP BY sb) r
  ),
  stage_bridged AS (
    SELECT b.m_ts, b.hr_avg, b.hr_sd, b.hrv_avg, b.hr_smooth,
      CASE WHEN c.stage = 'light' AND c.pst = c.nst
                AND ((c.pst = 'deep' AND c.len <= deep_bridge) OR (c.pst = 'rem' AND c.len <= rem_bridge))
           THEN c.pst ELSE b.stage END AS stage
    FROM sm_bouts b JOIN sm_ctx c USING (sb)
  ),
  bout_tagged AS (
    SELECT z.*, SUM(CASE WHEN stage IS DISTINCT FROM prev THEN 1 ELSE 0 END)
      OVER (ORDER BY m_ts) AS bout_id
    FROM (SELECT s.*, LAG(stage) OVER (ORDER BY m_ts) AS prev FROM stage_bridged s) z
  ),
  bout_len AS (
    SELECT b.*, COUNT(*) OVER (PARTITION BY bout_id) AS blen FROM bout_tagged b
  ),
  final_stage AS (
    SELECT m_ts, hr_avg, hr_sd, hrv_avg, hr_smooth,
      CASE
        WHEN stage = 'rem'  AND blen < min_rem_bout  THEN 'light'
        WHEN stage = 'deep' AND blen < min_deep_bout THEN 'light'
        ELSE stage
      END AS stage
    FROM bout_len
  )
  SELECT fs.m_ts, fs.stage, fs.hr_avg, COALESCE(fs.hrv_avg, rr.rmssd), COALESCE(fs.m_ts < oa.real_onset, false), is_alcohol
  FROM final_stage fs CROSS JOIN onset_anchor oa
  LEFT JOIN rr_minutes rr ON rr.m_ts = fs.m_ts
  ORDER BY fs.m_ts;
END;
$function$;

CREATE OR REPLACE FUNCTION public.detect_sleep_window(p_user_id uuid, p_target_date date, p_user_tz text DEFAULT 'Europe/Berlin'::text)
 RETURNS TABLE(o_sleep_start timestamp with time zone, o_sleep_end timestamp with time zone, o_total_min integer, o_asleep_min integer, o_deep_min integer, o_rem_min integer, o_light_min integer, o_awake_min integer, o_efficiency_pct integer, o_hrv_avg numeric, o_resting_hr integer)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  gap_fill_max int := 45;        -- v170: max missing-minute run counted as sleep (BLE dropout, not blackout)
  eff_ceiling  int := 97;        -- v176
BEGIN
  -- v207: the per-minute staging lives in sleep_night_minutes so the stages the app draws and the totals
  -- stored here come from one place. Output is unchanged for every sober night.
  RETURN QUERY
  WITH final_stage AS (
    SELECT n_m_ts AS m_ts, n_stage AS stage, n_hr AS hr_avg, n_hrv AS hrv_avg, n_pre_onset AS pre_onset, n_alcohol AS alc
    FROM sleep_night_minutes(p_user_id, p_target_date, p_user_tz)
  ),
  -- v170: BLE-DROPOUT FILL. A missing minute is not an awake minute. Count a run of missing
  -- minutes as sleep only when it is short enough to be a radio dropout (<= gap_fill_max) AND
  -- is bracketed by asleep minutes on both sides. Filled minutes book as 'light'.
  cls_bounds AS (
    SELECT MIN(m_ts) AS ws, MAX(m_ts) AS we FROM final_stage
  ),
  all_min AS (
    SELECT generate_series(ws, we, interval '1 minute') AS m_ts FROM cls_bounds
  ),
  miss AS (
    SELECT a.m_ts FROM all_min a
    LEFT JOIN final_stage c ON c.m_ts = a.m_ts
    WHERE c.m_ts IS NULL
  ),
  miss_g AS (
    SELECT m_ts,
      (EXTRACT(epoch FROM m_ts)/60)::bigint - row_number() OVER (ORDER BY m_ts) AS grp
    FROM miss
  ),
  miss_runs AS (
    SELECT grp, COUNT(*)::int AS run_len, MIN(m_ts) AS gs, MAX(m_ts) AS ge
    FROM miss_g GROUP BY grp
  ),
  gap_fill AS (
    SELECT COALESCE(SUM(r.run_len), 0)::int AS fill_m
    FROM miss_runs r
    WHERE r.run_len <= gap_fill_max
      AND (SELECT c.stage FROM final_stage c WHERE c.m_ts = r.gs - interval '1 minute') <> 'awake'
      AND (SELECT c.stage FROM final_stage c WHERE c.m_ts = r.ge + interval '1 minute') <> 'awake'
  ),
  -- v176: SLEEP ONSET LATENCY. The prepend pass adds pre-onset drowsy minutes to the window
  -- and they were being staged 'light', i.e. counted as time ASLEEP. They are time in bed
  -- NOT asleep. Hold them in the efficiency denominator and out of its numerator. Capped at
  -- 90 min so a pathological prepend cannot swallow the night.
  latency AS (
    SELECT LEAST(90, (
      SELECT count(*) FROM final_stage f2
      WHERE f2.pre_onset AND f2.stage <> 'awake'
    ))::int AS lat_m
  ),
  totals AS (
    SELECT
      MIN(m_ts) AS w_start,
      MAX(m_ts) + interval '1 minute' AS w_end,
      COUNT(*) FILTER (WHERE stage = 'deep')::int  AS deep_m,
      COUNT(*) FILTER (WHERE stage = 'rem')::int   AS rem_m,
      COUNT(*) FILTER (WHERE stage = 'light')::int AS light_m,
      COUNT(*) FILTER (WHERE stage = 'awake')::int AS awake_m,
      AVG(hrv_avg) FILTER (WHERE hrv_avg > 0 AND stage <> 'awake' AND NOT pre_onset)::numeric AS hrv_mean,
      percentile_cont(0.05) WITHIN GROUP (ORDER BY hr_avg)
        FILTER (WHERE hr_avg > CASE WHEN alc THEN 40 ELSE 35 END)::numeric AS rhr_p5
    FROM final_stage
  )
  SELECT
    t.w_start,
    t.w_end,
    EXTRACT(epoch FROM (t.w_end - t.w_start))::int / 60 AS total_min,
    (t.deep_m + t.rem_m + t.light_m + gf.fill_m) AS asleep_min,
    t.deep_m, t.rem_m, (t.light_m + gf.fill_m) AS light_m, t.awake_m,
    CASE WHEN (t.deep_m + t.rem_m + t.light_m + gf.fill_m + t.awake_m) > 0
         THEN LEAST(eff_ceiling,
                GREATEST(0, ROUND((GREATEST(0, t.deep_m + t.rem_m + t.light_m + gf.fill_m - lt.lat_m)::numeric
                     / (t.deep_m + t.rem_m + t.light_m + gf.fill_m + t.awake_m)) * 100)::int))
         ELSE 0 END AS eff_pct,
    ROUND(t.hrv_mean, 1) AS hrv_avg_out,
    ROUND(t.rhr_p5)::int AS rhr_out
  FROM totals t CROSS JOIN gap_fill gf CROSS JOIN latency lt
  WHERE t.w_start IS NOT NULL;
END;
$function$;

-- ── 7. Updated smart alarm surfacing gate & wake_now_preview ─────────────────
CREATE OR REPLACE FUNCTION public.should_wake_now(p_user_id uuid, p_win_start timestamp with time zone, p_win_end timestamp with time zone, p_at timestamp with time zone DEFAULT now())
 RETURNS TABLE(wake boolean, wake_score integer, deep_prob numeric, reason text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  s5 record; s15 record; s_prev record; dp numeric; genuinely_awake boolean := false;
  near_end boolean;
BEGIN
  SELECT * INTO s5  FROM live_sleep_stage(p_user_id, p_at, 5)  z;
  SELECT * INTO s15 FROM live_sleep_stage(p_user_id, p_at, 15) z;

  dp := s5.p_deep;
  deep_prob  := dp;
  wake_score := CASE WHEN dp IS NULL THEN NULL
                     ELSE GREATEST(0, LEAST(100, ROUND(100 * (1 - dp - 0.5 * COALESCE(s5.p_rem, 0)))::int)) END;
  near_end := p_at >= p_win_end - interval '15 minutes';

  genuinely_awake := COALESCE(s5.p_awake, 0) >= 0.35
                 AND COALESCE(s15.p_awake, 0) >= 0.30
                 AND p_at < p_win_end - interval '45 minutes';

  IF p_at >= p_win_end THEN
    wake := true; wake_score := 100; deep_prob := NULL;
    reason := 'deadline reached';
  ELSIF p_at < p_win_start THEN
    wake := false; reason := 'before wake window';
  ELSIF genuinely_awake THEN
    wake := false;
    reason := format('already awake (HR %s)', round(s5.hr));
  ELSIF dp IS NULL THEN
    wake := false; reason := 'no live data';
  ELSIF dp >= 0.28 OR s5.stage = 'deep' OR (NOT near_end AND COALESCE(s5.hr_pos, 0) < 0.60 AND COALESCE(s5.hr_sd, 0) < 1.6) THEN
    wake := false; reason := 'deep or trough sleep — hold';
  ELSIF NOT near_end AND (s5.stage = 'rem' OR COALESCE(s5.p_rem, 0) >= 0.30) THEN
    wake := false; reason := 'REM dreaming — hold for light surfacing';
  ELSE
    SELECT * INTO s_prev FROM live_sleep_stage(p_user_id, p_at - interval '6 minutes', 10) z;
    IF NOT near_end
       AND s_prev.hr IS NOT NULL
       AND s5.hr < s_prev.hr - 0.4
       AND COALESCE(s5.hr_pos, 0) < 1.15 THEN
      wake := false; reason := 'HR descending into cycle — hold';
    ELSIF NOT near_end
       AND s_prev.rmssd_rel IS NOT NULL AND s5.rmssd_rel IS NOT NULL
       AND s5.rmssd_rel > s_prev.rmssd_rel * 1.07
       AND COALESCE(s5.hr_pos, 0) < 1.15 THEN
      wake := false; reason := 'vagal rebound rising — hold for surfacing';
    ELSIF s_prev.p_deep IS NOT NULL AND s_prev.p_deep < 0.30 AND COALESCE(s_prev.stage, 'light') <> 'deep' THEN
      wake := true;  reason := 'sustained light surfacing';
    ELSE
      wake := false; reason := 'light not yet sustained — hold';
    END IF;
  END IF;
  RETURN NEXT;
END;$function$;

CREATE OR REPLACE FUNCTION public.smart_wake_evaluate(p_user_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS TABLE(session_id uuid, should_fire boolean, reason text, stage text, wake_score integer, deep_prob numeric, slept_h_so_far numeric, target_h numeric, earliest_wake_at timestamp with time zone, target_wake_at timestamp with time zone, backstop_at timestamp with time zone, recovery_pct numeric, status text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  s record; v_onset timestamptz; v_target numeric; floor_h numeric;
  v_earliest timestamptz; v_target_wake timestamptz; v_backstop timestamptz;
  sw_wake boolean; sw_score int; sw_dp numeric; sw_reason text;
  v_stage text; v_slept numeric; v_recpct numeric;
  v_should boolean := false; v_reason text;
  tz text := 'Europe/Berlin';
  v_need int; v_asleep int; v_post_noon_asleep int := 0;
  v_aw6 int; v_n6 int; v_aw30 int; v_n30 int; v_deep4 int; v_rem4 int; v_aw4 int;
  v_alcohol boolean; v_last_min timestamptz; v_last_awake int; s5 record; s15 record;
  v_awake_now boolean; v_rt_aw6 int := 0; v_stopped boolean; v_light_ok boolean;
  v_blind_backstop timestamptz; v_noon timestamptz; v_night_end timestamptz; v_night date;
  v_last_any timestamptz; v_last_rt timestamptz; v_floor numeric; v_sleep_start timestamptz;
  v_cut boolean := false; v_was_awake boolean;
  v_lead int; v_raw_floor numeric; v_blank_awake boolean := false;
  v_aw60 int; v_n60 int; v_c6 int := 0; v_ch6 int := 0; v_c30 int := 0; v_ch30 int := 0; v_c60 int := 0; v_ch60 int := 0;
  v_rebound_wake int := 0; v_rebound_hold boolean := false;
  v_hab_h numeric; v_cur_h numeric; v_clock_early boolean := false; v_strong_surface boolean := false;
BEGIN
  SELECT * INTO s FROM smart_wake_sessions
   WHERE user_id=p_user_id AND smart_wake_sessions.status IN ('armed','asleep','ready')
   ORDER BY armed_at DESC LIMIT 1;

  IF s.id IS NULL THEN
    session_id:=NULL; should_fire:=false; reason:='no_armed_session'; status:='none';
    RETURN NEXT; RETURN;
  END IF;

  v_target := COALESCE(s.target_h, 8.0);
  v_onset  := s.sleep_onset_at;

  SELECT ns.window_lead_min INTO v_lead FROM sleep_need_settings ns WHERE ns.user_id = p_user_id;
  v_lead := COALESCE(v_lead, 0);

  floor_h := CASE WHEN s.latest_wake_at IS NULL
                  THEN GREATEST(7.0, v_target - (v_lead / 60.0))
                  ELSE GREATEST(6.0, 0.7 * v_target) END;

  IF v_onset IS NULL THEN
    v_onset := detect_live_sleep_onset(p_user_id, s.armed_at, p_now);
    IF v_onset IS NOT NULL THEN
      v_earliest    := v_onset + make_interval(mins => round(floor_h*60)::int);
      v_target_wake := v_onset + make_interval(mins => round(v_target*60)::int);
      v_backstop    := COALESCE(s.latest_wake_at,
                         LEAST(v_onset + interval '10 hours',
                               GREATEST(v_onset + interval '8 hours',
                                        v_onset + make_interval(mins => round((v_target + 1.0)*60)::int))));
      UPDATE smart_wake_sessions
         SET status='asleep', sleep_onset_at=v_onset,
             earliest_wake_at=v_earliest, target_wake_at=v_target_wake,
             backstop_at=v_backstop, updated_at=now()
       WHERE id=s.id;
    ELSE
      IF s.latest_wake_at IS NOT NULL AND p_now >= s.latest_wake_at THEN
        session_id:=s.id; should_fire:=true; reason:='deadline_no_onset';
        stage:='unknown'; wake_score:=100; deep_prob:=NULL; slept_h_so_far:=NULL;
        target_h:=v_target; earliest_wake_at:=NULL; target_wake_at:=NULL;
        backstop_at:=s.latest_wake_at; recovery_pct:=NULL; status:=s.status;
        RETURN NEXT; RETURN;
      ELSIF p_now >= s.armed_at + interval '20 hours' THEN
        session_id:=s.id; should_fire:=false; reason:='expire_no_onset'; status:='armed';
        target_h:=v_target; RETURN NEXT; RETURN;
      ELSE
        session_id:=s.id; should_fire:=false; reason:='awaiting_onset'; status:='armed';
        target_h:=v_target; RETURN NEXT; RETURN;
      END IF;
    END IF;
  ELSE
    v_earliest    := COALESCE(s.earliest_wake_at, v_onset + make_interval(mins => round(floor_h*60)::int));
    v_target_wake := COALESCE(s.target_wake_at, v_onset + make_interval(mins => round(v_target*60)::int));
    v_backstop    := COALESCE(s.backstop_at, s.latest_wake_at,
                       LEAST(v_onset + interval '10 hours',
                             GREATEST(v_onset + interval '8 hours',
                                      v_onset + make_interval(mins => round((v_target + 1.0)*60)::int))));
  END IF;

  v_slept := round(EXTRACT(epoch FROM (p_now - v_onset))/3600.0, 2);
  IF p_now < v_onset + interval '5 hours' THEN
    session_id:=s.id; should_fire:=false; reason:='safety_floor'; stage:='unknown';
    slept_h_so_far:=v_slept; target_h:=v_target; earliest_wake_at:=v_earliest;
    target_wake_at:=v_target_wake; backstop_at:=v_backstop; status:=COALESCE(s.status,'asleep');
    RETURN NEXT; RETURN;
  END IF;

  -- Anchor night date to onset so evaluations past 12:00 noon still read this night's sleep_night_minutes.
  v_night := ((v_onset AT TIME ZONE tz) + interval '5 hours')::date;
  v_noon  := (v_night::text || ' 12:00:00')::timestamp AT TIME ZONE tz;

  WITH snm AS (
    SELECT * FROM sleep_night_minutes(p_user_id, v_night) m
    WHERE m.n_m_ts <= p_now
  ),
  agg AS (
    SELECT count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_m_ts >= v_onset - interval '10 minutes' AND m.n_stage <> 'awake') AS asleep,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_stage = 'awake' AND m.n_m_ts > p_now - interval '6 minutes') AS aw6,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_m_ts > p_now - interval '6 minutes') AS n6,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_stage = 'awake' AND m.n_m_ts > p_now - interval '30 minutes') AS aw30,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_m_ts > p_now - interval '30 minutes') AS n30,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_stage = 'deep'  AND m.n_m_ts > p_now - interval '4 minutes') AS deep4,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_stage = 'rem'   AND m.n_m_ts > p_now - interval '4 minutes') AS rem4,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_stage = 'awake' AND m.n_m_ts > p_now - interval '4 minutes') AS aw4,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_stage = 'awake' AND m.n_m_ts > p_now - interval '60 minutes') AS aw60,
           count(*) FILTER (WHERE NOT m.n_pre_onset AND m.n_m_ts > p_now - interval '60 minutes') AS n60,
           percentile_cont(0.10) WITHIN GROUP (ORDER BY m.n_hr) FILTER (WHERE NOT m.n_pre_onset AND m.n_stage <> 'awake') AS flr,
           min(m.n_m_ts) FILTER (WHERE NOT m.n_pre_onset AND m.n_m_ts >= v_onset - interval '10 minutes') AS slp_start,
           bool_or(m.n_alcohol) AS alc,
           max(m.n_m_ts) FILTER (WHERE NOT m.n_pre_onset) AS last_min,
           max(m.n_m_ts) AS last_any
      FROM snm m
  )
  SELECT agg.asleep, agg.aw6, agg.n6, agg.aw30, agg.n30, agg.deep4, agg.rem4, agg.aw4, agg.aw60, agg.n60,
         agg.flr, agg.slp_start, agg.alc, agg.last_min, agg.last_any,
         (SELECT count(*) FILTER (WHERE m2.n_stage = 'awake') FROM snm m2
           WHERE NOT m2.n_pre_onset AND m2.n_m_ts <= agg.last_min AND m2.n_m_ts > agg.last_min - interval '6 minutes')
    INTO v_asleep, v_aw6, v_n6, v_aw30, v_n30, v_deep4, v_rem4, v_aw4, v_aw60, v_n60,
         v_floor, v_sleep_start, v_alcohol, v_last_min, v_last_any, v_last_awake
    FROM agg;
  v_asleep := COALESCE(v_asleep, 0);

  -- Extend asleep minute integration past 12:00 noon for late bedtimes (02:50-04:00 onsets).
  IF p_now > v_noon THEN
    SELECT count(*) FILTER (WHERE x.hr < COALESCE(v_floor, 54) + 9),
           max(x.m) FILTER (WHERE x.hr < COALESCE(v_floor, 54) + 9)
      INTO v_post_noon_asleep, v_last_any
      FROM (
        SELECT date_trunc('minute', r.recorded_at) AS m, avg(r.heart_rate) AS hr
        FROM realtime_health r
        WHERE r.user_id = p_user_id AND r.recorded_at >= v_noon AND r.recorded_at <= p_now AND r.heart_rate > 30
        GROUP BY 1
      ) x;
    v_asleep := v_asleep + COALESCE(v_post_noon_asleep, 0);
    IF v_last_any IS NOT NULL THEN v_last_min := GREATEST(COALESCE(v_last_min, v_last_any), v_last_any); END IF;
  END IF;

  SELECT max(r.recorded_at) INTO v_last_rt FROM realtime_health r
   WHERE r.user_id = p_user_id AND r.recorded_at > GREATEST(v_onset, p_now - interval '14 hours')
     AND r.recorded_at <= p_now AND r.heart_rate > 30;

  v_cut := v_last_rt >= p_now - interval '15 minutes' AND v_last_min IS NOT NULL
           AND v_last_min < p_now - interval '3 minutes';
  IF v_cut THEN
    SELECT count(*) FILTER (WHERE x.m > p_now - interval '6 minutes'),
           count(*) FILTER (WHERE x.m > p_now - interval '6 minutes' AND x.hr >= COALESCE(v_floor, 52) + 9),
           count(*) FILTER (WHERE x.m > p_now - interval '30 minutes'),
           count(*) FILTER (WHERE x.m > p_now - interval '30 minutes' AND x.hr >= COALESCE(v_floor, 52) + 9),
           count(*), count(*) FILTER (WHERE x.hr >= COALESCE(v_floor, 52) + 9)
      INTO v_c6, v_ch6, v_c30, v_ch30, v_c60, v_ch60
      FROM (SELECT date_trunc('minute', r.recorded_at) AS m, avg(r.heart_rate) AS hr FROM realtime_health r
             WHERE r.user_id = p_user_id AND r.recorded_at >= v_last_min + interval '1 minute'
               AND r.recorded_at > p_now - interval '60 minutes' AND r.recorded_at <= p_now AND r.heart_rate > 30
             GROUP BY 1) x;
  END IF;

  -- Live realtime_health awake consensus (catches post-phone-death reconnects while already awake).
  SELECT count(*) INTO v_rt_aw6
  FROM (
    SELECT date_trunc('minute', r.recorded_at) AS m,
           avg(r.heart_rate) AS hr,
           mode() WITHIN GROUP (ORDER BY COALESCE(r.sleep_stage, r.sleep_stage_app)) AS stg
    FROM realtime_health r
    WHERE r.user_id = p_user_id AND r.recorded_at > p_now - interval '6 minutes' AND r.recorded_at <= p_now
      AND r.heart_rate > 30
    GROUP BY 1
  ) z
  WHERE z.stg = 'awake' AND z.hr >= COALESCE(v_floor, 52) + 5;

  v_was_awake := COALESCE(v_last_awake, 0) >= 4
                 OR v_rt_aw6 >= 4
                 OR (v_last_rt IS NOT NULL AND v_last_min IS NOT NULL AND v_last_rt > v_last_min + interval '10 minutes');

  v_need := round(v_target * 60)::int;
  v_slept := round(v_asleep / 60.0, 2);
  v_target_wake := GREATEST(v_onset + make_interval(mins => v_need), p_now + make_interval(mins => GREATEST(v_need - v_asleep, 0)));
  v_earliest    := GREATEST(v_onset + make_interval(mins => v_need - v_lead), p_now + make_interval(mins => GREATEST(v_need - v_lead - v_asleep, 0)));

  v_blind_backstop := COALESCE(s.latest_wake_at,
                        LEAST(GREATEST(v_onset, COALESCE(v_sleep_start, v_onset)) + make_interval(mins => v_need + 60),
                              GREATEST(v_onset, COALESCE(v_sleep_start, v_onset)) + interval '10 hours'));
  v_night_end := GREATEST(v_noon + interval '30 minutes', v_blind_backstop + interval '30 minutes');
  v_backstop  := LEAST(v_blind_backstop, GREATEST(v_target_wake + interval '45 minutes', p_now + make_interval(mins => GREATEST(v_need + 45 - v_asleep, 0))));

  SELECT * INTO s5  FROM live_sleep_stage(p_user_id, p_now, 5, v_onset)  z;
  SELECT * INTO s15 FROM live_sleep_stage(p_user_id, p_now, 15, v_onset) z;
  v_awake_now := (v_n6 >= 4 AND v_aw6 >= v_n6 - 1)
              OR (COALESCE(s5.p_awake, 0) >= 0.35 AND COALESCE(s15.p_awake, 0) >= 0.30)
              OR (v_cut AND v_c6 >= 3 AND v_ch6 >= v_c6 - 1)
              OR (v_rt_aw6 >= 4);

  v_stopped := EXISTS (SELECT 1 FROM bridge_logs b
                        WHERE b.user_id = p_user_id
                          AND b.category IN ('manual_wake_up','evt_alarm_stopped','smart_alarm_stopped')
                          AND b.created_at > v_onset + interval '3 hours' AND b.created_at <= p_now);

  -- Post-interruption rebound shield: if woken briefly in the last 10-55 min and fell back asleep, let 45 min pass.
  SELECT count(*) INTO v_rebound_wake
  FROM (
    SELECT date_trunc('minute', r.recorded_at) AS m, avg(r.heart_rate) AS hr
    FROM realtime_health r
    WHERE r.user_id = p_user_id
      AND r.recorded_at > p_now - interval '50 minutes'
      AND r.recorded_at <= p_now - interval '6 minutes'
      AND r.heart_rate > 30
    GROUP BY 1
  ) w
  WHERE w.hr >= COALESCE(v_floor, 52) + 14;
  v_rebound_hold := v_rebound_wake >= 3 AND NOT v_awake_now AND COALESCE(s5.hr, 99) < COALESCE(v_floor, 52) + 7;

  -- Body-clock alignment on free mornings (no deadline): check habitual 14-night wake hour.
  IF s.latest_wake_at IS NULL THEN
    SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM (hm.sleep_end AT TIME ZONE tz)::time) / 3600.0)
      INTO v_hab_h
    FROM (
      SELECT sleep_end FROM health_metrics
      WHERE user_id = p_user_id AND metric_date < v_night AND metric_date >= v_night - 14
        AND sleep_hours > 2 AND COALESCE(excluded, false) = false
    ) hm;
    v_cur_h := extract(epoch FROM (p_now AT TIME ZONE tz)::time) / 3600.0;
    IF v_hab_h IS NOT NULL AND v_cur_h >= 4.0 AND v_cur_h < v_hab_h - 0.75 THEN
      v_clock_early := true;
    END IF;
  END IF;

  SELECT w.wake, w.wake_score, w.deep_prob, w.reason INTO sw_wake, sw_score, sw_dp, sw_reason
    FROM should_wake_now(p_user_id, v_earliest, v_blind_backstop, p_now) w;

  -- True physiological surfacing: lifted at least +3.5 bpm off night floor, no deep or REM in last 4 min.
  v_strong_surface := COALESCE(s5.hr, 0) >= COALESCE(v_floor, 52) + 5.0
                      AND COALESCE(s5.hr_pos, 0) >= 0.85
                      AND COALESCE(sw_dp, 1) < 0.24
                      AND COALESCE(s5.p_rem, 1) < 0.32;

  v_stage := CASE WHEN v_awake_now THEN 'awake'
                  WHEN sw_dp IS NULL THEN 'unknown'
                  WHEN sw_dp >= 0.28 OR COALESCE(v_deep4,0) > 0 OR s5.stage = 'deep' THEN 'deep'
                  WHEN COALESCE(v_rem4,0) >= 1 OR s5.stage = 'rem' OR COALESCE(s5.p_rem,0) >= 0.30 THEN 'rem'
                  ELSE 'light' END;

  v_light_ok := sw_wake IS TRUE
            AND v_stage = 'light'
            AND COALESCE(v_deep4, 0) = 0
            AND COALESCE(v_rem4, 0) = 0
            AND COALESCE(v_aw4, 0) <= 1
            AND COALESCE(s5.hr, 0) >= COALESCE(v_floor, 52) + 3.5
            AND (p_now >= v_backstop - interval '12 minutes'
                 OR (COALESCE(s5.hr, 0) >= COALESCE(s15.hr, 0) - 0.4
                     AND (s5.rmssd_rel IS NULL OR s15.rmssd_rel IS NULL
                          OR s5.rmssd_rel <= s15.rmssd_rel * 1.07
                          OR COALESCE(s5.hr, 0) >= COALESCE(v_floor, 52) + 5.5)))
            AND NOT v_rebound_hold
            AND (NOT v_clock_early OR v_strong_surface);
  v_recpct := round(100 * LEAST(1.0, v_asleep::numeric / NULLIF(v_need, 0)));

  IF v_last_min IS NULL AND p_now >= v_blind_backstop THEN
    SELECT percentile_cont(0.10) WITHIN GROUP (ORDER BY x.hr) INTO v_raw_floor
      FROM (SELECT date_trunc('minute', r.recorded_at) AS m, avg(r.heart_rate) AS hr,
                   COALESCE(stddev_samp(r.heart_rate), 0) AS sd FROM realtime_health r
             WHERE r.user_id = p_user_id AND r.recorded_at >= v_onset AND r.recorded_at <= p_now AND r.heart_rate > 30
             GROUP BY 1) x
     WHERE x.sd < 3;
    SELECT count(*), count(*) FILTER (WHERE (x.hr >= v_raw_floor + 9 AND x.sd >= 3) OR x.hr >= v_raw_floor + 14)
      INTO v_c6, v_ch6
      FROM (SELECT date_trunc('minute', r.recorded_at) AS m, avg(r.heart_rate) AS hr,
                   COALESCE(stddev_samp(r.heart_rate), 0) AS sd FROM realtime_health r
             WHERE r.user_id = p_user_id AND r.recorded_at > p_now - interval '6 minutes' AND r.recorded_at <= p_now
               AND r.heart_rate > 30
             GROUP BY 1) x;
    v_blank_awake := v_ch6 >= 3;
  END IF;

  -- ---- Decision ----
  IF v_stopped THEN
    v_should := false; v_reason := 'stopped_by_you';
  ELSIF s.latest_wake_at IS NOT NULL AND p_now >= s.latest_wake_at THEN
    v_should := true;  v_reason := 'deadline';
  ELSIF v_last_rt IS NULL OR v_last_rt < p_now - interval '15 minutes' THEN
    v_stage := 'unknown';
    IF v_was_awake AND v_asleep >= v_need - 90 THEN
      v_should := false; v_reason := 'woke_on_own';
    ELSIF p_now >= v_blind_backstop THEN
      v_should := true;  v_reason := 'backstop_blind';
    ELSIF p_now >= v_night_end THEN
      v_should := false; v_reason := 'night_over';
    ELSE
      v_should := false; v_reason := 'no_live_data_hold';
    END IF;
  ELSIF v_last_rt < p_now - interval '5 minutes' THEN
    IF p_now >= v_blind_backstop AND NOT COALESCE(v_awake_now, false) THEN
      v_should := true;  v_reason := 'latest_reached';
    ELSE
      v_should := false; v_reason := 'no_live_data_hold';
    END IF;
  ELSIF v_last_min IS NULL AND p_now >= v_blind_backstop AND NOT COALESCE(v_awake_now, false) AND NOT v_blank_awake THEN
    v_should := true;  v_reason := 'latest_reached';
  ELSIF p_now >= v_night_end THEN
    v_should := false; v_reason := 'night_over';
  ELSIF v_last_min IS NULL THEN
    v_should := false; v_reason := 'not_asleep_yet';
  ELSIF v_awake_now AND v_n30 + v_c30 >= 24 AND v_aw30 + v_ch30 >= 24 AND v_asleep >= v_need - 30 THEN
    v_should := false; v_reason := 'woke_on_own';
  ELSIF v_awake_now AND v_n60 + v_c60 >= 50 AND v_aw60 + v_ch60 >= 50 AND v_asleep < 180 AND ((p_now AT TIME ZONE tz)::time >= time '19:00' OR (p_now AT TIME ZONE tz)::time < time '05:00') THEN
    v_should := false; v_reason := 'false_start';
  ELSIF v_awake_now AND v_n60 + v_c60 >= 50 AND v_aw60 + v_ch60 >= 50 THEN
    v_should := false; v_reason := 'woke_on_own';
  ELSIF v_awake_now THEN
    v_should := false; v_reason := 'awake_hold';
  ELSIF s.latest_wake_at IS NOT NULL AND p_now >= s.latest_wake_at - interval '30 minutes'
        AND sw_wake IS TRUE AND COALESCE(v_deep4, 0) = 0 THEN
    v_should := true;  v_reason := 'deadline_light';
  ELSIF p_now >= v_blind_backstop THEN
    v_should := true;  v_reason := 'latest_reached';
  ELSIF v_asleep < v_need - v_lead OR p_now < v_onset + make_interval(mins => v_need - v_lead) THEN
    v_should := false; v_reason := 'need_not_met';
  ELSIF v_light_ok THEN
    v_should := true;  v_reason := 'need_met_light';
  ELSIF v_asleep >= v_need + 60 THEN
    v_should := true;  v_reason := 'backstop_reached';
  ELSIF v_rebound_hold THEN
    v_should := false; v_reason := 'rebound_cycle_hold';
  ELSIF v_stage = 'deep' THEN
    v_should := false; v_reason := 'deep_hold';
  ELSIF v_stage = 'rem' THEN
    v_should := false; v_reason := 'rem_hold';
  ELSIF v_clock_early THEN
    v_should := false; v_reason := 'body_clock_hold';
  ELSE
    v_should := false; v_reason := 'trough_hold';
  END IF;

  IF v_reason = 'false_start' THEN
    UPDATE smart_wake_sessions
       SET status='armed', armed_at=p_now, sleep_onset_at=NULL,
           earliest_wake_at=NULL, target_wake_at=NULL, backstop_at=NULL,
           notes = COALESCE(notes,'') || ' [false_start at ' || to_char(p_now AT TIME ZONE tz,'HH24:MI')
                   || ', ' || v_asleep || ' min asleep, re-armed]',
           updated_at=now()
     WHERE id=s.id;
  END IF;

  session_id := s.id; should_fire := v_should; reason := v_reason;
  stage := v_stage; wake_score := sw_score; deep_prob := sw_dp;
  slept_h_so_far := v_slept; target_h := v_target;
  earliest_wake_at := v_earliest; target_wake_at := v_target_wake;
  backstop_at := v_backstop; recovery_pct := v_recpct;
  status := CASE WHEN v_should THEN 'ready' WHEN v_reason = 'false_start' THEN 'armed' ELSE COALESCE(s.status,'asleep') END;
  RETURN NEXT;
END;$function$;

CREATE OR REPLACE FUNCTION public.wake_now_preview(p_user_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
-- v233: what the morning would score if he got up now, and if he sleeps on to his need. Read only:
-- it scores the minutes landed so far with the same functions as the morning, writes nothing,
-- and never touches the session. Replay over 31 nights (09-20..11-01): 'up now' never above the
-- final, 'sleep on' within 3-6 points median, a little low.
DECLARE
  s record; w record; d date; need numeric; cons numeric; last_s timestamptz;
  ss_now numeric; ss_on numeric; rec_now numeric; rec_on numeric; rem int;
BEGIN
  SELECT * INTO s FROM smart_wake_sessions
   WHERE user_id = p_user_id AND status IN ('armed', 'asleep', 'ready') AND sleep_onset_at IS NOT NULL
   ORDER BY armed_at DESC LIMIT 1;
  IF s.id IS NULL THEN RETURN jsonb_build_object('state', 'not_asleep'); END IF;

  -- a lagging strap backlog would score a half night as a short one: say so instead of a number
  SELECT max(recorded_at) INTO last_s FROM realtime_health
   WHERE user_id = p_user_id AND recorded_at > now() - interval '14 hours';
  IF last_s IS NULL OR last_s < now() - interval '15 minutes' THEN
    RETURN jsonb_build_object('state', 'waiting_for_strap', 'last_data_at', last_s);
  END IF;

  d := night_of(s.sleep_onset_at);
  SELECT * INTO w FROM detect_sleep_window(p_user_id, d);
  IF w.o_sleep_start IS NULL OR COALESCE(w.o_asleep_min, 0) < 60 THEN
    RETURN jsonb_build_object('state', 'too_early');
  END IF;

  need := COALESCE(s.target_h, (SELECT c.target_h FROM compute_sleep_need(p_user_id, d) c));
  cons := sleep_consistency_score(p_user_id, d);
  rem  := GREATEST(0, round(need * 60)::int - w.o_asleep_min);
  ss_now := compute_sleep_score(w.o_total_min, w.o_asleep_min, w.o_deep_min, w.o_rem_min,
                                w.o_efficiency_pct, cons, need);
  -- sleeping on: deep is front-loaded and stays, a quarter of the extra time books as REM
  ss_on  := compute_sleep_score(w.o_total_min + rem, w.o_asleep_min + rem, w.o_deep_min,
                                w.o_rem_min + round(0.25 * rem)::int, w.o_efficiency_pct, cons, need);
  rec_now := compute_recovery_score(p_user_id, w.o_hrv_avg, w.o_resting_hr, ss_now, d);
  rec_on  := compute_recovery_score(p_user_id, w.o_hrv_avg, w.o_resting_hr, ss_on, d);
  IF rec_now IS NULL THEN RETURN jsonb_build_object('state', 'too_early'); END IF;

  RETURN jsonb_build_object(
    'state', 'estimate', 'final', false, 'night', d,
    'asleep_h', round(w.o_asleep_min / 60.0, 1), 'need_h', round(need, 1),
    'minutes_to_need', rem,
    'sleep_score_now', ss_now, 'recovery_now', rec_now,
    'recovery_if_sleep_on', CASE WHEN rem > 0 THEN rec_on END,
    'hrv_so_far', w.o_hrv_avg, 'resting_hr_so_far', w.o_resting_hr,
    'computed_at', now());
END;
$function$;
REVOKE ALL ON FUNCTION public.wake_now_preview(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.wake_now_preview(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.smart_wake_status(p_user_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_pv jsonb;
  v_pv_line text;
  s record; tz text := 'Europe/Berlin'; lss record; stg text;
  asleep_h numeric; open_in int; fresh boolean; last_s timestamptz; last_bat numeric;
  win_open timestamptz; win_close timestamptz; win text; bat_tag text;
BEGIN
  SELECT * INTO s FROM smart_wake_sessions
   WHERE user_id=p_user_id AND smart_wake_sessions.status IN ('armed','asleep','ready')
   ORDER BY armed_at DESC LIMIT 1;

  SELECT recorded_at, battery_pct INTO last_s, last_bat
    FROM realtime_health
   WHERE user_id=p_user_id AND battery_pct IS NOT NULL
   ORDER BY recorded_at DESC LIMIT 1;
  IF last_s IS NULL THEN
    SELECT max(recorded_at) INTO last_s FROM realtime_health WHERE user_id=p_user_id;
  END IF;
  fresh := last_s IS NOT NULL AND last_s >= p_now - interval '15 minutes';
  bat_tag := CASE
    WHEN fresh AND last_bat IS NOT NULL THEN 'Strap ' || round(last_bat)::int || '% live'
    WHEN fresh THEN 'Strap live'
    ELSE 'Strap offline'
  END;

  IF s.id IS NULL THEN
    RETURN jsonb_build_object('armed', false, 'status', 'idle',
      'strap_streaming', fresh,
      'note', bat_tag || ' · auto-arms at 20:00 or tap to arm now.');
  END IF;

  IF s.sleep_onset_at IS NULL THEN
    RETURN jsonb_build_object(
      'armed', true, 'status', s.status, 'session_id', s.id,
      'target_h', s.target_h,
      'latest_wake_label', CASE WHEN s.latest_wake_at IS NULL THEN NULL ELSE to_char(s.latest_wake_at AT TIME ZONE tz,'HH24:MI') END,
      'strap_streaming', fresh,
      'note', bat_tag || ' · ' || s.target_h || 'h clock starts once you fall asleep'
              || CASE WHEN s.latest_wake_at IS NOT NULL THEN ' (hard limit ' || to_char(s.latest_wake_at AT TIME ZONE tz,'HH24:MI') || ').' ELSE '.' END);
  END IF;

  win_open  := COALESCE(s.target_wake_at, s.earliest_wake_at);
  win_close := COALESCE(s.backstop_at, win_open + interval '1 hour');
  asleep_h  := round(EXTRACT(epoch FROM (p_now - s.sleep_onset_at))/3600.0, 2);
  open_in   := CASE WHEN win_open IS NULL THEN NULL
                    ELSE round(EXTRACT(epoch FROM (win_open - p_now))/60.0)::int END;

  SELECT * INTO lss FROM live_sleep_stage(p_user_id, p_now, 5, s.sleep_onset_at);
  stg := COALESCE(lss.stage, 'no_signal');
  win := to_char(win_open AT TIME ZONE tz,'HH24:MI') || '–' || to_char(win_close AT TIME ZONE tz,'HH24:MI');

  BEGIN
    v_pv := public.wake_now_preview(p_user_id);
    IF v_pv->>'state' = 'estimate' THEN
      v_pv_line := format('%s of %s h · Up now: recovery ~%s%s',
                          v_pv->>'asleep_h', v_pv->>'need_h', v_pv->>'recovery_now',
                          CASE WHEN v_pv->>'recovery_if_sleep_on' IS NOT NULL
                               THEN format(' · Sleep on: ~%s', v_pv->>'recovery_if_sleep_on') ELSE '' END);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    v_pv := NULL;
  END;

  RETURN jsonb_build_object(
    'wake_now', v_pv,
    'armed', true, 'status', s.status, 'session_id', s.id,
    'target_h', s.target_h,
    'onset_label', to_char(s.sleep_onset_at AT TIME ZONE tz,'HH24:MI'),
    'asleep_h', asleep_h,
    'earliest_wake_label', to_char(win_open AT TIME ZONE tz,'HH24:MI'),
    'earliest_in_min', open_in,
    'target_wake_label', to_char(win_open AT TIME ZONE tz,'HH24:MI'),
    'backstop_label', to_char(win_close AT TIME ZONE tz,'HH24:MI'),
    'projected_window', win,
    'current_stage', stg, 'current_deep_prob', lss.p_deep,
    'strap_streaming', fresh,
    'note', CASE WHEN v_pv_line IS NOT NULL THEN v_pv_line ELSE CASE
      WHEN open_in > 0 THEN bat_tag || ' · asleep ' || asleep_h || ' of ' || s.target_h || 'h · surfacing window ' || win || '.'
      ELSE bat_tag || ' · in surfacing window (' || win || '), waiting out deep/REM.'
    END END);
END;$function$;

-- ── 8. Updated sleep-onset lights-out pre-bed reading guard ──────────────────
CREATE OR REPLACE FUNCTION public.evaluate_sleep_lights_onset(p_user_id uuid DEFAULT NULL::uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user uuid := COALESCE(p_user_id, auth.uid());
  c public.sleep_lights_config;
  v_nap record;
  v_local timestamp := p_now AT TIME ZONE 'Europe/Berlin';
  v_hour int := extract(hour FROM v_local)::int;
  v_in_night boolean := (v_hour >= 21 OR v_hour < 9);
  v_rhr numeric;
  v_is_alc boolean;
  v_last_live timestamptz;
  v_awake_since_fire int := 0;
  v_n12 int; v_live12 int; v_rows12 int;
  v_hr12 numeric; v_sd12 numeric; v_rr12 numeric;
  v_hi_rr int; v_noisy int; v_pre_hr numeric; v_pre_p75 numeric;
  v_bio_pass boolean := false;
  v_can_rearm boolean := true;
  v_status text;
BEGIN
  IF v_user IS NULL THEN RETURN jsonb_build_object('error', 'no_user'); END IF;
  IF auth.uid() IS NOT NULL AND auth.uid() <> v_user THEN RETURN jsonb_build_object('error', 'forbidden'); END IF;

  SELECT * INTO c FROM public.sleep_lights_config WHERE user_id = v_user;
  IF c.user_id IS NULL THEN
    c.user_id := v_user;
    c.enabled := true;
  END IF;

  -- 1. Immediate manual request from phone ("Turn lights off now")
  IF c.manual_off_requested_at IS NOT NULL
     AND c.manual_off_requested_at > p_now - interval '5 minutes'
     AND (c.last_fired_at IS NULL OR c.last_fired_at < c.manual_off_requested_at) THEN
    RETURN jsonb_build_object(
      'should_turn_off', true,
      'trigger_kind', 'manual_phone',
      'onset_at', p_now,
      'enabled', c.enabled,
      'override_active', (c.override_until IS NOT NULL AND c.override_until > p_now),
      'status_line', 'Turning lights off now'
    );
  END IF;

  IF NOT COALESCE(c.enabled, true) THEN
    RETURN jsonb_build_object(
      'should_turn_off', false,
      'enabled', false,
      'override_active', false,
      'last_fired_label', CASE WHEN c.last_fired_at IS NOT NULL THEN to_char(c.last_fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI') END,
      'status_line', 'Auto lights-off off'
    );
  END IF;

  IF c.override_until IS NOT NULL AND c.override_until > p_now THEN
    RETURN jsonb_build_object(
      'should_turn_off', false,
      'enabled', true,
      'override_active', true,
      'override_until_label', to_char(c.override_until AT TIME ZONE 'Europe/Berlin', 'HH24:MI'),
      'last_fired_label', CASE WHEN c.last_fired_at IS NOT NULL THEN to_char(c.last_fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI') END,
      'status_line', 'Keeping lights on until ' || to_char(c.override_until AT TIME ZONE 'Europe/Berlin', 'HH24:MI')
    );
  END IF;

  -- 2. Active Smart Nap onset trigger (any hour of day if he tapped Nap with lights_off_on_sleep)
  SELECT * INTO v_nap
    FROM public.nap_sessions
   WHERE user_id = v_user
     AND status = 'asleep'
     AND lights_off_on_sleep = true
     AND nap_onset_at IS NOT NULL
     AND lights_off_sent_at IS NULL
     AND armed_at > p_now - interval '3 hours'
   ORDER BY armed_at DESC LIMIT 1;

  IF v_nap.id IS NOT NULL THEN
    RETURN jsonb_build_object(
      'should_turn_off', true,
      'trigger_kind', 'nap_onset',
      'onset_at', v_nap.nap_onset_at,
      'enabled', true,
      'override_active', false,
      'status_line', 'Nap sleep detected — lights off'
    );
  END IF;

  -- 3. Live 1-Hz night sleep-onset detector (strictly live non-backfill rows)
  SELECT max(recorded_at) INTO v_last_live
    FROM public.realtime_health
   WHERE user_id = v_user
     AND recorded_at > p_now - interval '30 minutes'
     AND recorded_at <= p_now + interval '1 minute'
     AND heart_rate BETWEEN 35 AND 220
     AND source IS DISTINCT FROM 'whoop_ble_backfill';

  IF NOT v_in_night THEN
    RETURN jsonb_build_object(
      'should_turn_off', false,
      'enabled', true,
      'override_active', false,
      'live_stream', (v_last_live IS NOT NULL AND v_last_live > p_now - interval '3 minutes'),
      'last_fired_label', CASE WHEN c.last_fired_at IS NOT NULL THEN to_char(c.last_fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI') END,
      'status_line', CASE
        WHEN c.last_fired_at IS NOT NULL AND c.last_fired_at > p_now - interval '16 hours'
        THEN 'Lights turned off at ' || to_char(c.last_fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')
        ELSE 'Arms at 21:00 (all Hue lights off on sleep)'
      END
    );
  END IF;

  IF v_last_live IS NULL OR v_last_live < p_now - interval '3 minutes' THEN
    RETURN jsonb_build_object(
      'should_turn_off', false,
      'enabled', true,
      'override_active', false,
      'live_stream', false,
      'no_live_stream_late', (v_hour BETWEEN 1 AND 6),
      'last_fired_label', CASE WHEN c.last_fired_at IS NOT NULL THEN to_char(c.last_fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI') END,
      'status_line', 'Waiting for live strap stream'
    );
  END IF;

  v_rhr := COALESCE(
    (SELECT median FROM public.personal_baselines WHERE user_id = v_user AND metric = 'resting_hr' AND window_days = 30),
    51
  );
  v_is_alc := COALESCE(public.is_alcohol_mode(v_user, public.night_of(p_now)), false);

  -- Cooldown: 90 min minimum after any lights-off; within same 12h night, re-arm only if >= 20 awake mins intervened
  IF c.last_fired_at IS NOT NULL THEN
    IF c.last_fired_at > p_now - interval '90 minutes' THEN
      v_can_rearm := false;
    ELSIF c.last_fired_at > p_now - interval '12 hours' THEN
      SELECT count(*)::int INTO v_awake_since_fire
        FROM (
          SELECT date_trunc('minute', recorded_at) AS mi, avg(heart_rate) AS m_hr
            FROM public.realtime_health
           WHERE user_id = v_user
             AND recorded_at > c.last_fired_at
             AND recorded_at <= p_now
             AND source IS DISTINCT FROM 'whoop_ble_backfill'
             AND heart_rate BETWEEN 35 AND 220
           GROUP BY 1
        ) aw
       WHERE aw.m_hr > v_rhr + 20;
      v_can_rearm := (v_awake_since_fire >= 20);
    END IF;
  END IF;

  WITH mins AS (
    SELECT date_trunc('minute', recorded_at) AS m_ts,
           count(*)::int AS n_rows,
           count(*) FILTER (WHERE source IS DISTINCT FROM 'whoop_ble_backfill')::int AS live_rows,
           avg(heart_rate)::numeric AS hr,
           coalesce(stddev_pop(heart_rate), 0)::numeric AS sd,
           avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int)::numeric AS rr_f
      FROM public.realtime_health
     WHERE user_id = v_user
       AND recorded_at >= p_now - interval '3 hours'
       AND recorded_at <= p_now
       AND heart_rate BETWEEN 35 AND 220
     GROUP BY 1
  )
  SELECT
    count(*) FILTER (WHERE m_ts > p_now - interval '12 minutes')::int,
    COALESCE(sum(live_rows) FILTER (WHERE m_ts > p_now - interval '12 minutes'), 0)::int,
    COALESCE(sum(n_rows) FILTER (WHERE m_ts > p_now - interval '12 minutes'), 0)::int,
    round(avg(hr) FILTER (WHERE m_ts > p_now - interval '12 minutes'), 1),
    round(avg(sd) FILTER (WHERE m_ts > p_now - interval '12 minutes'), 2),
    round(avg(rr_f) FILTER (WHERE m_ts > p_now - interval '12 minutes'), 3),
    count(*) FILTER (WHERE m_ts > p_now - interval '12 minutes' AND rr_f >= 0.72)::int,
    count(*) FILTER (WHERE m_ts > p_now - interval '12 minutes' AND sd > 3.6)::int,
    round(avg(hr) FILTER (WHERE m_ts <= p_now - interval '15 minutes'), 1),
    round((percentile_cont(0.75) WITHIN GROUP (ORDER BY hr) FILTER (WHERE m_ts <= p_now - interval '15 minutes'))::numeric, 1)
  INTO v_n12, v_live12, v_rows12, v_hr12, v_sd12, v_rr12, v_hi_rr, v_noisy, v_pre_hr, v_pre_p75
  FROM mins;

  v_bio_pass := (
    v_can_rearm
    AND COALESCE(v_n12, 0) >= 10
    AND COALESCE(v_rows12, 0) >= 300
    AND COALESCE(v_live12, 0) >= 0.80 * GREATEST(COALESCE(v_rows12, 1), 1)
    AND COALESCE(v_rr12, 0) >= 0.85
    AND COALESCE(v_hi_rr, 0) >= 10
    AND COALESCE(v_sd12, 99) <= 2.55
    AND COALESCE(v_noisy, 99) <= 1
    AND COALESCE(v_hr12, 999) <= v_rhr + CASE WHEN v_is_alc THEN 24 ELSE 15 END
    AND (v_pre_hr IS NULL
         OR v_hr12 <= v_pre_hr - 4
         OR (v_hr12 <= v_rhr + CASE WHEN v_is_alc THEN 16 ELSE 8 END
             AND v_sd12 <= 1.95
             AND v_rr12 >= 0.90
             AND (v_pre_p75 IS NULL OR v_hr12 <= v_pre_p75 - 2.5)))
  );

  v_status := CASE
    WHEN v_bio_pass THEN 'Sleep confirmed — turning all Hue lights off'
    WHEN NOT v_can_rearm AND c.last_fired_at IS NOT NULL THEN 'Lights turned off at ' || to_char(c.last_fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')
    ELSE 'Armed · all lights turn off once asleep (12m HR+RR lock)'
  END;

  RETURN jsonb_build_object(
    'should_turn_off', v_bio_pass,
    'trigger_kind', CASE WHEN v_bio_pass THEN 'sleep_onset' END,
    'onset_at', CASE WHEN v_bio_pass THEN p_now - interval '11 minutes' END,
    'hr_12m', v_hr12,
    'sd_12m', v_sd12,
    'rr_frac_12m', v_rr12,
    'enabled', true,
    'override_active', false,
    'live_stream', true,
    'last_fired_label', CASE WHEN c.last_fired_at IS NOT NULL THEN to_char(c.last_fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI') END,
    'status_line', v_status
  );
END;
$function$;

-- ── 9. Updated strain PPG confidence, illness CUSUM, health recompute, life & energy_read ─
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

  -- v261: record wrist-PPG beat-lock confidence & occluded/frozen effort minutes on workout/high-intensity days
  WITH wk_win AS (
    SELECT started_at, COALESCE(ended_at, started_at + interval '45 minutes') AS ended_at
    FROM public.workout_sessions
    WHERE user_id = p_user_id
      AND (started_at AT TIME ZONE 'Europe/Berlin')::date = p_date
  ),
  eff AS (
    SELECT date_trunc('minute', r.recorded_at) AS mi,
           count(*)::int AS rows,
           avg(r.heart_rate)::numeric AS hr,
           coalesce(stddev_pop(r.heart_rate), 0)::numeric AS sd,
           count(DISTINCT r.heart_rate)::int AS uniq_hr,
           avg((r.rr_intervals IS NOT NULL AND cardinality(r.rr_intervals) > 0)::int)::numeric AS rr_f,
           EXISTS (SELECT 1 FROM wk_win w WHERE r.recorded_at BETWEEN w.started_at AND w.ended_at) AS in_wk
    FROM public.realtime_health r
    WHERE r.user_id = p_user_id
      AND r.recorded_at >= (p_date::timestamp AT TIME ZONE 'Europe/Berlin')
      AND r.recorded_at <  ((p_date + 1)::timestamp AT TIME ZONE 'Europe/Berlin')
      AND r.heart_rate BETWEEN 35 AND 230
    GROUP BY 1, 7
  ),
  agg_eff AS (
    SELECT count(*) FILTER (WHERE in_wk AND hr >= 98)::int AS act_m,
           count(*) FILTER (WHERE in_wk AND hr >= 98 AND (rr_f < 0.10 OR (rows >= 50 AND (sd = 0 OR uniq_hr <= 1))))::int AS occ_m,
           count(*) FILTER (WHERE in_wk AND hr >= 98 AND rows >= 50 AND (sd = 0 OR uniq_hr <= 1))::int AS frz_m,
           COALESCE(avg(rr_f) FILTER (WHERE in_wk AND hr >= 98), 1.0)::numeric AS rr_act
    FROM eff
  )
  UPDATE public.health_metrics hm
     SET strain_occluded_min = CASE WHEN a.act_m < 4 THEN 0 ELSE a.occ_m END,
         strain_ppg_confidence = CASE
           WHEN a.act_m < 4 THEN NULL
           ELSE round(GREATEST(0.10, LEAST(1.00,
             0.55 * LEAST(1.0, a.rr_act / 0.45)
             + 0.45 * (1.0 - LEAST(1.0, (a.frz_m::numeric + 0.5 * a.occ_m::numeric) / GREATEST(a.act_m, 1)))
           ))::numeric, 2)
         END
    FROM agg_eff a
   WHERE hm.user_id = p_user_id AND hm.metric_date = p_date;
END;$function$;

CREATE OR REPLACE FUNCTION public.illness_cusum_ensemble(p_user_id uuid, p_date date)
 RETURNS TABLE(tier text, score numeric, signals jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  k numeric := 0.7; h numeric := 4.5;
  min_n constant int := 8;
  gap_reset constant int := 3;
  d date; row_hm record; bl record; z numeric; w numeric;
  s_rhr numeric:=0; s_rmssd numeric:=0; s_resp numeric:=0; s_pnn numeric:=0; s_skin numeric:=0;
  p_rhr int:=0; p_rmssd int:=0; p_skin int:=0;
  a_rhr boolean:=false; a_rmssd boolean:=false; a_resp boolean:=false; a_pnn boolean:=false; a_skin boolean:=false;
  skin_mand boolean:=false; is_conf_alc boolean; is_quiet_eve boolean; gap int:=0; last_present boolean:=false;
  mand_alarms int; mand_persist int; bonus_alarms int; n_eps int;
  v_tier text; v_score numeric; v_sig jsonb; v_note text;
  v_resp_ok boolean; v_temp_ok boolean;
  v_consec_hi int := 0;
  v_last_zr numeric := 0; v_last_zh numeric := 0;
BEGIN
  FOR d IN SELECT generate_series(p_date - 15, p_date, '1 day')::date LOOP
    SELECT hm.resting_hr, hm.hrv_avg, hm.respiratory_rate, hm.pnn50_avg, hm.skin_temp,
           COALESCE(hm.alcohol_impact, 0) AS alc,
           dn.label AS dn_lbl, dn.label_source AS dn_src, COALESCE(dn.peak, 0) AS dn_peak,
           na.resp_clean, na.temp_real
      INTO row_hm
    FROM public.health_metrics hm
    LEFT JOIN public.drink_nights dn ON dn.user_id = hm.user_id AND dn.night = hm.metric_date
    LEFT JOIN public.night_assessments_v250 na ON na.user_id = hm.user_id AND na.metric_date = hm.metric_date
    WHERE hm.user_id = p_user_id AND hm.metric_date = d
      AND COALESCE(hm.excluded, false) = false
      AND hm.sleep_complete IS TRUE;

    last_present := FOUND AND (COALESCE(row_hm.resting_hr, 0) > 0 OR COALESCE(row_hm.hrv_avg, 0) > 0);
    IF NOT last_present THEN
      gap := gap + 1;
      IF gap >= gap_reset THEN
        s_rhr:=0; s_rmssd:=0; s_resp:=0; s_pnn:=0; s_skin:=0; p_rhr:=0; p_rmssd:=0; p_skin:=0; v_consec_hi:=0;
      END IF;
      CONTINUE;
    END IF;
    gap := 0;

    a_rhr:=false; a_rmssd:=false; a_resp:=false; a_pnn:=false; a_skin:=false;
    v_last_zr := 0; v_last_zh := 0;

    -- v250: bounded CUSUM with fast baseline-rebound decay; never blinded on passive alcohol guesses.
    -- Single-night confirmed drinking is attenuated to 0.25 unless preceded by quiet-evening elevation.
    is_conf_alc := row_hm.dn_lbl = 'drinking' AND row_hm.dn_src IN ('breath', 'fabi', 'tap');
    is_quiet_eve := COALESCE(row_hm.dn_peak, 0) < 55;
    w := CASE
      WHEN is_conf_alc AND v_consec_hi = 0 THEN 0.25
      WHEN row_hm.alc >= 1 AND NOT is_quiet_eve AND v_consec_hi = 0 THEN 0.45
      ELSE 1.0
    END;

    SELECT * INTO bl FROM public.health_signal_baseline(p_user_id, 'resting_hr', d, 30, 0);
    IF bl.n >= min_n AND row_hm.resting_hr > 0 THEN
      v_last_zr := LEAST(4.5, GREATEST(-2.0, (row_hm.resting_hr - bl.med) / GREATEST(COALESCE(bl.rsd, 1.5), 1.5)));
      z := w * v_last_zr;
      IF v_last_zr <= 0.6 THEN
        s_rhr := GREATEST(0, s_rhr * 0.30 - k);
      ELSE
        s_rhr := LEAST(10.0, GREATEST(0, s_rhr + z - k));
      END IF;
      a_rhr := s_rhr > h AND v_last_zr >= 1.2;
      IF (row_hm.resting_hr - bl.med) >= 3.0 AND is_quiet_eve THEN
        v_consec_hi := v_consec_hi + 1;
      ELSIF (row_hm.resting_hr - bl.med) < 2.5 THEN
        v_consec_hi := 0;
      END IF;
    END IF;

    SELECT * INTO bl FROM public.health_signal_baseline(p_user_id, 'hrv_avg', d, 30, 0);
    IF bl.n >= min_n AND row_hm.hrv_avg > 0 THEN
      v_last_zh := LEAST(4.5, GREATEST(-2.0, (bl.med - row_hm.hrv_avg) / GREATEST(COALESCE(bl.rsd, 3.0), 3.0)));
      z := w * v_last_zh;
      IF v_last_zh <= 0.6 THEN
        s_rmssd := GREATEST(0, s_rmssd * 0.30 - k);
      ELSE
        s_rmssd := LEAST(10.0, GREATEST(0, s_rmssd + z - k));
      END IF;
      a_rmssd := s_rmssd > h AND v_last_zh >= 1.2;
    END IF;

    -- Only feed skin_temp when backed by real multi-event sensor data (never metadata collisions).
    v_temp_ok := COALESCE(row_hm.temp_real, false) AND row_hm.skin_temp BETWEEN 28 AND 39;
    skin_mand := false;
    IF v_temp_ok THEN
      SELECT * INTO bl FROM public.health_signal_baseline(p_user_id, 'skin_temp', d, 30, 0);
      IF bl.rsd IS NOT NULL AND bl.n >= min_n AND bl.rsd <= 0.5 THEN
        skin_mand := true;
        z := LEAST(4.5, GREATEST(-2.0, (row_hm.skin_temp - bl.med) / GREATEST(bl.rsd, 0.15)));
        s_skin := CASE WHEN z <= 0.6 THEN GREATEST(0, s_skin * 0.30 - k) ELSE LEAST(10.0, GREATEST(0, s_skin + z - k)) END;
        a_skin := s_skin > h AND z >= 1.2;
      END IF;
    END IF;

    -- Skip stuck respiratory rate constants.
    v_resp_ok := COALESCE(row_hm.resp_clean, row_hm.respiratory_rate BETWEEN 12 AND 22)
                 AND row_hm.respiratory_rate BETWEEN 10 AND 24;
    IF v_resp_ok THEN
      SELECT * INTO bl FROM public.health_signal_baseline(p_user_id, 'respiratory_rate', d, 74, 14);
      IF bl.n >= min_n THEN
        z := w * LEAST(4.5, GREATEST(-2.0, (row_hm.respiratory_rate - bl.med) / GREATEST(COALESCE(bl.rsd, 0.6), 0.6)));
        s_resp := CASE WHEN z <= 0.6 THEN GREATEST(0, s_resp * 0.30 - k) ELSE LEAST(10.0, GREATEST(0, s_resp + z - k)) END;
        a_resp := s_resp > h;
      END IF;
    END IF;

    SELECT * INTO bl FROM public.health_signal_baseline(p_user_id, 'pnn50_avg', d, 30, 0);
    IF bl.n >= min_n AND row_hm.pnn50_avg > 0 THEN
      z := w * LEAST(4.5, GREATEST(-2.0, (bl.med - row_hm.pnn50_avg) / GREATEST(COALESCE(bl.rsd, 2.0), 2.0)));
      s_pnn := CASE WHEN z <= 0.6 THEN GREATEST(0, s_pnn * 0.30 - k) ELSE LEAST(10.0, GREATEST(0, s_pnn + z - k)) END;
      a_pnn := s_pnn > h;
    END IF;

    p_rhr   := CASE WHEN a_rhr   THEN p_rhr + 1   ELSE 0 END;
    p_rmssd := CASE WHEN a_rmssd THEN p_rmssd + 1 ELSE 0 END;
    p_skin  := CASE WHEN a_skin  THEN p_skin + 1  ELSE 0 END;
  END LOOP;

  SELECT count(*)::int INTO n_eps FROM public.illness_ground_truth_labels WHERE user_id = p_user_id;

  IF NOT last_present THEN
    v_tier := NULL; v_score := NULL;
    v_sig := jsonb_build_object('no_data', true, 'tuning', 'v250: no complete night');
    v_note := 'No usable night: nothing to score.';
  ELSE
    mand_alarms  := a_rhr::int + a_rmssd::int + CASE WHEN skin_mand THEN a_skin::int ELSE 0 END;
    bonus_alarms := a_pnn::int + a_resp::int;
    mand_persist := GREATEST(CASE WHEN a_rhr THEN p_rhr ELSE 0 END,
                             CASE WHEN a_rmssd THEN p_rmssd ELSE 0 END,
                             CASE WHEN a_skin AND skin_mand THEN p_skin ELSE 0 END);
    v_score := round(LEAST(100, 100 * (s_rhr + s_rmssd + s_skin) / (CASE WHEN skin_mand THEN 3 ELSE 2 END * h * 1.6)), 1);
    -- Never stay red/yellow once today's night has fully returned to baseline (both z < 1.0).
    IF v_last_zr < 1.0 AND v_last_zh < 1.0 THEN
      v_tier := 'green';
      v_score := LEAST(v_score, 22.0);
    ELSIF (mand_alarms >= 2 AND v_consec_hi >= 2) OR (mand_alarms >= 2 AND mand_persist >= 2) OR (v_consec_hi >= 2 AND v_score >= 60) THEN
      v_tier := 'red';
    ELSIF mand_alarms >= 1 OR (v_consec_hi >= 2 AND v_score >= 30) OR (v_consec_hi >= 1 AND v_score >= 48) OR (mand_alarms + bonus_alarms >= 2) THEN
      v_tier := 'yellow';
    ELSE
      v_tier := 'green';
    END IF;
    v_sig := jsonb_build_object(
      'cusum', jsonb_build_object('rhr', round(s_rhr, 2), 'rmssd', round(s_rmssd, 2), 'skin_temp', round(s_skin, 2),
                                  'resp', round(s_resp, 2), 'pnn50', round(s_pnn, 2)),
      'alarms', jsonb_build_object('rhr', a_rhr, 'rmssd', a_rmssd, 'skin_temp', a_skin, 'resp', a_resp, 'pnn50', a_pnn),
      'skin_temp_mandatory', skin_mand,
      'confirmed_alcohol_night', is_conf_alc,
      'quiet_evening', is_quiet_eve,
      'consec_quiet_hi', v_consec_hi,
      'mandatory_alarms', mand_alarms,
      'persistence', mand_persist,
      'tuning', 'v250: de-polluted baseline, decoupled from passive alcohol, stuck-RR/fake-temp guarded'
    );
    v_note := format('n=%s labeled episodes; directional only (heart signals cannot split cold vs hangover without temp/symptoms)', n_eps);
  END IF;

  UPDATE public.health_metrics
     SET illness_v2_score = v_score,
         illness_v2_tier  = v_tier,
         illness_v2_note  = v_note,
         illness_v2_signals = v_sig
   WHERE user_id = p_user_id AND metric_date = p_date;

  tier := v_tier; score := v_score; signals := v_sig; RETURN NEXT;
END;
$function$;

CREATE OR REPLACE FUNCTION public.recompute_health_metrics(p_user_id uuid, p_target_date date DEFAULT NULL::date)
 RETURNS health_metrics
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  target_date         date;
  berlin_today        date := (now() AT TIME ZONE 'Europe/Berlin')::date;
  w_from              timestamptz;
  w_to                timestamptz;
  v_nrows             bigint;
  v_max_created       timestamptz;
  v_mark              record;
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
  v_lt                record;
  v_rec_v261          numeric;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id THEN
    RETURN NULL;
  END IF;

  PERFORM set_config('lucid.server_write', 'on', true);
  target_date := COALESCE(p_target_date, berlin_today);

  IF NOT pg_try_advisory_xact_lock(hashtext('recompute_hm'), hashtext(p_user_id::text || ':' || target_date::text)) THEN
    SELECT * INTO result_row FROM public.health_metrics
    WHERE user_id = p_user_id AND metric_date = target_date;
    RETURN result_row;
  END IF;

  is_alcohol := public.drinking_flagged_night(p_user_id, target_date)
                OR COALESCE(public.detect_overnight_alcohol(p_user_id, target_date), false);

  w_from := ((target_date - 1)::text || ' 18:00:00')::timestamp AT TIME ZONE 'Europe/Berlin';
  w_to   := (target_date::text       || ' 14:00:00')::timestamp AT TIME ZONE 'Europe/Berlin';

  SELECT count(*), max(created_at)
    INTO v_nrows, v_max_created
    FROM public.realtime_health
   WHERE user_id = p_user_id
     AND recorded_at >= w_from AND recorded_at < w_to;

  SELECT * INTO result_row FROM public.health_metrics
   WHERE user_id = p_user_id AND metric_date = target_date;

  SELECT * INTO v_mark FROM public.night_recompute_marks
   WHERE user_id = p_user_id AND metric_date = target_date;

  IF result_row.metric_date IS NOT NULL
     AND result_row.sleep_complete IS TRUE
     AND result_row.dfa_alpha1_avg IS NOT NULL
     AND v_mark.metric_date IS NOT NULL
     AND v_mark.night_rows = v_nrows
     AND v_mark.max_created_at IS NOT DISTINCT FROM v_max_created
     AND v_mark.is_alcohol = is_alcohol
     AND EXISTS (
       SELECT 1 FROM public.sleep_stage_segments_cache c
        WHERE c.user_id = p_user_id AND c.metric_date = target_date
          AND c.deep_min IS NOT DISTINCT FROM result_row.deep_sleep_min
          AND c.awake_min IS NOT DISTINCT FROM result_row.awake_min
     ) THEN
    RETURN result_row;
  END IF;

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
       AND target_date >= berlin_today - 4 THEN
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

    DELETE FROM public.sleep_stage_segments_cache WHERE user_id = p_user_id AND metric_date = target_date;
    BEGIN PERFORM public.stamp_sleep_stages(p_user_id, target_date); EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN PERFORM public.recompute_life_history(p_user_id, target_date, berlin_today); EXCEPTION WHEN OTHERS THEN NULL; END;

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

  -- Compute post-wake frontier RR metrics BEFORE nightly_autonomic & assess_night_v250 when waking after 06:45 CET
  IF ok AND target_date >= berlin_today - 3 THEN
    IF NOT EXISTS (SELECT 1 FROM public.dfa_nocturnal_nightly d WHERE d.user_id = p_user_id AND d.night_date = target_date) THEN
      BEGIN PERFORM public.compute_dfa_nocturnal_night(p_user_id, target_date, 'Europe/Berlin'); EXCEPTION WHEN OTHERS THEN NULL; END;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.autonomic_reflex_nightly a WHERE a.user_id = p_user_id AND a.night_date = target_date) THEN
      BEGIN PERFORM public.compute_prsa_night(p_user_id, target_date, 'Europe/Berlin'); EXCEPTION WHEN OTHERS THEN NULL; END;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.hr_fragmentation_nightly f WHERE f.user_id = p_user_id AND f.night_date = target_date) THEN
      BEGIN PERFORM public.compute_hr_fragmentation_night(p_user_id, target_date, 'Europe/Berlin'); EXCEPTION WHEN OTHERS THEN NULL; END;
    END IF;
  END IF;

  SELECT * INTO na FROM public.nightly_autonomic(p_user_id, target_date);
  UPDATE public.health_metrics SET
    respiratory_rate = na.o_resp, sdnn_avg = na.o_sdnn, pnn50_avg = na.o_pnn50, dfa_alpha1_avg = na.o_dfa,
    poincare_sd1 = na.o_sd1, poincare_sd2 = na.o_sd2, poincare_ratio = na.o_sd_ratio, nocturnal_hr_dip = na.o_hr_dip,
    sleep_debt_hours = na.o_debt_h, vo2max_estimate = na.o_vo2,
    cognitive_capacity_score = na.o_cog, cognitive_label = na.o_cog_label
  WHERE user_id = p_user_id AND metric_date = target_date;

  BEGIN PERFORM public.stamp_sleep_stages(p_user_id, target_date); EXCEPTION WHEN OTHERS THEN NULL; END;
  BEGIN PERFORM public.clean_daytime_sleep_stages(p_user_id, target_date - 1, target_date); EXCEPTION WHEN OTHERS THEN NULL; END;
  BEGIN PERFORM public.sleep_stage_segments(p_user_id, target_date); EXCEPTION WHEN OTHERS THEN NULL; END;

  IF ok THEN
    BEGIN
      SELECT * INTO v_lt FROM public.compute_nightly_hrv_lt(
        p_user_id,
        COALESCE(q.o_start_used, win.o_sleep_start),
        COALESCE(q.o_end_used, win.o_sleep_end)
      );
      v_rec_v261 := public.compute_recovery_score_v261(
        p_user_id,
        COALESCE(v_lt.hrv_lt_ms, win.o_hrv_avg),
        win.o_resting_hr,
        s_score,
        target_date
      );
      UPDATE public.health_metrics
         SET hrv_clean_lt = v_lt.hrv_lt_ms,
             recovery_score_v261_shadow = v_rec_v261
       WHERE user_id = p_user_id AND metric_date = target_date;
      PERFORM public.compute_load_metrics(p_user_id, target_date);
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'v261 shadow metrics failed for %: %', target_date, SQLERRM;
    END;
  END IF;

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

  BEGIN
    PERFORM public.recompute_life_history(p_user_id, target_date, berlin_today);
  EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'v259 life recompute failed for %: %', target_date, SQLERRM;
  END;

  IF ok AND (now() >= w_to OR EXISTS (
    SELECT 1 FROM public.smart_wake_sessions s
     WHERE s.user_id = p_user_id
       AND s.armed_at >= w_from - interval '6 hours'
       AND s.armed_at < w_to
       AND s.status IN ('done', 'fired', 'cancelled')
  )) THEN
    INSERT INTO public.night_recompute_marks (user_id, metric_date, night_rows, max_created_at, is_alcohol, recomputed_at)
    VALUES (p_user_id, target_date, v_nrows, v_max_created, is_alcohol, now())
    ON CONFLICT (user_id, metric_date) DO UPDATE SET
      night_rows = EXCLUDED.night_rows,
      max_created_at = EXCLUDED.max_created_at,
      is_alcohol = EXCLUDED.is_alcohol,
      recomputed_at = now();
  END IF;

  SELECT * INTO result_row FROM public.health_metrics
  WHERE user_id = p_user_id AND metric_date = target_date;
  RETURN result_row;
END;
$function$;

CREATE OR REPLACE FUNCTION public.recompute_life_history(p_user_id uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_t0 timestamptz := clock_timestamp();
  v_first date;
  v_today date := (now() AT TIME ZONE 'Europe/Berlin')::date;
  v_start date;
  v_end date;
  v_prev public.life_state_daily;
  v_base_need numeric := 8.04;
  v_debt_fast numeric := 0;
  v_debt_slow numeric := 0;
  v_auto_f7 numeric := 0;
  v_auto_c28 numeric := 0;
  v_atl7 numeric := 8.0;
  v_ctl28 numeric := 8.0;
  v_alc_hang numeric := 0;
  v_miss_streak int := 0;
  r record;
  v_era text;
  v_flags text[];
  v_tech_gap boolean;
  v_no_sleep boolean;
  v_split boolean;
  v_valid_auto boolean;
  v_valid_hrv boolean;
  v_valid_sleep boolean;
  v_obs_sleep numeric;
  v_alc_conf boolean;
  v_alc_like boolean;
  v_ill boolean;
  v_clean boolean;
  v_n28 int; v_nall int;
  v_rhr7 numeric; v_rhr7_mad numeric;
  v_rhr28 numeric; v_rhr28_mad numeric;
  v_rhr90 numeric; v_rhr90_mad numeric;
  v_rhr365 numeric; v_rhr365_mad numeric;
  v_rhr_all numeric; v_rhr_all_mad numeric;
  v_rhr_healthy numeric;
  v_lh7 numeric; v_lh7_mad numeric;
  v_lh28 numeric; v_lh28_mad numeric;
  v_lh90 numeric; v_lh90_mad numeric;
  v_lh365 numeric; v_lh365_mad numeric;
  v_lh_all numeric; v_lh_all_mad numeric;
  v_lh_healthy numeric;
  v_hab_wake numeric;
  v_avg_onset7 numeric;
  v_scatter7 numeric;
  v_shocks7 int;
  v_cog7 numeric;
  v_onset_unw numeric;
  v_rhr_drift_z numeric;
  v_hrv_drift_z numeric;
  v_chronic_pts numeric;
  v_w_debt_pts numeric;
  v_w_clock_pts numeric;
  v_w_allo_pts numeric;
  v_week_pts numeric;
  v_zr numeric; v_zh numeric;
  v_raw_auto_z numeric; v_acute_auto_z numeric;
  v_shortfall_h numeric; v_wake_disrupt_pts numeric; v_late_bed_pts numeric;
  v_clean_strain numeric; v_yest_strain numeric; v_peak_strain numeric;
  v_acute_strain_pts numeric;
  v_palc numeric; v_alc_res_pts numeric;
  v_acute_auto_pts numeric; v_acute_sleep_pts numeric; v_acute_pts numeric;
  v_acute_alc_share numeric; v_acute_nonalc numeric;
  v_def_tot numeric;
  v_score_bio int; v_score_final int;
  v_conf numeric; v_uncert int;
  v_ac_pct int; v_wk_pct int; v_ch_pct int;
  v_status_word text; v_vtag text; v_headline text; v_causeline text; v_note text;
  v_eff_sleep numeric; v_diff numeric; v_cog_unit numeric;
  v_days int := 0;
  v_lnh7_mean numeric;
  v_lnh_base_sd numeric;
  v_swc numeric;
  v_swc_ratio numeric;
  v_rhr7_mean numeric;
  v_life_v261 int;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id THEN
    RETURN jsonb_build_object('error', 'forbidden');
  END IF;

  SELECT mu INTO v_base_need FROM public.personal_priors
   WHERE user_id = p_user_id AND param = 'optimal_sleep_hours';
  v_base_need := round(COALESCE(v_base_need, 8.04)::numeric, 2);

  SELECT LEAST(
    (SELECT min(metric_date) FROM public.health_metrics WHERE user_id = p_user_id),
    (SELECT min(workout_date) FROM public.health_workouts WHERE user_id = p_user_id)
  ) INTO v_first;

  IF v_first IS NULL THEN
    RETURN jsonb_build_object('days_processed', 0, 'reason', 'no_history');
  END IF;

  v_end := COALESCE(p_to, v_today);
  v_start := GREATEST(v_first, COALESCE(p_from, v_first));

  -- Seed carry-over reservoirs from v_start - 1 when running incrementally; fall back to full replay if missing.
  IF v_start > v_first THEN
    SELECT * INTO v_prev FROM public.life_state_daily
     WHERE user_id = p_user_id AND metric_date = v_start - 1;
    IF NOT FOUND THEN
      v_start := v_first;
    ELSE
      v_debt_fast := COALESCE(v_prev.debt_fast_h, 0);
      v_debt_slow := COALESCE(v_prev.debt_slow_h, 0);
      v_auto_f7   := COALESCE(v_prev.auto_fatigue_7d, 0);
      v_auto_c28  := COALESCE(v_prev.auto_chronic_28d, 0);
      v_atl7      := COALESCE(v_prev.strain_atl_7d, 8.0);
      v_ctl28     := COALESCE(v_prev.strain_ctl_28d, 8.0);
      v_alc_hang  := COALESCE(v_prev.alc_hangover_state, 0);
    END IF;
  END IF;

  FOR r IN
    WITH cal AS (
      SELECT g::date AS d FROM generate_series(v_start, v_end, interval '1 day') g
    ),
    wk AS (
      SELECT d, sum(dur_min)::numeric AS wk_min, sum(kcal)::numeric AS wk_kcal, count(*)::int AS wk_cnt
      FROM (
        SELECT workout_date AS d, COALESCE(duration_min, 0)::numeric AS dur_min, COALESCE(energy_burned, 0)::numeric AS kcal
        FROM public.health_workouts WHERE user_id = p_user_id AND workout_date BETWEEN v_start AND v_end
        UNION ALL
        SELECT (started_at AT TIME ZONE 'Europe/Berlin')::date AS d, COALESCE(duration_sec, 0)/60.0, COALESCE(kcal, 0)::numeric
        FROM public.workout_sessions WHERE user_id = p_user_id AND (started_at AT TIME ZONE 'Europe/Berlin')::date BETWEEN v_start AND v_end
      ) u GROUP BY 1
    ),
    rd AS (
      SELECT (recorded_at AT TIME ZONE 'Europe/Berlin')::date AS d, round(count(*)/60.0, 1) AS ride_min
      FROM public.ride_telemetry
      WHERE (recorded_at AT TIME ZONE 'Europe/Berlin')::date BETWEEN v_start AND v_end
      GROUP BY 1
    ),
    pc AS (
      SELECT (started_at AT TIME ZONE 'Europe/Berlin')::date AS d,
             round(sum(extract(epoch FROM (COALESCE(ended_at, started_at) - started_at)))/60.0)::int AS pc_min
      FROM public.pc_activity
      WHERE user_id = p_user_id AND (started_at AT TIME ZONE 'Europe/Berlin')::date BETWEEN v_start AND v_end
      GROUP BY 1
    ),
    tsk AS (
      SELECT (completed_at AT TIME ZONE 'Europe/Berlin')::date AS d, count(*)::int AS tasks_done
      FROM public.tasks
      WHERE user_id = p_user_id AND completed_at IS NOT NULL
        AND (completed_at AT TIME ZONE 'Europe/Berlin')::date BETWEEN v_start AND v_end
      GROUP BY 1
    ),
    dmp AS (
      SELECT (created_at AT TIME ZONE 'Europe/Berlin')::date AS d, count(*)::int AS dumps_cnt
      FROM public.brain_dumps
      WHERE user_id = p_user_id AND (created_at AT TIME ZONE 'Europe/Berlin')::date BETWEEN v_start AND v_end
      GROUP BY 1
    ),
    fd AS (
      SELECT (captured_at AT TIME ZONE 'Europe/Berlin')::date AS d, count(*)::int AS meals_cnt
      FROM public.food_entries
      WHERE user_id = p_user_id AND (captured_at AT TIME ZONE 'Europe/Berlin')::date BETWEEN v_start AND v_end
      GROUP BY 1
    ),
    fc AS (
      SELECT DISTINCT ON ((at AT TIME ZONE 'Europe/Berlin')::date)
             (at AT TIME ZONE 'Europe/Berlin')::date AS d,
             energy::smallint AS latest_energy
      FROM public.felt_checkins
      WHERE user_id = p_user_id AND (at AT TIME ZONE 'Europe/Berlin')::date BETWEEN v_start AND v_end
      ORDER BY (at AT TIME ZONE 'Europe/Berlin')::date, at DESC
    )
    SELECT c.d,
           hm.source,
           hm.resting_hr AS rhr,
           hm.hrv_avg::numeric AS hrv,
           hm.sleep_hours::numeric AS sleep_h,
           hm.recovery_score::numeric AS recovery,
           hm.strain_score::numeric AS strain,
           hm.awake_min,
           hm.sleep_efficiency_pct,
           hm.sleep_complete,
           hm.night_data,
           COALESCE(hm.excluded, false) AS excluded,
           hm.alcohol_impact::numeric AS alc_impact,
           extract(epoch FROM (hm.sleep_start AT TIME ZONE 'Europe/Berlin')::time)/3600.0 AS onset_h,
           extract(epoch FROM (hm.sleep_end AT TIME ZONE 'Europe/Berlin')::time)/3600.0 AS wake_h,
           dn.label AS dn_label,
           dn.label_source AS dn_source,
           na.verdict AS na_verdict,
           na.passive_verdict AS na_passive,
           na.p_alcohol::numeric AS p_alc,
           CASE WHEN sw.fired_at IS NOT NULL AND hm.sleep_end > sw.fired_at + interval '25 minutes'
                THEN round((extract(epoch FROM (hm.sleep_end - sw.fired_at))/3600.0)::numeric, 2)
                ELSE 0 END AS post_alm_h,
           COALESCE(wk.wk_kcal, 0) AS wk_kcal,
           COALESCE(wk.wk_cnt, 0) AS wk_cnt,
           COALESCE(rd.ride_min, 0) AS ride_min,
           COALESCE(pc.pc_min, 0) AS pc_min,
           COALESCE(tsk.tasks_done, 0) AS tasks_done,
           COALESCE(dmp.dumps_cnt, 0) AS dumps_cnt,
           COALESCE(fd.meals_cnt, 0) AS meals_cnt,
           fc.latest_energy AS min_energy,
           EXISTS (SELECT 1 FROM public.illness_ground_truth_labels ig WHERE ig.user_id = p_user_id AND ig.episode_date = c.d) AS is_sick_gt,
           EXISTS (SELECT 1 FROM public.recovery_events re WHERE re.user_id = p_user_id AND c.d >= re.started_on AND c.d < re.started_on + re.taper_days) AS in_rec_event
    FROM cal c
    LEFT JOIN public.health_metrics hm ON hm.user_id = p_user_id AND hm.metric_date = c.d
    LEFT JOIN public.drink_nights dn ON dn.user_id = p_user_id AND dn.night = c.d
    LEFT JOIN public.night_assessments_v250 na ON na.user_id = p_user_id AND na.metric_date = c.d
    LEFT JOIN LATERAL (
      SELECT s.fired_at
      FROM public.smart_wake_sessions s
      WHERE s.user_id = p_user_id
        AND ((COALESCE(s.sleep_onset_at, s.armed_at + interval '6 hours') AT TIME ZONE 'Europe/Berlin') + interval '5 hours')::date = c.d
      ORDER BY s.armed_at DESC LIMIT 1
    ) sw ON true
    LEFT JOIN wk ON wk.d = c.d
    LEFT JOIN rd ON rd.d = c.d
    LEFT JOIN pc ON pc.d = c.d
    LEFT JOIN tsk ON tsk.d = c.d
    LEFT JOIN dmp ON dmp.d = c.d
    LEFT JOIN fd ON fd.d = c.d
    LEFT JOIN fc ON fc.d = c.d
    ORDER BY c.d ASC
  LOOP
    v_era := CASE
      WHEN r.source = 'whoop_backfill' THEN 'whoop_export'
      WHEN r.source = 'apple_health'   THEN 'apple_health'
      WHEN r.source IS NOT NULL        THEN 'whoop_ble'
      WHEN r.wk_cnt > 0                THEN 'workout_only'
      ELSE 'missing'
    END;

    v_flags := '{}';
    v_tech_gap := COALESCE((r.sleep_complete IS FALSE) OR (r.night_data = 'technical_gap'), false);
    v_no_sleep := COALESCE((NOT v_tech_gap) AND (r.night_data = 'no_sleep_found'), false);
    IF r.source IS NULL AND r.wk_cnt = 0 THEN v_flags := array_append(v_flags, 'no_device_data'); END IF;
    IF r.excluded THEN v_flags := array_append(v_flags, 'excluded'); END IF;
    IF v_tech_gap THEN v_flags := array_append(v_flags, 'incomplete_sleep'); END IF;
    IF COALESCE(r.sleep_h > 0 AND r.awake_min IS NOT NULL AND (r.awake_min::numeric / (r.sleep_h * 60.0 + r.awake_min)) >= 0.80, false) THEN
      v_flags := array_append(v_flags, 'mostly_awake_corrupt');
    END IF;
    v_split := COALESCE((r.sleep_h >= 9.8 AND (COALESCE(r.awake_min, 0) >= 45 OR r.post_alm_h >= 0.4)) OR r.post_alm_h >= 0.5, false);
    IF v_split THEN v_flags := array_append(v_flags, 'split_or_rebound_sleep'); END IF;
    IF COALESCE(r.strain >= 20.9, false) THEN v_flags := array_append(v_flags, 'strain_pinned_21_corrupt'); END IF;
    IF r.meals_cnt = 0 THEN v_flags := array_append(v_flags, 'food_unlogged_unknown'); END IF;

    v_valid_auto := COALESCE((NOT r.excluded) AND (NOT v_tech_gap) AND (NOT ('mostly_awake_corrupt' = ANY(v_flags)))
                    AND r.rhr IS NOT NULL AND r.rhr BETWEEN 38 AND 85, false);
    v_valid_hrv  := COALESCE(v_valid_auto AND r.hrv IS NOT NULL AND r.hrv BETWEEN 10 AND 150, false);
    v_valid_sleep := COALESCE((NOT r.excluded) AND (NOT v_tech_gap) AND (NOT ('mostly_awake_corrupt' = ANY(v_flags)))
                     AND ((r.sleep_h IS NOT NULL AND r.sleep_h > 0) OR v_no_sleep), false);
    v_obs_sleep := CASE WHEN v_no_sleep THEN 0.0 ELSE r.sleep_h END;

    v_ill := COALESCE(r.is_sick_gt OR r.na_passive = 'off_baseline_likely_illness' OR r.na_verdict = 'label_confirmed_illness', false);
    v_alc_conf := COALESCE(NOT v_ill AND ((r.dn_label = 'drinking' AND r.dn_source IN ('fabi', 'tap', 'breath', 'correction'))
                  OR r.na_verdict IN ('breath_confirmed', 'label_confirmed_alcohol')), false);
    v_alc_like := COALESCE(
      NOT v_ill
      AND NOT (COALESCE(r.dn_label, '') IN ('sober', 'uncertain') AND COALESCE(r.dn_source, '') IN ('fabi', 'tap', 'correction'))
      AND NOT (COALESCE(r.na_verdict, '') IN ('label_confirmed_sober_off_baseline', 'label_confirmed_illness'))
      AND (v_alc_conf OR r.na_passive = 'off_baseline_likely_alcohol' OR r.dn_label = 'drinking'
           OR (COALESCE(r.alc_impact, 0) >= 1 AND v_era = 'whoop_ble')),
      false
    );
    v_clean := COALESCE(v_valid_auto AND (NOT v_alc_like) AND (NOT v_ill) AND (NOT r.in_rec_event), false);

    -- Causal multi-timescale clean baselines within the same sensor era (strictly < r.d)
    WITH cp AS (
      SELECT metric_date, rhr::numeric AS rhr, CASE WHEN hrv > 0 THEN ln(hrv::float8)::numeric END AS lh
      FROM public.life_state_daily
      WHERE user_id = p_user_id AND era = v_era AND metric_date < r.d AND is_clean_baseline IS TRUE
    ),
    ap AS (
      SELECT metric_date, rhr::numeric AS rhr, CASE WHEN hrv > 0 THEN ln(hrv::float8)::numeric END AS lh
      FROM public.life_state_daily
      WHERE user_id = p_user_id AND era = v_era AND metric_date < r.d AND rhr IS NOT NULL
        AND metric_date >= r.d - 90
    )
    SELECT
      (SELECT count(*)::int FROM cp WHERE metric_date >= r.d - 28),
      (SELECT count(*)::int FROM cp),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY rhr) FROM cp WHERE metric_date >= r.d - 7),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY rhr) FROM cp WHERE metric_date >= r.d - 28),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY rhr) FROM cp WHERE metric_date >= r.d - 90),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY rhr) FROM cp WHERE metric_date >= r.d - 365),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY rhr) FROM cp),
      (SELECT percentile_cont(0.40) WITHIN GROUP (ORDER BY rhr) FROM cp WHERE metric_date >= r.d - 180),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY lh) FROM cp WHERE metric_date >= r.d - 7 AND lh IS NOT NULL),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY lh) FROM cp WHERE metric_date >= r.d - 28 AND lh IS NOT NULL),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY lh) FROM cp WHERE metric_date >= r.d - 90 AND lh IS NOT NULL),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY lh) FROM cp WHERE metric_date >= r.d - 365 AND lh IS NOT NULL),
      (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY lh) FROM cp WHERE lh IS NOT NULL),
      (SELECT percentile_cont(0.60) WITHIN GROUP (ORDER BY lh) FROM cp WHERE metric_date >= r.d - 180 AND lh IS NOT NULL)
    INTO v_n28, v_nall, v_rhr7, v_rhr28, v_rhr90, v_rhr365, v_rhr_all, v_rhr_healthy,
         v_lh7, v_lh28, v_lh90, v_lh365, v_lh_all, v_lh_healthy;

    v_rhr28 := COALESCE(CASE WHEN v_n28 >= 5 THEN v_rhr28 END, v_rhr90, v_rhr_all,
                        CASE WHEN v_era = 'whoop_export' THEN 58.5 WHEN v_era = 'apple_health' THEN 56.5 ELSE 51.0 END);
    v_lh28  := COALESCE(CASE WHEN v_n28 >= 5 THEN v_lh28 END, v_lh90, v_lh_all, ln(48.0)::numeric);

    SELECT GREATEST(1.5, COALESCE(1.4826 * percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(rhr - v_rhr28)), 2.0)),
           GREATEST(0.10, COALESCE(1.4826 * percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(ln(hrv::float8)::numeric - v_lh28)) FILTER (WHERE hrv > 0), 0.14))
      INTO v_rhr28_mad, v_lh28_mad
      FROM public.life_state_daily
     WHERE user_id = p_user_id AND era = v_era AND metric_date < r.d
       AND metric_date >= r.d - CASE WHEN v_n28 >= 5 THEN 28 ELSE 90 END
       AND is_clean_baseline IS TRUE;

    v_rhr28_mad := COALESCE(v_rhr28_mad, 2.0);
    v_lh28_mad  := COALESCE(v_lh28_mad, 0.14);

    v_rhr_healthy := CASE WHEN v_nall >= 10 AND v_rhr_healthy IS NOT NULL
                          THEN LEAST(v_rhr28, v_rhr_healthy + 0.8) ELSE v_rhr28 END;
    v_lh_healthy  := CASE WHEN v_nall >= 10 AND v_lh_healthy IS NOT NULL
                          THEN GREATEST(v_lh28, v_lh_healthy - 0.04) ELSE v_lh28 END;

    -- Persist shared baselines for rhr and ln_hrv when era has device data
    IF v_era IN ('whoop_export', 'apple_health', 'whoop_ble') THEN
      INSERT INTO public.life_baselines_daily
        (user_id, metric_date, era, metric, med_7d, mad_7d, med_28d, mad_28d, med_90d, mad_90d,
         med_365d, mad_365d, med_all, mad_all, healthy_anchor, n_clean_28d, n_clean_all, computed_at)
      VALUES
        (p_user_id, r.d, v_era, 'resting_hr', round(v_rhr7,2), round(v_rhr28_mad,2), round(v_rhr28,2), round(v_rhr28_mad,2),
         round(COALESCE(v_rhr90, v_rhr28),2), round(v_rhr28_mad,2), round(COALESCE(v_rhr365, v_rhr_all, v_rhr28),2), round(v_rhr28_mad,2),
         round(COALESCE(v_rhr_all, v_rhr28),2), round(v_rhr28_mad,2), round(v_rhr_healthy,2), v_n28, v_nall, now()),
        (p_user_id, r.d, v_era, 'ln_hrv', round(v_lh7,3), round(v_lh28_mad,3), round(v_lh28,3), round(v_lh28_mad,3),
         round(COALESCE(v_lh90, v_lh28),3), round(v_lh28_mad,3), round(COALESCE(v_lh365, v_lh_all, v_lh28),3), round(v_lh28_mad,3),
         round(COALESCE(v_lh_all, v_lh28),3), round(v_lh28_mad,3), round(v_lh_healthy,3), v_n28, v_nall, now())
      ON CONFLICT (user_id, metric_date, metric) DO UPDATE SET
        era = EXCLUDED.era, med_7d = EXCLUDED.med_7d, mad_7d = EXCLUDED.mad_7d,
        med_28d = EXCLUDED.med_28d, mad_28d = EXCLUDED.mad_28d, med_90d = EXCLUDED.med_90d,
        med_365d = EXCLUDED.med_365d, med_all = EXCLUDED.med_all, healthy_anchor = EXCLUDED.healthy_anchor,
        n_clean_28d = EXCLUDED.n_clean_28d, n_clean_all = EXCLUDED.n_clean_all, computed_at = now();
    END IF;

    -- Prior 7d & 14d aggregates strictly before r.d (zero overlap with today!)
    SELECT COALESCE(avg(onset_unwrapped_h) FILTER (WHERE onset_unwrapped_h IS NOT NULL), 24.75),
           COALESCE(stddev_pop(onset_unwrapped_h) FILTER (WHERE onset_unwrapped_h IS NOT NULL), 0),
           count(*) FILTER (WHERE is_alcohol_likely OR is_split_sleep OR COALESCE(sleep_h, 8) < 6.2
                            OR (rhr IS NOT NULL AND rhr_med_28d IS NOT NULL AND (rhr - rhr_med_28d) >= 3.5))::int,
           COALESCE(avg(LEAST(2.0, cognitive_load_7d)), 0),
           (SELECT strain_clean FROM public.life_state_daily WHERE user_id = p_user_id AND metric_date = r.d - 1)
      INTO v_avg_onset7, v_scatter7, v_shocks7, v_cog7, v_yest_strain
      FROM public.life_state_daily
     WHERE user_id = p_user_id AND metric_date >= r.d - 7 AND metric_date < r.d;

    SELECT COALESCE(percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM (hm2.sleep_end AT TIME ZONE 'Europe/Berlin')::time)/3600.0), 9.5)
      INTO v_hab_wake
      FROM public.health_metrics hm2
     WHERE hm2.user_id = p_user_id AND hm2.metric_date >= r.d - 14 AND hm2.metric_date < r.d
       AND hm2.sleep_hours > 3 AND COALESCE(hm2.excluded, false) = false;

    v_onset_unw := CASE WHEN r.onset_h IS NOT NULL THEN CASE WHEN r.onset_h < 15 THEN r.onset_h + 24.0 ELSE r.onset_h END END;

    -- Layer 3: Chronic / 28-180d Baseline Drift & Slow Debt Reservoir
    v_rhr_drift_z := GREATEST(0, (v_rhr28 - v_rhr_healthy) / v_rhr28_mad);
    v_hrv_drift_z := GREATEST(0, (v_lh_healthy - v_lh28) / v_lh28_mad);
    v_chronic_pts := LEAST(24.0, GREATEST(0.0,
      4.5 * v_rhr_drift_z + 5.0 * v_hrv_drift_z
      + 2.2 * GREATEST(0, v_auto_c28 - 0.35)
      + 1.4 * GREATEST(0, v_debt_slow - 1.2)
      + CASE WHEN r.in_rec_event THEN 4.0 ELSE 0.0 END
    ));

    -- Layer 2: Past Week (d-1..d-14) Accumulated Exhaustion (zero overlap with today's acute shock!)
    v_w_debt_pts  := LEAST(24.0, GREATEST(0.0, 4.0 * v_debt_fast));
    v_w_clock_pts := LEAST(16.0, GREATEST(0.0, 3.6 * GREATEST(0, v_scatter7 - 0.50) + 3.0 * GREATEST(0, v_avg_onset7 - 25.10)));
    v_w_allo_pts  := LEAST(25.0, GREATEST(0.0,
      6.2 * GREATEST(0, v_auto_f7 - 0.20)
      + 2.0 * GREATEST(0, v_atl7 - v_ctl28)
      + 2.0 * v_shocks7
      + 3.2 * v_alc_hang
      + 1.8 * GREATEST(0, v_cog7 - 0.35)
    ));
    v_week_pts := LEAST(48.0, v_w_debt_pts + v_w_clock_pts + v_w_allo_pts);

    -- Layer 1: Yesterday / Today Acute 24h Hit (orthogonalized against pre-existing v_auto_f7!)
    v_raw_auto_z := 0; v_acute_auto_z := 0;
    IF v_valid_auto THEN
      v_zr := (r.rhr - v_rhr28) / v_rhr28_mad;
      v_zh := CASE WHEN v_valid_hrv THEN (v_lh28 - ln(r.hrv::float8)::numeric) / v_lh28_mad ELSE v_zr * 0.70 END;
      v_raw_auto_z := 0.52 * v_zr + 0.48 * v_zh;
      v_acute_auto_z := GREATEST(0, v_raw_auto_z - 0.45 * GREATEST(0, v_auto_f7));
    END IF;

    v_shortfall_h := 0; v_wake_disrupt_pts := 0;
    IF v_valid_sleep AND v_obs_sleep IS NOT NULL THEN
      IF v_split THEN
        v_wake_disrupt_pts := v_wake_disrupt_pts + 9.5 + LEAST(5.0, GREATEST(0, r.post_alm_h * 2.5));
      ELSE
        v_shortfall_h := GREATEST(0, v_base_need - v_obs_sleep);
        IF r.post_alm_h >= 0.4 THEN
          v_wake_disrupt_pts := v_wake_disrupt_pts + LEAST(9.0, 4.0 + r.post_alm_h * 3.0);
        END IF;
      END IF;
      IF r.wake_h IS NOT NULL AND (v_hab_wake - r.wake_h) >= 0.9 THEN
        v_wake_disrupt_pts := v_wake_disrupt_pts + LEAST(9.0, (v_hab_wake - r.wake_h) * 3.2);
      END IF;
      IF r.sleep_efficiency_pct IS NOT NULL AND r.sleep_efficiency_pct < 86 THEN
        v_wake_disrupt_pts := v_wake_disrupt_pts + LEAST(5.0, (86 - r.sleep_efficiency_pct) * 0.35);
      END IF;
    END IF;
    v_late_bed_pts := CASE WHEN v_onset_unw IS NOT NULL
                           THEN LEAST(8.0, GREATEST(0.0, 2.8 * (v_onset_unw - GREATEST(25.20, v_avg_onset7))))
                           ELSE 0.0 END;

    v_clean_strain := CASE
      WHEN r.strain IS NOT NULL AND r.strain < 20.9 THEN r.strain
      WHEN r.wk_kcal > 0 THEN LEAST(18.0, GREATEST(6.0, 6.0 + r.wk_kcal / 75.0))
      ELSE NULL
    END;
    v_peak_strain := GREATEST(COALESCE(v_yest_strain, 0), COALESCE(v_clean_strain, 0));
    v_acute_strain_pts := LEAST(12.0, GREATEST(0.0,
      1.6 * GREATEST(0, v_peak_strain - GREATEST(9.5, v_ctl28))
      + CASE WHEN r.wk_cnt > 0 THEN 3.5 ELSE 0.0 END
    ));

    v_palc := CASE
      WHEN NOT v_alc_like THEN 0.0
      WHEN v_alc_conf THEN 1.0
      ELSE COALESCE(r.p_alc, 0.75)
    END;
    v_alc_res_pts := CASE WHEN v_palc >= 0.50 THEN LEAST(6.0, 5.5 * v_palc) ELSE 0.0 END;

    v_acute_auto_pts  := LEAST(34.0, GREATEST(0.0, 8.8 * v_acute_auto_z));
    v_acute_sleep_pts := LEAST(28.0, GREATEST(0.0, 6.0 * v_shortfall_h + v_wake_disrupt_pts + v_late_bed_pts));
    v_acute_pts       := LEAST(58.0, v_acute_auto_pts + v_acute_sleep_pts + v_acute_strain_pts + v_alc_res_pts);

    -- Orthogonal attribution within acute_24h_pts (sums cleanly to v_acute_pts, zero double-counting!)
    v_acute_alc_share := CASE WHEN v_palc >= 0.45
                              THEN LEAST(v_acute_pts, round((v_acute_auto_pts * LEAST(0.90, GREATEST(0.45, v_palc)) + v_alc_res_pts + v_late_bed_pts * 0.50 * v_palc)::numeric, 1))
                              ELSE 0.0 END;
    v_acute_nonalc := GREATEST(0.0, round((v_acute_pts - v_acute_alc_share - v_acute_strain_pts)::numeric, 1));

    v_def_tot := LEAST(95.0, round((v_acute_pts + v_week_pts + v_chronic_pts)::numeric, 1));
    v_score_bio := GREATEST(5, LEAST(100, round(100.0 - v_def_tot)::int));

    -- v261: Plews & Buchheit 7-day rolling ln(rMSSD) Smallest Worthwhile Change (SWC = 0.5 * SD_clean)
    SELECT avg(ln(hrv::float8))::numeric, avg(rhr)::numeric
      INTO v_lnh7_mean, v_rhr7_mean
    FROM (
      SELECT r.hrv AS hrv, r.rhr::numeric AS rhr WHERE v_valid_hrv
      UNION ALL
      SELECT l2.hrv, l2.rhr::numeric
      FROM public.life_state_daily l2
      WHERE l2.user_id = p_user_id AND l2.era = v_era AND l2.metric_date >= r.d - 6 AND l2.metric_date < r.d
        AND l2.hrv > 0 AND l2.rhr > 0
    ) w7;

    SELECT COALESCE(stddev_samp(ln(hrv::float8))::numeric, v_lh28_mad)
      INTO v_lnh_base_sd
      FROM public.life_state_daily l3
     WHERE l3.user_id = p_user_id AND l3.era = v_era AND l3.metric_date >= r.d - 60 AND l3.metric_date < r.d
       AND l3.is_clean_baseline IS TRUE AND l3.hrv > 0;

    v_swc := GREATEST(0.045, 0.5 * GREATEST(COALESCE(v_lnh_base_sd, 0.09), 0.09));
    v_swc_ratio := CASE WHEN v_lnh7_mean IS NOT NULL THEN round(((v_lh28 - v_lnh7_mean) / v_swc)::numeric, 2) ELSE 0 END;
    v_life_v261 := GREATEST(5, LEAST(100, round(
      v_score_bio
      - LEAST(9.5, GREATEST(0.0, (COALESCE(v_swc_ratio, 0) - 0.85) * 4.2))
      - LEAST(6.5, GREATEST(0.0, (COALESCE(v_rhr7_mean, v_rhr28) - v_rhr28 - 1.2) * 2.2))
    )::int));

    IF r.min_energy IS NOT NULL THEN
      v_score_final := GREATEST(5, LEAST(100, round(0.45 * v_score_bio + 0.55 * ((r.min_energy - 1) * 22 + 12))::int));
    ELSE
      v_score_final := v_score_bio;
    END IF;

    v_conf := LEAST(0.96, GREATEST(0.15,
      (CASE WHEN v_valid_auto THEN 0.55 ELSE 0.20 END)
      + (CASE WHEN v_valid_hrv THEN 0.20 ELSE 0.00 END)
      + LEAST(0.25, v_n28 / 60.0)
      - LEAST(0.35, v_miss_streak * 0.08)
    ));
    v_uncert := GREATEST(4, LEAST(28, round((1.0 - v_conf) * 32.0)::int));

    IF v_def_tot >= 1.0 THEN
      v_ac_pct := round(100.0 * v_acute_pts / v_def_tot)::int;
      v_wk_pct := round(100.0 * v_week_pts / v_def_tot)::int;
      v_ch_pct := GREATEST(0, 100 - v_ac_pct - v_wk_pct);
    ELSE
      v_ac_pct := 0; v_wk_pct := 0; v_ch_pct := 0;
    END IF;

    IF v_era = 'missing' THEN
      v_status_word := 'No data';
      v_score_bio := NULL; v_score_final := NULL;
    ELSIF v_score_final >= 78 THEN v_status_word := 'Peak';
    ELSIF v_score_final >= 62 THEN v_status_word := 'Steady';
    ELSIF v_score_final >= 45 THEN v_status_word := 'Taxed';
    ELSIF v_score_final >= 28 THEN v_status_word := 'Worn down';
    ELSE v_status_word := 'Depleted';
    END IF;

    v_vtag := CASE
      WHEN v_era = 'missing' THEN 'missing'
      WHEN v_ill THEN 'illness_load'
      WHEN v_alc_conf THEN 'confirmed_alcohol_plus_week'
      WHEN v_palc >= 0.55 AND v_week_pts >= 18 THEN 'likely_alcohol_on_exhausted_week'
      WHEN v_palc >= 0.55 THEN 'likely_alcohol_acute'
      WHEN v_week_pts >= v_acute_pts AND v_week_pts >= 18 THEN 'week_accumulation_dominant'
      WHEN v_acute_pts >= 18 THEN 'acute_sleep_or_strain_hit'
      ELSE 'near_baseline'
    END;

    IF v_era = 'missing' THEN
      v_headline := 'No wearable or activity data recorded on this day.';
      v_causeline := 'Carry-over load decayed toward neutral with wider uncertainty.';
    ELSIF v_def_tot < 14 THEN
      v_headline := format('Tank at %s/100 (%s) — right on your healthy norm.', v_score_final, v_status_word);
      v_causeline := format('RHR %s vs %s norm · HRV %s vs %s ms.', COALESCE(r.rhr::text,'–'), round(v_rhr_healthy), COALESCE(round(r.hrv)::text,'–'), round(exp(v_lh_healthy::float8)::numeric));
    ELSIF v_palc >= 0.55 AND v_week_pts >= 18 THEN
      v_headline := format('Both hit you (%s/100): %s%% from last night, %s%% from an exhausting week, %s%% longer drift.',
                           v_score_final, v_ac_pct, v_wk_pct, v_ch_pct);
      v_causeline := format('Last night -%s pts (%s%s, RHR %s vs %s, HRV %s ms) stacked on -%s pts of 7-day debt & load.',
                            round(v_acute_pts), CASE WHEN v_alc_conf THEN 'confirmed alcohol' ELSE 'likely alcohol, unconfirmed' END,
                            CASE WHEN v_onset_unw >= 26.5 THEN ', late onset' ELSE '' END,
                            COALESCE(r.rhr::text,'–'), round(v_rhr_healthy), COALESCE(round(r.hrv,1)::text,'–'), round(v_week_pts));
    ELSIF v_week_pts >= v_acute_pts THEN
      v_headline := format('Mostly the week (%s/100): %s%% accumulated 7-14d load, %s%% last 24h, %s%% chronic drift.',
                           v_score_final, v_wk_pct, v_ac_pct, v_ch_pct);
      v_causeline := format('7-day debt (%s h owed) + circadian/load carry-over (-%s pts) outweighs last night (-%s pts).',
                            round(v_debt_fast, 1), round(v_week_pts), round(v_acute_pts));
    ELSE
      v_headline := format('Acute hit (%s/100): %s%% from last 24h, %s%% from past week, %s%% chronic drift.',
                           v_score_final, v_ac_pct, v_wk_pct, v_ch_pct);
      v_causeline := format('Last 24h cost -%s pts · past week carry-over -%s pts · 28d drift -%s pts.',
                            round(v_acute_pts), round(v_week_pts), round(v_chronic_pts));
    END IF;

    IF v_era <> 'missing' AND v_life_v261 IS NOT NULL AND v_life_v261 <> v_score_final THEN
      v_headline := replace(
        v_headline,
        format('(%s/100)', v_score_final),
        format('(%s→%s/100%s)',
               v_score_final, v_life_v261,
               CASE WHEN COALESCE(v_swc_ratio, 0) >= 1.0 THEN format(' · 7d HRV -%sx SWC', round(v_swc_ratio, 1)) ELSE '' END)
      );
    END IF;

    v_note := CASE
      WHEN v_n28 < 7 THEN 'Thin recent clean baseline (<7 clean nights in 28d) — wider uncertainty (±' || v_uncert || ' pts). Wellness association only, never medical diagnosis or clearance to drive.'
      ELSE 'Wellness estimate (±' || v_uncert || ' pts) from personal history; contributors are associations, never medical diagnosis or clearance to drive.'
    END;

    v_cog_unit := r.tasks_done * 0.12 + r.dumps_cnt * 0.18 + r.pc_min / 360.0 + r.ride_min / 60.0 + r.wk_cnt * 0.45;

    INSERT INTO public.life_state_daily (
      user_id, metric_date, model_version, era, data_status, quality_flags,
      life_score_bio, life_score, status_word, confidence, uncertainty_pts,
      deficit_total, acute_24h_pts, acute_alcohol_pts, acute_sleep_clock_pts, acute_strain_pts,
      week_7_14d_pts, week_sleep_debt_pts, week_circadian_pts, week_allostatic_pts, chronic_drift_pts,
      acute_share_pct, week_share_pct, chronic_share_pct,
      debt_fast_h, debt_slow_h, auto_fatigue_7d, auto_chronic_28d, strain_atl_7d, strain_ctl_28d,
      alc_hangover_state, cognitive_load_7d, onset_unwrapped_h,
      rhr, rhr_med_28d, rhr_healthy_ref, hrv, hrv_med_28d, hrv_healthy_ref,
      sleep_h, strain_clean, recovery_old, felt_energy,
      is_clean_baseline, is_alcohol_likely, is_split_sleep,
      verdict_tag, headline, cause_line, note, life_score_v261_shadow, ln_rmssd_7d_swc, computed_at
    ) VALUES (
      p_user_id, r.d, 'v259', v_era,
      CASE WHEN v_era = 'missing' THEN 'missing' WHEN v_tech_gap THEN 'incomplete' WHEN NOT v_valid_auto THEN 'partial' ELSE 'complete' END,
      v_flags,
      v_score_bio, v_score_final, v_status_word, round(v_conf, 2), v_uncert,
      v_def_tot, round(v_acute_pts, 1), round(v_acute_alc_share, 1), round(v_acute_nonalc, 1), round(LEAST(v_acute_pts, v_acute_strain_pts), 1),
      round(v_week_pts, 1), round(v_w_debt_pts, 1), round(v_w_clock_pts, 1), round(v_w_allo_pts, 1), round(v_chronic_pts, 1),
      v_ac_pct, v_wk_pct, v_ch_pct,
      round(v_debt_fast, 2), round(v_debt_slow, 2), round(v_auto_f7, 3), round(v_auto_c28, 3),
      round(v_atl7, 2), round(v_ctl28, 2), round(v_alc_hang, 3), round(v_cog_unit, 2), round(v_onset_unw, 2),
      r.rhr, round(v_rhr28, 1), round(v_rhr_healthy, 1),
      round(r.hrv, 1), round(exp(v_lh28::float8)::numeric, 1), round(exp(v_lh_healthy::float8)::numeric, 1),
      round(v_obs_sleep, 2), round(v_clean_strain, 1), round(r.recovery, 0), r.min_energy,
      v_clean, v_alc_like, v_split,
      v_vtag, v_headline, v_causeline, v_note, CASE WHEN v_era = 'missing' THEN NULL ELSE v_life_v261 END, v_swc_ratio, now()
    )
    ON CONFLICT (user_id, metric_date) DO UPDATE SET
      model_version = EXCLUDED.model_version, era = EXCLUDED.era, data_status = EXCLUDED.data_status,
      quality_flags = EXCLUDED.quality_flags, life_score_bio = EXCLUDED.life_score_bio, life_score = EXCLUDED.life_score,
      status_word = EXCLUDED.status_word, confidence = EXCLUDED.confidence, uncertainty_pts = EXCLUDED.uncertainty_pts,
      deficit_total = EXCLUDED.deficit_total, acute_24h_pts = EXCLUDED.acute_24h_pts,
      acute_alcohol_pts = EXCLUDED.acute_alcohol_pts, acute_sleep_clock_pts = EXCLUDED.acute_sleep_clock_pts,
      acute_strain_pts = EXCLUDED.acute_strain_pts, week_7_14d_pts = EXCLUDED.week_7_14d_pts,
      week_sleep_debt_pts = EXCLUDED.week_sleep_debt_pts, week_circadian_pts = EXCLUDED.week_circadian_pts,
      week_allostatic_pts = EXCLUDED.week_allostatic_pts, chronic_drift_pts = EXCLUDED.chronic_drift_pts,
      acute_share_pct = EXCLUDED.acute_share_pct, week_share_pct = EXCLUDED.week_share_pct,
      chronic_share_pct = EXCLUDED.chronic_share_pct, debt_fast_h = EXCLUDED.debt_fast_h,
      debt_slow_h = EXCLUDED.debt_slow_h, auto_fatigue_7d = EXCLUDED.auto_fatigue_7d,
      auto_chronic_28d = EXCLUDED.auto_chronic_28d, strain_atl_7d = EXCLUDED.strain_atl_7d,
      strain_ctl_28d = EXCLUDED.strain_ctl_28d, alc_hangover_state = EXCLUDED.alc_hangover_state,
      cognitive_load_7d = EXCLUDED.cognitive_load_7d, onset_unwrapped_h = EXCLUDED.onset_unwrapped_h,
      rhr = EXCLUDED.rhr, rhr_med_28d = EXCLUDED.rhr_med_28d, rhr_healthy_ref = EXCLUDED.rhr_healthy_ref,
      hrv = EXCLUDED.hrv, hrv_med_28d = EXCLUDED.hrv_med_28d, hrv_healthy_ref = EXCLUDED.hrv_healthy_ref,
      sleep_h = EXCLUDED.sleep_h, strain_clean = EXCLUDED.strain_clean, recovery_old = EXCLUDED.recovery_old,
      felt_energy = EXCLUDED.felt_energy, is_clean_baseline = EXCLUDED.is_clean_baseline,
      is_alcohol_likely = EXCLUDED.is_alcohol_likely, is_split_sleep = EXCLUDED.is_split_sleep,
      verdict_tag = EXCLUDED.verdict_tag, headline = EXCLUDED.headline, cause_line = EXCLUDED.cause_line,
      note = EXCLUDED.note, life_score_v261_shadow = EXCLUDED.life_score_v261_shadow,
      ln_rmssd_7d_swc = EXCLUDED.ln_rmssd_7d_swc, computed_at = now();

    -- Advance causal carry-over reservoirs to tomorrow
    IF v_valid_sleep AND v_obs_sleep IS NOT NULL THEN
      v_eff_sleep := CASE WHEN v_split THEN LEAST(v_obs_sleep, v_base_need - 0.4) ELSE LEAST(v_obs_sleep, v_base_need + 1.4) END;
      v_diff := v_base_need - v_eff_sleep;
      IF v_diff > 0 THEN
        v_debt_fast := LEAST(12.0, GREATEST(0.0, v_debt_fast * 0.84 + LEAST(4.5, v_diff)));
        v_debt_slow := LEAST(15.0, GREATEST(0.0, v_debt_slow * 0.94 + LEAST(4.5, v_diff) * 0.55));
      ELSE
        v_debt_fast := GREATEST(0.0, v_debt_fast * 0.82 + v_diff * 0.35);
        v_debt_slow := GREATEST(0.0, v_debt_slow * 0.94 + v_diff * 0.20);
      END IF;
    ELSE
      v_debt_fast := v_debt_fast * 0.90;
      v_debt_slow := v_debt_slow * 0.96;
    END IF;

    IF v_valid_auto THEN
      v_auto_f7  := LEAST(4.0, GREATEST(0.0, v_auto_f7 * 0.75 + GREATEST(-0.4, v_raw_auto_z) * 0.25));
      v_auto_c28 := LEAST(3.0, GREATEST(0.0, v_auto_c28 * (27.0/29.0) + GREATEST(0.0, v_raw_auto_z) * (2.0/29.0)));
      v_miss_streak := 0;
    ELSE
      v_auto_f7  := v_auto_f7 * 0.88;
      v_auto_c28 := v_auto_c28 * 0.96;
      v_miss_streak := v_miss_streak + 1;
    END IF;

    IF v_clean_strain IS NOT NULL THEN
      v_atl7  := v_atl7 * 0.75 + v_clean_strain * 0.25;
      v_ctl28 := v_ctl28 * (27.0/29.0) + v_clean_strain * (2.0/29.0);
    ELSE
      v_atl7  := v_atl7 * 0.92 + v_ctl28 * 0.08;
    END IF;

    v_alc_hang := LEAST(2.0, GREATEST(0.0, v_alc_hang * 0.35 + CASE WHEN v_palc >= 0.50 THEN v_palc * 0.85 ELSE 0.0 END));
    v_days := v_days + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'model_version', 'v259',
    'from', v_start,
    'to', v_end,
    'days_processed', v_days,
    'elapsed_ms', round(extract(epoch FROM (clock_timestamp() - v_t0)) * 1000)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.energy_read(p_user uuid, p_day date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin'::text))::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_night record; v_sw record; v_ls public.life_state_daily;
  v_need numeric; v_hab numeric; v_bal numeric;
  v_first timestamptz; v_before numeric;
  v_low numeric; v_low_at timestamptz; v_below7 int := 0; v_second numeric := 0;
  v_rec numeric; v_off numeric; v_line text; v_alarm_tag text := NULL; v_life_tag text := NULL; v_to timestamptz;
  a_at timestamptz[]; a_al numeric[]; a_sl boolean[]; i int; v_h numeric;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user THEN
    RETURN jsonb_build_object('day', p_day, 'status', 'forbidden');
  END IF;

  SELECT sleep_start, sleep_end, sleep_hours, recovery_score,
         recovery_score_v261_shadow, hrv_avg, hrv_clean_lt, strain_ppg_confidence, strain_occluded_min
    INTO v_night
  FROM public.health_metrics WHERE user_id = p_user AND metric_date = p_day;
  IF v_night.sleep_start IS NULL THEN RETURN jsonb_build_object('day', p_day, 'status', 'no_night'); END IF;
  v_rec := v_night.recovery_score;

  SELECT * INTO v_ls FROM public.life_state_daily
   WHERE user_id = p_user AND metric_date = p_day;

  SELECT target_h, status, fired_at, fired_reason, fired_stage
    INTO v_sw
    FROM public.smart_wake_sessions
   WHERE user_id = p_user
     AND ((COALESCE(sleep_onset_at, armed_at + interval '6 hours') AT TIME ZONE 'Europe/Berlin') + interval '5 hours')::date = p_day
   ORDER BY armed_at DESC LIMIT 1;

  v_need := v_sw.target_h;
  IF v_need IS NULL THEN
    SELECT c.target_h INTO v_need FROM public.compute_sleep_need(p_user, p_day) c;
  END IF;
  v_need := coalesce(v_need, 8.0);

  IF v_sw.status = 'fired' AND v_sw.fired_at IS NOT NULL THEN
    v_alarm_tag := format('Alarm %s (%s)',
      to_char(v_sw.fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI'),
      CASE v_sw.fired_reason
        WHEN 'need_met_light' THEN 'light surface'
        WHEN 'deadline_light' THEN 'light pre-deadline'
        WHEN 'latest_reached' THEN 'latest limit'
        WHEN 'backstop_reached' THEN 'latest limit'
        WHEN 'backstop_blind' THEN 'latest limit · strap offline'
        WHEN 'deadline' THEN 'hard deadline'
        ELSE coalesce(v_sw.fired_reason, 'smart wake')
      END
    );
  END IF;

  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM (sleep_end AT TIME ZONE 'Europe/Berlin')::time) / 3600.0)
    INTO v_hab FROM (SELECT sleep_end FROM public.health_metrics WHERE user_id = p_user AND metric_date < p_day AND metric_date >= p_day - 14
                     AND sleep_hours > 2 AND coalesce(excluded, false) = false) x;

  -- Asymmetric homeostatic debt from life_state_daily prevents split 10.4h mornings from faking a sleep surplus
  IF v_ls.metric_date IS NOT NULL THEN
    v_bal := v_ls.debt_fast_h;
    IF v_ls.life_score IS NOT NULL THEN
      v_life_tag := CASE
        WHEN v_ls.life_score_v261_shadow IS NOT NULL AND v_ls.life_score_v261_shadow <> v_ls.life_score
          THEN format('Life %s→%s/100 (%s%% week · %s%% 24h%s)',
                      v_ls.life_score, v_ls.life_score_v261_shadow, v_ls.week_share_pct, v_ls.acute_share_pct,
                      CASE WHEN COALESCE(v_ls.ln_rmssd_7d_swc, 0) >= 1.0 THEN format(' · 7d HRV -%sx SWC', round(v_ls.ln_rmssd_7d_swc, 1)) ELSE '' END)
        WHEN v_ls.deficit_total >= 18
          THEN format('Life %s/100 (%s%% last night · %s%% week · %s%% drift)',
                      v_ls.life_score, v_ls.acute_share_pct, v_ls.week_share_pct, v_ls.chronic_share_pct)
        ELSE format('Life %s/100 (%s)', v_ls.life_score, lower(v_ls.status_word))
      END;
    END IF;
  ELSE
    SELECT sum(GREATEST(0, coalesce(s.target_h, 8.0) - LEAST(h.sleep_hours, coalesce(s.target_h, 8.0) + 0.4))) INTO v_bal
    FROM public.health_metrics h LEFT JOIN LATERAL (SELECT target_h FROM public.smart_wake_sessions s WHERE s.user_id = p_user
         AND (s.armed_at AT TIME ZONE 'Europe/Berlin')::date = h.metric_date - 1 ORDER BY armed_at DESC LIMIT 1) s ON true
    WHERE h.user_id = p_user AND h.metric_date BETWEEN p_day - 14 AND p_day - 1 AND h.sleep_hours > 2;
  END IF;

  v_to := least(now(), (p_day + 1)::timestamp AT TIME ZONE 'Europe/Berlin');
  SELECT array_agg(a.at ORDER BY a.at), array_agg(a.alertness ORDER BY a.at), array_agg(a.asleep ORDER BY a.at)
    INTO a_at, a_al, a_sl FROM public.alertness_curve(p_user, v_night.sleep_start, v_to, 5) a;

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
    v_life_tag,
    v_alarm_tag,
    CASE WHEN v_off >= 1 THEN format('Up %s h before your usual %s', v_off, to_char(make_time(floor(v_hab)::int, round((v_hab - floor(v_hab)) * 60)::int % 60, 0), 'HH24:MI')) END,
    format('%s of %s h slept by %s', round(v_before, 1), round(v_need, 1), to_char(v_first AT TIME ZONE 'Europe/Berlin', 'HH24:MI')),
    CASE WHEN v_second >= 0.5 THEN format('back asleep %s h until %s', round(v_second, 1), to_char(v_night.sleep_end AT TIME ZONE 'Europe/Berlin', 'HH24:MI')) END,
    CASE WHEN v_bal >= 0.8 THEN format('%s h sleep debt carried', round(v_bal, 1)) ELSE 'sleep debt low' END,
    CASE WHEN v_night.recovery_score_v261_shadow IS NOT NULL AND v_rec IS NOT NULL
              AND abs(v_night.recovery_score_v261_shadow - v_rec) >= 5
         THEN format('Readiness %s→%s%% (clean baseline%s)',
                     round(v_rec), round(v_night.recovery_score_v261_shadow),
                     CASE WHEN v_night.hrv_clean_lt IS NOT NULL THEN format(', clean HRV %s ms', round(v_night.hrv_clean_lt)) ELSE '' END) END,
    CASE WHEN v_night.strain_ppg_confidence IS NOT NULL AND v_night.strain_ppg_confidence < 0.55
         THEN format('Sprint PPG lock %s%% (%sm clamped)', round(v_night.strain_ppg_confidence * 100), COALESCE(v_night.strain_occluded_min, 0)) END,
    CASE WHEN v_below7 > 0 THEN format('%s min foggy, worst %s', v_below7, to_char(v_low_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')) END);

  UPDATE public.health_metrics
     SET algo_driver_line = v_line
   WHERE user_id = p_user AND metric_date = p_day AND algo_driver_line IS DISTINCT FROM v_line;

  RETURN jsonb_build_object(
    'day', p_day, 'status', 'ok', 'model', 'whole_life_v259',
    'first_wake', to_char(v_first AT TIME ZONE 'Europe/Berlin', 'HH24:MI'),
    'habitual_wake_h', round(v_hab::numeric, 2), 'clock_offset_h', v_off,
    'slept_before_first_wake_h', round(v_before, 2), 'back_asleep_h', round(v_second, 2), 'need_h', round(v_need, 2),
    'balance_14n_h', round(COALESCE(v_bal, 0), 2), 'lowest_alertness', v_low,
    'lowest_at', to_char(v_low_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI'), 'foggy_min', v_below7,
    'alarm_fired_at', CASE WHEN v_sw.fired_at IS NOT NULL THEN to_char(v_sw.fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI') END,
    'alarm_reason', v_sw.fired_reason, 'alarm_stage', v_sw.fired_stage,
    'life_score', v_ls.life_score, 'life_score_bio', v_ls.life_score_bio,
    'acute_share_pct', v_ls.acute_share_pct, 'week_share_pct', v_ls.week_share_pct, 'chronic_share_pct', v_ls.chronic_share_pct,
    'recovery', v_rec, 'recovery_v261_shadow', v_night.recovery_score_v261_shadow,
    'life_score_v261_shadow', v_ls.life_score_v261_shadow, 'ln_rmssd_7d_swc', v_ls.ln_rmssd_7d_swc,
    'hrv_clean_lt', v_night.hrv_clean_lt, 'strain_ppg_confidence', v_night.strain_ppg_confidence,
    'line', v_line,
    'note', 'Wellness estimate from strap timing and personal history, not a diagnosis or clearance to drive.');
END;
$function$;

COMMIT;
