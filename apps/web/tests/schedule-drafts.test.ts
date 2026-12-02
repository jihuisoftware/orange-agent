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
