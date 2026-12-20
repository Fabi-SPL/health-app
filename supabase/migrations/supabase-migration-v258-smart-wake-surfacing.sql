-- v258: smart-wake causal surfacing, trough & REM guard, body-clock alignment on free mornings,
-- post-noon late-bedtime support, evening desk-sitting onset guard, post-interruption rebound shield,
-- bridge_logs decision telemetry, and morning wake receipt + live strap battery in existing V3 cards.
-- Rollback: supabase-migration-v258-rollback.sql

-- 1. Live onset detector: anchor HR cap to personal RHR (with alcohol-mode lift) so sitting calmly
-- at a desk at 70-78 bpm in the early evening never locks onset hours before bed.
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
  is_alc boolean;
  hr_cap30 numeric;
  hr_cap60 numeric;
BEGIN
  SELECT count(*),
         avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int)::numeric
    INTO v_tot_rows, v_rr_frac
  FROM public.realtime_health
  WHERE user_id = p_user_id AND recorded_at >= p_since AND recorded_at < p_now
    AND heart_rate BETWEEN 35 AND 220;

  IF COALESCE(v_tot_rows, 0) < 120 THEN
    RETURN NULL;
  END IF;

  rhr := COALESCE(
    (SELECT median FROM public.personal_baselines WHERE user_id = p_user_id AND metric = 'resting_hr' AND window_days = 30),
    (SELECT baseline_resting_hr FROM public.current_state WHERE user_id = p_user_id),
    51);
  is_alc := COALESCE(public.is_alcohol_mode(p_user_id, public.night_of(p_now)), false);

  IF COALESCE(v_rr_frac, 0) >= 0.05 THEN
    hr_cap30 := 82;
    hr_cap60 := 80;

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
      AND n30 >= 24 AND rr30 >= 0.65 AND sd30 <= 3.0
      AND n60 >= 45 AND rr60 >= 0.68 AND sd60 <= 3.5
      AND CASE
            WHEN NOT is_alc AND extract(hour FROM m_ts AT TIME ZONE p_user_tz) BETWEEN 20 AND 22
            THEN hr30 <= rhr + 12 AND hr60 <= rhr + 10 AND (pre_hr IS NULL OR hr30 <= pre_hr - 6)
            ELSE hr30 <= hr_cap30 AND hr60 <= hr_cap60 AND (pre_hr IS NULL OR hr30 <= pre_hr - 4)
          END;

    RETURN v_onset;
  END IF;

  SELECT round(percentile_cont(0.05) WITHIN GROUP (ORDER BY heart_rate))::int
    INTO night_p05
  FROM public.realtime_health
  WHERE user_id = p_user_id AND recorded_at >= p_since AND recorded_at < p_now
    AND heart_rate BETWEEN 35 AND 220;

  IF night_p05 IS NULL THEN RETURN NULL; END IF;
  adj := 12 + GREATEST(0, night_p05 - 54);
  thresh := LEAST(rhr + CASE WHEN is_alc THEN 23 ELSE 15 END,
                  GREATEST(rhr + 11, LEAST(CASE WHEN is_alc THEN 82 ELSE 74 END, night_p05 + adj)));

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

-- 2. Calibrated live sleep stage: derives RMSSD from rr_intervals when rolling hrv_rmssd is absent,
-- and replaces the flat 0.62 light bias so motionless floor troughs and REM bouts are not misread as light surfacing.
CREATE OR REPLACE FUNCTION public.live_sleep_stage(
  p_user_id uuid,
  p_at timestamp with time zone DEFAULT now(),
  p_win_min integer DEFAULT 5,
  p_since timestamp with time zone DEFAULT NULL::timestamp with time zone
)
RETURNS TABLE(stage text, p_awake numeric, p_deep numeric, p_rem numeric, p_light numeric, hr numeric, hr_pos numeric, hr_sd numeric, rmssd_rel numeric, n_min integer)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  since timestamptz; n_p05 numeric; n_p60 numeric; n_rm numeric; n_hist int;
  v_hr numeric; v_sd numeric; v_rm numeric; v_n int;
  pos numeric; rmr numeric; scale numeric;
  a numeric; d numeric; r numeric; l numeric; tot numeric;
BEGIN
  IF p_since IS NULL THEN
    SELECT sleep_onset_at INTO since FROM smart_wake_sessions
     WHERE user_id=p_user_id AND sleep_onset_at IS NOT NULL AND sleep_onset_at <= p_at
     ORDER BY armed_at DESC LIMIT 1;
    IF since IS NULL THEN
      SELECT sleep_start INTO since FROM health_metrics
       WHERE user_id=p_user_id AND sleep_start IS NOT NULL AND sleep_start <= p_at
       ORDER BY metric_date DESC LIMIT 1;
    END IF;
  ELSE
    since := p_since;
  END IF;
  since := GREATEST(COALESCE(since, p_at - interval '8 hours'), p_at - interval '11 hours');

  WITH rr_min AS (
    SELECT y.mi, sqrt(avg(y.d * y.d))::numeric AS rmssd
    FROM (
      SELECT date_trunc('minute', x.recorded_at) AS mi,
             x.rr - lag(x.rr) OVER (PARTITION BY date_trunc('minute', x.recorded_at) ORDER BY x.recorded_at, x.k) AS d
      FROM (SELECT r1.recorded_at, u.rr::numeric AS rr, u.k
              FROM realtime_health r1, unnest(r1.rr_intervals) WITH ORDINALITY u(rr, k)
             WHERE r1.user_id=p_user_id AND r1.recorded_at > since AND r1.recorded_at <= p_at
               AND r1.source = 'whoop_ble_backfill'
               AND r1.rr_intervals IS NOT NULL) x
      WHERE x.rr BETWEEN 300 AND 2000
    ) y
    WHERE abs(y.d) < 250
    GROUP BY y.mi
    HAVING count(*) >= 15
  ),
  m_base AS (
    SELECT date_trunc('minute', r1.recorded_at) AS mi,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY r1.heart_rate) AS m_hr,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY r1.hrv_rmssd)
             FILTER (WHERE r1.hrv_rmssd > 0 AND r1.source IS DISTINCT FROM 'whoop_ble_backfill') AS live_rm
    FROM realtime_health r1
    WHERE r1.user_id=p_user_id AND r1.heart_rate > 25
      AND r1.recorded_at > since AND r1.recorded_at <= p_at
    GROUP BY 1
  ),
  h AS (
    SELECT b.mi, b.m_hr, COALESCE(b.live_rm, rm.rmssd) AS m_rm
    FROM m_base b
    LEFT JOIN rr_min rm ON rm.mi = b.mi
  )
  SELECT count(*),
         percentile_cont(0.05) WITHIN GROUP (ORDER BY m_hr),
         percentile_cont(0.60) WITHIN GROUP (ORDER BY m_hr),
         percentile_cont(0.50) WITHIN GROUP (ORDER BY m_rm),
         avg(m_hr) FILTER (WHERE mi > p_at - make_interval(mins => p_win_min)),
         stddev_samp(m_hr) FILTER (WHERE mi > p_at - make_interval(mins => p_win_min)),
         avg(m_rm) FILTER (WHERE mi > p_at - make_interval(mins => p_win_min)),
         count(*) FILTER (WHERE mi > p_at - make_interval(mins => p_win_min))
    INTO n_hist, n_p05, n_p60, n_rm, v_hr, v_sd, v_rm, v_n
  FROM h;

  IF COALESCE(n_hist,0) < 60 OR n_p05 IS NULL THEN
    SELECT COALESCE(median, 52) INTO n_p05 FROM personal_baselines
     WHERE user_id=p_user_id AND metric='resting_hr' AND window_days=30 AND n_obs>=3;
    n_p05 := COALESCE(n_p05, 52); n_p60 := n_p05 + 4.5;
    SELECT COALESCE(NULLIF(median,0), 46) INTO n_rm FROM personal_baselines
     WHERE user_id=p_user_id AND metric='hrv_avg' AND window_days=30 AND n_obs>=3;
  END IF;
  n_rm  := GREATEST(COALESCE(n_rm, 46), 20);
  scale := GREATEST(3.0, COALESCE(n_p60, n_p05 + 4.5) - n_p05);

  IF v_n IS NULL OR v_n < 2 OR v_hr IS NULL THEN
    stage:=NULL; p_awake:=NULL; p_deep:=NULL; p_rem:=NULL; p_light:=NULL;
    hr:=v_hr; hr_pos:=NULL; hr_sd:=v_sd; rmssd_rel:=NULL; n_min:=COALESCE(v_n,0);
    RETURN NEXT; RETURN;
  END IF;

  v_sd := COALESCE(v_sd, 0);
  pos  := (v_hr - n_p05) / scale;
  rmr  := CASE WHEN v_rm IS NULL THEN NULL ELSE v_rm / n_rm END;

  -- Deep / trough: near the night's floor and metronome-flat.
  d := 0.45 * ramp01(0.75 - pos, 0, 0.60)
     + 0.35 * ramp01(1.50 - v_sd, 0, 1.00)
     + 0.20 * COALESCE(ramp01(rmr, 0.92, 1.22), 0.40);

  -- REM: lifted off the floor and variable, with HF vagal tone suppressed.
  r := 0.30 * ramp01(pos, 0.35, 1.10)
     + 0.28 * ramp01(v_sd, 1.2, 2.8)
     + 0.42 * COALESCE(ramp01(1.0 - rmr, -0.02, 0.28), 0.28);
  r := r * (1 - 0.80 * ramp01(pos, 2.0, 3.2));

  -- Light N1/N2 surfacing: lifted off the trough without chaotic REM variability.
  l := 0.24 + 0.42 * ramp01(pos, 0.55, 1.25) * (1 - 0.55 * ramp01(v_sd, 2.4, 4.5));

  -- Awake: clearly above sleeping range or swinging hard.
  a := 0.55 * ramp01(pos, 1.6, 2.9) + 0.45 * ramp01(v_sd, 2.8, 6.0);

  tot := GREATEST(0.001, a + d + r + l);
  p_awake := round(a/tot,3); p_deep := round(d/tot,3);
  p_rem := round(r/tot,3);   p_light := round(l/tot,3);
  stage := CASE greatest(a,d,r,l) WHEN a THEN 'awake' WHEN d THEN 'deep' WHEN r THEN 'rem' ELSE 'light' END;
  hr := round(v_hr,1); hr_pos := round(pos,3); hr_sd := round(v_sd,2);
  rmssd_rel := round(rmr,3); n_min := v_n;
  RETURN NEXT;
END;$function$;

-- 3. Causal wake check: requires sustained light surfacing and blocks both deep troughs and REM dreaming
-- (Stephan 2025: REM sleep inertia equals N3 deep once time of night is held).
CREATE OR REPLACE FUNCTION public.should_wake_now(
  p_user_id uuid,
  p_win_start timestamp with time zone,
  p_win_end timestamp with time zone,
  p_at timestamp with time zone DEFAULT now()
)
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
  ELSIF NOT near_end AND (s5.stage = 'rem' OR COALESCE(s5.p_rem, 0) >= 0.36) THEN
    wake := false; reason := 'REM dreaming — hold for light surfacing';
  ELSE
    SELECT * INTO s_prev FROM live_sleep_stage(p_user_id, p_at - interval '3 minutes', 5) z;
    IF s_prev.p_deep IS NOT NULL AND s_prev.p_deep < 0.30 AND COALESCE(s_prev.stage, 'light') <> 'deep' THEN
      wake := true;  reason := 'sustained light surfacing';
    ELSE
      wake := false; reason := 'light not yet sustained — hold';
    END IF;
  END IF;
  RETURN NEXT;
END;$function$;

-- 4. Unified smart-wake evaluator:
--  * counts only post-onset asleep minutes (blocks evening couch prepend inflation)
--  * extends past 12:00 noon when onset was late (03:00+ bedtimes no longer die at 12:00)
--  * uses sleep_night_minutes (same single source as v257 sleep screen) for deep & REM blocks
--  * honors realtime_health live 'awake' consensus on post-outage reconnects
--  * holds 45 min after a brief morning interruption + back-to-sleep so rebound cycles finish
--  * aligns free mornings (no deadline) with his 14-night body clock unless strong self-surfacing occurs
CREATE OR REPLACE FUNCTION public.smart_wake_evaluate(
  p_user_id uuid,
  p_now timestamp with time zone DEFAULT now()
)
RETURNS TABLE(
  session_id uuid,
  should_fire boolean,
  reason text,
  stage text,
  wake_score integer,
  deep_prob numeric,
  slept_h_so_far numeric,
  target_h numeric,
  earliest_wake_at timestamp with time zone,
  target_wake_at timestamp with time zone,
  backstop_at timestamp with time zone,
  recovery_pct numeric,
  status text
)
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
                  WHEN COALESCE(v_rem4,0) >= 2 OR s5.stage = 'rem' OR COALESCE(s5.p_rem,0) >= 0.36 THEN 'rem'
                  ELSE 'light' END;

  v_light_ok := sw_wake IS TRUE
            AND v_stage = 'light'
            AND COALESCE(v_deep4, 0) = 0
            AND COALESCE(v_rem4, 0) < 2
            AND COALESCE(v_aw4, 0) <= 1
            AND COALESCE(s5.hr, 0) >= COALESCE(v_floor, 52) + 3.5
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

-- 5. Cron runner: logs structured alarm decisions to bridge_logs inside the active window and on fires/closes.
CREATE OR REPLACE FUNCTION public.smart_wake_cron(p_now timestamp with time zone DEFAULT now())
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  u uuid; ev record; fired_count int := 0; v_title text; v_body text; tz text := 'Europe/Berlin';
  v_ctx jsonb; v_last_rt timestamptz; v_age_s int;
BEGIN
  FOR u IN
    SELECT DISTINCT user_id FROM smart_wake_sessions
     WHERE smart_wake_sessions.status IN ('armed','asleep','ready')
  LOOP
    SELECT * INTO ev FROM smart_wake_evaluate(u, p_now);
    IF ev.session_id IS NOT NULL AND ev.reason NOT IN ('awaiting_onset', 'safety_floor') THEN
      INSERT INTO smart_wake_trace(session_id, at, reason, stage, slept_h, target_h, should_fire, wake_score, deep_prob)
      VALUES (ev.session_id, p_now, ev.reason, ev.stage, ev.slept_h_so_far, ev.target_h, ev.should_fire, ev.wake_score, ev.deep_prob);
    END IF;

    -- Structured bridge_logs telemetry whenever inside or past the target window, firing, or closing.
    IF ev.session_id IS NOT NULL AND (
         ev.should_fire
         OR ev.reason IN ('deep_hold','rem_hold','trough_hold','body_clock_hold','rebound_cycle_hold',
                          'woke_on_own','stopped_by_you','night_over','false_start')
       ) THEN
      SELECT max(recorded_at) INTO v_last_rt FROM realtime_health
       WHERE user_id = u AND recorded_at > p_now - interval '2 hours' AND recorded_at <= p_now;
      v_age_s := CASE WHEN v_last_rt IS NULL THEN -1 ELSE GREATEST(0, round(extract(epoch FROM (p_now - v_last_rt)))::int) END;
      INSERT INTO bridge_logs(user_id, source, category, value, content)
      VALUES (
        u, 'server_cron', 'srv_smart_wake_eval',
        format('session=%s fire=%s reason=%s stage=%s slept=%sh target=%sh dp=%s age_s=%s',
               left(ev.session_id::text, 8), ev.should_fire, ev.reason, COALESCE(ev.stage,'?'),
               COALESCE(ev.slept_h_so_far::text,'?'), COALESCE(ev.target_h::text,'?'),
               COALESCE(ev.deep_prob::text,'null'), v_age_s),
        format('session=%s fire=%s reason=%s stage=%s slept=%sh target=%sh',
               left(ev.session_id::text, 8), ev.should_fire, ev.reason, COALESCE(ev.stage,'?'),
               COALESCE(ev.slept_h_so_far::text,'?'), COALESCE(ev.target_h::text,'?'))
      );
    END IF;

    IF ev.should_fire THEN
      IF ev.reason IN ('need_met_light', 'window_end') THEN
        v_title := '☀️ Light surfacing — good time to get up';
        v_body  := 'You slept '||ev.slept_h_so_far||' h of your '||ev.target_h||' h need and surfaced into light sleep.';
      ELSIF ev.reason = 'deadline_light' THEN
        v_title := '☀️ Light sleep before your deadline';
        v_body  := 'Light sleep within 30 min of your deadline ('||ev.slept_h_so_far||' h slept).';
      ELSIF ev.reason IN ('backstop_reached', 'latest_reached') THEN
        v_title := '⏰ Latest wake limit';
        v_body  := 'Reached your latest wake limit after '||ev.slept_h_so_far||' h asleep.';
      ELSIF ev.reason = 'backstop_blind' THEN
        v_title := '⏰ Latest wake limit';
        v_body  := 'Strap signal dropped overnight, ringing at your latest limit.';
      ELSE
        v_title := '⏰ Wake deadline';
        v_body  := 'Your set deadline ('||COALESCE(ev.slept_h_so_far::text,'?')||' h slept).';
      END IF;

      UPDATE smart_wake_sessions
         SET status='fired', fired_at=p_now, fired_reason=ev.reason,
             fired_stage=ev.stage, wake_score=ev.wake_score, recovery_pct=ev.recovery_pct, updated_at=now()
       WHERE id=ev.session_id;

      v_ctx := jsonb_build_object(
          'kind','smart_wake', 'priority','critical', 'alarm', true, 'session_id', ev.session_id,
          'reason', ev.reason, 'stage', ev.stage, 'wake_score', ev.wake_score,
          'slept_h', ev.slept_h_so_far, 'target_h', ev.target_h, 'recovery_pct', ev.recovery_pct);

      INSERT INTO notification_queue(user_id, type, scheduled_for, sent_at, title, body, context_data)
      VALUES (u, 'smart_wake', p_now, NULL, v_title, v_body, v_ctx);

      INSERT INTO nudges(user_id, title, message, deliver_at, delivered_at,
                         priority, channels, status, source, related_type, related_id, metadata)
      VALUES (u, v_title, v_body, p_now, p_now,
              'alarm', ARRAY['push'], 'delivered', 'health', 'health', ev.session_id, v_ctx);

      fired_count := fired_count + 1;
    ELSIF ev.reason IN ('woke_on_own', 'stopped_by_you', 'strap_quiet_late', 'night_over') THEN
      UPDATE smart_wake_sessions
         SET status='done', fired_reason=ev.reason, fired_stage=ev.stage, recovery_pct=ev.recovery_pct,
             notes = COALESCE(notes,'') || ' [' || ev.reason || ' at ' || to_char(p_now AT TIME ZONE tz,'HH24:MI')
                     || ', slept ' || COALESCE(ev.slept_h_so_far::text,'?') || ' of ' || ev.target_h || ' h]',
             updated_at=now()
       WHERE id=ev.session_id;
    ELSIF ev.reason = 'expire_no_onset' THEN
      UPDATE smart_wake_sessions SET status='expired', updated_at=now()
       WHERE id=ev.session_id AND smart_wake_sessions.status='armed';
    END IF;
  END LOOP;
  RETURN fired_count;
END;$function$;

-- 6. Smart-wake status: shows the true active surfacing window [target, backstop] + live strap battery %
-- in the existing TodayV3 / WindDownV3 alarm card without needing a new iOS build.
CREATE OR REPLACE FUNCTION public.smart_wake_status(
  p_user_id uuid,
  p_now timestamp with time zone DEFAULT now()
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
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

  RETURN jsonb_build_object(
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
    'note', CASE
      WHEN open_in > 0 THEN bat_tag || ' · asleep ' || asleep_h || ' of ' || s.target_h || 'h · surfacing window ' || win || '.'
      ELSE bat_tag || ' · in surfacing window (' || win || '), waiting out deep/REM.'
    END);
END;$function$;

-- 7. Energy read: prepends a clear morning alarm receipt ("Alarm HH:MM (light surface)" or "(latest limit)")
-- whenever smart wake rang that morning, rendered verbatim on TodayV3 and HealthV3.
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
  v_night record; v_sw record; v_need numeric; v_hab numeric; v_bal numeric;
  v_first timestamptz; v_before numeric;
  v_low numeric; v_low_at timestamptz; v_below7 int := 0; v_second numeric := 0;
  v_rec numeric; v_off numeric; v_line text; v_alarm_tag text := NULL; v_to timestamptz;
  a_at timestamptz[]; a_al numeric[]; a_sl boolean[]; i int; v_h numeric;
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user THEN
    RETURN jsonb_build_object('day', p_day, 'status', 'forbidden');
  END IF;

  SELECT sleep_start, sleep_end, sleep_hours, recovery_score INTO v_night
  FROM public.health_metrics WHERE user_id = p_user AND metric_date = p_day;
  IF v_night.sleep_start IS NULL THEN RETURN jsonb_build_object('day', p_day, 'status', 'no_night'); END IF;
  v_rec := v_night.recovery_score;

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
  SELECT sum(coalesce(s.target_h, 8.0) - h.sleep_hours) INTO v_bal
  FROM public.health_metrics h LEFT JOIN LATERAL (SELECT target_h FROM public.smart_wake_sessions s WHERE s.user_id = p_user
       AND (s.armed_at AT TIME ZONE 'Europe/Berlin')::date = h.metric_date - 1 ORDER BY armed_at DESC LIMIT 1) s ON true
  WHERE h.user_id = p_user AND h.metric_date BETWEEN p_day - 14 AND p_day - 1 AND h.sleep_hours > 2;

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
    v_alarm_tag,
    CASE WHEN v_off >= 1 THEN format('Up %s h before your usual %s', v_off, to_char(make_time(floor(v_hab)::int, round((v_hab - floor(v_hab)) * 60)::int % 60, 0), 'HH24:MI')) END,
    format('%s of %s h slept by %s', round(v_before, 1), round(v_need, 1), to_char(v_first AT TIME ZONE 'Europe/Berlin', 'HH24:MI')),
    CASE WHEN v_second >= 0.5 THEN format('back asleep %s h until %s', round(v_second, 1), to_char(v_night.sleep_end AT TIME ZONE 'Europe/Berlin', 'HH24:MI')) END,
    CASE WHEN v_bal > 1 THEN format('%s h short over 14 nights', round(v_bal, 1))
         WHEN v_bal < -1 THEN format('14 nights: %s h over need', round(-v_bal, 1)) ELSE '14 nights on target' END,
    CASE WHEN v_below7 > 0 THEN format('%s min foggy, worst %s', v_below7, to_char(v_low_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')) END);

  RETURN jsonb_build_object(
    'day', p_day, 'status', 'ok', 'model', 'three_process_v258',
    'first_wake', to_char(v_first AT TIME ZONE 'Europe/Berlin', 'HH24:MI'),
    'habitual_wake_h', round(v_hab::numeric, 2), 'clock_offset_h', v_off,
    'slept_before_first_wake_h', round(v_before, 2), 'back_asleep_h', round(v_second, 2), 'need_h', round(v_need, 2),
    'balance_14n_h', round(v_bal, 2), 'lowest_alertness', v_low,
    'lowest_at', to_char(v_low_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI'), 'foggy_min', v_below7,
    'alarm_fired_at', CASE WHEN v_sw.fired_at IS NOT NULL THEN to_char(v_sw.fired_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI') END,
    'alarm_reason', v_sw.fired_reason, 'alarm_stage', v_sw.fired_stage,
    'recovery', v_rec, 'line', v_line,
    'note', 'Wellness estimate from strap timing, not a diagnosis. Tired for 2+ weeks with sleep on target: see a doctor.');
END;
$function$;
