// Real local HTTPS site, API and WebSocket. The control file signals only when the tested membership can be revoked.
import {chromium,expect} from '@playwright/test';
import {preview} from 'vite';
import {createHash} from 'node:crypto';
import {readFileSync,writeFileSync} from 'node:fs';
import {resolve,join} from 'node:path';
import {fileURLToPath} from 'node:url';

const root=fileURLToPath(new URL('../',import.meta.url));
let input='';
for await(const chunk of process.stdin) input+=chunk;
const f=JSON.parse(input);
const upstream=new URL(f.api), origin='https://127.0.0.1:43122';
if(upstream.hostname!=='127.0.0.1'||upstream.protocol!=='http:'||!upstream.port||f.origin!==origin)
  throw Error('Expected the dedicated local services');
const tls=resolve(root,'../../.local/tls');
const server=await preview({root,configFile:false,logLevel:'silent',build:{outDir:process.env.ORANGE_ATTEMPTS_STATIC_SITE||'dist'},
  preview:{host:'127.0.0.1',port:43122,strictPort:true,
    https:{key:readFileSync(join(tls,'key.pem')),cert:readFileSync(join(tls,'cert.pem'))},
    proxy:{'/api/v1/':{target:upstream.origin,changeOrigin:false,ws:true}}}});
let browser,observations;
try{
  browser=await chromium.launch({channel:'chrome',headless:true});
  async function session(cookie){
    const [name,...values]=cookie.split('=');
    if(name!=='__Host-orange-user'||!values.length) throw Error('Missing private session');
    const ctx=await browser.newContext({baseURL:origin,ignoreHTTPSErrors:true});
    await ctx.addCookies([{name,value:values.join('='),url:origin,httpOnly:true,secure:true,sameSite:'Lax'}]);
    return ctx;
  }
  const owner=await session(f.cookie), outsider=await session(f.other_cookie);
  const url='/organizations/'+encodeURIComponent(f.owner)+'/tasks?job='+encodeURIComponent(f.job);
  const page=await owner.newPage(), second=await outsider.newPage();
  const forbidden=new Set();
  for(const p of [page,second]) p.on('request',r=>{if(new URL(r.url()).origin!==origin) forbidden.add(new URL(r.url()).origin)});
  const replacementAttempts=new Map();
  let snapshotSeen=false;
  page.on('websocket',socket=>{
    socket.on('framereceived',({payload})=>{
      if(typeof payload!=='string')return;
      const {history}=JSON.parse(payload);
      if(history?.job?.job_id===f.job && history.kind==='snapshot')snapshotSeen=true;
      if(history?.job_id===f.job && history.kind==='page'){
        for(const event of history.events)if(event.event_type==='job.attempt_reset')
          replacementAttempts.set(event.event_id,event.attempt_id);
      }
    });
  });
  const main=await page.goto(url);
  if(!main||main.status()!==200)throw Error('Local site document unavailable');
  const indexDigest=buffer=>createHash('sha256').update(buffer).digest('hex');
  const expected=readFileSync(resolve(root,process.env.ORANGE_ATTEMPTS_STATIC_SITE||'dist','index.html'));
  const indexSha=indexDigest(await main.body());
  if(indexSha!==indexDigest(expected))throw Error('Browser did not receive the selected static index');
  await page.getByText('执行尝试',{exact:true}).click();
  await expect(page.getByText('尚无分配记录。',{exact:true})).toBeVisible();
  await expect.poll(()=>snapshotSeen).toBe(true);
  await page.getByText('模型并发额度',{exact:true}).click();
  await expect(page.getByText('当前受你的跨账户模型上限限制。',{exact:true})).toBeVisible();
  await expect(page.getByText('0 / 0',{exact:true})).toBeVisible();
  writeFileSync(join(f.control,'watching'),'ready',{flag:'wx',mode:0o600});
  async function verifyRows(open){
    if(!open)await page.getByText('执行尝试',{exact:true}).click();
    const rows=page.getByRole('list',{name:'已记录的分配'}).getByRole('listitem');
    await expect(rows).toHaveCount(3,{timeout:35000});
    for(let i=0;i<3;i++){
      await expect(rows.nth(i)).toContainText('第 '+(i+1)+' 次 · 分配被拒绝');
      await expect(rows.nth(i)).toContainText(i===2?'三次分配均遇到槽位占用':'槽位暂时被占用');
    }
    await expect(page.getByText(/最早可重派时间/)).toHaveCount(2);
  }
  await verifyRows(true);
  await expect.poll(()=>new Set(replacementAttempts.values()).size).toBe(2);
  if([...replacementAttempts.values()].some(id=>typeof id!=='string'))throw Error('Missing replacement identity');
  await page.reload();
  await verifyRows(false);
  await page.getByText('模型并发额度',{exact:true}).click();
  await expect(page.getByText('0 / 2',{exact:true})).toBeVisible();
  await page.getByText('原报价条件',{exact:true}).click();
  await expect(page.getByText('此作业未记录地区约束报价。',{exact:true})).toBeVisible();
  await second.goto('/tasks');
  await second.getByRole('button',{name:'查看任务 '+f.other_job,exact:true}).click();
  await second.getByText('执行尝试',{exact:true}).click();
  await expect(second.getByText('尚无分配记录。',{exact:true})).toBeVisible();
  await second.goto(url);
  await expect(second.getByText('任务暂不可读',{exact:true})).toBeVisible();
  await expect(second.getByText('执行尝试',{exact:true})).toHaveCount(0);
  await expect(second.getByText('原报价条件',{exact:true})).toHaveCount(0);
  await expect(second.getByText('模型并发额度',{exact:true})).toHaveCount(0);
  writeFileSync(join(f.control,'read-complete'),'ready',{flag:'wx',mode:0o600});
  await expect(page.getByRole('list',{name:'已记录的分配'})).toHaveCount(0,{timeout:20000});
  await expect(page.getByText('当前身份无法读取团队任务',{exact:true})).toBeVisible({timeout:20000});
  await expect(page.getByText('此作业未记录地区约束报价。',{exact:true})).toHaveCount(0);
  await expect(page.getByText('模型并发额度',{exact:true})).toHaveCount(0);
  console.log(JSON.stringify({execution_capacity_scope:'original_submitter',blocked_user:true,reopened:true,denied_foreign:true,hidden_after_revocation:true,index_sha256:indexSha}));
  if(forbidden.size)throw Error('Unexpected external browser request');
  observations={owned_attempt_rows:3,index_sha256:indexSha,visible_retry_times:2,after_reload:3,live_resets:replacementAttempts.size,personal_empty:true,foreign_job_denied:true,revoked_rows:0,external_origins:0};
}finally{
  await browser?.close();
  await server.close();
}
console.log(JSON.stringify(observations));
