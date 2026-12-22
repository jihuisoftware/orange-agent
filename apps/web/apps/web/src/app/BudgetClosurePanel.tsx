import {useEffect,useRef,useState} from 'react';
import {useQuery,useQueryClient} from '@tanstack/react-query';
import {Alert,Button,Space} from 'antd';
import {UserClient,ApiFailure} from '../api/client';
import type {UserSession} from '../api/contracts';

const api=new UserClient();
const states={active:'可用',closing:'等待原作业结束和结算',closed:'已关闭'};
export default function BudgetClosurePanel({session,owner,root,canClose,invalidate}:{session:UserSession;owner:string;root:string;canClose:boolean;invalidate:()=>void}){
  const storageKey='orange.budget.closure.v1:'+JSON.stringify([session.user_id,owner,root]);
  const [open,setOpen]=useState(false),[confirm,setConfirm]=useState(false),[saved,setSaved]=useState<string>();
  const [storageReady,setReady]=useState(false),[busy,setBusy]=useState(false),[notice,setNotice]=useState('');
  const running=useRef<AbortController|null>(null),client=useQueryClient();
  const query=useQuery({queryKey:['budget-closure',session.session_id,owner,root],enabled:open,
    queryFn:({signal})=>api.budgetClosure(owner,root,signal),retry:false,gcTime:0,refetchInterval:open?2500:false});
  const row=open&&!query.isError?query.data:undefined;
  useEffect(()=>{
    setReady(false);setConfirm(false);setBusy(false);setSaved(undefined);setNotice('');
    try{
      const value=sessionStorage.getItem(storageKey);
      if(value!==null&&!/^[0-9a-f-]{36}$/.test(value))throw Error('Invalid saved key');
      setSaved(value??undefined);setReady(true);
    }catch{setNotice('浏览器无法保存关闭请求编号。');}
    return()=>{running.current?.abort();running.current=null;};
  },[storageKey]);
  async function close(){
    if(running.current||!canClose||!storageReady||!row||(!saved&&(row.state!=='active'||!confirm)))return;
    const controller=new AbortController(),key=saved??crypto.randomUUID();
    running.current=controller;setBusy(true);setConfirm(false);setNotice('');
    try{
      sessionStorage.setItem(storageKey,key);setSaved(key);
      const receipt=await api.closeBudget(session,owner,root,key,controller.signal);
      if(!controller.signal.aborted){
        sessionStorage.removeItem(storageKey);setSaved(undefined);
        setNotice('关闭请求已记录，编号 '+receipt.closure_id+'。');await client.invalidateQueries();
      }
    }catch(e){
      if(!controller.signal.aborted){
        if(e instanceof ApiFailure&&[400,401,403,404,409,422].includes(e.status)){
          sessionStorage.removeItem(storageKey);setSaved(undefined);
          setNotice(e.code==='BUDGET_CLOSURE_CONFLICT'?'已有其他关闭请求，请核对当前状态。':'关闭请求已被拒绝，请核对当前权限和状态。');
          if(e.status===401||e.status===403)invalidate();else void query.refetch();
        }else setNotice('尚未确认结果。请使用原请求编号核对。');
      }
    }finally{if(!controller.signal.aborted){running.current=null;setBusy(false);}}
  }
  return <details onToggle={event=>{setOpen(event.currentTarget.open);if(!event.currentTarget.open)setConfirm(false);}}>
    <summary>预算关闭状态</summary>
    {query.isError&&<p role="alert">当前无法读取预算关闭状态。</p>}
    {row&&<section aria-label="预算关闭详情">
      <p>{states[row.state]} · 未结束作业 {row.open_jobs} 笔 · 冻结 {row.reserved} 微积分 · 已消费 {row.spent} 微积分</p>
      {row.closure_id&&<p>原关闭编号 <code>{row.closure_id}</code></p>}
      {canClose&&row.state==='active'&&!saved&&!confirm&&<Button danger disabled={!storageReady||busy} onClick={()=>setConfirm(true)}>关闭这笔预算</Button>}
      {canClose&&confirm&&row.state==='active'&&<><p>确认后将拒绝新作业并停止此预算下的待处理作业。运行中的冻结要等执行和结算核对后才能释放。</p>
        <Space><Button danger disabled={busy} onClick={()=>void close()}>确认关闭预算</Button><Button disabled={busy} onClick={()=>setConfirm(false)}>保留预算</Button></Space></>}
      {canClose&&saved&&<Button disabled={busy} onClick={()=>void close()}>核对原关闭请求</Button>}
      {notice&&<Alert title={notice} type="info"/>}
    </section>}
  </details>;
}
