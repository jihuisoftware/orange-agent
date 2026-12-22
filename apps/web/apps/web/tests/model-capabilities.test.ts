import {describe,it,expect} from 'vitest';
import {checkedReceipt,knownReference} from '../src/api/model-capabilities';
import records from './fixtures/model-capability-receipts.json' with {type:'json'};
import pins from '../../../docs/contracts/model-capabilities.pins.json' with {type:'json'};

describe('authenticated model capability records',()=>{
  it('checks every released descriptor against independently pinned client digests',async()=>{
    for(const [key,model] of Object.entries(records)){
      const ref={model_version:key,manifest_sha256:model.descriptor.manifest_sha256};
      expect(knownReference(ref)).toBe(true);
      expect((await checkedReceipt(model,ref)).capability_sha256).toBe(pins.models[key as keyof typeof pins.models].capability_sha256);
    }
    expect(knownReference({model_version:'toString',manifest_sha256:'a'.repeat(64)})).toBe(false);
  });
  it('rejects mismatched identities, changed descriptor bodies, inserted controls and incompatible new versions',async()=>{
    const model=records['qwen-local-test-v1'],ref={model_version:'qwen-local-test-v1',manifest_sha256:model.descriptor.manifest_sha256};
    for(const raw of [{...model,schema_version:2},{...model,grant:true},{...model,capability_sha256:'0'.repeat(64)},
      {...model,descriptor:{...model.descriptor,chat_template:{...model.descriptor.chat_template,template_sha256:'a'.repeat(64)}}},
      {...model,descriptor:{...model.descriptor,protocols:model.descriptor.protocols.slice(0,1)}},
      records['multilingual-e5-small-onnx-cpu-v1']]){
      await expect(checkedReceipt(raw,ref)).rejects.toThrow();
    }
    await expect(checkedReceipt(model,{...ref,manifest_sha256:'f'.repeat(64)})).rejects.toThrow();
  });
});
