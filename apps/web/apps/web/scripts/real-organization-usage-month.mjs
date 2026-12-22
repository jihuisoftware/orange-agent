import {chromium,expect} from '@playwright/test';
import {preview} from 'vite';
import {readFileSync,writeFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {resolve} from 'node:path';
let src='';for await(const part of process.stdin)src+=part;
const f=JSON.parse(src),target=new URL(f.api);
if(f.origin!=='https://127.0.0.1:43122'||target.protocol!=='http:'||target.hostname!=='127.0.0.1'||!f.cookie.startsWith('__Host-orange-user='))throw Error('Isolated billing reader required');
const app=fileURLToPath(new URL('../',import.meta.url)),tls=resolve(app,'../../.local/tls');
const server=await preview({root:app,configFile:false,logLevel:'silent',build:{outDir:f.site},preview:{
  host:'127.0.0.1',port:43122,strictPort:true,https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},
  proxy:{'/api/v1/':{target:target.origin,changeOrigin:false,ws:true}}}});
let browser;
try{
  browser=await chromium.launch({channel:'chrome',headless:true});
  const ctx=await browser.newContext({baseURL:f.origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
  await ctx.route('**/*',r=>new URL(r.request().url()).origin===f.origin?r.continue():r.abort());
  await ctx.addCookies([{name:'__Host-orange-user',value:f.cookie.slice('__Host-orange-user='.length),url:f.origin,httpOnly:true,secure:true,sameSite:'Lax'}]);
  const page=await ctx.newPage();const doc=await page.goto('/organizations/'+encodeURIComponent(f.team));
  if(!doc||createHash('sha256').update(await doc.body()).digest('hex')!==f.index)throw Error('Unexpected user Web index');
  const summary=page.getByText('按月核对算力用量',{exact:true});
  await summary.click();
  const view=page.getByLabel('组织月度算力用量'),route='/api/v1/organizations/'+encodeURIComponent(f.team)+'/compute-usage';
  for(const [period,line] of [['2024-12','1 笔 · 7 微积分'],['2025-01','2 笔 · 14 微积分']]){
    await page.getByLabel('UTC 月份').fill(period);
    const [r]=await Promise.all([page.waitForResponse(r=>new URL(r.url()).pathname===route&&new URL(r.url()).searchParams.get('period')===period),
      page.getByRole('button',{name:'查询月份'}).click()]);
    expect(r.status()).toBe(200);expect(r.headers()['cache-control']).toBe('no-store');
    await expect(view.getByText(period+' UTC',{exact:true})).toBeVisible();
    await expect(view.getByText(line,{exact:true})).toBeVisible();
  }
  if(f.owner_cookie){
    const billingCap=page.getByRole('region',{name:'单月算力上限'});
    await expect(billingCap).toBeVisible();await expect(billingCap.getByRole('button')).toHaveCount(0);
    const ownerCtx=await browser.newContext({baseURL:f.origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
    await ownerCtx.route('**/*',r=>new URL(r.request().url()).origin===f.origin?r.continue():r.abort());
    await ownerCtx.addCookies([{name:'__Host-orange-user',value:f.owner_cookie.slice('__Host-orange-user='.length),url:f.origin,httpOnly:true,secure:true,sameSite:'Lax'}]);
    const owner=await ownerCtx.newPage();await owner.goto('/organizations/'+encodeURIComponent(f.team));
    await owner.getByText('按月核对算力用量',{exact:true}).click();
    const edit=owner.getByRole('region',{name:'单月算力上限'});
    await expect(edit.getByText('本月尚未设置独立上限。')).toBeVisible();
    await edit.getByLabel('月上限（微积分）').fill('2500');
    const [applied]=await Promise.all([owner.waitForResponse(r=>r.request().method()==='POST'&&new URL(r.url()).pathname.endsWith('/compute-periods/'+f.current+'/cap')),
      edit.getByRole('button',{name:'保存 '+f.current+' 上限'}).click()]);
    expect(applied.status()).toBe(200);
    const receipt=await applied.json();expect(receipt.version).toBe('1');expect(receipt.limit_microcredits).toBe('2500');
    await expect(edit.getByText('月上限 2500 微积分，已占用 0 微积分。')).toBeVisible();
    await page.getByLabel('UTC 月份').fill(f.current);await page.getByRole('button',{name:'查询月份'}).click();
    await expect(billingCap.getByText('月上限 2500 微积分，已占用 0 微积分。')).toBeVisible();
    await expect(billingCap.getByRole('button')).toHaveCount(0);
    console.log(JSON.stringify({period_cap_index:f.index,owner_saved:2500,billing_view_only:true,original_version:'1'}));
  }
  writeFileSync(f.shown,'shown',{mode:0o600,flag:'wx'});
  await expect(summary).toHaveCount(0,{timeout:20000});
  await expect(view).toHaveCount(0);
  const denied=await page.request.get(route+'?period=2025-01');expect(denied.status()).toBe(403);
  console.log(JSON.stringify({monthly_index:f.index,prior_december:true,next_january:true,withdrawn_hidden:true}));
}finally{await browser?.close();await server.close();}
