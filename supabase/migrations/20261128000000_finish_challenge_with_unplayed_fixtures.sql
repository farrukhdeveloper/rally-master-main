BEGIN;

ALTER TABLE public.competitions
  ADD COLUMN IF NOT EXISTS manually_finished boolean NOT NULL DEFAULT false;

-- An admin changing the linked session status also changes the challenge status.
-- Automatic fixture updates change the competition first, so they do not count
-- as a manual finish when this session trigger runs.
CREATE OR REPLACE FUNCTION app_private.sync_challenge_status_from_session()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  challenge_id uuid;
  challenge_status text;
  next_status text;
BEGIN
  IF NEW.session_type <> 'group_challenge' OR NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  SELECT id, status INTO challenge_id, challenge_status
  FROM public.competitions WHERE session_id = NEW.id;
  IF challenge_id IS NULL THEN RETURN NEW; END IF;
  next_status := CASE WHEN NEW.status = 'open' THEN 'scheduled' ELSE NEW.status END;
  IF challenge_status IS DISTINCT FROM next_status THEN
    UPDATE public.competitions SET status = next_status,
      manually_finished = NEW.status IN ('completed', 'cancelled'), updated_at = now()
    WHERE id = challenge_id;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS sync_challenge_status_from_session_trigger ON public.sessions;
CREATE TRIGGER sync_challenge_status_from_session_trigger
AFTER UPDATE OF status ON public.sessions
FOR EACH ROW EXECUTE FUNCTION app_private.sync_challenge_status_from_session();

-- A finished challenge may retain fixtures that were never played. Result
-- corrections and fixture removals must not reopen it; adding a new match does.
CREATE OR REPLACE FUNCTION app_private.refresh_competition_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  pending_count integer;
  completed_count integer;
  linked_session uuid;
  target_competition uuid;
  was_manually_finished boolean;
BEGIN
  target_competition := CASE WHEN TG_OP = 'DELETE' THEN OLD.competition_id ELSE NEW.competition_id END;
  SELECT manually_finished INTO was_manually_finished
  FROM public.competitions WHERE id = target_competition;
  IF was_manually_finished AND TG_OP <> 'INSERT' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  SELECT count(*) FILTER (WHERE status = 'scheduled'),
         count(*) FILTER (WHERE status = 'completed')
  INTO pending_count, completed_count
  FROM public.competition_fixtures WHERE competition_id = target_competition;

  UPDATE public.competitions SET
    manually_finished = false,
    status = CASE WHEN pending_count = 0 AND completed_count > 0 THEN 'completed'
                  WHEN completed_count > 0 THEN 'in_progress' ELSE 'scheduled' END,
    updated_at = now()
  WHERE id = target_competition RETURNING session_id INTO linked_session;

  UPDATE public.sessions SET
    status = CASE WHEN pending_count = 0 AND completed_count > 0 THEN 'completed'
                  WHEN completed_count > 0 THEN 'in_progress' ELSE 'open' END
  WHERE id = linked_session;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

-- Reconcile sessions already marked completed or cancelled in Admin Panel.
UPDATE public.competitions challenge SET
  status = CASE WHEN session.status = 'cancelled' THEN 'cancelled' ELSE 'completed' END,
  manually_finished = true,
  updated_at = now()
FROM public.sessions session
WHERE challenge.session_id = session.id
  AND session.session_type = 'group_challenge'
  AND session.status IN ('completed', 'cancelled')
  AND challenge.status IS DISTINCT FROM session.status;

COMMIT;
