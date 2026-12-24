-- Takes v262 out again: her functions, tables and roles go, and the functions it closed open again. Her link, codes and hearts go with it.
begin;
set local lock_timeout = '2s';

create or replace function public.partner_pings_due() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; r timestamptz; loc timestamp := now() at time zone 'Europe/Berlin'; nd date;
begin
  for l in select * from partner_app.link where revoked_at is null and paused_at is null loop
    nd := (loc + interval '5 hours')::date;
    if l.ping_asleep and not (l.hidden && array['sleep', 'times']) and (extract(hour from loc) >= 21 or extract(hour from loc) < 7) and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'asleep' and night = nd) and partner_app.fell_asleep(l.owner) then
      insert into partner_app.pings (partner, kind, night) values (l.partner, 'asleep', nd) on conflict do nothing;
    end if;
    if l.ping_rough and not ('sleep' = any(l.hidden)) then
      for h in select m.metric_date, m.sleep_end, m.deep_sleep_min + m.light_sleep_min + m.rem_sleep_min mins from public.health_metrics m where m.user_id = l.owner and m.metric_date >= loc::date - 1 and m.night_data = 'complete' and m.sleep_end is not null
          and coalesce(m.excluded, false) = false and not exists (select 1 from partner_app.pings p where p.partner = l.partner and p.kind = 'rough' and p.night = m.metric_date) loop
        r := greatest(partner_app.rough_due(h.sleep_end, l.rough_at, l.tz), h.sleep_end + interval '30 minutes');
        if h.mins < l.rough_under_min and now() between r and r + interval '2 hours' and not (partner_app.sleep_now(l.owner)).asleep then
          insert into partner_app.pings (partner, kind, night) values (l.partner, 'rough', h.metric_date) on conflict do nothing;
        end if;
      end loop;
    end if;
  end loop;
  update partner_app.pings set done_at = now(), outcome = 'expired' where done_at is null and created_at < now() - case kind when 'back' then interval '10 minutes' when 'asleep' then interval '30 minutes' else interval '2 hours' end;
  delete from partner_app.pings where created_at < now() - interval '30 days';
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'token', d.push_token, 'env', d.push_env) order by p.created_at) from partner_app.pings p join partner_app.link k on k.partner = p.partner and k.revoked_at is null and k.paused_at is null
    left join partner_app.devices d on d.partner = p.partner where p.done_at is null), '[]');
end $$;

delete from partner_app.devices;
alter table partner_app.devices drop column bind;

create or replace function public.partner_call(p_key text, p_what text, p_args jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare v partner_app.devices; who uuid; k text; r text;
begin
  if p_what = 'sign_in' then
    update partner_app.codes c set used_at = now() from partner_app.link l
     where c.hash = partner_app.hash(upper(regexp_replace(left(coalesce(p_args->>'code', ''), 40), '[^A-Za-z0-9]', '', 'g'))) and c.used_at is null and c.expires_at > now()
       and l.partner = c.partner and l.revoked_at is null returning c.partner into who;
    if who is null then return '{"error": "code"}'; end if;
    k := encode(extensions.gen_random_bytes(32), 'hex');
    delete from partner_app.devices where partner = who;
    insert into partner_app.devices (partner, key_hash) values (who, partner_app.hash(k));
    return jsonb_build_object('key', k);
  end if;
  select * into v from partner_app.devices where key_hash = partner_app.hash(p_key);
  if not found then return '{"error": "signed_out"}'; end if;
  if not exists (select 1 from partner_app.link where partner = v.partner and revoked_at is null) then return '{"error": "stopped"}'; end if;
  if v.seen_at < now() - interval '5 minutes' then update partner_app.devices set seen_at = now() where id = v.id; end if;
  perform set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', json_build_object('sub', v.partner, 'role', 'partner')::text, true);
  case p_what
    when 'now' then return public.partner_now();
    when 'day' then return public.partner_day();
    when 'settings' then return public.partner_settings(coalesce(p_args, '{}'));
    when 'touch' then
      if coalesce(p_args->>'kind', '') not in ('long', 'double', 'beat') then return '{"error": "bad"}'; end if;
      r := public.partner_touch(p_args->>'kind'); return public.partner_now() || jsonb_build_object('answer', r);
    when 'device' then
      if coalesce(p_args->>'token', '') !~ '^[0-9a-f]{32,200}$' or coalesce(p_args->>'env', '') not in ('sandbox', 'production') then return '{"error": "bad"}'; end if;
      update partner_app.devices set push_token = p_args->>'token', push_env = p_args->>'env' where id = v.id; return '{"ok": true}';
    when 'sign_out' then delete from partner_app.devices where id = v.id; return '{"ok": true}';
    else return '{"error": "bad"}';
  end case;
end $$;

create or replace function partner_app.new_code(p_owner uuid, p_days int default 14) returns text language plpgsql set search_path = '' as $$
declare a text := 'ABCDEFGHJKMNPQRSTVWXYZ23456789'; c text := ''; b int; who uuid;
begin
  select partner into who from partner_app.link where owner = p_owner order by created_at desc limit 1 for update;
  if who is null then raise exception 'no link'; end if;
  while length(c) < 10 loop b := get_byte(extensions.gen_random_bytes(1), 0); if b < 240 then c := c || substr(a, b % 30 + 1, 1); end if; end loop;
  update partner_app.link set revoked_at = null where partner = who and revoked_at is not null;
  delete from partner_app.codes where partner = who and used_at is null;
  insert into partner_app.codes (hash, partner, expires_at) values (partner_app.hash(c), who, now() + make_interval(days => p_days));
  return c;
end $$;

create or replace function partner_app.cut(j jsonb, h text[]) returns jsonb language plpgsql immutable set search_path = '' as $$
declare k text;
begin
  if j is null or coalesce(array_length(h, 1), 0) = 0 then return j; end if;
  j := j || jsonb_build_object('hidden', to_jsonb(h));
  if 'sleep' = any(h) then h := h || array['score', 'stages', 'times']; j := j || '{"night": null, "live": null}'; j := j #- '{recovery,usual,sleep_min}'; end if;
  if 'pulse' = any(h) then j := (j - 'pulse_day') #- '{night,pulse}' #- '{live,pulse}'; end if;
  if 'score' = any(h) then j := j #- '{night,score}'; end if;
  if 'stages' = any(h) then foreach k in array array['deep', 'light', 'dreaming', 'awake', 'parts'] loop j := j #- array['night', k] #- array['live', k]; end loop; end if;
  if 'times' = any(h) then
    j := (j - 'asleep_since' - 'tonight') #- '{night,from}' #- '{night,to}' #- '{night,pulse}' #- '{live,from}' #- '{live,pulse}';
  end if;
  if 'recovery' = any(h) then j := j #- '{recovery,score}'; end if;
  foreach k in array array['hrv', 'rest', 'breath'] loop if k = any(h) then j := j #- array['recovery', k] #- array['recovery', 'usual', k]; end if; end loop;
  if 'energy' = any(h) then j := j - 'energy' - 'energy_day'; end if;
  if 'strain' = any(h) then j := j - 'strain'; end if;
  if jsonb_typeof(j->'week') = 'array' then
    j := jsonb_set(j, '{week}', (select jsonb_agg(w - case when 'sleep' = any(h) then array['asleep_min'] else '{}'::text[] end - case when 'times' = any(h) then array['from', 'to'] else '{}'::text[] end - case when 'strain' = any(h) then array['strain'] else '{}'::text[] end order by n)
      from jsonb_array_elements(j->'week') with ordinality x(w, n)));
  end if;
  return j;
end $$;

create or replace function public.partner_day() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; o uuid; hr int := extract(hour from now() at time zone 'Europe/Berlin'); d date := (now() at time zone 'Europe/Berlin')::date; j jsonb; n public.health_metrics; w public.smart_wake_sessions;
  parts jsonb; live jsonb; sleeping boolean; plan jsonb; day0 timestamptz; usual jsonb; hs boolean;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if l.paused_at is not null then return jsonb_build_object('state', 'paused', 'since', l.paused_at); end if;
  o := l.owner;
  select c.day into j from partner_app.day_cache c where c.owner = o and c.made_at > now() - interval '3 minutes';
  if found then return partner_app.cut(j, l.hidden); end if;
  select s.asleep into sleeping from partner_app.sleep_now(o) s;
  select exists (select 1 from public.health_metrics h where h.user_id = o and h.metric_date = d and h.sleep_end is not null) into hs;
  if hr < 12 and not sleeping and not hs then d := d - 1; end if;
  select * into n from public.health_metrics h where h.user_id = o and h.metric_date = d and h.sleep_start is not null and h.sleep_end is not null and h.night_data = 'complete';
  if n.metric_date is not null then
    select jsonb_agg(jsonb_build_array(x->>'stage', (x->>'mins')::int) order by x->>'start_at') into parts
      from public.sleep_stage_segments_cache c, jsonb_array_elements(c.segments) x where c.user_id = o and c.metric_date = d;
  end if;
  select * into w from public.smart_wake_sessions s where s.user_id = o and s.status in ('armed', 'asleep', 'ready') and s.armed_at > now() - interval '20 hours' order by s.armed_at desc limit 1;
  if sleeping then
    if hr >= 19 or hr < 12 then begin live := partner_app.night_so_far(o); exception when others then live := null; end; end if;
    live := coalesce(live, jsonb_build_object('from', case when w.sleep_onset_at > now() - interval '14 hours' then w.sleep_onset_at end, 'settled', false));
    if live->>'from' is not null then live := live || jsonb_build_object('pulse', partner_app.pulse_line(o, (live->>'from')::timestamptz, now(), 5)); end if;
  else
    begin plan := public.plan_tonight_auto(o); exception when others then plan := null; end;
  end if;
  day0 := coalesce(n.sleep_end, (select max(h.sleep_end) from public.health_metrics h where h.user_id = o and h.metric_date = d), (d::timestamp + interval '6 hours') at time zone 'Europe/Berlin');
  select jsonb_build_object('hrv', percentile_cont(array[.2, .8]) within group (order by h.hrv_avg), 'rest', percentile_cont(array[.2, .8]) within group (order by h.resting_hr),
      'breath', percentile_cont(array[.2, .8]) within group (order by h.respiratory_rate), 'sleep_min', percentile_cont(array[.2, .8]) within group (order by h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min)) into usual
    from (select * from public.health_metrics x where x.user_id = o and x.metric_date < d and x.night_data = 'complete' and coalesce(x.excluded, false) = false order by x.metric_date desc limit 60) h having count(*) >= 14;
  j := jsonb_build_object('state', 'on', 'his_tz', 'Europe/Berlin', 'made_at', now(), 'day', d, 'asleep', sleeping,
    'night', case when n.metric_date is null then null else jsonb_build_object('from', n.sleep_start, 'to', n.sleep_end, 'asleep_min', n.deep_sleep_min + n.light_sleep_min + n.rem_sleep_min, 'deep', n.deep_sleep_min, 'light', n.light_sleep_min, 'dreaming', n.rem_sleep_min,
      'awake', n.awake_min, 'parts', parts, 'score', round(n.sleep_score), 'need_min', (select round(s.target_h * 60)::int from public.compute_sleep_need(o, d) s), 'pulse', partner_app.pulse_line(o, n.sleep_start, n.sleep_end, 5)) end,
    'live', live, 'asleep_since', live->'from',
    'recovery', case when n.recovery_score is null then null else jsonb_build_object('score', round(n.recovery_score), 'hrv', round(n.hrv_avg), 'rest', n.resting_hr, 'breath', n.respiratory_rate, 'usual', usual) end,
    'pulse_day', case when not sleeping then partner_app.pulse_line(o, day0, now(), 8) end,
    'tonight', jsonb_build_object('bed_by', plan->'target_bedtime', 'sleep_min', round((plan->>'target_sleep_h')::numeric * 60)::int, 'alarm', case when w.id is not null then 'armed' when hr between 12 and 19 then 'later' else 'off' end, 'alarm_at', w.target_wake_at),
    'energy', public.body_battery_now(o),
    'energy_day', (select jsonb_agg(jsonb_build_array(extract(epoch from b.at)::bigint, b.value) order by b.at) from (select e.at, e.value, row_number() over (order by e.at desc) k from
        (select * from public.body_battery_series(o, d) union all select * from public.body_battery_series(o, d + 1) where d < (now() at time zone 'Europe/Berlin')::date) e where sleeping or e.at >= day0) b where b.k % 4 = 1),
    'strain', (select jsonb_build_object('score', h.strain_score, 'physical', h.strain_physical, 'stress', h.strain_stress, 'autonomic', h.strain_autonomic) from public.health_metrics h where h.user_id = o and h.metric_date = d and h.strain_score is not null),
    'week', (select jsonb_agg(jsonb_build_object('day', g::date, 'asleep_min', case when h.night_data = 'complete' then h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min end, 'from', case when h.night_data = 'complete' then h.sleep_start end, 'to', case when h.night_data = 'complete' then h.sleep_end end, 'strain', h.strain_score) order by g)
             from generate_series(d - 6, d, interval '1 day') g left join public.health_metrics h on h.user_id = o and h.metric_date = g::date));
  insert into partner_app.day_cache values (o, now(), j) on conflict (owner) do update set made_at = excluded.made_at, day = excluded.day;
  return partner_app.cut(j, l.hidden);
end $$;

create or replace function public.partner_pings_due() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; r timestamptz; loc timestamp := now() at time zone 'Europe/Berlin'; nd date;
begin
  for l in select * from partner_app.link where revoked_at is null and paused_at is null loop
    nd := (loc + interval '5 hours')::date;
    if l.ping_asleep and (extract(hour from loc) >= 21 or extract(hour from loc) < 7) and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'asleep' and night = nd) and partner_app.fell_asleep(l.owner) then
      insert into partner_app.pings (partner, kind, night) values (l.partner, 'asleep', nd) on conflict do nothing;
    end if;
    if l.ping_rough and not ('sleep' = any(l.hidden)) then
      for h in select m.metric_date, m.sleep_end, m.deep_sleep_min + m.light_sleep_min + m.rem_sleep_min mins from public.health_metrics m where m.user_id = l.owner and m.metric_date >= loc::date - 1 and m.night_data = 'complete' and m.sleep_end is not null
          and coalesce(m.excluded, false) = false and not exists (select 1 from partner_app.pings p where p.partner = l.partner and p.kind = 'rough' and p.night = m.metric_date) loop
        r := greatest(partner_app.rough_due(h.sleep_end, l.rough_at, l.tz), h.sleep_end + interval '30 minutes');
        if h.mins < l.rough_under_min and now() between r and r + interval '2 hours' and not (partner_app.sleep_now(l.owner)).asleep then
          insert into partner_app.pings (partner, kind, night) values (l.partner, 'rough', h.metric_date) on conflict do nothing;
        end if;
      end loop;
    end if;
  end loop;
  update partner_app.pings set done_at = now(), outcome = 'expired' where done_at is null and created_at < now() - case kind when 'back' then interval '10 minutes' when 'asleep' then interval '30 minutes' else interval '2 hours' end;
  delete from partner_app.pings where created_at < now() - interval '30 days';
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'token', d.push_token, 'env', d.push_env) order by p.created_at) from partner_app.pings p join partner_app.link k on k.partner = p.partner and k.revoked_at is null and k.paused_at is null
    left join partner_app.devices d on d.partner = p.partner where p.done_at is null), '[]');
end $$;

create or replace function public.partner_settings(p jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if p ? 'tz' and not exists (select 1 from pg_catalog.pg_timezone_names where name = p->>'tz') then raise exception 'unknown time zone' using errcode = '22023'; end if;
  update partner_app.link set
    ping_asleep = coalesce((p->>'asleep')::boolean, ping_asleep), ping_rough = coalesce((p->>'rough')::boolean, ping_rough), ping_back = coalesce((p->>'back')::boolean, ping_back),
    rough_under_min = coalesce((p->>'rough_under_min')::int, rough_under_min), rough_at = case when p ? 'rough_at' then (p->>'rough_at')::time else rough_at end, tz = coalesce(p->>'tz', tz)
  where partner = l.partner returning * into l;
  return (with t as (select h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min m from public.health_metrics h where h.user_id = l.owner and h.night_data = 'complete' and coalesce(h.excluded, false) = false order by h.metric_date desc limit 90)
    select jsonb_build_object('asleep', l.ping_asleep, 'rough', l.ping_rough, 'back', l.ping_back, 'rough_under_min', l.rough_under_min, 'rough_at', to_char(l.rough_at, 'HH24:MI'), 'tz', l.tz,
    'often', case when not ('sleep' = any(l.hidden)) then (select jsonb_object_agg(v::text, round(30.0 * (select count(*) from t where t.m < v) / (select count(*) from t), 1)) from unnest(array[360, 390, 420]) v where (select count(*) from t) >= 20) end));
end $$;

create or replace function public.partner_now() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; t partner_app.touches; bpm int; state text; seen timestamptz; beats jsonb;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if l.paused_at is not null then state := 'paused';
  else
    select r.recorded_at, r.heart_rate into h from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1;
    state := case when h.recorded_at is null or h.recorded_at < now() - interval '3 minutes' or coalesce(h.heart_rate, 0) = 0 then 'no_signal'
                  when (partner_app.sleep_now(l.owner)).asleep then 'asleep' else 'awake' end;
    if state = 'no_signal' then
      select max(r.recorded_at) into seen from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '3 days' and r.heart_rate between 30 and 220;
    elsif h.recorded_at > now() - interval '10 seconds' and h.heart_rate between 30 and 220
       and exists (select 1 from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '30 seconds' and r.heart_rate <> h.heart_rate)
    then bpm := h.heart_rate;
      select jsonb_agg(jsonb_build_array(round(extract(epoch from r.recorded_at)::numeric, 1), r.heart_rate) order by r.recorded_at) into beats
        from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '9 seconds' and r.heart_rate between 30 and 220 and r.source is distinct from 'whoop_ble_backfill';
    end if;
  end if;
  return jsonb_build_object('at', round(extract(epoch from now())::numeric, 1), 'state', state, 'pulse', bpm, 'beats', beats, 'seen_at', seen, 'heart', case when t.id is null then null else jsonb_build_object('kind', t.kind, 'sent_at', t.sent_at,
    'state', case when t.answered_at is not null then 'tapped_back' when t.delivered_at is not null then 'delivered' when t.sent_at < now() - interval '12 hours' then 'missed' else 'waiting' end, 'delivered_at', t.delivered_at, 'tapped_back_at', t.answered_at) end);
end $$;

create or replace function public.partner_day() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; o uuid; hr int := extract(hour from now() at time zone 'Europe/Berlin'); d date := (now() at time zone 'Europe/Berlin')::date; j jsonb; n public.health_metrics; w public.smart_wake_sessions;
  parts jsonb; live jsonb; sleeping boolean; plan jsonb; day0 timestamptz; usual jsonb; hs boolean;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if l.paused_at is not null then return jsonb_build_object('state', 'paused', 'since', l.paused_at); end if;
  o := l.owner;
  select c.day into j from partner_app.day_cache c where c.owner = o and c.made_at > now() - interval '3 minutes';
  if found then return j; end if;
  select s.asleep into sleeping from partner_app.sleep_now(o) s;
  select exists (select 1 from public.health_metrics h where h.user_id = o and h.metric_date = d and h.sleep_end is not null) into hs;
  if hr < 12 and not sleeping and not hs then d := d - 1; end if;
  select * into n from public.health_metrics h where h.user_id = o and h.metric_date = d and h.sleep_start is not null and h.sleep_end is not null and h.night_data = 'complete';
  if n.metric_date is not null then
    select jsonb_agg(jsonb_build_array(x->>'stage', (x->>'mins')::int) order by x->>'start_at') into parts
      from public.sleep_stage_segments_cache c, jsonb_array_elements(c.segments) x where c.user_id = o and c.metric_date = d;
  end if;
  select * into w from public.smart_wake_sessions s where s.user_id = o and s.status in ('armed', 'asleep', 'ready') and s.armed_at > now() - interval '20 hours' order by s.armed_at desc limit 1;
  if sleeping then
    if hr >= 19 or hr < 12 then begin live := partner_app.night_so_far(o); exception when others then live := null; end; end if;
    live := coalesce(live, jsonb_build_object('from', case when w.sleep_onset_at > now() - interval '14 hours' then w.sleep_onset_at end, 'settled', false));
    if live->>'from' is not null then live := live || jsonb_build_object('pulse', partner_app.pulse_line(o, (live->>'from')::timestamptz, now(), 5)); end if;
  else
    begin plan := public.plan_tonight_auto(o); exception when others then plan := null; end;
  end if;
  day0 := coalesce(n.sleep_end, (select max(h.sleep_end) from public.health_metrics h where h.user_id = o and h.metric_date = d), (d::timestamp + interval '6 hours') at time zone 'Europe/Berlin');
  select jsonb_build_object('hrv', percentile_cont(array[.2, .8]) within group (order by h.hrv_avg), 'rest', percentile_cont(array[.2, .8]) within group (order by h.resting_hr),
      'breath', percentile_cont(array[.2, .8]) within group (order by h.respiratory_rate), 'sleep_min', percentile_cont(array[.2, .8]) within group (order by h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min)) into usual
    from (select * from public.health_metrics x where x.user_id = o and x.metric_date < d and x.night_data = 'complete' and coalesce(x.excluded, false) = false order by x.metric_date desc limit 60) h having count(*) >= 14;
  j := jsonb_build_object('state', 'on', 'his_tz', 'Europe/Berlin', 'made_at', now(), 'day', d, 'asleep', sleeping,
    'night', case when n.metric_date is null then null else jsonb_build_object('from', n.sleep_start, 'to', n.sleep_end, 'asleep_min', n.deep_sleep_min + n.light_sleep_min + n.rem_sleep_min, 'deep', n.deep_sleep_min, 'light', n.light_sleep_min, 'dreaming', n.rem_sleep_min,
      'awake', n.awake_min, 'parts', parts, 'score', round(n.sleep_score), 'need_min', (select round(s.target_h * 60)::int from public.compute_sleep_need(o, d) s), 'pulse', partner_app.pulse_line(o, n.sleep_start, n.sleep_end, 5)) end,
    'live', live, 'asleep_since', live->'from',
    'recovery', case when n.recovery_score is null then null else jsonb_build_object('score', round(n.recovery_score), 'hrv', round(n.hrv_avg), 'rest', n.resting_hr, 'breath', n.respiratory_rate, 'usual', usual) end,
    'pulse_day', case when not sleeping then partner_app.pulse_line(o, day0, now(), 8) end,
    'tonight', jsonb_build_object('bed_by', plan->'target_bedtime', 'sleep_min', round((plan->>'target_sleep_h')::numeric * 60)::int, 'alarm', case when w.id is not null then 'armed' when hr between 12 and 19 then 'later' else 'off' end, 'alarm_at', w.target_wake_at),
    'energy', public.body_battery_now(o),
    'energy_day', (select jsonb_agg(jsonb_build_array(extract(epoch from b.at)::bigint, b.value) order by b.at) from (select e.at, e.value, row_number() over (order by e.at desc) k from
        (select * from public.body_battery_series(o, d) union all select * from public.body_battery_series(o, d + 1) where d < (now() at time zone 'Europe/Berlin')::date) e where sleeping or e.at >= day0) b where b.k % 4 = 1),
    'strain', (select jsonb_build_object('score', h.strain_score, 'physical', h.strain_physical, 'stress', h.strain_stress, 'autonomic', h.strain_autonomic) from public.health_metrics h where h.user_id = o and h.metric_date = d and h.strain_score is not null),
    'week', (select jsonb_agg(jsonb_build_object('day', g::date, 'asleep_min', case when h.night_data = 'complete' then h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min end, 'from', case when h.night_data = 'complete' then h.sleep_start end, 'to', case when h.night_data = 'complete' then h.sleep_end end, 'strain', h.strain_score) order by g)
             from generate_series(d - 6, d, interval '1 day') g left join public.health_metrics h on h.user_id = o and h.metric_date = g::date));
  insert into partner_app.day_cache values (o, now(), j) on conflict (owner) do update set made_at = excluded.made_at, day = excluded.day;
  return j;
end $$;

create or replace function public.partner_pings_due() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; r timestamptz; loc timestamp := now() at time zone 'Europe/Berlin'; nd date;
begin
  for l in select * from partner_app.link where revoked_at is null and paused_at is null loop
    nd := (loc + interval '5 hours')::date;
    if l.ping_asleep and (extract(hour from loc) >= 21 or extract(hour from loc) < 7) and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'asleep' and night = nd) and partner_app.fell_asleep(l.owner) then
      insert into partner_app.pings (partner, kind, night) values (l.partner, 'asleep', nd) on conflict do nothing;
    end if;
    if l.ping_rough then
      for h in select m.metric_date, m.sleep_end, m.deep_sleep_min + m.light_sleep_min + m.rem_sleep_min mins from public.health_metrics m where m.user_id = l.owner and m.metric_date >= loc::date - 1 and m.night_data = 'complete' and m.sleep_end is not null
          and coalesce(m.excluded, false) = false and not exists (select 1 from partner_app.pings p where p.partner = l.partner and p.kind = 'rough' and p.night = m.metric_date) loop
        r := greatest(partner_app.rough_due(h.sleep_end, l.rough_at, l.tz), h.sleep_end + interval '30 minutes');
        if h.mins < l.rough_under_min and now() between r and r + interval '2 hours' and not (partner_app.sleep_now(l.owner)).asleep then
          insert into partner_app.pings (partner, kind, night) values (l.partner, 'rough', h.metric_date) on conflict do nothing;
        end if;
      end loop;
    end if;
  end loop;
  update partner_app.pings set done_at = now(), outcome = 'expired' where done_at is null and created_at < now() - case kind when 'back' then interval '10 minutes' when 'asleep' then interval '30 minutes' else interval '2 hours' end;
  delete from partner_app.pings where created_at < now() - interval '30 days';
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'token', d.push_token, 'env', d.push_env) order by p.created_at) from partner_app.pings p join partner_app.link k on k.partner = p.partner and k.revoked_at is null and k.paused_at is null
    left join partner_app.devices d on d.partner = p.partner where p.done_at is null), '[]');
end $$;

create or replace function public.partner_settings(p jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if p ? 'tz' and not exists (select 1 from pg_catalog.pg_timezone_names where name = p->>'tz') then raise exception 'unknown time zone' using errcode = '22023'; end if;
  update partner_app.link set
    ping_asleep = coalesce((p->>'asleep')::boolean, ping_asleep), ping_rough = coalesce((p->>'rough')::boolean, ping_rough), ping_back = coalesce((p->>'back')::boolean, ping_back),
    rough_under_min = coalesce((p->>'rough_under_min')::int, rough_under_min), rough_at = case when p ? 'rough_at' then (p->>'rough_at')::time else rough_at end, tz = coalesce(p->>'tz', tz)
  where partner = l.partner returning * into l;
  return (with t as (select h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min m from public.health_metrics h where h.user_id = l.owner and h.night_data = 'complete' and coalesce(h.excluded, false) = false order by h.metric_date desc limit 90)
    select jsonb_build_object('asleep', l.ping_asleep, 'rough', l.ping_rough, 'back', l.ping_back, 'rough_under_min', l.rough_under_min, 'rough_at', to_char(l.rough_at, 'HH24:MI'), 'tz', l.tz,
    'often', (select jsonb_object_agg(v::text, round(30.0 * (select count(*) from t where t.m < v) / (select count(*) from t), 1)) from unnest(array[360, 390, 420]) v where (select count(*) from t) >= 20)));
end $$;
drop function partner_app.cut(jsonb, text[]);
alter table partner_app.link drop column hidden;

create or replace function public.partner_settings(p jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if p ? 'tz' and not exists (select 1 from pg_catalog.pg_timezone_names where name = p->>'tz') then raise exception 'unknown time zone' using errcode = '22023'; end if;
  update partner_app.link set
    ping_asleep = coalesce((p->>'asleep')::boolean, ping_asleep), ping_rough = coalesce((p->>'rough')::boolean, ping_rough), ping_back = coalesce((p->>'back')::boolean, ping_back),
    rough_under_min = coalesce((p->>'rough_under_min')::int, rough_under_min), rough_at = case when p ? 'rough_at' then (p->>'rough_at')::time else rough_at end, tz = coalesce(p->>'tz', tz)
  where partner = l.partner returning * into l;
  return jsonb_build_object('asleep', l.ping_asleep, 'rough', l.ping_rough, 'back', l.ping_back, 'rough_under_min', l.rough_under_min, 'rough_at', to_char(l.rough_at, 'HH24:MI'), 'tz', l.tz);
end $$;

drop function public.partner_call(text, text, jsonb), public.partner_pings_due(), public.partner_ping_done(uuid, text, text);
drop function partner_app.new_code(uuid, int), partner_app.fell_asleep(uuid, timestamptz), partner_app.night_so_far(uuid), partner_app.pulse_line(uuid, timestamptz, timestamptz, int), partner_app.hash(text);
drop table partner_app.codes, partner_app.devices;
drop index partner_app.pings_once_a_night;
alter table partner_app.pings drop column night;
create or replace function public.partner_touch(p_kind text) returns text language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; last partner_app.touches;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into last from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if last.sent_at > now() - interval '20 seconds'
     or (select count(*) from partner_app.touches where partner = l.partner and sent_at > now() - interval '1 hour') >= 30 then return 'too_soon'; end if;
  if last.id is not null and last.delivered_at is null then
    update partner_app.touches set kind = p_kind, sent_at = now() where id = last.id;
  else
    insert into partner_app.touches (partner, kind) values (l.partner, p_kind);
  end if;
  return 'waiting';
end $$;
create or replace function public.partner_next_touch() returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'kind', t.kind)
  from partner_app.link l
  cross join lateral (select * from partner_app.touches x where x.partner = l.partner order by x.sent_at desc limit 1) t
  cross join lateral (select r.recorded_at, r.heart_rate from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1) h
  where l.owner = auth.uid() and l.revoked_at is null and l.paused_at is null and l.buzz_allowed and t.delivered_at is null
    and h.recorded_at > now() - interval '1 minute' and h.heart_rate > 0 and (partner_app.sleep_now(l.owner)).surely_awake
$$;
create or replace function public.partner_now() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; t partner_app.touches; bpm int; state text;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if l.paused_at is not null then state := 'paused';
  else
    select r.recorded_at, r.heart_rate into h from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1;
    state := case when h.recorded_at is null or h.recorded_at < now() - interval '3 minutes' or coalesce(h.heart_rate, 0) = 0 then 'no_signal'
                  when (partner_app.sleep_now(l.owner)).asleep then 'asleep' else 'awake' end;
    if state <> 'no_signal' and h.recorded_at > now() - interval '10 seconds' and h.heart_rate between 30 and 220
       and exists (select 1 from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '30 seconds' and r.heart_rate <> h.heart_rate)
    then bpm := h.heart_rate; end if;
  end if;
  return jsonb_build_object('state', state, 'pulse', bpm, 'heart', case when t.id is null then null else jsonb_build_object('kind', t.kind, 'sent_at', t.sent_at,
    'state', case when t.answered_at is not null then 'tapped_back' when t.delivered_at is not null then 'delivered' else 'waiting' end, 'tapped_back_at', t.answered_at) end);
end $$;
create or replace function public.partner_stop() returns boolean language plpgsql security definer set search_path = '' as $$
declare who uuid;
begin
  update partner_app.link set revoked_at = now() where owner = auth.uid() and revoked_at is null returning partner into who;
  if who is null then return false; end if;
  delete from partner_app.touches where partner = who;
  delete from partner_app.pings where partner = who;
  delete from auth.sessions where user_id = who;
  return true;
end $$;
create or replace function public.partner_day() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; o uuid; d date := (now() at time zone 'Europe/Berlin')::date; j jsonb; n record; parts jsonb; z record;
begin
  select * into l from partner_app.link where partner = auth.uid() and revoked_at is null;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if l.paused_at is not null then return jsonb_build_object('state', 'paused', 'since', l.paused_at); end if;
  o := l.owner;
  select c.day into j from partner_app.day_cache c where c.owner = o and c.made_at > now() - interval '3 minutes';
  if found then return j; end if;
  select h.metric_date, h.sleep_start, h.sleep_end, h.deep_sleep_min d, h.light_sleep_min li, h.rem_sleep_min r, h.awake_min a into n
    from public.health_metrics h where h.user_id = o and h.metric_date = d and h.sleep_start is not null and h.sleep_end is not null and h.night_data = 'complete';
  if n.metric_date is not null then
    select jsonb_agg(jsonb_build_array(x->>'stage', (x->>'mins')::int) order by x->>'start_at') into parts
      from public.sleep_stage_segments_cache c, jsonb_array_elements(c.segments) x where c.user_id = o and c.metric_date = d;
  end if;
  select s.asleep into z from partner_app.sleep_now(o) s;
  j := jsonb_build_object('state', 'on', 'his_tz', 'Europe/Berlin',
    'night', case when n.metric_date is null then null else jsonb_build_object('from', n.sleep_start, 'to', n.sleep_end, 'asleep_min', n.d + n.li + n.r, 'deep', n.d, 'light', n.li, 'dreaming', n.r, 'awake', n.a, 'parts', parts) end,
    'asleep_since', case when z.asleep then (select w.sleep_onset_at from public.smart_wake_sessions w where w.user_id = o and w.sleep_onset_at > now() - interval '14 hours' and w.sleep_onset_at <= now() order by w.sleep_onset_at desc limit 1) end,
    'energy', public.body_battery_now(o),
    'energy_today', (select jsonb_agg(jsonb_build_array(b.at, b.value) order by b.at) from (select e.at, e.value, row_number() over (order by e.at desc) k from public.body_battery_series(o, d) e) b where b.k % 6 = 1),
    'strain', (select h.strain_score from public.health_metrics h where h.user_id = o and h.metric_date = d),
    'week', (select jsonb_agg(jsonb_build_object('day', g::date, 'asleep_min', case when h.night_data = 'complete' then h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min end, 'strain', h.strain_score) order by g)
             from generate_series(d - 6, d, interval '1 day') g left join public.health_metrics h on h.user_id = o and h.metric_date = g::date));
  insert into partner_app.day_cache values (o, now(), j) on conflict (owner) do update set made_at = excluded.made_at, day = excluded.day;
  return j;
end $$;
create or replace function partner_app.problems() returns setof text language sql stable security definer set search_path = '' as $$
  select 'her login can read or write ' || c.oid::regclass from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname in ('public', 'storage', 'graphql_public', 'radar', 'auth', 'partner_app') and c.relkind in ('r', 'p', 'v', 'm', 'f')
     and has_schema_privilege('partner', n.oid, 'usage') and has_table_privilege('partner', c.oid, 'select, insert, update, delete')
  union all
  select 'her login can run ' || p.oid::regprocedure from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('public', 'storage', 'graphql_public', 'radar', 'partner_app') and p.prosecdef and has_schema_privilege('partner', n.oid, 'usage')
     and has_function_privilege('partner', p.oid, 'execute') and p.oid not in ('public.partner_touch(text)'::regprocedure, 'public.partner_now()'::regprocedure, 'public.partner_day()'::regprocedure, 'public.partner_settings(jsonb)'::regprocedure)
  union all
  select 'five hearts reached him this week and no double tap came in, the health app may have lost the gesture'
   where (select count(*) from partner_app.touches where delivered_at > now() - interval '7 days') >= 5
     and not exists (select 1 from public.whoop_events where event_type = 'double_tap' and recorded_at > now() - interval '7 days')
     and exists (select 1 from public.whoop_events where recorded_at > now() - interval '1 day')
$$;
grant execute on function public.partner_touch(text), public.partner_now(), public.partner_day(), public.partner_settings(jsonb) to partner;
delete from partner_app.day_cache;
revoke partner_door, partner_ping from authenticator;
drop role partner_door;
drop role partner_ping;

drop function public.partner_settings(jsonb), public.partner_day(), partner_app.rough_due(timestamptz, time, text);
drop table partner_app.day_cache;
alter table partner_app.link drop column rough_under_min, drop column rough_at, drop column tz;
create or replace function partner_app.problems() returns setof text language sql stable security definer set search_path = '' as $$
  select 'her login can read or write ' || c.oid::regclass from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname in ('public', 'storage', 'graphql_public', 'radar', 'auth', 'partner_app') and c.relkind in ('r', 'p', 'v', 'm', 'f')
     and has_schema_privilege('partner', n.oid, 'usage') and has_table_privilege('partner', c.oid, 'select, insert, update, delete')
  union all
  select 'her login can run ' || p.oid::regprocedure from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('public', 'storage', 'graphql_public', 'radar', 'partner_app') and p.prosecdef and has_schema_privilege('partner', n.oid, 'usage')
     and has_function_privilege('partner', p.oid, 'execute') and p.oid not in ('public.partner_touch(text)'::regprocedure, 'public.partner_now()'::regprocedure)
  union all
  select 'five hearts reached him this week and no double tap came in, the health app may have lost the gesture'
   where (select count(*) from partner_app.touches where delivered_at > now() - interval '7 days') >= 5
     and not exists (select 1 from public.whoop_events where event_type = 'double_tap' and recorded_at > now() - interval '7 days')
     and exists (select 1 from public.whoop_events where recorded_at > now() - interval '1 day')
$$;
revoke execute on function partner_app.problems() from public;

drop trigger partner_tap_back on public.whoop_events;
do $$ declare f text; begin for f in select fn from partner_app.closed loop execute format('grant execute on function %s to public', f); end loop; end $$;
drop function public.partner_touch(text), public.partner_now(), public.partner_next_touch(), public.partner_touch_delivered(uuid), public.partner_pause(boolean), public.partner_stop();
drop schema partner_app cascade;
revoke partner from authenticator;
drop role partner;

notify pgrst, 'reload schema';
commit;
