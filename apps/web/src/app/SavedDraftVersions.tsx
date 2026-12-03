import {useState} from 'react';
import {Alert,Button,Space} from 'antd';
import {useQuery} from '@tanstack/react-query';
import type {UserSession} from '../api/contracts';
import type {DraftClient,DraftView} from '../api/schedule-drafts';

export function SavedDraftVersions({api,session,draft}:{api:DraftClient;session:UserSession;draft:DraftView}){
 const [open,setOpen]=useState(false),[cursor,setCursor]=useState<string|null>(null),[refresh,reload]=useState(0);
 const result=useQuery({
  queryKey:['schedule-drafts',session.session_id,session.user_id,draft.owner_id,'versions',draft.schedule_id,cursor,refresh],
  enabled:open,queryFn:({signal})=>api.versions(session,draft.owner_id,draft.schedule_id,3,cursor,signal),
  retry:false,refetchOnWindowFocus:false,gcTime:0,meta:{accessScope:'resource'},
 });
 function latest(){setOpen(true);setCursor(null);reload(n=>n+1);}
 const data=open&&result.isSuccess&&!result.isFetching?result.data:null;
 return <section aria-label="草稿修订记录">
  <h3>草稿修订记录</h3>
  <Space>
   <Button disabled={result.isFetching} onClick={latest}>{open?'从最新修订读取':'查看修订记录'}</Button>
   {data?.next_cursor&&<Button onClick={()=>setCursor(data.next_cursor)}>读取更早的修订</Button>}
  </Space>
  {open&&result.isError&&<Alert type="warning" title="当前无法读取这份草稿的修订记录。"/>}
  {data&&<>
   <p>本次上界修订 {data.anchor_revision}{BigInt(draft.revision)>BigInt(data.anchor_revision)?' · 草稿已有更新':''}</p>
   {data.earlier_versions_unavailable&&<p>从修订 {data.first_retained_revision} 开始保留版本，更早的设置无法还原。</p>}
   <ol>{data.versions.map(v=><li key={v.revision}>
    <strong>修订 {v.revision} · {v.state==='draft'?'草稿':'已取消'}</strong>
    <p>{v.review.template.id} {v.review.template.version} · {v.review.executor_kind==='managed_host'?'托管 Host':'本地 Host'} · {v.review.resource_count} 项拟用资源</p>
    <p>{v.review.calendar.time_zone??'Asia/Shanghai'} · 限时 {v.review.run_minutes} 分钟 · 单次 {v.review.per_run_limit} 微积分 · 每日 {v.review.daily_limit} 微积分</p>
    {v.capture==='migration_head'&&<span>升级时保留的版本</span>}
   </li>)}</ol>
  </>}
 </section>;
}
