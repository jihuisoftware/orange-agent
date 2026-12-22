import {useEffect,useRef,useState} from 'react';
import {Link} from 'react-router';
import {Alert,Button,Card,Space,Typography} from 'antd';
import {ApiFailure} from '../api/client';
import type {UserSession} from '../api/contracts';
import {CalendarClient,type CalendarPreview,type Slot} from '../api/schedule-calendar';

const api=new CalendarClient();
import {CalendarFields,defaultCalendar} from './CalendarFields';
const stamp=(value:string)=>value.length===16?value+':00Z':value+'Z';

export default function ScheduleCalendar({session,invalidate}:{session:UserSession;invalidate:()=>void}){
  const [rule,setRule]=useState(defaultCalendar);
  const [reference,setReference]=useState(()=>new Date().toISOString().slice(0,16)),[since,setSince]=useState('');
  const [writes,setWrites]=useState(false),[busy,setBusy]=useState(false),[error,setError]=useState('');
  const [data,setData]=useState<CalendarPreview>();
  const pending=useRef<AbortController|null>(null);
  useEffect(()=>()=>{pending.current?.abort();},[]);
  function clear(){pending.current?.abort();pending.current=null;setBusy(false);setError('');setData(undefined);}
  async function calculate(){
    clear();
    const controller=new AbortController();pending.current=controller;setBusy(true);
    try{
      const result=await api.preview(session,{rule,
        limit:8,as_of_utc:stamp(reference),processed_through_utc:since?stamp(since):null,effect:writes?'may_write':'read_only'},controller.signal);
      if(!controller.signal.aborted)setData(result);
    }catch(failure){
      if(!controller.signal.aborted){
        if(failure instanceof ApiFailure && (failure.status===401||failure.status===403)){invalidate();return;}
        setError(failure instanceof ApiFailure&&failure.status===422?'请核对时区、时段和间隔。':'暂时无法取得有效的日历预览。');
      }
    }finally{if(pending.current===controller){pending.current=null;setBusy(false);}}
  }
  return <main><Typography.Title level={2}>自动化日历预览</Typography.Title>
    <p><Link to="/schedules/drafts">我的自动化草稿</Link></p>
    <p>按指定时区核对触发时间。预览不会创建任务或冻结积分。</p>
    <Card><form onChange={clear} onSubmit={e=>{e.preventDefault();void calculate();}}>
      <Space direction="vertical" size="middle">
        <CalendarFields rule={rule} change={setRule}/>
        <label>核对时点（UTC） <input type="datetime-local" required value={reference} onChange={e=>setReference(e.target.value)}/></label>
        <label>已处理至（UTC，可选） <input type="datetime-local" value={since} onChange={e=>setSince(e.target.value)}/></label>
        <label><input type="checkbox" checked={writes} onChange={e=>setWrites(e.target.checked)}/>任务可能包含写入</label>
        <Button type="primary" htmlType="submit" disabled={!rule.weekdays.length||busy} loading={busy}>计算预览</Button>
      </Space></form></Card>
    {error&&<Alert type="warning" title={error}/>}
    {data&&<section aria-label="日历计算结果"><h3>未来触发时间</h3><Link to="/schedules/drafts" state={{calendar:rule}}>使用这条规则起草</Link><p>{data.time_zone} · IANA {data.tzdb_version}</p>
      <table><thead><tr><th>本地时间</th><th>UTC 时间</th></tr></thead><tbody>{data.upcoming.map(slot=><SlotRow key={slot.scheduled_utc} slot={slot}/>)}</tbody></table>
      {data.catch_up?<p>最近一次可补跑时间 <time dateTime={data.catch_up.scheduled_utc}>{data.catch_up.scheduled_utc}</time></p>:<p>没有可补跑的时间点。</p>}
    </section>}
  </main>;
}
function SlotRow({slot}:{slot:Slot}){
  return <tr><td>{slot.local_time.replace('T',' ')}{slot.first_of_fold?'（重复时刻的首次）':''}</td><td><time dateTime={slot.scheduled_utc}>{slot.scheduled_utc}</time></td></tr>;
}
