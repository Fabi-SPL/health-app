-- Takes v266 back. location_log holds his history: copy it first if it has rows. user_location stays as it is.
drop function if exists public.report_location(jsonb);
drop table if exists public.location_log;
notify pgrst, 'reload schema';
