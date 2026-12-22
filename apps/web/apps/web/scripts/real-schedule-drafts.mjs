import {chromium,expect} from '@playwright/test';
import {preview} from 'vite';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
let input='';for await(const x of process.stdin)input+=x;
const f=JSON.parse(input),api=new URL(f.api),origin='https://127.0.0.1:43122';
if(api.protocol!=='http:'||api.hostname!=='127.0.0.1'||!f.cookie.startsWith('__Host-orange-user='))throw Error('Private test API required');
const root=fileURLToPath(new URL('../',import.meta.url)),tls=resolve(root,'../../.local/tls');
const server=await preview({root,configFile:false,logLevel:'silent',build:{outDir:f.site},preview:{host:'127.0.0.1',port:43122,strictPort:true,
 https:{key:readFileSync(resolve(tls,'key.pem')),cert:readFileSync(resolve(tls,'cert.pem'))},proxy:{'/api/v1/':{target:api.origin,changeOrigin:false}}}});
let browser;
try{
 browser=await chromium.launch({channel:'chrome',headless:true});
 const ctx=await browser.newContext({baseURL:origin,ignoreHTTPSErrors:true,serviceWorkers:'block'});
 await ctx.route('**/*',route=>new URL(route.request().url()).origin===origin?route.continue():route.abort());
 await ctx.addCookies([{name:'__Host-orange-user',value:f.cookie.slice('__Host-orange-user='.length),url:origin,httpOnly:true,secure:true,sameSite:'Lax'}]);
 const page=await ctx.newPage(),second=await ctx.newPage();
 async function forecast(p,owner,id){
   const area=p.getByRole('region',{name:'已保存草稿的触发时间'});
   await area.getByLabel('UTC 基准时间').fill('2025-10-30T00:00:00Z');
   const [reply]=await Promise.all([
     p.waitForResponse(r=>r.request().method()==='GET'&&new URL(r.url()).pathname.endsWith('/'+id+'/forecast')),
     area.getByRole('button',{name:'预览已保存的触发时间'}).click()
   ]);
   if(reply.status()!==200)throw Error('Forecast response '+reply.status());
   const response=await reply.json();
   if(response.owner_id!==owner||response.schedule_id!==id||response.upcoming.length!==5)throw Error('Misbound saved draft forecast');
   if(owner===f.owner&&response.time_zone!=='Asia/Tokyo')throw Error('Expected canonical IANA name for the saved mixed-case rule');
   const expected=createHash('sha256').update('orange-request-v1\0schedule.calendar-occurrence.v1\0'+JSON.stringify([owner,id,response.upcoming[0].slot.scheduled_utc])).digest('hex');
   await expect(area.locator('time')).toHaveCount(5);
   await area.getByText('触发编号',{exact:true}).first().click();
   await expect(area.getByText(expected,{exact:true})).toBeVisible();
   return expected;
 }
 async function versions(p,owner,id,revision,includeOlder=false){
   const area=p.getByRole('region',{name:'草稿修订记录'});
   const [response]=await Promise.all([p.waitForResponse(r=>new URL(r.url()).pathname.endsWith('/'+id+'/versions')),
     area.getByRole('button',{name:'查看修订记录'}).click()]);
   if(response.status()!==200)throw Error('Actual history response '+response.status());
   const value=await response.json();
   if(value.owner_id!==owner||value.schedule_id!==id||value.anchor_revision!==String(revision))throw Error('History actor or anchor changed');
   await expect(area.getByText('本次上界修订 '+revision,{exact:true})).toBeVisible();
   await expect(area.getByText('修订 '+revision+' · '+(value.versions[0].state==='draft'?'草稿':'已取消'),{exact:true})).toBeVisible();
   if(includeOlder){
     await area.getByRole('button',{name:'读取更早的修订'}).click();
     await expect(area.getByText('修订 1 · 草稿',{exact:true})).toBeVisible();
     await expect(area.getByText('本次上界修订 '+revision,{exact:true})).toBeVisible();
   }
   const text=await area.innerText();
   if(['ref-a','ref-b','my-requested-host','team-requested-host','requested-host'].some(s=>text.includes(s)))throw Error('Private resource metadata in version history');
 }
 if(f.observe_loss){
   await page.goto('/organizations/'+encodeURIComponent(f.team)+'/schedule-drafts?draft='+encodeURIComponent(f.active_draft));
   await versions(page,f.team,f.active_draft,2);
   const denied=page.waitForResponse(r=>new URL(r.url()).pathname.includes('/schedule-drafts')&&r.status()===403,{timeout:30000});
   console.log('SCHEDULE_HISTORY_VISIBLE');
   await denied;
   const area=page.getByRole('region',{name:'草稿修订记录'});
   await expect(area).toHaveCount(0);
   const onReload=page.waitForResponse(r=>new URL(r.url()).pathname.includes('/schedule-drafts')&&r.status()===403,{timeout:30000});
   await page.reload();await onReload;await expect(area).toHaveCount(0);
   console.log(JSON.stringify({draft_index:f.index_sha256,withdrawn_history_hidden:true,cold_reload_denied:true}));
 }else if(f.readonly){
   const doc=await page.goto('/organizations/'+encodeURIComponent(f.team)+'/schedule-drafts?draft='+encodeURIComponent(f.active_draft));
   if(!doc||createHash('sha256').update(await doc.body()).digest('hex')!==f.index_sha256)throw Error('Static release mismatch');
   await expect(page.getByText('当前角色仅可查看草稿。',{exact:true})).toBeVisible();
   await expect(page.getByLabel('拟用执行端编号')).toHaveValue('requested-host');
   await forecast(page,f.team,f.active_draft);
   await versions(page,f.team,f.active_draft,1);
   for(const title of ['新建草稿','保存草稿','取消此草稿'])await expect(page.getByRole('button',{name:title,exact:true})).toBeDisabled();
   console.log(JSON.stringify({draft_index:f.index_sha256,viewer_has_content:true,viewer_has_write:false,viewer_forecast:true,viewer_history:true}));
 }else{
 const doc=await page.goto('/schedules/calendar');
 if(!doc||createHash('sha256').update(await doc.body()).digest('hex')!==f.index_sha256)throw Error('Static release mismatch');
 await page.getByLabel('IANA 时区').fill('asia/tokyo');
 await page.getByRole('button',{name:'计算预览'}).click();
 await page.getByRole('link',{name:'使用这条规则起草'}).click();
 async function change(p,op,expected,act){
  const [response]=await Promise.all([p.waitForResponse(r=>r.request().method()===op&&new URL(r.url()).pathname.includes('/schedule-drafts/')),act()]);
  if(response.status()!==expected)throw Error('Actual draft mutation status '+response.status());
  return await response.json();
 }
 for(const [owner,team] of [[f.owner,false],[f.team,true]]){
  if(team)await page.goto('/organizations/'+encodeURIComponent(owner)+'/schedule-drafts');
  await page.getByRole('button',{name:'新建草稿'}).click();
  const host=page.getByLabel('拟用执行端编号');
  await host.fill(team?'team-requested-host':'my-requested-host');
  if(!team)await expect(page.getByLabel('IANA 时区')).toHaveValue('asia/tokyo');
  await page.getByLabel('资源编号（每行一个）').fill('ref-b\nref-a');
  const created=await change(page,'PUT',200,()=>page.getByRole('button',{name:'保存草稿'}).click());
  if(created.applied_revision!=='1'||created.applied_state!=='draft')throw Error('Invalid create receipt');
  await page.waitForURL(u=>u.searchParams.get('draft')===created.schedule_id);
  await page.reload();
  await expect(host).toHaveValue(team?'team-requested-host':'my-requested-host');
  await expect(page.getByLabel('资源编号（每行一个）')).toHaveValue('ref-a\nref-b');
  const originalSlot=await forecast(page,owner,created.schedule_id);
  if(!team){
   await second.goto(page.url());await expect(second.getByLabel('拟用执行端编号')).toHaveValue('my-requested-host');
   await host.fill('edited-host');
   const saved=await change(page,'PUT',200,()=>page.getByRole('button',{name:'保存草稿'}).click());
   if(saved.applied_revision!=='2')throw Error('Invalid edit receipt');
   await expect(page.getByText(/编辑依据修订 2/)).toBeVisible();
   if(await forecast(page,owner,created.schedule_id)!==originalSlot)throw Error('Editing the host changed the UTC occurrence identity');
   await second.getByLabel('拟用执行端编号').fill('stale-editor');
   await change(second,'PUT',409,()=>second.getByRole('button',{name:'保存草稿'}).click());
   await expect(second.getByText('草稿修订发生冲突，请重新读取。')).toBeVisible();
   await second.getByRole('button',{name:'重新读取草稿'}).click();await expect(second.getByLabel('拟用执行端编号')).toHaveValue('edited-host');
   for(const [minutes,rev] of [[30,3],[35,4]]){
     await page.getByLabel('运行时限（分钟）').fill(String(minutes));
     const edited=await change(page,'PUT',200,()=>page.getByRole('button',{name:'保存草稿'}).click());
     if(edited.applied_revision!==String(rev))throw Error('Wrong version after UI edit');
     await expect(page.getByText(new RegExp('编辑依据修订 '+rev))).toBeVisible();
   }
   await versions(page,owner,created.schedule_id,4,true);
  }else{
   const stopped=await change(page,'POST',200,()=>page.getByRole('button',{name:'取消此草稿'}).click());
   if(stopped.applied_state!=='cancelled')throw Error('Invalid terminal receipt');
   await page.reload();await expect(page.getByLabel('拟用执行端编号')).toBeDisabled();
   await expect(page.getByRole('button',{name:'取消此草稿'})).toHaveCount(0);
   await expect(page.getByRole('region',{name:'已保存草稿的触发时间'})).toHaveCount(0);
   await versions(page,owner,created.schedule_id,2);
  }
 }
 console.log(JSON.stringify({draft_index:f.index_sha256,personal_reopened:true,team_reopened:true,cancelled:true,conflicting_edit_denied:true,stable_forecast:true,version_history:true,canonical_saved_zone:true}));
 }
}finally{await browser?.close();await server.close();}
