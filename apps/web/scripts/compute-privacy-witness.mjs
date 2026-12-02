// Observe only this qualification's loopback ingress and browser context. Persist counters, never payloads.
import {randomUUID} from 'node:crypto';

export function computePrivacyWitness(origin, redactedMarker) {
 const localMarker='local-only-'+randomUUID();
 const control='network-control-'+randomUUID();
 const forbidden=[localMarker,redactedMarker];
 const longest=Math.max(...[...forbidden,control].map(v=>Buffer.byteLength(v)));
 const counters={requests:0,bodyBytes:0,socketFrames:0,blockedDestinations:0,canaryMatches:0};
 const seen={url:false,header:false,body:false};
 function inspect(chunk) {
  const bytes=Buffer.isBuffer(chunk)?chunk:Buffer.from(chunk);
  if(forbidden.some(value=>bytes.includes(Buffer.from(value))))counters.canaryMatches++;
  return bytes.includes(Buffer.from(control));
 }
 function observe(req,res) {
  counters.requests++;
  const url=new URL(req.url,origin);
  if(inspect(url.href)||inspect([...url.searchParams.values()].join(' ')))seen.url=true;
  for(const field of req.rawHeaders)if(inspect(field))seen.header=true;
  let tail=Buffer.alloc(0);
  req.on('data',chunk=>{
   counters.bodyBytes+=chunk.length;
   const window=Buffer.concat([tail,chunk]);
   if(inspect(window))seen.body=true;
   tail=Buffer.from(window.subarray(Math.max(0,window.length-longest+1)));
  });
  if(url.pathname!=='/__qa/privacy-control')return false;
  req.on('end',()=>{res.writeHead(req.method==='POST'?204:405,{'Cache-Control':'no-store'});res.end();});
  return true;
 }
 async function attach(context) {
  await context.route(/^https?:\/\//,async route=>{
   if(new URL(route.request().url()).origin===origin.origin){await route.continue();return;}
   counters.blockedDestinations++;await route.abort('blockedbyclient');
  });
  await context.routeWebSocket(/^wss?:\/\//,socket=>{
   if(socket.url().startsWith('wss://'+origin.host+'/')){socket.connectToServer();return;}
   counters.blockedDestinations++;void socket.close();
  });
  context.on('page',page=>page.on('websocket',ws=>ws.on('framesent',({payload})=>{
   counters.socketFrames++;inspect(payload);
  })));
 }
 async function positiveControl(page) {
  const ok=await page.evaluate(async marker=>{
   const res=await fetch('/__qa/privacy-control?q='+encodeURIComponent(marker),{method:'POST',headers:{'X-QA-Control':marker},body:marker});
   return res.status===204;
  },control);
  if(!ok||!seen.url||!seen.header||!seen.body)throw Error('Incomplete loopback privacy capture control');
 }
 function receipt() {
  if(counters.canaryMatches || counters.blockedDestinations || !seen.url || !seen.header || !seen.body)throw Error('Unexpected content or destination at the private boundary');
  return {...counters,positiveControl:true};
 }
 return {localMarker,observe,attach,positiveControl,receipt};
}
