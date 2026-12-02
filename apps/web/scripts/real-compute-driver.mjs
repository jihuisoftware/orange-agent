// Real browser/API/model acceptance driver. The private caller supplies explicit
// user-session, price and enrollment fixtures; no OIDC or payment certification.
import {computePrivacyWitness} from './compute-privacy-witness.mjs';
import { chromium } from '@playwright/test';
import { readFileSync, writeFileSync, statSync, realpathSync, existsSync } from 'node:fs';
import { resolve, relative, extname, dirname, isAbsolute } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createServer } from 'node:https';
import { request as proxyRequest } from 'node:http';
import { createHash } from 'node:crypto';
if(process.version!=='v22.23.2')throw Error('Pinned Node22.23.2 required');
const file=process.argv[2];if(!file||(statSync(file).mode&0o077))throw Error('Private fixture file required');
const f=JSON.parse(readFileSync(file,'utf8')), api=new URL(f.api), origin=new URL(f.origin);
if(api.protocol!=='http:'||api.hostname!=='127.0.0.1'||api.username||api.password||api.pathname!=='/'||api.search||api.hash||!['https://127.0.0.1:43127','https://127.0.0.1:43128'].includes(origin.origin))throw Error('Dedicated loopback services required');
if(typeof f.cookie!=='string'||!f.cookie.startsWith('__Host-orange-user='))throw Error('Explicit user-session fixture required');
const app=resolve(dirname(fileURLToPath(import.meta.url)),'..'),dist=realpathSync(process.env.ORANGE_WEB_COMPUTE_STATIC_SITE??resolve(app,'dist'));
const tls=resolve(app,'../../.local/tls'),output=resolve(dirname(file),'browser-result.json');
const payer=f.team?.owner??f.owner;
const taskRoute=f.team?'/organizations/'+encodeURIComponent(payer)+'/budgets/'+encodeURIComponent(f.team.budget)+'/text':'/tasks';
const title=f.team?'团队文本任务':'模型任务';
const recoveryKey='orange-compute-v1:'+JSON.stringify(f.team?[f.user,payer,f.team.budget]:[f.user,payer]);
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
const write=(name,value)=>writeFileSync(resolve(dirname(file),name),value,{mode:0o600});
const sensitive='private-fixture@example.test';
const witness=computePrivacyWitness(origin,sensitive);
let browser,page,installedIndexSha256;const failedResponses=[];
const server=createServer({key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},(req,res)=>{
 try{
  const url=new URL(req.url,origin);
  if(!req.url.startsWith('/')||url.origin!==origin.origin){res.writeHead(400);res.end();return;}
  if(witness.observe(req,res))return;
  if(url.pathname.startsWith('/api/v1/')){
   const proxy=proxyRequest(new URL(req.url,api),{method:req.method,headers:{...req.headers,host:api.host}},upstream=>{res.writeHead(upstream.statusCode??502,upstream.headers);upstream.pipe(res);});
   proxy.on('error',()=>{if(!res.headersSent)res.writeHead(502);res.end();});req.on('aborted',()=>proxy.destroy());req.pipe(proxy);return;
  }
  if(!['GET','HEAD'].includes(req.method)||url.pathname.startsWith('/admin/')){res.writeHead(404);res.end();return;}
  let path=resolve(dist,'.'+decodeURIComponent(url.pathname));const rel=relative(dist,path);
  if(rel.startsWith('..')||isAbsolute(rel)||rel.split('/').some(part=>part.startsWith('.'))){res.writeHead(404);res.end();return;}
  try{if(!statSync(path).isFile())path=resolve(dist,'index.html');}catch{if(extname(path)){res.writeHead(404);res.end();return;}path=resolve(dist,'index.html');}
  const actual=realpathSync(path),inside=relative(dist,actual);if(inside.startsWith('..')||isAbsolute(inside)){res.writeHead(404);res.end();return;}
  const types={'.html':'text/html; charset=utf-8','.js':'text/javascript; charset=utf-8','.css':'text/css; charset=utf-8','.svg':'image/svg+xml','.json':'application/json'};
  const bytes=readFileSync(actual);res.writeHead(200,{'Content-Type':types[extname(actual)]??'application/octet-stream','Content-Length':bytes.length,'Cache-Control':'no-store','X-Content-Type-Options':'nosniff'});res.end(req.method==='HEAD'?undefined:bytes);
 }catch{res.writeHead(400);res.end();}
});
async function inspectClock(label, expectedBasis, message) {
 const panel = page.locator('details').filter({has:page.getByText(label,{exact:true})});
 const pending = page.waitForResponse(r=>new URL(r.url()).pathname.endsWith('/retention'));
 await panel.locator('summary').click();
 const response=await pending, clock=await response.json();
 if(response.status()!==200 || clock.basis!==expectedBasis || BigInt(clock.due_unix)-BigInt(clock.anchor_unix)!==86400n){
   throw Error('Unexpected object retention basis or deadline');
 }
 await panel.getByText(message,{exact:true}).waitFor();
 if(await panel.locator('time').getAttribute('datetime')!==new Date(Number(clock.due_unix)*1000).toISOString())throw Error('Displayed deadline differs from authorized version');
 await panel.locator('summary').click();
 return clock;
}
try{
 await new Promise((ok,bad)=>{server.once('error',bad);server.listen(Number(origin.port),'127.0.0.1',ok);});
 browser=await chromium.launch({channel:'chrome',headless:true});const context=await browser.newContext({baseURL:origin.origin,ignoreHTTPSErrors:true,serviceWorkers:'block',viewport:{width:1440,height:1100}});
 await context.addCookies([{name:'__Host-orange-user',value:f.cookie.slice('__Host-orange-user='.length),url:origin.origin,httpOnly:true,secure:true,sameSite:'Lax'}]);
 if(process.env.ORANGE_WEB_COMPUTE_STATIC_SITE){
   const entry=await context.request.get('/index.html');
   if(entry.status()!==200 || !(await entry.body()).equals(readFileSync(resolve(dist,'index.html'))))throw Error('Installed index mismatch');
   installedIndexSha256=hash(await entry.body());
   console.log('PASS private traffic monitor serving the verified static site');
 }
 await witness.attach(context);
 page=await context.newPage();page.on('response',r=>{const url=new URL(r.url());if(url.pathname.startsWith('/api/v1/')&&r.status()>=400)failedResponses.push({path:url.pathname,status:r.status()});});await page.goto(f.team?'/organizations/'+encodeURIComponent(payer):taskRoute);
 if(f.team)await page.getByRole('link',{name:'使用这笔团队预算运行文本任务'}).click();
 await page.getByRole('heading',{name:title,exact:true}).waitFor();
 const sessionResponse=await page.request.get('/api/v1/session');if(sessionResponse.status()!==200)throw Error('Actual user session rejected');const session=await sessionResponse.json();if(session.user_id!==f.user||session.personal_owner_id!==f.owner)throw Error('Actor mismatch');
 if(f.team){
  const selected=page.getByRole('combobox',{name:'团队预算'});
  if(!await selected.isDisabled()||await selected.inputValue()!==f.team.budget)throw Error('Member budget was not fixed to authorized allocation');
 }else await page.getByRole('combobox',{name:'个人预算'}).selectOption(f.budget);
 await page.getByRole('combobox',{name:'可用模型'}).selectOption(f.price);
 const catalogue = page.waitForResponse(r => new URL(r.url()).pathname === '/api/v1/models');
 const modelSummary = page.getByText('模型来源和计费限制', {exact:true});
 await modelSummary.click();
 const catalogueReply=await catalogue;
 if(catalogueReply.status()!==200)throw Error('Current model catalogue unavailable');
 const models=await catalogueReply.json();
 const model=models.data.find(row=>row.offers.some(offer=>offer.price_version===f.price));
 if(!model||model.license!=='Apache-2.0'||model.repository!=='Qwen/Qwen2.5-0.5B-Instruct-GGUF'||
    model.model_sha256!=='74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db')throw Error('Unexpected licensed model identity');
 await page.getByText(model.model_sha256,{exact:true}).waitFor();
 await page.getByText(model.license,{exact:true}).waitFor();
 await modelSummary.click();

 let inputWrites=0,unreviewedSecret=false,uploadedDigest;
 await witness.positiveControl(page);
 page.on('request',req=>{
   if(!['POST','PUT','PATCH'].includes(req.method())||!new URL(req.url()).pathname.startsWith('/api/v1/'))return;
   inputWrites++;
   const body=req.postDataBuffer();
   if(body?.includes(Buffer.from(sensitive)))unreviewedSecret=true;
   if(req.method()==='PUT'&&new URL(req.url()).pathname.endsWith('/content'))uploadedDigest=createHash('sha256').update(body).digest('hex');
 });
 await page.getByRole('textbox',{name:'任务文本',exact:true}).fill(witness.localMarker);
 await page.getByRole('textbox',{name:'任务文本',exact:true}).blur();
 if(!await page.getByRole('button',{name:'批准上传并获取报价'}).isDisabled())throw Error('Local-only content was eligible for upload');
 await page.getByRole('textbox',{name:'任务文本',exact:true}).fill('Say a short greeting.');
 if(!await page.getByRole('button',{name:'批准上传并获取报价'}).isDisabled())throw Error('Local-only editing allowed transmission');
 await page.getByRole('combobox',{name:'文本处理方式'}).selectOption('original');
 await page.getByRole('button',{name:'在本机生成上传预览'}).click();
 await page.getByRole('region',{name:'上传内容预览'}).waitFor();
 if(inputWrites!==0)throw Error('Preview sent a remote mutation');
 const previewQuoteResponse=page.waitForResponse(r=>r.request().method()==='POST'&&new URL(r.url()).pathname.endsWith('/text-quotes'));
 await page.getByRole('button',{name:'批准上传并获取报价',exact:true}).click();const previewResponse=await previewQuoteResponse;if(previewResponse.status()!==201)throw Error('Preview quote failed');const previewQuote=await previewResponse.json();await page.getByTestId('quote-maximum').waitFor();
 const original=await page.evaluate(key=>JSON.parse(sessionStorage.getItem(key)),recoveryKey);
 const withdrawalResponse=page.waitForResponse(r=>r.request().method()==='POST'&&new URL(r.url()).pathname.endsWith('/withdraw'));
 await page.getByRole('button',{name:'删除未提交输入',exact:true}).click();const withdrawalHttp=await withdrawalResponse;if(withdrawalHttp.status()!==200)throw Error('Pre-admission withdrawal rejected');const withdrawal=await withdrawalHttp.json();if(!withdrawal.prevented||!withdrawal.receipt_id||withdrawal.job!==null)throw Error('No authoritative prevention receipt');
 await page.getByRole('button',{name:'批准上传并获取报价',exact:true}).waitFor();
 const originalBody={root_budget_id:previewQuote.root_budget_id,invocation_id:previewQuote.invocation_id,purpose:'primary',quote_id:previewQuote.quote_id,request_projection_digest:previewQuote.request_projection_digest};
 const blocked=await page.request.post('/api/v1/owners/'+encodeURIComponent(payer)+'/jobs',{data:originalBody,headers:{Origin:origin.origin,'X-CSRF-Token':session.csrf_token,'Idempotency-Key':original.submit_key}});if(blocked.status()!==409||(await blocked.json()).code!=='INVOCATION_WITHDRAWN')throw Error('Late original submission crossed the barrier');
 // Changing or withdrawing a preview must discard its upload authority before any second request.
 let placementVerified=false;
 if(f.placement_region){
    await page.getByRole('checkbox',{name:'限定执行地区和费用'}).check();
    await page.getByRole('combobox',{name:'指定模型版本'}).fill(model.model_version);
    await page.getByRole('combobox',{name:'执行地区'}).selectOption('hk');
    await page.getByRole('textbox',{name:'费用上限（积分）'}).fill('0.001');
    await page.getByRole('textbox',{name:'预计输入单元'}).fill('11');
    await page.getByRole('button',{name:'查询空闲节点'}).click();
    await page.getByText('当前没有符合全部条件的空闲节点。',{exact:true}).waitFor();
    await page.getByRole('combobox',{name:'执行地区'}).selectOption(f.placement_region);
    await page.getByRole('button',{name:'查询空闲节点'}).click();
    await page.getByRole('combobox',{name:'符合条件的节点'}).selectOption(f.price);
 }
 const priorWrites=inputWrites;
 await page.getByRole('textbox',{name:'任务文本',exact:true}).fill('Please greet '+sensitive);
 await page.getByRole('combobox',{name:'文本处理方式'}).selectOption('redacted');
 await page.getByRole('textbox',{name:'需遮盖的原文片段'}).fill(sensitive);
 await page.getByRole('button',{name:'在本机生成上传预览'}).click();
 await page.getByRole('region',{name:'上传内容预览'}).waitFor();
 await page.getByRole('textbox',{name:'任务文本',exact:true}).fill('Say a short greeting. Contact: '+sensitive);
 if(!await page.getByRole('button',{name:'批准上传并获取报价'}).isDisabled())throw Error('Text edit retained old approval');
 await page.getByRole('button',{name:'在本机生成上传预览'}).click();
 const area=page.getByRole('region',{name:'上传内容预览'});await area.waitFor();
 const disclosure=await page.locator('main').innerText();
 if(!disclosure.includes('本次最高预留为 0')||!disclosure.includes('可读取这些明文')||!disclosure.includes('遮盖后仍可能保留可识别信息'))throw Error('Missing disclosures before real transfer');
 if(!(await area.innerText()).includes(payer)||!(await area.innerText()).includes('执行节点'))throw Error('Missing original destination or payer before transfer');
 const exact=await area.locator('pre').innerText(), expectedHash=await area.locator('code').innerText();
 if(exact.includes(sensitive)||!exact.includes('[已遮盖]')||createHash('sha256').update(exact).digest('hex')!==expectedHash||inputWrites!==priorWrites)throw Error('Incorrect scoped preview');

 const feeReply=page.waitForResponse(r=>{const u=new URL(r.url());return r.request().method()==='GET' && u.pathname.endsWith('/funding') && u.searchParams.get('include')==='fee_split';});
 const constrainedReceipt=f.placement_region?page.waitForResponse(r=>r.request().method()==='POST'&&new URL(r.url()).pathname.endsWith('/constrained-text-quotes')).then(async r=>({status:r.status(),bound:await r.json()})):null;
 const uploaded=page.waitForResponse(r=>r.request().method()==='PUT'&&new URL(r.url()).pathname.endsWith('/content'));
 await page.getByRole('button',{name:'批准上传并获取报价',exact:true}).click();const uploadResponse=await uploaded;if(uploadResponse.status()!==200)throw Error('Actual input upload failed');const input=await uploadResponse.json();
 if(uploadedDigest!==expectedHash||unreviewedSecret)throw Error('Uploaded bytes differ from the locally authorized projection');
 const sessionData=await page.evaluate(()=>Object.values(sessionStorage).join(' '));
 if(sessionData.includes(sensitive)||sessionData.includes('Say a short greeting. Contact:'))throw Error('Raw input or review terms persisted');
 console.log(JSON.stringify({default_local_only:true,changed_preview_revoked:true,redacted_upload_matches_digest:true,raw_literal_sent:false}));
 await page.getByTestId('quote-maximum').waitFor();const submitted=page.waitForResponse(r=>r.request().method()==='POST'&&new URL(r.url()).pathname.endsWith('/jobs'));
 const funding=page.getByRole('region',{name:'原报价资金核对'});await funding.getByText('费用归属',{exact:true}).waitFor();
 const feeResponse=await feeReply;
 if(feeResponse.status()!==200)throw Error('Original quote breakdown was rejected');
 const split=await feeResponse.json();
 const ceiling=BigInt(split.funding.max_microcredits), fee=ceiling*2000n/10000n;
 if(split.fee_bps!==2000 || BigInt(split.maximum_platform_fee)!==fee || BigInt(split.maximum_provider_share)!==ceiling-fee)throw Error('Incorrect server fee allocation');
 const credits=units=>`${units/1000000n}${units%1000000n ? '.'+(units%1000000n).toString().padStart(6,'0').replace(/0+$/,'') : ''} 积分`;
 for(const [label,amount] of [['按最高报价计算的平台费用（20%）',fee],['按最高报价计算的提供方份额',ceiling-fee]]){
    const term=funding.getByText(label,{exact:true});
    if((await term.locator('xpath=following-sibling::dd[1]').innerText())!==credits(amount))throw Error('Rendered amount differs from original allocation');
 }
 const confirmedPlacement=await constrainedReceipt;
 console.log('PASS browser verified both components of the original maximum text quote');
 if(f.team){
    if(await funding.getByText('账户可用余额',{exact:true}).count())throw Error('Ordinary member saw the team wallet balance');
    const stored=await page.evaluate(key=>JSON.parse(sessionStorage.getItem(key)),recoveryKey);
    if(stored.owner!==payer||stored.budget!==f.team.budget||stored.confirmed)throw Error('Incorrect original team request');
    await page.goto('/tasks');
    await page.getByRole('heading',{name:'模型任务',exact:true}).waitFor();
    if(await page.getByRole('heading',{name:'原任务请求',exact:true}).count())throw Error('Personal route adopted a team request');
    await page.goto(taskRoute);
    await page.getByRole('button',{name:'核对原任务',exact:true}).click();
    await funding.getByText('费用归属',{exact:true}).waitFor();
    const reopened=await page.evaluate(key=>JSON.parse(sessionStorage.getItem(key)),recoveryKey);
    if(reopened.quote.quote_id!==stored.quote.quote_id||reopened.invocation!==stored.invocation||reopened.confirmed)throw Error('Reload changed or submitted team request');
 }else await funding.getByText('账户可用余额',{exact:true}).waitFor();
 if(confirmedPlacement){
    const {status,bound}=confirmedPlacement;
    if(status!==201||bound.placement?.region_id!==f.placement_region||bound.placement?.model_version!==model.model_version||
       bound.placement?.max_amount!=='1000'||BigInt(bound.quote.max_amount)>1000n)throw Error('Actual placement did not match the approved terms');
    const cached=()=>page.evaluate(key=>JSON.parse(sessionStorage.getItem(key)),recoveryKey);
    const originalPlacement=await cached();
    await page.reload();
    await page.getByRole('button',{name:'核对原任务',exact:true}).click();
    await funding.getByText('费用归属',{exact:true}).waitFor();
    const persisted=await cached();
    if(originalPlacement.quote.quote_id!==bound.quote.quote_id||persisted.quote.quote_id!==bound.quote.quote_id||persisted.confirmed||
      persisted.placement?.region_id!==f.placement_region||persisted.placement?.max_amount!=='1000'||persisted.placement?.model_version!==model.model_version)
      throw Error('Restored placement changed');
    await page.locator('.placement-terms').filter({hasText:'日本'}).waitFor();
    placementVerified=true;
 }
 const actualDeadline=await page.locator('.quote-card time').getAttribute('datetime');
 if(!actualDeadline || Date.parse(actualDeadline)<=Date.now() || !await page.locator('.quote-card').getByText(/价格版本/).count())throw Error('Quote deadline or price version unavailable before submission');
 console.log(JSON.stringify({disclosedBeforeUpload:true,plainTextRiskVisible:true,dataTransferHold:'0',payerAndNodeShown:true,originalQuoteDeadlineVisible:true}));
 if(!(await funding.innerText()).includes(payer))throw Error('Wrong payer in funding view');
 const originalClock=await inspectClock('输入保留期限','published','从发布输入起保留 24 小时');
 await page.getByRole('button',{name:'确认并提交原请求',exact:true}).click();let response=await submitted;
 let admissionKeyReused=false;
 if(f.admission_test){
    const firstKey=response.request().headers()['idempotency-key'], firstBody=response.request().postDataJSON();
    if(response.status()!==429||(await response.json()).code!=='OPEN_JOB_LIMIT'||response.headers()['retry-after']!=='5')throw Error('Missing authoritative quota refusal');
    await page.getByText('未结作业已达上限，本次未新增冻结。容量恢复后可核对并重新确认原报价。',{exact:true}).waitFor();
    writeFileSync(resolve(dirname(file),'admission-denied'),'received',{flag:'wx',mode:0o600});
    const deadline=Date.now()+15000;
    while(!existsSync(resolve(dirname(file),'admission-open'))){if(Date.now()>deadline)throw Error('Quota recovery deadline');await new Promise(r=>setTimeout(r,50));}
    await page.getByRole('button',{name:'核对原任务',exact:true}).click();
    await page.getByRole('button',{name:'确认并提交原请求',exact:true}).waitFor();
    const [retry]=await Promise.all([page.waitForResponse(r=>r.request().method()==='POST'&&new URL(r.url()).pathname.endsWith('/jobs')),
      page.getByRole('button',{name:'确认并提交原请求',exact:true}).click()]);
    response=retry;
    if(response.request().headers()['idempotency-key']!==firstKey||JSON.stringify(response.request().postDataJSON())!==JSON.stringify(firstBody))throw Error('Quota retry replaced original purchase');
    admissionKeyReused=true;
 }
 if(response.status()!==200)throw Error('Actual model Job not accepted');const job=await response.json();
 if(f.team)await page.getByRole('link',{name:'查看团队任务结果'}).click();
 await page.getByTestId('model-result-text').waitFor({timeout:60000});const text=await page.getByTestId('model-result-text').innerText();if(!text.trim())throw Error('No actual model output rendered');
 const outputClock=await inspectClock('结果保留期限','response_commit','从提交交付结果起保留 24 小时');
 const base=`/api/v1/owners/${encodeURIComponent(payer)}`;
 const metadataResponse=await page.request.get(`${base}/jobs/${encodeURIComponent(job.job_id)}/result`);if(metadataResponse.status()!==200)throw Error('Result metadata denied');const artifact=await metadataResponse.json();
 const content=await page.request.get(`${base}/uploads/${encodeURIComponent(artifact.upload_id)}/content?version_id=${encodeURIComponent(artifact.version_id)}`);if(content.status()!==200)throw Error('Result bytes denied');const bytes=await content.body();
 if(hash(bytes)!==artifact.sha256||bytes.length.toString()!==artifact.size_bytes||JSON.parse(bytes).text!==text)throw Error('Displayed output differs from committed bytes');
 const inputContent=await page.request.get(`${base}/uploads/${encodeURIComponent(input.upload_id)}/content?version_id=${encodeURIComponent(input.version_id)}`);if(inputContent.status()!==200)throw Error('Original input denied');const inputBytes=await inputContent.body();if(hash(inputBytes)!==input.sha256)throw Error('Original input changed');
 write('browser-input.json',inputBytes);write('browser-output.json',bytes);
 await page.getByText(/已记费用/).waitFor();
 const settledResponse=await page.request.get(`${base}/jobs/${encodeURIComponent(job.job_id)}`);const settled=await settledResponse.json();if(settled.settlement_state!=='settled'||settled.charge===null)throw Error('Actual settlement missing');
 const lateWithdrawal=await page.request.post(`${base}/invocations/${encodeURIComponent(job.invocation_id)}/withdraw`,{data:response.request().postDataJSON(),headers:{Origin:origin.origin,'X-CSRF-Token':session.csrf_token,'Idempotency-Key':response.request().headers()['idempotency-key']}});
 if(lateWithdrawal.status()!==200)throw Error('Late withdrawal reconciliation failed');const retained=await lateWithdrawal.json();if(retained.prevented||retained.job?.execution_state!=='succeeded'||retained.job?.charge!==settled.charge)throw Error('Late withdrawal changed committed delivery or charge');
 await page.screenshot({path:resolve(dirname(file),'browser-model-result.png'),fullPage:true});
 const removed=await page.request.delete(`${base}/uploads/${encodeURIComponent(input.upload_id)}`,{headers:{Origin:origin.origin,'X-CSRF-Token':session.csrf_token,'Idempotency-Key':input.upload_id}});if(removed.status()!==200)throw Error('Actual deletion rejected');
 await page.getByRole('button',{name:f.team?'刷新团队任务':'刷新任务'}).click();await page.getByText('结果暂不可读',{exact:true}).waitFor();if(await page.getByTestId('model-result-text').count())throw Error('Deleted source output remained visible');await page.getByRole('heading',{name:f.team?'我的团队任务':'模型任务',exact:true}).waitFor();
 let freshPlacementReceipt=false;
 if(confirmedPlacement) {
    const fresh=await browser.newContext({baseURL:origin.origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
    try {
      await witness.attach(fresh);
      await fresh.addCookies(await context.cookies(origin.origin));
      const tab=await fresh.newPage();
      await tab.goto(f.team?`/organizations/${encodeURIComponent(payer)}/tasks?job=${encodeURIComponent(job.job_id)}`:'/tasks');
      if(!f.team)await tab.getByRole('button',{name:`查看任务 ${job.job_id}`,exact:true}).click();
      if(await tab.evaluate(key=>sessionStorage.getItem(key),recoveryKey)!==null)throw Error('Independent client retained the purchase intent');
      const path=`${base}/jobs/${encodeURIComponent(job.job_id)}/placement`;
      const [received]=await Promise.all([tab.waitForResponse(r=>new URL(r.url()).pathname===path&&r.request().method()==='GET'),
        tab.getByText('原报价条件',{exact:true}).click()]);
      const view=await received.json(),quote=confirmedPlacement.bound.quote;
      if(received.status()!==200||received.headers()['cache-control']!=='no-store'||view.kind!=='bound'||view.job_id!==job.job_id||
         view.quote_id!==quote.quote_id||view.price_version!==quote.price_version||view.placement.region_id!==f.placement_region||
         view.placement.model_version!==model.model_version||view.placement.max_amount!=='1000'||view.quoted_max_amount!==quote.max_amount)
         throw Error('Fresh client received a different original quote');
      const panel=tab.locator('dl[aria-label="已接受的报价条件"]');
      for(const value of ['日本',model.model_version,quote.price_version,quote.quote_id,'0.001 积分'])await panel.getByText(value,{exact:true}).first().waitFor();
      freshPlacementReceipt=true;
    } finally {await fresh.close();}
 }
 writeFileSync(output,JSON.stringify({admission_key_reused:admissionKeyReused,placement_verified:placementVerified,fresh_placement_receipt:freshPlacementReceipt,privacy_capture:{...witness.receipt(),installedIndexSha256},fee_quote_id:split.funding.quote_id,fee_bps:split.fee_bps,maximum_platform_fee:split.maximum_platform_fee,maximum_provider_share:split.maximum_provider_share,input_retention_basis:originalClock.basis,output_retention_basis:outputClock.basis,reviewed_model_digest:model.model_sha256,reviewed_model_license:model.license,disclosed_before_upload:true,plaintext_warning_visible:true,upload_maximum_microcredits:"0",payer_and_node_shown:true,original_quote_deadline_visible:true,team_budget_recovery:!!f.team,prevented_invocation:previewQuote.invocation_id,withdrawal_receipt:withdrawal.receipt_id,late_withdrawal_preserved:true,job_id:job.job_id,invocation_id:job.invocation_id,quote_id:response.request().postDataJSON().quote_id,input_upload_id:input.upload_id,input_version_id:input.version_id,output_artifact_id:artifact.artifact_id,output_sha256:artifact.sha256,text_sha256:hash(Buffer.from(text)),content_denied_after_deletion:true})+'\n',{mode:0o600});
 console.log('PASS actual browser withdrawal barrier, late-submit refusal, upload/quote/confirmation/Job/result, retained late-withdrawal charge and deletion denial; session/price/enrollment fixtures, no real payment or hosted Agent certification');
}catch(error){
 try{if(page){write('browser-error.txt',JSON.stringify({error:String(error),responses:failedResponses,main:await page.locator('main').innerText()})+'\n');await page.screenshot({path:resolve(dirname(file),'browser-failed.png'),fullPage:true});}}catch{}
 throw error;
}finally{if(browser)await browser.close();server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
