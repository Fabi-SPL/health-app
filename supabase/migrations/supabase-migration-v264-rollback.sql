-- Undo v264. The strap records in strap_records exist nowhere else: copy the table first if they matter.
SET lock_timeout = '2s';
SELECT cron.unschedule(jobid) FROM cron.job WHERE jobname = 'body_minutes_tick';
CREATE OR REPLACE FUNCTION public.ble_daily_coverage_monitor(p_threshold numeric DEFAULT 55)
 RETURNS health_coverage_daily
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_user uuid := '372210e5-1dda-41b3-b759-5ff72293b8ff';
  v_day date := (now() AT TIME ZONE 'Europe/Berlin')::date - 1;
  v_start timestamptz := (v_day::timestamp AT TIME ZONE 'Europe/Berlin');
  v_end   timestamptz := ((v_day + 1)::timestamp AT TIME ZONE 'Europe/Berlin');
  v_live int; v_waking int; v_backfill int;
  v_cov numeric; v_wcov numeric;
  v_row public.health_coverage_daily;
BEGIN
  SELECT count(DISTINCT date_trunc('minute', recorded_at)) INTO v_live
  FROM public.realtime_health
  WHERE user_id = v_user AND source = 'whoop_ble' AND heart_rate > 30
    AND recorded_at >= v_start AND recorded_at < v_end;

  SELECT count(DISTINCT date_trunc('minute', recorded_at)) INTO v_waking
  FROM public.realtime_health
  WHERE user_id = v_user AND source = 'whoop_ble' AND heart_rate > 30
    AND recorded_at >= v_start AND recorded_at < v_end
    AND (recorded_at AT TIME ZONE 'Europe/Berlin')::time >= TIME '08:00';

  SELECT count(*) INTO v_backfill
  FROM public.realtime_health
  WHERE user_id = v_user AND source = 'whoop_ble_backfill'
    AND recorded_at >= v_start AND recorded_at < v_end;

  v_cov := round(v_live / 1440.0 * 100, 1);
  v_wcov := round(v_waking / 960.0 * 100, 1);  -- 08:00-24:00 = 960 min

  INSERT INTO public.health_coverage_daily
    (day, user_id, live_minutes, coverage_pct, waking_minutes, waking_coverage_pct, backfill_rows, computed_at)
  VALUES (v_day, v_user, v_live, v_cov, v_waking, v_wcov, v_backfill, now())
  ON CONFLICT (day) DO UPDATE SET
    live_minutes = EXCLUDED.live_minutes,
    coverage_pct = EXCLUDED.coverage_pct,
    waking_minutes = EXCLUDED.waking_minutes,
    waking_coverage_pct = EXCLUDED.waking_coverage_pct,
    backfill_rows = EXCLUDED.backfill_rows,
    computed_at = now()
  RETURNING * INTO v_row;

  INSERT INTO public.bridge_logs(user_id, source, category, key, value, content, created_at)
  VALUES (v_user, 'server', 'coverage_monitor', 'daily_coverage',
          format('day=%s live_min=%s coverage=%s%% waking=%s%% backfill_rows=%s',
                 v_day, v_live, v_cov, v_wcov, v_backfill),
          format('day=%s live_min=%s coverage=%s%% waking=%s%% backfill_rows=%s',
                 v_day, v_live, v_cov, v_wcov, v_backfill), now());

  IF v_cov < p_threshold THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.notification_queue
      WHERE user_id = v_user AND type = 'ble_coverage'
        AND (context_data->>'day') = v_day::text
    ) THEN
      INSERT INTO public.notification_queue(user_id, type, scheduled_for, title, body, context_data)
      VALUES (v_user, 'ble_coverage', now(),
        'Biometric coverage low',
        format('%s: %s%% live coverage (%s of 1440 min). Target %s%%.', v_day, v_cov, v_live, p_threshold),
        jsonb_build_object('day', v_day::text, 'coverage_pct', v_cov, 'live_minutes', v_live, 'waking_pct', v_wcov));
    END IF;
  END IF;

  RETURN v_row;
END $function$;

CREATE OR REPLACE VIEW public.health_watch AS
SELECT 'night_short'::text AS kind,
    h.metric_date::timestamp with time zone AS at,
    format('night %s scored complete with %s h asleep'::text, h.metric_date, h.sleep_hours) AS detail
   FROM health_metrics h
  WHERE h.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND h.metric_date >= ((now() AT TIME ZONE 'Europe/Berlin'::text)::date - 3) AND h.night_data = 'complete'::text AND h.sleep_hours < 4::numeric
UNION ALL
 SELECT 'night_backfill_missing'::text AS kind,
    o.started_at AS at,
    format('%s min silent from %s, %s min came back, ended %s'::text, o.minutes, to_char((o.started_at AT TIME ZONE 'Europe/Berlin'::text), 'MM-DD HH24:MI'::text), COALESCE(o.recovered_min, 0), to_char((o.ended_at AT TIME ZONE 'Europe/Berlin'::text), 'MM-DD HH24:MI'::text)) AS detail
   FROM strap_outages o
  WHERE o.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND o.night AND o.started_at > (now() - '3 days'::interval) AND o.ended_at < (now() - '02:00:00'::interval) AND o.minutes >= 30 AND COALESCE(o.recovered_min, 0)::numeric < (o.minutes::numeric * 0.8)
UNION ALL
 SELECT 'alarm_session_open'::text AS kind,
    s.armed_at AS at,
    format('session %s still %s'::text, s.id, s.status) AS detail
   FROM smart_wake_sessions s
  WHERE s.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND (s.status <> ALL (ARRAY['done'::text, 'cancelled'::text, 'fired'::text, 'expired'::text])) AND s.armed_at < (now() - '18:00:00'::interval) AND s.armed_at > (now() - '3 days'::interval)
UNION ALL
 SELECT 'phone_asleep_daytime'::text AS kind,
    min(b.created_at) AS at,
    format('%s strap events with sleep=true between 13:00 and 20:00'::text, count(*)) AS detail
   FROM bridge_logs b
  WHERE b.user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid AND b.created_at > (now() - '24:00:00'::interval) AND (b.key = ANY (ARRAY['evt_ble_disconnected'::text, 'history_drain_skipped'::text])) AND b.value ~~ '%sleep=true%'::text AND EXTRACT(hour FROM (b.created_at AT TIME ZONE 'Europe/Berlin'::text)) >= 13::numeric AND EXTRACT(hour FROM (b.created_at AT TIME ZONE 'Europe/Berlin'::text)) <= 19::numeric
 HAVING count(*) > 0
UNION ALL
 SELECT 'cron_failed'::text AS kind,
    max(d.start_time) AS at,
    format('%s failed %s times: %s'::text, j.jobname, count(*), "left"(max(d.return_message), 160)) AS detail
   FROM cron.job_run_details d
     JOIN cron.job j USING (jobid)
  WHERE d.start_time > (now() - '24:00:00'::interval) AND d.status = 'failed'::text
  GROUP BY j.jobname
UNION ALL
 SELECT 'client_error'::text AS kind,
    max(e.created_at) AS at,
    format('%s x %s: %s'::text, count(*), e.area, "left"(max(e.message), 160)) AS detail
   FROM client_error_log e
  WHERE e.created_at > (now() - '24:00:00'::interval)
  GROUP BY e.area;

DROP FUNCTION IF EXISTS public.strap_records_in(text);
DROP FUNCTION IF EXISTS public.body_tick(uuid);
DROP FUNCTION IF EXISTS public.refresh_body_days(uuid, date, date);
DROP FUNCTION IF EXISTS public.refresh_body_minutes(uuid, timestamptz, timestamptz);
DROP FUNCTION IF EXISTS public.strap_records_store(uuid, bytea);
DROP TABLE IF EXISTS public.body_days, public.body_minutes, public.strap_records;
NOTIFY pgrst, 'reload schema';
