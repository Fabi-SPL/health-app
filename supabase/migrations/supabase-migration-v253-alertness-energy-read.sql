-- v253: how awake he should feel, kept apart from recovery.
-- Recovery reads heart and nervous system (hrv, resting hr, sleep score). It has no input for body clock or wake timing,
-- and on the days he logged feeling dead it separated them no better than chance. This adds:
--   felt_checkins      his own 1-5 rating, the label every model here is judged against
--   alertness_curve()  three-process model of alertness (Akerstedt & Folkard 1997: S + C + W), C phase moved to his own median midsleep
--   energy_read()      the drivers for one day as jsonb plus a plain line: clock offset, sleep before first wake, need, 14-night balance
-- Read-only functions, nothing is written to health_metrics. Rollback: supabase-migration-v253-rollback.sql

CREATE TABLE IF NOT EXISTS public.felt_checkins (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL,
  at          timestamptz NOT NULL DEFAULT now(),
  energy      smallint NOT NULL CHECK (energy BETWEEN 1 AND 5),
  mood        smallint CHECK (mood BETWEEN 1 AND 5),
  note        text,
  source      text NOT NULL DEFAULT 'app',
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS felt_checkins_user_at ON public.felt_checkins (user_id, at DESC);
ALTER TABLE public.felt_checkins ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "felt_checkins_owner" ON public.felt_checkins;
CREATE POLICY "felt_checkins_owner" ON public.felt_checkins
  FOR ALL USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

CREATE OR REPLACE FUNCTION public.alertness_curve(p_user uuid, p_from timestamptz, p_to timestamptz, p_step_min int DEFAULT 15)
RETURNS TABLE(at timestamptz, alertness numeric, s numeric, c numeric, w numeric, asleep boolean, phase_h numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_start timestamptz := date_bin('5 minutes', p_from, '2000-01-01'::timestamptz) - interval '7 days';
  v_rhr numeric; v_mid numeric; v_phase numeric;
  v_S numeric := 7; v_was_asleep boolean := false; v_last_wake timestamptz;
  v_h numeric; v_C numeric; v_W numeric; r record;
BEGIN
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY resting_hr) INTO v_rhr
  FROM health_metrics WHERE user_id = p_user AND resting_hr IS NOT NULL
    AND metric_date BETWEEN (p_from AT TIME ZONE 'Europe/Berlin')::date - 30 AND (p_from AT TIME ZONE 'Europe/Berlin')::date;
  -- midsleep of each of the previous 14 nights: onset = end minus hours asleep
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY mid) INTO v_mid FROM (
    SELECT mod((extract(epoch FROM ((sleep_end - make_interval(secs => sleep_hours * 3600)) AT TIME ZONE 'Europe/Berlin')::time) / 3600.0
                + sleep_hours / 2.0)::numeric, 24) mid
    FROM health_metrics WHERE user_id = p_user AND sleep_end < p_from AND sleep_hours > 2 AND coalesce(excluded, false) = false
    ORDER BY metric_date DESC LIMIT 14) x;
  -- population acrophase 16.8 h belongs to a ~03:00 midsleep; shift by his own
  v_phase := 16.8 + (coalesce(v_mid, 3.0) - 3.0);

  FOR r IN
    WITH b AS (SELECT g AS t FROM generate_series(v_start, p_to, interval '5 minutes') g),
    win AS (SELECT sleep_start, sleep_end FROM health_metrics
            WHERE user_id = p_user AND sleep_start IS NOT NULL AND sleep_end > v_start AND sleep_start < p_to),
    last_end AS (SELECT max(sleep_end) e FROM health_metrics WHERE user_id = p_user AND sleep_end <= p_to),
    -- the alarm stager's own read (every 2 min while an alarm is armed) beats the phone's stage label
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
             -- inside a nightly window the stage decides, a strap gap counts as asleep
             WHEN EXISTS (SELECT 1 FROM win WHERE b.t >= win.sleep_start AND b.t < win.sleep_end) THEN coalesce(tr.frac > 0.5, m.frac >= 0.5, true)
             -- after the last closed night (tonight, this morning): stage plus a resting heart rate, so a stuck daytime label never counts
             -- not within 6 h of a closed night: an alarm wake left the phone label stuck on light on older builds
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
END $$;

CREATE OR REPLACE FUNCTION public.energy_read(p_user uuid, p_day date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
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
  -- morning wake: first awake run of 10+ minutes after 5.5 h asleep and after 05:00; earlier runs are night arousals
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
END $$;
