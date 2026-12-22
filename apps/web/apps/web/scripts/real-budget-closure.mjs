import {chromium,expect} from '@playwright/test';
import {preview} from 'vite';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {resolve} from 'node:path';
let src='';for await(const part of process.stdin)src+=part;
const f=JSON.parse(src),target=new URL(f.api),app=fileURLToPath(new URL('../',import.meta.url)),tls=resolve(app,'../../.local/tls');
if(f.origin!=='https://127.0.0.1:43122'||target.protocol!=='http:'||target.hostname!=='127.0.0.1')throw Error('Loopback fixture required');
const server=await preview({root:app,configFile:false,logLevel:'silent',build:{outDir:f.site},preview:{
  host:'127.0.0.1',port:43122,strictPort:true,https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},proxy:{'/api/v1/':{target:target.origin,changeOrigin:false}}}});
let browser;
try{
  browser=await chromium.launch({channel:'chrome',headless:true});
  async function pageFor(cookie,path){
    if(!cookie.startsWith('__Host-orange-user='))throw Error('Scoped cookie required');
    const ctx=await browser.newContext({baseURL:f.origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
    await ctx.route('**/*',r=>new URL(r.request().url()).origin===f.origin?r.continue():r.abort());
    await ctx.addCookies([{name:'__Host-orange-user',value:cookie.slice('__Host-orange-user='.length),url:f.origin,httpOnly:true,secure:true,sameSite:'Lax'}]);
    const page=await ctx.newPage();const doc=await page.goto(path);
    if(!doc||createHash('sha256').update(await doc.body()).digest('hex')!==f.index)throw Error('Unexpected portal index');
    return page;
  }
  const page=await pageFor(f.cookie,'/account'),card=page.locator('[data-budget-id="'+f.root+'"]');
  const uri='/api/v1/owners/'+f.owner+'/budgets/'+f.root+'/closure',keys=[],receipts=[];
  await page.route('**'+uri,async route=>{
    if(route.request().method()!=='POST')return route.continue();
    keys.push(route.request().headers()['idempotency-key']);
    const result=await route.fetch();expect(result.status()).toBe(200);receipts.push(await result.json());
    if(keys.length===1)return route.abort('failed');
    await route.fulfill({response:result});
  });
  await card.getByText('预算关闭状态',{exact:true}).click();
  const open=card.getByRole('button',{name:'关闭这笔预算'});
  await open.click();await card.getByRole('button',{name:'保留预算'}).click();
  await expect(open).toBeVisible();expect(keys).toHaveLength(0);
  await open.click();await card.getByRole('button',{name:'确认关闭预算'}).click();
  await expect(card.getByText('尚未确认结果。请使用原请求编号核对。',{exact:true})).toBeVisible();
  await page.reload();await card.getByText('预算关闭状态',{exact:true}).click();
  await expect(card.getByText(receipts[0].closure_id,{exact:true})).toBeVisible();
  await card.getByRole('button',{name:'核对原关闭请求'}).click();
  await expect(card.getByText('关闭请求已记录，编号 '+receipts[0].closure_id+'。',{exact:true})).toBeVisible();
  expect(keys).toHaveLength(2);expect(keys[1]).toBe(keys[0]);expect(receipts[1]).toEqual(receipts[0]);
  const finance=await pageFor(f.billing_cookie,'/organizations/'+encodeURIComponent(f.team));
  const team=finance.locator('[data-budget-id="'+f.team_root+'"]');
  await team.getByText('预算关闭状态',{exact:true}).click();
  await expect(team.getByText('可用 · 未结束作业 0 笔 · 冻结 0 微积分 · 已消费 0 微积分',{exact:true})).toBeVisible();
  await expect(team.getByRole('button',{name:'关闭这笔预算'})).toHaveCount(0);
  console.log(JSON.stringify({closure_index:f.index,cancelled_confirmation:true,lost_reply_recovered:true,same_key:true,billing_read_only:true}));
}finally{await browser?.close();await server.close();}
