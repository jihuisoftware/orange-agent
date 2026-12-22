import { describe, expect, it, vi } from 'vitest';
import { ComputeClient, ContentUnavailable } from '../src/api/compute-client';
import { decodeCompute, modelInput, pathId, sha256, MODEL_RESPONSE_MEDIA, type Artifact } from '../src/api/compute-contracts';
import type { UserSession } from '../src/api/contracts';
const session: UserSession = { session_id: 'session', user_id: 'user', personal_owner_id: 'owner', csrf_token: 'c'.repeat(43), expires_at: '2099-01-01T00:00:00Z' };
const json = (value: unknown, status = 200) => new Response(JSON.stringify(value), { status, headers: { 'Content-Type': 'application/json' } });
const job = { job_id: 'job', root_budget_id: 'budget', invocation_id: 'invocation', execution_state: 'queued', settlement_state: 'pending', reserved: '100', charge: null };
const result = { response_id: 'response', text: '<script>untrusted model text</script>', tool_calls: [], native_usage: null, finish_reason: 'stop' };
async function descriptor(bytes: Uint8Array, media_type = 'application/json'): Promise<Artifact> { return { upload_id: 'upload:original', artifact_id: 'artifact', version_id: 'version', owner_id: session.personal_owner_id, sha256: await sha256(bytes), size_bytes: bytes.length.toString(), media_type, state: 'available' }; }
describe('fixed-contract model Job client', () => {
 it('builds bounded tool-free input and refuses path traversal and invalid Unicode', () => {
  const value = JSON.parse(new TextDecoder().decode(modelInput('invocation','model','Keep exact whitespace.\n',32)));
  expect(value.messages).toEqual([{ role: 'user', content: 'Keep exact whitespace.\n' }]); expect(value.tools).toEqual([]);
  for (const id of ['..','a/b','a?owner=other','https://other']) expect(() => pathId(id)).toThrow();
  expect(() => modelInput('invocation','model','\ud800',32)).toThrow(); expect(() => modelInput('invocation','model','x'.repeat(262144),32)).toThrow();
 });
 it('binds exact uploaded bytes and keeps raw stable keys rather than URL-encoding headers', async () => {
  const bytes = modelInput('invocation','model','Hello',32), artifact = await descriptor(bytes);
  const upload = { upload_id: artifact.upload_id, sha256: artifact.sha256, size_bytes: artifact.size_bytes, media_type: 'application/json' as const };
  const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json(artifact)), client = new ComputeClient(fetcher);
  await client.putInput(session,upload,bytes); expect(new Headers(fetcher.mock.calls[0][1]?.headers).get('Idempotency-Key')).toBe('upload:original'); expect(fetcher.mock.calls[0][0]).toContain('upload%3Aoriginal');
  await expect(client.putInput(session,upload,modelInput('invocation','model','Different',32))).rejects.toThrow(); expect(fetcher).toHaveBeenCalledTimes(1);
  await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json({ ...artifact, sha256: '0'.repeat(64) }))).beginUpload(session,upload)).rejects.toMatchObject({ code: 'UNCONFIRMED_RESPONSE' });
 });
 it('rejects mismatched quote, job, actor and impossible monetary facts', async () => {
  const quote = { quote_id: 'quote', root_budget_id: 'wrong-budget', invocation_id: 'invocation', price_version: 'price', request_projection_digest: 'a'.repeat(64), meter_profile_digest: 'b'.repeat(64), input_units: '1', output_limit: '32', max_amount: '100', expires_at_unix: '4102444800' };
  await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json(quote,201))).quote(session,{ request_id: 'request', root_budget_id: 'budget', price_version: 'price', input_upload_id: 'upload', input_version_id: 'version', output_limit: 32 })).rejects.toMatchObject({ code: 'UNCONFIRMED_RESPONSE' });
  await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json({ ...job, job_id: 'different' }))).job(session,'job')).rejects.toMatchObject({ code: 'ACTOR_MISMATCH' });
  await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json({ owner_id: 'other', user_id: 'user', data: [], next_cursor: null }))).jobs(session)).rejects.toMatchObject({ code: 'ACTOR_MISMATCH' });
  expect(() => decodeCompute('Job',{ ...job, charge: '101' })).toThrow(); expect(() => decodeCompute('Job',{ ...job, reserved: '9223372036854775808' })).toThrow();
 });
 it('binds a definitive withdrawal receipt to the original user, Invocation and quote',async()=>{
  const request={root_budget_id:'budget',invocation_id:'invocation',purpose:'primary' as const,quote_id:'quote',request_projection_digest:'a'.repeat(64)};
  const receipt={owner_id:'owner',user_id:'user',invocation_id:'invocation',quote_id:'quote',prevented:true,receipt_id:'receipt',job:null};
  const client=new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json(receipt)));expect((await client.withdraw(session,'original-key',request)).prevented).toBe(true);
  for(const bad of [{...receipt,user_id:'other'},{...receipt,quote_id:'other'},{...receipt,receipt_id:null},{...receipt,job}])await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json(bad))).withdraw(session,'original-key',request)).rejects.toThrow();
 });
 it('verifies original result length/hash and never grants model tool effects', async () => {
  const bytes = new TextEncoder().encode(JSON.stringify(result)), artifact = await descriptor(bytes,MODEL_RESPONSE_MEDIA);
  const good = new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(new Response(bytes,{ headers: { 'Content-Length': artifact.size_bytes } })));
  expect(await good.resultText(session,artifact)).toBe(result.text);
  await expect(new ComputeClient(vi.fn<typeof fetch>()).resultText(session,{...artifact,media_type:'application/json'})).rejects.toThrow('INVALID_RESULT_DESCRIPTOR');
  await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(new Response(bytes))).resultText(session,{ ...artifact, sha256: '0'.repeat(64) })).rejects.toThrow('RESULT_HASH_MISMATCH');
  await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(new Response(bytes,{ headers: { 'Content-Length': '1' } }))).resultText(session,artifact)).rejects.toThrow('RESULT_LENGTH_MISMATCH');
  const tool = new TextEncoder().encode(JSON.stringify({ ...result, finish_reason: 'tool_calls', tool_calls: [{ id: 'call', name: 'dangerous', arguments: {} }] }));
  await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(new Response(tool))).resultText(session,await descriptor(tool,MODEL_RESPONSE_MEDIA))).rejects.toThrow('UNREQUESTED_MODEL_TOOL');
 });
 it('scopes content deletion separately from identity substitution and refuses oversized metadata', async () => {
  await expect(new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json({ code: 'FORBIDDEN', message: 'fixture', request_id: 'error', retry_class: 'never' },403))).result(session,'job')).rejects.toBeInstanceOf(ContentUnavailable);
  const bytes = new TextEncoder().encode(JSON.stringify(result)), artifact = await descriptor(bytes,MODEL_RESPONSE_MEDIA), fetcher = vi.fn<typeof fetch>();
  await expect(new ComputeClient(fetcher).resultText(session,{ ...artifact, owner_id: 'other' })).rejects.toMatchObject({ code: 'ACTOR_MISMATCH' });
  await expect(new ComputeClient(fetcher).resultText(session,{ ...artifact, size_bytes: '1048577' })).rejects.toThrow(); expect(fetcher).not.toHaveBeenCalled();
 });
});

describe('immutable audio measurement', () => {
 it('checks the actual version, input digest, container, decoded duration and resampling counts', async () => {
  const input = await descriptor(new Uint8Array([0,1,2]), 'audio/wav');
  const measured = {artifact_id:input.artifact_id, version_id:input.version_id, audio_sha256:input.sha256,
   model_version:'whisper-small-ct2-int8-cpu-v1', preprocessing:'mono-16khz-s16-f32-v1', format:'wav',
   codec:'pcm_s16le', source_sample_rate:16000, source_samples:'17', normalized_samples:'17',
   normalized_sha256:'c'.repeat(64), duration_ms:'2'};
  const fetcher = vi.fn(async () => json(measured));
  await expect(new ComputeClient(fetcher).measureAudio(session,input)).resolves.toEqual(measured);
  expect(fetcher).toHaveBeenCalledWith('/api/v1/owners/owner/uploads/upload%3Aoriginal/transcription-measurements',
    expect.objectContaining({method:'POST',body:JSON.stringify({version_id:input.version_id})}));
  for (const changed of [{duration_ms:'1'},{normalized_samples:'9'},{source_samples:'1234567890'},
    {artifact_id:'other'},{version_id:'other'},{audio_sha256:'a'.repeat(64)},{format:'ogg'},{charge:'1'}]) {
    const invalid = new ComputeClient(async () => json({...measured,...changed}));
    await expect(invalid.measureAudio(session,input)).rejects.toThrow();
  }
 });
});

it('keeps the authenticated user separate from the chosen organization when checking artifacts and task metadata',async()=>{
  const value={upload_id:'upload',artifact_id:'artifact',version_id:'v1',owner_id:'org',sha256:'a'.repeat(64),size_bytes:'1',media_type:'text/plain',state:'available'};
  const fetcher=vi.fn(async()=>json(value));const client=new ComputeClient(fetcher,'org');
  expect((await client.uploadStatus(session,'upload')).owner_id).toBe('org');
  expect(fetcher).toHaveBeenCalledWith('/api/v1/owners/org/uploads/upload',expect.anything());
  const wrong=new ComputeClient(async()=>json({...value,owner_id:session.personal_owner_id}),'org');
  await expect(wrong.uploadStatus(session,'upload')).rejects.toMatchObject({status:403,code:'ACTOR_MISMATCH'});
  const foreign=new ComputeClient(async()=>json({owner_id:'org',user_id:'another-user',data:[],next_cursor:null}),'org');
  await expect(foreign.jobs(session)).rejects.toMatchObject({status:403,code:'ACTOR_MISMATCH'});
});

it('binds funding to the original quote, actor, scope, ceiling and complete budget arithmetic',async()=>{
  const q={quote_id:'q',price_version:'p',root_budget_id:'root',max_amount:'100',expires_at_unix:'4102444800'};
  const original={quote_id:'q',price_version:'p',requester_id:session.user_id,owner_id:session.personal_owner_id,account_kind:'personal',root_budget_id:'root',
    max_microcredits:'100',budget_limit:'300',budget_spent:'80',budget_reserved:'100',budget_remaining:'120',wallet_available:'120',
    status:'sufficient',observed_unix:'1800000000',expires_unix:'4102444800'};
  async function read(patch:Record<string,unknown>){return new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json({...original,...patch}))).funding(session,q);}
  expect((await read({})).budget_spent).toBe('80');
  const detail={funding:original,fee_bps:1501,maximum_platform_fee:'15',maximum_provider_share:'85'};
  const split=await new ComputeClient(async(path)=>{
    expect(String(path)).toContain('?include=fee_split');return json(detail);
  }).funding(session,q);
  expect(split.feeSplit?.maximum_provider_share).toBe('85');
  await expect(new ComputeClient(async()=>json({...detail,maximum_platform_fee:'16',maximum_provider_share:'84'})).funding(session,q)).rejects.toThrow('INVALID_QUOTE_FEE_SPLIT');
  const large='9223372036854775807';
  for(const basis of [0,1,9999,10000]){
    const amount=BigInt(large)*BigInt(basis)/10000n;
    const funding={...original,max_microcredits:large,budget_limit:large,budget_remaining:large,wallet_available:large,budget_spent:'0',budget_reserved:'0'};
    const breakdown={funding,fee_bps:basis,maximum_platform_fee:amount.toString(),maximum_provider_share:(BigInt(large)-amount).toString()};
    expect((await new ComputeClient(async()=>json(breakdown)).funding(session,{...q,max_amount:large})).feeSplit?.maximum_platform_fee).toBe(amount.toString());
  }
  const legacy=vi.fn<typeof fetch>().mockResolvedValueOnce(json({code:'VALIDATION_ERROR',message:'unsupported',request_id:'r',retry_class:'never'},422)).mockResolvedValueOnce(json(original));
  expect((await new ComputeClient(legacy).funding(session,q)).feeSplit).toBeUndefined();
  expect(String(legacy.mock.calls[1][0])).not.toContain('?');
  const denied=vi.fn<typeof fetch>().mockResolvedValue(json({code:'FORBIDDEN',message:'denied',request_id:'r',retry_class:'never'},403));
  await expect(new ComputeClient(denied).funding(session,q)).rejects.toThrow('FORBIDDEN');
  expect(denied).toHaveBeenCalledTimes(1);
  for(const changed of [{quote_id:'other'},{requester_id:'other'},{owner_id:'other'},{price_version:'other'},{root_budget_id:'other'},
    {max_microcredits:'99'},{wallet_available:null},{budget_remaining:'121'},{wallet_available:'99'}]){
    await expect(read(changed)).rejects.toThrow();
  }
});

describe('conditional Job cancellation',()=>{
 function storage(): Storage {
  const data=new Map<string,string>();
  return {get length(){return data.size;},getItem:k=>data.get(k)??null,setItem:(k,v)=>{data.set(k,v);},removeItem:k=>{data.delete(k);},
          clear:()=>data.clear(),key:i=>[...data.keys()][i]??null};
 }
 const seen=(options?: RequestInit)=>new Headers(options?.headers);
 it('reads a fixed-width-independent decimal revision and refuses malformed server metadata',async()=>{
  const make=(revision?:string)=>new ComputeClient(async()=>{
   const reply=json(job); if(revision!==undefined)reply.headers.set('x-orange-job-version',revision);return reply;
  });
  expect((await make('9007199254740993').jobSnapshot(session,'job')).revision).toBe('9007199254740993');
  expect((await make().jobSnapshot(session,'job')).revision).toBeUndefined();
  for(const invalid of ['0','01','1, 2','9223372036854775808']){
   await expect(make(invalid).jobSnapshot(session,'job')).rejects.toMatchObject({code:'INVALID_JOB_REVISION'});
  }
 });
 it('keeps the first observed version and key after a lost response and a reload',async()=>{
  const local=storage();
  let key:string|null=null;
  const first=new ComputeClient(async(_path,init)=>{
   const h=seen(init);expect(h.get('x-orange-expected-job-version')).toBe('4');key=h.get('idempotency-key');throw new Error('response lost');
  });
  await expect(first.cancelObserved(session,'job','4',local)).rejects.toMatchObject({status:0});
  const restored=new ComputeClient(async(_path,init)=>{
   const h=seen(init);expect(h.get('x-orange-expected-job-version')).toBe('4');expect(h.get('idempotency-key')).toBe(key);
   return json({...job,execution_state:'cancelled',settlement_state:'settled',charge:'0'});
  });
  expect((await restored.cancelObserved(session,'job','7',local)).execution_state).toBe('cancelled');
  expect(local.length).toBe(0);
 });
 it('clears only a definitely stale command; rechecking status alone sends no new cancellation',async()=>{
  const local=storage();const keys:string[]=[];
  const api=new ComputeClient(async(_path,init)=>{
   const h=seen(init);keys.push(h.get('idempotency-key')!);
   return keys.length===1?json({code:'STALE_JOB_VERSION',message:'stale',request_id:'fixture',retry_class:'query_original'},412):json(job);
  });
  await expect(api.cancelObserved(session,'job','2',local)).rejects.toMatchObject({status:412,code:'STALE_JOB_VERSION'});
  expect(local.length).toBe(0);expect(keys).toHaveLength(1);
  await api.cancelObserved(session,'job','3',local);expect(keys[1]).not.toBe(keys[0]);
 });
 it('reuses a pre-upgrade receipt without changing its original precondition or raw key',async()=>{
  const local=storage(),oldJob={...job,job_id:'job:legacy'};
  local.setItem('orange-cancel-v1:'+JSON.stringify([session.user_id,session.personal_owner_id,oldJob.job_id]),'old:key');
  const api=new ComputeClient(async(_path,init)=>{
   const h=seen(init);expect(h.get('idempotency-key')).toBe('old:key');expect(h.has('x-orange-expected-job-version')).toBe(false);return json(oldJob);
  });
  await api.cancelObserved(session,oldJob.job_id,'2',local);expect(local.length).toBe(0);
 });
});

describe('owned attempt projection',()=>{
 const item={attempt_id:'attempt-1',number:1,state:'rejected',offered_at:'2026-12-02T13:00:00Z',
   prestart_outcome:'retry_capacity',retry_not_before:'2026-12-02T13:00:02Z'};
 it('reads the current owner scope with the supplied signal and preserves an empty authoritative list',async()=>{
   const fetcher=vi.fn<typeof fetch>().mockResolvedValue(json({job_id:'j:1',attempts:[]}));
   const signal=new AbortController().signal;
   await expect(new ComputeClient(fetcher,'org').attempts(session,'j:1',signal)).resolves.toEqual({job_id:'j:1',attempts:[]});
   expect(fetcher.mock.calls[0][0]).toBe('/api/v1/owners/org/jobs/j%3A1/attempts');
 });
 it('rejects a different job, nonsequential or duplicate attempts and private or inconsistent fields',async()=>{
   for(const response of [
     {job_id:'other',attempts:[item]}, {job_id:'job',attempts:[{...item,number:2}]},
     {job_id:'job',attempts:[item,{...item,number:2}]}, {job_id:'job',attempts:[{...item,lease_id:'private'}]},
     {job_id:'job',attempts:[{...item,state:'offered'}]}, {job_id:'job',attempts:[{...item,retry_not_before:null}]},
     {job_id:'job',attempts:[{...item,prestart_outcome:'unrecognized'}]},
     {job_id:'job',attempts:[{...item,prestart_outcome:'capacity_exhausted',retry_not_before:null}]}
   ]){
     const client=new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json(response)));
     await expect(client.attempts(session,'job')).rejects.toThrow();
   }
 });
});

describe('regional text offers',()=>{
 const placement={region_id:'jp' as const,model_version:'cpu',max_amount:'9007199254740993'};
 const q={...placement,estimated_input_units:1,output_limit:1};
 const price={price_version:'price-1',node_id:'worker-1',model_version:'cpu',meter_profile_digest:'a'.repeat(64),
   input_price:'9007199254740993',output_price:'1',output_limit:'32',fee_bps:2000};
 const match={price,region_id:'jp',estimated_max_amount:'9007199254742'};
 it('checks regional identity, exact microcredit ceiling, rounding and duplicate offers',async()=>{
   const api=(candidates:unknown[])=>new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json({candidates})));
   await expect(api([match]).textCapacity(q)).resolves.toEqual([match]);
   for(const invalid of [[{...match,region_id:'us'}],[{...match,estimated_max_amount:'9007199254741'}],[match,match]]){
     await expect(api(invalid).textCapacity(q)).rejects.toMatchObject({code:'UNCONFIRMED_RESPONSE'});
   }
   await expect(api([match]).textCapacity({...q,max_amount:'9007199254741'})).rejects.toThrow();
 });
 it('refuses a downgraded or replaced constrained quote without trying the ordinary route',async()=>{
   const request={request_id:'request',root_budget_id:'root',price_version:'price-1',input_upload_id:'upload',input_version_id:'version',output_limit:1};
   const quote={quote_id:'quote',root_budget_id:'root',invocation_id:'inv',price_version:'price-1',request_projection_digest:'b'.repeat(64),meter_profile_digest:'a'.repeat(64),input_units:'1',output_limit:'1',max_amount:'9007199254740993',expires_at_unix:'1888888888'};
   for(const [response,ok] of [[{quote,placement},true],[quote,false],[{quote,placement:{...placement,region_id:'us'}},false],[{quote:{...quote,max_amount:'9007199254740994'},placement},false]] as const){
     const fetcher=vi.fn<typeof fetch>().mockResolvedValue(json(response,201));const api=new ComputeClient(fetcher);
     if(ok)await expect(api.quote(session,request,placement)).resolves.toEqual(quote);
     else await expect(api.quote(session,request,placement)).rejects.toThrow();
     expect(fetcher).toHaveBeenCalledTimes(1);
     expect(fetcher.mock.calls[0][0]).toBe('/api/v1/owners/owner/constrained-text-quotes');
   }
 });
});

describe('durable Job placement receipts',()=>{
 const bound={job_id:'job',quote_id:'quote',price_version:'rev',kind:'bound',placement:{model_version:'m',region_id:'jp',max_amount:'9007199254740993'},quoted_max_amount:'9007199254740992'};
 const read=(body:unknown)=>new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json(body))).placementReceipt(session,'job');
 it('preserves a large original ceiling and distinguishes historical unspecified terms',async()=>{
   await expect(read(bound)).resolves.toEqual(bound);
   await expect(read({job_id:'job',kind:'unspecified'})).resolves.toEqual({job_id:'job',kind:'unspecified'});
 });
 it('rejects money inconsistency, cross-job responses and fabricated historical terms',async()=>{
   for(const invalid of [{...bound,quoted_max_amount:'9007199254740994'},{...bound,job_id:'other'},{...bound,kind:'unspecified'},
     {...bound,placement:{...bound.placement,max_amount:'9223372036854775808'}},{job_id:'job',kind:'unknown'}])
      await expect(read(invalid)).rejects.toThrow();
 });
});

describe('active execution quotas',()=>{
 const current={job_id:'job',allocation:'pending',user_occupied:'3',user_limit:2,payer_limit:10,blocked_by:['user']};
 const read=(value:unknown)=>new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json(value))).executionCapacity(session,'job');
 it('supports historical excess and positively occupied unknown attempts',async()=>{
   await expect(read(current)).resolves.toEqual(current);
   const unknown={...current,allocation:'unknown',blocked_by:[]};
   await expect(read(unknown)).resolves.toEqual(unknown);
 });
 it('rejects foreign jobs, fabricated capacity and unexpected private aggregate fields',async()=>{
   for(const bad of [{...current,job_id:'other'},{...current,blocked_by:[]},{...current,user_occupied:'1'},{...current,allocation:'offered'},
    {...current,payer_limit:0},{...current,user_occupied:'9223372036854775808'},{...current,other_users:3}])
       await expect(read(bad)).rejects.toThrow();
 });
});

describe('private scoped upload availability',()=>{
 const value={owner_id:'owner',user_id:'user',user_held:'7',user_limit:4,owner_limit:3,owner_has_capacity:false};
 const read=(v:unknown)=>new ComputeClient(vi.fn<typeof fetch>().mockResolvedValue(json(v))).uploadCapacity(session);
 it('retains historical occupancy above a lowered limit',async()=>{await expect(read(value)).resolves.toEqual(value);});
 it('refuses cross-actor and inconsistent or over-disclosing responses',async()=>{
   for(const v of [{...value,user_id:'other'},{...value,owner_id:'another'},{...value,user_held:'9223372036854775808'},
    {...value,owner_limit:0,owner_has_capacity:true},{...value,other_member_transfers:2}])await expect(read(v)).rejects.toThrow();
 });
});
