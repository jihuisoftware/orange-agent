import {useEffect,useRef,useState} from 'react';
import {Alert,Button,Card,Space,Typography} from 'antd';
import {ApiFailure} from '../api/client';
import type {UserSession} from '../api/contracts';
import {CalendarClient,type CalendarPreview,type Slot} from '../api/schedule-calendar';

const api=new CalendarClient();
const days=['周一','周二','周三','周四','周五','周六','周日'];
const minutes=(value:string)=>{const [h,m]=value.split(':').map(Number);return h*60+m;};
const stamp=(value:string)=>value.length===16?value+':00Z':value+'Z';

export default function ScheduleCalendar({session,invalidate}:{session:UserSession;invalidate:()=>void}){
  const [zone,setZone]=useState('Asia/Shanghai'),[week,setWeek]=useState([1,2,3,4,5,6,7]);
  const [first,setFirst]=useState('09:00'),[end,setEnd]=useState('09:00'),[interval,setInterval]=useState('15');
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
      const result=await api.preview(session,{rule:{time_zone:zone,weekdays:[...week].sort((a,b)=>a-b),
        first_minute:minutes(first),last_minute:minutes(end),every_minutes:Number(interval)},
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
    <p>按指定时区核对触发时间。预览不会创建任务或冻结积分。</p>
    <Card><form onChange={clear} onSubmit={e=>{e.preventDefault();void calculate();}}>
      <Space direction="vertical" size="middle">
        <label>IANA 时区 <input required value={zone} list="calendar-zones" onChange={e=>setZone(e.target.value)} maxLength={128}/></label>
        <datalist id="calendar-zones">{['Asia/Shanghai','Asia/Hong_Kong','Asia/Tokyo','America/New_York','America/Los_Angeles','UTC'].map(z=><option key={z} value={z}/>)}</datalist>
        <fieldset><legend>每周日期</legend><Space wrap>{days.map((d,i)=><label key={d}><input type="checkbox" checked={week.includes(i+1)}
          onChange={e=>setWeek(week.filter(v=>v!==i+1).concat(e.target.checked?[i+1]:[]))}/>{d}</label>)}</Space></fieldset>
        <Space wrap><label>本地开始时间 <input type="time" required value={first} onChange={e=>setFirst(e.target.value)}/></label>
        <label>本地结束时间 <input type="time" required min={first} value={end} onChange={e=>setEnd(e.target.value)}/></label>
        <label>间隔（分钟） <input type="number" required min={15} max={1440} step={1} value={interval} onChange={e=>setInterval(e.target.value)}/></label></Space>
        <label>核对时点（UTC） <input type="datetime-local" required value={reference} onChange={e=>setReference(e.target.value)}/></label>
        <label>已处理至（UTC，可选） <input type="datetime-local" value={since} onChange={e=>setSince(e.target.value)}/></label>
        <label><input type="checkbox" checked={writes} onChange={e=>setWrites(e.target.checked)}/>任务可能包含写入</label>
        <Button type="primary" htmlType="submit" disabled={!week.length||busy} loading={busy}>计算预览</Button>
      </Space></form></Card>
    {error&&<Alert type="warning" title={error}/>}
    {data&&<section aria-label="日历计算结果"><h3>未来触发时间</h3><p>{data.time_zone} · IANA {data.tzdb_version}</p>
      <table><thead><tr><th>本地时间</th><th>UTC 时间</th></tr></thead><tbody>{data.upcoming.map(slot=><SlotRow key={slot.scheduled_utc} slot={slot}/>)}</tbody></table>
      {data.catch_up?<p>最近一次可补跑时间 <time dateTime={data.catch_up.scheduled_utc}>{data.catch_up.scheduled_utc}</time></p>:<p>没有可补跑的时间点。</p>}
    </section>}
  </main>;
}
function SlotRow({slot}:{slot:Slot}){
  return <tr><td>{slot.local_time.replace('T',' ')}{slot.first_of_fold?'（重复时刻的首次）':''}</td><td><time dateTime={slot.scheduled_utc}>{slot.scheduled_utc}</time></td></tr>;
}
