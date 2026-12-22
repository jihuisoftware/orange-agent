import {Ajv2020} from 'ajv/dist/2020.js';
import schema from '../../../../docs/contracts/model-capabilities.schema.json' with {type:'json'};
import published from '../../../../docs/contracts/model-capabilities.pins.json' with {type:'json'};
import {UserClient,ApiFailure} from './client';
import {pathId,sha256} from './compute-contracts';

export interface ModelReference {model_version:string;manifest_sha256:string}
export interface CapabilityProfile {
  profile:'MP-01'|'MP-02'|'MP-03'|'MP-04';transport:string;output:string;argument_stream:string;usage:string;cancellation:string;admission:string;
}
type Interface =
  | {modality:'text';context_tokens:number}
  | {modality:'embedding';max_batch:number;max_tokens_per_text:number;dimensions:number}
  | {modality:'image';width:number;height:number;steps:number;max_prompt_utf8_bytes:number}
  | {modality:'transcription';channels:number;sample_rate:number;max_input_bytes:number;max_decoded_ms:number};
export interface ModelCapabilities {
  schema_version:1;capability_sha256:string;descriptor:{
    model_version:string;manifest_sha256:string;runtime:{engine:string};interface:Interface;
    chat_template:{metadata_key:string;utf8_bytes:number;artifact_sha256:string;template_sha256:string}|null;
    text_generation:{max_messages:number;max_tool_definitions:number;max_output_tokens:number}|null;
    protocols:CapabilityProfile[];
  };
}
const digest=/^[a-f0-9]{64}$/;
const id=/^[a-zA-Z0-9_.:-]{1,128}$/;
const refs=published.models as Readonly<Record<string,{manifest_sha256:string;capability_sha256:string}>>;
const validate=new Ajv2020({strict:false}).compile<ModelCapabilities>(schema);
const invalid=()=>new ApiFailure(200,'INVALID_MODEL_CAPABILITY_RECEIPT');
function canonical(v:unknown):unknown{
  if(Array.isArray(v))return v.map(canonical);
  if(v!==null&&typeof v==='object')return Object.fromEntries(Object.entries(v).sort(([a],[b])=>a<b?-1:a>b?1:0).map(([k,child])=>[k,canonical(child)]));
  return v;
}
export function knownReference(r:ModelReference):boolean{
  return Object.hasOwn(refs,r.model_version)&&refs[r.model_version].manifest_sha256===r.manifest_sha256;
}
export async function checkedReceipt(raw:unknown,r:ModelReference):Promise<ModelCapabilities>{
  if(!knownReference(r)||!validate(raw)||raw.descriptor.model_version!==r.model_version||raw.descriptor.manifest_sha256!==r.manifest_sha256||
     raw.capability_sha256!==refs[r.model_version].capability_sha256)throw invalid();
  const bytes=new TextEncoder().encode('orange-request-v1\0orange.model-capabilities.v1\0'+JSON.stringify(canonical(raw.descriptor)));
  if(await sha256(bytes)!==raw.capability_sha256)throw invalid();
  return raw;
}
export class CapabilityClient extends UserClient {
  async references(signal?:AbortSignal):Promise<ModelReference[]>{
    const value=await this.call('/api/v1/model-manifests',{signal}) as {items?:unknown};
    if(!value || !Array.isArray(value.items)||value.items.length>512)throw invalid();
    const seen=new Set<string>();
    return value.items.map(item=>{
      if(!item||typeof item!=='object'||typeof item.model_version!=='string'||!id.test(item.model_version)||
          typeof item.manifest_sha256!=='string'||!digest.test(item.manifest_sha256)||seen.has(item.model_version))throw invalid();
      seen.add(item.model_version);
      return {model_version:item.model_version,manifest_sha256:item.manifest_sha256};
    });
  }
  async capabilities(model:ModelReference,signal?:AbortSignal){
    if(!knownReference(model))throw invalid();
    return checkedReceipt(await this.call('/api/v1/model-manifests/'+pathId(model.model_version)+'/capabilities',{signal}),model);
  }
}
