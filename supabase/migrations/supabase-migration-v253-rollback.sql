-- v253 rollback: removes the alertness model and the check-in table (drops any ratings stored in it).
DROP FUNCTION IF EXISTS public.energy_read(uuid, date);
DROP FUNCTION IF EXISTS public.alertness_curve(uuid, timestamptz, timestamptz, int);
DROP TABLE IF EXISTS public.felt_checkins;
