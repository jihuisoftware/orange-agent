import {useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import {formatCredits} from '../api/accounts';
import type {ComputeClient} from '../api/compute-client';
import type {UserSession} from '../api/contracts';
import {placementRegions} from './TextCapacityPicker';

interface Props {
  api:ComputeClient;
  session:UserSession;
  job:string;
  readable:boolean;
  queryKey:readonly unknown[];
}

export function JobPlacement({api,session,job,readable,queryKey}:Props) {
  const [open,setOpen]=useState(false);
  const query=useQuery({queryKey,queryFn:({signal})=>api.placementReceipt(session,job,signal),
    enabled:readable&&open,gcTime:0,retry:false,refetchInterval:readable&&open?4000:false,refetchIntervalInBackground:false});
  if(!readable)return null;
  const receipt=query.data;
  return <details open={open} onToggle={event=>setOpen(event.currentTarget.open)}>
    <summary>原报价条件</summary>
    {open&&(query.isError?<p role="status">原报价条件暂不可读。<button type="button" onClick={()=>void query.refetch()}>重新读取</button></p>
      :!receipt?<p role="status">正在读取原报价…</p>
      :receipt.kind==='unspecified'?<p>此作业未记录地区约束报价。</p>
      :<dl aria-label="已接受的报价条件">
        <dt>报价登记地区</dt><dd>{placementRegions[receipt.placement.region_id]}</dd>
        <dt>模型版本</dt><dd>{receipt.placement.model_version}</dd>
        <dt>用户消费上限</dt><dd>{formatCredits(receipt.placement.max_amount)} 积分</dd>
        <dt>原报价最高金额</dt><dd>{formatCredits(receipt.quoted_max_amount)} 积分</dd>
        <dt>价格版本</dt><dd>{receipt.price_version}</dd>
        <dt>报价编号</dt><dd>{receipt.quote_id}</dd>
      </dl>)}
  </details>;
}
