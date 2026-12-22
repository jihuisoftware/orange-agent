import {useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import {Alert,Button,Space} from 'antd';
import type {UserSession} from '../api/contracts';
import {DraftClient,validForecastReference,type DraftView} from '../api/schedule-drafts';

interface Props {api:DraftClient;session:UserSession;draft:DraftView}

export function SavedDraftForecast({api,session,draft}:Props){
 const [reference,setReference]=useState(()=>new Date().toISOString().slice(0,19)+'Z');
 const [requested,setRequested]=useState<string|null>(null);
 const result=useQuery({
  queryKey:['schedule-drafts',session.session_id,session.user_id,draft.owner_id,'forecast',draft.schedule_id,draft.revision,requested],
  enabled:requested!==null,queryFn:({signal})=>api.forecast(session,draft,requested!,5,signal),
  retry:false,refetchInterval:requested?5000:false,meta:{accessScope:'resource'},
 });
 function submit(){
  if(!validForecastReference(reference))return;
  if(reference===requested){void result.refetch();}else{setRequested(reference);}
 }
 return <section aria-label="已保存草稿的触发时间">
  <h3>已保存草稿的触发时间</h3>
  <Space wrap>
   <label>UTC 基准时间 <input value={reference} maxLength={20} placeholder="2026-12-04T00:00:00Z" onChange={e=>{setRequested(null);setReference(e.target.value);}}/></label>
   <Button disabled={!validForecastReference(reference)||result.isFetching} onClick={submit}>预览已保存的触发时间</Button>
  </Space>
  {requested&&result.isError&&<Alert type="warning" title="无法核对这份修订，请重新读取草稿。"/>}
  {requested&&result.isSuccess&&<div>
   <p>修订 {result.data.revision} · {result.data.time_zone} · IANA {result.data.tzdb_version}</p>
   <ul>{result.data.upcoming.map(({occurrence_id,slot})=><li key={occurrence_id}>
     <time dateTime={slot.scheduled_utc}>{slot.local_time}</time> · UTC {slot.scheduled_utc}{slot.first_of_fold?' · 回拨时段首次触发':''}
     <details><summary>触发编号</summary><code>{occurrence_id}</code></details>
   </li>)}</ul>
  </div>}
 </section>;
}
