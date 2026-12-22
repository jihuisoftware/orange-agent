import {expect,it,vi} from 'vitest';
import {TeamClient} from '../src/api/team';
const report={organization_id:'test-team',period:'2024-12',pending_jobs:'2',closed_jobs:'0',reserved_microcredits:'9007199254740993',spent_microcredits:'0'};
const token=new AbortController().signal;
it('keeps original month totals as decimal strings and requests the selected UTC month',async()=>{
 const fetcher=vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify(report)));
 expect(await new TeamClient(fetcher).computeUsageMonth('test-team','2024-12',token)).toEqual(report);
 expect(fetcher.mock.calls[0][0]).toBe('/api/v1/organizations/test-team/compute-usage?period=2024-12');
});
it('rejects incorrect organization, month, incomplete counts and unexpected financial details',async()=>{
 for(const wrong of [{organization_id:'another'},{period:'2025-01'},{pending_jobs:'0'},{reserved_microcredits:7},{spent_microcredits:'1'},{amount:'1'}]){
   const api=new TeamClient(async()=>new Response(JSON.stringify({...report,...wrong})));
   await expect(api.computeUsageMonth('test-team','2024-12',token)).rejects.toThrow();
 }
 const fetcher=vi.fn<typeof fetch>();await expect(new TeamClient(fetcher).computeUsageMonth('test-team','2025-13',token)).rejects.toThrow();
 expect(fetcher).not.toHaveBeenCalled();
});
it('binds the live cap and its consumed amount to one UTC month and organization',async()=>{
 const active={organization_id:'test-team',period:'2024-12',version:'1',limit_microcredits:'200',consumed_microcredits:'50'};
 const client=(v:unknown)=>new TeamClient(async()=>new Response(JSON.stringify(v)));
 expect(await client(active).periodCap('test-team','2024-12',token)).toEqual(active);
 const absent={...active,version:'0',limit_microcredits:null,consumed_microcredits:null};
 expect(await client(absent).periodCap('test-team','2024-12',token)).toEqual(absent);
 for(const wrong of [{period:'2025-01'},{organization_id:'elsewhere'},{version:'0'},{consumed_microcredits:null},
    {consumed_microcredits:'201'},{limit_microcredits:'9223372036854775808'}]){
   await expect(client({...active,...wrong}).periodCap('test-team','2024-12',token)).rejects.toThrow();
 }
});
