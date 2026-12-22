import { decode, scopeKey, type ModelDraft, type CertificationEnvelope, type AdminAction, type AdminSession, type Scope, type TranscriptionPriceDraftTerms, type TextPriceDraftTerms } from './contracts';

export interface ActionRevision { action: AdminAction; etag: string }
export type ActionOperation = 'approve' | 'reject' | 'execute' | 'cancel';
const identifier = /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/;
function assertId(value: string) { if (!identifier.test(value)) throw new Error('INVALID_IDENTIFIER'); }
function stable(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(stable).join(',')}]`;
  if (value !== null && typeof value === 'object') return `{${Object.entries(value).sort(([a], [b]) => a.localeCompare(b)).map(([k,v]) => `${JSON.stringify(k)}:${stable(v)}`).join(',')}}`;
  return JSON.stringify(value);
}

export class ApiFailure extends Error {
  constructor(public readonly status: number, public readonly code: string, public readonly requestId?: string) { super(code); }
}

/** Same-origin, no persistence, no automatic mutation retry. Backend remains authoritative. */
export class AdminClient {
  constructor(private readonly fetcher: typeof fetch = (input, init) => globalThis.fetch(input, init)) {}
  async stepUpUrl(session:AdminSession,signal?:AbortSignal):Promise<URL>{
      const response = await this.fetcher('/admin/v1/auth/step-up', { method: 'POST', signal, credentials: 'same-origin', cache: 'no-store', redirect: 'error', headers: { 'X-CSRF-Token': session.csrf_token } });
      if (!response.ok) throw new ApiFailure(response.status, 'STEP_UP_FAILED');
      const body = await response.json() as { authorization_url?: unknown };
      if (typeof body.authorization_url !== 'string') throw new Error('INVALID_AUTHORIZATION_URL');
      const url = new URL(body.authorization_url);
      if (url.protocol !== 'https:' && !(url.protocol === 'http:' && ['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname))) throw new Error('INVALID_AUTHORIZATION_URL');
      return url;
  }
  private async read(path: string, signal?: AbortSignal): Promise<unknown> {
    if (!path.startsWith('/admin/v1/') || path.includes('://') || path.includes('\\')) throw new Error('INVALID_API_PATH');
    let response: Response;
    try { response = await this.fetcher(path, { credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal, headers: { Accept: 'application/json' } }); }
    catch (error) { if (signal?.aborted) throw error; throw new ApiFailure(0, 'CONNECTION_UNAVAILABLE'); }
    let body: unknown;
    try { body = await response.json(); } catch { throw new ApiFailure(response.status, 'INVALID_RESPONSE'); }
    if (!response.ok) {
      try { const error = decode('Error', body); throw new ApiFailure(response.status, error.code, error.request_id); }
      catch (error) { if (error instanceof ApiFailure) throw error; throw new ApiFailure(response.status, 'REQUEST_REJECTED'); }
    }
    return body;
  }
  async session(signal?: AbortSignal): Promise<AdminSession> {
    const session = decode('AdminSession', await this.read('/admin/v1/session', signal));
    if (!session.mfa_verified || Date.parse(session.expires_at) <= Date.now()) throw new ApiFailure(403, 'ADMIN_AUTH_REQUIRED');
    return session;
  }
  private query(scope: Scope, cursor?: string): string {
    const q = new URLSearchParams({ environment: scope.environment, scope_kind: scope.kind, scope_id: scope.scope_id });
    if (cursor) q.set('cursor', cursor);
    return q.toString();
  }
  async registeredModels(scope:Scope,cursor?:string,signal?:AbortSignal){
    const row=decode('ModelVersionList',await this.read('/admin/v1/models?'+this.query(scope,cursor),signal));
    if(row.data.some((v,i)=>i>0&&row.data[i-1].model_version_id>=v.model_version_id))throw Error('INVALID_MODEL_PAGE');
    return row;
  }
  async modelDraft(scope:Scope,id:string,signal?:AbortSignal){
    assertId(id);
    const {checkedDraft}=await import('./model-registry');
    try{return await checkedDraft(await this.read('/admin/v1/model-drafts/'+encodeURIComponent(id)+'?'+this.query(scope),signal),id);}
    catch(e){if(e instanceof ApiFailure && e.status===404 && e.code==='NOT_FOUND')return null;throw e;}
  }
  private certificationPath(model:string) {
    assertId(model);
    return '/admin/v1/model-drafts/'+encodeURIComponent(model)+'/certifications';
  }
  async certifications(scope:Scope,draft:ModelDraft,cursor?:string,signal?:AbortSignal) {
    const model=draft.model.model_version_id;
    const page=decode('ModelCertificationPage',await this.read(this.certificationPath(model)+'?'+this.query(scope,cursor),signal));
    if(page.data.some((v,i)=>v.model_version_id!==model || v.manifest_sha256!==draft.manifest_sha256 ||
       (i>0 && page.data[i-1].report_id>=v.report_id)))throw Error('INVALID_CERTIFICATION_PAGE');
    return page;
  }
  async certification(scope:Scope,draft:ModelDraft,id:string,signal?:AbortSignal) {
    if(!/^[a-f0-9]{64}$/.test(id))throw Error('INVALID_REPORT_ID');
    const {checkedCertification}=await import('./model-registry');
    return checkedCertification(await this.read(this.certificationPath(draft.model.model_version_id)+'/'+id+'?'+this.query(scope),signal),draft,id);
  }
  async registerCertification(session:AdminSession,scope:Scope,draft:ModelDraft,input:{raw:string;id:string;envelope:CertificationEnvelope},key:string){
    const {raw}=await this.jsonRequest(this.certificationPath(draft.model.model_version_id),{method:'POST',
      headers:{'Content-Type':'application/json','X-CSRF-Token':session.csrf_token,'Idempotency-Key':key},
      body:'{"scope":'+JSON.stringify(scope)+',"certification":'+input.raw+'}'});
    try {
      const receipt=decode('ModelCertificationSummary',raw);
      if(receipt.report_id!==input.id || receipt.registered_by!==session.principal_id || receipt.model_version_id!==draft.model.model_version_id ||
         receipt.manifest_sha256!==draft.manifest_sha256 || receipt.signing_key_sha256!==input.envelope.signing_key_sha256)throw new ApiFailure(0,'OUTCOME_UNCONFIRMED');
      const detail=await this.certification(scope,draft,receipt.report_id);
      if(detail.signature!==input.envelope.signature || detail.registered_by!==session.principal_id)throw new ApiFailure(0,'OUTCOME_UNCONFIRMED');
      return detail;
    } catch(error) {
      if(error instanceof ApiFailure && [401,403].includes(error.status))throw error;
      throw new ApiFailure(0,'OUTCOME_UNCONFIRMED');
    }
  }
  async registerModelDraft(session:AdminSession,scope:Scope,input:{raw:string;manifest:{model_version:string};hash:string},key:string,signal:AbortSignal){
    const {checkedDraft,registrationDigest}=await import('./model-registry');
    const {raw}=await this.jsonRequest('/admin/v1/model-drafts',{method:'POST',signal,
      headers:{'Content-Type':'application/json','X-CSRF-Token':session.csrf_token,'Idempotency-Key':key},
      body:'{"scope":'+JSON.stringify(scope)+',"manifest":'+input.raw+'}'});
    const row=await checkedDraft(raw,input.manifest.model_version);
    if(row.registered_by!==session.principal_id || row.manifest_sha256!==input.hash ||
       row.registration_sha256!==await registrationDigest(session.principal_id,key,input.hash))throw Error('UNCONFIRMED_MODEL_REGISTRATION');
    return row;
  }
  async overview(scope: Scope, signal?: AbortSignal) {
    const result = decode('Overview', await this.read(`/admin/v1/overview?${this.query(scope)}`, signal));
    if (JSON.stringify(result.scope) !== JSON.stringify(scope)) {
      // Do not rely on property order in untrusted JSON.
      if (result.scope.environment !== scope.environment || result.scope.kind !== scope.kind || result.scope.scope_id !== scope.scope_id)
        throw new ApiFailure(403, 'SCOPE_MISMATCH');
    }
    return result;
  }
  async actions(scope: Scope, cursor?: string, signal?: AbortSignal) {
    const result = decode('AdminActionList', await this.read(`/admin/v1/actions?${this.query(scope, cursor)}&limit=50`, signal));
    if (result.data.some(a => a.request.scope.environment !== scope.environment
      || (scope.kind !== 'platform' && (a.request.scope.kind !== scope.kind || a.request.scope.scope_id !== scope.scope_id)))) {
      throw new ApiFailure(403, 'SCOPE_MISMATCH');
    }
    return result;
  }
  async scopePermissions(session: AdminSession, scope: Scope, signal?: AbortSignal) {
    const result = decode('AdminScopePermissions', await this.read(`/admin/v1/session/permissions?${this.query(scope)}`, signal));
    if (result.principal_id !== session.principal_id || result.policy_version !== session.policy_version || scopeKey(result.scope) !== scopeKey(scope))
      throw new ApiFailure(403, 'SCOPE_MISMATCH');
    return result;
  }
  async roleBinding(scope:Scope,principal:string,role:string,signal?:AbortSignal) {
    assertId(principal);assertId(role);
    const row=decode('AdminRoleBinding',await this.read(`/admin/v1/principals/${encodeURIComponent(principal)}/role-bindings/${encodeURIComponent(role)}?${this.query(scope)}`,signal));
    if(row.principal_id!==principal||row.role!==role||scopeKey(row.scope)!==scopeKey(scope))throw new ApiFailure(403,'TARGET_MISMATCH');
    return row;
  }
  async supportConsent(scope: Scope, id: string, signal?:AbortSignal) {
    assertId(id);
    const row=decode('SupportConsentReview',await this.read(`/admin/v1/support-authorizations/${encodeURIComponent(id)}?${this.query(scope)}`,signal));
    if(scope.environment!=='dev'||scope.kind!=='tenant'||row.owner_id!==scope.scope_id||row.user_authorization_id!==id)throw new ApiFailure(403,'TARGET_MISMATCH');
    return row;
  }
  async supportGrants(scope:Scope,cursor?:string,signal?:AbortSignal) {
    return decode('SupportGrantList',await this.read('/admin/v1/support-grants?'+this.query(scope,cursor),signal));
  }
  async supportGrant(scope:Scope,id:string,signal?:AbortSignal) {
    assertId(id);
    const row=decode('SupportGrantDetail',await this.read(`/admin/v1/support-grants/${encodeURIComponent(id)}?${this.query(scope)}`,signal));
    if(scope.environment!=='dev'||scope.kind!=='tenant'||row.owner_id!==scope.scope_id||row.grant_id!==id)throw new ApiFailure(403,'TARGET_MISMATCH');
    return row;
  }
  async supportExcerpt(grant:string,resource:string,offset:number,limit:number,csrf:string,key:string) {
    assertId(grant);assertId(resource);
    if(!Number.isSafeInteger(offset)||offset<0||!Number.isSafeInteger(limit)||limit<1||limit>65536)throw Error('INVALID_RANGE');
    const {raw}=await this.jsonRequest('/admin/v1/support-content',{method:'POST',headers:{'Content-Type':'application/json','X-CSRF-Token':csrf,'Idempotency-Key':key},
      body:JSON.stringify({grant_id:grant,resource_id:resource,content_field:'file_content',offset,limit_bytes:limit})});
    const row=decode('SupportContent',raw);
    if(row.grant_id!==grant||row.resource_id!==resource||row.content_field!=='file_content'||new TextEncoder().encode(row.content).length>limit)throw new ApiFailure(0,'OUTCOME_UNCONFIRMED');
    return row;
  }
  async reviewSigningKey(scope: Scope, key: string, signal?: AbortSignal) {
    if (scope.environment !== 'dev' || scope.kind !== 'platform' || scope.scope_id !== 'platform' || !/^[0-9a-f]{64}$/.test(key))
      throw Error('INVALID_SIGNING_KEY_TARGET');
    const row = decode('DeviceIssuerKeyReview', await this.read(`/admin/v1/device-issuer-keys/${key}?${this.query(scope)}`, signal));
    if (row.signing_key_sha256 !== key || (row.state === 'withdrawn') !== (row.withdrawal_action_id !== null))
      throw new ApiFailure(403, 'TARGET_MISMATCH');
    return row;
  }
  async deviceIssuers(scope:Scope,cursor?:string,signal?:AbortSignal){
    if(scope.environment!=='dev' || !['platform','region'].includes(scope.kind) || scope.kind==='platform' && scope.scope_id!=='platform')
      throw Error('INVALID_ISSUER_SCOPE');
    const query=new URLSearchParams({environment:scope.environment,scope_kind:scope.kind,scope_id:scope.scope_id,limit:'20'});
    if(cursor)query.set('cursor',cursor);
    const page=decode('DeviceIssuerPage',await this.read('/admin/v1/device-issuers?'+query,signal));
    if(scopeKey(page.scope)!==scopeKey(scope) || page.data.length>20 || BigInt(page.observed_unix)>8640000000000n)throw Error('UNCONFIRMED_ISSUER_SCOPE');
    let last=cursor?.split('.')[0]??'';
    for(const r of page.data){
      const active=BigInt(r.active_credentials),held=BigInt(r.retained_certificates);
      if(r.issuer_sha256<=last || BigInt(r.expiring_within_hour)>active || active+BigInt(r.awaiting_exchange)>held ||
         (active===0n)!==(r.next_expiry_unix===null) || BigInt(r.last_prepared_unix)>BigInt(page.observed_unix) ||
         r.next_expiry_unix!==null && (BigInt(r.next_expiry_unix)<BigInt(page.observed_unix) || BigInt(r.next_expiry_unix)>8640000000000n))
        throw Error('INVALID_ISSUER_COUNTS');
      last=r.issuer_sha256;
    }
    if(page.next_cursor!==null && (!page.data.length || !page.next_cursor.startsWith(last+'.')))throw Error('INVALID_ISSUER_POSITION');
    return page;
  }
  async statementRuns(scope:Scope,cursor?:string,signal?:AbortSignal){
    if(scope.environment!=='dev'||scope.kind!=='platform'||scope.scope_id!=='platform')throw new ApiFailure(403,'SCOPE_MISMATCH');
    return decode('StatementRunList',await this.read('/admin/v1/test-statements?'+this.query(scope,cursor),signal));
  }
  async statement(scope:Scope,id:string,cursor?:string,signal?:AbortSignal){
    assertId(id);if(scope.environment!=='dev'||scope.kind!=='platform'||scope.scope_id!=='platform')throw new ApiFailure(403,'SCOPE_MISMATCH');
    const r=decode('StatementReport',await this.read('/admin/v1/test-statements/'+encodeURIComponent(id)+'?'+this.query(scope,cursor),signal));
    if(r.run_id!==id)throw new ApiFailure(403,'TARGET_MISMATCH');return r;
  }
  async statementProof(scope:Scope,key:string,run?:string,cursor?:string,signal?:AbortSignal){
    if(!/^[0-9a-f]{64}$/.test(key))throw Error('INVALID_ISSUE_KEY');
    const query=new URLSearchParams(this.query(scope,cursor));if(run){assertId(run);query.set('run_id',run);}
    const r=decode('StatementIssueEvidence',await this.read('/admin/v1/test-statement-issues/'+key+'?'+query,signal));
    if(r.issue_key!==key||run&&r.run_id!==run||scope.kind==='tenant'&&r.owner_id!==scope.scope_id)throw new ApiFailure(403,'TARGET_MISMATCH');return r;
  }
  async testRefund(scope:Scope,id:string,signal?:AbortSignal){
    assertId(id);
    const row=decode('TestRefundReview',await this.read('/admin/v1/test-refunds/'+encodeURIComponent(id)+'?'+this.query(scope),signal));
    if(row.reconciliation_case_id!==id||scope.environment!=='dev'||scope.kind==='tenant'&&row.owner_id!==scope.scope_id)throw new ApiFailure(403,'TARGET_MISMATCH');
    return row;
  }
  async priceDrafts(scope: Scope, cursor?: string, signal?: AbortSignal, audio=false) {
    const rows = decode(audio?'TranscriptionPriceDraftList':'TextPriceDraftList', await this.read(`/admin/v1/${audio?'transcription-price-drafts':'price-drafts'}?${this.query(scope, cursor)}`, signal));
    if (rows.data.some(row => scopeKey(row.terms.scope) !== scopeKey(scope))) throw new ApiFailure(403, 'SCOPE_MISMATCH');
    return rows;
  }
  async priceDraft(scope: Scope, id: string, signal?: AbortSignal) {
    assertId(id);
    const audio=id.startsWith('asr-price-');
    const row = decode(audio?'TranscriptionPriceDraft':'TextPriceDraft', await this.read(`/admin/v1/${audio?'transcription-price-drafts':'price-drafts'}/${encodeURIComponent(id)}?${this.query(scope)}`, signal));
    if (row.price_version_id !== id || scopeKey(row.terms.scope) !== scopeKey(scope)) throw new ApiFailure(403, 'TARGET_MISMATCH');
    return row;
  }
  async createPriceDraft(terms: TextPriceDraftTerms, session: AdminSession, key: string) {
    decode('TextPriceDraftTerms', terms);
    const { raw } = await this.jsonRequest('/admin/v1/price-drafts', { method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-CSRF-Token': session.csrf_token, 'Idempotency-Key': key },
      body: JSON.stringify(terms) });
    try {
      const row = decode('TextPriceDraft', raw);
      if (stable(row.terms) !== stable(terms) || row.created_by !== session.principal_id) throw new Error('MISMATCH');
      return row;
    } catch { throw new ApiFailure(0, 'OUTCOME_UNCONFIRMED'); }
  }
  async createTranscriptionPriceDraft(terms:TranscriptionPriceDraftTerms,session:AdminSession,key:string){
    decode('TranscriptionPriceDraftTerms',terms);
    const {raw}=await this.jsonRequest('/admin/v1/transcription-price-drafts',{method:'POST',
      headers:{'Content-Type':'application/json','X-CSRF-Token':session.csrf_token,'Idempotency-Key':key},body:JSON.stringify(terms)});
    try{
      const row=decode('TranscriptionPriceDraft',raw);
      if(!row.price_version_id.startsWith('asr-price-')||stable(row.terms)!==stable(terms)||row.created_by!==session.principal_id)throw new Error('MISMATCH');
      return row;
    }catch{throw new ApiFailure(0,'OUTCOME_UNCONFIRMED');}
  }
  async cases(scope: Scope, cursor?: string, signal?: AbortSignal) {
    if (!['platform', 'tenant'].includes(scope.kind)) throw new ApiFailure(403, 'SCOPE_MISMATCH');
    const result = decode('ReconciliationCaseList', await this.read(`/admin/v1/reconciliation-cases?${this.query(scope, cursor)}&limit=50`, signal));
    if (scope.kind === 'tenant' && result.data.some(row => row.owner_id !== scope.scope_id)) throw new ApiFailure(403, 'SCOPE_MISMATCH');
    return result;
  }
  async caseActivity(scope:Scope, id:string, cursor?:string, signal?:AbortSignal) {
    assertId(id);
    if (!['platform','tenant'].includes(scope.kind)) throw new ApiFailure(403,'SCOPE_MISMATCH');
    const data=decode('ReconciliationCaseActivity',await this.read(`/admin/v1/reconciliation-cases/${encodeURIComponent(id)}/activity?${this.query(scope,cursor)}&limit=50`,signal));
    if (data.case_id!==id || (scope.kind==='tenant' && data.owner_id!==scope.scope_id) || data.data.some(row=>row.payload.case_id!==id)) throw new ApiFailure(403,'TARGET_MISMATCH');
    return data;
  }
  async reconciliationCase(scope: Scope, id: string, signal?: AbortSignal) {
    assertId(id);
    if (!['platform', 'tenant'].includes(scope.kind)) throw new ApiFailure(403, 'SCOPE_MISMATCH');
    const row = decode('ReconciliationCase', await this.read(`/admin/v1/reconciliation-cases/${encodeURIComponent(id)}?environment=${encodeURIComponent(scope.environment)}`, signal));
    if (row.case_id !== id || (scope.kind === 'tenant' && row.owner_id !== scope.scope_id)) throw new ApiFailure(403, 'TARGET_MISMATCH');
    return row;
  }
  async auditEvents(scope: Scope, cursor?: string, signal?: AbortSignal) {
    const result = decode('AuditEventList', await this.read(`/admin/v1/audit-events?${this.query(scope, cursor)}&limit=50`, signal));
    for (const event of result.data) this.auditScope(event.scope, scope);
    if (result.data.some(event => event.result !== 'recorded')) throw new ApiFailure(0, 'INVALID_RESPONSE');
    return result;
  }
  private auditScope(actual: Scope, selected: Scope) {
    if (actual.environment !== selected.environment || (selected.kind !== 'platform' && scopeKey(actual) !== scopeKey(selected)))
      throw new ApiFailure(403, 'SCOPE_MISMATCH');
  }
  async auditEvent(scope: Scope, id: string, signal?: AbortSignal) {
    assertId(id);
    const event = decode('AuditEvent', await this.read(`/admin/v1/audit-events/${encodeURIComponent(id)}?environment=${encodeURIComponent(scope.environment)}`, signal));
    this.auditScope(event.scope, scope);
    if (event.event_id !== id) throw new ApiFailure(403, 'TARGET_MISMATCH');
    if (event.result !== 'recorded') throw new ApiFailure(0, 'INVALID_RESPONSE');
    return event;
  }
  async nodeOutputPolicy(scope:Scope,nodeId:string,signal?:AbortSignal){
    assertId(nodeId);assertId(scope.scope_id);
    const q=new URLSearchParams({environment:scope.environment,scope_kind:scope.kind,scope_id:scope.scope_id});
    const data=decode('NodeOutputPolicy',await this.read('/admin/v1/nodes/'+encodeURIComponent(nodeId)+'/output-policy?'+q,signal));
    if(data.node_id!==nodeId||scopeKey(scope)!==scopeKey(data.scope)||(scope.kind==='resource'&&nodeId!==scope.scope_id))throw new ApiFailure(403,'TARGET_MISMATCH');
    if((data.limit_override!==null&&data.limit_override!==data.effective_limit)||
       !data.target_version.endsWith('-'+(data.limit_override??'default')))throw new ApiFailure(200,'UNCONFIRMED_RESPONSE');
    return data;
  }
  async nodeCapacity(scope:Scope,nodeId:string,signal?:AbortSignal){
    assertId(nodeId);assertId(scope.scope_id);
    const q=new URLSearchParams({environment:scope.environment,scope_kind:scope.kind,scope_id:scope.scope_id});
    const value=decode('NodeCapacity',await this.read('/admin/v1/nodes/'+encodeURIComponent(nodeId)+'/capacity?'+q,signal));
    if(value.node_id!==nodeId||scopeKey(value.scope)!==scopeKey(scope)||
       (scope.kind==='region'&&scope.scope_id!==value.region_id)||(scope.kind==='resource'&&scope.scope_id!==nodeId))throw new ApiFailure(403,'TARGET_MISMATCH');
    if([value.output_writers,value.policy_generation,value.observed_at_unix].some(n=>BigInt(n)>9223372036854775807n)||
       !Number.isFinite(new Date(Number(value.observed_at_unix)*1000).getTime()))throw new ApiFailure(200,'UNCONFIRMED_RESPONSE');
    return value;
  }
  async node(scope: Scope, nodeId: string, signal?: AbortSignal) {
    assertId(nodeId);
    const node = decode('Node', await this.read(`/admin/v1/nodes/${encodeURIComponent(nodeId)}?environment=${scope.environment}`, signal));
    if (node.node_id !== nodeId) throw new ApiFailure(403, 'TARGET_MISMATCH');
    return node;
  }
  private async jsonRequest(path: string, init: RequestInit) {
    let response: Response;
    try { response = await this.fetcher(path, { ...init, credentials: 'same-origin', cache: 'no-store', redirect: 'error' }); }
    catch (error) { if (init.signal?.aborted) throw error; throw new ApiFailure(0, init.method === 'POST' ? 'OUTCOME_UNCONFIRMED' : 'CONNECTION_UNAVAILABLE'); }
    let raw: unknown;
    try { raw = await response.json(); } catch { throw new ApiFailure(response.status, 'OUTCOME_UNCONFIRMED'); }
    if (!response.ok) {
      try { const body = decode('Error', raw); throw new ApiFailure(response.status, body.code, body.request_id); }
      catch (error) { if (error instanceof ApiFailure) throw error; throw new ApiFailure(response.status, 'OUTCOME_UNCONFIRMED'); }
    }
    return { response, raw };
  }
  private async actionRequest(path: string, init: RequestInit, expectedScope: Scope, expectedId?: string, expectedKey?: string): Promise<ActionRevision> {
    const { response, raw } = await this.jsonRequest(path, init);
    let action: AdminAction;
    try { action = decode('AdminAction', raw); } catch { throw new ApiFailure(response.status, 'OUTCOME_UNCONFIRMED'); }
    if (scopeKey(action.request.scope) !== scopeKey(expectedScope) || (expectedId && action.action_id !== expectedId)) throw new ApiFailure(403, 'SCOPE_MISMATCH');
    const etag = response.headers.get('etag');
    if (etag !== `"${action.version}"`) throw new ApiFailure(response.status, 'OUTCOME_UNCONFIRMED');
    if (expectedKey !== undefined && response.headers.get('Orange-Request-Key') !== expectedKey) throw new ApiFailure(response.status, 'OUTCOME_UNCONFIRMED');
    return { action, etag };
  }
  async action(actionId: string, scope: Scope, signal?: AbortSignal): Promise<ActionRevision> {
    assertId(actionId);
    return this.actionRequest(`/admin/v1/actions/${encodeURIComponent(actionId)}`, { signal, headers: { Accept: 'application/json' } }, scope, actionId);
  }
  async actionByOwnRequest(key: string, scope: Scope, signal?: AbortSignal, expected?: { actionId?: string; request?: AdminAction['request'] }): Promise<ActionRevision> {
    if (!/^[!-~]{1,128}$/.test(key)) throw new Error('INVALID_REQUEST_KEY');
    const query = new URLSearchParams({ request_key: key });
    const revision = await this.actionRequest(`/admin/v1/action-requests?${query}`, { method: 'GET', signal, headers: { Accept: 'application/json' } }, scope, expected?.actionId, key);
    if (expected?.request && stable(revision.action.request) !== stable(expected.request)) throw new ApiFailure(409, 'REQUEST_MISMATCH');
    return revision;
  }
  async createAction(request: AdminAction['request'], csrf: string, key: string): Promise<ActionRevision> {
    decode('AdminActionCreate', request);
    const revision = await this.actionRequest('/admin/v1/actions', { method: 'POST', headers: {
      'Content-Type': 'application/json', 'X-CSRF-Token': csrf, 'Idempotency-Key': key,
    }, body: JSON.stringify(request) }, request.scope);
    if (stable(revision.action.request) !== stable(request)) throw new ApiFailure(409, 'REQUEST_MISMATCH');
    return revision;
  }
  async mutateAction(revision: ActionRevision, operation: ActionOperation, reason: string, csrf: string, key: string): Promise<ActionRevision> {
    const { action, etag } = revision;
    assertId(action.action_id);
    if (etag !== `"${action.version}"`) throw new Error('INVALID_ETAG');
    const preview = { payload_digest: action.payload_digest, policy_version: action.policy_version };
    const body = operation === 'cancel' ? { reason } : operation === 'execute' ? preview : { ...preview, decision: operation, reason };
    const endpoint = operation === 'approve' || operation === 'reject' ? 'approvals' : operation;
    return this.actionRequest(`/admin/v1/actions/${encodeURIComponent(action.action_id)}/${endpoint}`, { method: 'POST', headers: {
      'Content-Type': 'application/json', 'X-CSRF-Token': csrf, 'Idempotency-Key': key, 'If-Match': etag,
    }, body: JSON.stringify(body) }, action.request.scope, action.action_id);
  }
  async logout(session: AdminSession): Promise<void> {
    return this.revoke(session.csrf_token);
  }
  private async revoke(csrf: string): Promise<void> {
    const response = await this.fetcher('/admin/v1/session', { method: 'DELETE', credentials: 'same-origin',
      cache: 'no-store', redirect: 'error', headers: { 'X-CSRF-Token': csrf, 'Idempotency-Key': crypto.randomUUID() } });
    if (response.status !== 204 && response.status !== 401) throw new ApiFailure(response.status, 'LOGOUT_UNCONFIRMED');
  }
  async logoutCurrent(): Promise<void> {
    try { const context = decode('SessionRevocationContext', await this.read('/admin/v1/session/revocation')); await this.revoke(context.csrf_token); }
    catch (error) { if (!(error instanceof ApiFailure && error.status === 401)) throw error; }
  }
}
