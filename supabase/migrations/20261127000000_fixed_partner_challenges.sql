BEGIN;

ALTER TABLE public.competitions
  ADD COLUMN IF NOT EXISTS schedule_format text NOT NULL DEFAULT 'seeded_rotation'
  CHECK (schedule_format IN ('seeded_rotation', 'fixed_partners'));

CREATE TABLE IF NOT EXISTS public.competition_round_pairs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  competition_id uuid NOT NULL REFERENCES public.competitions(id) ON DELETE CASCADE,
  round_number integer NOT NULL CHECK (round_number IN (1, 2)),
  side text NOT NULL CHECK (side IN ('A', 'B')),
  pair_number integer NOT NULL CHECK (pair_number > 0),
  player_1 uuid NOT NULL REFERENCES public.profiles(id),
  player_2 uuid NOT NULL REFERENCES public.profiles(id),
  CHECK (player_1 <> player_2),
  UNIQUE (competition_id, round_number, side, pair_number)
);
CREATE INDEX IF NOT EXISTS competition_round_pairs_competition_idx
  ON public.competition_round_pairs (competition_id, round_number);
ALTER TABLE public.competition_round_pairs ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.competition_round_pairs TO authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.competition_round_pairs FROM authenticated, anon;
DROP POLICY IF EXISTS "Authenticated users can view challenge pairs" ON public.competition_round_pairs;
CREATE POLICY "Authenticated users can view challenge pairs"
  ON public.competition_round_pairs FOR SELECT TO authenticated USING (true);

CREATE OR REPLACE FUNCTION public.save_fixed_partner_round(
  target_competition_id uuid,
  target_round integer,
  round_start timestamptz,
  pairings_a jsonb,
  pairings_b jsonb,
  fixture_schedule jsonb
)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  challenge public.competitions%ROWTYPE;
  side_a_id uuid;
  side_b_id uuid;
  roster_count integer;
  pair_count integer;
  side_label text;
  pairs jsonb;
  pair_item jsonb;
  player_one uuid;
  player_two uuid;
  seen_players uuid[];
  pair_index integer;
  fixture_item jsonb;
  pair_a integer;
  pair_b integer;
  wave_no integer;
  court_no integer;
  seen_matchups text[] := ARRAY[]::text[];
  seen_wave_pairs text[] := ARRAY[]::text[];
  seen_wave_courts text[] := ARRAY[]::text[];
  new_fixture_id uuid;
  next_finish timestamptz;
BEGIN
  SELECT * INTO challenge FROM public.competitions
  WHERE id = target_competition_id AND competition_type = 'group_challenge'
  FOR UPDATE;
  IF NOT FOUND OR challenge.schedule_format <> 'fixed_partners' THEN
    RAISE EXCEPTION 'Fixed-partner challenge not found';
  END IF;
  IF NOT app_private.can_manage_competition(target_competition_id) THEN
    RAISE EXCEPTION 'Only the organiser can schedule this round';
  END IF;
  IF target_round NOT IN (1, 2) OR round_start IS NULL THEN
    RAISE EXCEPTION 'Choose round 1 or 2 and a valid start time';
  END IF;
  IF target_round = 2 AND NOT EXISTS (
    SELECT 1 FROM public.competition_fixtures
    WHERE competition_id = target_competition_id AND round_number = 1 AND NOT is_extra
  ) THEN RAISE EXCEPTION 'Schedule round 1 first'; END IF;
  IF target_round = 1 AND EXISTS (
    SELECT 1 FROM public.competition_fixtures
    WHERE competition_id = target_competition_id AND round_number = 2 AND NOT is_extra
  ) THEN RAISE EXCEPTION 'Round 1 cannot change after round 2 is scheduled'; END IF;
  IF EXISTS (
    SELECT 1 FROM public.competition_fixtures
    WHERE competition_id = target_competition_id AND round_number = target_round
      AND NOT is_extra AND (status <> 'scheduled' OR match_id IS NOT NULL)
  ) THEN RAISE EXCEPTION 'This round is locked after a result is recorded'; END IF;

  SELECT id INTO side_a_id FROM public.competition_groups
  WHERE competition_id = target_competition_id AND side = 'A';
  SELECT id INTO side_b_id FROM public.competition_groups
  WHERE competition_id = target_competition_id AND side = 'B';
  SELECT count(*) INTO roster_count FROM public.competition_rosters
  WHERE competition_group_id = side_a_id;
  IF side_a_id IS NULL OR side_b_id IS NULL OR roster_count < 2
    OR roster_count > 32 OR roster_count % 2 <> 0
    OR (SELECT count(*) FROM public.competition_rosters WHERE competition_group_id = side_b_id) <> roster_count THEN
    RAISE EXCEPTION 'Both sides need equal even rosters of 2 to 32 players';
  END IF;
  pair_count := roster_count / 2;
  IF jsonb_typeof(pairings_a) IS DISTINCT FROM 'array' OR jsonb_array_length(pairings_a) <> pair_count
    OR jsonb_typeof(pairings_b) IS DISTINCT FROM 'array' OR jsonb_array_length(pairings_b) <> pair_count THEN
    RAISE EXCEPTION 'Every player needs exactly one partner on each side';
  END IF;
  IF jsonb_typeof(fixture_schedule) IS DISTINCT FROM 'array'
    OR jsonb_array_length(fixture_schedule) <> pair_count * pair_count THEN
    RAISE EXCEPTION 'The round needs one game for every opposing pair combination';
  END IF;
  IF target_round = 2 AND round_start < (
    SELECT max(scheduled_at) + make_interval(mins => challenge.fixture_minutes)
    FROM public.competition_fixtures
    WHERE competition_id = target_competition_id AND round_number = 1 AND NOT is_extra
  ) THEN RAISE EXCEPTION 'Round 2 cannot overlap round 1'; END IF;

  -- Validate every player and fixture before changing an existing round.
  FOR side_label IN SELECT unnest(ARRAY['A', 'B']) LOOP
    pairs := CASE WHEN side_label = 'A' THEN pairings_a ELSE pairings_b END;
    seen_players := ARRAY[]::uuid[];
    FOR pair_index IN 0..pair_count - 1 LOOP
      pair_item := pairs->pair_index;
      IF jsonb_typeof(pair_item) IS DISTINCT FROM 'array' OR jsonb_array_length(pair_item) <> 2 THEN
        RAISE EXCEPTION 'Each pair needs exactly two players';
      END IF;
      player_one := (pair_item->>0)::uuid;
      player_two := (pair_item->>1)::uuid;
      IF player_one IS NULL OR player_two IS NULL OR player_one = player_two
        OR player_one = ANY(seen_players) OR player_two = ANY(seen_players) THEN
        RAISE EXCEPTION 'A player can appear only once per round';
      END IF;
      IF NOT EXISTS (SELECT 1 FROM public.competition_rosters
        WHERE competition_id = target_competition_id
          AND competition_group_id = CASE WHEN side_label = 'A' THEN side_a_id ELSE side_b_id END
          AND player_id = player_one)
        OR NOT EXISTS (SELECT 1 FROM public.competition_rosters
        WHERE competition_id = target_competition_id
          AND competition_group_id = CASE WHEN side_label = 'A' THEN side_a_id ELSE side_b_id END
          AND player_id = player_two) THEN
        RAISE EXCEPTION 'Pairs must use players from their own challenge side';
      END IF;
      seen_players := array_append(array_append(seen_players, player_one), player_two);
    END LOOP;
  END LOOP;

  FOR fixture_item IN SELECT value FROM jsonb_array_elements(fixture_schedule) LOOP
    pair_a := (fixture_item->>'pair_a')::integer;
    pair_b := (fixture_item->>'pair_b')::integer;
    wave_no := (fixture_item->>'wave_number')::integer;
    court_no := (fixture_item->>'court_number')::integer;
    IF pair_a IS NULL OR pair_b IS NULL OR wave_no IS NULL OR court_no IS NULL
      OR pair_a NOT BETWEEN 1 AND pair_count OR pair_b NOT BETWEEN 1 AND pair_count
      OR wave_no NOT BETWEEN 1 AND pair_count * pair_count
      OR court_no NOT BETWEEN 1 AND challenge.court_count THEN
      RAISE EXCEPTION 'Fixture references an invalid pair, wave, or court';
    END IF;
    IF (pair_a || ':' || pair_b) = ANY(seen_matchups)
      OR (wave_no || ':A:' || pair_a) = ANY(seen_wave_pairs)
      OR (wave_no || ':B:' || pair_b) = ANY(seen_wave_pairs)
      OR (wave_no || ':' || court_no) = ANY(seen_wave_courts) THEN
      RAISE EXCEPTION 'Duplicate matchup or simultaneous pair/court assignment';
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.competition_fixtures extra
      WHERE extra.competition_id = target_competition_id AND extra.is_extra
        AND extra.court_number = court_no
        AND extra.scheduled_at < round_start + make_interval(mins => wave_no * challenge.fixture_minutes)
        AND extra.scheduled_at + make_interval(mins => challenge.fixture_minutes)
            > round_start + make_interval(mins => (wave_no - 1) * challenge.fixture_minutes)
    ) THEN RAISE EXCEPTION 'A scheduled extra match already uses this court'; END IF;
    IF EXISTS (
      SELECT 1 FROM public.competition_fixtures extra
      JOIN public.competition_fixture_players extra_player ON extra_player.fixture_id = extra.id
      WHERE extra.competition_id = target_competition_id AND extra.is_extra
        AND extra.scheduled_at < round_start + make_interval(mins => wave_no * challenge.fixture_minutes)
        AND extra.scheduled_at + make_interval(mins => challenge.fixture_minutes)
            > round_start + make_interval(mins => (wave_no - 1) * challenge.fixture_minutes)
        AND extra_player.player_id = ANY(ARRAY[
          (pairings_a->(pair_a - 1)->>0)::uuid, (pairings_a->(pair_a - 1)->>1)::uuid,
          (pairings_b->(pair_b - 1)->>0)::uuid, (pairings_b->(pair_b - 1)->>1)::uuid
        ])
    ) THEN RAISE EXCEPTION 'A player already has an extra match at this time'; END IF;
    seen_matchups := array_append(seen_matchups, pair_a || ':' || pair_b);
    seen_wave_pairs := array_append(array_append(seen_wave_pairs, wave_no || ':A:' || pair_a), wave_no || ':B:' || pair_b);
    seen_wave_courts := array_append(seen_wave_courts, wave_no || ':' || court_no);
  END LOOP;

  DELETE FROM public.competition_fixtures
  WHERE competition_id = target_competition_id AND round_number = target_round AND NOT is_extra;
  DELETE FROM public.competition_round_pairs
  WHERE competition_id = target_competition_id AND round_number = target_round;

  FOR side_label IN SELECT unnest(ARRAY['A', 'B']) LOOP
    pairs := CASE WHEN side_label = 'A' THEN pairings_a ELSE pairings_b END;
    FOR pair_index IN 0..pair_count - 1 LOOP
      pair_item := pairs->pair_index;
      INSERT INTO public.competition_round_pairs (
        competition_id, round_number, side, pair_number, player_1, player_2
      ) VALUES (
        target_competition_id, target_round, side_label, pair_index + 1,
        (pair_item->>0)::uuid, (pair_item->>1)::uuid
      );
    END LOOP;
  END LOOP;

  FOR fixture_item IN SELECT value FROM jsonb_array_elements(fixture_schedule) LOOP
    pair_a := (fixture_item->>'pair_a')::integer;
    pair_b := (fixture_item->>'pair_b')::integer;
    wave_no := (fixture_item->>'wave_number')::integer;
    court_no := (fixture_item->>'court_number')::integer;
    INSERT INTO public.competition_fixtures (
      competition_id, round_number, wave_number, court_number, scheduled_at, status
    ) VALUES (
      target_competition_id, target_round, wave_no, court_no,
      round_start + make_interval(mins => (wave_no - 1) * challenge.fixture_minutes), 'scheduled'
    ) RETURNING id INTO new_fixture_id;

    INSERT INTO public.competition_fixture_players (fixture_id, side, player_id, seed_number, team_position)
    SELECT new_fixture_id, pair_row.side, roster.player_id, roster.seed_number, member.position
    FROM public.competition_round_pairs pair_row
    CROSS JOIN LATERAL (VALUES (pair_row.player_1, 1), (pair_row.player_2, 2)) AS member(player_id, position)
    JOIN public.competition_rosters roster ON roster.competition_id = target_competition_id AND roster.player_id = member.player_id
    WHERE pair_row.competition_id = target_competition_id AND pair_row.round_number = target_round
      AND ((pair_row.side = 'A' AND pair_row.pair_number = pair_a)
        OR (pair_row.side = 'B' AND pair_row.pair_number = pair_b));
  END LOOP;

  SELECT max(scheduled_at) + make_interval(mins => challenge.fixture_minutes)
  INTO next_finish FROM public.competition_fixtures
  WHERE competition_id = target_competition_id;
  UPDATE public.sessions SET end_time = next_finish::time WHERE id = challenge.session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.save_fixed_partner_round(uuid, integer, timestamptz, jsonb, jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_fixed_partner_round(uuid, integer, timestamptz, jsonb, jsonb, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.create_fixed_partner_challenge(
  challenge_title text,
  challenge_environment text,
  challenge_date date,
  challenge_time time,
  challenge_venue text,
  challenge_courts integer,
  challenge_fixture_minutes integer,
  team_name_a text,
  team_name_b text,
  player_ids_a uuid[],
  player_ids_b uuid[],
  round_start timestamptz,
  pairings_a jsonb,
  pairings_b jsonb,
  fixture_schedule jsonb
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  new_competition_id uuid;
  side_a_id uuid;
  side_b_id uuid;
  chosen_count integer;
BEGIN
  IF NOT app_private.is_admin_user() THEN RAISE EXCEPTION 'Only admins can create challenges'; END IF;
  IF challenge_environment NOT IN ('dev', 'prod') OR challenge_date IS NULL OR challenge_time IS NULL
    OR NULLIF(trim(challenge_venue), '') IS NULL
    OR NULLIF(trim(team_name_a), '') IS NULL OR NULLIF(trim(team_name_b), '') IS NULL
    OR lower(trim(team_name_a)) = lower(trim(team_name_b))
    OR challenge_courts NOT BETWEEN 1 AND 32 OR challenge_fixture_minutes < 1 THEN
    RAISE EXCEPTION 'Complete the challenge details and use 1 to 32 courts';
  END IF;
  IF player_ids_a IS NULL OR player_ids_b IS NULL
    OR cardinality(player_ids_a) <> cardinality(player_ids_b)
    OR cardinality(player_ids_a) NOT BETWEEN 2 AND 32 OR cardinality(player_ids_a) % 2 <> 0 THEN
    RAISE EXCEPTION 'Both sides need equal even rosters of 2 to 32 players';
  END IF;
  SELECT count(DISTINCT chosen.id) INTO chosen_count
  FROM unnest(player_ids_a || player_ids_b) AS chosen(id);
  IF chosen_count <> cardinality(player_ids_a) + cardinality(player_ids_b)
    OR (SELECT count(*) FROM public.profiles
      WHERE id = ANY(player_ids_a || player_ids_b) AND environment = challenge_environment) <> chosen_count THEN
    RAISE EXCEPTION 'Each player must be unique and in the selected environment';
  END IF;

  INSERT INTO public.competitions (
    competition_type, schedule_format, title, environment, event_date, start_time,
    venue, court_count, fixture_minutes, counts_for_rankings, status, created_by
  ) VALUES (
    'group_challenge', 'fixed_partners', trim(challenge_title), challenge_environment,
    challenge_date, challenge_time, trim(challenge_venue), challenge_courts,
    challenge_fixture_minutes, true, 'scheduled', auth.uid()
  ) RETURNING id INTO new_competition_id;

  INSERT INTO public.competition_groups (competition_id, group_id, side, team_name)
  VALUES (new_competition_id, NULL, 'A', trim(team_name_a)) RETURNING id INTO side_a_id;
  INSERT INTO public.competition_groups (competition_id, group_id, side, team_name)
  VALUES (new_competition_id, NULL, 'B', trim(team_name_b)) RETURNING id INTO side_b_id;
  INSERT INTO public.competition_rosters (competition_id, competition_group_id, player_id, seed_number)
  SELECT new_competition_id, side_a_id, seeded.id, seeded.seed::integer
  FROM unnest(player_ids_a) WITH ORDINALITY AS seeded(id, seed);
  INSERT INTO public.competition_rosters (competition_id, competition_group_id, player_id, seed_number)
  SELECT new_competition_id, side_b_id, seeded.id, seeded.seed::integer
  FROM unnest(player_ids_b) WITH ORDINALITY AS seeded(id, seed);

  PERFORM public.save_fixed_partner_round(
    new_competition_id, 1, round_start, pairings_a, pairings_b, fixture_schedule
  );
  RETURN new_competition_id;
END;
$$;

REVOKE ALL ON FUNCTION public.create_fixed_partner_challenge(text, text, date, time, text, integer, integer, text, text, uuid[], uuid[], timestamptz, jsonb, jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_fixed_partner_challenge(text, text, date, time, text, integer, integer, text, text, uuid[], uuid[], timestamptz, jsonb, jsonb, jsonb) TO authenticated;

COMMIT;
