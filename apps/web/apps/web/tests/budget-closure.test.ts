import {expect,it,vi} from 'vitest';
import {UserClient} from '../src/api/client';
const row={owner_id:'owner',root_budget_id:'budget',closure_id:'close-id',reason:'cancelled',state:'closing',open_jobs:'1',reserved:'0',spent:'136'};
it('keeps an unresolved zero-credit job visible at the selected budget',async()=>{
 const fetcher=vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify(row)));
 expect(await new UserClient(fetcher).budgetClosure('owner','budget')).toEqual(row);
 expect(fetcher.mock.calls[0][0]).toBe('/api/v1/owners/owner/budgets/budget/closure');
});
it('rejects wrong identity, inconsistent closure state and a closed budget still holding money',async()=>{
 for(const bad of [{owner_id:'other'},{root_budget_id:'other'},{state:'closed'},{state:'closed',open_jobs:'0',reserved:'3'},
   {closure_id:null},{state:'active'},{open_jobs:'-1'},{request_key:'private'}]){
  await expect(new UserClient(async()=>new Response(JSON.stringify({...row,...bad}))).budgetClosure('owner','budget')).rejects.toThrow();
 }
});
it('supports legacy identifier segments while rejecting a path traversal segment before fetching',async()=>{
 const fetcher=vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify({...row,root_budget_id:'-legacy-root',owner_id:'_legacy-owner'})));
 const api=new UserClient(fetcher);
 expect((await api.budgetClosure('_legacy-owner','-legacy-root')).root_budget_id).toBe('-legacy-root');
 await expect(api.budgetClosure('_legacy-owner','..')).rejects.toThrow();
 expect(fetcher).toHaveBeenCalledTimes(1);
});
