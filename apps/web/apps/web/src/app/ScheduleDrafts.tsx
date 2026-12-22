import {useEffect,useRef,useState} from 'react';
import {useQuery,useQueryClient} from '@tanstack/react-query';
import {Alert,Button,Card,Space,Spin,Typography} from 'antd';
import {Link,useLocation,useParams,useSearchParams} from 'react-router';
import {ApiFailure} from '../api/client';
import type {UserSession} from '../api/contracts';
import type {CalendarRule} from '../api/schedule-calendar';
import {DraftClient,draftUuid,validRule,validSpec,type DraftIntent,type DraftView,type ScheduleSpec,type ScheduleTemplate} from '../api/schedule-drafts';
import {CalendarFields,defaultCalendar} from './CalendarFields';

import {SavedDraftVersions} from './SavedDraftVersions';
import {SavedDraftForecast} from './SavedDraftForecast';
const api=new DraftClient();
export default function ScheduleDrafts({session}:{session:UserSession}){
 const {org}=useParams();const owner=org??session.personal_owner_id;
 return <ScopedDrafts key={session.session_id+'|'+owner} session={session} owner={owner} team={!!org}/>;
}
function ScopedDrafts({session,owner,team}:{session:UserSession;owner:string;team:boolean}){
 const cache=useQueryClient(),location=useLocation(),[params,setParams]=useSearchParams();
 const [after,setAfter]=useState<string|null>(null),[epoch,setEpoch]=useState(0);
 const newId=params.get('new'),selected=newId??params.get('draft');
 const root=['schedule-drafts',session.session_id,session.user_id,owner];
 const list=useQuery({queryKey:[...root,'list',after],queryFn:({signal})=>api.list(session,owner,after,signal),retry:false,refetchInterval:5000,meta:{accessScope:'resource'}});
 const templates=useQuery({queryKey:[...root,'templates'],queryFn:({signal})=>api.templates(signal),retry:false});
 const draft=useQuery({queryKey:[...root,'item',selected,!!newId],enabled:!!selected&&draftUuid(selected),
   queryFn:async({signal})=>{try{return await api.read(session,owner,selected!,signal);}catch(e){
    if(newId&&e instanceof ApiFailure&&e.status===404)return null;throw e;}},retry:false,refetchInterval:5000,meta:{accessScope:'resource'}});
 const seed=validRule(location.state?.calendar)?location.state.calendar:defaultCalendar;
 async function refresh(id:string){
   await cache.invalidateQueries({queryKey:root});
   setParams({draft:id});setEpoch(v=>v+1);
 }
 return <main><Typography.Title level={2}>{team?'我的团队自动化草稿':'我的自动化草稿'}</Typography.Title>
   <Space><Link to="/schedules/calendar">核对触发时间</Link><Button disabled={!list.isSuccess||!list.data.can_manage} onClick={()=>setParams({new:crypto.randomUUID()},{state:location.state})}>新建草稿</Button></Space>
   {list.isError?<Alert type="warning" title="当前账户无法读取草稿"/>:list.isPending?<Spin/>:<Card title="草稿列表">
     {!list.data.drafts.length&&<p>本页没有草稿。</p>}
     {list.data.drafts.map(d=><p key={d.schedule_id}><button type="button" onClick={()=>setParams({draft:d.schedule_id})}>{d.schedule_id}</button> · {d.state==='draft'?'草稿':'已取消'} · 修订 {d.revision}</p>)}
     <Space><Button disabled={!after} onClick={()=>setAfter(null)}>返回首页</Button><Button disabled={!list.data.next_cursor} onClick={()=>setAfter(list.data.next_cursor)}>下一页</Button></Space>
   </Card>}
   {selected&&(!draftUuid(selected)||draft.isError||list.isError?<Alert type="warning" title="当前草稿不可读"/>:
     draft.isPending||templates.isPending||list.isPending?<Spin/>:templates.isError?<Alert type="warning" title="无法读取发布模板"/>:
     <Editor key={selected+'|'+epoch} session={session} owner={owner} id={selected} initial={draft.data??null} rule={seed} canManage={list.data.can_manage}
       templates={templates.data} refresh={()=>refresh(selected)}/>)}
 </main>;
}
function Editor({session,owner,id,initial,rule,templates,refresh,canManage}:{session:UserSession;owner:string;id:string;initial:DraftView|null;rule:CalendarRule;
 canManage:boolean;templates:ScheduleTemplate[];refresh:()=>Promise<void>}){
 const preferred=templates.find(t=>t.pin.id==='orange.text-summary')??templates[0];
 const [spec,setSpec]=useState<ScheduleSpec|null>(()=>initial?.spec??(preferred?{template:preferred.pin,executor:{kind:'local_host',id:''},requested_resources:[],
   calendar:rule,budget_root_id:null,per_run_limit:'0',daily_limit:'0',run_minutes:10}:null));
 const [revision]=useState(initial?.revision??'0'),[pending,setPending]=useState<DraftIntent>(),[busy,setBusy]=useState(false),[error,setError]=useState('');
 const [refs,setRefs]=useState(initial?.spec.requested_resources.join('\n')??'');
 const live=useRef(true),sending=useRef(false);useEffect(()=>{live.current=true;return()=>{live.current=false;};},[]);
 if(!spec)return <Alert type="warning" title="当前没有可用模板"/>;
 const update=(v:Partial<ScheduleSpec>)=>setSpec({...spec,...v});
 async function send(intent:DraftIntent){
   if(!canManage||sending.current)return;sending.current=true;setBusy(true);setError('');
   try{await api.change(session,owner,intent);if(live.current){setPending(undefined);await refresh();}}
   catch(e){if(!live.current)return;
     if(e instanceof ApiFailure&&e.status>=400&&e.status<500){
       setPending(undefined);setError(e.status===409?'草稿修订发生冲突，请重新读取。':e.status===403?'当前权限不足。':'请核对模板、时段、执行端及预算。');
     }else{setPending(intent);setError('保存回执待核对。可以重试原请求或重新读取草稿。');}
   }finally{sending.current=false;if(live.current)setBusy(false);}
 }
 const value={...spec,requested_resources:refs.split(/\r?\n/).map(x=>x.trim()).filter(Boolean)};
 const frozen=!canManage||busy||!!pending||initial?.state==='cancelled';
 return <Card title="草稿设置"><p>草稿编号 <code>{id}</code> · 编辑依据修订 {revision}{initial?.state==='cancelled'?' · 已取消':''}</p>
   {initial&&initial.revision!==revision&&<p role="status">服务器已有修订 {initial.revision}，重新读取可载入当前内容。</p>}
   {!canManage&&<p role="status">当前角色仅可查看草稿。</p>}
   <p>草稿只保存计划。执行端和资源须在启用时另行授权。</p>
   <form onSubmit={e=>{e.preventDefault();if(!frozen&&validSpec(value))void send({schedule:id,revision,key:crypto.randomUUID(),spec:value});}}>
    <fieldset disabled={frozen}><legend>执行计划</legend><Space direction="vertical">
      <label>发布模板 <select value={spec.template.digest} onChange={e=>{const t=templates.find(x=>x.pin.digest===e.target.value);if(t)update({template:t.pin});}}>
        {!templates.some(t=>t.pin.digest===spec.template.digest)&&<option value={spec.template.digest}>原模板 {spec.template.id} {spec.template.version}</option>}
        {templates.map(t=><option key={t.pin.digest} value={t.pin.digest}>{t.name} · {t.pin.version}</option>)}</select></label>
      <Space wrap><label>执行端类型 <select value={spec.executor.kind} onChange={e=>update({executor:{...spec.executor,kind:e.target.value==='managed_host'?'managed_host':'local_host'}})}>
        <option value="local_host">本地 Host</option><option value="managed_host">托管 Host</option></select></label>
      <label>拟用执行端编号 <input required maxLength={128} value={spec.executor.id} onChange={e=>update({executor:{...spec.executor,id:e.target.value}})}/></label></Space>
      <label>资源编号（每行一个） <textarea value={refs} onChange={e=>setRefs(e.target.value)} maxLength={2079}/></label>
      <CalendarFields rule={spec.calendar} change={calendar=>update({calendar})}/>
      <label>运行时限（分钟） <input type="number" min={1} max={60} value={spec.run_minutes} onChange={e=>update({run_minutes:Number(e.target.value)})}/></label>
      <label>预算根编号 <input value={spec.budget_root_id??''} maxLength={128} onChange={e=>update({budget_root_id:e.target.value||null})}/></label>
      <Space wrap><label>单次上限（微积分） <input value={spec.per_run_limit} onChange={e=>update({per_run_limit:e.target.value})}/></label>
      <label>每日上限（微积分） <input value={spec.daily_limit} onChange={e=>update({daily_limit:e.target.value})}/></label></Space>
    </Space></fieldset>
    <Space wrap><Button type="primary" htmlType="submit" disabled={frozen||!validSpec(value)}>保存草稿</Button>
      {revision!=='0'&&initial?.state==='draft'&&<Button disabled={frozen} onClick={()=>void send({schedule:id,revision,key:crypto.randomUUID(),spec:null})}>取消此草稿</Button>}
      {initial&&<Button disabled={busy} onClick={()=>void refresh()}>重新读取草稿</Button>}
      {pending&&<Button disabled={busy||!canManage} onClick={()=>void send(pending)}>重试原请求</Button>}
    </Space></form>{error&&<Alert type="warning" title={error}/>}
 {initial?.state==='draft'&&<SavedDraftForecast key={owner+'|'+initial.schedule_id+'|'+initial.revision} api={api} session={session} draft={initial}/>}
  {initial&&<SavedDraftVersions key={owner+'|'+initial.schedule_id} api={api} session={session} draft={initial}/>}
  </Card>;
}
