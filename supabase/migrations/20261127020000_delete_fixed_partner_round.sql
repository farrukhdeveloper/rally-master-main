-- Delete only the latest additional fixed-partner round. Keep round 1 and extra matches.
CREATE OR REPLACE FUNCTION public.delete_fixed_partner_round(
  target_competition_id uuid,
  target_round integer
)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  challenge public.competitions%ROWTYPE;
  latest_round integer;
  remaining_pending integer;
  remaining_completed integer;
  next_finish timestamptz;
  next_status text;
  linked_match_ids uuid[];
BEGIN
  SELECT * INTO challenge FROM public.competitions
  WHERE id = target_competition_id AND competition_type = 'group_challenge'
  FOR UPDATE;
  IF NOT FOUND OR challenge.schedule_format <> 'fixed_partners' THEN
    RAISE EXCEPTION 'Fixed-partner challenge not found';
  END IF;
  IF NOT app_private.can_manage_competition(target_competition_id) THEN
    RAISE EXCEPTION 'Only the organiser can delete a round' USING ERRCODE = '42501';
  END IF;
  SELECT max(round_number) INTO latest_round FROM public.competition_round_pairs
  WHERE competition_id = target_competition_id;
  IF target_round IS NULL OR target_round < 2 OR target_round IS DISTINCT FROM latest_round THEN
    RAISE EXCEPTION 'Only the latest additional round can be deleted';
  END IF;

  SELECT array_agg(match_id) INTO linked_match_ids FROM public.competition_fixtures
  WHERE competition_id = target_competition_id AND round_number = target_round
    AND NOT is_extra AND match_id IS NOT NULL;
  DELETE FROM public.competition_fixtures
  WHERE competition_id = target_competition_id AND round_number = target_round AND NOT is_extra;
  DELETE FROM public.matches WHERE id = ANY(linked_match_ids);
  DELETE FROM public.competition_round_pairs
  WHERE competition_id = target_competition_id AND round_number = target_round;

  SELECT count(*) FILTER (WHERE status = 'scheduled'),
         count(*) FILTER (WHERE status = 'completed'),
         max(scheduled_at) + make_interval(mins => challenge.fixture_minutes)
  INTO remaining_pending, remaining_completed, next_finish
  FROM public.competition_fixtures WHERE competition_id = target_competition_id;
  next_status := CASE WHEN remaining_pending = 0 AND remaining_completed > 0 THEN 'completed'
                      WHEN remaining_completed > 0 THEN 'in_progress' ELSE 'scheduled' END;
  UPDATE public.competitions SET status = next_status, updated_at = now()
  WHERE id = target_competition_id;
  UPDATE public.sessions SET status = CASE WHEN next_status = 'scheduled' THEN 'open' ELSE next_status END,
    end_time = COALESCE(next_finish::time, challenge.start_time)
  WHERE id = challenge.session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.delete_fixed_partner_round(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_fixed_partner_round(uuid, integer) TO authenticated;
