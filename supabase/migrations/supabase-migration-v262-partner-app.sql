-- v262: the server side of ios/Fabi, a small app for one other person. Already live. Undo: supabase-migration-v262-rollback.sql.
-- After it: make the link row, then the first code with partner_app.new_code(owner). The two services in partner/ use the roles partner_door and partner_ping.
begin;
set local lock_timeout = '2s';

-- Her side of the server: own login role, hearts there and back, live pulse.
-- Her login gets the role "partner" (auth.users.role), never "authenticated", so none of the tables or functions other apps use open for it.
-- A tap back comes only from a double_tap row in whoop_events (health app v119, commits 26297d9 and 59701e1). Nothing here writes to the strap.
-- her tap may buzz it, but never while he sleeps. His app still has to ask partner_next_touch() and have its own gate case.
create role partner nologin noinherit;
grant partner to authenticator;
alter role partner set statement_timeout = '5s';

create schema partner_app;
revoke all on schema partner_app from public;

create table partner_app.link (
  partner uuid primary key references auth.users on delete cascade,
  owner uuid not null references auth.users on delete cascade,
  created_at timestamptz not null default now(),
  ping_asleep boolean not null default true,
  ping_rough boolean not null default true,
  ping_back boolean not null default true
);
create unique index link_one_per_owner on partner_app.link (owner);

create table partner_app.touches (
  id uuid primary key default gen_random_uuid(),
  partner uuid not null references partner_app.link on delete cascade,
  kind text not null check (kind in ('long', 'double', 'beat')),
  sent_at timestamptz not null default now(),
  delivered_at timestamptz,
  answered_at timestamptz,
  tap_unix bigint unique
);
create index touches_newest on partner_app.touches (partner, sent_at desc);

-- What her phone gets pinged about. No awake ping can exist, and no health value is stored here.
create table partner_app.pings (
  id uuid primary key default gen_random_uuid(),
  partner uuid not null references partner_app.link on delete cascade,
  kind text not null check (kind in ('asleep', 'rough', 'back')),
  created_at timestamptz not null default now(),
  done_at timestamptz,
  outcome text check (outcome in ('sent', 'expired', 'no_device', 'failed'))
);
create index pings_open on partner_app.pings (created_at) where done_at is null;

-- Remembers what this file closed, so the rollback can open exactly that again.
create table partner_app.closed (fn text primary key);

alter table partner_app.link enable row level security;
alter table partner_app.touches enable row level security;
alter table partner_app.pings enable row level security;
alter table partner_app.closed enable row level security;
revoke all on all tables in schema partner_app from public, anon, authenticated, service_role;

-- She taps. One heart waits at most, a new one replaces it.
create function public.partner_touch(p_kind text) returns text language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; last partner_app.touches;
begin
  select * into l from partner_app.link where partner = auth.uid() for update;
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

-- Is he asleep, and is he surely awake? Both can be false: then nothing buzzes.
-- The live sleep label alone called him awake in a third of his sleeping minutes (40 nights), so this reads the pulse itself:
-- the strap only sends beat gaps while the wrist is still. 21:00 to 12:00 one quiet stretch keeps the buzz off for the next hour.
create function partner_app.sleep_now(p_owner uuid, p_at timestamptz default now(), out asleep boolean, out surely_awake boolean) language sql stable cost 100000 set search_path = '' as $$
  with m as (
    select floor(extract(epoch from p_at - r.recorded_at) / 60)::int i, stddev_pop(r.heart_rate) sd, avg((coalesce(cardinality(r.rr_intervals), 0) > 0)::int) gaps
    from public.realtime_health r
    where r.user_id = p_owner and r.recorded_at > p_at - interval '70 minutes' and r.recorded_at <= p_at and r.heart_rate between 30 and 220 and r.source is distinct from 'whoop_ble_backfill'
    group by 1
  ), s as (select i, gaps, gaps >= 0.65 and sd <= 3.6 still, sd > 0 moving from m),
  q as (select max(n) filter (where j < 20) in20, max(n) in60 from (select j, (select count(*) from s where s.still and s.i between j and j + 9) n from generate_series(0, 59) j) x),
  a as (select count(*) filter (where i < 10 and moving) n10, avg(gaps) filter (where i < 10 and moving) gaps10, count(*) filter (where i < 10 and still) still10,
          count(*) filter (where i < 10 and moving and gaps < 0.4) loud10, count(*) filter (where i < 30 and still) still30, avg(gaps) gaps70 from s),
  z as (select extract(hour from p_at at time zone 'Europe/Berlin') >= 21 or extract(hour from p_at at time zone 'Europe/Berlin') < 12 night,
          (select r.sleep_stage from public.realtime_health r where r.user_id = p_owner and r.recorded_at <= p_at and r.recorded_at > p_at - interval '70 minutes' order by r.recorded_at desc limit 1) label)
  select coalesce(case when night then loud10 < 8 and in20 >= 6 else still30 >= 25 end, false),
         coalesce(n10 >= 8 and gaps70 >= 0.005 and coalesce(label, 'awake') not in ('light', 'deep', 'rem')
           and case when night then gaps10 < 0.3 and still10 <= 1 and in60 < 5 else gaps10 < 0.7 and still10 <= 4 end, false)
  from q, a, z
$$;

-- What her Now screen asks for while it is open. A strap buzz freezes the pulse: rows keep coming with one same number,
-- so a number that has not changed for 30 s is hidden like an old one (normal days: 1 stretch in 1000 lasts over 26 s).
create function public.partner_now() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; t partner_app.touches; bpm int; state text;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  select r.recorded_at, r.heart_rate into h from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1;
  state := case when h.recorded_at is null or h.recorded_at < now() - interval '3 minutes' or coalesce(h.heart_rate, 0) = 0 then 'no_signal'
                when (partner_app.sleep_now(l.owner)).asleep then 'asleep' else 'awake' end;
  if state <> 'no_signal' and h.recorded_at > now() - interval '10 seconds' and h.heart_rate between 30 and 220
     and exists (select 1 from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '30 seconds' and r.heart_rate <> h.heart_rate)
  then bpm := h.heart_rate; end if;
  return jsonb_build_object('state', state, 'pulse', bpm, 'heart', case when t.id is null then null else jsonb_build_object('kind', t.kind, 'sent_at', t.sent_at,
    'state', case when t.answered_at is not null then 'tapped_back' when t.delivered_at is not null then 'delivered' else 'waiting' end, 'tapped_back_at', t.answered_at) end);
end $$;

-- His app asks: is there a heart to hand over? Only while he is surely awake, with the band on.
create function public.partner_next_touch() returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'kind', t.kind)
  from partner_app.link l
  cross join lateral (select * from partner_app.touches x where x.partner = l.partner order by x.sent_at desc limit 1) t
  cross join lateral (select r.recorded_at, r.heart_rate from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1) h
  where l.owner = auth.uid() and t.delivered_at is null
    and h.recorded_at > now() - interval '1 minute' and h.heart_rate > 0 and (partner_app.sleep_now(l.owner)).surely_awake
$$;

create function public.partner_touch_delivered(p_id uuid) returns boolean language sql security definer set search_path = '' as $$
  with u as (update partner_app.touches t set delivered_at = now() from partner_app.link l
    where t.id = p_id and t.delivered_at is null and l.partner = t.partner and l.owner = auth.uid() returning 1)
  select exists (select 1 from u)
$$;


-- His double tap answers her newest heart, if it reached him in the last 30 minutes. Anything else is ignored:
-- band off, same tap twice, a tap that arrives over an hour late, a tap with no heart waiting.
-- An error in here never stops a strap event from being saved.
create function partner_app.on_double_tap() returns trigger language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; t partner_app.touches; unix bigint; tapped timestamptz;
begin
  select * into l from partner_app.link where owner = new.user_id for update;
  if not found or (new.event_data->>'is_worn')::boolean is not true then return new; end if;
  unix := (new.event_data->>'strap_unix')::bigint; tapped := to_timestamp(unix);
  if tapped is null or tapped > now() + interval '1 minute' or tapped < now() - interval '1 hour'
     or exists (select 1 from partner_app.touches where tap_unix = unix) then return new; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if t.answered_at is not null or t.delivered_at is null
     or tapped not between t.delivered_at - interval '5 seconds' and t.delivered_at + interval '30 minutes' then return new; end if;
  update partner_app.touches set answered_at = least(tapped, now()), tap_unix = unix where id = t.id;
  if l.ping_back and tapped > now() - interval '2 minutes'
     and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'back' and created_at > now() - interval '1 minute')
  then insert into partner_app.pings (partner, kind) values (l.partner, 'back'); end if;
  return new;
exception when others then
  raise warning 'partner tap back: %', sqlerrm; return new;
end $$;
create trigger partner_tap_back after insert on public.whoop_events for each row when (new.event_type = 'double_tap') execute function partner_app.on_double_tap();

-- What is wrong right now, one line each. Empty = fine. For the daily health check.
create function partner_app.problems() returns setof text language sql stable security definer set search_path = '' as $$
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

-- Functions open to every role, hers included. The roles that use them today keep them.
do $$ declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prosecdef and p.proname !~ '^partner_'
    and exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE')
  loop
    insert into partner_app.closed values (f::text);
    execute format('grant execute on function %s to anon, authenticated, service_role, postgres', f);
    execute format('revoke execute on function %s from public', f);
  end loop;
end $$;

revoke execute on function public.partner_touch(text), public.partner_now(), public.partner_next_touch(), public.partner_touch_delivered(uuid) from public, anon, authenticated, service_role;
revoke execute on all functions in schema partner_app from public;
grant execute on function public.partner_touch(text), public.partner_now() to partner;
grant execute on function public.partner_next_touch(), public.partner_touch_delivered(uuid) to authenticated;

-- Second part: her settings and what her Sleep and Day screens show. Needs switch-on.sql first.
-- Two more functions for her login, still no table. Journal, mood, illness, drinking, heart numbers of the night and alarms stay out.
alter table partner_app.link
  add column rough_under_min int not null default 390 check (rough_under_min between 240 and 480),
  add column rough_at time default '10:00', -- on her clock; null = as soon as he is up
  add column tz text not null default 'Europe/Berlin';

create table partner_app.day_cache (owner uuid primary key references auth.users on delete cascade, made_at timestamptz not null, day jsonb not null);
alter table partner_app.day_cache enable row level security;
revoke all on partner_app.day_cache from public, anon, authenticated, service_role;

-- When the rough night ping is due: the first time her clock shows rough_at once he is up. Her phone's time zone decides, summer time included.
create function partner_app.rough_due(p_up timestamptz, p_at time, p_tz text) returns timestamptz language sql stable set search_path = '' as $$
  select case when p_at is null then p_up else (select min(t) from (select (((p_up at time zone p_tz)::date + n) + p_at) at time zone p_tz t from generate_series(0, 1) n) x where t >= p_up) end
$$;

-- She reads or changes her pings. Keys she does not send stay as they are, unknown ones are ignored.
create function public.partner_settings(p jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link;
begin
  select * into l from partner_app.link where partner = auth.uid() for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if p ? 'tz' and not exists (select 1 from pg_catalog.pg_timezone_names where name = p->>'tz') then raise exception 'unknown time zone' using errcode = '22023'; end if;
  update partner_app.link set
    ping_asleep = coalesce((p->>'asleep')::boolean, ping_asleep), ping_rough = coalesce((p->>'rough')::boolean, ping_rough), ping_back = coalesce((p->>'back')::boolean, ping_back),
    rough_under_min = coalesce((p->>'rough_under_min')::int, rough_under_min), rough_at = case when p ? 'rough_at' then (p->>'rough_at')::time else rough_at end, tz = coalesce(p->>'tz', tz)
  where partner = l.partner returning * into l;
  return jsonb_build_object('asleep', l.ping_asleep, 'rough', l.ping_rough, 'back', l.ping_back, 'rough_under_min', l.rough_under_min, 'rough_at', to_char(l.rough_at, 'HH24:MI'), 'tz', l.tz);
end $$;

-- Her Sleep and Day screens. All times are moments, her app prints them on his clock (his_tz).
create function public.partner_day() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; o uuid; d date := (now() at time zone 'Europe/Berlin')::date; j jsonb; n record; parts jsonb; z record;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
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

revoke execute on function public.partner_settings(jsonb), public.partner_day(), partner_app.rough_due(timestamptz, time, text) from public, anon, authenticated, service_role;
grant execute on function public.partner_settings(jsonb), public.partner_day() to partner;

-- Third part: her real app. Needs switch-on.sql and switch-on-2.sql first.
-- Her phone never holds a login. A one time code becomes one long random key for that phone, stored here only as a hash.
-- The door service on the server box may run partner_call and nothing else, the ping service two functions and nothing else.
create role partner_door nologin noinherit;
create role partner_ping nologin noinherit;
grant partner_door, partner_ping to authenticator;
alter role partner_door set statement_timeout = '9s';
alter role partner_ping set statement_timeout = '9s';

create table partner_app.codes (
  hash bytea primary key,
  partner uuid not null references partner_app.link on delete cascade,
  made_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz
);
create table partner_app.devices (
  id uuid primary key default gen_random_uuid(),
  partner uuid not null references partner_app.link on delete cascade,
  key_hash bytea not null unique,
  made_at timestamptz not null default now(),
  seen_at timestamptz not null default now(),
  push_token text check (push_token ~ '^[0-9a-f]{32,200}$'),
  push_env text check (push_env in ('sandbox', 'production'))
);
alter table partner_app.codes enable row level security;
alter table partner_app.devices enable row level security;
revoke all on partner_app.codes, partner_app.devices from public, anon, authenticated, service_role;

-- Which night a ping is about, so every night can ping once and never again when it is recounted.
alter table partner_app.pings add column night date;
create unique index pings_once_a_night on partner_app.pings (partner, kind, night) where night is not null;

create function partner_app.hash(p text) returns bytea language sql immutable set search_path = '' as $$ select extensions.digest(coalesce(p, ''), 'sha256') $$;

-- A new code, printed once. 10 letters without the ones people mix up (30^10). Only he can run this.
create function partner_app.new_code(p_owner uuid, p_days int default 14) returns text language plpgsql set search_path = '' as $$
declare a text := 'ABCDEFGHJKMNPQRSTVWXYZ23456789'; c text := ''; b int; who uuid;
begin
  select partner into who from partner_app.link where owner = p_owner order by created_at desc limit 1 for update;
  if who is null then raise exception 'no link'; end if;
  while length(c) < 10 loop b := get_byte(extensions.gen_random_bytes(1), 0); if b < 240 then c := c || substr(a, b % 30 + 1, 1); end if; end loop;
  delete from partner_app.codes where partner = who and used_at is null;
  insert into partner_app.codes (hash, partner, expires_at) values (partner_app.hash(c), who, now() + make_interval(days => p_days));
  return c;
end $$;

-- The one thing her phone can reach. Signing in with a new code signs the old phone out.
create function public.partner_call(p_key text, p_what text, p_args jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare v partner_app.devices; who uuid; k text; r text;
begin
  if p_what = 'sign_in' then
    update partner_app.codes c set used_at = now() from partner_app.link l
     where c.hash = partner_app.hash(upper(regexp_replace(left(coalesce(p_args->>'code', ''), 40), '[^A-Za-z0-9]', '', 'g'))) and c.used_at is null and c.expires_at > now()
       and l.partner = c.partner returning c.partner into who;
    if who is null then return '{"error": "code"}'; end if;
    k := encode(extensions.gen_random_bytes(32), 'hex');
    delete from partner_app.devices where partner = who;
    insert into partner_app.devices (partner, key_hash) values (who, partner_app.hash(k));
    return jsonb_build_object('key', k);
  end if;
  select * into v from partner_app.devices where key_hash = partner_app.hash(p_key);
  if not found then return '{"error": "signed_out"}'; end if;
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

-- She taps. New: a heart older than 12 hours is not replaced but gone.
create or replace function public.partner_touch(p_kind text) returns text language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; last partner_app.touches;
begin
  select * into l from partner_app.link where partner = auth.uid() for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into last from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if last.sent_at > now() - interval '20 seconds'
     or (select count(*) from partner_app.touches where partner = l.partner and sent_at > now() - interval '1 hour') >= 30 then return 'too_soon'; end if;
  if last.id is not null and last.delivered_at is null and last.sent_at > now() - interval '12 hours' then
    update partner_app.touches set kind = p_kind, sent_at = now() where id = last.id;
  else
    insert into partner_app.touches (partner, kind) values (l.partner, p_kind);
  end if;
  return 'waiting';
end $$;

-- His app asks for a heart to hand over. New: one that waited over 12 hours never buzzes.
create or replace function public.partner_next_touch() returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'kind', t.kind)
  from partner_app.link l
  cross join lateral (select * from partner_app.touches x where x.partner = l.partner order by x.sent_at desc limit 1) t
  cross join lateral (select r.recorded_at, r.heart_rate from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1) h
  where l.owner = auth.uid() and t.delivered_at is null and t.sent_at > now() - interval '12 hours'
    and h.recorded_at > now() - interval '1 minute' and h.heart_rate > 0 and (partner_app.sleep_now(l.owner)).surely_awake
$$;

-- Now: as before, plus the last seconds of his pulse one by one, the server's own time, and when a pulse was last seen.
create or replace function public.partner_now() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; t partner_app.touches; bpm int; state text; seen timestamptz; beats jsonb;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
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
  return jsonb_build_object('at', round(extract(epoch from now())::numeric, 1), 'state', state, 'pulse', bpm, 'beats', beats, 'seen_at', seen, 'heart', case when t.id is null then null else jsonb_build_object('kind', t.kind, 'sent_at', t.sent_at,
    'state', case when t.answered_at is not null then 'tapped_back' when t.delivered_at is not null then 'delivered' when t.sent_at < now() - interval '12 hours' then 'missed' else 'waiting' end, 'delivered_at', t.delivered_at, 'tapped_back_at', t.answered_at) end);
end $$;

-- One line of pulse: points every p_step minutes, average, highest and lowest (5 minute mean) with their time.
create function partner_app.pulse_line(p_owner uuid, p_from timestamptz, p_to timestamptz, p_step int) returns jsonb language sql stable set search_path = '' as $$
  with m as (
    select date_trunc('minute', r.recorded_at) t, avg(r.heart_rate) v from public.realtime_health r
    where r.user_id = p_owner and r.recorded_at >= p_from and r.recorded_at < p_to and r.heart_rate between 30 and 220 group by 1
  ), s as (select t, avg(v) over (order by t range between interval '2 minutes' preceding and interval '2 minutes' following) v from m),
  g as (select to_timestamp(floor(extract(epoch from t) / (p_step * 60)) * p_step * 60 + p_step * 30) t, avg(v) v from m group by 1)
  select case when (select count(*) from g) < 3 then null else jsonb_build_object(
    'points', (select jsonb_agg(jsonb_build_array(extract(epoch from t)::bigint, round(v, 1)) order by t) from g),
    'avg', (select round(avg(v))::int from m),
    'high', (select jsonb_build_array(extract(epoch from t)::bigint, round(v)::int) from s order by v desc, t limit 1),
    'low', (select jsonb_build_array(extract(epoch from t)::bigint, round(v)::int) from s order by v, t limit 1)) end
$$;

-- The night he is in right now, from the same function that writes the finished night. On 12 real nights cut off half way
-- asleep or awake matched 98% and the stage 77%, a third in only 63%: stages are handed out from 150 minutes on.
create function partner_app.night_so_far(p_owner uuid) returns jsonb language sql stable set search_path = '' as $$
  with m as (select x.n_m_ts t, x.n_stage s from public.sleep_night_minutes(p_owner, ((now() at time zone 'Europe/Berlin') + interval '5 hours')::date) x where x.n_stage in ('awake', 'light', 'deep', 'rem') and not coalesce(x.n_pre_onset, false) and x.n_m_ts <= now()),
  o as (select min(t) t0 from m where s <> 'awake'),
  n as (select m.* from m, o where m.t >= o.t0),
  g as (select t, s, row_number() over (order by t) - row_number() over (partition by s order by t) k from n),
  p as (select min(t) t, s, count(*)::int c from g group by s, k)
  select case when o.t0 is null then null else jsonb_build_object('from', o.t0, 'asleep_min', (select count(*) from n where s <> 'awake'), 'deep', (select count(*) from n where s = 'deep'), 'light', (select count(*) from n where s = 'light'),
    'dreaming', (select count(*) from n where s = 'rem'), 'awake', (select count(*) from n where s = 'awake'), 'settled', o.t0 < now() - interval '150 minutes', 'parts', (select jsonb_agg(jsonb_build_array(s, c) order by t) from p)) end from o
$$;

-- Her Sleep and Day screens, every slot of the prototype. Times are moments, her app prints them on his clock (his_tz).
-- His day runs until he slept: after midnight she still sees the day he is in.
create or replace function public.partner_day() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; o uuid; hr int := extract(hour from now() at time zone 'Europe/Berlin'); d date := (now() at time zone 'Europe/Berlin')::date; j jsonb; n public.health_metrics; w public.smart_wake_sessions;
  parts jsonb; live jsonb; sleeping boolean; plan jsonb; day0 timestamptz; usual jsonb; hs boolean;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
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

-- Did he just fall asleep? Same test as his lights (12 still minutes with a clear beat, pulse down). 55 nights: never before he slept, one night missed.
create function partner_app.fell_asleep(p_owner uuid, p_at timestamptz default now()) returns boolean language sql stable cost 100000 set search_path = '' as $$
  with m as (
    select floor(extract(epoch from p_at - r.recorded_at) / 60)::int i, avg(r.heart_rate) hr, coalesce(stddev_pop(r.heart_rate), 0) sd, avg((coalesce(cardinality(r.rr_intervals), 0) > 0)::int) rr
    from public.realtime_health r where r.user_id = p_owner and r.recorded_at > p_at - interval '3 hours' and r.recorded_at <= p_at and r.heart_rate between 35 and 220 and r.source is distinct from 'whoop_ble_backfill' group by 1
  ), b as (select coalesce((select median from public.personal_baselines where user_id = p_owner and metric = 'resting_hr' and window_days = 30), 51) rest),
  a as (select count(*) filter (where i < 12) n, avg(hr) filter (where i < 12) hr, avg(sd) filter (where i < 12) sd, avg(rr) filter (where i < 12) rr, count(*) filter (where i < 12 and rr >= .72) hi, count(*) filter (where i < 12 and sd > 3.6) noisy, avg(hr) filter (where i >= 15) pre from m)
  select coalesce(n >= 10 and rr >= .85 and hi >= 10 and sd <= 2.55 and noisy <= 1 and hr <= rest + 15 and (pre is null or hr <= pre - 4 or (hr <= rest + 8 and sd <= 1.95 and rr >= .9)), false) and (partner_app.sleep_now(p_owner, p_at)).asleep from a, b
$$;

-- The ping service asks every half minute. Makes the asleep and rough night pings when they are due, drops what is too old, hands out the rest.
-- No health value is in here: her phone fetches the words itself.
create function public.partner_pings_due() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; r timestamptz; loc timestamp := now() at time zone 'Europe/Berlin'; nd date;
begin
  for l in select * from partner_app.link loop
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
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'token', d.push_token, 'env', d.push_env) order by p.created_at) from partner_app.pings p join partner_app.link k on k.partner = p.partner
    left join partner_app.devices d on d.partner = p.partner where p.done_at is null), '[]');
end $$;

-- p_dead: Apple said this phone token no longer exists.
create function public.partner_ping_done(p_id uuid, p_outcome text, p_dead text default null) returns boolean language sql security definer set search_path = '' as $$
  update partner_app.devices set push_token = null, push_env = null where p_dead is not null and push_token = p_dead;
  with u as (update partner_app.pings set done_at = now(), outcome = p_outcome where id = p_id and done_at is null returning 1) select exists (select 1 from u)
$$;


create or replace function partner_app.problems() returns setof text language sql stable security definer set search_path = '' as $$
  select r.r || ' can read or write ' || c.oid::regclass from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace cross join (values ('partner'), ('partner_door'), ('partner_ping')) r(r)
   where n.nspname in ('public', 'storage', 'graphql_public', 'radar', 'auth', 'partner_app') and c.relkind in ('r', 'p', 'v', 'm', 'f')
     and has_schema_privilege(r.r, n.oid, 'usage') and has_table_privilege(r.r, c.oid, 'select, insert, update, delete')
  union all
  select r.r || ' can run ' || p.oid::regprocedure from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace cross join (values ('partner'), ('partner_door'), ('partner_ping')) r(r)
   where n.nspname in ('public', 'storage', 'graphql_public', 'radar', 'partner_app') and p.prosecdef and has_schema_privilege(r.r, n.oid, 'usage') and has_function_privilege(r.r, p.oid, 'execute')
     and (r.r, p.oid) not in (('partner_door', 'public.partner_call(text, text, jsonb)'::regprocedure), ('partner_ping', 'public.partner_pings_due()'::regprocedure), ('partner_ping', 'public.partner_ping_done(uuid, text, text)'::regprocedure))
  union all
  select 'five hearts reached him this week and no double tap came in, the health app may have lost the gesture'
   where (select count(*) from partner_app.touches where delivered_at > now() - interval '7 days') >= 5
     and not exists (select 1 from public.whoop_events where event_type = 'double_tap' and recorded_at > now() - interval '7 days')
     and exists (select 1 from public.whoop_events where recorded_at > now() - interval '1 day')
$$;

revoke execute on function public.partner_touch(text), public.partner_now(), public.partner_day(), public.partner_settings(jsonb) from partner;
revoke execute on all functions in schema partner_app from public, anon, authenticated, service_role;
revoke execute on function public.partner_call(text, text, jsonb), public.partner_pings_due(), public.partner_ping_done(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.partner_call(text, text, jsonb) to partner_door;
grant execute on function public.partner_pings_due(), public.partner_ping_done(uuid, text, text) to partner_ping;
delete from partner_app.day_cache;

-- Part four: the settings also say how often a night falls under each level, nights a month over the last 90 full nights. No dates, no single night.
create or replace function public.partner_settings(p jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link;
begin
  select * into l from partner_app.link where partner = auth.uid() for update;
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

-- Part five: his day with the numbers of the night, the week and how often a rough night happens.


create or replace function public.partner_now() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; t partner_app.touches; bpm int; state text; seen timestamptz; beats jsonb;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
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
  return jsonb_build_object('at', round(extract(epoch from now())::numeric, 1), 'state', state, 'pulse', bpm, 'beats', beats, 'seen_at', seen, 'heart', case when t.id is null then null else jsonb_build_object('kind', t.kind, 'sent_at', t.sent_at,
    'state', case when t.answered_at is not null then 'tapped_back' when t.delivered_at is not null then 'delivered' when t.sent_at < now() - interval '12 hours' then 'missed' else 'waiting' end, 'delivered_at', t.delivered_at, 'tapped_back_at', t.answered_at) end);
end $$;

create or replace function public.partner_day() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; o uuid; hr int := extract(hour from now() at time zone 'Europe/Berlin'); d date := (now() at time zone 'Europe/Berlin')::date; j jsonb; n public.health_metrics; w public.smart_wake_sessions;
  parts jsonb; live jsonb; sleeping boolean; plan jsonb; day0 timestamptz; usual jsonb; hs boolean;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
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
  for l in select * from partner_app.link loop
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
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'token', d.push_token, 'env', d.push_env) order by p.created_at) from partner_app.pings p join partner_app.link k on k.partner = p.partner
    left join partner_app.devices d on d.partner = p.partner where p.done_at is null), '[]');
end $$;

create or replace function public.partner_settings(p jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link;
begin
  select * into l from partner_app.link where partner = auth.uid() for update;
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

-- Part six, what an outside check of the door found.
-- Her energy number is worked out with his own highest pulse, like in his app.
create or replace function partner_app.new_code(p_owner uuid, p_days int default 14) returns text language plpgsql set search_path = '' as $$
declare a text := 'ABCDEFGHJKMNPQRSTVWXYZ23456789'; c text := ''; b int; who uuid;
begin
  select partner into who from partner_app.link where owner = p_owner order by created_at desc limit 1 for update;
  if who is null then raise exception 'no link'; end if;
  while length(c) < 10 loop b := get_byte(extensions.gen_random_bytes(1), 0); if b < 240 then c := c || substr(a, b % 30 + 1, 1); end if; end loop;
  delete from partner_app.codes where partner = who and used_at is null;
  insert into partner_app.codes (hash, partner, expires_at) values (partner_app.hash(c), who, now() + make_interval(days => p_days));
  return c;
end $$;


create or replace function public.partner_day() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; o uuid; hr int := extract(hour from now() at time zone 'Europe/Berlin'); d date := (now() at time zone 'Europe/Berlin')::date; j jsonb; n public.health_metrics; w public.smart_wake_sessions;
  parts jsonb; live jsonb; sleeping boolean; plan jsonb; day0 timestamptz; usual jsonb; hs boolean; was text[];
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  o := l.owner;
  select c.day into j from partner_app.day_cache c where c.owner = o and c.made_at > now() - interval '3 minutes';
  if found then return j; end if;
  -- his numbers get worked out as his: some health functions give a stranger's login a general value instead
  was := array[current_setting('request.jwt.claims', true), current_setting('request.jwt.claim.sub', true)];
  perform set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
  -- a short dropout of his band: judged at his last pulse, like partner_now does it
  select s.asleep into sleeping from partner_app.sleep_now(o, coalesce((select case when r.recorded_at between now() - interval '30 minutes' and now() - interval '1 minute' then r.recorded_at end
    from public.realtime_health r where r.user_id = o order by r.recorded_at desc limit 1), now())) s;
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
  perform set_config('request.jwt.claims', coalesce(was[1], ''), true), set_config('request.jwt.claim.sub', coalesce(was[2], ''), true);
  return j;
end $$;

create or replace function public.partner_pings_due() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; r timestamptz; loc timestamp := now() at time zone 'Europe/Berlin'; nd date;
begin
  for l in select * from partner_app.link loop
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
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'token', d.push_token, 'env', d.push_env) order by p.created_at) from partner_app.pings p join partner_app.link k on k.partner = p.partner
    left join partner_app.devices d on d.partner = p.partner where p.done_at is null), '[]');
end $$;

-- Part seven: a login belongs to one phone. Her phone makes a key of its own that cannot leave it and signs every call. The door checks the signature and hands on
-- the login together with a hash of that key, and only the pair opens anything here. A copied login alone is worth nothing.
delete from partner_app.devices;
alter table partner_app.devices add column bind text not null check (bind ~ '^[0-9a-f]{64}$');

create or replace function public.partner_call(p_key text, p_what text, p_args jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare v partner_app.devices; who uuid; k text; r text; b text := p_args->>'bind';
begin
  if p_what = 'sign_in' then
    if b is null or b !~ '^[0-9a-f]{64}$' then return '{"error": "bad"}'; end if;
    update partner_app.codes c set used_at = coalesce(c.used_at, now()) from partner_app.link l
     where c.hash = partner_app.hash(upper(regexp_replace(left(coalesce(p_args->>'code', ''), 40), '[^A-Za-z0-9]', '', 'g'))) and ((c.used_at is null and c.expires_at > now())
       -- the answer got lost on the way: the same phone may ask again for ten minutes, nobody else
       or (c.used_at > now() - interval '10 minutes' and exists (select 1 from partner_app.devices d where d.partner = c.partner and d.bind = b and d.made_at >= c.used_at)))
       and l.partner = c.partner returning c.partner into who;
    if who is null then return '{"error": "code"}'; end if;
    k := encode(extensions.gen_random_bytes(32), 'hex');
    delete from partner_app.devices where partner = who;
    insert into partner_app.devices (partner, key_hash, bind) values (who, partner_app.hash(k || ':' || b), b);
    return jsonb_build_object('key', k);
  end if;
  select * into v from partner_app.devices where key_hash = partner_app.hash(p_key);
  if not found then return '{"error": "signed_out"}'; end if;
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

-- Part eight: her taps go after 30 days, the way the privacy page says it. The ping sender asks this function all day, so it cleans up on the way.
create or replace function public.partner_pings_due() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; r timestamptz; loc timestamp := now() at time zone 'Europe/Berlin'; nd date;
begin
  for l in select * from partner_app.link loop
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
  delete from partner_app.touches where sent_at < now() - interval '30 days';
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'token', d.push_token, 'env', d.push_env) order by p.created_at) from partner_app.pings p join partner_app.link k on k.partner = p.partner
    left join partner_app.devices d on d.partner = p.partner where p.done_at is null), '[]');
end $$;

-- Part nine: his band loses the phone for a few minutes five or six times a day, that is normal and no reason to look worried. Up to 30 minutes she keeps seeing whether he is awake or asleep,
-- together with his last pulse and when it was. A band that is off his wrist still says no signal at once. A number that stands still for 30 s counts as gone, the last one that moved is handed out instead.
create or replace function public.partner_now() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; t partner_app.touches; bpm int; was int; state text; seen timestamptz; beats jsonb;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  select r.recorded_at, r.heart_rate into h from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1;
  state := case when h.recorded_at is null or h.recorded_at < now() - interval '30 minutes' or coalesce(h.heart_rate, 0) = 0 then 'no_signal'
                when (partner_app.sleep_now(l.owner, case when h.recorded_at < now() - interval '1 minute' then h.recorded_at else now() end)).asleep then 'asleep' else 'awake' end;
  if state <> 'no_signal' and h.recorded_at > now() - interval '10 seconds' and h.heart_rate between 30 and 220
     and exists (select 1 from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '30 seconds' and r.heart_rate <> h.heart_rate)
  then bpm := h.heart_rate;
    select jsonb_agg(jsonb_build_array(round(extract(epoch from r.recorded_at)::numeric, 1), r.heart_rate) order by r.recorded_at) into beats
      from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '9 seconds' and r.heart_rate between 30 and 220 and r.source is distinct from 'whoop_ble_backfill';
  else
    select r.recorded_at, r.heart_rate into seen, was from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '3 days' and r.heart_rate between 30 and 220
       and (h.recorded_at < now() - interval '10 seconds' or r.heart_rate <> h.heart_rate) order by r.recorded_at desc limit 1;
  end if;
  return jsonb_build_object('at', round(extract(epoch from now())::numeric, 1), 'state', state, 'pulse', bpm, 'beats', beats, 'last', was, 'seen_at', seen, 'heart', case when t.id is null then null else jsonb_build_object('kind', t.kind, 'sent_at', t.sent_at,
    'state', case when t.answered_at is not null then 'tapped_back' when t.delivered_at is not null then 'delivered' when t.sent_at < now() - interval '12 hours' then 'missed' else 'waiting' end, 'delivered_at', t.delivered_at, 'tapped_back_at', t.answered_at) end);
end $$;

-- Part ten: a double tap of his with no heart waiting says hello to her, the way back to her gets quick, and on an evening he has confirmed himself her day carries his drunk meter.
alter table partner_app.link add column ping_hello boolean not null default true, add column looked_at timestamptz, add column drink_look text not null default 'levels' check (drink_look in ('levels', 'number'));
alter table partner_app.devices add column build int;
alter table partner_app.pings drop constraint pings_kind_check;
alter table partner_app.pings add constraint pings_kind_check check (kind in ('asleep', 'rough', 'back', 'hello'));
create table partner_app.hellos (tap_unix bigint primary key, partner uuid not null references partner_app.link on delete cascade, at timestamptz not null);
create index hellos_newest on partner_app.hellos (partner, at desc);
alter table partner_app.hellos enable row level security;
revoke all on partner_app.hellos from public, anon, authenticated, service_role;

-- His double tap. A heart of hers that reached him in the last 30 minutes: it is the answer. Otherwise it is a hello, but only if he meant it as far as anybody can tell:
-- band on, surely awake, the tap no older than 2 minutes, no buzz in the 15 seconds before it, no wake alarm in the last 10 minutes, no workout and no pulse like in one, none in the last minute.
-- At most one ping in 10 minutes, and none to an app that does not know the word yet. An error in here never stops a strap event from being saved.
create or replace function partner_app.on_double_tap() returns trigger language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; t partner_app.touches; unix bigint; tapped timestamptz;
begin
  select * into l from partner_app.link where owner = new.user_id for update;
  if not found or (new.event_data->>'is_worn')::boolean is not true then return new; end if;
  unix := (new.event_data->>'strap_unix')::bigint; tapped := to_timestamp(unix);
  if tapped is null or tapped > now() + interval '1 minute' or tapped < now() - interval '1 hour'
     or exists (select 1 from partner_app.touches where tap_unix = unix) or exists (select 1 from partner_app.hellos where tap_unix = unix) then return new; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if t.answered_at is null and t.delivered_at is not null and tapped between t.delivered_at - interval '5 seconds' and t.delivered_at + interval '30 minutes' then
    update partner_app.touches set answered_at = least(tapped, now()), tap_unix = unix where id = t.id;
    if l.ping_back and tapped > now() - interval '2 minutes'
       and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'back' and created_at > now() - interval '1 minute')
    then insert into partner_app.pings (partner, kind) values (l.partner, 'back'); end if;
    return new;
  end if;
  if tapped < now() - interval '2 minutes' or t.answered_at > tapped - interval '1 minute'
     or exists (select 1 from partner_app.hellos h where h.partner = l.partner and h.at > tapped - interval '1 minute')
     or exists (select 1 from public.whoop_events e where e.user_id = l.owner and e.event_type = 'haptic_fired' and e.recorded_at > tapped - interval '15 seconds' and e.recorded_at < tapped - interval '1 second')
     or exists (select 1 from public.smart_wake_sessions s where s.user_id = l.owner and s.armed_at > now() - interval '1 day' and s.fired_at > tapped - interval '10 minutes')
     or exists (select 1 from public.workout_sessions w where w.user_id = l.owner and w.ended_at is null and w.started_at > now() - interval '4 hours')
     or (select percentile_cont(0.5) within group (order by r.heart_rate) from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '2 minutes' and r.heart_rate between 30 and 220) >= 130
     or (partner_app.sleep_now(l.owner)).surely_awake is not true then return new; end if;
  insert into partner_app.hellos (tap_unix, partner, at) values (unix, l.partner, least(tapped, now()));
  if l.ping_hello and exists (select 1 from partner_app.devices d where d.partner = l.partner and d.build >= 7)
     and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'hello' and created_at > now() - interval '10 minutes')
  then insert into partner_app.pings (partner, kind) values (l.partner, 'hello'); end if;
  return new;
exception when others then
  raise warning 'partner tap back: %', sqlerrm; return new;
end $$;

-- What became of his tap, on his own phone: a hello always says so, an answer to her heart only when it got lost.
create function partner_app.tell_him() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.outcome is null or old.outcome is not null or not (new.kind = 'hello' or (new.kind = 'back' and new.outcome <> 'sent')) then return new; end if;
  insert into public.nudges (user_id, title, message, deliver_at, priority, channels, status, source, metadata)
    select l.owner, case when new.outcome = 'sent' then 'Sent to her' else 'Not sent to her' end,
      case when new.outcome = 'sent' then 'Your double tap went to her phone.' when new.kind = 'back' then 'Your answer to her heart did not get to her phone.' else 'Your double tap did not get to her phone.' end,
      now(), 'visual', array['push'], 'pending', 'health', jsonb_build_object('kind', 'partner_tap', 'no_tablet', 'true') from partner_app.link l where l.partner = new.partner;
  return new;
exception when others then
  raise warning 'partner tell him: %', sqlerrm; return new;
end $$;
create trigger tell_him after update of outcome on partner_app.pings for each row execute function partner_app.tell_him();

-- The words for her drunk meter, in one place, so they can change without a new app.
create function partner_app.drink_words(p_stage int) returns text[] language sql immutable set search_path = '' as $$
  select case p_stage when 0 then array['Hardly any', 'Barely a dent in him so far.'] when 1 then array['Buzzed', 'In a good mood by now.'] when 2 then array['Tipsy', 'Talks more than usual.']
    when 3 then array['Drunk', 'Properly drunk by now.'] when 4 then array['Wasted', 'Had a lot. Good time to check on him.'] end
$$;

-- His drunk meter as his own app has it. Only on an evening he opened himself, by saying so or by blowing into the tester, and never once he sleeps or has slept.
-- A raised pulse alone never shows up here. No word in here says sober, and nothing says when it is over: this is a guess from his pulse.
create function partner_app.drink(p_owner uuid, p_at timestamptz default now()) returns jsonb language plpgsql security definer set search_path = '' as $$
declare d jsonb := public.drunk_now(p_owner, p_at, false); s int := (d->>'stage')::int; w text[]; look text;
begin
  if (d->>'detected')::boolean is not true or coalesce((d->>'asleep')::boolean, false) or coalesce((d->>'slept_tonight')::boolean, false) then return null; end if;
  select l.drink_look into look from partner_app.link l where l.owner = p_owner;
  if s is null then
    if coalesce((d->>'gated')::boolean, true) or (d->>'as_of')::timestamptz is null or (d->>'as_of')::timestamptz < p_at - interval '3 hours' then return null; end if;
    return jsonb_build_object('look', look, 'at', d->'as_of');
  end if;
  w := partner_app.drink_words(s);
  return jsonb_build_object('look', look, 'stage', s, 'score', (d->>'intensity')::numeric, 'label', w[1], 'words', w[2], 'trend', d->'trend', 'at', d->'as_of')
    || case when d->'breath'->>'at' is not null then jsonb_build_object('blew', d->'breath'->'promille', 'blew_at', d->'breath'->'at') else '{}' end;
end $$;

create or replace function public.partner_now() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; t partner_app.touches; bpm int; was int; state text; seen timestamptz; beats jsonb;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  select r.recorded_at, r.heart_rate into h from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1;
  state := case when h.recorded_at is null or h.recorded_at < now() - interval '30 minutes' or coalesce(h.heart_rate, 0) = 0 then 'no_signal'
                when (partner_app.sleep_now(l.owner, case when h.recorded_at < now() - interval '1 minute' then h.recorded_at else now() end)).asleep then 'asleep' else 'awake' end;
  if state <> 'no_signal' and h.recorded_at > now() - interval '10 seconds' and h.heart_rate between 30 and 220
     and exists (select 1 from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '30 seconds' and r.heart_rate <> h.heart_rate)
  then bpm := h.heart_rate;
    select jsonb_agg(jsonb_build_array(round(extract(epoch from r.recorded_at)::numeric, 1), r.heart_rate) order by r.recorded_at) into beats
      from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '9 seconds' and r.heart_rate between 30 and 220 and r.source is distinct from 'whoop_ble_backfill';
  else
    select r.recorded_at, r.heart_rate into seen, was from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '3 days' and r.heart_rate between 30 and 220
       and (h.recorded_at < now() - interval '10 seconds' or r.heart_rate <> h.heart_rate) order by r.recorded_at desc limit 1;
  end if;
  return jsonb_build_object('at', round(extract(epoch from now())::numeric, 1), 'state', state, 'pulse', bpm, 'beats', beats, 'last', was, 'seen_at', seen, 'heart', case when t.id is null then null else jsonb_build_object('kind', t.kind, 'sent_at', t.sent_at,
    'state', case when t.answered_at is not null then 'tapped_back' when t.delivered_at is not null then 'delivered' when t.sent_at < now() - interval '12 hours' then 'missed' else 'waiting' end, 'delivered_at', t.delivered_at, 'tapped_back_at', t.answered_at) end)
    || coalesce((select jsonb_build_object('hello', e.at) from partner_app.hellos e where e.partner = l.partner and e.at > now() - interval '12 hours' order by e.at desc limit 1), '{}');
end $$;

create or replace function public.partner_day() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; o uuid; hr int := extract(hour from now() at time zone 'Europe/Berlin'); d date := (now() at time zone 'Europe/Berlin')::date; j jsonb; n public.health_metrics; w public.smart_wake_sessions;
  parts jsonb; live jsonb; sleeping boolean; plan jsonb; dr jsonb; day0 timestamptz; usual jsonb; hs boolean; was text[];
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  o := l.owner;
  select c.day into j from partner_app.day_cache c where c.owner = o and c.made_at > now() - interval '3 minutes';
  if found then return j; end if;
  -- his numbers get worked out as his: some health functions give a stranger's login a general value instead
  was := array[current_setting('request.jwt.claims', true), current_setting('request.jwt.claim.sub', true)];
  perform set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
  -- a short dropout of his band: judged at his last pulse, like partner_now does it
  select s.asleep into sleeping from partner_app.sleep_now(o, coalesce((select case when r.recorded_at between now() - interval '30 minutes' and now() - interval '1 minute' then r.recorded_at end
    from public.realtime_health r where r.user_id = o order by r.recorded_at desc limit 1), now())) s;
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
  begin dr := partner_app.drink(o); exception when others then dr := null; end;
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
  if dr is not null then j := j || jsonb_build_object('drink', dr); end if;
  insert into partner_app.day_cache values (o, now(), j) on conflict (owner) do update set made_at = excluded.made_at, day = excluded.day;
  perform set_config('request.jwt.claims', coalesce(was[1], ''), true), set_config('request.jwt.claim.sub', coalesce(was[2], ''), true);
  return j;
end $$;

create or replace function public.partner_settings(p jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link;
begin
  select * into l from partner_app.link where partner = auth.uid() for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if p ? 'tz' and not exists (select 1 from pg_catalog.pg_timezone_names where name = p->>'tz') then raise exception 'unknown time zone' using errcode = '22023'; end if;
  update partner_app.link set
    ping_asleep = coalesce((p->>'asleep')::boolean, ping_asleep), ping_rough = coalesce((p->>'rough')::boolean, ping_rough), ping_back = coalesce((p->>'back')::boolean, ping_back), ping_hello = coalesce((p->>'hello')::boolean, ping_hello),
    rough_under_min = coalesce((p->>'rough_under_min')::int, rough_under_min), rough_at = case when p ? 'rough_at' then (p->>'rough_at')::time else rough_at end, tz = coalesce(p->>'tz', tz)
  where partner = l.partner returning * into l;
  return (with t as (select h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min m from public.health_metrics h where h.user_id = l.owner and h.night_data = 'complete' and coalesce(h.excluded, false) = false order by h.metric_date desc limit 90)
    select jsonb_build_object('asleep', l.ping_asleep, 'rough', l.ping_rough, 'back', l.ping_back, 'hello', l.ping_hello, 'rough_under_min', l.rough_under_min, 'rough_at', to_char(l.rough_at, 'HH24:MI'), 'tz', l.tz,
    'often', (select jsonb_object_agg(v::text, round(30.0 * (select count(*) from t where t.m < v) / (select count(*) from t), 1)) from unnest(array[360, 390, 420]) v where (select count(*) from t) >= 20)));
end $$;

create or replace function public.partner_call(p_key text, p_what text, p_args jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare v partner_app.devices; who uuid; k text; r text; b text := p_args->>'bind';
begin
  if p_what = 'sign_in' then
    if b is null or b !~ '^[0-9a-f]{64}$' then return '{"error": "bad"}'; end if;
    update partner_app.codes c set used_at = coalesce(c.used_at, now()) from partner_app.link l
     where c.hash = partner_app.hash(upper(regexp_replace(left(coalesce(p_args->>'code', ''), 40), '[^A-Za-z0-9]', '', 'g'))) and ((c.used_at is null and c.expires_at > now())
       -- the answer got lost on the way: the same phone may ask again for ten minutes, nobody else
       or (c.used_at > now() - interval '10 minutes' and exists (select 1 from partner_app.devices d where d.partner = c.partner and d.bind = b and d.made_at >= c.used_at)))
       and l.partner = c.partner returning c.partner into who;
    if who is null then return '{"error": "code"}'; end if;
    k := encode(extensions.gen_random_bytes(32), 'hex');
    delete from partner_app.devices where partner = who;
    insert into partner_app.devices (partner, key_hash, bind) values (who, partner_app.hash(k || ':' || b), b);
    return jsonb_build_object('key', k);
  end if;
  select * into v from partner_app.devices where key_hash = partner_app.hash(p_key);
  if not found then return '{"error": "signed_out"}'; end if;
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
      update partner_app.devices set push_token = p_args->>'token', push_env = p_args->>'env', build = case when p_args->>'build' ~ '^[0-9]{1,6}$' then (p_args->>'build')::int end where id = v.id; return '{"ok": true}';
    when 'sign_out' then delete from partner_app.devices where id = v.id; return '{"ok": true}';
    else return '{"error": "bad"}';
  end case;
end $$;

create or replace function public.partner_pings_due() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; r timestamptz; loc timestamp := now() at time zone 'Europe/Berlin'; nd date;
begin
  -- asked every 2 seconds for open pings, the look at his night is only worth it every 18
  for l in update partner_app.link set looked_at = now() where looked_at is null or looked_at < now() - interval '18 seconds' returning * loop
    delete from partner_app.pings where created_at < now() - interval '30 days';
    delete from partner_app.touches where sent_at < now() - interval '30 days';
    delete from partner_app.hellos where at < now() - interval '30 days';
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
  update partner_app.pings set done_at = now(), outcome = 'expired' where done_at is null and created_at < now() - case when kind in ('back', 'hello') then interval '10 minutes' when kind = 'asleep' then interval '30 minutes' else interval '2 hours' end;
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'token', d.push_token, 'env', d.push_env, 'quiet', p.kind = 'hello' and extract(hour from now() at time zone k.tz) not between 8 and 22) order by p.created_at) from partner_app.pings p join partner_app.link k on k.partner = p.partner
    left join partner_app.devices d on d.partner = p.partner where p.done_at is null), '[]');
end $$;

revoke execute on all functions in schema partner_app from public, anon, authenticated, service_role;
delete from partner_app.day_cache;

-- Part eleven: who a double tap with no heart waiting goes to. Her, him, or nobody until he has said it. An answer to a heart of hers is not touched by this.
alter table partner_app.link add column hello_to text not null default 'nobody' check (hello_to in ('nobody', 'her', 'him'));

create or replace function partner_app.on_double_tap() returns trigger language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; t partner_app.touches; unix bigint; tapped timestamptz;
begin
  select * into l from partner_app.link where owner = new.user_id for update;
  if not found or (new.event_data->>'is_worn')::boolean is not true then return new; end if;
  unix := (new.event_data->>'strap_unix')::bigint; tapped := to_timestamp(unix);
  if tapped is null or tapped > now() + interval '1 minute' or tapped < now() - interval '1 hour'
     or exists (select 1 from partner_app.touches where tap_unix = unix) or exists (select 1 from partner_app.hellos where tap_unix = unix) then return new; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if t.answered_at is null and t.delivered_at is not null and tapped between t.delivered_at - interval '5 seconds' and t.delivered_at + interval '30 minutes' then
    update partner_app.touches set answered_at = least(tapped, now()), tap_unix = unix where id = t.id;
    if l.ping_back and tapped > now() - interval '2 minutes'
       and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'back' and created_at > now() - interval '1 minute')
    then insert into partner_app.pings (partner, kind) values (l.partner, 'back'); end if;
    return new;
  end if;
  if tapped < now() - interval '2 minutes' or t.answered_at > tapped - interval '1 minute'
     or exists (select 1 from partner_app.hellos h where h.partner = l.partner and h.at > tapped - interval '1 minute')
     or exists (select 1 from public.whoop_events e where e.user_id = l.owner and e.event_type = 'haptic_fired' and e.recorded_at > tapped - interval '15 seconds' and e.recorded_at < tapped - interval '1 second')
     or exists (select 1 from public.smart_wake_sessions s where s.user_id = l.owner and s.armed_at > now() - interval '1 day' and s.fired_at > tapped - interval '10 minutes')
     or exists (select 1 from public.workout_sessions w where w.user_id = l.owner and w.ended_at is null and w.started_at > now() - interval '4 hours')
     or (select percentile_cont(0.5) within group (order by r.heart_rate) from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '2 minutes' and r.heart_rate between 30 and 220) >= 130
     or (partner_app.sleep_now(l.owner)).surely_awake is not true then return new; end if;
  if l.hello_to = 'nobody' then return new; end if;
  if l.hello_to = 'him' then
    if not exists (select 1 from public.nudges n where n.user_id = l.owner and n.metadata->>'kind' = 'partner_tap' and n.created_at > now() - interval '1 minute') then
      insert into public.nudges (user_id, title, message, deliver_at, priority, channels, status, source, metadata)
        values (l.owner, 'Double tap picked up', 'No heart of hers was waiting, so it stayed with you.', now(), 'visual', array['push'], 'pending', 'health', jsonb_build_object('kind', 'partner_tap', 'no_tablet', 'true'));
    end if;
    return new;
  end if;
  insert into partner_app.hellos (tap_unix, partner, at) values (unix, l.partner, least(tapped, now()));
  if l.ping_hello and exists (select 1 from partner_app.devices d where d.partner = l.partner and d.build >= 7)
     and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'hello' and created_at > now() - interval '10 minutes')
  then insert into partner_app.pings (partner, kind) values (l.partner, 'hello'); end if;
  return new;
exception when others then
  raise warning 'partner tap back: %', sqlerrm; return new;
end $$;

create or replace function public.partner_settings(p jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link;
begin
  select * into l from partner_app.link where partner = auth.uid() for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  if p ? 'tz' and not exists (select 1 from pg_catalog.pg_timezone_names where name = p->>'tz') then raise exception 'unknown time zone' using errcode = '22023'; end if;
  update partner_app.link set
    ping_asleep = coalesce((p->>'asleep')::boolean, ping_asleep), ping_rough = coalesce((p->>'rough')::boolean, ping_rough), ping_back = coalesce((p->>'back')::boolean, ping_back), ping_hello = coalesce((p->>'hello')::boolean, ping_hello),
    rough_under_min = coalesce((p->>'rough_under_min')::int, rough_under_min), rough_at = case when p ? 'rough_at' then (p->>'rough_at')::time else rough_at end, tz = coalesce(p->>'tz', tz)
  where partner = l.partner returning * into l;
  -- her switch for it only shows up when there is something to switch
  return case when l.hello_to = 'her' then jsonb_build_object('hello', l.ping_hello) else '{}'::jsonb end || (with t as (select h.deep_sleep_min + h.light_sleep_min + h.rem_sleep_min m from public.health_metrics h where h.user_id = l.owner and h.night_data = 'complete' and coalesce(h.excluded, false) = false order by h.metric_date desc limit 90)
    select jsonb_build_object('asleep', l.ping_asleep, 'rough', l.ping_rough, 'back', l.ping_back, 'rough_under_min', l.rough_under_min, 'rough_at', to_char(l.rough_at, 'HH24:MI'), 'tz', l.tz,
    'often', (select jsonb_object_agg(v::text, round(30.0 * (select count(*) from t where t.m < v) / (select count(*) from t), 1)) from unnest(array[360, 390, 420]) v where (select count(*) from t) >= 20)));
end $$;

revoke execute on all functions in schema partner_app from public, anon, authenticated, service_role;

-- Part twelve: two gaps that count since a double tap with no heart waiting goes to her.
-- The band repeats old buzzes after a dropout, so a buzz is judged by the band's own time. And his answer can be saved before her heart is marked as delivered: it is found then.
create function partner_app.strap_at(p_raw text, p_else timestamptz) returns timestamptz language sql immutable set search_path = '' as $$
  select case when p_raw ~ '^[0-9a-f]{10,}$' then to_timestamp(('x' || substr(p_raw, 9, 2) || substr(p_raw, 7, 2) || substr(p_raw, 5, 2) || substr(p_raw, 3, 2))::bit(32)::bigint) else p_else end
$$;

create or replace function partner_app.on_double_tap() returns trigger language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; t partner_app.touches; unix bigint; tapped timestamptz;
begin
  select * into l from partner_app.link where owner = new.user_id for update;
  if not found or (new.event_data->>'is_worn')::boolean is not true then return new; end if;
  unix := (new.event_data->>'strap_unix')::bigint; tapped := to_timestamp(unix);
  if tapped is null or tapped > now() + interval '1 minute' or tapped < now() - interval '1 hour'
     or exists (select 1 from partner_app.touches where tap_unix = unix) or exists (select 1 from partner_app.hellos where tap_unix = unix) then return new; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if t.answered_at is null and t.delivered_at is not null and tapped between t.delivered_at - interval '5 seconds' and t.delivered_at + interval '30 minutes' then
    update partner_app.touches set answered_at = least(tapped, now()), tap_unix = unix where id = t.id;
    if l.ping_back and tapped > now() - interval '2 minutes'
       and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'back' and created_at > now() - interval '1 minute')
    then insert into partner_app.pings (partner, kind) values (l.partner, 'back'); end if;
    return new;
  end if;
  if tapped < now() - interval '2 minutes' or t.answered_at > tapped - interval '1 minute'
     or exists (select 1 from partner_app.hellos h where h.partner = l.partner and h.at > tapped - interval '1 minute')
     or exists (select 1 from public.whoop_events e where e.user_id = l.owner and e.event_type = 'haptic_fired' and e.recorded_at > tapped - interval '16 seconds' and partner_app.strap_at(e.raw_bytes, e.recorded_at) between tapped - interval '15 seconds' and tapped - interval '1 second')
     or exists (select 1 from public.smart_wake_sessions s where s.user_id = l.owner and s.armed_at > now() - interval '1 day' and s.fired_at > tapped - interval '10 minutes')
     or exists (select 1 from public.workout_sessions w where w.user_id = l.owner and w.ended_at is null and w.started_at > now() - interval '4 hours')
     or (select percentile_cont(0.5) within group (order by r.heart_rate) from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '2 minutes' and r.heart_rate between 30 and 220) >= 130
     or (partner_app.sleep_now(l.owner)).surely_awake is not true then return new; end if;
  if l.hello_to = 'nobody' then return new; end if;
  if l.hello_to = 'him' then
    if not exists (select 1 from public.nudges n where n.user_id = l.owner and n.metadata->>'kind' = 'partner_tap' and n.created_at > now() - interval '1 minute') then
      insert into public.nudges (user_id, title, message, deliver_at, priority, channels, status, source, metadata)
        values (l.owner, 'Double tap picked up', 'No heart of hers was waiting, so it stayed with you.', now(), 'visual', array['push'], 'pending', 'health', jsonb_build_object('kind', 'partner_tap', 'no_tablet', 'true'));
    end if;
    return new;
  end if;
  insert into partner_app.hellos (tap_unix, partner, at) values (unix, l.partner, least(tapped, now()));
  if l.ping_hello and exists (select 1 from partner_app.devices d where d.partner = l.partner and d.build >= 7)
     and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'hello' and created_at > now() - interval '10 minutes')
  then insert into partner_app.pings (partner, kind) values (l.partner, 'hello'); end if;
  return new;
exception when others then
  raise warning 'partner tap back: %', sqlerrm; return new;
end $$;

create or replace function public.partner_touch_delivered(p_id uuid) returns boolean language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; t partner_app.touches; unix bigint;
begin
  select k.* into l from partner_app.link k join partner_app.touches x on x.partner = k.partner where x.id = p_id and k.owner = auth.uid() for update of k;
  if not found then return false; end if;
  update partner_app.touches set delivered_at = now() where id = p_id and delivered_at is null returning * into t;
  if not found then return false; end if;
  begin
    select (e.event_data->>'strap_unix')::bigint into unix from public.whoop_events e
      where e.user_id = l.owner and e.event_type = 'double_tap' and e.recorded_at > greatest(t.sent_at, now() - interval '1 minute') and (e.event_data->>'is_worn')::boolean
        and not exists (select 1 from partner_app.touches x where x.tap_unix = (e.event_data->>'strap_unix')::bigint)
        and exists (select 1 from public.whoop_events b where b.user_id = l.owner and b.event_type = 'haptic_fired' and b.recorded_at > t.sent_at - interval '1 second'
          and partner_app.strap_at(b.raw_bytes, b.recorded_at) between t.sent_at - interval '1 second' and to_timestamp((e.event_data->>'strap_unix')::bigint))
      order by e.recorded_at limit 1;
    if unix is not null and not exists (select 1 from partner_app.touches x where x.partner = l.partner and x.sent_at > t.sent_at) then
      update partner_app.touches set answered_at = least(to_timestamp(unix), now()), tap_unix = unix where id = t.id;
      delete from partner_app.hellos where tap_unix = unix;
      if found then delete from partner_app.pings where partner = l.partner and kind = 'hello' and done_at is null and created_at > now() - interval '1 minute'; end if;
      if l.ping_back and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'back' and created_at > now() - interval '1 minute')
      then insert into partner_app.pings (partner, kind) values (l.partner, 'back'); end if;
    end if;
  exception when others then raise warning 'partner early answer: %', sqlerrm; end;
  return true;
end $$;

revoke execute on all functions in schema partner_app from public, anon, authenticated, service_role;

-- Part thirteen: a heart carries how she pressed it. Up to 6 presses as [start, length] in milliseconds from the first touch, 6 seconds in all, one press 5 seconds at most.
-- `kind` stays filled, so an older version of his app still buzzes. An app that sends no list works as before.
alter table partner_app.touches add column presses jsonb;

create function partner_app.presses(p jsonb) returns jsonb language plpgsql immutable set search_path = '' as $$
declare x jsonb; res jsonb := '[]'; a numeric; b numeric; free numeric := 0;
begin
  if p is null or jsonb_typeof(p) <> 'array' or jsonb_array_length(p) not between 1 and 6 then return null; end if;
  for x in select e from jsonb_array_elements(p) with ordinality y(e, i) order by i loop
    if jsonb_typeof(x) <> 'array' or jsonb_array_length(x) <> 2 or jsonb_typeof(x->0) <> 'number' or jsonb_typeof(x->1) <> 'number' then return null; end if;
    a := round((x->>0)::numeric); b := round((x->>1)::numeric);
    if a < free or a >= 6000 or b < 1 or b > 60000 or (free = 0 and a <> 0) then return null; end if;
    b := least(greatest(b, 40), 5000, 6000 - a); free := a + b;
    res := res || jsonb_build_array(jsonb_build_array(a, b));
  end loop;
  return res;
exception when others then return null;
end $$;

create or replace function public.partner_touch(p_kind text) returns text language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; last partner_app.touches;
begin
  select * into l from partner_app.link where partner = auth.uid() for update;
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into last from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if last.sent_at > now() - interval '10 seconds'
     or (select count(*) from partner_app.touches where partner = l.partner and sent_at > now() - interval '1 hour') >= 30 then return 'too_soon'; end if;
  if last.id is not null and last.delivered_at is null and last.sent_at > now() - interval '12 hours' then
    update partner_app.touches set kind = p_kind, sent_at = now() where id = last.id;
  else
    insert into partner_app.touches (partner, kind) values (l.partner, p_kind);
  end if;
  return 'waiting';
end $$;

create or replace function public.partner_next_touch() returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'kind', t.kind) || case when t.presses is null then '{}' else jsonb_build_object('presses', t.presses) end
  from partner_app.link l
  cross join lateral (select * from partner_app.touches x where x.partner = l.partner order by x.sent_at desc limit 1) t
  cross join lateral (select r.recorded_at, r.heart_rate from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1) h
  where l.owner = auth.uid() and t.delivered_at is null and t.sent_at > now() - interval '12 hours'
    and h.recorded_at > now() - interval '1 minute' and h.heart_rate > 0 and (partner_app.sleep_now(l.owner)).surely_awake
$$;

create or replace function public.partner_now() returns jsonb language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; h record; t partner_app.touches; bpm int; was int; state text; seen timestamptz; beats jsonb;
begin
  select * into l from partner_app.link where partner = auth.uid();
  if not found then raise exception 'no access' using errcode = '42501'; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  select r.recorded_at, r.heart_rate into h from public.realtime_health r where r.user_id = l.owner order by r.recorded_at desc limit 1;
  state := case when h.recorded_at is null or h.recorded_at < now() - interval '30 minutes' or coalesce(h.heart_rate, 0) = 0 then 'no_signal'
                when (partner_app.sleep_now(l.owner, case when h.recorded_at < now() - interval '1 minute' then h.recorded_at else now() end)).asleep then 'asleep' else 'awake' end;
  if state <> 'no_signal' and h.recorded_at > now() - interval '10 seconds' and h.heart_rate between 30 and 220
     and exists (select 1 from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '30 seconds' and r.heart_rate <> h.heart_rate)
  then bpm := h.heart_rate;
    select jsonb_agg(jsonb_build_array(round(extract(epoch from r.recorded_at)::numeric, 1), r.heart_rate) order by r.recorded_at) into beats
      from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '9 seconds' and r.heart_rate between 30 and 220 and r.source is distinct from 'whoop_ble_backfill';
  else
    select r.recorded_at, r.heart_rate into seen, was from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '3 days' and r.heart_rate between 30 and 220
       and (h.recorded_at < now() - interval '10 seconds' or r.heart_rate <> h.heart_rate) order by r.recorded_at desc limit 1;
  end if;
  return jsonb_build_object('at', round(extract(epoch from now())::numeric, 1), 'state', state, 'pulse', bpm, 'beats', beats, 'last', was, 'seen_at', seen, 'heart', case when t.id is null then null else jsonb_build_object('kind', t.kind, 'sent_at', t.sent_at,
    'state', case when t.answered_at is not null then 'tapped_back' when t.delivered_at is not null then 'delivered' when t.sent_at < now() - interval '12 hours' then 'missed' else 'waiting' end, 'delivered_at', t.delivered_at, 'tapped_back_at', t.answered_at) || case when t.presses is null then '{}' else jsonb_build_object('presses', t.presses) end end)
    || coalesce((select jsonb_build_object('hello', e.at) from partner_app.hellos e where e.partner = l.partner and e.at > now() - interval '12 hours' order by e.at desc limit 1), '{}');
end $$;

create or replace function public.partner_call(p_key text, p_what text, p_args jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare v partner_app.devices; who uuid; k text; r text; list jsonb; b text := p_args->>'bind';
begin
  if p_what = 'sign_in' then
    if b is null or b !~ '^[0-9a-f]{64}$' then return '{"error": "bad"}'; end if;
    update partner_app.codes c set used_at = coalesce(c.used_at, now()) from partner_app.link l
     where c.hash = partner_app.hash(upper(regexp_replace(left(coalesce(p_args->>'code', ''), 40), '[^A-Za-z0-9]', '', 'g'))) and ((c.used_at is null and c.expires_at > now())
       -- the answer got lost on the way: the same phone may ask again for ten minutes, nobody else
       or (c.used_at > now() - interval '10 minutes' and exists (select 1 from partner_app.devices d where d.partner = c.partner and d.bind = b and d.made_at >= c.used_at)))
       and l.partner = c.partner returning c.partner into who;
    if who is null then return '{"error": "code"}'; end if;
    k := encode(extensions.gen_random_bytes(32), 'hex');
    delete from partner_app.devices where partner = who;
    insert into partner_app.devices (partner, key_hash, bind) values (who, partner_app.hash(k || ':' || b), b);
    return jsonb_build_object('key', k);
  end if;
  select * into v from partner_app.devices where key_hash = partner_app.hash(p_key);
  if not found then return '{"error": "signed_out"}'; end if;
  if v.seen_at < now() - interval '5 minutes' then update partner_app.devices set seen_at = now() where id = v.id; end if;
  perform set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', json_build_object('sub', v.partner, 'role', 'partner')::text, true);
  case p_what
    when 'now' then return public.partner_now();
    when 'day' then return public.partner_day();
    when 'settings' then return public.partner_settings(coalesce(p_args, '{}'));
    when 'touch' then
      if coalesce(p_args->>'kind', '') not in ('long', 'double', 'beat') then return '{"error": "bad"}'; end if;
      list := partner_app.presses(p_args->'presses');
      if p_args ? 'presses' and list is null then return '{"error": "bad"}'; end if;
      r := public.partner_touch(p_args->>'kind');
      if r = 'waiting' then update partner_app.touches set presses = list where id = (select id from partner_app.touches where partner = v.partner order by sent_at desc limit 1); end if;
      return public.partner_now() || jsonb_build_object('answer', r);
    when 'device' then
      if coalesce(p_args->>'token', '') !~ '^[0-9a-f]{32,200}$' or coalesce(p_args->>'env', '') not in ('sandbox', 'production') then return '{"error": "bad"}'; end if;
      update partner_app.devices set push_token = p_args->>'token', push_env = p_args->>'env', build = case when p_args->>'build' ~ '^[0-9]{1,6}$' then (p_args->>'build')::int end where id = v.id; return '{"ok": true}';
    when 'sign_out' then delete from partner_app.devices where id = v.id; return '{"ok": true}';
    else return '{"error": "bad"}';
  end case;
end $$;

revoke execute on all functions in schema partner_app from public, anon, authenticated, service_role;

-- Part fourteen: the strap ends a buzz by itself when he double taps, and says so (end code 01 02). One tap of 12 ended her heart but never reached his phone as a tap.
-- He felt it stop and believed it went through, so the end of the buzz counts as his answer too. Only right after a heart, never while an alarm rings.
create function partner_app.on_buzz_end() returns trigger language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; t partner_app.touches; tapped timestamptz;
begin
  select * into l from partner_app.link where owner = new.user_id for update;
  if not found then return new; end if;
  tapped := partner_app.strap_at(new.raw_bytes, null);
  if tapped is null or tapped > now() + interval '1 minute' or tapped < now() - interval '1 hour' then return new; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if not found or t.answered_at is not null or t.delivered_at is null or tapped not between t.delivered_at - interval '5 seconds' and t.delivered_at + interval '22 seconds'
     or exists (select 1 from public.smart_wake_sessions s where s.user_id = l.owner and s.armed_at > now() - interval '1 day' and s.fired_at between tapped - interval '10 minutes' and tapped)
     or exists (select 1 from public.nap_sessions n where n.user_id = l.owner and n.fired_at between tapped - interval '10 minutes' and tapped) then return new; end if;
  update partner_app.touches set answered_at = least(tapped, now()), tap_unix = extract(epoch from tapped)::bigint where id = t.id;
  if l.ping_back and tapped > now() - interval '2 minutes'
     and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'back' and created_at > now() - interval '1 minute')
  then insert into partner_app.pings (partner, kind) values (l.partner, 'back'); end if;
  return new;
exception when others then
  raise warning 'partner buzz end: %', sqlerrm; return new;
end $$;

create trigger partner_buzz_end after insert on public.whoop_events for each row when (new.event_type = 'haptics_terminated' and substr(new.raw_bytes, 15, 8) = '04000102') execute function partner_app.on_buzz_end();

revoke execute on all functions in schema partner_app from public, anon, authenticated, service_role;

-- Part fifteen: his strap buzzes after every double tap while he is not asleep, so a tap with no heart waiting goes to her then too. Until now it stayed behind whenever the sleep read was not sure.
create or replace function partner_app.on_double_tap() returns trigger language plpgsql security definer set search_path = '' as $$
declare l partner_app.link; t partner_app.touches; unix bigint; tapped timestamptz;
begin
  select * into l from partner_app.link where owner = new.user_id for update;
  if not found or (new.event_data->>'is_worn')::boolean is not true then return new; end if;
  unix := (new.event_data->>'strap_unix')::bigint; tapped := to_timestamp(unix);
  if tapped is null or tapped > now() + interval '1 minute' or tapped < now() - interval '1 hour'
     or exists (select 1 from partner_app.touches where tap_unix = unix) or exists (select 1 from partner_app.hellos where tap_unix = unix) then return new; end if;
  select * into t from partner_app.touches where partner = l.partner order by sent_at desc limit 1;
  if t.answered_at is null and t.delivered_at is not null and tapped between t.delivered_at - interval '5 seconds' and t.delivered_at + interval '30 minutes' then
    update partner_app.touches set answered_at = least(tapped, now()), tap_unix = unix where id = t.id;
    if l.ping_back and tapped > now() - interval '2 minutes'
       and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'back' and created_at > now() - interval '1 minute')
    then insert into partner_app.pings (partner, kind) values (l.partner, 'back'); end if;
    return new;
  end if;
  if tapped < now() - interval '2 minutes' or t.answered_at > tapped - interval '1 minute'
     or exists (select 1 from partner_app.hellos h where h.partner = l.partner and h.at > tapped - interval '1 minute')
     or exists (select 1 from public.whoop_events e where e.user_id = l.owner and e.event_type = 'haptic_fired' and e.recorded_at > tapped - interval '16 seconds' and partner_app.strap_at(e.raw_bytes, e.recorded_at) between tapped - interval '15 seconds' and tapped - interval '1 second')
     or exists (select 1 from public.smart_wake_sessions s where s.user_id = l.owner and s.armed_at > now() - interval '1 day' and s.fired_at > tapped - interval '10 minutes')
     or exists (select 1 from public.workout_sessions w where w.user_id = l.owner and w.ended_at is null and w.started_at > now() - interval '4 hours')
     or (select percentile_cont(0.5) within group (order by r.heart_rate) from public.realtime_health r where r.user_id = l.owner and r.recorded_at > now() - interval '2 minutes' and r.heart_rate between 30 and 220) >= 130
     or (partner_app.sleep_now(l.owner)).asleep is not false then return new; end if;
  if l.hello_to = 'nobody' then return new; end if;
  if l.hello_to = 'him' then
    if not exists (select 1 from public.nudges n where n.user_id = l.owner and n.metadata->>'kind' = 'partner_tap' and n.created_at > now() - interval '1 minute') then
      insert into public.nudges (user_id, title, message, deliver_at, priority, channels, status, source, metadata)
        values (l.owner, 'Double tap picked up', 'No heart of hers was waiting, so it stayed with you.', now(), 'visual', array['push'], 'pending', 'health', jsonb_build_object('kind', 'partner_tap', 'no_tablet', 'true'));
    end if;
    return new;
  end if;
  insert into partner_app.hellos (tap_unix, partner, at) values (unix, l.partner, least(tapped, now()));
  if l.ping_hello and exists (select 1 from partner_app.devices d where d.partner = l.partner and d.build >= 7)
     and not exists (select 1 from partner_app.pings where partner = l.partner and kind = 'hello' and created_at > now() - interval '10 minutes')
  then insert into partner_app.pings (partner, kind) values (l.partner, 'hello'); end if;
  return new;
exception when others then
  raise warning 'partner tap back: %', sqlerrm; return new;
end $$;

-- What became of one double tap, for the line on his card: answer, hello, near (within a minute of the one before), kept (right after an alarm, in sport, asleep), or null while the server does not have it.
create function public.partner_tap_fate(p_unix bigint) returns text language sql stable security definer set search_path = '' as $$
  select case
    when exists (select 1 from partner_app.touches t where t.partner = l.partner and (t.tap_unix = p_unix or t.answered_at between to_timestamp(p_unix) - interval '2 seconds' and to_timestamp(p_unix) + interval '2 seconds')) then 'answer'
    when exists (select 1 from partner_app.hellos h where h.partner = l.partner and h.tap_unix = p_unix) then 'hello'
    when not exists (select 1 from public.whoop_events e where e.user_id = l.owner and e.event_type = 'double_tap' and e.recorded_at > to_timestamp(p_unix) - interval '1 minute' and (e.event_data->>'strap_unix')::bigint = p_unix) then null
    when exists (select 1 from partner_app.touches t where t.partner = l.partner and t.answered_at between to_timestamp(p_unix) - interval '1 minute' and to_timestamp(p_unix))
      or exists (select 1 from partner_app.hellos h where h.partner = l.partner and h.at between to_timestamp(p_unix) - interval '1 minute' and to_timestamp(p_unix)) then 'near'
    else 'kept' end
  from partner_app.link l where l.owner = auth.uid() and p_unix > extract(epoch from now() - interval '2 days')
$$;
revoke execute on function public.partner_tap_fate(bigint) from public, anon, service_role;
grant execute on function public.partner_tap_fate(bigint) to authenticated;

revoke execute on all functions in schema partner_app from public, anon, authenticated, service_role;

notify pgrst, 'reload schema';
commit;
