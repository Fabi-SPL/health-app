-- Migration v259: Whole-life multi-timescale allostatic & acute-vs-chronic attribution engine,
-- shared era-calibrated personal baseline layer (7d/28d/90d/365d/all-time + healthy reference anchor),
-- one-tap felt check-in & verdict correction RPCs, post-wake DFA/PRSA/PIP auto-compute fix,
-- and GDPR Art. 9 RLS hardening across backup and life-state tables.
-- Keeps smart alarm v258 and compute_recovery_score untouched (side-by-side per Dopewls).
-- Zero personal dated nights in this tracked file.
-- Rollback: supabase-migration-v259-rollback.sql

BEGIN;

-- 1. GDPR Art. 9 RLS hardening on historical backup tables
DO $rls$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'drink_nights_v250_backup',
    'health_metrics_v250_backup',
    'illness_ground_truth_labels_v250_backup',
    'realtime_health_hrv_v227_backup',
    'recovery_events_v250_backup'
  ] LOOP
    IF to_regclass('public.' || t) IS NOT NULL THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
      EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, anon, authenticated', t);
    END IF;
  END LOOP;
END
$rls$;

-- 2. Shared multi-timescale personal baseline table (era-separated, robust median/MAD + healthy anchor)
CREATE TABLE IF NOT EXISTS public.life_baselines_daily (
  user_id        uuid NOT NULL,
  metric_date    date NOT NULL,
  era            text NOT NULL,
  metric         text NOT NULL,
  med_7d         numeric,
  mad_7d         numeric,
  med_28d        numeric,
  mad_28d        numeric,
  med_90d        numeric,
  mad_90d        numeric,
  med_365d       numeric,
  mad_365d       numeric,
  med_all        numeric,
  mad_all        numeric,
  healthy_anchor numeric,
  dow_offset     numeric,
  season_offset  numeric,
  n_clean_28d    integer NOT NULL DEFAULT 0,
  n_clean_all    integer NOT NULL DEFAULT 0,
  computed_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, metric_date, metric)
);

ALTER TABLE public.life_baselines_daily ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.life_baselines_daily FROM PUBLIC, anon;
DROP POLICY IF EXISTS "life_baselines_daily_own" ON public.life_baselines_daily;
CREATE POLICY "life_baselines_daily_own" ON public.life_baselines_daily
  FOR SELECT TO authenticated USING (auth.uid() = user_id);
GRANT SELECT ON TABLE public.life_baselines_daily TO authenticated;
GRANT ALL ON TABLE public.life_baselines_daily TO service_role;

-- 3. Versioned daily whole-life state & orthogonal cause-attribution table
CREATE TABLE IF NOT EXISTS public.life_state_daily (
  user_id               uuid NOT NULL,
  metric_date           date NOT NULL,
  model_version         text NOT NULL DEFAULT 'v259',
  era                   text NOT NULL,
  data_status           text NOT NULL,
  quality_flags         text[] NOT NULL DEFAULT '{}',
  life_score_bio        smallint,
  life_score            smallint,
  status_word           text NOT NULL,
  confidence            numeric NOT NULL DEFAULT 0.5,
  uncertainty_pts       smallint NOT NULL DEFAULT 12,
  deficit_total         numeric NOT NULL DEFAULT 0,
  acute_24h_pts         numeric NOT NULL DEFAULT 0,
  acute_alcohol_pts     numeric NOT NULL DEFAULT 0,
  acute_sleep_clock_pts numeric NOT NULL DEFAULT 0,
  acute_strain_pts      numeric NOT NULL DEFAULT 0,
  week_7_14d_pts        numeric NOT NULL DEFAULT 0,
  week_sleep_debt_pts   numeric NOT NULL DEFAULT 0,
  week_circadian_pts    numeric NOT NULL DEFAULT 0,
  week_allostatic_pts   numeric NOT NULL DEFAULT 0,
  chronic_drift_pts     numeric NOT NULL DEFAULT 0,
  acute_share_pct       smallint NOT NULL DEFAULT 0,
  week_share_pct        smallint NOT NULL DEFAULT 0,
  chronic_share_pct     smallint NOT NULL DEFAULT 0,
  debt_fast_h           numeric NOT NULL DEFAULT 0,
  debt_slow_h           numeric NOT NULL DEFAULT 0,
  auto_fatigue_7d       numeric NOT NULL DEFAULT 0,
  auto_chronic_28d      numeric NOT NULL DEFAULT 0,
  strain_atl_7d         numeric NOT NULL DEFAULT 8.0,
  strain_ctl_28d        numeric NOT NULL DEFAULT 8.0,
  alc_hangover_state    numeric NOT NULL DEFAULT 0,
  cognitive_load_7d     numeric NOT NULL DEFAULT 0,
  onset_unwrapped_h     numeric,
  rhr                   integer,
  rhr_med_28d           numeric,
  rhr_healthy_ref       numeric,
  hrv                   numeric,
  hrv_med_28d           numeric,
  hrv_healthy_ref       numeric,
  sleep_h               numeric,
  strain_clean          numeric,
  recovery_old          numeric,
  felt_energy           smallint,
  is_clean_baseline     boolean NOT NULL DEFAULT false,
  is_alcohol_likely     boolean NOT NULL DEFAULT false,
  is_split_sleep        boolean NOT NULL DEFAULT false,
  verdict_tag           text,
  headline              text,
  cause_line            text,
  note                  text,
  computed_at           timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, metric_date)
);

CREATE INDEX IF NOT EXISTS life_state_daily_user_date_desc
  ON public.life_state_daily (user_id, metric_date DESC);
CREATE INDEX IF NOT EXISTS life_state_daily_clean_era
  ON public.life_state_daily (user_id, era, metric_date DESC)
  WHERE is_clean_baseline IS TRUE;

ALTER TABLE public.life_state_daily ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.life_state_daily FROM PUBLIC, anon;
DROP POLICY IF EXISTS "life_state_daily_own" ON public.life_state_daily;
CREATE POLICY "life_state_daily_own" ON public.life_state_daily
  FOR SELECT TO authenticated USING (auth.uid() = user_id);
GRANT SELECT ON TABLE public.life_state_daily TO authenticated;
GRANT ALL ON TABLE public.life_state_daily TO service_role;

-- 4. Causal full-history & incremental daily recompute function
CREATE OR REPLACE FUNCTION public.recompute_life_history(
  p_user_id uuid,
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL
)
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
      verdict_tag, headline, cause_line, note, computed_at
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
      v_vtag, v_headline, v_causeline, v_note, now()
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
      note = EXCLUDED.note, computed_at = now();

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

-- 5. Fast single-call read RPC for Today & Health (returns today's cause split, history summary, twins, and series)
CREATE OR REPLACE FUNCTION public.life_read(
  p_user_id uuid DEFAULT auth.uid(),
  p_date date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin')::date),
  p_days integer DEFAULT 950
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(p_user_id, auth.uid());
  v_today public.life_state_daily;
  v_twins jsonb;
  v_hist jsonb;
  v_span record;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> v_uid THEN
    RETURN jsonb_build_object('error', 'forbidden');
  END IF;

  SELECT * INTO v_today FROM public.life_state_daily
   WHERE user_id = v_uid AND metric_date <= p_date AND data_status <> 'missing'
   ORDER BY metric_date DESC LIMIT 1;

  SELECT count(*)::int AS total_days,
         count(*) FILTER (WHERE data_status <> 'missing')::int AS observed_days,
         min(metric_date)::text AS first_date,
         max(metric_date)::text AS last_date
    INTO v_span
    FROM public.life_state_daily
   WHERE user_id = v_uid;

  IF v_today.metric_date IS NOT NULL THEN
    BEGIN
      v_twins := public.find_night_twins(v_uid, v_today.metric_date, 3)->'twins';
    EXCEPTION WHEN OTHERS THEN
      v_twins := '[]'::jsonb;
    END;
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'd', s.metric_date,
    'sc', s.life_score,
    'bio', s.life_score_bio,
    'rec', s.recovery_old,
    'ac', s.acute_24h_pts,
    'wk', s.week_7_14d_pts,
    'ch', s.chronic_drift_pts,
    'alc', s.acute_alcohol_pts,
    'rhr', s.rhr,
    'hrv', s.hrv,
    'slp', s.sleep_h,
    'era', s.era,
    'st', s.data_status,
    'cf', s.confidence,
    'fe', s.felt_energy,
    'tag', s.verdict_tag
  ) ORDER BY s.metric_date ASC), '[]'::jsonb)
    INTO v_hist
    FROM (
      SELECT * FROM public.life_state_daily
      WHERE user_id = v_uid AND metric_date <= p_date
      ORDER BY metric_date DESC
      LIMIT GREATEST(7, LEAST(COALESCE(p_days, 950), 1500))
    ) s;

  RETURN jsonb_build_object(
    'model_version', 'v259',
    'today', to_jsonb(v_today),
    'span', jsonb_build_object(
      'total_days', COALESCE(v_span.total_days, 0),
      'observed_days', COALESCE(v_span.observed_days, 0),
      'first_date', v_span.first_date,
      'last_date', v_span.last_date
    ),
    'twins', COALESCE(v_twins, '[]'::jsonb),
    'series', v_hist
  );
END;
$function$;

GRANT EXECUTE ON FUNCTION public.life_read(uuid, date, integer) TO authenticated, service_role;

-- 6. One-tap 'How do you feel?' check-in RPC (updates today's score & calibrates future weights)
CREATE OR REPLACE FUNCTION public.log_felt_checkin(
  p_energy smallint,
  p_mood smallint DEFAULT NULL,
  p_note text DEFAULT NULL,
  p_source text DEFAULT 'app',
  p_user_id uuid DEFAULT auth.uid()
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(p_user_id, auth.uid());
  v_day date := (now() AT TIME ZONE 'Europe/Berlin')::date;
  v_id uuid;
BEGIN
  IF v_uid IS NULL OR (auth.uid() IS NOT NULL AND auth.uid() <> v_uid) THEN
    RAISE EXCEPTION 'forbidden';
  END IF;
  IF p_energy NOT BETWEEN 1 AND 5 THEN
    RAISE EXCEPTION 'energy must be 1..5';
  END IF;

  INSERT INTO public.felt_checkins (user_id, at, energy, mood, note, source)
  VALUES (v_uid, now(), p_energy, p_mood, p_note, COALESCE(p_source, 'app'))
  RETURNING id INTO v_id;

  PERFORM public.recompute_life_history(v_uid, v_day - 1, v_day);

  RETURN jsonb_build_object(
    'ok', true,
    'id', v_id,
    'day', v_day,
    'energy', p_energy,
    'today', (SELECT to_jsonb(s) FROM public.life_state_daily s WHERE s.user_id = v_uid AND s.metric_date = v_day)
  );
END;
$function$;

GRANT EXECUTE ON FUNCTION public.log_felt_checkin(smallint, smallint, text, text, uuid) TO authenticated, service_role;

-- 7. One-tap verdict correction RPC ('drank', 'sick', 'exhausted', 'sober', 'wrong')
CREATE OR REPLACE FUNCTION public.submit_life_verdict_correction(
  p_date date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin')::date),
  p_kind text DEFAULT 'exhausted',
  p_note text DEFAULT NULL,
  p_user_id uuid DEFAULT auth.uid()
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_uid uuid := COALESCE(p_user_id, auth.uid());
  v_day date := COALESCE(p_date, (now() AT TIME ZONE 'Europe/Berlin')::date);
  v_eve date := v_day - 1;
  v_k text := lower(trim(COALESCE(p_kind, '')));
BEGIN
  IF v_uid IS NULL OR (auth.uid() IS NOT NULL AND auth.uid() <> v_uid) THEN
    RAISE EXCEPTION 'forbidden';
  END IF;

  IF v_k IN ('drank', 'drinking', 'alcohol') THEN
    PERFORM public.correct_night_label(v_eve, 'drinking', COALESCE(p_note, 'app 1-tap: I drank'), v_uid);
  ELSIF v_k IN ('sick', 'ill', 'illness') THEN
    INSERT INTO public.illness_ground_truth_labels (user_id, episode_date, source, note)
    VALUES (v_uid, v_day, 'fabi', COALESCE(p_note, 'app 1-tap: sick'))
    ON CONFLICT (user_id, episode_date, source) DO UPDATE SET note = EXCLUDED.note;
    PERFORM public.correct_night_label(v_eve, 'sober', COALESCE(p_note, 'app 1-tap: sick, not alcohol'), v_uid);
    BEGIN PERFORM public.illness_cusum_ensemble(v_uid, v_day); EXCEPTION WHEN OTHERS THEN NULL; END;
  ELSIF v_k IN ('exhausted', 'just_exhausted', 'tired', 'sober') THEN
    PERFORM public.correct_night_label(v_eve, 'sober', COALESCE(p_note, 'app 1-tap: just exhausted / sober'), v_uid);
    IF v_k <> 'sober' AND NOT EXISTS (
      SELECT 1 FROM public.felt_checkins
      WHERE user_id = v_uid AND (at AT TIME ZONE 'Europe/Berlin')::date = v_day
    ) THEN
      INSERT INTO public.felt_checkins (user_id, at, energy, note, source)
      VALUES (v_uid, now(), 2, COALESCE(p_note, '1-tap: just exhausted'), 'verdict_chip');
    END IF;
  ELSIF v_k IN ('wrong', 'unsure', 'uncertain') THEN
    PERFORM public.correct_night_label(v_eve, 'uncertain', COALESCE(p_note, 'app 1-tap: verdict wrong'), v_uid);
  ELSE
    RAISE EXCEPTION 'invalid kind %', p_kind;
  END IF;

  BEGIN PERFORM public.assess_night_v250(v_uid, v_day, 'Europe/Berlin', true); EXCEPTION WHEN OTHERS THEN NULL; END;
  PERFORM public.recompute_life_history(v_uid, GREATEST(v_day - 7, '2024-01-01'::date), (now() AT TIME ZONE 'Europe/Berlin')::date);

  RETURN jsonb_build_object(
    'ok', true,
    'date', v_day,
    'kind', v_k,
    'today', (SELECT to_jsonb(s) FROM public.life_state_daily s WHERE s.user_id = v_uid AND s.metric_date = v_day)
  );
END;
$function$;

GRANT EXECUTE ON FUNCTION public.submit_life_verdict_correction(date, text, text, uuid) TO authenticated, service_role;

-- 8. Fix energy_read so Build 315 immediately stops claiming fake 14-night sleep surplus on split/exhausted weeks,
--    and surfaces the concise whole-life cause split alongside body-clock alertness while keeping JSON contract 100% intact.
CREATE OR REPLACE FUNCTION public.energy_read(
  p_user uuid,
  p_day date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin'::text))::date
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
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

  SELECT sleep_start, sleep_end, sleep_hours, recovery_score INTO v_night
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
        WHEN v_ls.deficit_total >= 18 THEN format('Life %s/100 (%s%% last night · %s%% week · %s%% drift)',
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
    CASE WHEN v_below7 > 0 THEN format('%s min foggy, worst %s', v_below7, to_char(v_low_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')) END);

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
    'recovery', v_rec, 'line', v_line,
    'note', 'Wellness estimate from strap timing and personal history, not a diagnosis or clearance to drive.');
END;
$function$;

-- 9. Update recompute_health_metrics so post-wake frontier metrics (DFA alpha1, PRSA DC, HR fragmentation PIP)
--    compute immediately on wake instead of staying NULL all day after 06:45 CET cron, AND incrementally update life_state_daily.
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
  BEGIN PERFORM public.sleep_stage_segments(p_user_id, target_date); EXCEPTION WHEN OTHERS THEN NULL; END;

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

NOTIFY pgrst, 'reload schema';

COMMIT;
