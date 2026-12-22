import {useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import type {ComputeClient} from '../api/compute-client';
import type {UserSession} from '../api/contracts';
import type {JobExecutionCapacity} from '../api/compute-contracts';

const allocation:Record<JobExecutionCapacity['allocation'],string>={
 pending:'等候分配',offered:'已分配，等待确认',started:'已授予启动权限',unknown:'结果待核对，名额仍占用',inactive:'已无在途分配',
};
interface Props{api:ComputeClient;session:UserSession;job:string;readable:boolean;queryKey:readonly unknown[]}
export function ExecutionCapacity({api,session,job,readable,queryKey}:Props){
 const [open,setOpen]=useState(false);
 const query=useQuery({queryKey,queryFn:({signal})=>api.executionCapacity(session,job,signal),enabled:readable&&open,
   gcTime:0,retry:false,refetchInterval:readable&&open?4000:false,refetchIntervalInBackground:false});
 if(!readable)return null;
 const value=query.data;
 return <details open={open} onToggle={e=>setOpen(e.currentTarget.open)}>
   <summary>模型并发额度</summary>
   {open&&(query.isError?<p role="status">暂时无法读取额度。<button type="button" onClick={()=>void query.refetch()}>重新读取</button></p>:
     !value?<p role="status">正在读取额度…</p>:<>
       <dl><dt>本作业</dt><dd>{allocation[value.allocation]}</dd><dt>你在所有付款账户中的占用 / 上限</dt><dd>{value.user_occupied} / {value.user_limit}</dd>
         <dt>当前付款方上限</dt><dd>{value.payer_limit}</dd></dl>
       {value.blocked_by.includes('user')&&<p>当前受你的跨账户模型上限限制。</p>}
       {value.blocked_by.includes('payer')&&<p>当前付款方的模型并发名额已满。</p>}
       {value.allocation==='pending'&&!value.blocked_by.length&&<p>当前额度可用，分配还需检查节点和输入权限。</p>}
     </>)}
 </details>;
}
