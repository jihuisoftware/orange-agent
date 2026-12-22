// Exercise the actual protected Web portal with the test cookie provided through a private pipe.
import {chromium,expect} from '@playwright/test';
import {preview} from 'vite';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
let input='';for await(const bytes of process.stdin)input+=bytes;
const f=JSON.parse(input),upstream=new URL(f.api),origin='https://127.0.0.1:43122';
if(upstream.protocol!=='http:'||upstream.hostname!=='127.0.0.1'||!f.cookie.startsWith('__Host-orange-user='))throw Error('Private API fixture required');
const root=fileURLToPath(new URL('../',import.meta.url)),tls=resolve(root,'../../.local/tls');
const server=await preview({root,configFile:false,logLevel:'silent',build:{outDir:f.site},preview:{host:'127.0.0.1',port:43122,strictPort:true,
 https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},proxy:{'/api/v1/':{target:upstream.origin,changeOrigin:false}}}});
let browser;
try{
 browser=await chromium.launch({channel:'chrome',headless:true});
 const ctx=await browser.newContext({baseURL:origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
 await ctx.route('**/*',route=>new URL(route.request().url()).origin===origin?route.continue():route.abort());
 await ctx.addCookies([{name:'__Host-orange-user',value:f.cookie.slice('__Host-orange-user='.length),url:origin,secure:true,httpOnly:true,sameSite:'Lax'}]);
 const page=await ctx.newPage();
 const doc=await page.goto('/schedules/calendar');
 if(!doc||createHash('sha256').update(await doc.body()).digest('hex')!==f.index_sha256)throw Error('Wrong static release');
 await page.getByRole('heading',{name:'自动化日历预览'}).waitFor();
 async function calculate(){
   const [r]=await Promise.all([page.waitForResponse(r=>new URL(r.url()).pathname==='/api/v1/agent/schedules/preview-calendar'),page.getByRole('button',{name:'计算预览'}).click()]);
   if(r.status()!==200||r.headers()['cache-control']!=='no-store')throw Error('Preview unavailable');
   const value=await r.json();
   await expect(page.getByRole('region',{name:'日历计算结果'})).toBeVisible();
   return value;
 }
 await page.getByLabel('IANA 时区').fill('America/New_York');
 await page.getByLabel('本地开始时间').fill('01:30');await page.getByLabel('本地结束时间').fill('01:30');
 await page.getByLabel('核对时点（UTC）').fill('2025-11-02T05:00');
 const fall=await calculate();await expect(page.getByText('2025-11-02 01:30:00（重复时刻的首次）')).toBeVisible();
 await expect(page.getByText('2025-11-02T05:30:00Z',{exact:true})).toBeVisible();
 await page.getByLabel('本地结束时间').fill('02:30');await page.getByLabel('本地开始时间').fill('02:30');
 await page.getByLabel('核对时点（UTC）').fill('2025-03-08T08:00');
 await expect(page.getByRole('region',{name:'日历计算结果'})).toHaveCount(0);
 const spring=await calculate();if(spring.upcoming[0].scheduled_utc!=='2025-03-10T06:30:00Z')throw Error('Skipped nonexistent slot');
 await expect(page.getByText('2025-03-10T06:30:00Z',{exact:true})).toBeVisible();
 await page.getByLabel('IANA 时区').fill('Asia/Shanghai');
 await page.getByLabel('本地开始时间').fill('00:00');await page.getByLabel('本地结束时间').fill('23:59');
 await page.getByLabel('核对时点（UTC）').fill('2025-02-01T00:38');
 await page.getByLabel('已处理至（UTC，可选）').fill('2025-01-01T00:00');
 const read=await calculate();await expect(page.getByText('2025-02-01T00:30:00Z',{exact:true})).toBeVisible();
 await page.getByLabel('任务可能包含写入').check();const write=await calculate();await expect(page.getByText('没有可补跑的时间点。',{exact:true})).toBeVisible();
 console.log(JSON.stringify({calendar_index:f.index_sha256,gap:true,fold:fall.upcoming[0].first_of_fold,read_catchup:!!read.catch_up,write_catchup:!!write.catch_up,zone:fall.tzdb_version}));
}finally{await browser?.close();await server.close();}
