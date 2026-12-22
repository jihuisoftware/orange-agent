import {useEffect,useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import {Alert,Button,Card,Input,Space,Spin,Typography} from 'antd';
import {AdminClient} from '../api/client';
import type {AdminSession,NodeCapacity,Scope} from '../api/contracts';

import {NodeOutputPolicyForm} from './NodeOutputPolicyForm';

const api=new AdminClient();
const allocation:Record<NodeCapacity['allocation'],string>={none:'无在途分配',offered:'等待 Worker 确认',started:'已授予启动权限',unknown:'结果待核对，槽位仍占用'};
const status:Record<NodeCapacity['status'],string>={pending:'待注册',online:'在线',offline:'离线',draining:'排空中',quarantined:'隔离中',revoked:'已撤销'};
export default function NodeCapacityPage({scope,queryKey,session,invalidate}:{scope:Scope;queryKey:string[];session:AdminSession;invalidate:()=>void}){
 const [input,setInput]=useState(''),[selected,setSelected]=useState('');
 const valid=/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/.test(input);
 const query=useQuery({queryKey:[...queryKey,'node-capacity',selected],enabled:!!selected,
   queryFn:({signal})=>api.nodeCapacity(scope,selected,signal),retry:false,gcTime:0,refetchInterval:selected?10000:false,refetchIntervalInBackground:false});
 useEffect(()=>{
   const hide=()=>{if(document.hidden)setSelected('');};document.addEventListener('visibilitychange',hide);
   return()=>document.removeEventListener('visibilitychange',hide);
 },[]);
 return <section><Typography.Title level={2}>节点容量</Typography.Title>
   <form onSubmit={e=>{e.preventDefault();if(valid){if(input===selected)void query.refetch();else setSelected(input);}}}>
     <label>节点编号<Input value={input} maxLength={128} onChange={e=>{setSelected('');setInput(e.target.value);}}/></label>
     <Space><Button type="primary" htmlType="submit" disabled={!valid} loading={query.isFetching}>查询节点容量</Button></Space>
   </form>
   {selected&&(query.isError?<Alert type="warning" title="当前范围无法读取此节点，请核对编号和权限。"/>:!query.data?<Spin/>:
     <Card title={query.data.node_id}><section aria-label="节点容量观测">
       <dl><dt>登记地区</dt><dd>{query.data.region_id}</dd><dt>节点状态</dt><dd>{status[query.data.status]}</dd>
         <dt>当前分配</dt><dd>{allocation[query.data.allocation]}</dd>
         <dt>输出写入占用 / 上限</dt><dd>{query.data.output_writers} / {query.data.output_limit}</dd>
         <dt>策略代次</dt><dd>{query.data.policy_generation}</dd><dt>观测时间</dt>
         <dd><time dateTime={new Date(Number(query.data.observed_at_unix)*1000).toISOString()}>{new Date(Number(query.data.observed_at_unix)*1000).toLocaleString()}</time></dd>
       </dl></section><NodeOutputPolicyForm key={selected} scope={scope} node={selected} session={session} invalidate={invalidate} afterApply={()=>void query.refetch()}/></Card>)}
 </section>;
}
