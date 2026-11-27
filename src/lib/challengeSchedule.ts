export interface ScheduledSeedPair {
  roundNumber: number;
  waveNumber: number;
  courtNumber: number;
  scheduledAt: string;
  seeds: [number, number];
}

export interface ChallengeScheduleSummary {
  fixtures: ScheduledSeedPair[];
  rounds: number;
  totalFixtures: number;
  estimatedFinish: string;
  appearancesPerPlayer: number;
}

export interface FixedPartnerFixture {
  roundNumber: number;
  waveNumber: number;
  courtNumber: number;
  scheduledAt: string;
  pairA: number;
  pairB: number;
}

export interface FixedPartnerSchedule {
  fixtures: FixedPartnerFixture[];
  waves: number;
  totalFixtures: number;
  estimatedFinish: string;
  appearancesPerPlayer: number;
}

export function fixedPartnerRosterError(rosterA: string[], rosterB: string[]): string | null {
  if (rosterA.length !== rosterB.length || rosterA.length < 2 || rosterA.length > 32 || rosterA.length % 2 !== 0) {
    return 'Both sides need equal even rosters of 2 to 32 players.';
  }
  if (new Set([...rosterA, ...rosterB]).size !== rosterA.length + rosterB.length) {
    return 'Each player can appear on only one side.';
  }
  return null;
}

export function generateFixedPartnerRoundSchedule(
  pairCount: number,
  courtCount: number,
  fixtureMinutes: number,
  startAt: string,
  roundNumber: number,
): FixedPartnerSchedule {
  if (!Number.isInteger(roundNumber) || roundNumber < 1) throw new Error('Round number must be positive.');
  if (!Number.isInteger(pairCount) || pairCount < 1 || pairCount > 16) throw new Error('Each side needs 1 to 16 complete pairs.');
  if (!Number.isInteger(courtCount) || courtCount < 1 || courtCount > 32) throw new Error('Choose 1 to 32 courts.');
  if (!Number.isInteger(fixtureMinutes) || fixtureMinutes < 1) throw new Error('Fixture duration must be positive.');
  const start = new Date(startAt);
  if (Number.isNaN(start.getTime())) throw new Error('A valid round start time is required.');

  const waves: Array<Array<[number, number]>> = [];
  if (pairCount === 6 && courtCount === 4) {
    // Two adjacent cyclic matchings form a 12-edge cycle. Three four-game
    // waves cover that cycle without either pair playing twice in a wave.
    for (let offset = 0; offset < 6; offset += 2) {
      for (let color = 0; color < 3; color++) {
        const wave: Array<[number, number]> = [];
        for (let a = 0; a < 6; a++) {
          if (a % 3 === color) wave.push([a + 1, (a + offset) % 6 + 1]);
          if ((a + 2) % 3 === color) wave.push([a + 1, (a + offset + 1) % 6 + 1]);
        }
        waves.push(wave);
      }
    }
  } else {
    const remaining = new Set<string>();
    for (let a = 1; a <= pairCount; a++) for (let b = 1; b <= pairCount; b++) remaining.add(`${a}:${b}`);
    while (remaining.size) {
      const usedA = new Set<number>();
      const usedB = new Set<number>();
      const wave: Array<[number, number]> = [];
      // Start with the most constrained pair and take a maximum-size matching.
      const candidates = [...remaining].map((key) => key.split(':').map(Number) as [number, number]);
      const degreeA = (a: number) => candidates.filter((edge) => edge[0] === a).length;
      const degreeB = (b: number) => candidates.filter((edge) => edge[1] === b).length;
      candidates.sort((x, y) => degreeA(y[0]) + degreeB(y[1]) - degreeA(x[0]) - degreeB(x[1]) || x[0] - y[0] || x[1] - y[1]);
      for (const [a, b] of candidates) {
        if (wave.length === courtCount) break;
        if (usedA.has(a) || usedB.has(b)) continue;
        wave.push([a, b]); usedA.add(a); usedB.add(b);
      }
      for (const [a, b] of wave) remaining.delete(`${a}:${b}`);
      waves.push(wave);
    }
  }

  const fixtures = waves.flatMap((wave, waveIndex) => wave.map(([pairA, pairB], courtIndex) => ({
    roundNumber,
    waveNumber: waveIndex + 1,
    courtNumber: courtIndex + 1,
    scheduledAt: new Date(start.getTime() + waveIndex * fixtureMinutes * 60_000).toISOString(),
    pairA,
    pairB,
  })));
  return {
    fixtures,
    waves: waves.length,
    totalFixtures: fixtures.length,
    estimatedFinish: new Date(start.getTime() + waves.length * fixtureMinutes * 60_000).toISOString(),
    appearancesPerPlayer: pairCount,
  };
}

function localDateTime(date: string, time: string) {
  return new Date(`${date}T${time.length === 5 ? `${time}:00` : time}`);
}

export function generateSeededChallengeSchedule(
  rosterSize: number,
  courtCount: number,
  fixtureMinutes: number,
  date: string,
  startTime: string,
): ChallengeScheduleSummary {
  if (rosterSize < 2) throw new Error('Each group needs at least two seeded players.');
  if (courtCount < 1 || fixtureMinutes < 1) throw new Error('Court count and fixture duration must be positive.');

  const rotation: Array<number | null> = Array.from({ length: rosterSize }, (_, index) => index + 1);
  if (rotation.length % 2 === 1) rotation.push(null);

  const rounds: Array<Array<[number, number]>> = [];
  for (let round = 0; round < rotation.length - 1; round++) {
    const pairs: Array<[number, number]> = [];
    for (let index = 0; index < rotation.length / 2; index++) {
      const first = rotation[index];
      const second = rotation[rotation.length - 1 - index];
      if (first !== null && second !== null) pairs.push(first < second ? [first, second] : [second, first]);
    }
    rounds.push(pairs);
    rotation.splice(1, 0, rotation.pop()!);
  }

  const start = localDateTime(date, startTime);
  const fixtures: ScheduledSeedPair[] = [];
  let elapsedWaves = 0;
  rounds.forEach((pairs, roundIndex) => {
    pairs.forEach((seeds, fixtureIndex) => {
      const waveIndex = Math.floor(fixtureIndex / courtCount);
      fixtures.push({
        roundNumber: roundIndex + 1,
        waveNumber: waveIndex + 1,
        courtNumber: (fixtureIndex % courtCount) + 1,
        scheduledAt: new Date(start.getTime() + (elapsedWaves + waveIndex) * fixtureMinutes * 60_000).toISOString(),
        seeds,
      });
    });
    elapsedWaves += Math.ceil(pairs.length / courtCount);
  });

  return {
    fixtures,
    rounds: rounds.length,
    totalFixtures: fixtures.length,
    estimatedFinish: new Date(start.getTime() + elapsedWaves * fixtureMinutes * 60_000).toISOString(),
    appearancesPerPlayer: rosterSize - 1,
  };
}
