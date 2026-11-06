-- v239: an evening the phone missed is re-read from strap history before the morning judges it.
-- The avatar read gains the detected start, the latest breath reading, data age and a fixed estimate line.
BEGIN;
CREATE OR REPLACE FUNCTION public.drunk_replay_peak(p_user uuid, p_night date)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_peak numeric; v_at timestamptz;
BEGIN
  SELECT (x.d->>'intensity')::numeric, x.t INTO v_peak, v_at
    FROM (SELECT t, public.drunk_now(p_user, t, false) d
            FROM generate_series(((p_night - 1)::timestamp + time '16:00') AT TIME ZONE 'Europe/Berlin',
                                 (p_night::timestamp + time '08:00') AT TIME ZONE 'Europe/Berlin',
                                 interval '15 minutes') t) x
   WHERE x.d->>'intensity' IS NOT NULL
   ORDER BY (x.d->>'intensity')::numeric DESC, x.t LIMIT 1;
  IF v_peak IS NULL THEN RETURN NULL; END IF;
  INSERT INTO public.drink_nights AS n (user_id, night, peak, peak_at)
  VALUES (p_user, p_night, v_peak, v_at)
  ON CONFLICT (user_id, night) DO UPDATE SET peak = EXCLUDED.peak, peak_at = EXCLUDED.peak_at, updated_at = now()
   WHERE EXCLUDED.peak > coalesce(n.peak, -1);
  RETURN v_peak;
END $function$
;
CREATE OR REPLACE FUNCTION public.drunk_daily(p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_before jsonb; v_confirm jsonb; v_flipped int := 0; r record;
BEGIN
  SELECT coalesce(jsonb_object_agg(d::date::text, public.drinking_flagged_night(p_user, d::date)), '{}') INTO v_before
    FROM generate_series(current_date - 2, current_date, interval '1 day') d;
  -- an evening the phone missed gets its peak once the strap history lands, so the morning judges it like any other
  FOR r IN SELECT d::date night FROM generate_series(current_date - 1, current_date, interval '1 day') d LOOP
    BEGIN
      PERFORM public.drunk_replay_peak(p_user, r.night);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'drunk_daily: replay % failed: %', r.night, SQLERRM;
    END;
  END LOOP;
  v_confirm := public.drunk_confirm_nights(p_user, 3);
  -- a night the morning changed gets re-scored under the right rules, same as a tap would
  FOR r IN SELECT d::date night FROM generate_series(current_date - 2, current_date, interval '1 day') d
            WHERE public.drinking_flagged_night(p_user, d::date) IS DISTINCT FROM (v_before->>(d::date::text))::boolean
  LOOP
    BEGIN
      PERFORM public.recompute_health_metrics(p_user, r.night);
      v_flipped := v_flipped + 1;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'drunk_daily: recompute % failed: %', r.night, SQLERRM;
    END;
  END LOOP;
  RETURN jsonb_build_object('confirm', v_confirm, 'rescored', v_flipped,
                            'baseline', public.refresh_drunk_baseline(p_user, 35),
                            'fit', public.fit_drunk_scale(p_user, true));
END $function$
;
CREATE OR REPLACE FUNCTION public.drunk_avatar_state()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_user uuid := auth.uid(); d jsonb; v_live boolean; v_show boolean;
        v_opened timestamptz; v_breath numeric; v_breath_at timestamptz;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'sign in first' USING ERRCODE = '42501'; END IF;
  d := public.drunk_now(v_user, now(), false);
  v_live := d->>'reason' IS DISTINCT FROM 'no_live_signal' AND d->>'reason' IS DISTINCT FROM 'no_baseline';
  v_show := v_live AND coalesce((d->>'detected')::boolean, false)
            AND NOT coalesce((d->>'asleep')::boolean, false) AND NOT coalesce((d->>'slept_tonight')::boolean, false);
  SELECT n.opened_at INTO v_opened FROM public.drink_nights n WHERE n.user_id = v_user AND n.night = public.night_of(now());
  SELECT b.promille, b.ts INTO v_breath, v_breath_at FROM public.breath_readings b
   WHERE b.user_id = v_user AND b.ts > now() - interval '90 minutes' ORDER BY b.ts DESC LIMIT 1;
  RETURN jsonb_build_object(
    'stage', CASE WHEN v_show THEN (d->>'stage')::int WHEN v_live THEN 0 END,
    'label', CASE WHEN v_show THEN d->>'label' WHEN v_live THEN 'sober' ELSE 'unknown' END,
    'intensity', CASE WHEN v_show THEN (d->>'intensity')::numeric WHEN v_live THEN 0 END,
    'drinking', coalesce((d->>'detected')::boolean, false),
    'source', d->>'source',
    'trend', CASE WHEN v_show THEN d->>'trend' END,
    'confidence', (d->>'confidence')::numeric,
    'promille', CASE WHEN v_show THEN (d->>'promille')::numeric END,
    'promille_range', CASE WHEN v_show THEN d->'promille_range' END,
    'promille_basis', d->>'promille_basis',
    'peak_tonight', (d->>'peak_tonight')::numeric,
    'stale', NOT v_live,
    'updated_at', d->>'as_of',
    'data_age_min', (d->>'data_age_min')::numeric,
    'opened_at', v_opened,
    'breath_promille', v_breath,
    'breath_at', v_breath_at,
    'note', 'estimate, never for driving');
END $function$
;
REVOKE ALL ON FUNCTION public.drunk_replay_peak(uuid, date) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.drunk_daily(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.drunk_avatar_state() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.drunk_avatar_state() TO authenticated;
COMMIT;
