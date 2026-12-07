-- Migration v250: Full server-side health algorithm rework (de-polluted baselines,
-- cause-free autonomic deviation + competing hypotheses, RR-stillness sleep onset,
-- stuck-sensor guards, idempotent post-wake assessment cron, decoupled illness CUSUM,
-- deterministic plain-rule insights, autonomic night twin finder, and monitoring).
-- Zero personal night dates in this tracked file; labels live in gitignored local-seed/.
-- Rollback: supabase-migration-v250-rollback.sql

BEGIN;

-- ── 1. Additive tables (shadow + audit + accuracy tracking) ──────────────────

CREATE TABLE IF NOT EXISTS public.night_assessments_v250 (
  user_id               uuid NOT NULL,
  metric_date           date NOT NULL,              -- wake-up morning (matches health_metrics)
  evening_date          date NOT NULL,              -- evening the night started (metric_date - 1)
  base_rhr              numeric,
  base_hrv              numeric,
  base_h1_hr            numeric,
  base_sd1              numeric,
  base_pip              numeric,
  base_rr               numeric,
  base_still_p25        numeric,
  base_n_clean          integer,
  z_rhr                 numeric,
  z_hrv                 numeric,
  z_h1_hr               numeric,
  z_sd1                 numeric,
  z_pip                 numeric,
  z_resp                numeric,
  deviation_sigma       numeric,
  deviation_score       integer,
  p_normal              numeric,
  p_alcohol             numeric,
  p_illness             numeric,
  p_arousal_late        numeric,
  verdict               text NOT NULL,
  passive_verdict       text NOT NULL,              -- pure strap verdict ignoring human labels on this night
  confidence            text NOT NULL,
  reason_line           text,
  drinks_est            numeric,
  drinks_band_lo        integer,
  drinks_band_hi        integer,
  rr_eve_pct            numeric,
  rr_sleep_pct          numeric,
  still_min_eve         integer,
  still_p25_hr          numeric,
  still_p25_delta       numeric,
  move_p50_hr           numeric,
  resp_clean            boolean,
  resp_distinct         integer,
  temp_real             boolean,
  deep_sleep_min        integer,
  deep_sleep_flag       text,
  quality_tier          text,
  legacy_alcohol_impact numeric,
  inputs                jsonb,
  assessed_at           timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, metric_date)
);

ALTER TABLE public.night_assessments_v250 ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "night_assessments_v250_own" ON public.night_assessments_v250;
CREATE POLICY "night_assessments_v250_own" ON public.night_assessments_v250
  FOR SELECT USING (auth.uid() = user_id);
GRANT SELECT ON public.night_assessments_v250 TO authenticated;
GRANT ALL ON public.night_assessments_v250 TO service_role;

CREATE TABLE IF NOT EXISTS public.replay_accuracy_log (
  id             bigserial PRIMARY KEY,
  user_id        uuid NOT NULL,
  run_at         timestamptz NOT NULL DEFAULT now(),
  window_days    integer NOT NULL DEFAULT 60,
  n_labeled      integer NOT NULL,
  n_drinking     integer NOT NULL,
  n_nondrinking  integer NOT NULL,
  passive_tp     integer NOT NULL,
  passive_ambig  integer NOT NULL,
  passive_fn     integer NOT NULL,
  passive_fp     integer NOT NULL,
  passive_ill_hit integer NOT NULL,
  avg_sleep_rr   numeric,
  low_rr_nights  integer NOT NULL DEFAULT 0,
  stuck_rr_nights integer NOT NULL DEFAULT 0,
  summary        jsonb
);

ALTER TABLE public.replay_accuracy_log ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "replay_accuracy_log_own" ON public.replay_accuracy_log;
CREATE POLICY "replay_accuracy_log_own" ON public.replay_accuracy_log
  FOR SELECT USING (auth.uid() = user_id);
GRANT SELECT ON public.replay_accuracy_log TO authenticated;
GRANT ALL ON public.replay_accuracy_log TO service_role;

-- ── 2. Helper: clean sober-healthy night filter + signal baseline ────────────

CREATE OR REPLACE FUNCTION public.is_clean_baseline_night(p_user_id uuid, p_date date)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $fn$
  SELECT NOT EXISTS (
    SELECT 1 FROM public.drink_nights dn
    WHERE dn.user_id = p_user_id AND dn.night = p_date
      AND (
        (dn.label IN ('drinking', 'uncertain') AND dn.label_source IN ('fabi','tap','breath','correction'))
        OR (dn.label = 'drinking' AND dn.label_source = 'overnight' AND coalesce(dn.peak, 0) >= 60)
      )
  )
  AND NOT EXISTS (
    SELECT 1 FROM public.illness_ground_truth_labels ig
    WHERE ig.user_id = p_user_id AND ig.episode_date = p_date
  )
  AND NOT EXISTS (
    SELECT 1 FROM public.recovery_events re
    WHERE re.user_id = p_user_id
      AND re.kind = 'illness'
      AND p_date >= re.started_on
      AND p_date < re.started_on + re.taper_days
  )
  AND NOT EXISTS (
    SELECT 1 FROM public.alcohol_flags af
    WHERE af.user_id = p_user_id AND af.flag_date = p_date AND af.manual_drinking IS TRUE
  );
$fn$;

CREATE OR REPLACE FUNCTION public.health_signal_baseline(
  p_user_id uuid,
  p_signal text,
  p_date date,
  p_win integer,
  p_embargo integer DEFAULT 0
)
RETURNS TABLE(med numeric, rsd numeric, n integer)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  m numeric;
  mad numeric;
  cnt int;
  rhr_cut numeric;
BEGIN
  -- Untrusted upper-tail guard prevents unlabeled outlier spikes from polluting baselines.
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY resting_hr) + 4.0
    INTO rhr_cut
  FROM public.health_metrics
  WHERE user_id = p_user_id
    AND metric_date < p_date - p_embargo
    AND metric_date >= p_date - p_win
    AND resting_hr > 0
    AND COALESCE(excluded, false) = false
    AND sleep_complete IS TRUE
    AND source IS DISTINCT FROM 'whoop_backfill';

  -- Prefer strictly de-polluted sober-healthy nights.
  EXECUTE format($q$
    SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v), count(*)::int
    FROM (
      SELECT %1$I::numeric AS v
      FROM public.health_metrics hm
      WHERE hm.user_id = $1
        AND hm.metric_date < $2 - $4
        AND hm.metric_date >= $2 - $3
        AND hm.%1$I IS NOT NULL AND hm.%1$I > 0
        AND COALESCE(hm.excluded, false) = false
        AND hm.sleep_complete IS TRUE
        AND hm.source IS DISTINCT FROM 'whoop_backfill'
        AND public.is_clean_baseline_night($1, hm.metric_date)
        AND ($5 IS NULL OR hm.resting_hr IS NULL OR hm.resting_hr <= $5)
        AND (%2$L <> 'respiratory_rate' OR hm.respiratory_rate BETWEEN 11 AND 23)
    ) t
  $q$, p_signal, p_signal)
  INTO m, cnt USING p_user_id, p_date, p_win, p_embargo, rhr_cut;

  -- Fallback when clean count is thin (< 7): drop the clean filter so cold start never nulls out.
  IF COALESCE(cnt, 0) < 7 THEN
    EXECUTE format($q$
      SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v), count(*)::int
      FROM (
        SELECT %1$I::numeric AS v
        FROM public.health_metrics hm
        WHERE hm.user_id = $1
          AND hm.metric_date < $2 - $4
          AND hm.metric_date >= $2 - $3
          AND hm.%1$I IS NOT NULL AND hm.%1$I > 0
          AND COALESCE(hm.excluded, false) = false
          AND hm.sleep_complete IS NOT FALSE
          AND (%2$L <> 'respiratory_rate' OR hm.respiratory_rate BETWEEN 11 AND 23)
      ) t
    $q$, p_signal, p_signal)
    INTO m, cnt USING p_user_id, p_date, p_win, p_embargo;

    IF m IS NULL THEN RETURN; END IF;

    EXECUTE format($q$
      SELECT 1.4826 * percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(%1$I::numeric - $5))
      FROM public.health_metrics hm
      WHERE hm.user_id = $1
        AND hm.metric_date < $2 - $4
        AND hm.metric_date >= $2 - $3
        AND hm.%1$I IS NOT NULL AND hm.%1$I > 0
        AND COALESCE(hm.excluded, false) = false
        AND hm.sleep_complete IS NOT FALSE
        AND (%2$L <> 'respiratory_rate' OR hm.respiratory_rate BETWEEN 11 AND 23)
    $q$, p_signal, p_signal)
    INTO mad USING p_user_id, p_date, p_win, p_embargo, m;
  ELSE
    EXECUTE format($q$
      SELECT 1.4826 * percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(%1$I::numeric - $6))
      FROM public.health_metrics hm
      WHERE hm.user_id = $1
        AND hm.metric_date < $2 - $4
        AND hm.metric_date >= $2 - $3
        AND hm.%1$I IS NOT NULL AND hm.%1$I > 0
        AND COALESCE(hm.excluded, false) = false
        AND hm.sleep_complete IS TRUE
        AND hm.source IS DISTINCT FROM 'whoop_backfill'
        AND public.is_clean_baseline_night($1, hm.metric_date)
        AND ($5 IS NULL OR hm.resting_hr IS NULL OR hm.resting_hr <= $5)
        AND (%2$L <> 'respiratory_rate' OR hm.respiratory_rate BETWEEN 11 AND 23)
    $q$, p_signal, p_signal)
    INTO mad USING p_user_id, p_date, p_win, p_embargo, rhr_cut, m;
  END IF;

  med := m; rsd := NULLIF(mad, 0); n := cnt; RETURN NEXT;
END;
$function$;

-- De-polluted personal_baselines (28d/30d/90d) + sync current_state baseline fields.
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
  v_clean_n int;
  v_rhr_cut numeric;
  v_b_rhr numeric;
  v_b_hrv numeric;
BEGIN
  FOREACH m IN ARRAY metrics LOOP
    FOREACH win IN ARRAY ARRAY[30, 90] LOOP
      SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY resting_hr) + 4.0
        INTO v_rhr_cut
      FROM public.health_metrics
      WHERE user_id = p_user_id
        AND metric_date >= CURRENT_DATE - win AND metric_date < CURRENT_DATE
        AND resting_hr > 0 AND COALESCE(excluded, false) = false
        AND sleep_complete IS TRUE AND source IS DISTINCT FROM 'whoop_backfill';

      EXECUTE format($q$
        SELECT count(*)::int
        FROM public.health_metrics hm
        WHERE hm.user_id = $1
          AND hm.%1$I IS NOT NULL AND hm.%1$I > 0
          AND hm.metric_date >= CURRENT_DATE - $2 AND hm.metric_date < CURRENT_DATE
          AND COALESCE(hm.excluded, false) = false
          AND hm.sleep_complete IS TRUE
          AND hm.source IS DISTINCT FROM 'whoop_backfill'
          AND public.is_clean_baseline_night($1, hm.metric_date)
          AND ($3 IS NULL OR hm.resting_hr IS NULL OR hm.resting_hr <= $3)
      $q$, m) INTO v_clean_n USING p_user_id, win, v_rhr_cut;

      EXECUTE format($q$
        WITH d AS (
          SELECT hm.%1$I::numeric AS v
          FROM public.health_metrics hm
          WHERE hm.user_id = $1
            AND hm.%1$I IS NOT NULL AND hm.%1$I > 0
            AND hm.metric_date >= CURRENT_DATE - $2
            AND hm.metric_date < CURRENT_DATE
            AND COALESCE(hm.excluded, false) = false
            AND hm.sleep_complete IS NOT FALSE
            AND (
              $4 < 7
              OR (hm.sleep_complete IS TRUE
                  AND hm.source IS DISTINCT FROM 'whoop_backfill'
                  AND public.is_clean_baseline_night($1, hm.metric_date)
                  AND ($3 IS NULL OR hm.resting_hr IS NULL OR hm.resting_hr <= $3))
            )
        ),
        s AS (
          SELECT
            percentile_cont(0.5)  WITHIN GROUP (ORDER BY v) AS med,
            avg(v)                AS mean,
            stddev_samp(v)        AS sd,
            count(*)::int         AS n,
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
        INSERT INTO public.personal_baselines
          (user_id, metric, window_days, median, mad, mean, sd, p10, p25, p50, p75, p90, n_obs, computed_at)
        SELECT $1, %2$L, $2, s.med, madc.madv, s.mean, s.sd, s.p10, s.p25, s.p50, s.p75, s.p90,
               COALESCE(s.n, 0), now()
        FROM s, madc
        ON CONFLICT (user_id, metric, window_days) DO UPDATE SET
          median=EXCLUDED.median, mad=EXCLUDED.mad, mean=EXCLUDED.mean, sd=EXCLUDED.sd,
          p10=EXCLUDED.p10, p25=EXCLUDED.p25, p50=EXCLUDED.p50, p75=EXCLUDED.p75, p90=EXCLUDED.p90,
          n_obs=EXCLUDED.n_obs, computed_at=now()
      $q$, m, m) USING p_user_id, win, v_rhr_cut, v_clean_n;
      rows_written := rows_written + 1;
    END LOOP;
  END LOOP;

  -- Sync clean 30d baselines into current_state so live consumers never read inflated resting HR.
  SELECT round(median) INTO v_b_rhr FROM public.personal_baselines
   WHERE user_id = p_user_id AND metric = 'resting_hr' AND window_days = 30;
  SELECT round(median, 2) INTO v_b_hrv FROM public.personal_baselines
   WHERE user_id = p_user_id AND metric = 'hrv_avg' AND window_days = 30;
  IF v_b_rhr IS NOT NULL OR v_b_hrv IS NOT NULL THEN
    UPDATE public.current_state
       SET baseline_resting_hr = COALESCE(v_b_rhr::int, baseline_resting_hr),
           baseline_hrv_avg    = COALESCE(v_b_hrv, baseline_hrv_avg)
     WHERE user_id = p_user_id;
  END IF;

  RETURN rows_written;
END;
$function$;

-- ── 3. Stuck-sensor guards: skin_temp, respiratory_rate, DFA resp_cv ─────────

CREATE OR REPLACE FUNCTION public.clean_skin_temp_day(p_user_id uuid, p_date date)
RETURNS numeric
LANGUAGE plpgsql
STABLE
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  day_start timestamptz := ((p_date::text || ' 00:00:00')::timestamp) AT TIME ZONE 'Europe/Berlin';
  day_end   timestamptz := (((p_date + 1)::text || ' 00:00:00')::timestamp) AT TIME ZONE 'Europe/Berlin';
  ev_cnt int;
  ev_med numeric;
  ev_sd  numeric;
BEGIN
  -- Require >= 2 genuine hardware temperature events (event17 or non-metadata source) with plausible variation.
  -- Type-49 history metadata packets reuse bytes [4..9] as a cursor near 0x320000 (~32.77) and are not temperature.
  SELECT count(*)::int,
         round(percentile_cont(0.5) WITHIN GROUP (ORDER BY tc)::numeric, 2),
         stddev_pop(tc)
    INTO ev_cnt, ev_med, ev_sd
  FROM (
    SELECT COALESCE((event_data->>'celsius')::numeric, (event_data->>'temp_c')::numeric) AS tc
    FROM public.whoop_events
    WHERE user_id = p_user_id
      AND event_type = 'skin_temp_celsius'
      AND recorded_at >= day_start AND recorded_at < day_end
      AND COALESCE(event_data->>'via', '') IN ('event17', 'polar_sdk', 'sensor')
  ) t
  WHERE tc BETWEEN 28.0 AND 39.0;

  IF COALESCE(ev_cnt, 0) < 2 OR COALESCE(ev_sd, 0) < 0.005 THEN
    RETURN NULL;
  END IF;
  RETURN ev_med;
END;
$function$;

CREATE OR REPLACE FUNCTION public.nightly_autonomic(p_user_id uuid, p_date date)
RETURNS TABLE(
  o_resp numeric, o_rmssd_rr numeric, o_sdnn numeric, o_pnn50 numeric,
  o_sd1 numeric, o_sd2 numeric, o_sd_ratio numeric, o_n_segments integer,
  o_hr_dip numeric, o_dfa numeric, o_debt_h numeric, o_vo2 numeric,
  o_cog numeric, o_cog_label text
)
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

-- ── 4. v250 HR-invariant causal live sleep onset (RR-stillness + minute HR SD) ─

CREATE OR REPLACE FUNCTION public.detect_live_sleep_onset(
  p_user_id uuid,
  p_since timestamp with time zone,
  p_now timestamp with time zone DEFAULT now(),
  p_user_tz text DEFAULT 'Europe/Berlin'::text
)
RETURNS timestamp with time zone
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_onset timestamptz;
  v_rr_frac numeric;
  v_tot_rows bigint;
  rhr numeric;
  night_p05 int;
  adj int;
  thresh numeric;
BEGIN
  -- Check whether the stream in this window carries beat-to-beat RR intervals.
  -- Optical PPG drops RR during wrist motion, making sustained high rr_pct + low minute HR SD
  -- an HR-invariant stillness gate that works on sober, drinking, and feverish nights alike.
  SELECT count(*),
         avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int)::numeric
    INTO v_tot_rows, v_rr_frac
  FROM public.realtime_health
  WHERE user_id = p_user_id AND recorded_at >= p_since AND recorded_at < p_now
    AND heart_rate BETWEEN 35 AND 220;

  IF COALESCE(v_tot_rows, 0) < 120 THEN
    RETURN NULL;
  END IF;

  IF COALESCE(v_rr_frac, 0) >= 0.05 THEN
    WITH mb AS (
      SELECT date_trunc('minute', recorded_at) AS m_ts,
             avg(heart_rate)::numeric AS hr,
             coalesce(stddev_pop(heart_rate), 0)::numeric AS sd,
             avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int)::numeric AS rr_f
      FROM public.realtime_health
      WHERE user_id = p_user_id
        AND recorded_at >= p_since - interval '3 hours'
        AND recorded_at < p_now
        AND heart_rate BETWEEN 35 AND 220
      GROUP BY 1
    ),
    sm AS (
      SELECT m_ts, hr, sd, rr_f,
             avg(rr_f) OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '29 min' FOLLOWING) AS rr30,
             avg(sd)   OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '29 min' FOLLOWING) AS sd30,
             avg(hr)   OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '29 min' FOLLOWING) AS hr30,
             count(*)  OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '29 min' FOLLOWING) AS n30,
             avg(rr_f) OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '59 min' FOLLOWING) AS rr60,
             avg(sd)   OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '59 min' FOLLOWING) AS sd60,
             avg(hr)   OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '59 min' FOLLOWING) AS hr60,
             count(*)  OVER (ORDER BY m_ts RANGE BETWEEN CURRENT ROW AND interval '59 min' FOLLOWING) AS n60,
             avg(hr)   OVER (ORDER BY m_ts RANGE BETWEEN interval '180 min' PRECEDING AND interval '15 min' PRECEDING) AS pre_hr
      FROM mb
    )
    SELECT min(m_ts) INTO v_onset
    FROM sm
    WHERE m_ts >= p_since
      AND extract(hour FROM m_ts AT TIME ZONE p_user_tz) NOT BETWEEN 11 AND 19
      AND n30 >= 24 AND rr30 >= 0.65 AND sd30 <= 3.0 AND hr30 <= 82
      AND n60 >= 45 AND rr60 >= 0.68 AND sd60 <= 3.5 AND hr60 <= 80
      AND (pre_hr IS NULL OR hr30 <= pre_hr - 4);

    RETURN v_onset;
  END IF;

  -- Safe HR-only fallback when RR stream is absent (e.g., PPG-only waveform backfill).
  rhr := COALESCE(
    (SELECT median FROM public.personal_baselines WHERE user_id = p_user_id AND metric = 'resting_hr' AND window_days = 30),
    (SELECT baseline_resting_hr FROM public.current_state WHERE user_id = p_user_id),
    51);

  SELECT round(percentile_cont(0.05) WITHIN GROUP (ORDER BY heart_rate))::int
    INTO night_p05
  FROM public.realtime_health
  WHERE user_id = p_user_id AND recorded_at >= p_since AND recorded_at < p_now
    AND heart_rate BETWEEN 35 AND 220;

  IF night_p05 IS NULL THEN RETURN NULL; END IF;
  adj := 12 + GREATEST(0, night_p05 - 54);
  thresh := LEAST(rhr + 15, GREATEST(rhr + 11, LEAST(76, night_p05 + adj)));

  WITH mb AS (
    SELECT date_trunc('minute', recorded_at) AS m_ts,
           avg(heart_rate)::numeric AS hr_avg,
           coalesce(stddev_pop(heart_rate), 0)::numeric AS sd
    FROM public.realtime_health
    WHERE user_id = p_user_id AND recorded_at >= p_since AND recorded_at < p_now
      AND heart_rate BETWEEN 35 AND 220
    GROUP BY 1
  ),
  smoothed AS (
    SELECT m_ts, sd,
           avg(hr_avg) OVER (ORDER BY m_ts ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING) AS hr_smooth
    FROM mb
  ),
  flagged AS (
    SELECT m_ts, CASE WHEN hr_smooth < thresh AND sd <= 3.5 THEN 1 ELSE 0 END AS is_low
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
  SELECT min(m_ts) INTO v_onset
  FROM sustained
  WHERE fwd = 10 AND n = 10 AND last_ts - m_ts <= interval '15 minutes'
    AND hr_n >= 45 AND hr_low >= 0.8 * hr_n;

  RETURN v_onset;
END;
$function$;

-- ── 5. Cause-free autonomic deviation + competing-hypothesis engine (v250) ───

CREATE OR REPLACE FUNCTION public.assess_night_v250(
  p_user_id uuid,
  p_metric_date date,
  p_user_tz text DEFAULT 'Europe/Berlin'::text,
  p_persist boolean DEFAULT true
)
RETURNS public.night_assessments_v250
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  hm record;
  dn record;
  out_row public.night_assessments_v250;
  v_eve_start timestamptz := ((p_metric_date - 1)::text || ' 18:00:00')::timestamp AT TIME ZONE p_user_tz;
  v_ss timestamptz;
  v_se timestamptz;
  v_raw_med_rhr numeric;
  v_b_rhr numeric; v_s_rhr numeric;
  v_b_lnhrv numeric; v_s_lnhrv numeric; v_b_hrv numeric;
  v_b_h1 numeric; v_s_h1 numeric;
  v_b_sd1 numeric; v_s_sd1 numeric;
  v_b_pip numeric; v_s_pip numeric;
  v_b_rr numeric; v_s_rr numeric;
  v_b_still numeric; v_n_clean int := 0;
  v_still_m int := 0; v_sp25 numeric; v_sp50 numeric; v_mp50 numeric; v_err numeric;
  v_h1 numeric; v_h2 numeric; v_sl4 numeric; v_v1 numeric; v_v2 numeric; v_srr numeric;
  v_resp_med numeric; v_resp_uniq int := 0; v_resp_sd numeric; v_resp_clean boolean := false;
  v_temp_real boolean := false;
  v_pip numeric; v_dc numeric; v_dfa numeric;
  v_zr numeric; v_zh numeric; v_zh1 numeric; v_zsd1 numeric; v_zpip numeric; v_zrr numeric;
  v_wsum numeric := 0; v_acc numeric := 0; v_dev numeric; v_score int;
  v_still_d numeric := 0; v_gap numeric := 0; v_pk numeric := 0;
  v_ons_h numeric := 0; v_rising boolean := false; v_vr_low boolean := false;
  v_prev_q_hi boolean := false; v_next_q_hi boolean := false;
  v_ln float8; v_la float8; v_li float8; v_ll float8; v_mx float8;
  v_en float8; v_ea float8; v_ei float8; v_el float8; v_z float8;
  v_pn numeric; v_pa numeric; v_pi numeric; v_pl numeric;
  v_passive text; v_verdict text; v_conf text; v_reason text;
  v_has_breath boolean := false; v_is_ill_gt boolean := false;
  v_d_hr numeric; v_d_hrv numeric; v_e_hr numeric; v_e_hrv numeric;
  v_est numeric := NULL; v_blo int := NULL; v_bhi int := NULL;
  v_deep_flag text := 'unknown'; v_q_tier text := 'low';
  v_deep_pct numeric;
BEGIN
  SELECT * INTO hm FROM public.health_metrics
   WHERE user_id = p_user_id AND metric_date = p_metric_date;

  out_row.user_id := p_user_id;
  out_row.metric_date := p_metric_date;
  out_row.evening_date := p_metric_date - 1;
  out_row.assessed_at := now();

  IF NOT FOUND OR hm.sleep_complete IS NOT TRUE OR hm.sleep_start IS NULL OR hm.sleep_end IS NULL OR hm.resting_hr IS NULL THEN
    out_row.verdict := 'low_quality';
    out_row.passive_verdict := 'low_quality';
    out_row.confidence := 'low';
    out_row.quality_tier := 'incomplete';
    out_row.reason_line := 'Incomplete night — waiting for full sleep data.';
    out_row.legacy_alcohol_impact := hm.alcohol_impact;
    IF p_persist THEN
      INSERT INTO public.night_assessments_v250 VALUES (out_row.*)
      ON CONFLICT (user_id, metric_date) DO UPDATE SET
        verdict=EXCLUDED.verdict, passive_verdict=EXCLUDED.passive_verdict,
        confidence=EXCLUDED.confidence, quality_tier=EXCLUDED.quality_tier,
        reason_line=EXCLUDED.reason_line, drinks_est=NULL, drinks_band_lo=NULL, drinks_band_hi=NULL,
        legacy_alcohol_impact=EXCLUDED.legacy_alcohol_impact, assessed_at=now();
    END IF;
    RETURN out_row;
  END IF;

  v_ss := hm.sleep_start;
  v_se := hm.sleep_end;

  SELECT * INTO dn FROM public.drink_nights
   WHERE user_id = p_user_id AND night = p_metric_date;
  v_pk := COALESCE(dn.peak, 0);

  SELECT EXISTS (
    SELECT 1 FROM public.breath_readings
    WHERE user_id = p_user_id AND night = p_metric_date AND promille >= 0.05
  ) INTO v_has_breath;

  SELECT EXISTS (
    SELECT 1 FROM public.illness_ground_truth_labels
    WHERE user_id = p_user_id AND episode_date = p_metric_date
  ) INTO v_is_ill_gt;

  SELECT pip INTO v_pip FROM public.hr_fragmentation_nightly
   WHERE user_id = p_user_id AND night_date = p_metric_date;
  SELECT dc_ms INTO v_dc FROM public.autonomic_reflex_nightly
   WHERE user_id = p_user_id AND night_date = p_metric_date;
  SELECT dfa_core_median INTO v_dfa FROM public.dfa_nocturnal_nightly
   WHERE user_id = p_user_id AND night_date = p_metric_date;

  -- Check whether skin temp is backed by genuine multi-event thermometer readings.
  v_temp_real := public.clean_skin_temp_day(p_user_id, p_metric_date) IS NOT NULL;

  -- Non-circular 28-day rolling baseline (excludes labeled drinking/illness AND top-tail RHR spikes).
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY resting_hr)
    INTO v_raw_med_rhr
  FROM public.health_metrics
  WHERE user_id = p_user_id AND metric_date < p_metric_date AND metric_date >= p_metric_date - 28
    AND sleep_complete IS TRUE AND COALESCE(excluded, false) = false
    AND source IS DISTINCT FROM 'whoop_backfill' AND resting_hr > 0;
  v_raw_med_rhr := COALESCE(v_raw_med_rhr, 52);

  WITH base_pool AS (
    SELECT h.metric_date, h.resting_hr::numeric AS rhr, h.hrv_avg::numeric AS hrv,
           h.poincare_sd1::numeric AS sd1, h.respiratory_rate::numeric AS rr,
           d2.first_half_hr::numeric AS h1,
           hf.pip::numeric AS pip
    FROM public.health_metrics h
    LEFT JOIN public.drink_nights d2 ON d2.user_id = h.user_id AND d2.night = h.metric_date
    LEFT JOIN public.hr_fragmentation_nightly hf ON hf.user_id = h.user_id AND hf.night_date = h.metric_date
    WHERE h.user_id = p_user_id
      AND h.metric_date < p_metric_date AND h.metric_date >= p_metric_date - 35
      AND h.sleep_complete IS TRUE AND COALESCE(h.excluded, false) = false
      AND h.source IS DISTINCT FROM 'whoop_backfill' AND h.resting_hr > 0
      AND public.is_clean_baseline_night(p_user_id, h.metric_date)
      AND h.resting_hr <= v_raw_med_rhr + 3.5
      AND COALESCE(d2.peak, 0) < 60
  ),
  fb_pool AS (
    SELECT * FROM base_pool
    UNION ALL
    SELECT h.metric_date, h.resting_hr::numeric, h.hrv_avg::numeric, h.poincare_sd1::numeric,
           h.respiratory_rate::numeric, d2.first_half_hr::numeric, hf.pip::numeric
    FROM public.health_metrics h
    LEFT JOIN public.drink_nights d2 ON d2.user_id = h.user_id AND d2.night = h.metric_date
    LEFT JOIN public.hr_fragmentation_nightly hf ON hf.user_id = h.user_id AND hf.night_date = h.metric_date
    WHERE (SELECT count(*) FROM base_pool) < 5
      AND h.user_id = p_user_id
      AND h.metric_date < p_metric_date AND h.metric_date >= p_metric_date - 90
      AND h.sleep_complete IS TRUE AND COALESCE(h.excluded, false) = false
      AND h.source IS DISTINCT FROM 'whoop_backfill' AND h.resting_hr > 0
      AND h.resting_hr <= v_raw_med_rhr + 4.0
    ORDER BY 1 DESC LIMIT 21
  ),
  meds AS (
    SELECT count(*)::int AS n,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY rhr) AS mr,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY ln(hrv)) FILTER (WHERE hrv > 0) AS mlh,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY h1) FILTER (WHERE h1 > 0) AS mh1,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY sd1) FILTER (WHERE sd1 > 0) AS msd1,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY pip) FILTER (WHERE pip > 0) AS mpip,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY rr) FILTER (WHERE rr BETWEEN 12 AND 22) AS mrr
    FROM fb_pool
  )
  SELECT m.n,
         COALESCE(m.mr, 51),
         GREATEST(1.5, COALESCE(1.4826 * (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(rhr - m.mr)) FROM fb_pool), 1.5)),
         COALESCE(m.mlh, ln(49.0)),
         GREATEST(0.10, COALESCE(1.4826 * (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(ln(hrv) - m.mlh)) FROM fb_pool WHERE hrv > 0), 0.12)),
         COALESCE(m.mh1, COALESCE(m.mr, 51) + 7.0),
         GREATEST(2.0, COALESCE(1.4826 * (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(h1 - m.mh1)) FROM fb_pool WHERE h1 > 0), 2.0)),
         COALESCE(m.msd1, 34.0),
         GREATEST(2.5, COALESCE(1.4826 * (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(sd1 - m.msd1)) FROM fb_pool WHERE sd1 > 0), 3.5)),
         COALESCE(m.mpip, 57.0),
         GREATEST(2.0, COALESCE(1.4826 * (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(pip - m.mpip)) FROM fb_pool WHERE pip > 0), 2.5)),
         COALESCE(m.mrr, 16.2),
         GREATEST(0.4, COALESCE(1.4826 * (SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY abs(rr - m.mrr)) FROM fb_pool WHERE rr BETWEEN 12 AND 22), 0.4))
    INTO v_n_clean, v_b_rhr, v_s_rhr, v_b_lnhrv, v_s_lnhrv, v_b_h1, v_s_h1,
         v_b_sd1, v_s_sd1, v_b_pip, v_s_pip, v_b_rr, v_s_rr
  FROM meds m;
  v_b_hrv := exp(v_b_lnhrv);

  -- Clean evening still-minute HR baseline from already-assessed clean nights (or drunk_floor_baseline fallback).
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY still_p25_hr)
    INTO v_b_still
  FROM public.night_assessments_v250
  WHERE user_id = p_user_id AND metric_date < p_metric_date AND metric_date >= p_metric_date - 45
    AND still_p25_hr IS NOT NULL AND still_min_eve >= 10
    AND public.is_clean_baseline_night(p_user_id, metric_date)
    AND passive_verdict = 'normal';
  IF v_b_still IS NULL THEN
    SELECT COALESCE(percentile_cont(0.5) WITHIN GROUP (ORDER BY floor_bpm) - 4.0, 67.0)
      INTO v_b_still
    FROM public.drunk_floor_baseline
    WHERE user_id = p_user_id AND slot BETWEEN 36 AND 47;
  END IF;
  v_b_still := COALESCE(v_b_still, 67.0);

  -- Evening (18:00 -> sleep_start) stillness-split HR features.
  WITH eve AS (
    SELECT date_trunc('minute', recorded_at) AS mt,
           avg(heart_rate) AS hr,
           coalesce(stddev_pop(heart_rate), 0) AS sd,
           avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int) AS rr_f
    FROM public.realtime_health
    WHERE user_id = p_user_id
      AND recorded_at >= v_eve_start AND recorded_at < v_ss
      AND heart_rate BETWEEN 35 AND 220
    GROUP BY 1 HAVING count(*) >= 20
  )
  SELECT count(*) FILTER (WHERE rr_f >= 0.50 AND sd < 3.5)::int,
         round((percentile_cont(0.25) WITHIN GROUP (ORDER BY hr) FILTER (WHERE rr_f >= 0.50 AND sd < 3.5))::numeric, 1),
         round((percentile_cont(0.50) WITHIN GROUP (ORDER BY hr) FILTER (WHERE rr_f >= 0.50 AND sd < 3.5))::numeric, 1),
         round((percentile_cont(0.50) WITHIN GROUP (ORDER BY hr) FILTER (WHERE rr_f < 0.25))::numeric, 1),
         round((100.0 * avg(rr_f))::numeric, 1)
    INTO v_still_m, v_sp25, v_sp50, v_mp50, v_err
  FROM eve;

  -- Sleep-window time-since-onset features + stuck respiratory rate check.
  WITH slp AS (
    SELECT date_trunc('minute', recorded_at) AS mt,
           extract(epoch FROM date_trunc('minute', recorded_at) - v_ss) / 3600.0 AS h_in,
           extract(epoch FROM v_se - v_ss) / 3600.0 AS tot_h,
           avg(heart_rate) AS hr,
           avg(hrv_rmssd) FILTER (WHERE hrv_rmssd > 0 AND source IS DISTINCT FROM 'whoop_ble_backfill') AS rmssd,
           avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int) AS rr_f,
           avg(respiratory_rate) FILTER (WHERE respiratory_rate BETWEEN 8 AND 28 AND source IS DISTINCT FROM 'whoop_ble_backfill') AS resp
    FROM public.realtime_health
    WHERE user_id = p_user_id
      AND recorded_at >= v_ss AND recorded_at < v_se
      AND heart_rate BETWEEN 35 AND 220
    GROUP BY 1
  )
  SELECT round(avg(hr) FILTER (WHERE h_in < tot_h / 2.0)::numeric, 1),
         round(avg(hr) FILTER (WHERE h_in >= tot_h / 2.0)::numeric, 1),
         round(regr_slope(hr, h_in) FILTER (WHERE h_in < 4.0)::numeric, 2),
         round(avg(rmssd) FILTER (WHERE h_in < tot_h / 2.0)::numeric, 1),
         round(avg(rmssd) FILTER (WHERE h_in >= tot_h / 2.0)::numeric, 1),
         round((100.0 * avg(rr_f))::numeric, 1),
         round(percentile_cont(0.5) WITHIN GROUP (ORDER BY resp)::numeric, 1),
         count(DISTINCT round(resp::numeric, 1))::int,
         stddev_pop(resp)::numeric
    INTO v_h1, v_h2, v_sl4, v_v1, v_v2, v_srr, v_resp_med, v_resp_uniq, v_resp_sd
  FROM slp;

  v_resp_clean := COALESCE(v_resp_uniq, 0) >= 8 AND COALESCE(v_resp_sd, 0) > 0.05 AND v_resp_med BETWEEN 10 AND 24;

  -- Directional robust z-scores (positive = elevated autonomic load).
  v_zr := (hm.resting_hr - v_b_rhr) / v_s_rhr;
  v_zh := CASE WHEN hm.hrv_avg > 0 THEN (v_b_lnhrv - ln(hm.hrv_avg::float8))::numeric / v_s_lnhrv END;
  v_zh1 := CASE WHEN v_h1 IS NOT NULL THEN (v_h1 - v_b_h1) / v_s_h1 END;
  v_zsd1 := CASE WHEN hm.poincare_sd1 > 0 THEN (v_b_sd1 - hm.poincare_sd1::numeric) / v_s_sd1 END;
  v_zpip := CASE WHEN v_pip > 0 THEN (v_b_pip - v_pip) / v_s_pip END;
  v_zrr := CASE WHEN v_resp_clean THEN (v_resp_med - v_b_rr) / v_s_rr END;

  IF v_zr   IS NOT NULL THEN v_acc := v_acc + GREATEST(-2, LEAST(5, v_zr))   * 0.30; v_wsum := v_wsum + 0.30; END IF;
  IF v_zh1  IS NOT NULL THEN v_acc := v_acc + GREATEST(-2, LEAST(5, v_zh1))  * 0.25; v_wsum := v_wsum + 0.25; END IF;
  IF v_zh   IS NOT NULL THEN v_acc := v_acc + GREATEST(-2, LEAST(5, v_zh))   * 0.20; v_wsum := v_wsum + 0.20; END IF;
  IF v_zsd1 IS NOT NULL THEN v_acc := v_acc + GREATEST(-2, LEAST(5, v_zsd1)) * 0.15; v_wsum := v_wsum + 0.15; END IF;
  IF v_zpip IS NOT NULL THEN v_acc := v_acc + GREATEST(-2, LEAST(5, v_zpip)) * 0.10; v_wsum := v_wsum + 0.10; END IF;

  v_dev := CASE WHEN v_wsum > 0 THEN v_acc / v_wsum ELSE 0 END;
  v_score := round(GREATEST(0, LEAST(100, (v_dev / 4.0) * 100)))::int;

  v_still_d := CASE WHEN v_sp25 IS NOT NULL THEN v_sp25 - v_b_still ELSE 0 END;
  v_gap := CASE WHEN v_mp50 IS NOT NULL AND v_sp25 IS NOT NULL THEN v_mp50 - v_sp25 ELSE 0 END;
  v_rising := (v_h1 IS NOT NULL AND v_h2 IS NOT NULL AND (v_h2 - v_h1) > 1.0)
           OR (v_v1 IS NOT NULL AND v_v2 IS NOT NULL AND (v_v2 - v_v1) < -5.0);
  v_vr_low := COALESCE(dn.vr_seen, false) OR (v_err IS NOT NULL AND v_err < 16.0);

  v_ons_h := extract(hour FROM v_ss AT TIME ZONE p_user_tz) + extract(minute FROM v_ss AT TIME ZONE p_user_tz) / 60.0;
  IF v_ons_h >= 18 THEN v_ons_h := v_ons_h - 24.0; END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.health_metrics h2
    LEFT JOIN public.drink_nights d2 ON d2.user_id = h2.user_id AND d2.night = h2.metric_date
    WHERE h2.user_id = p_user_id AND h2.metric_date = p_metric_date - 1
      AND h2.resting_hr - v_b_rhr >= 3.0 AND COALESCE(d2.peak, 0) < 55
  ) INTO v_prev_q_hi;

  SELECT EXISTS (
    SELECT 1 FROM public.health_metrics h2
    LEFT JOIN public.drink_nights d2 ON d2.user_id = h2.user_id AND d2.night = h2.metric_date
    WHERE h2.user_id = p_user_id AND h2.metric_date IN (p_metric_date + 1, p_metric_date + 2)
      AND h2.resting_hr - v_b_rhr >= 3.0 AND COALESCE(d2.peak, 0) < 55
  ) INTO v_next_q_hi;

  -- Competing-hypothesis log-odds (low-DOF physics-grounded weights, softmax normalized).
  v_ln := 2.6 - 2.0 * GREATEST(0, v_dev)::float8;
  v_la := -1.2 + 0.9 * GREATEST(0, v_dev)::float8
        + CASE WHEN v_still_d >= 6 THEN 1.4 WHEN v_still_d >= 3 THEN 0.5 ELSE -0.6 END
        + CASE WHEN v_pk >= 60 THEN 0.8 ELSE -0.9 END
        + CASE WHEN v_zrr IS NOT NULL AND v_zrr >= 1.2 THEN 0.8 ELSE 0 END
        + CASE WHEN v_ons_h >= 1.5 THEN 0.6 WHEN v_ons_h < 0 THEN -0.5 ELSE 0 END
        - CASE WHEN v_rising THEN 1.0 ELSE 0 END
        - CASE WHEN v_next_q_hi THEN 1.2 ELSE 0 END
        - CASE WHEN v_prev_q_hi THEN 0.8 ELSE 0 END;
  v_li := -1.6 + 0.9 * GREATEST(0, v_dev)::float8
        + CASE WHEN v_pk < 55 AND v_dev >= 1.4 THEN 1.7 ELSE 0 END
        + CASE WHEN v_rising THEN 1.2 ELSE 0 END
        + CASE WHEN v_prev_q_hi THEN 1.3 ELSE 0 END
        + CASE WHEN v_next_q_hi THEN 1.4 ELSE 0 END
        + CASE WHEN v_ons_h < 0 THEN 0.7 ELSE -0.4 END;
  v_ll := -1.4 + 0.65 * GREATEST(0, v_dev)::float8
        + CASE WHEN v_vr_low THEN 1.0 ELSE 0 END
        + CASE WHEN v_still_d <= 3 THEN 0.9 ELSE -0.5 END
        + CASE WHEN v_gap >= 26 THEN 0.7 ELSE 0 END
        + CASE WHEN v_zrr IS NOT NULL AND v_zrr < 0.8 THEN 0.5 ELSE 0 END
        + CASE WHEN v_sl4 IS NOT NULL AND v_sl4 <= -3.5 THEN 0.9 ELSE 0 END;

  v_mx := GREATEST(v_ln, v_la, v_li, v_ll);
  v_en := exp(v_ln - v_mx); v_ea := exp(v_la - v_mx); v_ei := exp(v_li - v_mx); v_el := exp(v_ll - v_mx);
  v_z := v_en + v_ea + v_ei + v_el;
  v_pn := round((v_en / v_z)::numeric, 3);
  v_pa := round((v_ea / v_z)::numeric, 3);
  v_pi := round((v_ei / v_z)::numeric, 3);
  v_pl := round((v_el / v_z)::numeric, 3);

  -- Strict passive verdict (zero leakage from current night's human label).
  IF COALESCE(v_srr, 0) < 35 THEN
    v_passive := 'low_quality';
  ELSIF v_dev < 1.35 THEN
    v_passive := 'normal';
  ELSIF v_pi >= 0.45 AND v_pi > v_pa THEN
    v_passive := 'off_baseline_likely_illness';
  ELSIF v_pa >= 0.55 AND v_still_d >= 3.5 THEN
    v_passive := 'off_baseline_likely_alcohol';
  ELSE
    v_passive := 'off_baseline_ambiguous';
  END IF;

  -- Final verdict honors breath reading & explicit human corrections/labels.
  IF v_has_breath THEN
    v_verdict := 'breath_confirmed';
    v_conf := 'high';
    v_reason := format('Breath reading logged · RHR %s (vs %s), HRV %s (vs %s).',
                       hm.resting_hr, round(v_b_rhr), round(hm.hrv_avg, 1), round(v_b_hrv, 1));
  ELSIF v_is_ill_gt THEN
    v_verdict := 'label_confirmed_illness';
    v_conf := 'high';
    v_reason := format('Marked sick · RHR +%s bpm, HRV %s ms vs baseline.',
                       round(hm.resting_hr - v_b_rhr, 1), round(hm.hrv_avg - v_b_hrv, 1));
  ELSIF dn.label_source IN ('fabi', 'tap', 'correction') AND dn.label = 'sober' THEN
    v_verdict := CASE WHEN v_dev >= 1.35 THEN 'label_confirmed_sober_off_baseline' ELSE 'normal' END;
    v_conf := 'high';
    v_reason := CASE WHEN v_dev >= 1.35
                     THEN format('Marked sober · off baseline (%sσ): RHR %s vs %s, late/VR or stress load.',
                                 round(v_dev, 1), hm.resting_hr, round(v_b_rhr))
                     ELSE format('Normal baseline · RHR %s, HRV %s ms.', hm.resting_hr, round(hm.hrv_avg, 1)) END;
  ELSIF dn.label_source IN ('fabi', 'tap', 'correction') AND dn.label = 'drinking' THEN
    v_verdict := 'label_confirmed_alcohol';
    v_conf := CASE WHEN v_dev >= 1.8 THEN 'high' ELSE 'medium' END;
    v_reason := format('Confirmed drinking · RHR +%s bpm, HRV %s ms vs baseline.',
                       round(hm.resting_hr - v_b_rhr, 1), round(hm.hrv_avg - v_b_hrv, 1));
  ELSIF dn.label_source IN ('fabi', 'correction') AND dn.label = 'uncertain' THEN
    v_verdict := CASE WHEN v_dev >= 1.35 THEN 'off_baseline_ambiguous' ELSE 'normal' END;
    v_conf := 'low';
    v_reason := format('Marked unsure · deviation %sσ (RHR %s vs %s).',
                       round(v_dev, 1), hm.resting_hr, round(v_b_rhr));
  ELSE
    v_verdict := v_passive;
    IF v_passive = 'normal' THEN
      v_conf := 'high';
      v_reason := format('On baseline · RHR %s (norm %s), HRV %s ms.', hm.resting_hr, round(v_b_rhr), round(hm.hrv_avg, 1));
    ELSIF v_passive = 'off_baseline_likely_illness' THEN
      v_conf := CASE WHEN v_pi >= 0.75 THEN 'medium' ELSE 'low' END;
      v_reason := format('Off baseline (%sσ): quiet evening + high sleep HR (%s vs %s) — likely illness or recovery load, not alcohol.',
                         round(v_dev, 1), hm.resting_hr, round(v_b_rhr));
    ELSIF v_passive = 'off_baseline_likely_alcohol' THEN
      v_conf := CASE WHEN v_pa >= 0.80 THEN 'medium' ELSE 'low' END;
      v_reason := format('Off baseline (%sσ): still evening HR +%s bpm + RHR %s (vs %s) — likely alcohol (unconfirmed, no breath blow).',
                         round(v_dev, 1), round(v_still_d, 1), hm.resting_hr, round(v_b_rhr));
    ELSIF v_passive = 'low_quality' THEN
      v_conf := 'low';
      v_reason := format('Low beat-to-beat signal (%s%% RR during sleep) — skipped.', round(COALESCE(v_srr, 0)));
    ELSE
      v_conf := 'low';
      v_reason := format('Off baseline (%sσ): RHR %s vs %s — alcohol, late night/VR, or illness (HR alone cannot split them).',
                         round(v_dev, 1), hm.resting_hr, round(v_b_rhr));
    END IF;
  END IF;

  -- Apples-to-apples Grosicki 2026 per-drink band (1.2 bpm RHR, 1.65 ms HRV; 2.4/3.3 is the 2-drink +1 vs -1 contrast).
  IF v_verdict IN ('breath_confirmed', 'label_confirmed_alcohol', 'off_baseline_likely_alcohol') THEN
    v_d_hr := GREATEST(0, hm.resting_hr - v_b_rhr);
    v_d_hrv := GREATEST(0, v_b_hrv - COALESCE(hm.hrv_avg, v_b_hrv));
    v_e_hr := v_d_hr / 1.2;
    v_e_hrv := v_d_hrv / 1.65;
    IF v_d_hr > 0 OR v_d_hrv > 0 THEN
      v_est := round(GREATEST(1.0, LEAST(12.0, (v_e_hr + v_e_hrv) / 2.0)) * 2.0) / 2.0;
      v_blo := GREATEST(1, floor(LEAST(v_e_hr, v_e_hrv) * 0.8))::int;
      v_bhi := LEAST(12, ceil(GREATEST(v_e_hr, v_e_hrv) * 1.1))::int;
      IF v_bhi < v_blo THEN v_bhi := v_blo; END IF;
    END IF;
  END IF;

  -- Deep sleep sanity check vs adult healthy share (10-28%, 35-150 min).
  IF hm.deep_sleep_min IS NOT NULL AND hm.sleep_hours > 0 THEN
    v_deep_pct := 100.0 * hm.deep_sleep_min / (hm.sleep_hours * 60.0);
    v_deep_flag := CASE
      WHEN hm.deep_sleep_min < 35 OR v_deep_pct < 9 THEN 'low'
      WHEN hm.deep_sleep_min > 150 OR v_deep_pct > 28 THEN 'high_check_staging'
      ELSE 'normal'
    END;
  END IF;

  v_q_tier := CASE
    WHEN COALESCE(v_srr, 0) >= 70 AND v_resp_clean THEN 'high'
    WHEN COALESCE(v_srr, 0) >= 50 THEN 'medium'
    ELSE 'low'
  END;

  out_row.base_rhr := round(v_b_rhr, 2);
  out_row.base_hrv := round(v_b_hrv, 2);
  out_row.base_h1_hr := round(v_b_h1, 2);
  out_row.base_sd1 := round(v_b_sd1, 2);
  out_row.base_pip := round(v_b_pip, 2);
  out_row.base_rr := round(v_b_rr, 2);
  out_row.base_still_p25 := round(v_b_still, 1);
  out_row.base_n_clean := v_n_clean;
  out_row.z_rhr := round(v_zr, 2);
  out_row.z_hrv := round(v_zh, 2);
  out_row.z_h1_hr := round(v_zh1, 2);
  out_row.z_sd1 := round(v_zsd1, 2);
  out_row.z_pip := round(v_zpip, 2);
  out_row.z_resp := round(v_zrr, 2);
  out_row.deviation_sigma := round(v_dev, 2);
  out_row.deviation_score := v_score;
  out_row.p_normal := v_pn;
  out_row.p_alcohol := v_pa;
  out_row.p_illness := v_pi;
  out_row.p_arousal_late := v_pl;
  out_row.verdict := v_verdict;
  out_row.passive_verdict := v_passive;
  out_row.confidence := v_conf;
  out_row.reason_line := v_reason;
  out_row.drinks_est := v_est;
  out_row.drinks_band_lo := v_blo;
  out_row.drinks_band_hi := v_bhi;
  out_row.rr_eve_pct := v_err;
  out_row.rr_sleep_pct := v_srr;
  out_row.still_min_eve := v_still_m;
  out_row.still_p25_hr := v_sp25;
  out_row.still_p25_delta := round(v_still_d, 1);
  out_row.move_p50_hr := v_mp50;
  out_row.resp_clean := v_resp_clean;
  out_row.resp_distinct := v_resp_uniq;
  out_row.temp_real := v_temp_real;
  out_row.deep_sleep_min := hm.deep_sleep_min;
  out_row.deep_sleep_flag := v_deep_flag;
  out_row.quality_tier := v_q_tier;
  out_row.legacy_alcohol_impact := hm.alcohol_impact;
  out_row.inputs := jsonb_build_object(
    'rhr', hm.resting_hr, 'hrv', hm.hrv_avg, 'sd1', hm.poincare_sd1, 'pip', v_pip,
    'dc_ms', v_dc, 'dfa', v_dfa, 'h1', v_h1, 'h2', v_h2, 'sl4', v_sl4,
    'v1', v_v1, 'v2', v_v2, 'peak', v_pk, 'vr_seen', COALESCE(dn.vr_seen, false),
    'resp_med', v_resp_med, 'rising_night', v_rising, 'prev_quiet_hi', v_prev_q_hi,
    'next_quiet_hi', v_next_q_hi, 'onset_h', round(v_ons_h, 2),
    'has_breath', v_has_breath, 'is_ill_gt', v_is_ill_gt,
    'dn_label', dn.label, 'dn_source', dn.label_source,
    'band', CASE WHEN v_blo IS NOT NULL THEN format('%s-%s', v_blo, v_bhi) END
  );

  IF p_persist THEN
    INSERT INTO public.night_assessments_v250 VALUES (out_row.*)
    ON CONFLICT (user_id, metric_date) DO UPDATE SET
      evening_date=EXCLUDED.evening_date,
      base_rhr=EXCLUDED.base_rhr, base_hrv=EXCLUDED.base_hrv, base_h1_hr=EXCLUDED.base_h1_hr,
      base_sd1=EXCLUDED.base_sd1, base_pip=EXCLUDED.base_pip, base_rr=EXCLUDED.base_rr,
      base_still_p25=EXCLUDED.base_still_p25, base_n_clean=EXCLUDED.base_n_clean,
      z_rhr=EXCLUDED.z_rhr, z_hrv=EXCLUDED.z_hrv, z_h1_hr=EXCLUDED.z_h1_hr,
      z_sd1=EXCLUDED.z_sd1, z_pip=EXCLUDED.z_pip, z_resp=EXCLUDED.z_resp,
      deviation_sigma=EXCLUDED.deviation_sigma, deviation_score=EXCLUDED.deviation_score,
      p_normal=EXCLUDED.p_normal, p_alcohol=EXCLUDED.p_alcohol,
      p_illness=EXCLUDED.p_illness, p_arousal_late=EXCLUDED.p_arousal_late,
      verdict=EXCLUDED.verdict, passive_verdict=EXCLUDED.passive_verdict,
      confidence=EXCLUDED.confidence, reason_line=EXCLUDED.reason_line,
      drinks_est=EXCLUDED.drinks_est, drinks_band_lo=EXCLUDED.drinks_band_lo, drinks_band_hi=EXCLUDED.drinks_band_hi,
      rr_eve_pct=EXCLUDED.rr_eve_pct, rr_sleep_pct=EXCLUDED.rr_sleep_pct,
      still_min_eve=EXCLUDED.still_min_eve, still_p25_hr=EXCLUDED.still_p25_hr,
      still_p25_delta=EXCLUDED.still_p25_delta, move_p50_hr=EXCLUDED.move_p50_hr,
      resp_clean=EXCLUDED.resp_clean, resp_distinct=EXCLUDED.resp_distinct, temp_real=EXCLUDED.temp_real,
      deep_sleep_min=EXCLUDED.deep_sleep_min, deep_sleep_flag=EXCLUDED.deep_sleep_flag,
      quality_tier=EXCLUDED.quality_tier, legacy_alcohol_impact=EXCLUDED.legacy_alcohol_impact,
      inputs=EXCLUDED.inputs, assessed_at=now();
  END IF;

  RETURN out_row;
END;
$function$;

GRANT EXECUTE ON FUNCTION public.assess_night_v250(uuid, date, text, boolean) TO authenticated, service_role;

-- ── 6. Fix assess_overnight_alcohol + idempotent overwriting stamp_alcohol_assessment ─

CREATE OR REPLACE FUNCTION public.assess_overnight_alcohol(
  p_user_id uuid,
  p_target_date date,
  p_user_tz text DEFAULT 'Europe/Berlin'::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  a public.night_assessments_v250;
  is_alc boolean;
BEGIN
  a := public.assess_night_v250(p_user_id, p_target_date, p_user_tz, true);
  is_alc := a.verdict IN ('breath_confirmed', 'label_confirmed_alcohol', 'off_baseline_likely_alcohol');

  RETURN jsonb_build_object(
    'detected', is_alc,
    'manual', a.verdict IN ('breath_confirmed', 'label_confirmed_alcohol'),
    'evening_date', a.evening_date,
    'metric_date', a.metric_date,
    'verdict', a.verdict,
    'passive_verdict', a.passive_verdict,
    'deviation_sigma', a.deviation_sigma,
    'deviation_score', a.deviation_score,
    'drinks_est', a.drinks_est,
    'drinks_band', CASE WHEN a.drinks_band_lo IS NOT NULL THEN jsonb_build_array(a.drinks_band_lo, a.drinks_band_hi) END,
    'confidence', CASE WHEN is_alc THEN a.confidence ELSE NULL END,
    'probabilities', jsonb_build_object(
      'normal', a.p_normal,
      'alcohol', a.p_alcohol,
      'illness', a.p_illness,
      'arousal_late', a.p_arousal_late
    ),
    'note', a.reason_line,
    'signals', a.inputs
  );
END;
$function$;

-- Idempotent, re-runnable, clears stale estimates when nights flip to sober/illness/ambiguous.
DROP FUNCTION IF EXISTS public.stamp_alcohol_assessment(uuid);
CREATE OR REPLACE FUNCTION public.stamp_alcohol_assessment(p_user_id uuid, p_days integer DEFAULT 14)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  d date;
  a public.night_assessments_v250;
  is_alc boolean;
BEGIN
  FOR d IN
    SELECT metric_date FROM public.health_metrics
    WHERE user_id = p_user_id
      AND metric_date >= (now() AT TIME ZONE 'Europe/Berlin')::date - p_days
      AND metric_date <= (now() AT TIME ZONE 'Europe/Berlin')::date
      AND sleep_complete IS TRUE
    ORDER BY metric_date ASC
  LOOP
    a := public.assess_night_v250(p_user_id, d, 'Europe/Berlin', true);
    is_alc := a.verdict IN ('breath_confirmed', 'label_confirmed_alcohol', 'off_baseline_likely_alcohol');

    UPDATE public.health_metrics
       SET alcohol_drinks_est  = CASE WHEN is_alc THEN a.drinks_est ELSE NULL END,
           alcohol_confidence  = CASE WHEN is_alc THEN a.confidence ELSE NULL END,
           alcohol_impact      = CASE WHEN is_alc THEN 1.0 ELSE NULL END,
           alcohol_assessed_at = now()
     WHERE user_id = p_user_id AND metric_date = d;
  END LOOP;
END;
$function$;
GRANT EXECUTE ON FUNCTION public.stamp_alcohol_assessment(uuid, integer) TO authenticated, service_role;

-- ── 7. Break circularity in drunk_confirm_nights & sync drunk_daily ──────────

CREATE OR REPLACE FUNCTION public.drunk_confirm_nights(
  p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid,
  p_days integer DEFAULT 3
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  r record;
  a public.night_assessments_v250;
  v_label text;
  v_src text;
  v_n int := 0;
  v_med numeric;
  v_fmed numeric;
BEGIN
  -- Refresh first_half_hr for completed nights in window.
  INSERT INTO public.drink_nights AS n (user_id, night, first_half_hr)
  SELECT p_user, h.metric_date, public.sleep_first_half_hr(p_user, h.metric_date)
    FROM public.health_metrics h
   WHERE h.user_id = p_user AND h.metric_date > current_date - p_days AND h.metric_date <= current_date
     AND h.sleep_complete IS TRUE
  ON CONFLICT (user_id, night) DO UPDATE SET first_half_hr = EXCLUDED.first_half_hr, updated_at = now();

  FOR r IN
    SELECT h.metric_date AS night, h.resting_hr AS rhr, d.label, d.label_source, d.first_half_hr AS fh
    FROM public.health_metrics h
    LEFT JOIN public.drink_nights d ON d.user_id = h.user_id AND d.night = h.metric_date
    WHERE h.user_id = p_user AND h.metric_date > current_date - p_days AND h.metric_date <= current_date
      AND h.sleep_complete IS TRUE AND h.resting_hr > 0
    ORDER BY h.metric_date ASC
  LOOP
    a := public.assess_night_v250(p_user, r.night, 'Europe/Berlin', true);
    v_med := a.base_rhr;
    v_fmed := a.base_h1_hr;

    IF r.label_source IN ('fabi', 'breath', 'tap', 'correction') THEN
      UPDATE public.drink_nights
         SET rhr = r.rhr,
             rhr_delta = round(r.rhr - a.base_rhr, 1),
             first_half_delta = CASE WHEN r.fh IS NOT NULL THEN round(r.fh - a.base_h1_hr, 1) END,
             updated_at = now()
       WHERE user_id = p_user AND night = r.night;
    ELSE
      v_label := CASE a.passive_verdict
        WHEN 'off_baseline_likely_alcohol' THEN 'drinking'
        WHEN 'off_baseline_likely_illness' THEN 'uncertain'
        WHEN 'off_baseline_ambiguous'      THEN 'uncertain'
        WHEN 'low_quality'                 THEN 'uncertain'
        ELSE 'sober'
      END;
      v_src := 'overnight';
      INSERT INTO public.drink_nights AS n (user_id, night, label, label_source, rhr, rhr_delta, first_half_delta)
      VALUES (p_user, r.night, v_label, v_src, r.rhr, round(r.rhr - a.base_rhr, 1),
              CASE WHEN r.fh IS NOT NULL THEN round(r.fh - a.base_h1_hr, 1) END)
      ON CONFLICT (user_id, night) DO UPDATE SET
        rhr = EXCLUDED.rhr, rhr_delta = EXCLUDED.rhr_delta, first_half_delta = EXCLUDED.first_half_delta,
        label = CASE WHEN n.label_source IN ('fabi','breath','tap','correction') THEN n.label ELSE EXCLUDED.label END,
        label_source = CASE WHEN n.label_source IN ('fabi','breath','tap','correction') THEN n.label_source ELSE EXCLUDED.label_source END,
        updated_at = now();
    END IF;
    v_n := v_n + 1;
  END LOOP;

  RETURN jsonb_build_object('nights', v_n, 'sober_rhr_median', v_med, 'sober_first_half_median', v_fmed);
END;
$function$;

-- ── 8. Break circular illness blindness (decouple CUSUM + illness_risk_now) ──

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
    ELSIF mand_alarms >= 1 OR (v_consec_hi >= 1 AND v_score >= 30) OR (mand_alarms + bonus_alarms >= 2) THEN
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

CREATE OR REPLACE FUNCTION public.illness_risk_now(p_user_id uuid, p_date date DEFAULT NULL::date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  d date;
  rhrmed numeric; rhrmad numeric; hrvmed numeric; hrvmad numeric;
  cur_rhr numeric; cur_hrv numeric; prev_rhr numeric; prev_hrv numeric; prev_date date;
  rhr_unreliable boolean; hrv_unreliable boolean;
  cur_rd numeric; cur_hd numeric; prev_rd numeric; prev_hd numeric;
  cur_comb numeric; prev_comb numeric; padj boolean; sustained boolean; spike boolean; escalate boolean;
  risk numeric; level text; note text;
  conf_alc boolean := false;
  v2_tier text; v2_score numeric; v2_alarms text;
  na record;
  c_watch constant numeric := 1.5;
  c_spike constant numeric := 2.3;
  c_sust  constant numeric := 1.5;
BEGIN
  IF p_date IS NULL THEN
    SELECT max(metric_date) INTO d FROM public.health_metrics
     WHERE user_id = p_user_id AND sleep_hours > 0 AND sleep_complete IS TRUE;
  ELSE
    d := p_date;
  END IF;

  SELECT med, COALESCE(rsd, 2.0) INTO rhrmed, rhrmad FROM public.health_signal_baseline(p_user_id, 'resting_hr', d, 30, 0);
  SELECT med, COALESCE(rsd, 4.0) INTO hrvmed, hrvmad FROM public.health_signal_baseline(p_user_id, 'hrv_avg', d, 30, 0);
  rhrmad := GREATEST(COALESCE(rhrmad, 2.0), 2.0);
  hrvmad := GREATEST(COALESCE(hrvmad, 4.0), 4.0);
  rhrmed := COALESCE(rhrmed, 51);
  hrvmed := COALESCE(hrvmed, 49);

  SELECT resting_hr, hrv_avg, illness_v2_tier, illness_v2_score,
         (SELECT string_agg(key, ',') FROM jsonb_each_text(illness_v2_signals->'alarms') WHERE value = 'true')
    INTO cur_rhr, cur_hrv, v2_tier, v2_score, v2_alarms
  FROM public.health_metrics WHERE user_id = p_user_id AND metric_date = d;

  SELECT resting_hr, hrv_avg, metric_date
    INTO prev_rhr, prev_hrv, prev_date
  FROM public.health_metrics
  WHERE user_id = p_user_id AND metric_date < d AND sleep_hours > 0 AND sleep_complete IS TRUE
  ORDER BY metric_date DESC LIMIT 1;

  IF cur_rhr IS NULL OR cur_hrv IS NULL THEN
    RETURN jsonb_build_object('risk', 0, 'level', 'no_data', 'note', 'No complete night to score.');
  END IF;

  rhr_unreliable := (cur_rhr < 30 OR cur_rhr > 95);
  hrv_unreliable := (cur_hrv <= 0 OR cur_hrv > 200);
  IF rhr_unreliable AND hrv_unreliable THEN
    RETURN jsonb_build_object('date', d, 'risk', 0, 'level', 'no_data',
      'note', 'Readings out of range — no clean resting signal to score.',
      'rhr', cur_rhr, 'hrv', cur_hrv, 'sustained', false, 'was_alcohol', false);
  END IF;

  SELECT verdict, p_illness, p_alcohol, deviation_sigma INTO na
  FROM public.night_assessments_v250 WHERE user_id = p_user_id AND metric_date = d;

  -- Only mark was_alcohol when CONFIRMED (breath / human label), never hide potential illness behind a guess.
  conf_alc := na.verdict IN ('breath_confirmed', 'label_confirmed_alcohol');

  cur_rd := CASE WHEN rhr_unreliable THEN 0 ELSE GREATEST(0, (cur_rhr - rhrmed) / rhrmad) END;
  cur_hd := CASE WHEN hrv_unreliable THEN 0 ELSE GREATEST(0, (hrvmed - cur_hrv) / hrvmad) END;
  cur_comb := LEAST(cur_rd, cur_hd);

  IF prev_rhr IS NOT NULL AND prev_hrv IS NOT NULL THEN
    prev_rd := GREATEST(0, (prev_rhr - rhrmed) / rhrmad);
    prev_hd := GREATEST(0, (hrvmed - prev_hrv) / hrvmad);
    prev_comb := LEAST(prev_rd, prev_hd);
  ELSE
    prev_comb := 0;
  END IF;

  padj := (prev_date IS NOT NULL AND (d - prev_date) <= 2);
  sustained := (padj AND cur_comb >= c_sust AND prev_comb >= c_sust);
  spike := (cur_comb >= c_spike);
  escalate := (sustained OR spike);

  IF conf_alc AND NOT sustained THEN
    level := 'clear'; risk := LEAST(20, round(cur_comb * 6));
    note := format('Signals off baseline (RHR %s vs %s, HRV %s vs %s) on a confirmed drinking night — still check symptoms if it stays high tomorrow.',
                   round(cur_rhr), round(rhrmed), round(cur_hrv, 1), round(hrvmed, 1));
  ELSIF cur_comb < c_watch AND COALESCE(v2_tier, 'green') = 'green' THEN
    level := 'clear'; risk := LEAST(24, round(GREATEST(cur_comb * 14, COALESCE(v2_score, 0) * 0.5)));
    note := format('All clear. RHR %s (norm %s), HRV %s (norm %s).',
                   round(cur_rhr), round(rhrmed), round(cur_hrv, 1), round(hrvmed, 1));
  ELSIF escalate OR v2_tier = 'red' OR na.verdict = 'label_confirmed_illness' THEN
    level := 'elevated';
    risk := LEAST(100, GREATEST(50, round(GREATEST(cur_comb * 26, COALESCE(v2_score, 50)))));
    IF na.verdict = 'off_baseline_likely_illness' OR na.verdict = 'label_confirmed_illness' THEN
      note := format('Off baseline: RHR %s (norm %s), HRV %s (norm %s) with quiet evening — matches illness or high recovery strain. Check symptoms.',
                     round(cur_rhr), round(rhrmed), round(cur_hrv, 1), round(hrvmed, 1));
    ELSE
      note := format('Off baseline: RHR %s (norm %s), HRV %s (norm %s) — alcohol, late night/VR, or illness produce the same heart signal. Check symptoms.',
                     round(cur_rhr), round(rhrmed), round(cur_hrv, 1), round(hrvmed, 1));
    END IF;
  ELSE
    level := 'watch';
    risk := LEAST(49, GREATEST(25, round(GREATEST(cur_comb * 18, COALESCE(v2_score, 25)))));
    note := format('Drifting off baseline (RHR %s vs %s, HRV %s vs %s%s) — keep an eye on symptoms and sleep.',
                   round(cur_rhr), round(rhrmed), round(cur_hrv, 1), round(hrvmed, 1),
                   CASE WHEN v2_alarms IS NOT NULL THEN ', CUSUM: ' || v2_alarms ELSE '' END);
  END IF;

  RETURN jsonb_build_object(
    'date', d, 'evening_date', d - 1, 'risk', risk, 'level', level, 'note', note,
    'rhr', cur_rhr, 'hrv', cur_hrv, 'base_rhr', round(rhrmed, 1), 'base_hrv', round(hrvmed, 1),
    'sustained', sustained, 'was_alcohol', conf_alc,
    'v2_tier', v2_tier, 'v2_score', v2_score,
    'p_illness', na.p_illness, 'p_alcohol', na.p_alcohol,
    'no_skin_temp_sensor', true
  );
END;
$function$;

-- ── 9. Upgrade live drunk_now with stillness gate, illness check & honest copy ─

CREATE OR REPLACE FUNCTION public.drunk_now(
  p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid,
  p_end timestamp with time zone DEFAULT now(),
  p_persist boolean DEFAULT true
)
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
  v_rr30 numeric; v_still_2h int := 0; v_still_hr numeric; v_sick_active boolean := false;
  v_motion_only boolean := false;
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
  v_note text := 'Heart rate alone cannot split alcohol from fever, stimulants, or late VR. Log a breath blow to anchor.';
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
  ppp := coalesce((c->>'promille_per_point')::numeric, 0.0125);
  anc_wait := coalesce((c->>'breath_min_wait')::int, 10); anc_hold := coalesce((c->>'breath_hold_h')::numeric, 6);
  sn_w0 := coalesce((c->>'night_scale_prior_w')::numeric, 400);
  v_basis := CASE WHEN c ? 'promille_per_point' THEN 'breath' ELSE 'prior' END;

  v_night := public.night_of(p_end);
  v_flag := public.drinking_tapped_night(p_user, v_night);
  v_closed := NOT v_flag AND (
    coalesce((SELECT NOT a.manual_drinking FROM public.alcohol_flags a
               WHERE a.user_id = p_user AND public.night_of(a.created_at) = v_night
               ORDER BY a.created_at DESC LIMIT 1), false)
    OR EXISTS (SELECT 1 FROM public.drink_nights dn
                WHERE dn.user_id = p_user AND dn.night = v_night
                  AND dn.label = 'sober' AND dn.label_source IN ('fabi','correction'))
    OR EXISTS (SELECT 1 FROM public.state_truth_log t
                WHERE t.user_id = p_user AND t.detector = 'drunk' AND lower(coalesce(t.corrected_state, '')) = 'sober'
                  AND t.ts <= p_end AND t.ts > p_end - interval '6 hours'));

  -- Active illness suppresses HR-only alcohol guesses (breath blows still anchor normally).
  SELECT EXISTS (
    SELECT 1 FROM public.illness_ground_truth_labels ig
    WHERE ig.user_id = p_user AND ig.episode_date BETWEEN v_night - 2 AND v_night
  ) OR EXISTS (
    SELECT 1 FROM public.health_metrics h
    WHERE h.user_id = p_user AND h.metric_date = v_night - 1 AND h.illness_v2_tier = 'red'
  ) INTO v_sick_active;

  SELECT n.opened_by INTO v_latched FROM public.drink_nights n
   WHERE n.user_id = p_user AND n.night = v_night AND n.opened_at <= p_end
     AND n.opened_by IN ('breath', 'tap', 'fabi');
  SELECT coalesce(v.vr_live_until > p_end, false) INTO v_vr FROM public.vrc_settings v WHERE v.user_id = p_user;
  v_vr := coalesce(v_vr, false);

  SELECT array_agg(floor_bpm ORDER BY slot) INTO v_base
    FROM public.drunk_floor_baseline WHERE user_id = p_user;
  IF coalesce(array_length(v_base, 1), 0) < 48 THEN
    RETURN jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v250', 'ts', p_end,
      'gated', NOT v_flag, 'alcohol_mode', v_flag, 'stage', NULL, 'label', 'unknown', 'confidence', 0,
      'reason', 'no_baseline', 'note', v_note);
  END IF;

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

  SELECT array_agg(x.ts ORDER BY x.ts), array_agg(x.promille ORDER BY x.ts), array_agg(x.kind ORDER BY x.ts) INTO v_bts, v_bpm, v_bk
    FROM public.breath_reading_kinds(p_user, p_end - make_interval(hours => lookback), p_end, anc_wait) x;
  v_bn := coalesce(array_length(v_bts, 1), 0);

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
        IF v_Ahr > v_Ahr_prev THEN v_A := v_A + (v_Ahr - v_Ahr_prev) * v_sn;
        ELSE v_A := greatest(0, v_A - k * v_dt / 60); END IF;
      ELSIF v_L > v_A THEN v_A := v_A + (v_L - v_A) * (1 - exp(-least(v_dt, 60) / tau));
      ELSE v_A := greatest(v_L, v_A - k * v_dt / 60); END IF;
    END IF;
    v_raw := least(4, floor(v_A / 20))::int;
    IF NOT v_asleep THEN
      IF v_raw > v_stage THEN v_stage := v_raw;
      ELSIF v_A < 20 * v_stage - hyst THEN v_stage := least(4, floor((v_A + hyst) / 20))::int; END IF;
    END IF;
    IF public.night_of(r.bkt) = v_night THEN
      IF v_asleep AND (v_h >= 21 OR v_h < ev_to) THEN v_slept := true; END IF;
      IF v_A > v_peak THEN v_peak := v_A; v_peak_at := r.bkt; END IF;
      IF v_first20 IS NULL AND v_A >= 20 THEN v_first20 := r.bkt; END IF;
    END IF;
    IF r.bkt <= p_end - interval '30 minutes' THEN v_A30 := v_A; END IF;
    v_last_bkt := r.bkt; v_last_med := r.med; v_last_floor := r.floor_bpm;
    v_last_base := v_base[v_slot + 1]; v_last_el := v_el;
  END LOOP;

  v_hit := false;
  WHILE v_bi <= v_bn LOOP
    v_cap := CASE WHEN v_hit THEN v_anc_pts ELSE v_A END;
    IF v_bk[v_bi] = 'mouth' THEN
      IF public.night_of(v_bts[v_bi]) = v_night THEN v_mouth := v_mouth + 1; END IF;
    ELSIF v_bk[v_bi] = 'anchor' OR v_bpm[v_bi] / ppp < v_cap THEN
      v_anc_at := v_bts[v_bi]; v_anc_pm := v_bpm[v_bi]; v_anc_pts := v_bpm[v_bi] / ppp; v_anc_L := v_Lraw; v_anc_kind := v_bk[v_bi];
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

  -- Signal coverage + RR-derived motion/stillness check (last 30m & last 2h).
  SELECT max(recorded_at),
         count(DISTINCT date_trunc('minute', recorded_at)) FILTER (WHERE recorded_at > p_end - interval '30 minutes'),
         round((100.0 * avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int)
                FILTER (WHERE recorded_at > p_end - interval '30 minutes'))::numeric, 1)
    INTO v_last, v_cov, v_rr30
  FROM public.realtime_health
  WHERE user_id = p_user AND recorded_at <= p_end AND recorded_at > p_end - interval '3 hours'
    AND heart_rate BETWEEN 30 AND 220;

  WITH m2 AS (
    SELECT date_trunc('minute', recorded_at) AS mt,
           avg(heart_rate) AS hr,
           coalesce(stddev_pop(heart_rate), 0) AS sd,
           avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int) AS rr_f
    FROM public.realtime_health
    WHERE user_id = p_user AND recorded_at <= p_end AND recorded_at > p_end - interval '2 hours'
      AND heart_rate BETWEEN 35 AND 220
    GROUP BY 1 HAVING count(*) >= 20
  )
  SELECT count(*) FILTER (WHERE rr_f >= 0.45 AND sd < 3.5)::int,
         round((percentile_cont(0.5) WITHIN GROUP (ORDER BY hr) FILTER (WHERE rr_f >= 0.45 AND sd < 3.5))::numeric, 1)
    INTO v_still_2h, v_still_hr
  FROM m2;

  v_age := round((extract(epoch from p_end - v_last) / 60)::numeric, 1);
  v_cov := least(1, coalesce(v_cov, 0) / 30.0);
  v_motion_only := COALESCE(v_rr30, 0) < 8.0 AND COALESCE(v_still_2h, 0) < 3;

  -- v250: only confirmed evidence (breath blow or explicit flag) auto-opens drinking/alarm mode.
  -- Pure HR rises report honestly as elevated/off-baseline without hijacking the smart alarm.
  v_src := CASE
    WHEN v_anc_live AND v_anc_pm >= 0.05 THEN 'breath'
    WHEN v_flag THEN 'tap'
    WHEN v_latched IS NOT NULL AND NOT v_closed THEN v_latched
    ELSE NULL
  END;
  v_open := v_src IS NOT NULL;
  v_asleep := v_asleep AND v_last_bkt > p_end - interval '15 minutes';
  v_gated := NOT (v_flag OR v_anc_live) OR v_asleep OR v_slept;

  v_reason := CASE
    WHEN v_last IS NULL OR v_age > stale THEN 'no_live_signal'
    WHEN v_cov < 0.50 THEN 'low_coverage'
    WHEN v_asleep THEN 'asleep'
    WHEN v_slept THEN 'after_sleep'
    WHEN v_anc_live THEN 'breath_anchored'
    WHEN v_flag THEN 'drinking_tonight'
    WHEN v_sick_active AND v_A >= show_at THEN 'illness_active'
    WHEN v_motion_only AND v_A >= show_at THEN 'active_motion_vr'
    WHEN v_A >= suspect_at AND NOT v_closed THEN 'elevated_hr_unconfirmed'
    ELSE 'not_flagged'
  END;

  v_status := CASE
    WHEN v_open THEN 'drinking'
    WHEN v_closed OR v_asleep OR v_slept OR v_cov < 0.50 THEN 'none'
    WHEN v_sick_active AND v_A >= show_at THEN 'illness_confounded'
    WHEN v_motion_only AND v_A >= show_at THEN 'active_motion'
    WHEN v_A >= suspect_at THEN 'likely'
    WHEN v_A >= show_at THEN 'unsure'
    ELSE 'none'
  END;

  -- Preserve ladder words ONLY when breath-anchored or explicitly flagged (BiostateNotifier contract).
  v_word := CASE v_status
    WHEN 'drinking' THEN CASE WHEN v_stage = 0 AND NOT v_flag THEN 'no rise yet' ELSE v_labels[v_stage + 1] END
    WHEN 'illness_confounded' THEN 'elevated HR (recent illness)'
    WHEN 'active_motion' THEN 'active / moving (low RR)'
    WHEN 'likely' THEN 'elevated HR (unconfirmed)'
    WHEN 'unsure' THEN 'slight HR rise'
    ELSE 'baseline'
  END;

  IF v_anc_live AND v_anc_h < 1.5 AND v_anc_pm < 0.05 AND v_A * ppp < 0.05 THEN
    v_word := 'sober';
    IF NOT v_open THEN v_status := 'none'; END IF;
  END IF;

  v_conf := round((v_cov * CASE
    WHEN v_anc_live THEN greatest(0.6, 0.95 - 0.1 * v_anc_h)
    WHEN v_flag THEN 0.75
    WHEN v_status = 'likely' THEN 0.40
    WHEN v_status = 'unsure' THEN 0.25
    WHEN v_status IN ('illness_confounded', 'active_motion') THEN 0.20
    ELSE 0.50
  END)::numeric, 2);

  v_half := CASE WHEN v_anc_live THEN least(25 * ppp, 0.05 + 0.05 * v_anc_h
              + 0.5 * greatest(0, v_A - greatest(0, v_anc_pts - k * v_anc_h)) * ppp) END;

  IF v_anc_live THEN
    v_note := CASE WHEN v_anc_kind = 'ceiling' THEN 'Capped by breath reading at ' ELSE 'Anchored to breath reading at ' END
              || to_char(v_anc_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')
              || ', then moved by HR. Estimate only — never for driving.';
  ELSIF v_status = 'illness_confounded' THEN
    v_note := 'Elevated HR while recovering from recent illness — alcohol not assumed without a breath blow.';
  ELSIF v_status = 'active_motion' THEN
    v_note := format('Active wrist motion (%s%% RR in 30m, %s still min in 2h) — VR/movement, not assumed alcohol.', COALESCE(v_rr30, 0), v_still_2h);
  ELSIF v_status = 'likely' THEN
    v_note := format('Still HR %s bpm (%s still min in 2h) — could be alcohol, fever, caffeine/stimulants, or stress. Blow to confirm.',
                     COALESCE(v_still_hr::text, round(v_last_floor)::text), v_still_2h);
  END IF;

  IF v_reason IN ('no_live_signal', 'low_coverage') THEN
    v_out := jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v250', 'ts', p_end,
      'gated', v_gated, 'alcohol_mode', v_flag, 'stage', NULL, 'label', 'unknown', 'status', 'unknown', 'confidence', 0,
      'detected', v_open, 'source', v_src, 'vr', v_vr,
      'reason', v_reason, 'data_age_min', v_age, 'as_of', v_last,
      'quality', jsonb_build_object('score', v_cov, 'coverage_frac', v_cov, 'rr_pct_30m', v_rr30, 'still_min_2h', v_still_2h),
      'last_intensity', round(v_A), 'peak_tonight', round(v_peak), 'note', v_note);
  ELSE
    v_out := jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v250', 'ts', p_end,
      'gated', v_gated, 'alcohol_mode', v_flag, 'reason', v_reason,
      'detected', v_open, 'source', v_src, 'vr', v_vr,
      'promille', CASE WHEN v_open THEN round(v_A * ppp, 2) ELSE NULL END,
      'promille_basis', CASE WHEN v_anc_live THEN 'breath_anchor' WHEN v_flag THEN v_basis ELSE 'hr_only_unconfirmed' END,
      'promille_range', CASE WHEN v_anc_live THEN jsonb_build_array(round(greatest(0, v_A * ppp - v_half), 2), round(v_A * ppp + v_half, 2))
                             WHEN v_open THEN jsonb_build_array(round(greatest(0, v_A - 25) * ppp, 2), round(least(100, v_A + 25) * ppp, 2))
                             ELSE NULL END,
      'breath', CASE WHEN v_anc_live THEN jsonb_build_object('at', v_anc_at, 'promille', v_anc_pm, 'minutes_ago', round(v_anc_h * 60), 'kind', v_anc_kind) END,
      'hr_intensity', round(v_Ahr), 'night_scale', round(v_sn, 2),
      'night_readings', jsonb_build_object('counted', v_used, 'capped', v_capped, 'not_yet', v_waiting, 'mouth', v_mouth),
      'hr_promille', round(v_Ahr * ppp, 2),
      'stage', CASE WHEN v_open THEN v_stage ELSE 0 END,
      'label', v_word, 'status', v_status, 'intensity', least(100, round(v_A)),
      'raw_stage', v_raw, 'raw_label', v_labels[coalesce(v_raw, 0) + 1],
      'range', jsonb_build_array(least(100, greatest(0, round(v_A) - 25)), least(100, round(v_A) + 25)),
      'trend', CASE WHEN v_A30 IS NULL THEN NULL WHEN v_A - v_A30 > 5 THEN 'rising'
                    WHEN v_A30 - v_A > 5 THEN 'falling' ELSE 'steady' END,
      'peak_tonight', round(v_peak), 'peak_at', v_peak_at, 'first_buzzed_at', v_first20,
      'clear_by_if_you_stop', CASE WHEN v_open AND v_A > 5 THEN p_end + make_interval(secs => ((v_A - 5) / k * 3600)::double precision) END,
      'suspected', v_A >= suspect_at,
      'illness_active', v_sick_active, 'motion_only', v_motion_only,
      'asleep', v_asleep, 'slept_tonight', v_slept,
      'confidence', v_conf,
      'hr', round(v_last_med, 1), 'floor_hr', round(v_last_floor, 1),
      'still_hr_2h', v_still_hr, 'still_min_2h', v_still_2h,
      'baseline_hr', round(v_last_base, 1), 'hr_rise', round(v_last_el, 1), 'elevation_bpm', round(v_last_el, 1),
      'quality', jsonb_build_object('score', v_cov, 'coverage_frac', v_cov, 'rr_pct_30m', v_rr30, 'still_min_2h', v_still_2h),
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
END;
$function$;

-- ── 10. Wire drunk_daily + recompute_health_metrics to stamp v250 automatically ─

CREATE OR REPLACE FUNCTION public.drunk_daily(p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_before jsonb; v_confirm jsonb; v_flipped int := 0; r record;
BEGIN
  SELECT coalesce(jsonb_object_agg(d::date::text, public.drinking_flagged_night(p_user, d::date)), '{}') INTO v_before
    FROM generate_series(current_date - 2, current_date, interval '1 day') d;

  FOR r IN SELECT d::date night FROM generate_series(current_date - 1, current_date, interval '1 day') d LOOP
    BEGIN
      PERFORM public.drunk_replay_peak(p_user, r.night);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'drunk_daily: replay % failed: %', r.night, SQLERRM;
    END;
  END LOOP;

  PERFORM public.compute_personal_baselines(p_user);
  v_confirm := public.drunk_confirm_nights(p_user, 4);
  PERFORM public.stamp_alcohol_assessment(p_user, 14);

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

  -- Keep illness CUSUM, plain-rule insights, and replay accuracy log fresh.
  BEGIN PERFORM public.illness_cusum_ensemble(p_user, (now() AT TIME ZONE 'Europe/Berlin')::date); EXCEPTION WHEN OTHERS THEN NULL; END;
  BEGIN PERFORM public.compute_plain_insights(p_user); EXCEPTION WHEN OTHERS THEN NULL; END;
  BEGIN PERFORM public.log_replay_accuracy(p_user, 60); EXCEPTION WHEN OTHERS THEN NULL; END;

  RETURN jsonb_build_object(
    'confirm', v_confirm,
    'rescored', v_flipped,
    'baseline', public.refresh_drunk_baseline(p_user, 35),
    'fit', public.fit_drunk_scale(p_user, true)
  );
END;
$function$;

-- ── 11. One-tap past-night correction RPC (NOT a manual drink-count logger!) ─

CREATE OR REPLACE FUNCTION public.correct_night_label(
  p_evening_date date,
  p_kind text,           -- 'sober' | 'sick' | 'vr_late' | 'unsure' | 'drinking'
  p_note text DEFAULT NULL,
  p_user_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(auth.uid(), p_user_id);
  v_metric_date date := p_evening_date + 1;
  v_label text;
  v_note text;
  a public.night_assessments_v250;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;

  IF p_kind NOT IN ('sober', 'sick', 'vr_late', 'unsure', 'drinking') THEN
    RAISE EXCEPTION 'invalid correction kind: %', p_kind USING ERRCODE = '22023';
  END IF;

  v_label := CASE p_kind
    WHEN 'sober'    THEN 'sober'
    WHEN 'sick'     THEN 'sober'
    WHEN 'vr_late'  THEN 'sober'
    WHEN 'unsure'   THEN 'uncertain'
    WHEN 'drinking' THEN 'drinking'
  END;

  v_note := COALESCE(p_note, CASE p_kind
    WHEN 'sick'    THEN 'marked sick via app'
    WHEN 'vr_late' THEN 'marked sober late/VR via app'
    WHEN 'sober'   THEN 'marked sober via app'
    WHEN 'unsure'  THEN 'marked unsure via app'
    ELSE 'corrected via app'
  END);

  INSERT INTO public.drink_nights(user_id, night, label, label_source, note, updated_at)
  VALUES (v_uid, v_metric_date, v_label, 'correction', v_note, now())
  ON CONFLICT (user_id, night) DO UPDATE SET
    label = EXCLUDED.label,
    label_source = 'correction',
    note = EXCLUDED.note,
    updated_at = now();

  IF p_kind = 'sick' THEN
    INSERT INTO public.illness_ground_truth_labels(user_id, episode_date, source, note)
    VALUES (v_uid, v_metric_date, 'app_correction', v_note)
    ON CONFLICT (user_id, episode_date, source) DO UPDATE SET note = EXCLUDED.note;
  ELSE
    DELETE FROM public.illness_ground_truth_labels
     WHERE user_id = v_uid AND episode_date = v_metric_date AND source = 'app_correction';
  END IF;

  PERFORM public.compute_personal_baselines(v_uid);
  a := public.assess_night_v250(v_uid, v_metric_date, 'Europe/Berlin', true);

  UPDATE public.health_metrics
     SET alcohol_drinks_est  = CASE WHEN a.verdict IN ('breath_confirmed','label_confirmed_alcohol','off_baseline_likely_alcohol') THEN a.drinks_est ELSE NULL END,
         alcohol_confidence  = CASE WHEN a.verdict IN ('breath_confirmed','label_confirmed_alcohol','off_baseline_likely_alcohol') THEN a.confidence ELSE NULL END,
         alcohol_impact      = CASE WHEN a.verdict IN ('breath_confirmed','label_confirmed_alcohol','off_baseline_likely_alcohol') THEN 1.0 ELSE NULL END,
         alcohol_assessed_at = now()
   WHERE user_id = v_uid AND metric_date = v_metric_date;

  PERFORM public.illness_cusum_ensemble(v_uid, v_metric_date);

  RETURN jsonb_build_object(
    'ok', true,
    'evening_date', p_evening_date,
    'metric_date', v_metric_date,
    'label', v_label,
    'verdict', a.verdict,
    'reason_line', a.reason_line,
    'drinks_est', a.drinks_est
  );
END;
$function$;

GRANT EXECUTE ON FUNCTION public.correct_night_label(date, text, text, uuid) TO authenticated, service_role;

-- Only confirmed evidence (tap, breath, fabi) counts as flagged before the morning settles.
CREATE OR REPLACE FUNCTION public.drinking_flagged_night(p_user_id uuid, p_night date)
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT public.drinking_tapped_night(p_user_id, p_night) OR (
    EXISTS (SELECT 1 FROM public.drink_nights n
             WHERE n.user_id = p_user_id AND n.night = p_night
               AND (
                 (n.label = 'drinking' AND n.label_source IN ('fabi', 'breath', 'overnight', 'correction'))
                 OR (n.opened_at IS NOT NULL AND n.opened_by IN ('tap', 'breath', 'fabi') AND n.label IS DISTINCT FROM 'sober')
               ))
    AND NOT coalesce((SELECT NOT a.manual_drinking FROM public.alcohol_flags a
                       WHERE a.user_id = p_user_id AND public.night_of(a.created_at) = p_night
                       ORDER BY a.created_at DESC LIMIT 1), false)
    AND coalesce((SELECT lower(t.corrected_state) FROM public.state_truth_log t
                   WHERE t.user_id = p_user_id AND t.detector = 'drunk' AND public.night_of(t.ts) = p_night
                     AND t.corrected_state IS NOT NULL
                   ORDER BY t.ts DESC LIMIT 1), '') <> 'sober')
$function$;

-- ── 12. EXPERIMENTAL (2σ): Nightly Autonomic Twin Finder (7D beat-to-beat k-NN) ─

CREATE OR REPLACE FUNCTION public.find_night_twins(
  p_user_id uuid,
  p_metric_date date,
  p_k integer DEFAULT 3
)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $fn$
  WITH pool AS (
    SELECT hm.metric_date,
           hm.metric_date - 1 AS evening_date,
           hm.resting_hr::float8 AS rhr,
           ln(NULLIF(hm.hrv_avg, 0)::float8) AS lnhrv,
           hm.poincare_sd1::float8 AS sd1,
           hm.poincare_ratio::float8 AS sd12,
           hf.pip::float8 AS pip,
           ar.dc_ms::float8 AS dc,
           nc.perm_entropy::float8 AS pe,
           hm.recovery_score::numeric AS rec,
           hm_next.recovery_score::numeric AS next_rec,
           hm_next.resting_hr AS next_rhr,
           hm_next2.resting_hr AS next2_rhr,
           dn.label AS dn_label,
           dn.label_source AS dn_source,
           EXISTS (SELECT 1 FROM public.illness_ground_truth_labels ig
                    WHERE ig.user_id = hm.user_id AND ig.episode_date = hm.metric_date) AS is_sick
    FROM public.health_metrics hm
    LEFT JOIN public.hr_fragmentation_nightly hf ON hf.user_id = hm.user_id AND hf.night_date = hm.metric_date
    LEFT JOIN public.autonomic_reflex_nightly ar ON ar.user_id = hm.user_id AND ar.night_date = hm.metric_date
    LEFT JOIN public.nonlinear_complexity_nightly nc ON nc.user_id = hm.user_id AND nc.night_date = hm.metric_date
    LEFT JOIN public.health_metrics hm_next  ON hm_next.user_id  = hm.user_id AND hm_next.metric_date  = hm.metric_date + 1 AND hm_next.sleep_complete IS TRUE
    LEFT JOIN public.health_metrics hm_next2 ON hm_next2.user_id = hm.user_id AND hm_next2.metric_date = hm.metric_date + 2 AND hm_next2.sleep_complete IS TRUE
    LEFT JOIN public.drink_nights dn ON dn.user_id = hm.user_id AND dn.night = hm.metric_date
    WHERE hm.user_id = p_user_id
      AND hm.sleep_complete IS TRUE
      AND COALESCE(hm.excluded, false) = false
      AND hm.source IS DISTINCT FROM 'whoop_backfill'
      AND hm.resting_hr > 0 AND hm.hrv_avg > 0
  ),
  stats AS (
    SELECT avg(rhr) mr, NULLIF(stddev_pop(rhr), 0) sr,
           avg(lnhrv) mh, NULLIF(stddev_pop(lnhrv), 0) sh,
           avg(sd1) ms1, NULLIF(stddev_pop(sd1), 0) ss1,
           avg(sd12) msr, NULLIF(stddev_pop(sd12), 0) ssr,
           avg(pip) mp, NULLIF(stddev_pop(pip), 0) sp,
           avg(dc) md, NULLIF(stddev_pop(dc), 0) sd,
           avg(pe) me, NULLIF(stddev_pop(pe), 0) se
    FROM pool
  ),
  tgt AS (SELECT * FROM pool WHERE metric_date = p_metric_date),
  dists AS (
    SELECT p.evening_date, p.metric_date,
           round(p.rhr::numeric) AS rhr,
           round(exp(p.lnhrv)::numeric, 1) AS hrv,
           round(p.sd1::numeric, 1) AS sd1,
           round(p.pip::numeric, 1) AS pip,
           round(p.dc::numeric, 2) AS dc_ms,
           p.rec, p.next_rec, p.next_rhr,
           CASE WHEN p.is_sick THEN 'sick'
                WHEN p.dn_source IN ('fabi','tap','breath','correction') THEN p.dn_label
                ELSE 'unlabeled' END AS tag,
           (
             CASE WHEN p.rhr   IS NOT NULL AND t.rhr   IS NOT NULL THEN 2.0 * power((p.rhr - t.rhr) / COALESCE(s.sr, 3), 2) ELSE 0 END +
             CASE WHEN p.lnhrv IS NOT NULL AND t.lnhrv IS NOT NULL THEN 1.5 * power((p.lnhrv - t.lnhrv) / COALESCE(s.sh, 0.2), 2) ELSE 0 END +
             CASE WHEN p.sd1   IS NOT NULL AND t.sd1   IS NOT NULL THEN 1.5 * power((p.sd1 - t.sd1) / COALESCE(s.ss1, 6), 2) ELSE 0 END +
             CASE WHEN p.sd12  IS NOT NULL AND t.sd12  IS NOT NULL THEN 1.0 * power((p.sd12 - t.sd12) / COALESCE(s.ssr, 0.4), 2) ELSE 0 END +
             CASE WHEN p.pip   IS NOT NULL AND t.pip   IS NOT NULL THEN 1.2 * power((p.pip - t.pip) / COALESCE(s.sp, 4), 2) ELSE 0 END +
             CASE WHEN p.dc    IS NOT NULL AND t.dc    IS NOT NULL THEN 1.0 * power((p.dc - t.dc) / COALESCE(s.sd, 1), 2) ELSE 0 END +
             CASE WHEN p.pe    IS NOT NULL AND t.pe    IS NOT NULL THEN 0.8 * power((p.pe - t.pe) / COALESCE(s.se, 0.015), 2) ELSE 0 END
           ) / NULLIF(
             (CASE WHEN p.rhr   IS NOT NULL AND t.rhr   IS NOT NULL THEN 2.0 ELSE 0 END +
              CASE WHEN p.lnhrv IS NOT NULL AND t.lnhrv IS NOT NULL THEN 1.5 ELSE 0 END +
              CASE WHEN p.sd1   IS NOT NULL AND t.sd1   IS NOT NULL THEN 1.5 ELSE 0 END +
              CASE WHEN p.sd12  IS NOT NULL AND t.sd12  IS NOT NULL THEN 1.0 ELSE 0 END +
              CASE WHEN p.pip   IS NOT NULL AND t.pip   IS NOT NULL THEN 1.2 ELSE 0 END +
              CASE WHEN p.dc    IS NOT NULL AND t.dc    IS NOT NULL THEN 1.0 ELSE 0 END +
              CASE WHEN p.pe    IS NOT NULL AND t.pe    IS NOT NULL THEN 0.8 ELSE 0 END), 0
           ) AS wmsd,
           (CASE WHEN p.rhr IS NOT NULL AND t.rhr IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN p.lnhrv IS NOT NULL AND t.lnhrv IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN p.sd1 IS NOT NULL AND t.sd1 IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN p.sd12 IS NOT NULL AND t.sd12 IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN p.pip IS NOT NULL AND t.pip IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN p.dc IS NOT NULL AND t.dc IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN p.pe IS NOT NULL AND t.pe IS NOT NULL THEN 1 ELSE 0 END) AS dims
    FROM pool p, tgt t, stats s
    WHERE p.metric_date <> t.metric_date
  ),
  top_k AS (
    SELECT *, round(sqrt(wmsd)::numeric, 3) AS dist
    FROM dists
    WHERE wmsd IS NOT NULL AND dims >= 3
    ORDER BY wmsd ASC
    LIMIT GREATEST(1, LEAST(p_k, 10))
  )
  SELECT jsonb_build_object(
    'metric_date', p_metric_date,
    'evening_date', p_metric_date - 1,
    'pool_nights', (SELECT count(*) FROM pool),
    'expected_next_day_recovery', (SELECT round(avg(next_rec)) FROM top_k WHERE next_rec IS NOT NULL),
    'expected_next_day_rhr', (SELECT round(avg(next_rhr), 1) FROM top_k WHERE next_rhr IS NOT NULL),
    'twins', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'evening_date', evening_date, 'metric_date', metric_date,
        'dist', dist, 'dims', dims, 'tag', tag,
        'rhr', rhr, 'hrv', hrv, 'sd1', sd1, 'pip', pip, 'dc_ms', dc_ms,
        'recovery', rec, 'next_day_recovery', next_rec, 'next_day_rhr', next_rhr
      ) ORDER BY wmsd ASC)
      FROM top_k
    ), '[]'::jsonb)
  );
$fn$;

GRANT EXECUTE ON FUNCTION public.find_night_twins(uuid, date, integer) TO authenticated, service_role;

-- ── 13. Replace Gemini guessing with plain deterministic server-side rules ───

CREATE OR REPLACE FUNCTION public.compute_plain_insights(
  p_user_id uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_batch text := 'rules_v250_' || to_char(now() AT TIME ZONE 'Europe/Berlin', 'YYYYMMDD');
  v_written int := 0;
  r record;
  v_d numeric;
  v_conf text;
  v_cval real;
BEGIN
  -- Archive stale speculative gemini & older rules rows so active set never self-contradicts.
  UPDATE public.cross_domain_insights
     SET active = false
   WHERE user_id = p_user_id AND active = true;

  -- Rule 1: Bedtime before vs after 01:00 CET on recovery (last 60 complete nights, min n>=5 each).
  WITH w AS (
    SELECT recovery_score::numeric AS rec, resting_hr::numeric AS rhr, hrv_avg::numeric AS hrv,
           CASE WHEN extract(hour FROM sleep_start AT TIME ZONE 'Europe/Berlin') >= 18
                     OR extract(hour FROM sleep_start AT TIME ZONE 'Europe/Berlin') < 1
                THEN 'early' ELSE 'late' END AS grp
    FROM public.health_metrics
    WHERE user_id = p_user_id AND sleep_complete IS TRUE AND COALESCE(excluded, false) = false
      AND source IS DISTINCT FROM 'whoop_backfill' AND recovery_score IS NOT NULL AND sleep_start IS NOT NULL
      AND metric_date >= CURRENT_DATE - 60
  )
  SELECT count(*) FILTER (WHERE grp='early')::int AS n1,
         avg(rec) FILTER (WHERE grp='early') AS m1, stddev_samp(rec) FILTER (WHERE grp='early') AS s1,
         avg(rhr) FILTER (WHERE grp='early') AS r1,
         count(*) FILTER (WHERE grp='late')::int AS n2,
         avg(rec) FILTER (WHERE grp='late') AS m2, stddev_samp(rec) FILTER (WHERE grp='late') AS s2,
         avg(rhr) FILTER (WHERE grp='late') AS r2
    INTO r FROM w;
  IF r.n1 >= 5 AND r.n2 >= 5 AND sqrt((COALESCE(r.s1,0)^2 + COALESCE(r.s2,0)^2)/2) > 0 THEN
    v_d := (r.m1 - r.m2) / sqrt((r.s1^2 + r.s2^2)/2);
    v_conf := CASE WHEN abs(v_d) >= 0.8 AND LEAST(r.n1,r.n2) >= 10 THEN 'high' WHEN abs(v_d) >= 0.4 THEN 'medium' ELSE 'low' END;
    v_cval := LEAST(0.95, GREATEST(0.35, round((0.4 + abs(v_d)*0.3)::numeric, 2)))::real;
    INSERT INTO public.cross_domain_insights
      (user_id, source, title, subtitle, evidence, domains, confidence, confidence_value,
       effect_description, effect_positive, data_quality_note, citations_ok, batch_id, active)
    VALUES (
      p_user_id, 'lucid',
      format('Asleep before 01:00 averages %s vs %s recovery', round(r.m1), round(r.m2)),
      format('60-day split (%s early vs %s late nights, Cohen d = %s)', r.n1, r.n2, round(v_d, 2)),
      format('Before 01:00: recovery %s, RHR %s bpm (n=%s). After 01:00: recovery %s, RHR %s bpm (n=%s).',
             round(r.m1,1), round(r.r1,1), r.n1, round(r.m2,1), round(r.r2,1), r.n2),
      'sleep,recovery', v_conf, v_cval,
      format('%s%s recovery points', CASE WHEN r.m1 >= r.m2 THEN '+' ELSE '' END, round(r.m1 - r.m2)),
      r.m1 >= r.m2, 'Deterministic server rule over complete non-backfill nights (confounded with weekend/drinking nights).',
      true, v_batch, true
    );
    v_written := v_written + 1;
  END IF;

  -- Rule 2: Sleep duration < 7.5h vs >= 8.0h on sober-clean nights only (removes drinking/illness confound!).
  WITH w AS (
    SELECT recovery_score::numeric AS rec, hrv_avg::numeric AS hrv,
           CASE WHEN sleep_hours >= 8.0 THEN 'full' WHEN sleep_hours < 7.5 THEN 'short' END AS grp
    FROM public.health_metrics
    WHERE user_id = p_user_id AND sleep_complete IS TRUE AND COALESCE(excluded, false) = false
      AND source IS DISTINCT FROM 'whoop_backfill' AND recovery_score IS NOT NULL
      AND public.is_clean_baseline_night(p_user_id, metric_date)
      AND metric_date >= CURRENT_DATE - 90
  )
  SELECT count(*) FILTER (WHERE grp='full')::int AS n1, avg(rec) FILTER (WHERE grp='full') AS m1, stddev_samp(rec) FILTER (WHERE grp='full') AS s1,
         count(*) FILTER (WHERE grp='short')::int AS n2, avg(rec) FILTER (WHERE grp='short') AS m2, stddev_samp(rec) FILTER (WHERE grp='short') AS s2
    INTO r FROM w;
  IF r.n1 >= 5 AND r.n2 >= 5 AND sqrt((COALESCE(r.s1,0)^2 + COALESCE(r.s2,0)^2)/2) > 0 THEN
    v_d := (r.m1 - r.m2) / sqrt((r.s1^2 + r.s2^2)/2);
    v_conf := CASE WHEN abs(v_d) >= 0.7 AND LEAST(r.n1,r.n2) >= 8 THEN 'high' WHEN abs(v_d) >= 0.35 THEN 'medium' ELSE 'low' END;
    v_cval := LEAST(0.95, GREATEST(0.35, round((0.4 + abs(v_d)*0.3)::numeric, 2)))::real;
    INSERT INTO public.cross_domain_insights
      (user_id, source, title, subtitle, evidence, domains, confidence, confidence_value,
       effect_description, effect_positive, data_quality_note, citations_ok, batch_id, active)
    VALUES (
      p_user_id, 'lucid',
      format('On clean nights, 8h+ sleep averages %s vs %s recovery (<7.5h)', round(r.m1), round(r.m2)),
      format('90-day de-confounded split (%s vs %s clean nights, d = %s)', r.n1, r.n2, round(v_d, 2)),
      format('Clean nights only (drinking and illness removed). >=8.0h: %s (n=%s). <7.5h: %s (n=%s).',
             round(r.m1,1), r.n1, round(r.m2,1), r.n2),
      'sleep,recovery', v_conf, v_cval,
      format('%s%s recovery points', CASE WHEN r.m1 >= r.m2 THEN '+' ELSE '' END, round(r.m1 - r.m2)),
      r.m1 >= r.m2, 'Excludes labeled drinking and illness nights so long sick sleeps do not invert the slope.',
      true, v_batch, true
    );
    v_written := v_written + 1;
  END IF;

  -- Rule 3: Post-off-baseline rebound rate (how fast your RHR returns to baseline on the next quiet night).
  WITH seq AS (
    SELECT a.metric_date, a.base_rhr,
           hm1.resting_hr AS rhr0, hm2.resting_hr AS rhr1, hm2.recovery_score AS rec1,
           a2.passive_verdict AS v1
    FROM public.night_assessments_v250 a
    JOIN public.health_metrics hm1 ON hm1.user_id = a.user_id AND hm1.metric_date = a.metric_date
    JOIN public.health_metrics hm2 ON hm2.user_id = a.user_id AND hm2.metric_date = a.metric_date + 1 AND hm2.sleep_complete IS TRUE
    JOIN public.night_assessments_v250 a2 ON a2.user_id = a.user_id AND a2.metric_date = a.metric_date + 1
    LEFT JOIN public.drink_nights dn2 ON dn2.user_id = a.user_id AND dn2.night = a.metric_date + 1
    WHERE a.user_id = p_user_id AND a.deviation_sigma >= 1.8
      AND COALESCE(dn2.peak, 0) < 55
      AND a.metric_date >= CURRENT_DATE - 90
  )
  SELECT count(*)::int AS n,
         count(*) FILTER (WHERE rhr1 <= base_rhr + 2)::int AS bounced,
         round(avg(rhr0 - rhr1)::numeric, 1) AS avg_drop,
         round(avg(rec1)::numeric) AS avg_rec1
    INTO r FROM seq;
  IF r.n >= 4 THEN
    INSERT INTO public.cross_domain_insights
      (user_id, source, title, subtitle, evidence, domains, confidence, confidence_value,
       effect_description, effect_positive, data_quality_note, citations_ok, batch_id, active)
    VALUES (
      p_user_id, 'lucid',
      format('RHR returns to baseline in 1 quiet night %s of %s times', r.bounced, r.n),
      format('Avg next-night RHR drop: -%s bpm · next recovery avg %s', r.avg_drop, r.avg_rec1),
      format('When a night ran >=1.8σ off baseline and the next evening stayed quiet, %s/%s normalized (<=base+2 bpm) on night +1. Staying high on night +2 is your strongest illness hint.',
             r.bounced, r.n),
      'recovery,autonomic', CASE WHEN r.n >= 8 THEN 'high' ELSE 'medium' END, 0.8::real,
      format('%s/%s 1-night rebound', r.bounced, r.n),
      true, 'Measured from night_assessments_v250 across the last 90 days.',
      true, v_batch, true
    );
    v_written := v_written + 1;
  END IF;

  -- Rule 4: De-polluted clean baseline + deep sleep norm + sensor honesty check.
  SELECT
    (SELECT round(median, 1) FROM public.personal_baselines WHERE user_id = p_user_id AND metric = 'resting_hr' AND window_days = 30) AS brhr,
    (SELECT round(median, 1) FROM public.personal_baselines WHERE user_id = p_user_id AND metric = 'hrv_avg' AND window_days = 30) AS bhrv,
    (SELECT n_obs FROM public.personal_baselines WHERE user_id = p_user_id AND metric = 'resting_hr' AND window_days = 30) AS bn,
    (SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY deep_sleep_min)::numeric)
       FROM public.health_metrics WHERE user_id = p_user_id AND metric_date >= CURRENT_DATE - 30 AND sleep_complete IS TRUE) AS dmed,
    (SELECT count(*) FILTER (WHERE deep_sleep_flag <> 'normal' AND deep_sleep_flag <> 'unknown')::int
       FROM public.night_assessments_v250 WHERE user_id = p_user_id AND metric_date >= CURRENT_DATE - 30) AS d_out,
    (SELECT count(*) FILTER (WHERE resp_clean IS FALSE)::int
       FROM public.night_assessments_v250 WHERE user_id = p_user_id AND metric_date >= CURRENT_DATE - 30 AND quality_tier <> 'incomplete') AS r_stuck
    INTO r;
  IF r.brhr IS NOT NULL THEN
    INSERT INTO public.cross_domain_insights
      (user_id, source, title, subtitle, evidence, domains, confidence, confidence_value,
       effect_description, effect_positive, data_quality_note, citations_ok, batch_id, active)
    VALUES (
      p_user_id, 'lucid',
      format('Clean baseline: RHR %s bpm · HRV %s ms (n=%s)', r.brhr, r.bhrv, r.bn),
      format('Deep sleep median %s min (%s outlier nights / 30d)', r.dmed, COALESCE(r.d_out, 0)),
      format('Computed from %s sober, healthy complete nights in 30d. Stuck respiratory-rate nights gated out: %s. No real BLE skin temp stream on current strap.',
             r.bn, COALESCE(r.r_stuck, 0)),
      'baseline,quality', 'high', 0.92::real,
      format('RHR %s · HRV %s', r.brhr, r.bhrv),
      true, 'Zero LLM text — computed directly from server SQL baselines.',
      true, v_batch, true
    );
    v_written := v_written + 1;
  END IF;

  RETURN v_written;
END;
$function$;

GRANT EXECUTE ON FUNCTION public.compute_plain_insights(uuid) TO authenticated, service_role;

-- ── 14. Monitoring: daily replay accuracy + cron/RR-quality alert logger ─────

CREATE OR REPLACE FUNCTION public.log_replay_accuracy(
  p_user_id uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid,
  p_days integer DEFAULT 60
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  r record;
  v_cron_stale boolean := false;
  v_last_cron timestamptz;
BEGIN
  SELECT
    count(*) FILTER (WHERE dn.label_source IN ('fabi','tap','breath','correction') AND dn.label IN ('drinking','sober'))::int AS n_lab,
    count(*) FILTER (WHERE dn.label_source IN ('fabi','tap','breath','correction') AND dn.label = 'drinking')::int AS n_drk,
    count(*) FILTER (WHERE dn.label_source IN ('fabi','tap','breath','correction') AND dn.label = 'sober')::int AS n_sob,
    count(*) FILTER (WHERE dn.label_source IN ('fabi','tap','breath','correction') AND dn.label = 'drinking' AND na.passive_verdict = 'off_baseline_likely_alcohol')::int AS tp,
    count(*) FILTER (WHERE dn.label_source IN ('fabi','tap','breath','correction') AND dn.label = 'drinking' AND na.passive_verdict = 'off_baseline_ambiguous')::int AS ambig,
    count(*) FILTER (WHERE dn.label_source IN ('fabi','tap','breath','correction') AND dn.label = 'drinking' AND na.passive_verdict = 'normal')::int AS fn,
    count(*) FILTER (WHERE dn.label_source IN ('fabi','tap','breath','correction') AND dn.label = 'sober'    AND na.passive_verdict = 'off_baseline_likely_alcohol')::int AS fp,
    count(*) FILTER (WHERE EXISTS (SELECT 1 FROM public.illness_ground_truth_labels ig WHERE ig.user_id = na.user_id AND ig.episode_date = na.metric_date)
                       AND na.passive_verdict = 'off_baseline_likely_illness')::int AS ill_hit,
    round(avg(na.rr_sleep_pct)::numeric, 1) AS avg_srr,
    count(*) FILTER (WHERE na.rr_sleep_pct IS NOT NULL AND na.rr_sleep_pct < 40)::int AS low_rr,
    count(*) FILTER (WHERE na.resp_clean IS FALSE AND na.quality_tier <> 'incomplete')::int AS stuck_rr
    INTO r
  FROM public.night_assessments_v250 na
  LEFT JOIN public.drink_nights dn ON dn.user_id = na.user_id AND dn.night = na.metric_date
  WHERE na.user_id = p_user_id AND na.metric_date >= CURRENT_DATE - p_days;

  INSERT INTO public.replay_accuracy_log
    (user_id, window_days, n_labeled, n_drinking, n_nondrinking,
     passive_tp, passive_ambig, passive_fn, passive_fp, passive_ill_hit,
     avg_sleep_rr, low_rr_nights, stuck_rr_nights, summary)
  VALUES (
    p_user_id, p_days, COALESCE(r.n_lab,0), COALESCE(r.n_drk,0), COALESCE(r.n_sob,0),
    COALESCE(r.tp,0), COALESCE(r.ambig,0), COALESCE(r.fn,0), COALESCE(r.fp,0), COALESCE(r.ill_hit,0),
    r.avg_srr, COALESCE(r.low_rr,0), COALESCE(r.stuck_rr,0),
    to_jsonb(r)
  );

  -- Check cron #52 freshness and latest night RR quality; log into health_watch_log when degraded.
  BEGIN
    SELECT max(start_time) INTO v_last_cron
    FROM cron.job_run_details WHERE jobid = 52 AND status = 'succeeded';
    v_cron_stale := v_last_cron IS NULL OR v_last_cron < now() - interval '26 hours';
    IF v_cron_stale THEN
      INSERT INTO public.health_watch_log(kind, at, detail)
      VALUES ('cron_52_stale', now(), jsonb_build_object('last_ok', v_last_cron));
    END IF;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  BEGIN
    INSERT INTO public.health_watch_log(kind, at, detail)
    SELECT 'low_sleep_rr_quality', now(),
           jsonb_build_object('metric_date', na.metric_date, 'rr_sleep_pct', na.rr_sleep_pct, 'quality_tier', na.quality_tier)
    FROM public.night_assessments_v250 na
    WHERE na.user_id = p_user_id
      AND na.metric_date = (now() AT TIME ZONE 'Europe/Berlin')::date
      AND na.rr_sleep_pct IS NOT NULL AND na.rr_sleep_pct < 40
      AND NOT EXISTS (
        SELECT 1 FROM public.health_watch_log w
        WHERE w.kind = 'low_sleep_rr_quality' AND w.at > now() - interval '18 hours'
      );
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  RETURN to_jsonb(r) || jsonb_build_object('cron_52_stale', v_cron_stale);
END;
$function$;

-- ── 15. Recompute hook: update v250 assessment after recompute_health_metrics ─
-- Also move cron #52 from 07:30 UTC (08:30 CET, while asleep!) to 10:15, 12:15, 15:15 UTC
-- (11:15, 13:15, 16:15 CET) so assessments always run post-wake AND re-run after late backfill.
DO $cron$
BEGIN
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobid = 52) THEN
    UPDATE cron.job
       SET schedule = '15 10,12,15 * * *',
           command  = 'SELECT public.stamp_alcohol_assessment(''372210e5-1dda-41b3-b759-5ff72293b8ff''::uuid, 14);'
     WHERE jobid = 52;
  END IF;
END $cron$;

-- Hook recompute_health_metrics end so any backfill/recompute immediately refreshes v250.
CREATE OR REPLACE FUNCTION public.recompute_health_metrics(p_user_id uuid, p_target_date date DEFAULT NULL::date)
RETURNS public.health_metrics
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

  -- v250: keep alcohol_drinks_est, confidence, and night_assessments_v250 synchronized after any recompute/backfill.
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

-- ── 16. Add non-blocking evening-keyed view for API & iOS consumers ──────────

CREATE OR REPLACE VIEW public.v_insights_nights_v250 WITH (security_invoker = true) AS
SELECT
  hm.user_id,
  hm.metric_date,
  (hm.metric_date - 1) AS evening_date,
  hm.recovery_score,
  hm.hrv_avg,
  hm.resting_hr,
  hm.strain_score,
  hm.sleep_start,
  hm.sleep_end,
  hm.sleep_hours,
  hm.deep_sleep_min,
  hm.respiratory_rate,
  hm.alcohol_impact,
  hm.alcohol_drinks_est,
  hm.alcohol_confidence,
  hm.illness_v2_score,
  hm.illness_v2_tier,
  na.deviation_sigma,
  na.deviation_score,
  na.verdict,
  na.passive_verdict,
  na.confidence AS v250_confidence,
  na.reason_line,
  na.drinks_band_lo,
  na.drinks_band_hi,
  na.p_normal,
  na.p_alcohol,
  na.p_illness,
  na.p_arousal_late,
  na.rr_sleep_pct,
  na.resp_clean,
  na.deep_sleep_flag,
  na.quality_tier
FROM public.health_metrics hm
LEFT JOIN public.night_assessments_v250 na
  ON na.user_id = hm.user_id AND na.metric_date = hm.metric_date;

GRANT SELECT ON public.v_insights_nights_v250 TO authenticated, service_role;

COMMIT;
