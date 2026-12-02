import {Ajv2020} from 'ajv/dist/2020.js';
import schema from '../../../../docs/contracts/schedule-drafts.schema.json' with {type:'json'};
import {ApiFailure,UserClient} from './client';
import type {UserSession} from './contracts';
import type {CalendarRule} from './schedule-calendar';

export interface TemplatePin{id:string;version:string;digest:string}
export interface ScheduleTemplate{pin:TemplatePin;name:string;scenario:string}
export interface ScheduleSpec{
 template:TemplatePin; executor:{kind:'local_host'|'managed_host';id:string};requested_resources:string[];
 calendar:CalendarRule;budget_root_id:string|null;per_run_limit:string;daily_limit:string;run_minutes:number;
}
export interface DraftView{owner_id:string;schedule_id:string;creator_id:string;revision:string;state:'draft'|'cancelled';organization_policy:string|null;spec:ScheduleSpec}
interface Receipt{schedule_id:string;applied_revision:string;applied_state:'draft'|'cancelled'}
interface DraftPage{can_manage:boolean;drafts:DraftView[];next_cursor:string|null}
export type DraftIntent={schedule:string;revision:string;key:string;spec:ScheduleSpec|null};
const ajv=new Ajv2020({strict:false});ajv.addSchema(schema);
const check=<T,>(n:string)=>ajv.compile<T>({$ref:schema.$id+'#/$defs/'+n});
export const validRule=check<CalendarRule>('CalendarRule');
export const validSpec=check<ScheduleSpec>('ScheduleSpec');
const isView=check<DraftView>('DraftView'),isPage=check<DraftPage>('DraftPage');
const isReceipt=check<Receipt>('DraftReceipt'),isTemplates=check<{templates:ScheduleTemplate[]}>('TemplatePage');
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
