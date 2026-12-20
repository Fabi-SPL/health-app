-- v260: automatic sleep-onset lights-off state & audit log, standalone Smart Nap engine
-- (reusing v258 HR/RR staging without touching nightly smart_wake_sessions or v259 baselines),
-- and workout_sessions preset/set columns for Jogging and Gym modes.
-- Rollback: supabase-migration-v260-rollback.sql

-- ════════════════════════════════════════════════════════════════════════════
-- 1. Sleep-onset lights-off configuration & audit trail
-- ════════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS public.sleep_lights_config (
  user_id uuid PRIMARY KEY,
  enabled boolean NOT NULL DEFAULT true,
  override_until timestamptz,
  manual_off_requested_at timestamptz,
  last_fired_onset_at timestamptz,
  last_fired_at timestamptz,
  last_result text,
  last_lights_before integer,
  last_lights_after integer,
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.sleep_lights_config ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS sleep_lights_config_owner ON public.sleep_lights_config;
CREATE POLICY sleep_lights_config_owner ON public.sleep_lights_config
  FOR ALL USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

CREATE TABLE IF NOT EXISTS public.sleep_light_events (
  id bigserial PRIMARY KEY,
  user_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  trigger_kind text NOT NULL,
  onset_at timestamptz,
  hr_12m numeric,
  sd_12m numeric,
  rr_frac_12m numeric,
  lights_before integer,
  lights_after integer,
  ok boolean NOT NULL DEFAULT false,
  detail text
);

CREATE INDEX IF NOT EXISTS idx_sleep_light_events_user_created
  ON public.sleep_light_events (user_id, created_at DESC);

ALTER TABLE public.sleep_light_events ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS sleep_light_events_owner ON public.sleep_light_events;
CREATE POLICY sleep_light_events_owner ON public.sleep_light_events
  FOR ALL USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

-- ════════════════════════════════════════════════════════════════════════════
-- 2. Standalone Smart Nap table (zero pollution of smart_wake_sessions or v259)
-- ════════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS public.nap_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  mode text NOT NULL DEFAULT 'power' CHECK (mode IN ('power', 'cycle90')),
  target_asleep_min integer NOT NULL DEFAULT 18,
  hard_cap_min integer NOT NULL DEFAULT 38,
  lights_off_on_sleep boolean NOT NULL DEFAULT true,
  armed_at timestamptz NOT NULL DEFAULT now(),
  hard_cap_at timestamptz NOT NULL,
  nap_onset_at timestamptz,
  pre_awake_hr numeric,
  lights_off_sent_at timestamptz,
  fired_at timestamptz,
  stopped_at timestamptz,
  status text NOT NULL DEFAULT 'armed' CHECK (status IN ('armed', 'asleep', 'fired', 'done', 'cancelled')),
  wake_reason text,
  fired_stage text,
  asleep_min numeric,
  min_hr numeric,
  notes text,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_nap_sessions_user_armed
  ON public.nap_sessions (user_id, armed_at DESC);

ALTER TABLE public.nap_sessions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS nap_sessions_owner ON public.nap_sessions;
CREATE POLICY nap_sessions_owner ON public.nap_sessions
  FOR ALL USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

-- ════════════════════════════════════════════════════════════════════════════
-- 3. Workout preset & gym set tracking columns on workout_sessions
-- ════════════════════════════════════════════════════════════════════════════

ALTER TABLE public.workout_sessions
  ADD COLUMN IF NOT EXISTS workout_mode text,
  ADD COLUMN IF NOT EXISTS sets_completed integer;

-- ════════════════════════════════════════════════════════════════════════════
-- 4. Sleep-onset lights-off evaluator & phone controls
-- ════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.set_sleep_lights_state(
  p_user_id uuid DEFAULT NULL,
  p_enabled boolean DEFAULT NULL,
  p_override_tonight boolean DEFAULT NULL,
  p_manual_off_now boolean DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user uuid := COALESCE(p_user_id, auth.uid());
  v_local timestamp;
  v_override timestamptz;
  c public.sleep_lights_config;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'no user'; END IF;
  IF auth.uid() IS NOT NULL AND auth.uid() <> v_user THEN RAISE EXCEPTION 'forbidden'; END IF;

  INSERT INTO public.sleep_lights_config (user_id)
  VALUES (v_user)
  ON CONFLICT (user_id) DO NOTHING;

  SELECT * INTO c FROM public.sleep_lights_config WHERE user_id = v_user;

  IF p_override_tonight IS NOT NULL THEN
    IF p_override_tonight THEN
      v_local := now() AT TIME ZONE 'Europe/Berlin';
      IF extract(hour FROM v_local) >= 12 THEN
        v_override := ((v_local::date + 1)::timestamp + interval '10 hours') AT TIME ZONE 'Europe/Berlin';
      ELSE
        v_override := (v_local::date::timestamp + interval '10 hours') AT TIME ZONE 'Europe/Berlin';
      END IF;
    ELSE
      v_override := NULL;
    END IF;
  ELSE
    v_override := c.override_until;
  END IF;

  UPDATE public.sleep_lights_config
     SET enabled = COALESCE(p_enabled, enabled),
         override_until = v_override,
         manual_off_requested_at = CASE WHEN COALESCE(p_manual_off_now, false) THEN now() ELSE manual_off_requested_at END,
         updated_at = now()
   WHERE user_id = v_user
   RETURNING * INTO c;

  RETURN public.evaluate_sleep_lights_onset(v_user, now());
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_sleep_lights_action(
  p_user_id uuid,
  p_trigger_kind text,
  p_onset_at timestamptz DEFAULT NULL,
  p_hr_12m numeric DEFAULT NULL,
  p_sd_12m numeric DEFAULT NULL,
  p_rr_frac_12m numeric DEFAULT NULL,
  p_lights_before integer DEFAULT NULL,
  p_lights_after integer DEFAULT NULL,
  p_ok boolean DEFAULT true,
  p_detail text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF auth.uid() IS NOT NULL AND auth.uid() <> p_user_id THEN RAISE EXCEPTION 'forbidden'; END IF;

  INSERT INTO public.sleep_light_events (
    user_id, trigger_kind, onset_at, hr_12m, sd_12m, rr_frac_12m,
    lights_before, lights_after, ok, detail
  ) VALUES (
    p_user_id, p_trigger_kind, p_onset_at, p_hr_12m, p_sd_12m, p_rr_frac_12m,
    p_lights_before, p_lights_after, COALESCE(p_ok, false), p_detail
  );

  INSERT INTO public.sleep_lights_config (user_id)
  VALUES (p_user_id)
  ON CONFLICT (user_id) DO NOTHING;

  IF COALESCE(p_ok, false) AND p_trigger_kind IN ('sleep_onset', 'nap_onset', 'manual_phone') THEN
    UPDATE public.sleep_lights_config
       SET last_fired_at = now(),
           last_fired_onset_at = COALESCE(p_onset_at, now()),
           last_result = COALESCE(p_detail, 'lights off'),
           last_lights_before = p_lights_before,
           last_lights_after = p_lights_after,
           manual_off_requested_at = CASE WHEN p_trigger_kind = 'manual_phone' THEN NULL ELSE manual_off_requested_at END,
           updated_at = now()
     WHERE user_id = p_user_id;

    IF p_trigger_kind = 'nap_onset' THEN
      UPDATE public.nap_sessions
         SET lights_off_sent_at = now(), updated_at = now()
       WHERE user_id = p_user_id AND status IN ('armed', 'asleep') AND lights_off_sent_at IS NULL;
    END IF;
  END IF;

  RETURN jsonb_build_object('ok', true);
END;
$function$;

CREATE OR REPLACE FUNCTION public.evaluate_sleep_lights_onset(
  p_user_id uuid DEFAULT NULL,
  p_now timestamptz DEFAULT now()
)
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
  v_hi_rr int; v_noisy int; v_pre_hr numeric;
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
    round(avg(hr) FILTER (WHERE m_ts <= p_now - interval '15 minutes'), 1)
  INTO v_n12, v_live12, v_rows12, v_hr12, v_sd12, v_rr12, v_hi_rr, v_noisy, v_pre_hr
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
    AND (v_pre_hr IS NULL OR v_hr12 <= v_pre_hr - 4)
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

-- ════════════════════════════════════════════════════════════════════════════
-- 5. Smart Nap lifecycle RPCs (nap_start, nap_stop, nap_status, nap_evaluate, nap_cron)
-- ════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.nap_status(
  p_user_id uuid DEFAULT NULL,
  p_now timestamptz DEFAULT now()
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user uuid := COALESCE(p_user_id, auth.uid());
  s public.nap_sessions;
  v_asleep_min numeric := 0;
  v_rem_cap_sec int;
  v_live boolean;
  v_note text;
BEGIN
  IF v_user IS NULL THEN RETURN jsonb_build_object('active', false, 'status', 'idle'); END IF;
  IF auth.uid() IS NOT NULL AND auth.uid() <> v_user THEN RETURN jsonb_build_object('active', false, 'status', 'forbidden'); END IF;

  SELECT * INTO s
    FROM public.nap_sessions
   WHERE user_id = v_user
     AND status IN ('armed', 'asleep', 'fired')
     AND armed_at > p_now - interval '4 hours'
   ORDER BY armed_at DESC LIMIT 1;

  IF s.id IS NULL THEN
    RETURN jsonb_build_object('active', false, 'status', 'idle');
  END IF;

  IF s.nap_onset_at IS NOT NULL THEN
    v_asleep_min := GREATEST(0, round(extract(epoch FROM (COALESCE(s.fired_at, p_now) - s.nap_onset_at)) / 60.0, 1));
  END IF;
  v_rem_cap_sec := GREATEST(0, extract(epoch FROM (s.hard_cap_at - p_now))::int);

  SELECT EXISTS (
    SELECT 1 FROM public.realtime_health
     WHERE user_id = v_user
       AND recorded_at > p_now - interval '90 seconds'
       AND source IS DISTINCT FROM 'whoop_ble_backfill'
       AND heart_rate > 30
  ) INTO v_live;

  v_note := CASE
    WHEN s.status = 'fired' THEN 'Wake now · ' || COALESCE(replace(s.wake_reason, '_', ' '), 'nap complete')
    WHEN s.status = 'asleep' AND s.mode = 'power' THEN
      format('Asleep %s / %s min · wakes before deep sleep (latest %s)',
             round(v_asleep_min)::int, s.target_asleep_min, to_char(s.hard_cap_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI'))
    WHEN s.status = 'asleep' AND s.mode = 'cycle90' THEN
      format('Asleep %s / 90 min · wakes in light surfacing (latest %s)',
             round(v_asleep_min)::int, to_char(s.hard_cap_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI'))
    ELSE
      format('Waiting for sleep onset · hard backstop %s',
             to_char(s.hard_cap_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI'))
  END;

  RETURN jsonb_build_object(
    'active', s.status IN ('armed', 'asleep', 'fired'),
    'session_id', s.id,
    'status', s.status,
    'mode', s.mode,
    'target_asleep_min', s.target_asleep_min,
    'hard_cap_min', s.hard_cap_min,
    'armed_at', s.armed_at,
    'hard_cap_at', s.hard_cap_at,
    'hard_cap_label', to_char(s.hard_cap_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI'),
    'remaining_cap_sec', v_rem_cap_sec,
    'onset_label', CASE WHEN s.nap_onset_at IS NOT NULL THEN to_char(s.nap_onset_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI') END,
    'asleep_min', v_asleep_min,
    'lights_off_on_sleep', s.lights_off_on_sleep,
    'lights_off_sent', (s.lights_off_sent_at IS NOT NULL),
    'strap_streaming', v_live,
    'wake_reason', s.wake_reason,
    'note', v_note
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.nap_start(
  p_mode text DEFAULT 'power',
  p_lights_off boolean DEFAULT true,
  p_user_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user uuid := COALESCE(p_user_id, auth.uid());
  v_mode text := CASE WHEN p_mode = 'cycle90' THEN 'cycle90' ELSE 'power' END;
  v_target int := CASE WHEN p_mode = 'cycle90' THEN 90 ELSE 18 END;
  v_cap int := CASE WHEN p_mode = 'cycle90' THEN 115 ELSE 38 END;
  v_pre_hr numeric;
  v_now timestamptz := now();
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'no user'; END IF;
  IF auth.uid() IS NOT NULL AND auth.uid() <> v_user THEN RAISE EXCEPTION 'forbidden'; END IF;

  -- Close any previous open nap cleanly without touching smart_wake_sessions
  UPDATE public.nap_sessions
     SET status = 'cancelled', stopped_at = v_now, updated_at = v_now
   WHERE user_id = v_user AND status IN ('armed', 'asleep', 'fired');

  SELECT round(avg(heart_rate)::numeric, 1) INTO v_pre_hr
    FROM public.realtime_health
   WHERE user_id = v_user
     AND recorded_at >= v_now - interval '45 minutes'
     AND recorded_at <= v_now
     AND heart_rate BETWEEN 40 AND 200;

  INSERT INTO public.nap_sessions (
    user_id, mode, target_asleep_min, hard_cap_min, lights_off_on_sleep,
    armed_at, hard_cap_at, pre_awake_hr, status
  ) VALUES (
    v_user, v_mode, v_target, v_cap, COALESCE(p_lights_off, true),
    v_now, v_now + make_interval(mins => v_cap), v_pre_hr, 'armed'
  );

  RETURN public.nap_status(v_user, v_now);
END;
$function$;

CREATE OR REPLACE FUNCTION public.nap_stop(
  p_reason text DEFAULT 'stopped_by_you',
  p_user_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user uuid := COALESCE(p_user_id, auth.uid());
  v_now timestamptz := now();
  s public.nap_sessions;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'no user'; END IF;
  IF auth.uid() IS NOT NULL AND auth.uid() <> v_user THEN RAISE EXCEPTION 'forbidden'; END IF;

  SELECT * INTO s
    FROM public.nap_sessions
   WHERE user_id = v_user AND status IN ('armed', 'asleep', 'fired')
   ORDER BY armed_at DESC LIMIT 1;

  IF s.id IS NOT NULL THEN
    UPDATE public.nap_sessions
       SET status = CASE WHEN s.status = 'fired' OR s.nap_onset_at IS NOT NULL THEN 'done' ELSE 'cancelled' END,
           stopped_at = v_now,
           asleep_min = CASE
             WHEN s.nap_onset_at IS NOT NULL
             THEN GREATEST(0, round(extract(epoch FROM (COALESCE(s.fired_at, v_now) - s.nap_onset_at)) / 60.0, 1))
             ELSE 0
           END,
           notes = COALESCE(notes || ' ', '') || '[' || COALESCE(p_reason, 'stopped') || ']',
           updated_at = v_now
     WHERE id = s.id;
  END IF;

  RETURN public.nap_status(v_user, v_now);
END;
$function$;

CREATE OR REPLACE FUNCTION public.nap_cron(
  p_now timestamptz DEFAULT now()
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  s record;
  v_rhr numeric;
  v_is_alc boolean;
  v_n6 int; v_live6 int; v_rows6 int; v_hr6 numeric; v_sd6 numeric; v_rr6 numeric; v_hi_rr6 int; v_noisy6 int;
  v_hr3 numeric; v_sd3 numeric; v_max_sd3 numeric; v_rr3 numeric;
  v_onset timestamptz;
  v_asleep_min numeric;
  v_fire boolean;
  v_reason text;
  v_stage text;
  v_lss record;
  v_sw record;
  v_title text;
  v_body text;
  v_ctx jsonb;
  v_fired int := 0;
BEGIN
  -- Auto-close ringing naps after 25 min if never tapped
  UPDATE public.nap_sessions
     SET status = 'done', stopped_at = p_now, updated_at = p_now
   WHERE status = 'fired' AND fired_at < p_now - interval '25 minutes';

  FOR s IN
    SELECT * FROM public.nap_sessions
     WHERE status IN ('armed', 'asleep')
     ORDER BY armed_at ASC
  LOOP
    v_fire := false;
    v_reason := NULL;
    v_stage := 'light';

    v_rhr := COALESCE(
      (SELECT median FROM public.personal_baselines WHERE user_id = s.user_id AND metric = 'resting_hr' AND window_days = 30),
      51
    );
    v_is_alc := COALESCE(public.is_alcohol_mode(s.user_id, public.night_of(p_now)), false);

    -- Step A: Detect onset if still 'armed'
    IF s.nap_onset_at IS NULL AND p_now >= s.armed_at + interval '5 minutes' THEN
      WITH mins AS (
        SELECT date_trunc('minute', recorded_at) AS m_ts,
               count(*)::int AS n_rows,
               count(*) FILTER (WHERE source IS DISTINCT FROM 'whoop_ble_backfill')::int AS live_rows,
               avg(heart_rate)::numeric AS hr,
               coalesce(stddev_pop(heart_rate), 0)::numeric AS sd,
               avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int)::numeric AS rr_f
          FROM public.realtime_health
         WHERE user_id = s.user_id
           AND recorded_at >= p_now - interval '6 minutes'
           AND recorded_at <= p_now
           AND heart_rate BETWEEN 35 AND 220
         GROUP BY 1
      )
      SELECT count(*)::int, COALESCE(sum(live_rows),0)::int, COALESCE(sum(n_rows),0)::int,
             avg(hr), avg(sd), avg(rr_f),
             count(*) FILTER (WHERE rr_f >= 0.60)::int,
             count(*) FILTER (WHERE sd > 3.8)::int
        INTO v_n6, v_live6, v_rows6, v_hr6, v_sd6, v_rr6, v_hi_rr6, v_noisy6
        FROM mins;

      IF COALESCE(v_n6, 0) >= 5
         AND COALESCE(v_rows6, 0) >= 150
         AND COALESCE(v_live6, 0) >= 0.75 * GREATEST(COALESCE(v_rows6, 1), 1)
         AND COALESCE(v_rr6, 0) >= 0.72
         AND COALESCE(v_hi_rr6, 0) >= 5
         AND COALESCE(v_sd6, 99) <= 2.65
         AND COALESCE(v_noisy6, 99) <= 1
         AND COALESCE(v_hr6, 999) <= v_rhr + (CASE WHEN v_is_alc THEN 25 ELSE 21 END)
         AND (s.pre_awake_hr IS NULL OR v_hr6 <= s.pre_awake_hr - 6) THEN
        v_onset := GREATEST(s.armed_at, p_now - interval '5 minutes');
        UPDATE public.nap_sessions
           SET nap_onset_at = v_onset, status = 'asleep', min_hr = round(v_hr6, 1), updated_at = p_now
         WHERE id = s.id;
        s.nap_onset_at := v_onset;
        s.status := 'asleep';
      END IF;
    END IF;

    -- Step B: Check wake conditions
    IF p_now >= s.hard_cap_at THEN
      v_fire := true;
      v_reason := 'nap_hard_cap';
    ELSIF s.nap_onset_at IS NOT NULL THEN
      v_asleep_min := extract(epoch FROM (p_now - s.nap_onset_at)) / 60.0;

      SELECT * INTO v_lss FROM public.live_sleep_stage(s.user_id, p_now, 5, s.armed_at - interval '2 hours');
      IF v_lss.stage IS NOT NULL THEN v_stage := v_lss.stage; END IF;

      IF s.mode = 'power' THEN
        IF v_asleep_min >= s.target_asleep_min THEN
          v_fire := true;
          v_reason := 'nap_power_cap';
        ELSIF v_asleep_min >= 8 THEN
          WITH m3 AS (
            SELECT date_trunc('minute', recorded_at) AS m_ts,
                   avg(heart_rate)::numeric AS hr,
                   coalesce(stddev_pop(heart_rate), 0)::numeric AS sd,
                   avg((rr_intervals IS NOT NULL AND cardinality(rr_intervals) > 0)::int)::numeric AS rr_f
              FROM public.realtime_health
             WHERE user_id = s.user_id
               AND recorded_at >= p_now - interval '3 minutes'
               AND recorded_at <= p_now
               AND source IS DISTINCT FROM 'whoop_ble_backfill'
               AND heart_rate BETWEEN 35 AND 220
             GROUP BY 1
          )
          SELECT avg(hr), avg(sd), max(sd), avg(rr_f)
            INTO v_hr3, v_sd3, v_max_sd3, v_rr3
            FROM m3 HAVING count(*) >= 2;

          IF (v_sd3 IS NOT NULL AND v_sd3 <= 1.60 AND v_max_sd3 <= 2.00 AND v_rr3 >= 0.93 AND v_hr3 <= v_rhr + 13.5)
             OR COALESCE(v_lss.p_deep, 0) >= 0.30 THEN
            v_fire := true;
            v_reason := 'nap_n3_precursor';
          END IF;
        END IF;
      ELSE
        -- cycle90: wake in light surfacing between 75 and 98 min asleep
        IF v_asleep_min >= 75 THEN
          SELECT * INTO v_sw
            FROM public.should_wake_now(
              s.user_id,
              s.nap_onset_at + interval '75 minutes',
              LEAST(s.nap_onset_at + interval '98 minutes', s.hard_cap_at),
              p_now
            );
          IF COALESCE(v_sw.wake, false) THEN
            v_fire := true;
            v_reason := 'nap_cycle_light';
          END IF;
        END IF;
      END IF;
    END IF;

    IF v_fire THEN
      v_asleep_min := CASE WHEN s.nap_onset_at IS NOT NULL
                           THEN GREATEST(0, round(extract(epoch FROM (p_now - s.nap_onset_at)) / 60.0, 1))
                           ELSE 0 END;

      UPDATE public.nap_sessions
         SET status = 'fired',
             fired_at = p_now,
             wake_reason = v_reason,
             fired_stage = v_stage,
             asleep_min = v_asleep_min,
             updated_at = p_now
       WHERE id = s.id;

      v_title := CASE v_reason
        WHEN 'nap_n3_precursor' THEN '⏰ Nap wake · before deep sleep'
        WHEN 'nap_power_cap'    THEN '⏰ Power nap complete'
        WHEN 'nap_cycle_light'  THEN '⏰ Full-cycle nap complete'
        ELSE                         '⏰ Nap time limit reached'
      END;

      v_body := CASE
        WHEN v_reason = 'nap_n3_precursor' THEN format('Waking after %s min asleep right before deep slow-wave sleep.', round(v_asleep_min)::int)
        WHEN v_asleep_min > 0 THEN format('%s min asleep — clean wake window.', round(v_asleep_min)::int)
        ELSE 'Reached your nap safety backstop.'
      END;

      v_ctx := jsonb_build_object(
        'kind', 'smart_wake',
        'is_nap', true,
        'priority', 'critical',
        'alarm', true,
        'session_id', s.id,
        'reason', v_reason,
        'stage', v_stage,
        'asleep_min', v_asleep_min
      );

      INSERT INTO public.notification_queue (user_id, type, scheduled_for, sent_at, title, body, context_data)
      VALUES (s.user_id, 'smart_wake', p_now, NULL, v_title, v_body, v_ctx);

      INSERT INTO public.nudges (user_id, title, message, deliver_at, delivered_at,
                                 priority, channels, status, source, related_type, related_id, metadata)
      VALUES (s.user_id, v_title, v_body, p_now, p_now,
              'alarm', ARRAY['push'], 'delivered', 'health', 'health', s.id, v_ctx);

      v_fired := v_fired + 1;
    END IF;
  END LOOP;

  RETURN v_fired;
END;
$function$;

GRANT EXECUTE ON FUNCTION public.set_sleep_lights_state(uuid, boolean, boolean, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.record_sleep_lights_action(uuid, text, timestamptz, numeric, numeric, numeric, integer, integer, boolean, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.evaluate_sleep_lights_onset(uuid, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.nap_status(uuid, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.nap_start(text, boolean, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.nap_stop(text, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.nap_cron(timestamptz) TO service_role;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'nap_evaluate_1min') THEN
    PERFORM cron.unschedule('nap_evaluate_1min');
  END IF;
  PERFORM cron.schedule('nap_evaluate_1min', '* * * * *', 'SELECT public.nap_cron();');
END $$;
