import {useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import type {ComputeClient} from '../api/compute-client';
import type {JobAttemptSummary} from '../api/compute-contracts';
import type {UserSession} from '../api/contracts';

const states:Record<JobAttemptSummary['state'],string>={
  offered:'等待 Worker 确认', started:'已获启动授权', rejected:'分配被拒绝', unknown:'执行结果待核对', closed:'尝试已关闭',
};
const reasons:Record<NonNullable<JobAttemptSummary['prestart_outcome']>,string>={
  retry_capacity:'槽位暂时被占用', capacity_exhausted:'三次分配均遇到槽位占用', invalid_configuration:'执行配置被拒绝',
};
interface Props {readable:boolean;api:ComputeClient;session:UserSession;job:string;queryKey:readonly unknown[]}

function AttemptList({api,session,job,queryKey}:Props) {
  const query=useQuery({queryKey,queryFn:({signal})=>api.attempts(session,job,signal),
    gcTime:0,retry:false,refetchInterval:4000,refetchIntervalInBackground:false});
  if(query.isError) return <p role="status">尝试记录暂不可读。<button type="button" onClick={()=>void query.refetch()}>重新读取</button></p>;
  if(!query.data) return <p role="status">正在读取尝试记录…</p>;
  if(!query.data.attempts.length) return <p>尚无分配记录。</p>;
  return <ol aria-label="已记录的分配">
    {query.data.attempts.map(attempt=><li key={attempt.attempt_id}>
      <strong>第 {attempt.number} 次 · {states[attempt.state]}</strong>
      <span> · <time dateTime={attempt.offered_at}>{new Date(attempt.offered_at).toLocaleString()}</time></span>
      {attempt.prestart_outcome && <div>{reasons[attempt.prestart_outcome]}{attempt.retry_not_before&&
        <> · 最早可重派时间 <time dateTime={attempt.retry_not_before}>{new Date(attempt.retry_not_before).toLocaleString()}</time></>}</div>}
    </li>)}
  </ol>;
}

export function JobAttempts(props:Props) {
  const [open,setOpen]=useState(false);
  if(!props.readable)return null;
  return <details open={open} className="job-attempts" onToggle={event=>setOpen(event.currentTarget.open)}>
    <summary>执行尝试</summary>
    {open&&<AttemptList {...props}/>}
  </details>;
}
