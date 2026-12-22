import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { basename } from 'node:path';
import { expect, it } from 'vitest';
import examples from '../../../docs/contracts/pricing-unit-examples.v1.json';
import snapshot from '../../../docs/contracts/pricing-units.snapshot.json';
import { estimate, type PriceUnit } from '../src/pricing/estimate';

it('uses the exact price dictionary and vectors exported from the server', () => {
  expect(snapshot.source).toMatch(/^[a-f0-9]{40}$/);
  for (const [source, expected] of Object.entries(snapshot.sha256)) {
    const bytes = readFileSync(new URL('../../../docs/contracts/'+basename(source), import.meta.url));
    expect(createHash('sha256').update(bytes).digest('hex')).toBe(expected);
  }
});
for (const row of examples) {
  it(row.name, () => {
    const run = () => estimate(row.lines.map(([unit, quantity, rate]) => ({ unit:unit as PriceUnit, quantity, rate })), String(row.fee_bps));
    if (!row.expected) { expect(run).toThrow(); return; }
    const [total, fee, provider] = row.expected;
    expect(run()).toEqual({total, fee, provider});
  });
}
