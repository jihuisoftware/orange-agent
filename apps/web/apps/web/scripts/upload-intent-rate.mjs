import {expect} from '@playwright/test';
import {createHash,randomUUID} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {setTimeout as delay} from 'node:timers/promises';

export async function exerciseUploadRate(page,fixture,origin){
  await page.goto('/tasks');
  await page.getByText('核对已存图像',{exact:true}).click();
  const uploadId=randomUUID(),path='/api/v1/owners/'+encodeURIComponent(fixture.rate_user)+'/uploads';
  await page.getByLabel('图像上传记录 ID').fill(uploadId);
  const png=readFileSync(fixture.png);
  expect(createHash('sha256').update(png).digest('hex')).toBe(fixture.png_sha256);
  await page.getByLabel('选择图像文件').setInputFiles({name:'rate-input.png',mimeType:'image/png',buffer:png});
  const sum=createHash('sha256').update('{}').digest('hex');
  async function warm(){
    const id=randomUUID();
    const result=await page.request.post(path,{headers:{Origin:origin,'X-CSRF-Token':fixture.user_csrf,'Idempotency-Key':id},
      data:{upload_id:id,sha256:sum,size_bytes:'2',media_type:'application/json'}});
    const status=result.status(),body=await result.json();await result.dispose();
    if(status===429){expect(body.code).toBe('UPLOAD_INTENT_RATE');return false;}
    expect(status).toBe(200);return true;
  }
  let exhausted=false;
  for(let i=0;i<45;i++)if(!await warm()){exhausted=true;break;}
  expect(exhausted).toBe(true);
  // Use one freshly replenished slot so the UI observes a complete recharge interval.
  await expect.poll(warm,{timeout:8000,intervals:[50,80,120]}).toBe(true);
  const button=page.getByRole('button',{name:'上传并校验 PNG'});
  async function submit(){
    const [r]=await Promise.all([page.waitForResponse(r=>r.request().method()==='POST'&&new URL(r.url()).pathname===path),button.click()]);
    expect(r.request().postDataJSON().upload_id).toBe(uploadId);
    return r;
  }
  const rejection=await submit();
  expect(rejection.status()).toBe(429);expect((await rejection.json()).code).toBe('UPLOAD_INTENT_RATE');
  const wait=Number(rejection.headers()['retry-after']);expect(wait).toBe(5);
  await expect(page.getByText('新建上传申请过于频繁。请至少等待 5 秒，使用同一上传编号和原文件重试。',{exact:true})).toBeVisible();
  await expect(page.getByLabel('图像上传记录 ID')).toHaveValue(uploadId);
  await delay(wait*1000);
  const [ok,write]=await Promise.all([submit(),page.waitForResponse(r=>r.request().method()==='PUT'&&new URL(r.url()).pathname===path+'/'+uploadId+'/content')]);
  expect(ok.status()).toBe(200);
  if(write.status()!==200)throw Error('Original PNG transfer failed with HTTP '+write.status()+' '+(await write.json()).code);
  const receipt=await ok.json();expect(receipt.upload_id).toBe(uploadId);
  const facts=page.getByLabel('图像校验结果');
  await expect(facts).toContainText(receipt.version_id);await expect(facts).toContainText(fixture.png_sha256);
  return {index:fixture.index_sha256,refused:429,wait_seconds:wait,retried_original:true,png_verified:true};
}
