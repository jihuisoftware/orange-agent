import {useEffect,useMemo,useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import type {UserSession} from '../api/contracts';
import {ComputeClient} from '../api/compute-client';

function CurrentCapacity({session,owner}:{session:UserSession;owner:string}){
  const api=useMemo(()=>new ComputeClient(undefined,owner),[owner]);
  const query=useQuery({queryKey:['upload-capacity',session.session_id,session.user_id,owner],
    queryFn:({signal})=>api.uploadCapacity(session,signal),retry:false,gcTime:0,refetchInterval:4000,refetchIntervalInBackground:false,
    meta:{accessScope:'resource'}});
  if(query.isError)return <p role="status">当前上传额度不可读。<button type="button" onClick={()=>void query.refetch()}>重新读取</button></p>;
  if(!query.data)return <p role="status">正在读取上传额度…</p>;
  const value=query.data;
  return <section aria-label="当前上传名额">
    <dl><dt>本人跨付款账户占用 / 上限</dt><dd>{value.user_held} / {value.user_limit}</dd>
      <dt>当前付款方上限</dt><dd>{value.owner_limit}</dd></dl>
    {!value.owner_has_capacity&&<p>当前付款方的上传名额已满。</p>}
    {BigInt(value.user_held)>=BigInt(value.user_limit)&&<p>你的跨账户上传名额已满。</p>}
    <p>写入中的传输和仍有效的直传授权占用名额。</p>
  </section>;
}
export default function UploadCapacityPanel({session,owner}:{session:UserSession;owner:string}){
  const [open,setOpen]=useState(false);
  useEffect(()=>{
    const hide=()=>{if(document.hidden)setOpen(false);};
    document.addEventListener('visibilitychange',hide);return()=>document.removeEventListener('visibilitychange',hide);
  },[]);
  return <details open={open} onToggle={e=>setOpen(e.currentTarget.open)}>
    <summary>上传并发额度</summary>
    {open&&<CurrentCapacity key={JSON.stringify([session.session_id,owner])} session={session} owner={owner}/>}
  </details>;
}
