import {test} from 'node:test';
import assert from 'node:assert/strict';
import {EventEmitter} from 'node:events';
import {computePrivacyWitness} from './compute-privacy-witness.mjs';

const origin=new URL('https://127.0.0.1:43128');
function observe(witness,url,headers,chunks) {
 const req=Object.assign(new EventEmitter(),{url,method:'POST',rawHeaders:headers});
 witness.observe(req,{writeHead(){},end(){}});
 for(const chunk of chunks)req.emit('data',Buffer.from(chunk));
 req.emit('end');
}
async function calibrated() {
 const witness=computePrivacyWitness(origin,'synthetic@example.test');
 await witness.positiveControl({evaluate:async(_,marker)=>{
   observe(witness,'/__qa/privacy-control?q='+marker,['X-QA-Control',marker],[marker]);return true;
 }});
 assert.equal(witness.receipt().canaryMatches,0);
 return witness;
}
for(const field of ['decoded query','header','split body']) {
 test('private marker rejected in '+field,async()=>{
   const witness=await calibrated();
   if(field==='decoded query')observe(witness,'/api/v1/test?q=synthetic%40example.test',[],[]);
   if(field==='header')observe(witness,'/api/v1/test',['x-fixture',witness.localMarker],[]);
   if(field==='split body')observe(witness,'/api/v1/test',[],['synthetic@exam','ple.test']);
   assert.throws(()=>witness.receipt(),/Unexpected content or destination/);
 });
}
