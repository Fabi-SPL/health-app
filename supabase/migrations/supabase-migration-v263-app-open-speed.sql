-- v263: speed only, same numbers.
-- 1. wake_anchor was inlined and its window pass ran once per minute of the night (543 times) whenever the planner
--    had no statistics for the newest day, so the app's refresh hit the 8 s request limit. MATERIALIZED runs it once.
-- 2. v_ble_sync_cursor read every row ever stored, once a minute (7 s each). It now reads the newest row per user.
-- 3. recompute_health_metrics skips the 4 s strain pass when the app calls it (the 15-min job does that one).
-- 4. Statistics follow the newest day instead of every ~900k rows.
BEGIN;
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
  -- trip it: all five such nights on file hold a calm block of 22-52 min.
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
  -- v193: an island only becomes the night if it looks like HIS sleep. One evening picked a 2 h couch
  -- block at HR 70-77 (his sleeping RHR is ~53) because the strap went silent at 00:00 and cut
  -- the real night to 88 min. Spans of 4 h+ always qualify, so elevated drinking nights survive.
  longest_island AS (
    SELECT island_id
    FROM sleep_islands
    GROUP BY island_id
    HAVING personal_rhr IS NULL
        OR MAX(m_ts) - MIN(m_ts) >= interval '4 hours'
        -- v225: a short island that ends before 01:00 and is followed by an hour of him observed awake is the
        -- evening, not the night. One night a calm couch block became the night after the app died mid-evening.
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
      -- One case: the whole night came back from the strap, live data resumed 08:27 and onset jumped to 08:42.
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
  wake_anchor AS MATERIALIZED (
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
  -- an awake 23:44 in as bedtime.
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
           -- night's floor the early minutes read as floor+14 = awake (one night: 61 of 70 awake minutes). On a drinking night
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
      -- v263: the 15-min job keeps strain current; the app waits on this call, so it only pays for it when strain is still empty
      IF auth.uid() IS NULL OR result_row.strain_score IS NULL THEN
        PERFORM public.compute_load_metrics(p_user_id, target_date);
      END IF;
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
$function$
;

CREATE OR REPLACE VIEW public.v_ble_sync_cursor AS
WITH RECURSIVE u AS (
  (SELECT r.user_id FROM public.realtime_health r ORDER BY r.user_id LIMIT 1)
  UNION ALL
  SELECT (SELECT r.user_id FROM public.realtime_health r WHERE r.user_id > u.user_id ORDER BY r.user_id LIMIT 1)
  FROM u WHERE u.user_id IS NOT NULL
)
SELECT u.user_id,
       NULL::text AS device_id,
       (SELECT max(r.device_seq) FROM public.realtime_health r
         WHERE r.user_id = u.user_id AND r.device_id IS NOT NULL AND r.device_seq IS NOT NULL) AS last_seq,
       l.recorded_at AS last_recorded_at,
       EXTRACT(epoch FROM now() - l.recorded_at) / 60::numeric AS minutes_since_last
FROM u
CROSS JOIN LATERAL (
  SELECT r.recorded_at FROM public.realtime_health r
  WHERE r.user_id = u.user_id AND r.heart_rate > 20
  ORDER BY r.recorded_at DESC LIMIT 1
) l
WHERE u.user_id IS NOT NULL;

ALTER TABLE public.realtime_health SET (autovacuum_analyze_scale_factor = 0, autovacuum_analyze_threshold = 25000);
ALTER TABLE public.whoop_events    SET (autovacuum_analyze_scale_factor = 0, autovacuum_analyze_threshold = 25000);
ALTER TABLE public.bridge_logs     SET (autovacuum_analyze_scale_factor = 0, autovacuum_analyze_threshold = 10000);
COMMIT;
