-- Rollback for v260: removes nap_evaluate_1min cron, nap RPCs/table, sleep lights RPCs/tables,
-- and optional workout_sessions preset columns without touching v258 smart_wake_sessions or v259 life_state_daily.

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'nap_evaluate_1min') THEN
    PERFORM cron.unschedule('nap_evaluate_1min');
  END IF;
END $$;

DROP FUNCTION IF EXISTS public.nap_cron(timestamptz);
DROP FUNCTION IF EXISTS public.nap_stop(text, uuid);
DROP FUNCTION IF EXISTS public.nap_start(text, boolean, uuid);
DROP FUNCTION IF EXISTS public.nap_status(uuid, timestamptz);
DROP FUNCTION IF EXISTS public.evaluate_sleep_lights_onset(uuid, timestamptz);
DROP FUNCTION IF EXISTS public.record_sleep_lights_action(uuid, text, timestamptz, numeric, numeric, numeric, integer, integer, boolean, text);
DROP FUNCTION IF EXISTS public.set_sleep_lights_state(uuid, boolean, boolean, boolean);

DROP TABLE IF EXISTS public.nap_sessions;
DROP TABLE IF EXISTS public.sleep_light_events;
DROP TABLE IF EXISTS public.sleep_lights_config;

ALTER TABLE public.workout_sessions
  DROP COLUMN IF EXISTS workout_mode,
  DROP COLUMN IF EXISTS sets_completed;
