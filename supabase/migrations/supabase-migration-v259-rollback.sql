-- Rollback for Migration v259 (Whole-life multi-timescale engine)
-- Restores v258 energy_read and v257 recompute_health_metrics, and drops v259 additive objects.

BEGIN;

DROP FUNCTION IF EXISTS public.submit_life_verdict_correction(date, text, text, uuid);
DROP FUNCTION IF EXISTS public.log_felt_checkin(smallint, smallint, text, text, uuid);
DROP FUNCTION IF EXISTS public.life_read(uuid, date, integer);
DROP FUNCTION IF EXISTS public.recompute_life_history(uuid, date, date);
DROP TABLE IF EXISTS public.life_state_daily;
DROP TABLE IF EXISTS public.life_baselines_daily;

CREATE OR REPLACE FUNCTION public.energy_read(p_user uuid, p_day date DEFAULT ((now() AT TIME ZONE 'Europe/Berlin'::text))::date)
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

NOTIFY pgrst, 'reload schema';

COMMIT;
