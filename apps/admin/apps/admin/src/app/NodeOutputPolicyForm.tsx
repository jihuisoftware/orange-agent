import {useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import {Alert,Button,Input,Space} from 'antd';
import {AdminClient} from '../api/client';
import {allowed,scopeKey,type AdminAction,type AdminSession,type Scope} from '../api/contracts';
import {ActionReview,useIntent} from './ActionControls';
const api=new AdminClient();

export function NodeOutputPolicyForm({scope,node,session,invalidate,afterApply}:{scope:Scope;node:string;session:AdminSession;invalidate:()=>void;afterApply:()=>void}){
 const [mode,setMode]=useState<'set'|'default'>('set'),[raw,setRaw]=useState(''),[ticket,setTicket]=useState(''),[reason,setReason]=useState('');
 const [action,setAction]=useState<AdminAction>();
 const review=useQuery({queryKey:['review-node-output',session.principal_id,scopeKey(scope),node],queryFn:({signal})=>api.nodeOutputPolicy(scope,node,signal),
   enabled:false,retry:false,gcTime:0});
 const intent=useIntent(session,invalidate,result=>setAction(result.action),()=>{void review.refetch();});
 const policy=review.isError||review.isFetching?undefined:review.data;
 const permitted=scope.environment==='dev'&&allowed(session,'actions.create',scope)&&allowed(session,'nodes.output_limit.change',scope);
 const value=mode==='default'?null:Number(raw);
 const validValue=mode==='default'||(/^(0|[1-9][0-9]{0,3})$/.test(raw)&&Number(raw)<=1024);
 const valid=validValue&&value!==policy?.limit_override&&/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/.test(ticket)&&reason.trim().length>=5;
 function submit(){
   if(!permitted||!policy||!valid||intent.disabled)return;
   const draft={action_type:'node.output_limit',scope,target_version:policy.target_version,ticket_id:ticket,reason,
     payload:{node_id:node,change:mode==='default'?{mode:'default'}:{mode:'set',limit:value}}};
   intent.start(key=>api.createAction(draft,session.csrf_token,key),(key,signal)=>api.actionByOwnRequest(key,scope,signal,{request:draft}));
 }
 return <section aria-label="节点输出上限设置">
   <Button disabled={intent.disabled} loading={review.isFetching} onClick={()=>void review.refetch()}>核对输出上限</Button>
   {review.isError&&<Alert type="warning" title="当前范围无法读取输出策略。"/>}
   {policy&&<><p>生效上限 {policy.effective_limit} · {policy.limit_override===null?'使用默认值':'显式上限 '+policy.limit_override}</p>
     {permitted&&!action&&<Space direction="vertical">
       <label>变更方式 <select disabled={intent.disabled} value={mode} onChange={e=>setMode(e.target.value==='default'?'default':'set')}><option value="set">设定上限</option><option value="default">恢复默认</option></select></label>
       {mode==='set'&&<label>新输出上限<Input aria-label="新输出上限" value={raw} maxLength={4} inputMode="numeric" disabled={intent.disabled} onChange={e=>setRaw(e.target.value)}/></label>}
       <p>设为 0 会暂停新的输出写入。已开始的传输可以继续。</p>
       <label>关联工单<Input aria-label="输出上限工单" value={ticket} maxLength={128} disabled={intent.disabled} onChange={e=>setTicket(e.target.value)}/></label>
       <label>申请原因<Input.TextArea aria-label="输出上限原因" value={reason} maxLength={1000} disabled={intent.disabled} onChange={e=>setReason(e.target.value)}/></label>
       <Button type="primary" disabled={intent.disabled||!valid} onClick={submit}>申请调整输出上限</Button>
     </Space>}</>}
   {intent.notice}
   {action&&<><p>操作编号 {action.action_id}</p><ActionReview action={action} session={session} invalidate={invalidate}
      onChanged={updated=>{setAction(updated);if(updated.state==='succeeded'){void review.refetch();afterApply();}}}/></>}
 </section>;
}
