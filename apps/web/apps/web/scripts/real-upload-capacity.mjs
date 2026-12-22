// Read the real portal across two isolated sessions while a single known upload holds its slot.
import {chromium,expect} from '@playwright/test';
import {preview} from 'vite';
import {createHash} from 'node:crypto';
import {readFileSync,writeFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
let input='';for await(const data of process.stdin)input+=data;
const f=JSON.parse(input),target=new URL(f.api),origin='https://127.0.0.1:43122';
if(target.protocol!=='http:'||target.hostname!=='127.0.0.1'||!target.port)throw Error('Owned loopback API required');
const app=fileURLToPath(new URL('../',import.meta.url)),tls=resolve(app,'../../.local/tls');
const server=await preview({root:app,configFile:false,logLevel:'silent',build:{outDir:f.site},preview:{host:'127.0.0.1',port:43122,strictPort:true,
 https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},proxy:{'/api/v1/':{target:target.origin,changeOrigin:false,ws:true}}}});
let browser;
try{
 browser=await chromium.launch({channel:'chrome',headless:true});
 const teamPath='/organizations/'+encodeURIComponent(f.team),usage='/api/v1/owners/'+encodeURIComponent(f.team)+'/upload-capacity';
 async function pageFor(cookie){
   if(!cookie.startsWith('__Host-orange-user='))throw Error('Missing test session');
   const ctx=await browser.newContext({baseURL:origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
   await ctx.route('**/*',r=>new URL(r.request().url()).origin===origin?r.continue():r.abort());
   await ctx.addCookies([{name:'__Host-orange-user',value:cookie.slice('__Host-orange-user='.length),url:origin,secure:true,httpOnly:true,sameSite:'Lax'}]);
   return await ctx.newPage();
 }
 const a=await pageFor(f.a_cookie),b=await pageFor(f.b_cookie);
 const doc=await a.goto('/account');
 if(!doc||createHash('sha256').update(await doc.body()).digest('hex')!==f.index_sha256)throw Error('Wrong installed static document');
 const open=p=>p.getByText('上传并发额度',{exact:true}).click();
 const panel=p=>p.getByRole('region',{name:'当前上传名额'});
 await open(a);await expect(panel(a).getByText('1 / 1',{exact:true})).toBeVisible();
 await a.goto(teamPath);await open(a);
 await expect(panel(a).getByText('当前付款方的上传名额已满。',{exact:true})).toBeVisible();
 await expect(panel(a).getByText('你的跨账户上传名额已满。',{exact:true})).toBeVisible();
 await b.goto(teamPath);
 const [r]=await Promise.all([b.waitForResponse(r=>new URL(r.url()).pathname===usage),open(b)]);
 const view=await r.json();
 if(r.status()!==200||r.headers()['cache-control']!=='no-store'||Object.keys(view).sort().join(',')!=='owner_has_capacity,owner_id,owner_limit,user_held,user_id,user_limit'||
    view.user_id!==f.bob||view.owner_id!==f.team||view.user_held!=='0'||view.owner_has_capacity!==false)throw Error('Incorrect scoped metadata');
 await expect(panel(b).getByText('0 / 4',{exact:true})).toBeVisible();
 await expect(panel(b).getByText('你的跨账户上传名额已满。',{exact:true})).toHaveCount(0);
 writeFileSync(f.signal,'observed',{mode:0o600,flag:'wx'});
 await expect(panel(b)).toHaveCount(0,{timeout:20000});
 if((await b.request.get(usage)).status()!==403)throw Error('Withdrawn upload permission still readable');
 if(f.user_csrf){
   const {exerciseUploadRate}=await import('./upload-intent-rate.mjs');
   console.log(JSON.stringify({upload_rate_ui:await exerciseUploadRate(await pageFor(f.rate_cookie),f,origin)}));
 }
 console.log(JSON.stringify({upload_index:f.index_sha256,own_count:true,other_counts_hidden:true,revoked_hidden:true}));
}finally{await browser?.close();await server.close();}
