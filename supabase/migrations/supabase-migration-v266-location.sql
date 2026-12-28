-- v266: where he is, saved by Keled Health on his own server.
-- location_log keeps every report, user_location keeps the newest one (weather and Juno read that row).
-- keled-home on his PC reads kind left/back and switches lamps, TV and Sonos.

create table if not exists public.location_log (
  user_id     uuid not null references auth.users(id) on delete cascade,
  at          timestamptz not null,
  kind        text not null check (kind in ('left', 'back', 'move', 'arrive', 'depart')),
  latitude    double precision check (latitude between -90 and 90),
  longitude   double precision check (longitude between -180 and 180),
  accuracy_m  real check (accuracy_m >= 0),
  city        text,
  received_at timestamptz not null default now(),
  primary key (user_id, at, kind),
  check ((latitude is null) = (longitude is null)),
  check (latitude is not null or kind in ('left', 'back'))
);

alter table public.location_log enable row level security;
drop policy if exists location_log_own on public.location_log;
create policy location_log_own on public.location_log
  for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
revoke all on public.location_log from public, anon;
revoke all on public.user_location from public, anon;

-- One broken point is skipped and counted, never raised: an error would hold the phone's whole queue forever.
create or replace function public.report_location(p_points jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_user   uuid := auth.uid();
  p        jsonb;
  v_at     timestamptz;
  v_lat    double precision;
  v_lon    double precision;
  v_acc    real;
  v_city   text;
  v_new    integer := 0;
  v_seen   integer := 0;
  v_skip   integer := 0;
  v_rows   integer;
begin
  if v_user is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;
  if p_points is null or jsonb_typeof(p_points) <> 'array' then
    return jsonb_build_object('saved', 0, 'known', 0, 'skipped', 0);
  end if;

  for p in select value from jsonb_array_elements(p_points) limit 500 loop
    begin
      v_at := to_timestamp((p ->> 'at')::double precision / 1000);
      if v_at is null or v_at > now() + interval '5 minutes' or v_at < now() - interval '60 days' then
        v_skip := v_skip + 1;
        continue;
      end if;
      v_lat := (p ->> 'lat')::double precision;
      v_lon := (p ->> 'lon')::double precision;
      v_acc := (p ->> 'acc')::real;
      v_city := nullif(left(btrim(p ->> 'city'), 120), '');

      insert into public.location_log (user_id, at, kind, latitude, longitude, accuracy_m, city)
      values (v_user, v_at, p ->> 'kind', v_lat, v_lon, v_acc, v_city)
      on conflict (user_id, at, kind) do nothing;
      get diagnostics v_rows = row_count;
      v_new := v_new + v_rows;
      v_seen := v_seen + 1 - v_rows;

      if v_lat is not null then
        insert into public.user_location as u (user_id, latitude, longitude, accuracy_m, city, source, updated_at)
        values (v_user, v_lat, v_lon, v_acc, v_city, 'geolocation', v_at)
        on conflict (user_id) do update set
          latitude = excluded.latitude,
          longitude = excluded.longitude,
          accuracy_m = excluded.accuracy_m,
          -- No name came along: the old one still holds within 3 km, further away nobody knows.
          city = coalesce(excluded.city, case when sqrt(
                   power((excluded.latitude - u.latitude) * 111.2, 2) +
                   power((excluded.longitude - u.longitude) * 111.2 * cos(radians(excluded.latitude)), 2)) < 3
                 then u.city end),
          source = excluded.source,
          updated_at = excluded.updated_at
        where u.updated_at is null or u.updated_at < excluded.updated_at;
      end if;
    exception when data_exception or integrity_constraint_violation then
      v_skip := v_skip + 1;
    end;
  end loop;
  return jsonb_build_object('saved', v_new, 'known', v_seen, 'skipped', v_skip);
end;
$$;

revoke all on function public.report_location(jsonb) from public, anon;
grant execute on function public.report_location(jsonb) to authenticated;

notify pgrst, 'reload schema';
