import { decodeAccount, type CreateBudget } from './accounts';
import { decode, type UserSession, type CreateOrganization } from './contracts';
export class ApiFailure extends Error {
  constructor(public readonly status: number, public readonly code: string, public readonly requestId?: string) { super(code); }
}
export function uploadIntentRateNotice(error:unknown):string|undefined {
  if(error instanceof ApiFailure && error.status===429 && error.code==='UPLOAD_INTENT_RATE'){
    return '新建上传申请过于频繁。请至少等待 5 秒，使用同一上传编号和原文件重试。';
  }
}
function closurePath(owner:string,root:string){
  const segment=(v:string)=>/^[A-Za-z0-9_.:-]{1,128}$/.test(v)&&v!=='.'&&v!=='..';
  if(!segment(owner)||!segment(root))throw Error('INVALID_BUDGET_ID');
  return '/api/v1/owners/'+encodeURIComponent(owner)+'/budgets/'+encodeURIComponent(root)+'/closure';
}
export class UserClient {
  constructor(protected readonly fetcher: typeof fetch = (input, init) => globalThis.fetch(input, init)) {}
  protected rejection(status:number,body:unknown):ApiFailure{
    try{const error=decode('Error',body);return new ApiFailure(status,error.code,error.request_id);}
    catch{return new ApiFailure(status,'REQUEST_REJECTED');}
  }
  protected async call(path: string, init: RequestInit = {}, expectedStatus = 200, timeoutMs = 15000, observeHeaders?: (headers: Headers) => void): Promise<unknown> {
    if (!path.startsWith('/api/v1/') || path.includes('://') || path.includes('\\')) throw new Error('INVALID_PATH');
    const deadline = new AbortController();
    const timer = setTimeout(() => deadline.abort(), timeoutMs);
    const cancel = () => deadline.abort();
    if (init.signal?.aborted) cancel(); else init.signal?.addEventListener('abort', cancel, { once: true });
    const signal = deadline.signal;
    try {
      let response: Response;
      const headers = new Headers(init.headers); headers.set('Accept', 'application/json');
      try { response = await this.fetcher(path, { ...init, signal, headers, credentials: 'same-origin', cache: 'no-store', redirect: 'error' }); }
      catch (error) { if (init.signal?.aborted) throw error; throw new ApiFailure(0, deadline.signal.aborted ? 'REQUEST_TIMEOUT' : 'CONNECTION_UNAVAILABLE'); }
      if (response.ok && response.status !== expectedStatus) throw new ApiFailure(response.status, 'UNCONFIRMED_RESPONSE');
      if (response.status === 204) return undefined;
      let body: unknown;
      try { body = await response.json(); } catch (error) { if (init.signal?.aborted) throw error; throw new ApiFailure(response.status, 'INVALID_RESPONSE'); }
      if (!response.ok) throw this.rejection(response.status,body);
      observeHeaders?.(response.headers);
      return body;
    } finally { clearTimeout(timer); init.signal?.removeEventListener('abort', cancel); }
  }

  async session(signal?: AbortSignal) {
    const session = decode('UserSession', await this.call('/api/v1/session', { signal }));
    if (Date.parse(session.expires_at) <= Date.now()) throw new ApiFailure(401, 'SESSION_EXPIRED');
    return session;
  }
  async organizations(session: UserSession, cursor?: string, signal?: AbortSignal) {
    const query = new URLSearchParams({ limit: '50' }); if (cursor) query.set('after', cursor);
    const value = decode('UserOrganizationList', await this.call(`/api/v1/organizations?${query}`, { signal }));
    if (value.user_id !== session.user_id || value.data.some(row => row.member_user_id !== session.user_id)) throw new ApiFailure(403, 'ACTOR_MISMATCH');
    return value;
  }
  async createOrganization(session: UserSession, key: string, request: CreateOrganization) {
    decode('CreateOrganization', request);
    const value = decode('UserOrganization', await this.call('/api/v1/organizations', { method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-CSRF-Token': session.csrf_token, 'Idempotency-Key': key }, body: JSON.stringify(request) }));
    if (value.member_user_id !== session.user_id) throw new ApiFailure(403, 'ACTOR_MISMATCH');
    return value;
  }
  async wallet(session: UserSession, signal?: AbortSignal) {
    const result = decodeAccount('Wallet', await this.call('/api/v1/account/wallet', { signal }));
    if (result.user_id !== session.user_id || result.owner_id !== session.personal_owner_id) throw new ApiFailure(403, 'ACTOR_MISMATCH');
    return result;
  }
  async earnings(session:UserSession,after?:string,signal?:AbortSignal){
    const params=new URLSearchParams({limit:'25'});if(after)params.set('after',after);
    const result=decodeAccount('IncomePage',await this.call(`/api/v1/account/earnings?${params}`,{signal}));
    if(result.user_id!==session.user_id || result.owner_id!==session.personal_owner_id)throw new ApiFailure(403,'ACTOR_MISMATCH');
    return result;
  }
  async budgets(session: UserSession, after?: string, signal?: AbortSignal) {
    const params = new URLSearchParams({ limit: '50' }); if (after) params.set('after', after);
    const result = decodeAccount('BudgetPage', await this.call(`/api/v1/account/budgets?${params}`, { signal }));
    if (result.user_id !== session.user_id || result.owner_id !== session.personal_owner_id) throw new ApiFailure(403, 'ACTOR_MISMATCH');
    return result;
  }
  async budgetClosure(owner:string,root:string,signal?:AbortSignal){
    const row=decodeAccount('ClosureStatus',await this.call(closurePath(owner,root),{signal}));
    if(row.owner_id!==owner||row.root_budget_id!==root||(row.closure_id===null)!==(row.reason===null)||
       (row.state==='active'&&row.closure_id!==null)||(row.state==='closed'&&(row.open_jobs!=='0'||row.reserved!=='0')))throw new ApiFailure(200,'UNCONFIRMED_CLOSURE');
    return row;
  }
  async closeBudget(session:UserSession,owner:string,root:string,key:string,signal:AbortSignal){
    if(!/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/.test(key))throw Error('INVALID_BUDGET_KEY');
    const row=decodeAccount('ClosureReceipt',await this.call(closurePath(owner,root),{method:'POST',signal,
      headers:{'Content-Type':'application/json','X-CSRF-Token':session.csrf_token,'Idempotency-Key':key},body:JSON.stringify({reason:'cancelled'})}));
    if(row.owner_id!==owner||row.root_budget_id!==root)throw new ApiFailure(200,'UNCONFIRMED_CLOSURE');
    return row;
  }
  async createBudget(session: UserSession, key: string, body: CreateBudget) {
    decodeAccount('CreateBudget', body);
    if (!/^[A-Za-z0-9_.:-]{1,128}$/.test(key)) throw new Error('INVALID_INTENT');
    const result = decodeAccount('Budget', await this.call('/api/v1/account/budgets', { method: 'POST', headers: {
      'Content-Type': 'application/json', 'X-CSRF-Token': session.csrf_token, 'Idempotency-Key': key,
    }, body: JSON.stringify(body) }));
    if (result.scope_id !== body.scope_id || result.limit !== body.limit) throw new ApiFailure(200, 'UNCONFIRMED_RESPONSE');
    return result;
  }
  async logout(session: UserSession) {
    try { await this.call('/api/v1/session', { method: 'DELETE', headers: { 'X-CSRF-Token': session.csrf_token, 'Idempotency-Key': crypto.randomUUID() } }, 204); }
    catch (error) { if (!(error instanceof ApiFailure && error.status === 401)) throw error; }
  }
  async logoutCurrent() {
    try {
      const context = decode('SessionRevocationContext', await this.call('/api/v1/session/revocation'));
      await this.call('/api/v1/session', { method: 'DELETE', headers: { 'X-CSRF-Token': context.csrf_token, 'Idempotency-Key': crypto.randomUUID() } }, 204);
    } catch (error) { if (!(error instanceof ApiFailure && error.status === 401)) throw error; }
  }
}
