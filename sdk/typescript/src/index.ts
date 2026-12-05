import { wire } from './wire.js';
import type { WalletView, PersonalBudgetList, PersonalBudgetClosureView, ProviderIncomeList, ApiError } from './wire.js';

export type { WalletView, BudgetView, PersonalBudgetList, BudgetClosureStatus, PersonalBudgetClosureView, ProviderIncome, ProviderIncomeList } from './wire.js';
export class InvalidResponse extends Error {}
export class ApiFailure extends Error {
  constructor(readonly status: number, readonly code: string, readonly requestId: string) {
    super(`Orange Agent HTTP ${status} (${code})`);
  }
}

const shapes: Readonly<Record<string, Readonly<Record<string,string>>>>=wire;
const id=/^[A-Za-z0-9_.:-]{1,128}$/u;
const bearer=/^(?:oa1|oe1)\.[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\.[0-9a-f]{64}$/u;
const decimal=/^(0|[1-9][0-9]{0,18})$/u;
const maxBytes=1024*1024;

function valid(kind:string,value:unknown):boolean {
  if(kind.startsWith('?')) return value===null || valid(kind.slice(1),value);
  if(kind.startsWith('[]')) return Array.isArray(value) && value.length<=100 && value.every(x=>valid(kind.slice(2),x));
  if(Object.hasOwn(shapes,kind)){
    if(typeof value!=='object' || value===null || Array.isArray(value)) return false;
    const fields=shapes[kind], obj=value as Record<string,unknown>;
    return Object.keys(obj).length===Object.keys(fields).length &&
      Object.entries(fields).every(([key,type])=>Object.hasOwn(obj,key) && valid(type,obj[key]));
  }
  if(typeof value!=='string') return false;
  switch(kind){
    case 'id': return id.test(value);
    case 'income_state': return ['pending','review','available'].includes(value);
    case 'timestamp':
    case 'money': return decimal.test(value) && BigInt(value)<=9223372036854775807n;
    case 'count': return decimal.test(value);
    case 'status': return ['active','closing','closed'].includes(value);
    case 'reason': return value==='cancelled';
    default: return kind==='text';
  }
}

// JSON.parse validates the syntax but discards overwritten object members.
function parse(text:string):unknown {
  let value:unknown;
  try{value=JSON.parse(text);}catch{throw new InvalidResponse('Malformed JSON');}
  const frames:(Set<string>|null)[]=[];
  for(const token of text.matchAll(/"(?:\\[\s\S]|[^"\\])*"|[{}\[\]]/gu)){
    const word=token[0];
    if(word==='{') frames.push(new Set());
    else if(word==='[') frames.push(null);
    else if(word==='}' || word===']') frames.pop();
    else{
      const keys=frames.at(-1);
      if(!keys) continue;
      let end=token.index+word.length;
      while(end<text.length && /\s/u.test(text[end])) end++;
      if(text[end]!==':') continue;
      const key=JSON.parse(word) as string;
      if(keys.has(key)) throw new InvalidResponse('Duplicate JSON member');
      keys.add(key);
    }
  }
  return value;
}

async function body(response:Response):Promise<unknown> {
  const reader=response.body?.getReader();
  if(!reader) throw new InvalidResponse('Missing response body');
  const buf:Uint8Array[]=[];let size=0;
  try{
    for(;;){
      const {value,done}=await reader.read();
      if(done) break;
      size+=value.byteLength;
      if(size>maxBytes){await reader.cancel(); throw new InvalidResponse('Response exceeds size limit');}
      buf.push(value);
    }
  }finally{reader.releaseLock();}
  const bytes=new Uint8Array(size);let pos=0;
  for(const part of buf){bytes.set(part,pos);pos+=part.byteLength;}
  let text:string;
  try{text=new TextDecoder('utf-8',{fatal:true}).decode(bytes);}catch{throw new InvalidResponse('Invalid UTF-8');}
  return parse(text);
}

function pageQuery(after:string|undefined,limit:number):URLSearchParams {
    if(!Number.isInteger(limit)||limit<1||limit>100||(after!==undefined && (typeof after!=='string'||!id.test(after)))) throw new TypeError('Invalid account pagination');
    const query=new URLSearchParams({limit:String(limit)});if(after!==undefined) query.set('after',after);
    return query;
}

export class AccountClient {
  readonly #origin:string;
  readonly #token:string;
  readonly #requireVersion:boolean;
  constructor(origin:string,token:string,options:{requireVersion?:boolean}={}) {
    if(options.requireVersion!==undefined && typeof options.requireVersion!=='boolean') throw new TypeError('Expected a boolean version policy');
    this.#requireVersion=options.requireVersion===true;
    if(typeof token!=="string" || !bearer.test(token)) throw new TypeError('Invalid personal automation credential');
    if(typeof origin!=="string" || /[\\?#@\s\x00-\x1f]/u.test(origin) || !/^https?:\/\/[^/]+\/?$/u.test(origin))
      throw new TypeError('Expected an HTTP(S) origin');
    const address=new URL(origin);
    if(address.protocol==='http:' && !['127.0.0.1','[::1]'].includes(address.hostname))
      throw new TypeError('Cleartext requires a loopback IP');
    this.#origin=address.origin;this.#token=token;
  }
  async #get<T>(path:string,schema:string,signal?:AbortSignal):Promise<T>{
    if(this.#token.startsWith('oe1.') !== (path.split('?',1)[0]==='earnings'))
      throw new TypeError('Wrong credential family for requested operation');
    const timeout=AbortSignal.timeout(15000);
    const response=await fetch(this.#origin+'/api/v1/automation/account/'+path,{
      method:'GET',redirect:'manual',credentials:'omit',referrerPolicy:'no-referrer',cache:'no-store',
      headers:{Accept:'application/json',Authorization:'Bearer '+this.#token,'Orange-Account-Version':'1'},signal:signal?AbortSignal.any([signal,timeout]):timeout,
    });
    if(response.type==='opaqueredirect' || (response.status>=300 && response.status<400)){
      await response.body?.cancel();throw new ApiFailure(response.status,'REDIRECT_REFUSED','');
    }
    const version=response.headers.get('orange-account-version');
    if(response.status===200 && version!=='1' && (version!==null || this.#requireVersion)){
      await response.body?.cancel();throw new InvalidResponse('Unconfirmed account version');
    }
    if(response.headers.get('content-type')?.split(';')[0].trim().toLowerCase()!=='application/json'){
      await response.body?.cancel();throw new InvalidResponse('Expected a JSON response');
    }
    const value=await body(response);
    if(!valid(response.status===200?schema:'ApiError',value)) throw new InvalidResponse('Response contract mismatch');
    if(response.status!==200){
      const error=value as ApiError;
      throw new ApiFailure(response.status,/^[A-Z][A-Z0-9_]{0,95}$/u.test(error.code)?error.code:'API_ERROR',error.request_id);
    }
    return value as T;
  }
  wallet(signal?:AbortSignal):Promise<WalletView>{return this.#get('wallet','WalletView',signal);}
  async budgets(options:{after?:string,limit?:number,signal?:AbortSignal}={}):Promise<PersonalBudgetList>{
    const {after,limit=50,signal}=options;
    const page=await this.#get<PersonalBudgetList>('budgets?'+pageQuery(after,limit),'PersonalBudgetList',signal);
    if(page.data.length>limit) throw new InvalidResponse('Budget page exceeded its requested size');
    return page;
  }
  async earnings(options:{after?:string,limit?:number,signal?:AbortSignal}={}):Promise<ProviderIncomeList>{
    const {after,limit=50,signal}=options;
    const page=await this.#get<ProviderIncomeList>('earnings?'+pageQuery(after,limit),'ProviderIncomeList',signal);
    const ids=page.data.map(row=>row.job_id);
    if(ids.length>limit || (after!==undefined && ids.includes(after)) || new Set(ids).size!==ids.length ||
       (page.next_cursor!==null && (ids.length!==limit || page.next_cursor!==ids.at(-1))))
      throw new InvalidResponse('Invalid earnings page or continuation');
    return page;
  }
  async budgetClosure(root:string,signal?:AbortSignal):Promise<PersonalBudgetClosureView>{
    if(typeof root!=='string'||!id.test(root)||root==='.'||root==='..') throw new TypeError('Invalid budget path component');
    const view=await this.#get<PersonalBudgetClosureView>('budgets/'+encodeURIComponent(root)+'/closure','PersonalBudgetClosureView',signal);
    if(view.budget.root_budget_id!==root) throw new InvalidResponse('Returned a different budget');
    return view;
  }
}
