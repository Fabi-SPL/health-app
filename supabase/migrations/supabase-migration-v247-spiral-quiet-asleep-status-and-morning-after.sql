-- v247: spiral push stays quiet while the alarm sees him asleep and the morning after a drinking night.
BEGIN;
CREATE OR REPLACE FUNCTION public.detect_spiral_state()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  baseline_hrv numeric;
  baseline_hr numeric;
  hrv_drop_pct numeric;
  hr_rise_pct numeric;
  last_alert_at timestamptz;
  cooldown_hours int := 4;
  hrv_threshold_pct numeric := 20.0;
  hr_threshold_pct numeric := 15.0;
BEGIN
  IF NEW.current_hrv_rmssd IS NULL OR NEW.current_hr IS NULL THEN
    RETURN NEW;
  END IF;
  IF NEW.current_hrv_rmssd <= 0 OR NEW.current_hr <= 0 THEN
    RETURN NEW;
  END IF;

  baseline_hrv := COALESCE(NEW.baseline_hrv_avg, 0);
  baseline_hr := COALESCE(NEW.baseline_resting_hr, 0);

  IF baseline_hrv <= 0 OR baseline_hr <= 0 THEN
    RETURN NEW;
  END IF;

  hrv_drop_pct := (baseline_hrv - NEW.current_hrv_rmssd) / baseline_hrv * 100;
  hr_rise_pct := (NEW.current_hr - baseline_hr) / baseline_hr * 100;

  IF hrv_drop_pct < hrv_threshold_pct OR hr_rise_pct < hr_threshold_pct THEN
    RETURN NEW;
  END IF;

  -- v245: quiet while he sleeps and on drinking nights. Heart rate up and HRV down is the alcohol or the night, not a spiral,
  -- and a push at 03:26 broke his no-pushes-while-asleep rule (11-07). The alarm and the strap alerts have their own paths.
  IF NEW.current_sleep_stage IS NOT NULL AND NEW.current_sleep_stage <> 'awake' THEN
    RETURN NEW;
  END IF;
  -- v247: once the alarm sees him asleep the session status is 'asleep', not 'armed', so v245's check never held.
  IF EXISTS (SELECT 1 FROM public.smart_wake_sessions w
              WHERE w.user_id = NEW.user_id AND w.armed_at > now() - interval '20 hours'
                AND (w.status = 'asleep' OR (w.status = 'armed' AND w.sleep_onset_at IS NOT NULL))) THEN
    RETURN NEW;
  END IF;
  -- v247: night_of rolls to the next night at 08:00, so the morning after drinking needs the night just ended too.
  IF public.is_alcohol_mode(NEW.user_id, public.night_of(now())) OR public.is_alcohol_mode(NEW.user_id, public.night_of(now() - interval '12 hours')) THEN
    RETURN NEW;
  END IF;

  SELECT MAX(fired_at) INTO last_alert_at
  FROM spiral_alerts
  WHERE user_id = NEW.user_id;

  IF last_alert_at IS NOT NULL AND last_alert_at > now() - (cooldown_hours || ' hours')::interval THEN
    RETURN NEW;
  END IF;

  INSERT INTO spiral_alerts (
    user_id, hrv_drop_pct, hr_rise_pct, hmm_state, fired_at
  ) VALUES (
    NEW.user_id,
    round(hrv_drop_pct::numeric, 1),
    round(hr_rise_pct::numeric, 1),
    NEW.current_hmm_state,
    now()
  );

  -- real column names are type and context_data
  INSERT INTO notification_queue (
    user_id, type, title, body, scheduled_for, priority, context_data
  ) VALUES (
    NEW.user_id,
    'spiral_alert',
    'body called the brain',
    format('your HRV has been low for a while (down %s%%, HR up %s%%). want to talk?',
           round(hrv_drop_pct, 0)::text, round(hr_rise_pct, 0)::text),
    now(),
    'high',
    jsonb_build_object(
      'hrv_drop_pct', round(hrv_drop_pct, 1),
      'hr_rise_pct', round(hr_rise_pct, 1),
      'hmm_state', NEW.current_hmm_state,
      'deep_link', 'lucid://mini-lucid/spiral'
    )
  );

  RETURN NEW;

EXCEPTION WHEN OTHERS THEN
  PERFORM public.log_trigger_failure(NEW.user_id, 'detect_spiral_state',
                                     SQLSTATE, SQLERRM);
  RETURN NEW;
END;
$function$;
COMMIT;
