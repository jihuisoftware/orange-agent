import {useState} from 'react';
import {Button,Card} from 'antd';
import {useQuery} from '@tanstack/react-query';
import {TeamClient} from '../api/team';

const api=new TeamClient();

export function TeamComputeUsage({org,sessionId}:{org:string;sessionId:string}){
  const [open,setOpen]=useState(false),[input,setInput]=useState(''),[period,setPeriod]=useState('');
  const query=useQuery({queryKey:['team',sessionId,org,'compute-usage',period],enabled:open,
    queryFn:({signal})=>api.computeUsageMonth(org,period||undefined,signal),retry:false,gcTime:0,
    refetchInterval:open?5000:false,refetchIntervalInBackground:false});
  const data=open&&!query.isError?query.data:undefined;
  const valid=input===''||/^(?!0000)[0-9]{4}-(0[1-9]|1[0-2])$/.test(input);
  return <Card><details onToggle={event=>setOpen(event.currentTarget.open)}>
    <summary>按月核对算力用量</summary>
    <p>作业归入首次冻结时的 UTC 月份。跨月结算会更新原月份的金额。</p>
    <form onSubmit={event=>{event.preventDefault();if(valid){if(period===input)void query.refetch();else setPeriod(input);}}}>
      <label>UTC 月份 <input type="month" value={input} onChange={event=>setInput(event.target.value)}/></label>
      <Button htmlType="submit" disabled={!valid}>查询月份</Button>
    </form>
    {query.isError&&<p role="alert">当前无法核对该月的算力用量。</p>}
    {data&&<dl aria-label="组织月度算力用量">
      <dt>冻结归属月份</dt><dd>{data.period} UTC</dd>
      <dt>待结算作业和冻结金额</dt><dd>{data.pending_jobs} 笔 · {data.reserved_microcredits} 微积分</dd>
      <dt>已结算或冲正作业和原消费额</dt><dd>{data.closed_jobs} 笔 · {data.spent_microcredits} 微积分</dd>
    </dl>}
  </details></Card>;
}
