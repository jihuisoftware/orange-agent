import { readFileSync } from 'node:fs';
import { AccountClient, ApiFailure, InvalidResponse } from '@orange-agent/sdk';
const raw=readFileSync(0);if(raw.length>8192) process.exit(2);
const q=JSON.parse(raw);
try {
  const client=new AccountClient(q.origin,q.token,{requireVersion:q.strict});
  const page={after:q.after,limit:q.limit};
  const value=q.op==='earnings'?await client.earnings(page):q.op==='wallet'?await client.wallet():q.op==='budgets'?await client.budgets({after:q.after,limit:q.limit}):await client.budgetClosure(q.root);
  console.log(JSON.stringify({value}));
} catch(e) {
  const error=e instanceof ApiFailure?{error:'api',code:e.code,status:e.status}:
    {error:e instanceof InvalidResponse?'response':e instanceof TypeError && !e.cause?'input':'transport'};
  console.log(JSON.stringify(error));
}
