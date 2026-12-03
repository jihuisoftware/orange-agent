import {Ajv2020} from 'ajv/dist/2020.js';
import schema from '../../../../docs/contracts/schedule-calendar.schema.json' with {type:'json'};
import {ApiFailure,UserClient} from './client';
import type {UserSession} from './contracts';

export interface CalendarRule {
  time_zone?:string;
  weekdays:number[];
  first_minute:number;
  last_minute:number;
  every_minutes:number;
}
export interface PreviewCalendar {
  rule:CalendarRule;
  as_of_utc:string;
  processed_through_utc?:string|null;
  effect:'read_only'|'may_write';
  limit:number;
}
export interface Slot {scheduled_utc:string;local_time:string;utc_offset_seconds:number;first_of_fold:boolean}
export interface CalendarPreview {time_zone:string;tzdb_version:string;catch_up:Slot|null;upcoming:Slot[]}
export function sameCalendarZone(canonical:string,requested?:string){
 return canonical.toLowerCase()===(requested??'Asia/Shanghai').toLowerCase();
}
const ajv=new Ajv2020({strict:false});ajv.addSchema(schema);
const validatesRequest=ajv.compile<PreviewCalendar>({$ref:schema.$id+'#/$defs/PreviewCalendar'});
const validatesResponse=ajv.compile<CalendarPreview>({$ref:schema.$id+'#/$defs/CalendarPreview'});

function utc(value:string) {
  const ms=Date.parse(value);
  if(!Number.isFinite(ms)||new Date(ms).toISOString().replace('.000Z','Z')!==value)throw new Error('INVALID_CALENDAR_DATE');
  return ms;
}
export class CalendarClient extends UserClient {
  async preview(session:UserSession,request:PreviewCalendar,signal:AbortSignal){
    if(!validatesRequest(request))throw new Error('INVALID_CALENDAR_REQUEST');
    const at=utc(request.as_of_utc), prior=request.processed_through_utc?utc(request.processed_through_utc):null;
    const response=await this.call('/api/v1/agent/schedules/preview-calendar',{method:'POST',signal,
      headers:{'Content-Type':'application/json','X-CSRF-Token':session.csrf_token,'Idempotency-Key':crypto.randomUUID()},body:JSON.stringify(request)});
    const fail=()=>new ApiFailure(200,'UNCONFIRMED_RESPONSE');
    if(!validatesResponse(response)||!sameCalendarZone(response.time_zone,request.rule.time_zone)||
       response.upcoming.length!==request.limit)throw fail();
    function slotInstant(slot:Slot){
      const scheduled=utc(slot.scheduled_utc), local=utc(slot.local_time+'Z');
      const wall=new Date(local), minute=wall.getUTCHours()*60+wall.getUTCMinutes();
      if(local-scheduled!==slot.utc_offset_seconds*1000 || !request.rule.weekdays.includes(wall.getUTCDay()||7) ||
        minute<request.rule.first_minute || minute>request.rule.last_minute || (minute-request.rule.first_minute)%request.rule.every_minutes!==0)throw fail();
      return scheduled;
    }
    if(response.catch_up){
      const t=slotInstant(response.catch_up);
      if(request.effect!=='read_only'||prior===null||t<=prior||t>at||at-t>3600000)throw fail();
    }
    let last:number|undefined;
    for(const slot of response.upcoming){
      const t=slotInstant(slot);
      if(t<=Math.max(at,prior??at)||(last!==undefined&&t-last<900000))throw fail();
      last=t;
    }
    return response;
  }
}
