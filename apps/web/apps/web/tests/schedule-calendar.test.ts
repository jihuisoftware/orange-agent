import {expect,it,vi} from 'vitest';
import {CalendarClient,type PreviewCalendar} from '../src/api/schedule-calendar';
import type {UserSession} from '../src/api/contracts';
const user:UserSession={session_id:'sid',user_id:'user',personal_owner_id:'owner',csrf_token:'token',expires_at:'2099-01-01T00:00:00Z'};
const req:PreviewCalendar={rule:{time_zone:'America/New_York',weekdays:[7],first_minute:90,last_minute:90,every_minutes:15},limit:1,as_of_utc:'2025-11-02T05:00:00Z',effect:'read_only'};
const slot={scheduled_utc:'2025-11-02T05:30:00Z',local_time:'2025-11-02T01:30:00',utc_offset_seconds:-14400,first_of_fold:true};
const result={time_zone:'America/New_York',tzdb_version:'fixture',upcoming:[slot],catch_up:null};
function client(value:unknown){
 return new CalendarClient(vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify(value),{headers:{'Content-Type':'application/json'}})));
}
it('retains a valid folded local slot and its actual UTC instant',async()=>{
 await expect(client(result).preview(user,req,new AbortController().signal)).resolves.toEqual(result);
});
it('rejects a stale result, inconsistent offset, extra fields and invented write catch-up',async()=>{
 for(const v of [{...result,time_zone:'UTC'},{...result,upcoming:[{...slot,utc_offset_seconds:0}]},
    {...result,upcoming:[{...slot,scheduled_utc:'2025-02-30T05:00:00Z'}]}, {...result,unknown:true}])
   await expect(client(v).preview(user,req,new AbortController().signal)).rejects.toThrow();
 await expect(client({...result,catch_up:slot}).preview(user,{...req,effect:'may_write'},new AbortController().signal)).rejects.toThrow();
});
