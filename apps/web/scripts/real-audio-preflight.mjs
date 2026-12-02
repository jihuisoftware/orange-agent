import { chromium } from '@playwright/test';
import { preview } from 'vite';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root=fileURLToPath(new URL('../',import.meta.url));
const tls=resolve(root,'../../.local/tls');
let input='';
for await (const chunk of process.stdin) input+=chunk;
const f=JSON.parse(input);
const api=new URL(f.api);
if (api.protocol!=='http:' || api.hostname!=='127.0.0.1' || !api.port ||
    f.origin!=='https://127.0.0.1:43122') throw new Error('Private loopback origins required');
const site=resolve(f.installed_site??resolve(root,'dist'));
const server=await preview({root,build:{outDir:site},configFile:false,logLevel:'silent',preview:{
  host:'127.0.0.1',port:43122,strictPort:true,
  https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},
  proxy:{'/api/v1/':{target:api.origin,changeOrigin:false}},
}});
let browser;
try {
  browser=await chromium.launch({channel:'chrome',headless:true});
  const context=await browser.newContext({baseURL:f.origin,ignoreHTTPSErrors:true,viewport:{width:1160,height:880}});
  await context.addCookies([{name:'__Host-orange-user',value:f.token,url:f.origin,secure:true,httpOnly:true,sameSite:'Lax'}]);
  const page=await context.newPage();page.setDefaultTimeout(18000);
  if(f.installed_site){
    const served=await context.request.get('/index.html');
    if(served.status()!==200 || !(await served.body()).equals(readFileSync(resolve(site,'index.html'))))throw Error('Installed Web entry point differs');
    console.log('PASS serving the extracted user Web index for audio recovery');
  }
  await page.goto('/tasks');
  await page.getByRole('link',{name:'音频预检'}).click();
  await page.getByLabel('本地文件').setInputFiles(f.sample);
  async function preflight(button, expected) {
    // Keep the interaction/render deadline distinct from the application's bounded decode request.
    const [request]=await Promise.all([
      page.waitForRequest(r=>new URL(r.url()).pathname.endsWith('/transcription-measurements') && r.method()==='POST'),
      page.getByRole('button',{name:button,exact:true}).click(),
    ]);
    let timeout;
    try {
      const measured=async()=>{
        const response=await request.response();
        if(!response || response.status()!==200)throw new Error('Audio measurement HTTP '+(response?.status()??'interrupted'));
        const result=await response.json();
        if(result.audio_sha256!==f.sha || result.duration_ms!=='11000' || result.source_samples!=='176000' ||
           (expected && (result.artifact_id!==expected.artifact_id || result.version_id!==expected.version_id)))throw new Error('Wrong immutable input, version or duration');
        return result;
      };
      return await Promise.race([measured(),new Promise((_,reject)=>{timeout=setTimeout(()=>reject(new Error('Audio decode response deadline exceeded')),90000);})]);
    } finally {clearTimeout(timeout);}
  }
  const first=await preflight('上传并预检');
  await page.getByText('11000 毫秒',{exact:true}).waitFor();
  const upload=await page.getByLabel('上传编号').inputValue();
  await page.screenshot({path:f.screenshot,fullPage:true});
  await page.reload();
  await page.getByLabel('上传编号').fill(upload);
  await preflight('预检已有音频',first);
  await page.getByText('11000 毫秒',{exact:true}).waitFor();
  const removed=await context.request.delete('/api/v1/owners/'+encodeURIComponent(f.owner)+'/uploads/'+encodeURIComponent(upload),
      {headers:{Origin:f.origin,'X-CSRF-Token':f.csrf,'Idempotency-Key':upload}});
  if(removed.status()!==200 || (await removed.json()).state!=='deleted')throw new Error('Fixture deletion failed');
  await page.getByText('当前无法确认源音频的读取权限。',{exact:true}).waitFor();
  if(await page.getByText('11000 毫秒',{exact:true}).count())throw new Error('Stale source measurement remained visible');
  await page.getByLabel('本地文件').setInputFiles(f.sample);
  const fresh=await preflight('上传并预检');
  await page.getByText('11000 毫秒',{exact:true}).waitFor();
  const second=await page.getByLabel('上传编号').inputValue();
  if(second===upload || fresh.version_id===first.version_id)throw Error('Second fixture must be independent');
  await page.reload();
  await page.getByLabel('上传编号').fill(second);
  await page.evaluate(()=>{
    window.staleMeasurementVisible=false;
    function containsValue(node){return node.textContent?.includes('11000 毫秒');}
    new MutationObserver(changes=>{
      if(changes.some(change=>[...change.addedNodes,change.target].some(containsValue)))window.staleMeasurementVisible=true;
    }).observe(document.body,{childList:true,characterData:true,subtree:true});
  });
  const racePath='/api/v1/owners/'+encodeURIComponent(f.owner)+'/uploads/'+encodeURIComponent(second);
  let released=false;
  await page.route('**'+racePath+'/transcription-measurements',async route=>{
    const real=await route.fetch({timeout:90000});
    if(real.status()!==200)throw Error('Expected a completed real decode');
    const retired=await context.request.delete(racePath,{headers:{Origin:f.origin,'X-CSRF-Token':f.csrf,'Idempotency-Key':second}});
    if(retired.status()!==200 || (await retired.json()).state!=='deleted')throw Error('Could not delete the measured source');
    released=true;
    await route.fulfill({response:real});
  },{times:1});
  await preflight('预检已有音频',fresh);
  await page.getByText('当前无法确认源音频的读取权限。',{exact:true}).waitFor();
  if(!released || await page.evaluate(()=>window.staleMeasurementVisible) || await page.getByText('11000 毫秒',{exact:true}).count())throw Error('Withdrawn source was published during recovery');
  console.log('PASS source deleted after real decode and before browser delivery never rendered its measurements');
  console.log(JSON.stringify({real_chrome:true,uploaded_and_measured:true,recovered_by_upload_id:true,removed_source_hides_result:true}));
} finally {await browser?.close();await server.close();}
