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
