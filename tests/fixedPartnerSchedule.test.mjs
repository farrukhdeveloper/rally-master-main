import assert from 'node:assert/strict';
import { test } from 'node:test';
import { fixedPartnerRosterError, generateFixedPartnerRoundSchedule } from '../src/lib/challengeSchedule.ts';

for (const playersPerSide of [8, 10, 12]) {
  test(`${playersPerSide} players per side have complete, conflict-free rounds`, () => {
    const pairs = playersPerSide / 2;
    const schedule = generateFixedPartnerRoundSchedule(pairs, 4, 10, '2026-11-27T07:00:00Z', 1);
    assert.equal(schedule.totalFixtures, pairs * pairs);
    assert.equal(schedule.appearancesPerPlayer, pairs);
    assert.equal(new Set(schedule.fixtures.map(({ pairA, pairB }) => `${pairA}:${pairB}`)).size, pairs * pairs);
    for (const wave of new Set(schedule.fixtures.map((fixture) => fixture.waveNumber))) {
      const fixtures = schedule.fixtures.filter((fixture) => fixture.waveNumber === wave);
      assert.ok(fixtures.length <= 4);
      assert.equal(new Set(fixtures.map((fixture) => fixture.pairA)).size, fixtures.length);
      assert.equal(new Set(fixtures.map((fixture) => fixture.pairB)).size, fixtures.length);
      assert.equal(new Set(fixtures.map((fixture) => fixture.courtNumber)).size, fixtures.length);
    }
  });
}

test('six pairs use nine waves on four courts', () => {
  const schedule = generateFixedPartnerRoundSchedule(6, 4, 10, '2026-11-27T07:00:00Z', 1);
  assert.equal(schedule.waves, 9);
  assert.equal(schedule.estimatedFinish, '2026-11-27T08:30:00.000Z');
});

test('round 2 can follow round 1 with a new pair assignment', () => {
  const first = generateFixedPartnerRoundSchedule(6, 4, 10, '2026-11-27T07:00:00Z', 1);
  const second = generateFixedPartnerRoundSchedule(6, 4, 10, first.estimatedFinish, 2);
  assert.equal(second.fixtures[0].roundNumber, 2);
  assert.equal(second.fixtures[0].scheduledAt, first.estimatedFinish);
  assert.equal(second.estimatedFinish, '2026-11-27T10:00:00.000Z');
});

test('later rounds can follow without changing fixture counts or overlapping', () => {
  let start = '2026-11-27T07:00:00Z';
  for (const round of [1, 2, 3, 4]) {
    const schedule = generateFixedPartnerRoundSchedule(6, 4, 10, start, round);
    assert.equal(schedule.totalFixtures, 36);
    assert.equal(schedule.fixtures[0].roundNumber, round);
    assert.equal(schedule.fixtures[0].scheduledAt, new Date(start).toISOString());
    start = schedule.estimatedFinish;
  }
  assert.equal(start, '2026-11-27T13:00:00.000Z');
});

test('odd, unequal and duplicate rosters are rejected', () => {
  const a = ['a1', 'a2', 'a3', 'a4'];
  const b = ['b1', 'b2', 'b3', 'b4'];
  assert.equal(fixedPartnerRosterError(a, b), null);
  assert.match(fixedPartnerRosterError(a.slice(0, 3), b), /equal even/);
  assert.match(fixedPartnerRosterError(a, b.slice(0, 3)), /equal even/);
  assert.match(fixedPartnerRosterError(a, ['a1', 'b2', 'b3', 'b4']), /only one side/);
});

test('invalid pair and court counts are rejected', () => {
  assert.throws(() => generateFixedPartnerRoundSchedule(0, 4, 10, '2026-11-27T07:00:00Z', 1));
  assert.throws(() => generateFixedPartnerRoundSchedule(17, 4, 10, '2026-11-27T07:00:00Z', 1));
  assert.throws(() => generateFixedPartnerRoundSchedule(6, 0, 10, '2026-11-27T07:00:00Z', 1));
});
