-- v248: a morning-after blow belongs to the night just ended and never opens tonight.
BEGIN;
CREATE OR REPLACE FUNCTION public.log_breath_reading(p_promille numeric, p_ts timestamp with time zone DEFAULT now(), p_device text DEFAULT 'ACE Q'::text, p_wait_min integer DEFAULT NULL::integer, p_note text DEFAULT NULL::text, p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_user uuid := coalesce(auth.uid(), p_user); v_night date := public.night_of(p_ts); d jsonb; d2 jsonb; v_id bigint; v_kind text; v_rejudged jsonb; v_counted text;
BEGIN
  -- v248: night_of rolls to the coming night at 08:00. A blow before 14:00 the morning after a drinking night is that night's
  -- leftover (or its 0.00), so it belongs to the night just ended and must not open tonight as a drinking night.
  IF extract(hour from p_ts AT TIME ZONE 'Europe/Berlin') BETWEEN 8 AND 13 AND public.drinking_flagged_night(v_user, v_night - 1) THEN
    v_night := v_night - 1;
  END IF;
  d := public.drunk_now(v_user, p_ts, false);
  INSERT INTO public.breath_readings(user_id, ts, night, promille, device, wait_min, note, meter_intensity, meter_elevation, meter_promille, hr_promille)
  VALUES (v_user, p_ts, v_night, p_promille, p_device, p_wait_min, p_note, coalesce(d->>'hr_intensity', d->>'intensity')::numeric, (d->>'elevation_bpm')::numeric,
          (d->>'promille')::numeric, (d->>'hr_promille')::numeric)
  RETURNING id INTO v_id;
  IF p_promille >= 0.05 THEN
    INSERT INTO public.drink_nights AS n (user_id, night, label, label_source, opened_at, opened_by)
    VALUES (v_user, v_night, 'drinking', 'breath', p_ts, 'breath')
    ON CONFLICT (user_id, night) DO UPDATE SET label = 'drinking',
      label_source = CASE WHEN n.label_source = 'fabi' THEN 'fabi' ELSE 'breath' END,
      opened_at = coalesce(n.opened_at, EXCLUDED.opened_at), opened_by = coalesce(n.opened_by, 'breath'), updated_at = now();
  END IF;
  -- v244: what this blow was worth, and which earlier blows it re-judged (a fast fall marks them mouth alcohol, otherwise it confirms them)
  SELECT k.kind INTO v_kind FROM public.breath_reading_kinds(v_user, p_ts - interval '1 second', p_ts) k WHERE k.id = v_id;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', k.id, 'at', k.ts, 'promille', k.promille, 'kind', k.kind) ORDER BY k.ts), '[]'::jsonb) INTO v_rejudged
    FROM public.breath_reading_kinds(v_user, p_ts - interval '31 minutes', p_ts) k
   WHERE k.id <> v_id AND (k.exposed_by = v_id OR k.confirmed_by = v_id);
  d2 := public.drunk_now(v_user, p_ts, false);
  v_counted := CASE WHEN v_kind = 'anchor' THEN 'counted'
                    WHEN (d2->'breath'->>'at')::timestamptz = p_ts THEN 'capped'
                    ELSE 'not_yet' END;
  RETURN jsonb_build_object('id', v_id, 'ts', p_ts, 'promille', p_promille, 'meter_promille', d->'promille', 'hr_promille', d->'hr_promille',
                            'meter_intensity', d->'intensity', 'night', v_night,
                            'kind', v_kind, 'counted', v_counted, 'rejudged', v_rejudged,
                            'confirm_from', CASE WHEN v_kind = 'ceiling' THEN p_ts + interval '3 minutes' END,
                            'confirm_until', CASE WHEN v_kind = 'ceiling' THEN p_ts + interval '30 minutes' END,
                            'meter_after', d2->'promille', 'range_after', d2->'promille_range', 'night_scale', d2->'night_scale',
                            'night_readings', d2->'night_readings');
END $function$;
COMMIT;
