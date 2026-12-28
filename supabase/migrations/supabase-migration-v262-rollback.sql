-- Takes v262 out again: her functions, tables and roles go, and the functions it closed open again. Her link, codes and hearts go with it.
begin;
set local lock_timeout = '2s';

drop trigger partner_tap_back on public.whoop_events;
drop trigger partner_buzz_end on public.whoop_events;
do $$ declare f text; begin for f in select fn from partner_app.closed loop execute format('grant execute on function %s to public', f); end loop; end $$;
drop function public.partner_touch(text), public.partner_now(), public.partner_next_touch(), public.partner_touch_delivered(uuid), public.partner_settings(jsonb), public.partner_day(), public.partner_tap_fate(bigint),
  public.partner_call(text, text, jsonb), public.partner_pings_due(), public.partner_ping_done(uuid, text, text);
drop schema partner_app cascade;
revoke partner, partner_door, partner_ping from authenticator;
drop role partner;
drop role partner_door;
drop role partner_ping;

notify pgrst, 'reload schema';
commit;
