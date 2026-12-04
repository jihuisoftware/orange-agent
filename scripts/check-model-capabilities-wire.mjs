import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
const records=JSON.parse(readFileSync(0,'utf8'));
function canonical(v){
  if(Array.isArray(v))return v.map(canonical);
  if(v && typeof v==='object')return Object.fromEntries(Object.keys(v).sort().map(k=>[k,canonical(v[k])]));
  return v;
}
const set=new Set();
for(const [version,c] of Object.entries(records)){
  assert.equal(c.schema_version,1);
  assert.equal(c.descriptor.model_version,version);
  const hash=createHash('sha256').update('orange-request-v1\0orange.model-capabilities.v1\0').update(JSON.stringify(canonical(c.descriptor))).digest('hex');
  assert.equal(hash,c.capability_sha256);
  for(const proto of c.descriptor.protocols)set.add(proto.profile);
  const text=c.descriptor.interface.modality==='text';
  assert.equal(c.descriptor.chat_template!==null,text);
  assert.equal(c.descriptor.text_generation!==null,text);
  assert.equal(c.descriptor.protocols.at(-1).admission,'requires_reviewed_eligible_execution_profile');
}
const text=records['qwen-local-test-v1'].descriptor;
assert.equal(text.text_generation.max_output_tokens,4096);
assert.equal(text.chat_template.utf8_bytes,2509);
console.log(JSON.stringify({verified_versions:Object.keys(records).length,profiles:[...set].sort(),template_sha256:text.chat_template.template_sha256}));
