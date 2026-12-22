import {expect,chromium} from '@playwright/test';
import {preview} from 'vite';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

let input='';
for await(const part of process.stdin)input+=part;
const f=JSON.parse(input), target=new URL(f.api);
const root=fileURLToPath(new URL('../',import.meta.url)), tls=resolve(root,'../../.local/tls');
const cookieName='__Host-orange-admin';
if(f.origin!=='https://127.0.0.1:43112'||target.protocol!=='http:'||target.hostname!=='127.0.0.1'||
   f.maker===f.checker||![f.maker,f.checker].every(c=>c.startsWith(cookieName+'=')))throw Error('Separate local Admin sessions required');
const server=await preview({root,configFile:false,logLevel:'silent',build:{outDir:f.site},preview:{
  host:'127.0.0.1',port:43112,strictPort:true,https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},
  proxy:{'/admin/v1/':{target:target.origin,changeOrigin:false}}}});
let browser;
try {
  browser=await chromium.launch({channel:'chrome',headless:true});
  async function asPrincipal(cookie,path){
    const ctx=await browser.newContext({baseURL:f.origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
    await ctx.route('**/*',route=>new URL(route.request().url()).origin===f.origin?route.continue():route.abort());
    await ctx.addCookies([{name:cookieName,value:cookie.slice(cookieName.length+1),url:f.origin,httpOnly:true,secure:true,sameSite:'Strict'}]);
    const page=await ctx.newPage();
    const doc=await page.goto(path);
    if(!doc||createHash('sha256').update(await doc.body()).digest('hex')!==f.index)throw Error('Unexpected Admin build');
    return page;
  }
  async function capacity(page,limit){
    await page.getByLabel('节点编号',{exact:true}).fill(f.node);
    await page.getByRole('button',{name:'查询节点容量'}).click();
    const panel=page.getByRole('region',{name:'节点容量观测'});
    await expect(panel.getByText('结果待核对，槽位仍占用',{exact:true})).toBeVisible();
    await expect(panel.getByText('0 / '+limit,{exact:true})).toBeVisible();
  }
  async function post(page,path,button,status){
    const [r]=await Promise.all([page.waitForResponse(r=>r.request().method()==='POST'&&new URL(r.url()).pathname===path),button.click()]);
    expect(r.status()).toEqual(status);
    return r.json();
  }
  async function review(page){
    await page.getByRole('button',{name:'调整节点输出上限',exact:true}).click();
    await page.getByRole('button',{name:'读取最新审批预览'}).click();
    await expect(page.getByText('当前生效上限 2 · 使用默认值',{exact:true})).toBeVisible();
  }
  const maker=await asPrincipal(f.maker,'/node-capacity');
  await capacity(maker,2);
  await maker.getByRole('button',{name:'核对输出上限'}).click();
  await maker.getByLabel('新输出上限',{exact:true}).fill('0');
  await maker.getByLabel('输出上限工单').fill('browser-quota-change');
  await maker.getByLabel('输出上限原因').fill('暂停此节点后续输出并保留待核对的分配');
  const path='/admin/v1/actions';
  const draft=await post(maker,path,maker.getByRole('button',{name:'申请调整输出上限'}),201);
  expect(draft.state).toEqual('pending_approval');
  expect(draft.request.payload).toEqual({node_id:f.node,change:{mode:'set',limit:0}});
  const actionPath=path+'/'+draft.action_id;
  await maker.goto('/actions');await review(maker);
  await expect(maker.getByText('申请人不能批准自己的申请。',{exact:true})).toBeVisible();
  await expect(maker.getByRole('button',{name:'独立批准'})).toHaveCount(0);
  const checker=await asPrincipal(f.checker,'/actions');
  await review(checker);await checker.getByLabel('审核原因').fill('已独立核对节点与申请上限');
  const approved=await post(checker,actionPath+'/approvals',checker.getByRole('button',{name:'独立批准'}),200);
  expect(approved.state).toEqual('ready');
  await maker.reload();await review(maker);
  const executed=await post(maker,actionPath+'/execute',maker.getByRole('button',{name:'确认内容并执行'}),202);
  expect(executed.state).toEqual('succeeded');expect(executed.business_ref).toEqual(f.node);
  await maker.goto('/node-capacity');await capacity(maker,0);
  await maker.getByRole('button',{name:'核对输出上限'}).click();
  await expect(maker.getByText('生效上限 0 · 显式上限 0',{exact:true})).toBeVisible();
  console.log(JSON.stringify({policy_index:f.index,submitted:true,independent_approval:true,executed:true,unknown_retained:true}));
} finally {
  await browser?.close();await server.close();
}
