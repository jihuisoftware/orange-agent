import {expect,it,vi} from 'vitest';
import {AdminClient} from '../src/api/client';
import {decode,type Scope} from '../src/api/contracts';

const scope:Scope={environment:'dev',kind:'region',scope_id:'jp'};
const row={scope,node_id:'test-node',region_id:'jp',status:'online',policy_generation:'0',allocation:'unknown',output_writers:'3',output_limit:2,observed_at_unix:'1760000000'};
function fixture(value:unknown){
 const fetcher=vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify(value),{headers:{'Content-Type':'application/json'}}));return {api:new AdminClient(fetcher),fetcher};
}
it('retains an uncertain lease and the original selected region when capacity is lowered',async()=>{
 const {api,fetcher}=fixture(row);
 await expect(api.nodeCapacity(scope,'test-node')).resolves.toEqual(row);
 expect(fetcher.mock.calls[0][0]).toBe('/admin/v1/nodes/test-node/capacity?environment=dev&scope_kind=region&scope_id=jp');
});
it('rejects incorrect node or scope, customer metadata and invalid observation time',async()=>{
 for(const bad of [{...row,scope:{...scope,kind:'platform',scope_id:'platform'}},{...row,region_id:'us'},{...row,node_id:'foreign'},
  {...row,job_id:'private'},{...row,observed_at_unix:'9223372036854775807'},{...row,allocation:'available'}]){
  await expect(fixture(bad).api.nodeCapacity(scope,'test-node')).rejects.toThrow();
 }
});

const policy={scope,node_id:'test-node',effective_limit:2,limit_override:null,target_version:'output-limit-v18-default'};
it('reads the exact versioned policy including a zero override',async()=>{
 const {api,fetcher}=fixture(policy);
 await expect(api.nodeOutputPolicy(scope,'test-node')).resolves.toEqual(policy);
 expect(fetcher.mock.calls[0][0]).toBe('/admin/v1/nodes/test-node/output-policy?environment=dev&scope_kind=region&scope_id=jp');
 const paused={...policy,limit_override:0,effective_limit:0,target_version:'output-limit-v19-0'};
 await expect(fixture(paused).api.nodeOutputPolicy(scope,'test-node')).resolves.toEqual(paused);
});
it('rejects a mismatched policy, unexpected fields and inconsistent limits',async()=>{
 for(const altered of [{node_id:'other'},{scope:{...scope,scope_id:'us'}},{effective_limit:-1},{effective_limit:1025},{secret:'unexpected'},
   {limit_override:3},{target_version:'output-limit-v08-default'},{target_version:'output-limit-v18-2'}]){
   await expect(fixture({...policy,...altered}).api.nodeOutputPolicy(scope,'test-node')).rejects.toThrow();
 }
});

it('requires an explicit bounded limit or a closed reset payload when creating an action',()=>{
 const request={action_type:'node.output_limit',scope,ticket_id:'quota-change',reason:'Review proposed change',target_version:policy.target_version};
 function draft(change:unknown){return {...request,payload:{node_id:'test-node',change}};}
 for(const change of [{mode:'set',limit:0},{mode:'set',limit:1024},{mode:'default'}]){
  expect(decode('AdminActionCreate',draft(change))).toEqual(draft(change));
 }
 for(const change of [{mode:'set',limit:1025},{mode:'set'},{mode:'set',limit:1.5},{mode:'default',limit:1},{mode:'unset'}]){
  expect(()=>decode('AdminActionCreate',draft(change))).toThrow();
 }
});
