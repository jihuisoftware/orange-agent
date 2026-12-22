import {createHash} from 'node:crypto';
import {expect,it,vi} from 'vitest';
import {DraftClient,type DraftIntent,type ScheduleSpec} from '../src/api/schedule-drafts';
import type {UserSession} from '../src/api/contracts';
const session:UserSession={session_id:'sid',user_id:'u',personal_owner_id:'owner',csrf_token:'token',expires_at:'2099-01-01T00:00:00Z'};
const schedule='14648898-c2bb-43b1-a11e-ebd83edbb300', signal=new AbortController().signal;
const spec:ScheduleSpec={template:{id:'orange.text-summary',version:'1.0.0',digest:'b'.repeat(64)},executor:{kind:'local_host',id:'local'},
 requested_resources:[],calendar:{weekdays:[1],first_minute:300,last_minute:300,every_minutes:15},budget_root_id:null,per_run_limit:'0',daily_limit:'0',run_minutes:10};
const view={schedule_id:schedule,owner_id:'owner',creator_id:'u',state:'draft',spec,revision:'1',organization_policy:null};
function fixture(v:unknown){return vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify(v),{headers:{'Content-Type':'application/json'}}));}
it('requires the original creator, draft identifier and owner on reads',async()=>{
 await expect(new DraftClient(fixture(view)).read(session,'owner',schedule,signal)).resolves.toEqual(view);
 for(const v of [{...view,creator_id:'other'},{...view,owner_id:'foreign'},{...view,state:'enabled'},{...view,revision:'01'}, {...view,spec:{...spec,authorization_id:'guess'}}])
  await expect(new DraftClient(fixture(v)).read(session,'owner',schedule,signal)).rejects.toThrow();
});
it('only accepts the receipt for the submitted action and exact following revision',async()=>{
 const intent:DraftIntent={schedule,revision:'9007199254740992',spec:null,key:crypto.randomUUID()};
 const receipt={schedule_id:schedule,applied_revision:'9007199254740993',applied_state:'cancelled'};
 const fetcher=fixture(receipt);
 await expect(new DraftClient(fetcher).change(session,'owner',intent)).resolves.toEqual(receipt);
 expect(new Headers(fetcher.mock.calls[0][1]?.headers).get('Idempotency-Key')).toBe(intent.key);
 for(const v of [{...receipt,applied_revision:intent.revision},{...receipt,applied_state:'draft'}])
  await expect(new DraftClient(fixture(v)).change(session,'owner',intent)).rejects.toThrow();
});

it('checks the UTC occurrence digest, owner, draft, revision and strict order on saved forecasts',async()=>{
 const at='2025-10-30T00:00:00Z',utc='2025-10-31T01:00:00Z';
 const id=createHash('sha256').update('orange-request-v1\0schedule.calendar-occurrence.v1\0'+JSON.stringify(['owner',schedule,utc])).digest('hex');
 const slot={scheduled_utc:utc,local_time:'2025-10-31T09:00:00',utc_offset_seconds:28800,first_of_fold:false};
 const expected={owner_id:'owner',creator_id:'u',schedule_id:schedule,revision:'1',as_of_utc:at,time_zone:'Asia/Shanghai',tzdb_version:'2026e',upcoming:[{occurrence_id:id,slot}]};
 const d={...view,state:'draft' as const};
 const http=fixture(expected);
 await expect(new DraftClient(http).forecast(session,d,at,5,signal)).resolves.toEqual(expected);
 const aborter=new AbortController();
 const waiting=vi.fn<typeof fetch>((_,init)=>new Promise((_resolve,reject)=>{
   init!.signal!.addEventListener('abort',()=>reject(new DOMException('Aborted','AbortError')),{once:true});
 }));
 const pending=new DraftClient(waiting).forecast(session,d,at,5,aborter.signal);
 expect(waiting).toHaveBeenCalledTimes(1);aborter.abort();
 await expect(pending).rejects.toThrow();
 expect(waiting.mock.calls[0][1]?.signal?.aborted).toBe(true);
 for(const wrong of [{...expected,owner_id:'alien'},{...expected,creator_id:'other'},{...expected,revision:'2'},{...expected,as_of_utc:utc},{...expected,time_zone:'UTC'},
   {...expected,upcoming:[{occurrence_id:'0'.repeat(64),slot}]},{...expected,upcoming:[...expected.upcoming,...expected.upcoming]},{...expected,run_id:'unexpected'}]){
    await expect(new DraftClient(fixture(wrong)).forecast(session,d,at,5,signal)).rejects.toThrow();
 }
 const never=fixture(expected);
 await expect(new DraftClient(never).forecast(session,d,'2025-02-31T00:00:00Z',5,signal)).rejects.toThrow();
 await expect(new DraftClient(never).forecast(session,{...d,state:'cancelled'},at,5,signal)).rejects.toThrow();
 expect(never).not.toHaveBeenCalled();
});

it('binds the history page to retained revisions and rejects private identifiers or foreign cursors',async()=>{
 const review={template:spec.template,calendar:spec.calendar,per_run_limit:'0',daily_limit:'0',run_minutes:10,resource_count:1,executor_kind:'local_host'};
 const version={revision:'2',state:'draft',capture:'change',changed_unix:'1720000000',review};
 const digest=createHash('sha256').update('orange-request-v1\0schedule.draft-version-cursor.v1\0'+JSON.stringify(['owner','u',schedule,'2','2'])).digest('hex');
 const page={owner_id:'owner',creator_id:'u',schedule_id:schedule,anchor_revision:'2',first_retained_revision:'1',
              earlier_versions_unavailable:false,versions:[version],next_cursor:'1.2.2.'+digest};
 await expect(new DraftClient(fixture(page)).versions(session,'owner',schedule,1,null,signal)).resolves.toEqual(page);
 for(const v of [{...page,versions:[]},{...page,creator_id:'other'},{...page,earlier_versions_unavailable:true},{...page,next_cursor:null},
                 {...page,next_cursor:'1.2.2.'+'0'.repeat(64)},{...page,versions:[{...version,revision:'1'}]},
                 {...page,versions:[{...version,review:{...review,requested_resources:['private']}}]}]){
    await expect(new DraftClient(fixture(v)).versions(session,'owner',schedule,1,null,signal)).rejects.toThrow();
 }
 const migrated={...page,first_retained_revision:'2',earlier_versions_unavailable:true,next_cursor:null,versions:[{...version,capture:'migration_head'}]};
 await expect(new DraftClient(fixture(migrated)).versions(session,'owner',schedule,3,null,signal)).resolves.toEqual(migrated);
});

it('accepts the canonical IANA spelling of the same saved zone and rejects an unrelated zone',async()=>{
 const d={...view,state:'draft' as const,spec:{...spec,calendar:{...spec.calendar,time_zone:'asia/shanghai'}}};
 const ref='2025-10-30T00:00:00Z',utc='2025-10-31T01:00:00Z';
 const id=createHash('sha256').update('orange-request-v1\0schedule.calendar-occurrence.v1\0'+JSON.stringify(['owner',schedule,utc])).digest('hex');
 const response={owner_id:'owner',creator_id:'u',schedule_id:schedule,revision:'1',as_of_utc:ref,time_zone:'Asia/Shanghai',tzdb_version:'2026e',
    upcoming:[{occurrence_id:id,slot:{scheduled_utc:utc,local_time:'2025-10-31T09:00:00',utc_offset_seconds:28800,first_of_fold:false}}]};
 await expect(new DraftClient(fixture(response)).forecast(session,d,ref,1,signal)).resolves.toEqual(response);
 await expect(new DraftClient(fixture({...response,time_zone:'Asia/Tokyo'})).forecast(session,d,ref,1,signal)).rejects.toThrow();
});
