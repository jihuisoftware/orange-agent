import {Space} from 'antd';
import type {CalendarRule} from '../api/schedule-calendar';

export const defaultCalendar:CalendarRule={time_zone:'Asia/Shanghai',weekdays:[1,2,3,4,5,6,7],first_minute:540,last_minute:540,every_minutes:15};
const hhmm=(m:number)=>Number.isFinite(m)?[Math.floor(m/60),m%60].map(n=>String(n).padStart(2,'0')).join(':'):'';
const minute=(v:string)=>{const [h,m]=v.split(':').map(Number);return h*60+m;};
export function CalendarFields({rule,change}:{rule:CalendarRule;change:(v:CalendarRule)=>void}){
 const patch=(v:Partial<CalendarRule>)=>change({...rule,...v});
 return <>
  <label>IANA 时区 <input required value={rule.time_zone??'Asia/Shanghai'} list="calendar-zones" onChange={e=>patch({time_zone:e.target.value})} maxLength={128}/></label>
  <datalist id="calendar-zones">{['Asia/Shanghai','Asia/Hong_Kong','Asia/Tokyo','America/New_York','America/Los_Angeles','UTC'].map(z=><option key={z} value={z}/>)}</datalist>
  <fieldset><legend>每周日期</legend><Space wrap>{['周一','周二','周三','周四','周五','周六','周日'].map((d,i)=><label key={d}><input type="checkbox" checked={rule.weekdays.includes(i+1)}
    onChange={e=>patch({weekdays:rule.weekdays.filter(v=>v!==i+1).concat(e.target.checked?[i+1]:[]).sort((a,b)=>a-b)})}/>{d}</label>)}</Space></fieldset>
  <Space wrap><label>本地开始时间 <input type="time" required value={hhmm(rule.first_minute)} onChange={e=>patch({first_minute:minute(e.target.value)})}/></label>
    <label>本地结束时间 <input type="time" required min={hhmm(rule.first_minute)} value={hhmm(rule.last_minute)} onChange={e=>patch({last_minute:minute(e.target.value)})}/></label>
    <label>间隔（分钟） <input type="number" required min={15} max={1440} step={1} value={rule.every_minutes||''} onChange={e=>patch({every_minutes:Number(e.target.value)})}/></label></Space>
 </>;
}
