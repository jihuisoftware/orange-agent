import units from '../../../../docs/contracts/pricing-units.v1.json';

export type PriceUnit = keyof typeof units.units;
export type Line = { unit: PriceUnit; quantity: string; rate: string };
export type Estimate = { total: string; fee: string; provider: string };

const maximumAmount = BigInt(units.maximum_amount);
const maximumQuantity = (1n << 64n) - 1n;

function unsigned(value: string, maximum: bigint): bigint {
  if (!/^(0|[1-9][0-9]{0,19})$/.test(value)) throw new Error('请输入不带前导零的非负整数。');
  const parsed = BigInt(value);
  if (parsed > maximum) throw new Error('数值超过支持的范围。');
  return parsed;
}

/** Read-only estimate for a hypothetical accepted delivery. No API or ledger writes. */
export function estimate(lines: Line[], feeBps: string): Estimate {
  const basisPoints = unsigned(feeBps, 10_000n);
  let total = 0n;
  for (const line of lines) {
    const count = unsigned(line.quantity, maximumQuantity);
    const rate = unsigned(line.rate, maximumAmount);
    if (line.unit === 'fixed_image' && count > BigInt(units.units.fixed_image.maximum_per_job)) {
      throw new Error('每个固定规格任务至多交付一张图像。');
    }
    const denominator = BigInt(units.units[line.unit].rate_per);
    total += (count * rate + denominator - 1n) / denominator;
    if (total > maximumAmount) throw new Error('试算总额超过金额上限。');
  }
  const fee = total * basisPoints / 10_000n;
  return { total: total.toString(), fee: fee.toString(), provider: (total - fee).toString() };
}
