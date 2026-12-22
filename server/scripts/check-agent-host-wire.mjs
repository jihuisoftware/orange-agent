// Interoperability uses identifiers/decimal position strings, never rendered CLI messages.
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import assert from 'node:assert/strict';
const doc=JSON.parse(readFileSync(new URL('../contracts/fixtures/agent-host.v1.json',import.meta.url),'utf8'));
const byKind=new Map(doc.valid.map(row=>[row.command.type,row.command]));
const cursor=byKind.get('reconnect').cursor;
assert.equal(BigInt(cursor.after),9007199254740993n);
assert.equal(BigInt(cursor.through),(1n<<63n)-1n);
const op=byKind.get('approve_tool').binding;
const target={run_id:op.target.run_id,thread_id:op.target.thread_id}; // sorted canonical map fields
function step(tag,parts){return 'step-'+createHash('sha256').update('orange-request-v1\0'+tag+'\0'+JSON.stringify(parts)).digest('hex');}
assert.equal(op.step_id,step('agent.host.operation-step.v1',[doc.owner,target,op.invocation_id,op.operation_id]));
assert.equal(doc.model_step,step('agent.host.model-step.v1',[doc.owner,target,op.invocation_id]));
assert.notEqual(doc.model_step,op.step_id);
console.log(JSON.stringify({wire_requests:byKind.size,operation_step:op.step_id,model_step:doc.model_step,cursor_after:cursor.after,cursor_through:cursor.through}));
