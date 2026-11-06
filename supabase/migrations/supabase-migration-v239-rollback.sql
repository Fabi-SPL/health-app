-- v239 rollback
BEGIN;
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
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'sign in first' USING ERRCODE = '42501'; END IF;
  d := public.drunk_now(v_user, now(), false);
  v_live := d->>'reason' IS DISTINCT FROM 'no_live_signal' AND d->>'reason' IS DISTINCT FROM 'no_baseline';
  v_show := v_live AND coalesce((d->>'detected')::boolean, false)
            AND NOT coalesce((d->>'asleep')::boolean, false) AND NOT coalesce((d->>'slept_tonight')::boolean, false);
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
    'updated_at', d->>'as_of');
END $function$
;
DROP FUNCTION IF EXISTS public.drunk_replay_peak(uuid, date);
REVOKE ALL ON FUNCTION public.drunk_avatar_state() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.drunk_avatar_state() TO authenticated;
COMMIT;
