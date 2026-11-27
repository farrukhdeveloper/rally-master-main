BEGIN;

ALTER TABLE public.competition_round_pairs DROP CONSTRAINT IF EXISTS competition_round_pairs_round_number_check;
ALTER TABLE public.competition_round_pairs ADD CONSTRAINT competition_round_pairs_round_number_check CHECK (round_number > 0);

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
  IF target_round < 1 OR round_start IS NULL THEN
    RAISE EXCEPTION 'Choose a positive round number and a valid start time';
  END IF;
  IF target_round > 1 AND NOT EXISTS (
    SELECT 1 FROM public.competition_fixtures
    WHERE competition_id = target_competition_id AND round_number = target_round - 1 AND NOT is_extra
  ) THEN RAISE EXCEPTION 'Schedule the previous round first'; END IF;
  IF EXISTS (
    SELECT 1 FROM public.competition_fixtures
    WHERE competition_id = target_competition_id AND round_number > target_round AND NOT is_extra
  ) THEN RAISE EXCEPTION 'Only the latest round can be regenerated'; END IF;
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
  IF target_round > 1 AND round_start < (
    SELECT max(scheduled_at) + make_interval(mins => challenge.fixture_minutes)
    FROM public.competition_fixtures
    WHERE competition_id = target_competition_id AND round_number = target_round - 1 AND NOT is_extra
  ) THEN RAISE EXCEPTION 'A round cannot overlap the previous round'; END IF;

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


COMMIT;
