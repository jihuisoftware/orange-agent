import { useState } from 'react';
import { Card, Descriptions, Input, Space } from 'antd';
import type { ModelDraft, PriceDraft } from '../api/contracts';
import { estimate, type Estimate, type Line } from '../pricing/estimate';

function Quantity({ label, value, change }: { label: string; value: string; change: (v: string) => void }) {
  return <label>{label}<Input inputMode="numeric" maxLength={20} value={value} onChange={e => change(e.target.value)}/></label>;
}

function Breakdown({ lines, fee, invalid }: { lines: Line[]; fee: string; invalid?: string }) {
  if (!fee || lines.some(line => line.quantity === '' || line.rate === '')) return null;
  let result: Estimate;
  try {
    if (invalid) throw new Error(invalid);
    result = estimate(lines, fee);
  } catch (error) {
    return <p role="alert">{error instanceof Error ? error.message : '无法计算金额。'}</p>;
  }
  return <div aria-live="polite"><Descriptions title="试算结果（微积分）" items={[
    { key: 'total', label: '用户费用', children: <output aria-label="试算用户费用">{result.total}</output> },
    { key: 'fee', label: '平台服务费', children: <output aria-label="试算平台服务费">{result.fee}</output> },
    { key: 'provider', label: '提供方份额', children: <output aria-label="试算提供方份额">{result.provider}</output> },
  ]}/></div>;
}

export function DraftEstimate({ draft }: { draft: PriceDraft }) {
  const [input, setInput] = useState('');
  const [output, setOutput] = useState('');
  const [duration, setDuration] = useState('');
  const terms = draft.terms;
  const text = 'input_price' in terms;
  const lines: Line[] = text
    ? [{unit:'input_tokens', quantity:input, rate:terms.input_price}, {unit:'output_tokens', quantity:output, rate:terms.output_price}]
    : [{unit:'decoded_milliseconds', quantity:duration, rate:terms.price_per_minute}];
  let invalid: string | undefined;
  if (text && /^[0-9]{1,20}$/.test(output) && BigInt(output) > BigInt(terms.output_limit)) {
    invalid = '输出单位超过此价格版本的上限。';
  }
  if (!text && /^[0-9]{1,20}$/.test(duration) && (BigInt(duration) < 1n || BigInt(duration) > 600000n)) {
    invalid = '转写支持 1 至 600000 毫秒的已解码音频。';
  }
  return <Card size="small" title="按此版本试算"><Space wrap>
    {text ? <><Quantity label="输入单位" value={input} change={setInput}/>
      <Quantity label="输出单位" value={output} change={setOutput}/></>
      : <Quantity label="已解码时长（毫秒）" value={duration} change={setDuration}/>}
    </Space><Breakdown lines={lines} fee={String(terms.fee_bps)} invalid={invalid}/></Card>;
}

export function FixedImageEstimate({ draft }: { draft: ModelDraft }) {
  const [rate, setRate] = useState('');
  const [fee, setFee] = useState('');
  const spec = draft.manifest.interface;
  if (spec.modality !== 'image' || spec.output !== 'png' || spec.width !== 1024 || spec.height !== 1024 || spec.steps !== 25) return null;
  return <Card title="固定图像计价试算">
    <p>按此版本成功交付一张 1024 × 1024 图像估算。试算仅在本页显示。</p>
    <Space wrap><Quantity label="每张拟定价格（微积分）" value={rate} change={setRate}/>
      <Quantity label="拟定平台费率（基点）" value={fee} change={setFee}/></Space>
    <Breakdown lines={[{unit:'fixed_image', quantity:'1', rate}]} fee={fee}/>
  </Card>;
}
