-- v251: afternoon stage guard for current_state (phone stage stuck after the smart-alarm wake)
CREATE OR REPLACE FUNCTION public.refresh_current_state_from_realtime()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_user UUID := NEW.user_id;
  v_now TIMESTAMPTZ := NEW.recorded_at;

  v_last_15m_start TIMESTAMPTZ := v_now - INTERVAL '15 minutes';
  v_last_1h_start  TIMESTAMPTZ := v_now - INTERVAL '1 hour';
  v_last_7d_start  TIMESTAMPTZ := v_now - INTERVAL '7 days';

  v_cog_15m NUMERIC;
  v_cog_label TEXT;
  v_illness_1h NUMERIC;
  v_baseline_hrv NUMERIC;
  v_baseline_rhr INTEGER;
  v_baseline_rr NUMERIC;

  -- normalised copies: current_state carries CHECK constraints that
  -- realtime_health does not, so out-of-set values become NULL, never fatal
  v_stage TEXT;
  v_readiness TEXT;
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.current_state
    WHERE user_id = v_user AND updated_at > v_now - INTERVAL '5 seconds'
  ) THEN
    RETURN NEW;
  END IF;

  -- v183: the on-device label calls ~2.5x more of the night 'awake' than the nightly
  -- rollup does (274-472 min vs 76-121), which is what made the app say "awake" for
  -- long stretches of an ordinary night. Keep the awake call only when the heart rate
  -- actually agrees; otherwise it is light sleep. Everything else passes through.
  v_stage := CASE lower(coalesce(NEW.sleep_stage, ''))
               WHEN 'awake'     THEN
                 CASE WHEN NEW.heart_rate IS NULL
                        OR NEW.heart_rate >= COALESCE(
                             (SELECT baseline_resting_hr + 10 FROM public.current_state WHERE user_id = v_user), 62)
                      THEN 'awake' ELSE 'light' END
               WHEN 'light'     THEN 'light'
               WHEN 'deep'      THEN 'deep'
               WHEN 'rem'       THEN 'rem'
               WHEN 'light_rem' THEN 'light'
               WHEN 'sws'       THEN 'deep'
               ELSE NULL
             END;

  -- v251: the phone alarm path cleared its sleep flag but kept the stage, so afternoons uploaded "light" until 21:00.
  -- After the night has closed, between 12:00 and 21:00, a heart rate 15 over resting is awake whatever the phone says.
  IF v_stage IN ('light','deep','rem')
     AND (v_now AT TIME ZONE 'Europe/Berlin')::time >= '12:00'
     AND (v_now AT TIME ZONE 'Europe/Berlin')::time <  '21:00'
     AND NEW.heart_rate >= COALESCE((SELECT baseline_resting_hr + 15 FROM public.current_state WHERE user_id = v_user), 66)
     AND EXISTS (SELECT 1 FROM public.health_metrics h
                 WHERE h.user_id = v_user AND h.sleep_end IS NOT NULL
                   AND h.sleep_end > v_now - INTERVAL '14 hours'
                   AND h.sleep_end < v_now - INTERVAL '30 minutes') THEN
    v_stage := 'awake';
  END IF;

  v_readiness := CASE lower(coalesce(NEW.readiness, ''))
                   WHEN 'green'  THEN 'green'
                   WHEN 'yellow' THEN 'yellow'
                   WHEN 'red'    THEN 'red'
                   ELSE NULL
                 END;

  SELECT AVG(cognitive_capacity) INTO v_cog_15m
  FROM public.realtime_health
  WHERE user_id = v_user AND recorded_at >= v_last_15m_start
    AND cognitive_capacity IS NOT NULL AND cognitive_capacity > 0;

  SELECT cognitive_label INTO v_cog_label
  FROM public.realtime_health
  WHERE user_id = v_user AND recorded_at >= v_last_15m_start
    AND cognitive_label IS NOT NULL
  GROUP BY cognitive_label ORDER BY COUNT(*) DESC LIMIT 1;

  IF v_cog_label IS NOT NULL AND v_cog_label NOT IN ('Full','Good','Reduced','Low') THEN
    v_cog_label := NULL;
  END IF;

  SELECT MAX(illness_risk) INTO v_illness_1h
  FROM public.realtime_health
  WHERE user_id = v_user AND recorded_at >= v_last_1h_start
    AND illness_risk IS NOT NULL;

  -- audit #38: resting HR is the LOW of sleeping HR, not its average.
  SELECT AVG(hrv_rmssd),
         (percentile_cont(0.05) WITHIN GROUP (ORDER BY heart_rate))::INTEGER,
         AVG(respiratory_rate)
  INTO v_baseline_hrv, v_baseline_rhr, v_baseline_rr
  FROM public.realtime_health
  WHERE user_id = v_user AND recorded_at >= v_last_7d_start
    AND sleep_stage IN ('deep','rem','light')
    AND hrv_rmssd IS NOT NULL AND hrv_rmssd > 0;

  INSERT INTO public.current_state (
    user_id, updated_at,
    strap_connected, last_ble_sample_at, battery_pct,
    current_hr, current_hrv_rmssd, current_sdnn, current_dfa_alpha1, current_respiratory_rate,
    current_cognitive_capacity, current_cognitive_label, current_readiness,
    current_illness_risk, current_sleep_stage,
    current_hmm_state, current_hmm_state_id,
    baseline_hrv_avg, baseline_resting_hr, baseline_respiratory_rate,
    current_activity_state
  ) VALUES (
    v_user, v_now,
    TRUE, v_now, NEW.battery_pct,
    NEW.heart_rate, NEW.hrv_rmssd, NEW.sdnn, NEW.dfa_alpha1, NEW.respiratory_rate,
    v_cog_15m::INTEGER, v_cog_label, v_readiness,
    v_illness_1h, v_stage,
    NEW.hmm_state, NEW.hmm_state_id,
    v_baseline_hrv, v_baseline_rhr, v_baseline_rr,
    CASE
      WHEN v_stage IN ('deep','rem','light') THEN 'sleeping'
      WHEN NEW.heart_rate > 110 THEN 'active'
      ELSE 'resting'
    END
  )
  ON CONFLICT (user_id) DO UPDATE SET
    updated_at = EXCLUDED.updated_at,
    strap_connected = TRUE,
    last_ble_sample_at = EXCLUDED.last_ble_sample_at,
    battery_pct = EXCLUDED.battery_pct,
    current_hr = EXCLUDED.current_hr,
    current_hrv_rmssd = EXCLUDED.current_hrv_rmssd,
    current_sdnn = COALESCE(EXCLUDED.current_sdnn, current_state.current_sdnn),
    current_dfa_alpha1 = COALESCE(EXCLUDED.current_dfa_alpha1, current_state.current_dfa_alpha1),
    current_respiratory_rate = COALESCE(EXCLUDED.current_respiratory_rate, current_state.current_respiratory_rate),
    current_cognitive_capacity = COALESCE(EXCLUDED.current_cognitive_capacity, current_state.current_cognitive_capacity),
    current_cognitive_label = COALESCE(EXCLUDED.current_cognitive_label, current_state.current_cognitive_label),
    current_readiness = COALESCE(EXCLUDED.current_readiness, current_state.current_readiness),
    current_illness_risk = COALESCE(EXCLUDED.current_illness_risk, current_state.current_illness_risk),
    current_sleep_stage = EXCLUDED.current_sleep_stage,
    current_hmm_state = COALESCE(EXCLUDED.current_hmm_state, current_state.current_hmm_state),
    current_hmm_state_id = COALESCE(EXCLUDED.current_hmm_state_id, current_state.current_hmm_state_id),
    baseline_hrv_avg = COALESCE(EXCLUDED.baseline_hrv_avg, current_state.baseline_hrv_avg),
    baseline_resting_hr = COALESCE(EXCLUDED.baseline_resting_hr, current_state.baseline_resting_hr),
    baseline_respiratory_rate = COALESCE(EXCLUDED.baseline_respiratory_rate, current_state.baseline_respiratory_rate),
    current_activity_state = EXCLUDED.current_activity_state;

  RETURN NEW;

EXCEPTION WHEN OTHERS THEN
  PERFORM public.log_trigger_failure(v_user, 'refresh_current_state_from_realtime',
                                     SQLSTATE, SQLERRM);
  RETURN NEW;
END;
$function$;
