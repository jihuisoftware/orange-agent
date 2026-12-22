import {chromium,expect} from '@playwright/test';
import {preview} from 'vite';
import {createHash} from 'node:crypto';
import {readFileSync,writeFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
let input='';for await(const bytes of process.stdin)input+=bytes;
const f=JSON.parse(input),target=new URL(f.api),root=fileURLToPath(new URL('../',import.meta.url)),tls=resolve(root,'../../.local/tls');
if(f.origin!=='https://127.0.0.1:43112'||target.protocol!=='http:'||target.hostname!=='127.0.0.1'||!f.cookie.startsWith('__Host-orange-admin='))throw Error('Isolated Admin fixture required');
const server=await preview({root,configFile:false,logLevel:'silent',build:{outDir:f.site},preview:{host:'127.0.0.1',port:43112,strictPort:true,
 https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},proxy:{'/admin/v1/':{target:target.origin,changeOrigin:false}}}});
let browser;
try{
 browser=await chromium.launch({channel:'chrome',headless:true});
 const ctx=await browser.newContext({baseURL:f.origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
 await ctx.route('**/*',r=>new URL(r.request().url()).origin===f.origin?r.continue():r.abort());
 await ctx.addCookies([{name:'__Host-orange-admin',value:f.cookie.slice('__Host-orange-admin='.length),url:f.origin,httpOnly:true,secure:true,sameSite:'Strict'}]);
 const page=await ctx.newPage();const doc=await page.goto('/node-capacity');
 if(!doc||createHash('sha256').update(await doc.body()).digest('hex')!==f.index)throw Error('Different selected Admin index');
 await page.getByRole('heading',{name:'节点容量',exact:true}).waitFor();
 await page.getByLabel('节点编号',{exact:true}).fill(f.node);
 const [r]=await Promise.all([page.waitForResponse(r=>new URL(r.url()).pathname.endsWith('/capacity')),page.getByRole('button',{name:'查询节点容量'}).click()]);
 const data=await r.json();
 if(r.status()!==200||r.headers()['cache-control']!=='no-store'||data.scope.kind!=='region'||data.scope.scope_id!=='us'||data.node_id!==f.node)throw Error('Wrong scope');
 const panel=page.getByRole('region',{name:'节点容量观测'});
 await expect(panel.getByText('结果待核对，槽位仍占用',{exact:true})).toBeVisible();await expect(panel.getByText('0 / 2',{exact:true})).toBeVisible();
 writeFileSync(f.ready,'shown',{flag:'wx',mode:0o600});
 await expect(panel).toHaveCount(0,{timeout:30000});
 console.log(JSON.stringify({admin_capacity_index:f.index,unknown:true,revoked_hidden:true}));
}finally{await browser?.close();await server.close();}
