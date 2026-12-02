// Two independent browser sessions use the same public TLS route.
import {createRequire} from 'node:module';
import {join} from 'node:path';
const input=[];for await(const data of process.stdin)input.push(data);
const f=JSON.parse(Buffer.concat(input));
if(new URL(f.site).hostname!=='127.0.0.1' || new URL(f.site).protocol!=='https:')throw Error('Expected local TLS');
const {chromium}=createRequire(join(f.web_repo,'apps/web/package.json'))('@playwright/test');
const browser=await chromium.launch({channel:'chrome',headless:true});
try {
  for(const [token,allowed] of [[f.own,true],[f.foreign,false]]){
    const context=await browser.newContext({ignoreHTTPSErrors:true});
    try {
      await context.addCookies([{name:'__Host-orange-user',value:token,url:f.site,httpOnly:true,secure:true,sameSite:'Lax'}]);
      const page=await context.newPage();
      await page.goto(f.site+'/artifact-download.json');
      const result=await page.evaluate(({owner,job})=>new Promise((resolve,reject)=>{
        let opened=false;
        const socket=new WebSocket('wss://'+location.host+'/api/v1/owners/'+owner+'/jobs/'+job+'/events/ws','orange.job-events.v1');
        const deadline=setTimeout(()=>{socket.close();reject(Error('Job stream deadline'));},8000);
        socket.onopen=()=>{opened=true;};
        socket.onmessage=e=>{
          const frame=JSON.parse(e.data);
          clearTimeout(deadline);
          const valid=socket.protocol==='orange.job-events.v1' && frame.protocol_version===1 && (frame.history.job?.job_id??frame.history.job_id)===job;
          socket.close();resolve({opened,valid});
        };
        socket.onerror=()=>{clearTimeout(deadline);resolve({opened,valid:false});};
        socket.onclose=()=>{clearTimeout(deadline);resolve({opened,valid:false});};
      }),{owner:f.owner,job:f.job});
      if(result.opened!==allowed || result.valid!==allowed)throw Error('Job stream authorization differs');
    } finally {await context.close();}
  }
  console.log(JSON.stringify({authorized_job_socket:true,foreign_socket_opened:false}));
} finally {await browser.close();}
