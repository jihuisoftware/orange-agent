import { describe, expect, it, vi } from 'vitest';
import { AdminClient, ApiFailure } from '../src/api/client';
import { allowed, authorityKey, decode } from '../src/api/contracts';
import { action, auditEvent, scopePermissions, otherScope, session, staging } from './fixtures';

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
describe('current session, scope and schema boundaries', () => {
  it('resolves a committed request by GET and binds its key, revision and scope', async () => {
    const doc = action();
    const result = (key: string) => new Response(JSON.stringify(doc), { headers: { 'Content-Type': 'application/json', ETag: `"${doc.version}"`, 'Orange-Request-Key': key } });
    const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(result('old/key+1')).mockResolvedValueOnce(result('different'));
    const client = new AdminClient(fetcher);
    expect((await client.actionByOwnRequest('old/key+1', staging)).action.action_id).toBe(doc.action_id);
    expect(fetcher.mock.calls[0][0]).toBe('/admin/v1/action-requests?request_key=old%2Fkey%2B1');
    expect(fetcher.mock.calls[0][1]?.method).toBe('GET');
    expect(fetcher.mock.calls[0][1]?.body).toBeUndefined();
    await expect(client.actionByOwnRequest('old/key+1', staging)).rejects.toMatchObject({code:'OUTCOME_UNCONFIRMED'});
  });
  it('binds mutation to server preview, exact ETag and stable caller-owned idempotency key', async () => {
    const doc = action();
    const fetcher = vi.fn<typeof fetch>().mockImplementation(async () => new Response(JSON.stringify(doc), { status: 202, headers: { ETag: '"v2"' } }));
    const api = new AdminClient(fetcher);
    await api.mutateAction({ action: doc, etag: '"v2"' }, 'execute', '', 'csrf', 'same-intent');
    expect(fetcher.mock.calls[0][1]).toMatchObject({ method: 'POST', credentials: 'same-origin', redirect: 'error', headers: { 'If-Match': '"v2"', 'Idempotency-Key': 'same-intent', 'X-CSRF-Token': 'csrf' } });
    expect(JSON.parse(fetcher.mock.calls[0][1]?.body as string)).toEqual({ payload_digest: doc.payload_digest, policy_version: doc.policy_version });
  });
  it('never automatically retries uncertain mutations or accepts missing ETag as confirmation', async () => {
    const fetcher = vi.fn<typeof fetch>().mockRejectedValue(new Error('lost connection'));
    const api = new AdminClient(fetcher);
    await expect(api.mutateAction({ action: action(), etag: '"v2"' }, 'execute', '', 'csrf', 'intent')).rejects.toMatchObject({ code: 'OUTCOME_UNCONFIRMED' });
    expect(fetcher).toHaveBeenCalledTimes(1);
    fetcher.mockResolvedValue(json(action()));
    await expect(api.action(action().action_id, staging)).rejects.toMatchObject({ code: 'OUTCOME_UNCONFIRMED' });
  });
  it('rejects cross-action and cross-target results and invalid requests before dispatch', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(new Response(JSON.stringify({ ...action(), action_id: 'another' }), { headers: { ETag: '"v2"' } }));
    const api = new AdminClient(fetcher);
    await expect(api.action(action().action_id, staging)).rejects.toMatchObject({ code: 'SCOPE_MISMATCH' });
    fetcher.mockClear();
    await expect(api.createAction({ ...action().request, payload: { node_id: 'node_fixture', unexpected_danger: true } }, 'csrf', 'key')).rejects.toThrow();
    expect(fetcher).not.toHaveBeenCalled();
  });
  it('calls the browser fetch through its global receiver', async () => {
    const original = globalThis.fetch;
    globalThis.fetch = function (this: unknown) {
      expect(this).toBe(globalThis);
      return Promise.resolve(json(session()));
    };
    try { await expect(new AdminClient().session()).resolves.toMatchObject({ principal_id: 'auditor_fixture' }); }
    finally { globalThis.fetch = original; }
  });
  it('rejects expired, unverified and ordinary tenant-role identities', async () => {
    for (const invalid of [session({ expires_at: '2020-01-01T00:00:00Z' }), session({ mfa_verified: false }), { ...session(), roles: ['owner'] }]) {
      const api = new AdminClient(vi.fn<typeof fetch>().mockResolvedValue(json(invalid)));
      await expect(api.session()).rejects.toThrow();
    }
  });
  it('binds cache identity to principal, policy, permissions and resource scopes', () => {
    expect(authorityKey(session())).not.toBe(authorityKey(session({ principal_id: 'another' })));
    expect(authorityKey(session())).not.toBe(authorityKey(session({ permissions: [] })));
    expect(authorityKey(session())).not.toBe(authorityKey(session({ scopes: [staging] })));
    expect(allowed(session(), 'payments.refund', staging)).toBe(false);
    expect(allowed(session(), 'overview.read', { ...staging, scope_id: 'unauthorized' })).toBe(false);
    expect(allowed(session(), 'overview.read', staging)).toBe(true);
  });
  it('does not use a valid JSON object as evidence of a valid API response', () => {
    expect(() => decode('Overview', { success: true })).toThrow('INVALID_RESPONSE');
    expect(() => decode('AdminActionList', { data: [{ ...action(), state: 'assumed_success' }] })).toThrow();
  });
  it('rejects cross-scope projections before rendering', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json({ data: [action(otherScope)] }));
    await expect(new AdminClient(fetcher).actions(staging)).rejects.toMatchObject({ code: 'SCOPE_MISMATCH' });
  });
  it('uses same-origin credentials, no-store, and propagates cancellation', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json(session()));
    const controller = new AbortController();
    await new AdminClient(fetcher).session(controller.signal);
    expect(fetcher).toHaveBeenCalledWith('/admin/v1/session', expect.objectContaining({ credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal: controller.signal }));
  });
  it('does not leak an untrusted server error message or replay a rejected read', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json({ code: 'FORBIDDEN', message: 'secret diagnostic', request_id: 'req_fixture', retry_class: 'never' }, 403));
    try { await new AdminClient(fetcher).session(); throw new Error('expected rejection'); }
    catch (error) { expect(error).toBeInstanceOf(ApiFailure); expect((error as Error).message).toBe('FORBIDDEN'); }
    expect(fetcher).toHaveBeenCalledTimes(1);
  });
  it('revokes the server session with CSRF and stable-per-request intent, no bearer leak', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(new Response(null, { status: 204 }));
    await new AdminClient(fetcher).logout(session());
    const [, options] = fetcher.mock.calls[0];
    expect(options?.method).toBe('DELETE');
    expect(options?.headers).toEqual(expect.objectContaining({ 'X-CSRF-Token': session().csrf_token, 'Idempotency-Key': expect.any(String) }));
    expect(JSON.stringify(options)).not.toContain('Authorization');
  });
  it('accepts honest absent trace and rejects foreign audit scope or unrelated event', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json({ data: [auditEvent()] }));
    const api = new AdminClient(fetcher);
    expect((await api.auditEvents(staging)).data[0].request_id).toBeNull();
    fetcher.mockResolvedValue(json({ data: [auditEvent(otherScope)] }));
    await expect(api.auditEvents(staging)).rejects.toMatchObject({ code: 'SCOPE_MISMATCH' });
    fetcher.mockResolvedValue(json(auditEvent(staging, 'different')));
    await expect(api.auditEvent(staging, 'event_fixture')).rejects.toMatchObject({ code: 'TARGET_MISMATCH' });
    fetcher.mockResolvedValue(json({ data: [{ ...auditEvent(), result: 'business_succeeded' }] }));
    await expect(api.auditEvents(staging)).rejects.toMatchObject({ code: 'INVALID_RESPONSE' });
  });
  it('allows platform audit aggregation only within its environment', async () => {
    const scope = { ...staging, kind: 'platform' as const, scope_id: 'platform' };
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json({ data: [auditEvent(staging), auditEvent(otherScope)] }));
    const api = new AdminClient(fetcher);
    expect((await api.auditEvents(scope)).data).toHaveLength(2);
    fetcher.mockResolvedValue(json({ data: [auditEvent({ ...staging, environment: 'production' })] }));
    await expect(api.auditEvents(scope)).rejects.toMatchObject({ code: 'SCOPE_MISMATCH' });
  });
  it('binds scope permissions to current subject, scope and policy independently of the session aggregate', async () => {
    const subject = session({ permissions: ['overview.read', 'audit.read'] });
    const correct = scopePermissions(staging, subject, ['overview.read']);
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json(correct));
    const api = new AdminClient(fetcher);
    expect((await api.scopePermissions(subject, staging)).permissions).toEqual(['overview.read']);
    for (const changed of [{ ...correct, principal_id: 'foreign' }, { ...correct, scope: otherScope }, { ...correct, policy_version: 'new-policy' }]) {
      fetcher.mockResolvedValue(json(changed));
      await expect(api.scopePermissions(subject, staging)).rejects.toMatchObject({ code: 'SCOPE_MISMATCH' });
    }
    fetcher.mockResolvedValue(json({ ...correct, unrestricted_admin: true }));
    await expect(api.scopePermissions(subject, staging)).rejects.toThrow('INVALID_RESPONSE');
  });
  it('rejects dangerous audit fields and malformed detail identities without mutation or retry', async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValue(json({ ...auditEvent(), credential: 'never render' }));
    const api = new AdminClient(fetcher);
    await expect(api.auditEvent(staging, 'event_fixture')).rejects.toThrow('INVALID_RESPONSE');
    fetcher.mockClear();
    await expect(api.auditEvent(staging, '../admin')).rejects.toThrow('INVALID_IDENTIFIER');
    expect(fetcher).not.toHaveBeenCalled();
  });

});

describe('reconciliation case directory', () => {
  const scope = {environment:'dev', kind:'tenant', scope_id:'owner-a'} as const;
  const row = {case_id:'case-a', owner_id:'owner-a', business_ref:'operation-a', next_check_at:'2026-11-19T10:00:00Z', state:'waiting_external', version:'2'};
  it('checks the selected owner and exact detail target before display', async () => {
    const fetcher=vi.fn<typeof fetch>().mockResolvedValueOnce(json({data:[row],next_cursor:'opaque'})).mockResolvedValueOnce(json({...row,case_id:'other'})).mockResolvedValueOnce(json({data:[{...row,owner_id:'other'}]}));
    const client=new AdminClient(fetcher);
    expect((await client.cases(scope)).data).toEqual([row]);
    await expect(client.reconciliationCase(scope,'case-a')).rejects.toMatchObject({code:'TARGET_MISMATCH'});
    await expect(client.cases(scope,'opaque')).rejects.toMatchObject({code:'SCOPE_MISMATCH'});
    await expect(client.cases({...scope,kind:'region'})).rejects.toMatchObject({code:'SCOPE_MISMATCH'});
    expect(fetcher).toHaveBeenCalledTimes(3);
  });
});

describe('case changes', () => {
  const tenant = {environment:'dev',kind:'tenant',scope_id:'test-owner'} as const;
  const event = {action_id:'test-action',actor_id:'reviewer',version:'3',occurred_at:'2026-11-20T10:00:00Z',
    payload:{change:'note',case_id:'owned-case',note:'A checked record'}};
  const history = {case_id:'owned-case',owner_id:'test-owner',version:'3',data:[event]};
  it('rejects a history entry belonging to another case, even if page metadata matches',async()=>{
    const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(json(history)).mockResolvedValueOnce(json({...history,data:[{...event,payload:{...event.payload,case_id:'foreign'}}]}));
    const api = new AdminClient(fetcher);
    expect((await api.caseActivity(tenant,'owned-case')).data[0].payload.change).toBe('note');
    await expect(api.caseActivity(tenant,'owned-case')).rejects.toMatchObject({code:'TARGET_MISMATCH'});
  });
  it('rejects unrecognized case edits locally before creating an action',async()=>{
    const fetcher=vi.fn<typeof fetch>(); const api=new AdminClient(fetcher);
    await expect(api.createAction({scope:tenant,ticket_id:'ticket',reason:'A scoped request',target_version:'2',action_type:'case.update',
      payload:{change:'close',case_id:'owned-case',resolution_ref:'report',balance:'1'}},'csrf','intent')).rejects.toThrow();
    expect(fetcher).not.toHaveBeenCalled();
  });
});
