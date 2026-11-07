-- v244: every breath reading counts by what it is worth. A blow under 10 min after a sip (or with the wait unknown) can only
-- pull the meter down until a second blow 3-30 min later confirms it; a later blow that falls faster than the body clears
-- alcohol marks the earlier one as mouth alcohol. Tonight's heart-to-breath scale is shrunk toward 1 by one pseudo-reading.
-- The personal fit learns only from clean or confirmed blows and logs every fit. breath_accuracy() reports the error.
BEGIN;
ALTER TABLE public.breath_readings ADD COLUMN IF NOT EXISTS meter_promille numeric, ADD COLUMN IF NOT EXISTS hr_promille numeric;
CREATE TABLE IF NOT EXISTS public.drunk_fit_log (id bigserial PRIMARY KEY, user_id uuid NOT NULL, fitted_at timestamptz NOT NULL DEFAULT now(),
  applied boolean NOT NULL, result jsonb NOT NULL, previous jsonb);
ALTER TABLE public.drunk_fit_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.drunk_fit_log FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.breath_reading_kinds(p_user uuid, p_from timestamptz, p_to timestamptz, p_wait int DEFAULT NULL)
 RETURNS TABLE(id bigint, ts timestamptz, night date, promille numeric, wait_min int, kind text, exposed_by bigint, confirmed_by bigint)
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $f$
  -- v244: what each blow is worth, judged only on blows up to p_to (replayable).
  -- mouth:   a later blow within 30 min fell faster than the body can clear alcohol (0.08 two-blow tolerance + 0.30 per mille/h)
  -- anchor:  marked 10+ min after the last sip (breath_min_wait; a swallowed sip leaves ~0.04 per mille at 10 min, Wigmore 2001 n=30),
  --          or confirmed by a second blow 3-30 min later that did not fall like that (mouth alcohol half-life ~1.9 min, Ernstgard 2020)
  -- ceiling: under 10 min after a sip or wait unknown, not yet confirmed; mouth alcohol only pushes a reading up, so it can only pull the meter down
  SELECT b.id, b.ts, b.night, b.promille, b.wait_min,
         CASE WHEN x.exposed_by IS NOT NULL THEN 'mouth'
              WHEN coalesce(b.wait_min, -1) >= coalesce(p_wait, w.cfg_wait, 15) OR x.confirmed_by IS NOT NULL THEN 'anchor'
              ELSE 'ceiling' END,
         x.exposed_by, x.confirmed_by
    FROM public.breath_readings b
    LEFT JOIN LATERAL (
      SELECT (SELECT j.id FROM public.breath_readings j
               WHERE j.user_id = b.user_id AND j.ts > b.ts AND j.ts <= least(p_to, b.ts + interval '30 minutes')
                 AND j.promille < b.promille - (0.08 + 0.30 * extract(epoch from j.ts - b.ts) / 3600)
               ORDER BY j.ts LIMIT 1) AS exposed_by,
             (SELECT j.id FROM public.breath_readings j
               WHERE j.user_id = b.user_id AND j.ts >= b.ts + interval '3 minutes' AND j.ts <= least(p_to, b.ts + interval '30 minutes')
               ORDER BY j.ts LIMIT 1) AS confirmed_by
    ) x ON true
    LEFT JOIN LATERAL (SELECT (cfg->'drunk'->'hr_floor'->>'breath_min_wait')::int AS cfg_wait FROM public.biostate_config WHERE user_id = p_user) w ON true
   WHERE b.user_id = p_user AND b.ts > p_from AND b.ts <= p_to
$f$;
CREATE OR REPLACE FUNCTION public.drunk_now(p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid, p_end timestamp with time zone DEFAULT now(), p_persist boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c jsonb;
  e0 numeric; e1 numeric; tau numeric; k numeric; hyst numeric; lookback int; stale int;
  ev_from int; ev_to int; suspect_at numeric; act_el numeric; auto_open boolean; auto_at numeric; vr_at numeric;
  ppp numeric; v_basis text; v_vr boolean := false; v_closed boolean := false; v_src text; v_latched text;
  v_night date; v_flag boolean; v_open boolean; v_gated boolean; v_reason text;
  v_base numeric[]; v_sleep tstzrange[]; v_work tstzrange[];
  v_last timestamptz; v_age numeric; v_cov numeric; v_conf numeric;
  r record; v_slot int; v_h int; v_el numeric; v_L numeric; v_dt numeric; v_pt timestamptz;
  v_A numeric := 0; v_stage int := 0; v_raw int; v_asleep boolean := false; v_active boolean := false;
  v_slept boolean := false; show_at numeric; v_status text; v_word text;
  v_peak numeric := 0; v_peak_at timestamptz; v_first20 timestamptz; v_A30 numeric;
  v_bts timestamptz[]; v_bpm numeric[]; v_bk text[]; v_cap numeric; v_anc_kind text; sn_w0 numeric;
  v_used int := 0; v_capped int := 0; v_waiting int := 0; v_mouth int := 0; v_bi int := 1; v_bn int := 0; v_hit boolean;
  v_anc_at timestamptz; v_anc_pm numeric; v_anc_pts numeric; v_anc_L numeric; v_anc_live boolean := false; v_anc_h numeric;
  v_Ahr numeric := 0; v_Ahr_prev numeric := 0; v_sn numeric := 1; v_spa numeric := 0; v_saa numeric := 0; v_Lraw numeric := 0; v_half numeric; anc_wait int; anc_hold numeric;
  v_last_bkt timestamptz; v_last_med numeric; v_last_floor numeric; v_last_base numeric; v_last_el numeric;
  v_labels text[] := ARRAY['sober','buzzed','tipsy','drunk','wasted'];
  v_note text := 'Estimate from your heart rate against your own sober evenings. Not a blood alcohol test. Never use it to decide whether you can drive.';
  v_out jsonb;
BEGIN
  SELECT cfg->'drunk'->'hr_floor' INTO c FROM public.biostate_config WHERE user_id = p_user;
  c := coalesce(c, '{}'::jsonb);
  e0 := coalesce((c->>'e0')::numeric, 8);          e1 := coalesce((c->>'e1')::numeric, 30);
  tau := coalesce((c->>'tau_min')::numeric, 45);   k := coalesce((c->>'elim_per_h')::numeric, 12);
  hyst := coalesce((c->>'hysteresis')::numeric, 4);
  lookback := coalesce((c->>'lookback_h')::int, 10); stale := coalesce((c->>'stale_min')::int, 15);
  ev_from := coalesce((c->>'evidence_from_h')::int, 16); ev_to := coalesce((c->>'evidence_to_h')::int, 8);
  show_at := coalesce((c->>'show_at')::numeric, 20);
  suspect_at := coalesce((c->>'suspect_at')::numeric, 40); act_el := coalesce((c->>'active_el')::numeric, 45);
  auto_open := coalesce((c->>'auto_open')::boolean, false); auto_at := coalesce((c->>'auto_open_at')::numeric, 60);
  vr_at := coalesce((c->>'vr_open_at')::numeric, 30);
  -- 12 points/h falling = 0.15 promille/h elimination until breath readings replace it
  ppp := coalesce((c->>'promille_per_point')::numeric, 0.0125);
  anc_wait := coalesce((c->>'breath_min_wait')::int, 15); anc_hold := coalesce((c->>'breath_hold_h')::numeric, 6);
  sn_w0 := coalesce((c->>'night_scale_prior_w')::numeric, 400);   -- one pseudo-reading at intensity 20 saying "scale 1"
  v_basis := CASE WHEN c ? 'promille_per_point' THEN 'breath' ELSE 'prior' END;

  -- the tap belongs to the night it was made for (v207), not to today's calendar date
  v_night := public.night_of(p_end);
  v_flag := public.drinking_tapped_night(p_user, v_night);
  -- his word beats the detector both ways: a 'not drinking' tap or a 'sober' correction keeps the automatic gate shut
  v_closed := NOT v_flag AND (
    coalesce((SELECT NOT a.manual_drinking FROM public.alcohol_flags a
               WHERE a.user_id = p_user AND public.night_of(a.created_at) = v_night
               ORDER BY a.created_at DESC LIMIT 1), false)
    OR EXISTS (SELECT 1 FROM public.state_truth_log t
                WHERE t.user_id = p_user AND t.detector = 'drunk' AND lower(coalesce(t.corrected_state, '')) = 'sober'
                  AND t.ts <= p_end AND t.ts > p_end - interval '3 hours'));
  SELECT n.opened_by INTO v_latched FROM public.drink_nights n
   WHERE n.user_id = p_user AND n.night = v_night AND n.opened_at <= p_end;
  SELECT coalesce(v.vr_live_until > p_end, false) INTO v_vr FROM public.vrc_settings v WHERE v.user_id = p_user;
  v_vr := coalesce(v_vr, false);

  SELECT array_agg(floor_bpm ORDER BY slot) INTO v_base
    FROM public.drunk_floor_baseline WHERE user_id = p_user;
  IF coalesce(array_length(v_base, 1), 0) < 48 THEN
    RETURN jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v244', 'ts', p_end,
      'gated', NOT v_flag, 'alcohol_mode', v_flag, 'stage', NULL, 'label', 'unknown', 'confidence', 0,
      'reason', 'no_baseline', 'note', v_note);
  END IF;

  -- asleep: last nights' scored sleep, plus tonight's live onset from the alarm session
  SELECT array_agg(tstzrange(s0, s1, '[)')) INTO v_sleep FROM (
    SELECT h.sleep_start s0, h.sleep_end s1 FROM public.health_metrics h
     WHERE h.user_id = p_user AND h.metric_date BETWEEN public.night_of(p_end - make_interval(hours => lookback)) - 1 AND v_night
       AND h.sleep_start IS NOT NULL AND h.sleep_start <= p_end
    UNION ALL
    SELECT s.sleep_onset_at,
           coalesce(s.fired_at, CASE WHEN s.status IN ('done','cancelled','fired','expired') THEN s.updated_at END, 'infinity')
      FROM public.smart_wake_sessions s
     WHERE s.user_id = p_user AND s.sleep_onset_at IS NOT NULL
       AND s.sleep_onset_at <= p_end AND s.sleep_onset_at > p_end - interval '36 hours'
  ) x WHERE s1 > s0;

  SELECT array_agg(tstzrange(w0, w1, '[)')) INTO v_work FROM (
    SELECT coalesce(w.detected_start, w.started_at) - interval '10 minutes' w0,
           coalesce(w.detected_end, w.ended_at, w.started_at + make_interval(secs => coalesce(w.duration_sec, 3600)))
             + interval '45 minutes' w1
      FROM public.workout_sessions w
     WHERE w.user_id = p_user AND w.started_at <= p_end AND w.started_at > p_end - make_interval(hours => lookback + 6)
  ) x WHERE w1 > w0;
  v_sleep := coalesce(v_sleep, '{}'); v_work := coalesce(v_work, '{}');

  -- v244: every blow counts by its kind (breath_reading_kinds): anchor sets the meter, ceiling can only pull it down
  -- (under 10 min after a sip or wait unknown, until a second blow confirms it), mouth is ignored.
  SELECT array_agg(x.ts ORDER BY x.ts), array_agg(x.promille ORDER BY x.ts), array_agg(x.kind ORDER BY x.ts) INTO v_bts, v_bpm, v_bk
    FROM public.breath_reading_kinds(p_user, p_end - make_interval(hours => lookback), p_end, anc_wait) x;
  v_bn := coalesce(array_length(v_bts, 1), 0);

  -- forward pass over the last lookback hours; same input gives the same answer (replayable)
  FOR r IN SELECT * FROM public.drunk_hr_floor(p_user, p_end - make_interval(hours => lookback), p_end) ORDER BY bkt LOOP
    v_slot := (extract(hour from r.bkt AT TIME ZONE 'Europe/Berlin') * 2
               + (extract(minute from r.bkt AT TIME ZONE 'Europe/Berlin') >= 30)::int)::int;
    v_h := extract(hour from r.bkt AT TIME ZONE 'Europe/Berlin')::int;
    v_el := r.floor_bpm - v_base[v_slot + 1];
    v_asleep := (r.bkt <@ ANY(v_sleep)) AND v_el < e0;
    v_active := v_el > act_el OR (r.bkt <@ ANY(v_work));
    v_dt := CASE WHEN v_pt IS NULL THEN 5 ELSE extract(epoch from r.bkt - v_pt) / 60 END;
    v_pt := r.bkt;
    v_L := CASE WHEN (v_h >= ev_from OR v_h < ev_to) AND NOT v_asleep
                THEN greatest(0, least(1, (v_el - e0) / (e1 - e0))) * 100 ELSE 0 END;
    v_Lraw := v_L;
    -- heart-rate-only track: the fit and the morning comparison need the meter that never saw a reading
    v_Ahr_prev := v_Ahr;
    IF NOT v_active THEN
      IF v_L > v_Ahr THEN v_Ahr := v_Ahr + (v_L - v_Ahr) * (1 - exp(-least(v_dt, 60) / tau));
      ELSE v_Ahr := greatest(v_L, v_Ahr - k * v_dt / 60); END IF;
    END IF;
    v_hit := false;
    WHILE v_bi <= v_bn AND v_bts[v_bi] <= r.bkt LOOP
      v_cap := CASE WHEN v_hit THEN v_anc_pts ELSE v_A END;
      IF v_bk[v_bi] = 'mouth' THEN
        IF public.night_of(v_bts[v_bi]) = v_night THEN v_mouth := v_mouth + 1; END IF;
      ELSIF v_bk[v_bi] = 'anchor' OR v_bpm[v_bi] / ppp < v_cap THEN
        v_anc_at := v_bts[v_bi]; v_anc_pm := v_bpm[v_bi]; v_anc_pts := v_bpm[v_bi] / ppp; v_anc_L := v_Lraw; v_anc_kind := v_bk[v_bi];
        -- v242/v244: tonight's readings re-fit tonight's heart-rate scale, shrunk toward 1 by one pseudo-reading so no single blow takes over
        IF v_bpm[v_bi] > 0 AND v_Ahr >= 8 AND public.night_of(v_bts[v_bi]) = v_night THEN
          v_spa := v_spa + v_bpm[v_bi] * v_Ahr; v_saa := v_saa + v_Ahr * v_Ahr;
          v_sn := greatest(0.5, least(2, (v_spa + sn_w0 * ppp) / (v_saa + sn_w0) / ppp));
        END IF;
        IF public.night_of(v_bts[v_bi]) = v_night THEN
          IF v_bk[v_bi] = 'anchor' THEN v_used := v_used + 1; ELSE v_capped := v_capped + 1; END IF;
        END IF;
        v_hit := true;
      ELSIF public.night_of(v_bts[v_bi]) = v_night THEN v_waiting := v_waiting + 1;
      END IF;
      v_bi := v_bi + 1;
    END LOOP;
    IF v_hit THEN
      v_A := v_anc_pts;
    ELSIF NOT v_active THEN
      IF v_anc_at IS NOT NULL AND r.bkt - v_anc_at < make_interval(hours => anc_hold::int) THEN
        -- v243: what he blew leaves at the elimination rate; new drinking is the smoothed heart-only track's rise,
        -- scaled to tonight's breath. (v241-v242 measured the rise against one noisy minute, so a low early reading flattened the night.)
        IF v_Ahr > v_Ahr_prev THEN v_A := v_A + (v_Ahr - v_Ahr_prev) * v_sn;
        ELSE v_A := greatest(0, v_A - k * v_dt / 60); END IF;
      ELSIF v_L > v_A THEN v_A := v_A + (v_L - v_A) * (1 - exp(-least(v_dt, 60) / tau));
      ELSE v_A := greatest(v_L, v_A - k * v_dt / 60); END IF;
    END IF;
    v_raw := least(4, floor(v_A / 20))::int;
    IF NOT v_asleep THEN                                  -- stage frozen while asleep: no change, no push
      IF v_raw > v_stage THEN v_stage := v_raw;
      ELSIF v_A < 20 * v_stage - hyst THEN v_stage := least(4, floor((v_A + hyst) / 20))::int; END IF;
    END IF;
    IF public.night_of(r.bkt) = v_night THEN
      -- only sleep that began this night (21:00-08:00) ends it; a lie-in past 08:00 belongs to the night before
      IF v_asleep AND (v_h >= 21 OR v_h < ev_to) THEN v_slept := true; END IF;
      IF v_A > v_peak THEN v_peak := v_A; v_peak_at := r.bkt; END IF;
      IF v_first20 IS NULL AND v_A >= 20 THEN v_first20 := r.bkt; END IF;
    END IF;
    IF r.bkt <= p_end - interval '30 minutes' THEN v_A30 := v_A; END IF;
    v_last_bkt := r.bkt; v_last_med := r.med; v_last_floor := r.floor_bpm;
    v_last_base := v_base[v_slot + 1]; v_last_el := v_el;
  END LOOP;

  -- a reading newer than the last heart-rate minute still counts now: the page shows it the moment he logs it
  v_hit := false;
  WHILE v_bi <= v_bn LOOP
      v_cap := CASE WHEN v_hit THEN v_anc_pts ELSE v_A END;
      IF v_bk[v_bi] = 'mouth' THEN
        IF public.night_of(v_bts[v_bi]) = v_night THEN v_mouth := v_mouth + 1; END IF;
      ELSIF v_bk[v_bi] = 'anchor' OR v_bpm[v_bi] / ppp < v_cap THEN
        v_anc_at := v_bts[v_bi]; v_anc_pm := v_bpm[v_bi]; v_anc_pts := v_bpm[v_bi] / ppp; v_anc_L := v_Lraw; v_anc_kind := v_bk[v_bi];
        -- v242/v244: tonight's readings re-fit tonight's heart-rate scale, shrunk toward 1 by one pseudo-reading so no single blow takes over
        IF v_bpm[v_bi] > 0 AND v_Ahr >= 8 AND public.night_of(v_bts[v_bi]) = v_night THEN
          v_spa := v_spa + v_bpm[v_bi] * v_Ahr; v_saa := v_saa + v_Ahr * v_Ahr;
          v_sn := greatest(0.5, least(2, (v_spa + sn_w0 * ppp) / (v_saa + sn_w0) / ppp));
        END IF;
        IF public.night_of(v_bts[v_bi]) = v_night THEN
          IF v_bk[v_bi] = 'anchor' THEN v_used := v_used + 1; ELSE v_capped := v_capped + 1; END IF;
        END IF;
        v_hit := true;
      ELSIF public.night_of(v_bts[v_bi]) = v_night THEN v_waiting := v_waiting + 1;
      END IF;
      v_bi := v_bi + 1;
  END LOOP;
  IF v_hit THEN
    v_A := v_anc_pts;
    v_raw := least(4, floor(v_A / 20))::int;
    IF v_raw > v_stage THEN v_stage := v_raw;
    ELSIF v_A < 20 * v_stage - hyst THEN v_stage := least(4, floor((v_A + hyst) / 20))::int; END IF;
    IF v_A > v_peak THEN v_peak := v_A; v_peak_at := v_anc_at; END IF;
  END IF;
  v_anc_live := v_anc_at IS NOT NULL AND p_end - v_anc_at < make_interval(hours => anc_hold::int);
  v_anc_h := CASE WHEN v_anc_live THEN extract(epoch from p_end - v_anc_at) / 3600 END;

  SELECT max(recorded_at),
         count(DISTINCT date_trunc('minute', recorded_at)) FILTER (WHERE recorded_at > p_end - interval '30 minutes')
    INTO v_last, v_cov
    FROM public.realtime_health
   WHERE user_id = p_user AND recorded_at <= p_end AND recorded_at > p_end - interval '3 hours'
     AND heart_rate BETWEEN 30 AND 220;
  v_age := round((extract(epoch from p_end - v_last) / 60)::numeric, 1);
  v_cov := least(1, coalesce(v_cov, 0) / 30.0);

  -- a peak no sober evening reached. vr_open_at can set a lower bar in VR, but holds at the same 60 until sober VR
  -- evenings are measured (v238). Nothing here writes alcohol_flags; drink_nights.opened_at makes the night count (v237).
  v_src := CASE WHEN v_flag THEN 'tap'
                WHEN v_closed OR NOT auto_open THEN NULL
                WHEN v_latched IS NOT NULL THEN v_latched
                WHEN v_peak >= auto_at THEN 'heart_rate'
                WHEN v_vr AND v_A >= vr_at AND NOT v_slept THEN 'vr' END;
  v_open := v_src IS NOT NULL;
  v_asleep := v_asleep AND v_last_bkt > p_end - interval '15 minutes';
  -- gated = the phone stays silent: not tapped, asleep, or awake again after tonight's sleep (no wake-up ping).
  -- An automatic detection never pushes; only the app card and the avatar show it.
  v_gated := NOT v_flag OR v_asleep OR v_slept;
  v_reason := CASE WHEN v_last IS NULL OR v_age > stale THEN 'no_live_signal'
                   WHEN v_asleep THEN 'asleep'
                   WHEN v_slept THEN 'after_sleep'
                   WHEN v_flag THEN 'drinking_tonight'
                   WHEN v_open THEN 'auto_opened'
                   ELSE 'not_flagged' END;
  -- v240: what the screens say is separate from what acts. Heart rate cannot prove sober, so no branch here says it.
  -- A tapped night keeps the ladder word: the notifier's training label reads it there and nowhere else.
  v_status := CASE WHEN v_open THEN 'drinking'
                   WHEN v_closed OR v_asleep OR v_slept THEN 'none'
                   WHEN v_A >= suspect_at THEN 'likely'
                   WHEN v_A >= show_at THEN 'unsure'
                   ELSE 'none' END;
  v_word := CASE v_status WHEN 'drinking' THEN CASE WHEN v_stage = 0 AND NOT v_flag THEN 'no rise yet' ELSE v_labels[v_stage + 1] END
                          WHEN 'likely' THEN 'probably drinking'
                          WHEN 'unsure' THEN 'can''t tell yet'
                          ELSE 'no drinking seen' END;
  -- a fresh breath reading that itself read sober can say sober; heart rate never can, and neither can an older reading worn down by elimination (v244)
  IF v_anc_live AND v_anc_h < 1.5 AND v_anc_pm < 0.05 AND v_A * ppp < 0.05 THEN
    v_word := 'sober';
    IF NOT v_open THEN v_status := 'none'; END IF;
  END IF;
  v_conf := round((v_cov * CASE WHEN v_anc_live THEN greatest(0.6, 0.95 - 0.1 * v_anc_h) WHEN v_flag THEN 0.75 WHEN v_open THEN 0.6 WHEN v_status = 'likely' THEN 0.5
                                WHEN v_status = 'unsure' THEN 0.3 ELSE 0.45 END)::numeric, 2);

  -- ACE Q tolerance 0.05 at the reading, wider with every hour since and with any rise heart rate added on top
  v_half := CASE WHEN v_anc_live THEN least(25 * ppp, 0.05 + 0.05 * v_anc_h
              + 0.5 * greatest(0, v_A - greatest(0, v_anc_pts - k * v_anc_h)) * ppp) END;
  IF v_anc_live THEN
    v_note := CASE WHEN v_anc_kind = 'ceiling' THEN 'Capped by your breath reading at ' ELSE 'Anchored to your breath reading at ' END
              || to_char(v_anc_at AT TIME ZONE 'Europe/Berlin', 'HH24:MI')
              || CASE WHEN v_anc_kind = 'ceiling' THEN ' (soon after a sip, a second blow confirms it)' ELSE '' END
              || ', then moved by your heart rate. Not a blood alcohol test. Never use it to decide whether you can drive.';
  END IF;

  IF v_reason = 'no_live_signal' THEN
    -- a backlog that has not landed yet is never scored as now
    v_out := jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v244', 'ts', p_end,
      'gated', v_gated, 'alcohol_mode', v_flag, 'stage', NULL, 'label', 'unknown', 'status', 'unknown', 'confidence', 0,
      'detected', v_open, 'source', v_src, 'vr', v_vr,
      'reason', v_reason, 'data_age_min', v_age, 'as_of', v_last,
      'last_intensity', round(v_A), 'peak_tonight', round(v_peak), 'note', v_note);
  ELSE
    v_out := jsonb_build_object('experimental', true, 'detector', 'drunk', 'model', 'hr_floor_v244', 'ts', p_end,
      'gated', v_gated, 'alcohol_mode', v_flag, 'reason', v_reason,
      'detected', v_open, 'source', v_src, 'vr', v_vr,
      'promille', round(v_A * ppp, 2), 'promille_basis', CASE WHEN v_anc_live THEN 'breath_anchor' ELSE v_basis END,
      'promille_range', CASE WHEN v_anc_live THEN jsonb_build_array(round(greatest(0, v_A * ppp - v_half), 2), round(v_A * ppp + v_half, 2))
                             ELSE jsonb_build_array(round(greatest(0, v_A - 25) * ppp, 2), round(least(100, v_A + 25) * ppp, 2)) END,
      'breath', CASE WHEN v_anc_live THEN jsonb_build_object('at', v_anc_at, 'promille', v_anc_pm, 'minutes_ago', round(v_anc_h * 60), 'kind', v_anc_kind) END,
      'hr_intensity', round(v_Ahr), 'night_scale', round(v_sn, 2), 'night_readings', jsonb_build_object('counted', v_used, 'capped', v_capped, 'not_yet', v_waiting, 'mouth', v_mouth), 'hr_promille', round(v_Ahr * ppp, 2),
      'stage', v_stage, 'label', v_word, 'status', v_status, 'intensity', least(100, round(v_A)),
      'raw_stage', v_raw, 'raw_label', v_labels[coalesce(v_raw, 0) + 1],
      'range', jsonb_build_array(least(100, greatest(0, round(v_A) - 25)), least(100, round(v_A) + 25)),
      'trend', CASE WHEN v_A30 IS NULL THEN NULL WHEN v_A - v_A30 > 5 THEN 'rising'
                    WHEN v_A30 - v_A > 5 THEN 'falling' ELSE 'steady' END,
      'peak_tonight', round(v_peak), 'peak_at', v_peak_at, 'first_buzzed_at', v_first20,
      'clear_by_if_you_stop', CASE WHEN v_A > 5 THEN p_end + make_interval(secs => ((v_A - 5) / k * 3600)::double precision) END,
      'suspected', v_A >= suspect_at,
      'asleep', v_asleep, 'slept_tonight', v_slept,
      'confidence', v_conf,
      'hr', round(v_last_med, 1), 'floor_hr', round(v_last_floor, 1),
      'baseline_hr', round(v_last_base, 1), 'hr_rise', round(v_last_el, 1), 'elevation_bpm', round(v_last_el, 1),
      'quality', jsonb_build_object('score', v_cov, 'coverage_frac', v_cov),
      'data_age_min', v_age, 'as_of', v_last,
      'note', v_note);
  END IF;

  IF p_persist THEN
    INSERT INTO public.biostate_state(user_id, detector, updated_at, committed_stage, committed_value, committed_at,
                                      raw_stage, raw_since, confidence, experimental, payload)
    VALUES (p_user, 'drunk', now(), (v_out->>'stage')::int, round(v_A, 1), p_end,
            (v_out->>'raw_stage')::int, v_first20, v_conf, true, v_out)
    ON CONFLICT (user_id, detector) DO UPDATE SET updated_at = now(), committed_stage = EXCLUDED.committed_stage,
      committed_value = EXCLUDED.committed_value, committed_at = EXCLUDED.committed_at, raw_stage = EXCLUDED.raw_stage,
      raw_since = EXCLUDED.raw_since, confidence = EXCLUDED.confidence, payload = EXCLUDED.payload;
  END IF;
  RETURN v_out;
END $function$
;
CREATE OR REPLACE FUNCTION public.fit_drunk_scale(p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid, p_apply boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_n int; v_nights int; v_s numeric; v_mae numeric; v_beta numeric; v_k numeric; v_out jsonb;
BEGIN
  DROP TABLE IF EXISTS pg_temp._br;
  CREATE TEMP TABLE _br ON COMMIT DROP AS
    SELECT b.night, b.ts, b.promille::numeric p, (SELECT coalesce(x->>'hr_intensity', x->>'intensity')::numeric FROM (SELECT public.drunk_now(p_user, b.ts, false) x) y) a  -- v241: heart rate only, never the anchored value
      FROM public.breath_reading_kinds(p_user, now() - interval '60 days', now()) b
      JOIN public.drink_nights n ON n.user_id = p_user AND n.night = b.night
     WHERE b.promille > 0
       AND b.kind = 'anchor'                                  -- v244: clean or confirmed by a second blow; never mouth alcohol or an unconfirmed early blow
       AND n.peak_at IS NOT NULL AND b.ts >= n.peak_at;       -- v238: falling limb only
  SELECT count(*) FILTER (WHERE a > 0), count(DISTINCT night) FILTER (WHERE a > 0) INTO v_n, v_nights FROM _br;
  IF v_n < 4 THEN RETURN jsonb_build_object('fitted', false, 'reason', 'too_few_readings', 'readings', v_n); END IF;
  SELECT sum(p * a) / nullif(sum(a * a), 0) INTO v_s FROM _br WHERE a > 0;
  v_s := greatest(0.004, least(0.03, v_s));
  SELECT avg(abs(p - a * v_s)) INTO v_mae FROM _br WHERE a > 0;
  -- falling limb per night: everything after his highest reading, at least 3 readings
  SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY -slope) INTO v_beta FROM (
    SELECT regr_slope(b.p, extract(epoch from b.ts) / 3600) slope
      FROM _br b JOIN (SELECT DISTINCT ON (night) night, ts FROM _br ORDER BY night, p DESC, ts DESC) m
        ON m.night = b.night AND b.ts >= m.ts
     GROUP BY b.night HAVING count(*) >= 3) x WHERE slope < 0;
  v_beta := greatest(0.08, least(0.30, coalesce(v_beta, 0.15)));
  v_k := greatest(6, least(24, v_beta / v_s));
  v_out := jsonb_build_object('fitted', true, 'readings', v_n, 'nights', v_nights, 'promille_per_point', round(v_s, 5),
    'beta_per_h', round(v_beta, 3), 'elim_per_h', round(v_k, 1), 'mae_promille', round(v_mae, 3), 'fitted_at', now());
  -- one night is one set of conditions and each reading carries 8-12% error: it reports, two nights apply
  -- v244: every fit is logged with the values it replaced, so one bad night can be rolled back without losing the rest
  INSERT INTO public.drunk_fit_log(user_id, applied, result, previous)
  SELECT p_user, p_apply AND v_nights >= 2, v_out, cfg->'drunk'->'hr_floor' FROM public.biostate_config WHERE user_id = p_user;
  IF p_apply AND v_nights >= 2 THEN
    UPDATE public.biostate_config
       SET cfg = jsonb_set(cfg, '{drunk,hr_floor}', (cfg->'drunk'->'hr_floor')
             || jsonb_build_object('promille_per_point', round(v_s, 5), 'elim_per_h', round(v_k, 1), 'calibration', v_out))
     WHERE user_id = p_user;
  END IF;
  RETURN v_out;
END $function$
;
CREATE OR REPLACE FUNCTION public.log_breath_reading(p_promille numeric, p_ts timestamp with time zone DEFAULT now(), p_device text DEFAULT 'ACE Q'::text, p_wait_min integer DEFAULT NULL::integer, p_note text DEFAULT NULL::text, p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_user uuid := coalesce(auth.uid(), p_user); v_night date := public.night_of(p_ts); d jsonb; d2 jsonb; v_id bigint; v_kind text; v_rejudged jsonb; v_counted text;
BEGIN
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
END $function$
;
CREATE OR REPLACE FUNCTION public.breath_accuracy(p_user uuid DEFAULT '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid, p_from timestamptz DEFAULT now() - interval '60 days')
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_rows jsonb; v_sum jsonb;
BEGIN
  -- v244: for every blow, what the meter said one second before it (current model, earlier blows only) and what heart rate alone said.
  -- The gap between the two errors on clean blows is what the readings have taught the meter.
  DROP TABLE IF EXISTS pg_temp._ba;
  CREATE TEMP TABLE _ba ON COMMIT DROP AS
    SELECT k.id, k.ts, k.night, k.promille, k.wait_min, k.kind,
           (z.d->>'promille')::numeric AS before, (z.d->>'hr_promille')::numeric AS heart, (z.d->>'promille_basis') AS basis
      FROM public.breath_reading_kinds(p_user, p_from, now()) k
      CROSS JOIN LATERAL (SELECT public.drunk_now(p_user, k.ts - interval '1 second', false) AS d) z;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'at', ts, 'night', night, 'blown', promille, 'wait_min', wait_min, 'kind', kind,
           'meter_before', before, 'heart_only', heart, 'had_earlier_blow', basis = 'breath_anchor',
           'meter_error', round(promille - before, 2), 'heart_error', round(promille - heart, 2)) ORDER BY ts), '[]'::jsonb)
    INTO v_rows FROM _ba;
  SELECT jsonb_build_object('clean_blows', count(*), 'with_earlier_blow', count(*) FILTER (WHERE basis = 'breath_anchor'),
           'heart_only_mae', round(avg(abs(promille - heart)), 3),
           'meter_mae', round(avg(abs(promille - before)), 3),
           'heart_only_mae_after_first', round(avg(abs(promille - heart)) FILTER (WHERE basis = 'breath_anchor'), 3),
           'meter_mae_after_first', round(avg(abs(promille - before)) FILTER (WHERE basis = 'breath_anchor'), 3))
    INTO v_sum FROM _ba WHERE kind = 'anchor';
  RETURN jsonb_build_object('summary', v_sum, 'blows', v_rows, 'note', 'mae in per mille; clean blows only; replayed with the current model');
END $function$;
UPDATE public.biostate_config SET cfg = jsonb_set(cfg, '{drunk,hr_floor,breath_min_wait}', '10'::jsonb) WHERE user_id = '372210e5-1dda-41b3-b759-5ff72293b8ff'::uuid;
REVOKE ALL ON FUNCTION public.breath_reading_kinds(uuid,timestamptz,timestamptz,int) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.breath_accuracy(uuid,timestamptz) FROM PUBLIC, anon, authenticated;
COMMIT;
