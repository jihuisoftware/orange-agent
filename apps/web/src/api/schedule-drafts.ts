import {Ajv2020} from 'ajv/dist/2020.js';
import schema from '../../../../docs/contracts/schedule-drafts.schema.json' with {type:'json'};
import {ApiFailure,UserClient} from './client';
import type {UserSession} from './contracts';
import {sameCalendarZone,type CalendarRule,type Slot} from './schedule-calendar';

export interface TemplatePin{id:string;version:string;digest:string}
export interface ScheduleTemplate{pin:TemplatePin;name:string;scenario:string}
export interface ScheduleSpec{
 template:TemplatePin; executor:{kind:'local_host'|'managed_host';id:string};requested_resources:string[];
 calendar:CalendarRule;budget_root_id:string|null;per_run_limit:string;daily_limit:string;run_minutes:number;
}
export interface DraftView{owner_id:string;schedule_id:string;creator_id:string;revision:string;state:'draft'|'cancelled';organization_policy:string|null;spec:ScheduleSpec}
export interface DraftForecast{
 owner_id:string;creator_id:string;schedule_id:string;revision:string;as_of_utc:string;time_zone:string;tzdb_version:string;
 upcoming:{occurrence_id:string;slot:Slot}[];
}
const utcSeconds=/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;
export function validForecastReference(value:string){
 if(!utcSeconds.test(value))return false;
 const date=new Date(value);
 return Number.isFinite(date.getTime())&&date.toISOString().replace('.000Z','Z')===value;
}
async function scopedDigest(domain:string,parts:string[]){
 const input=new TextEncoder().encode('orange-request-v1\0'+domain+'\0'+JSON.stringify(parts));
 const digest=new Uint8Array(await crypto.subtle.digest('SHA-256',input));
 return Array.from(digest,byte=>byte.toString(16).padStart(2,'0')).join('');
}

export interface DraftVersion {
 revision:string;state:'draft'|'cancelled';capture:'migration_head'|'change';changed_unix:string;
 review:{template:TemplatePin;executor_kind:'local_host'|'managed_host';resource_count:number;calendar:CalendarRule;per_run_limit:string;daily_limit:string;run_minutes:number};
}
export interface VersionPage{
 owner_id:string;creator_id:string;schedule_id:string;anchor_revision:string;first_retained_revision:string;
 earlier_versions_unavailable:boolean;versions:DraftVersion[];next_cursor:string|null;
}
interface Receipt{schedule_id:string;applied_revision:string;applied_state:'draft'|'cancelled'}
interface DraftPage{can_manage:boolean;drafts:DraftView[];next_cursor:string|null}
export type DraftIntent={schedule:string;revision:string;key:string;spec:ScheduleSpec|null};
const ajv=new Ajv2020({strict:false});ajv.addSchema(schema);
const check=<T,>(n:string)=>ajv.compile<T>({$ref:schema.$id+'#/$defs/'+n});
export const validRule=check<CalendarRule>('CalendarRule');
export const validSpec=check<ScheduleSpec>('ScheduleSpec');
const isView=check<DraftView>('DraftView'),isPage=check<DraftPage>('DraftPage');
const isReceipt=check<Receipt>('DraftReceipt'),isTemplates=check<{templates:ScheduleTemplate[]}>('TemplatePage');
const isForecast=check<DraftForecast>('DraftForecast'),isVersionPage=check<VersionPage>('VersionPage');
export const draftUuid=(id:string)=>/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(id);
const fail=()=>new ApiFailure(200,'UNCONFIRMED_RESPONSE');
function base(owner:string){
 if(!/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/.test(owner))throw new Error('INVALID_OWNER');
 return '/api/v1/owners/'+encodeURIComponent(owner)+'/schedule-drafts';
}
function scoped(session:UserSession,owner:string,view:DraftView){
 if(view.owner_id!==owner||view.creator_id!==session.user_id)throw new ApiFailure(403,'ACTOR_MISMATCH');
 if(BigInt(view.spec.per_run_limit)>BigInt(view.spec.daily_limit)||BigInt(view.spec.daily_limit)>9223372036854775807n)throw fail();
}
export class DraftClient extends UserClient{
 async templates(signal:AbortSignal){
  const value=await this.call('/api/v1/agent/schedules/templates',{signal});
  if(!isTemplates(value)||new Set(value.templates.map(t=>t.pin.digest)).size!==value.templates.length)throw fail();
  return value.templates;
 }
 async list(session:UserSession,owner:string,after:string|null,signal:AbortSignal){
  if(after&&!draftUuid(after))throw new Error('INVALID_CURSOR');
  const params=new URLSearchParams({limit:'25'});if(after)params.set('after',after);
  const page=await this.call(base(owner)+'?'+params,{signal});if(!isPage(page))throw fail();
  let cursor=after??'';for(const view of page.drafts){scoped(session,owner,view);if(view.schedule_id<=cursor)throw fail();cursor=view.schedule_id;}
  if(page.next_cursor!==null&&(!page.drafts.length||page.next_cursor!==cursor))throw fail();
  return page;
 }
 async read(session:UserSession,owner:string,id:string,signal?:AbortSignal){
  if(!draftUuid(id))throw new Error('INVALID_SCHEDULE');
  const value=await this.call(base(owner)+'/'+id,{signal});
  if(!isView(value)||value.schedule_id!==id)throw fail();
  scoped(session,owner,value);return value;
 }
 async forecast(session:UserSession,draft:DraftView,asOf:string,limit:number,signal?:AbortSignal){
  const owner=draft.owner_id,id=draft.schedule_id;
  scoped(session,owner,draft);
  if(!draftUuid(id)||draft.state!=='draft'||!validForecastReference(asOf)||!Number.isInteger(limit)||limit<1||limit>16)throw new Error('INVALID_FORECAST');
  const params=new URLSearchParams({revision:draft.revision,as_of_utc:asOf,limit:String(limit)});
  const value=await this.call(base(owner)+'/'+id+'/forecast?'+params,{signal});
  if(!isForecast(value)||value.owner_id!==owner||value.creator_id!==session.user_id||value.schedule_id!==id||
    value.revision!==draft.revision||value.as_of_utc!==asOf||!sameCalendarZone(value.time_zone,draft.spec.calendar.time_zone)||value.upcoming.length>limit)throw fail();
  let previous=asOf;
  for(const {occurrence_id,slot} of value.upcoming){
   if(!validForecastReference(slot.scheduled_utc)||slot.scheduled_utc<=previous||occurrence_id!==await scopedDigest('schedule.calendar-occurrence.v1',[owner,id,slot.scheduled_utc]))throw fail();
   previous=slot.scheduled_utc;
  }
  return value;
 }
 async versions(session:UserSession,owner:string,id:string,limit:number,cursor:string|null,signal?:AbortSignal){
  const cursorShape=/^1\.([1-9][0-9]{0,18})\.([1-9][0-9]{0,18})\.[a-f0-9]{64}$/;
  if(!draftUuid(id)||!Number.isInteger(limit)||limit<1||limit>16||(cursor!==null&&!cursorShape.test(cursor)))throw new Error('INVALID_VERSION_PAGE');
  const params=new URLSearchParams({limit:String(limit)});if(cursor)params.set('cursor',cursor);
  const page=await this.call(base(owner)+'/'+id+'/versions?'+params,{signal});
  if(!isVersionPage(page)||page.owner_id!==owner||page.creator_id!==session.user_id||page.schedule_id!==id)throw fail();
  const first=BigInt(page.first_retained_revision),anchor=BigInt(page.anchor_revision);
  const bound=cursor?.match(cursorShape);
  const upper=bound?BigInt(bound[2])-1n:anchor;
  if(first<1n||anchor>9223372036854775807n||first>upper||upper>anchor||page.earlier_versions_unavailable!==(first>1n)||
     (bound&&bound[1]!==page.anchor_revision)||BigInt(page.versions.length)!==(upper-first+1n<BigInt(limit)?upper-first+1n:BigInt(limit)))throw fail();
  for(const [i,version] of page.versions.entries()){
   if(BigInt(version.revision)!==upper-BigInt(i)||BigInt(version.review.per_run_limit)>BigInt(version.review.daily_limit)||
     BigInt(version.review.daily_limit)>9223372036854775807n||BigInt(version.changed_unix)>9223372036854775807n)throw fail();
   if(version.capture==='migration_head'&&BigInt(version.revision)!==first)throw fail();
  }
  const last=page.versions[page.versions.length-1].revision;
  const next=BigInt(last)>first?'1.'+page.anchor_revision+'.'+last+'.'+await scopedDigest('schedule.draft-version-cursor.v1',[owner,session.user_id,id,page.anchor_revision,last]):null;
  if(page.next_cursor!==next)throw fail();
  return page;
 }
 async change(session:UserSession,owner:string,intent:DraftIntent){
  if(!draftUuid(intent.schedule)||!draftUuid(intent.key)||!/^(0|[1-9][0-9]{0,18})$/.test(intent.revision))throw new Error('INVALID_INTENT');
  const spec=intent.spec;
  if(spec!==null&&(!validSpec(spec)||BigInt(spec.per_run_limit)>BigInt(spec.daily_limit)||BigInt(spec.daily_limit)>9223372036854775807n))throw new Error('INVALID_DRAFT');
  const body=spec===null?{expected_revision:intent.revision}:{expected_revision:intent.revision,spec};
  const result=await this.call(base(owner)+'/'+intent.schedule+(spec===null?'/cancel':''),{method:spec===null?'POST':'PUT',headers:{
   'Content-Type':'application/json','X-CSRF-Token':session.csrf_token,'Idempotency-Key':intent.key},body:JSON.stringify(body)});
  if(!isReceipt(result)||result.schedule_id!==intent.schedule||result.applied_state!==(spec===null?'cancelled':'draft')||BigInt(result.applied_revision)!==BigInt(intent.revision)+1n)throw fail();
  return result;
 }
}
