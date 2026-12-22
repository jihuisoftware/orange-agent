import {chromium,expect} from '@playwright/test';
import {preview} from 'vite';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {createInterface} from 'node:readline';
import {fileURLToPath} from 'node:url';

const lines=createInterface({input:process.stdin,terminal:false})[Symbol.asyncIterator]();
const f=JSON.parse((await lines.next()).value),api=new URL(f.api),origin='https://127.0.0.1:43122';
if(api.protocol!=='http:'||api.hostname!=='127.0.0.1'||!/^__Host-orange-user=[0-9a-f]{64}$/.test(f.cookie))throw Error('Owned loopback fixture required');
const root=fileURLToPath(new URL('../',import.meta.url)),tls=resolve(root,'../../.local/tls');
const server=await preview({root,configFile:false,logLevel:'silent',build:{outDir:f.site},preview:{host:'127.0.0.1',port:43122,strictPort:true,
  https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},proxy:{'/api/v1/':{target:api.origin,changeOrigin:false}}}});
let browser;
try{
  browser=await chromium.launch({channel:'chrome',headless:true});
  const ctx=await browser.newContext({baseURL:origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
  await ctx.route('**/*',route=>new URL(route.request().url()).origin===origin?route.continue():route.abort());
  await ctx.addCookies([{name:'__Host-orange-user',value:f.cookie.split('=')[1],url:origin,secure:true,httpOnly:true,sameSite:'Lax'}]);
  const page=await ctx.newPage();
  const index=await page.goto(origin+'/tasks');
  if(createHash('sha256').update(await index.body()).digest('hex')!==f.index)throw Error('Browser received another Web package');
  await page.getByRole('link',{name:'模型能力',exact:true}).click();
  await expect(page.getByRole('heading',{name:'模型能力',exact:true})).toBeVisible();
  const select=page.getByRole('combobox',{name:'参考模型'});
  const checked=page.getByRole('region',{name:'已核对的能力'});
  await expect(checked.getByText('MP-01 · Responses')).toBeVisible();
  await checked.getByText('版本摘要',{exact:true}).click();
  await expect(checked.getByText(f.template,{exact:true})).toBeVisible();
  const observations=[];
  for(const [id,record] of Object.entries(f.receipts)){
    await select.selectOption(id);
    await expect(checked.getByText(record.capability_sha256,{exact:true})).toBeAttached();
    const details=checked.locator('details');
    if(!await details.evaluate(el=>el.open))await details.locator('summary').click();
    await expect(checked.getByText(record.capability_sha256,{exact:true})).toBeVisible();
    const rows=checked.getByRole('row');
    await expect(rows).toHaveCount(record.descriptor.protocols.length+1);
    if(record.descriptor.chat_template===null){await expect(page.getByText(f.template,{exact:true})).toHaveCount(0);}
    observations.push({version:id,profiles:record.descriptor.protocols.map(p=>p.profile)});
  }
  console.log(JSON.stringify({phase:'profiles-reviewed',versions:observations.length}));
  if((await lines.next()).value!=='revoked')throw Error('Missing revocation acknowledgement');
  const denied=page.waitForResponse(r=>new URL(r.url()).pathname==='/api/v1/model-manifests'&&r.status()===401);
  await page.getByRole('button',{name:'核对模型清单'}).click();await denied;
  await expect(page.getByRole('heading',{name:'登录你的账户'})).toBeVisible();
  await expect(checked).toHaveCount(0);
  await page.reload();await expect(page.getByRole('heading',{name:'登录你的账户'})).toBeVisible();
  await expect(page.getByText(f.template,{exact:true})).toHaveCount(0);
  console.log(JSON.stringify({source_index:f.index,authenticated_versions:observations,session_withdrawal_denied:true,old_receipt_hidden:true,reload_denied:true}));
}finally{
  if(browser)await browser.close();
  await new Promise(resolve=>server.httpServer.close(resolve));
}
