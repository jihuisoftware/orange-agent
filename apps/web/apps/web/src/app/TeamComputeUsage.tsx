import {useState} from 'react';
import {Button,Card} from 'antd';
import {useQuery} from '@tanstack/react-query';
import {TeamClient,type ComputePeriodCap,type Intent} from '../api/team';

const api=new TeamClient();

type EditorProps={org:string;manager:boolean;isOwner:boolean;ceiling:string|null;submit:(intent:Intent)=>Promise<void>;disabled:boolean};
function PeriodLimit({cap,org,manager,isOwner,ceiling,submit,disabled}:EditorProps&{cap:ComputePeriodCap}){
  const [value,setValue]=useState(cap.limit_microcredits??'');
  const valid=/^(0|[1-9][0-9]{0,18})$/.test(value)&&BigInt(value)<=9223372036854775807n&&
    (isOwner||ceiling!==null&&BigInt(value)<=BigInt(ceiling))&&value!==cap.limit_microcredits;
  return <section aria-label="单月算力上限">
    <p>{cap.limit_microcredits===null?'本月尚未设置独立上限。':'月上限 '+cap.limit_microcredits+' 微积分，已占用 '+cap.consumed_microcredits+' 微积分。'}</p>
    {manager&&<form onSubmit={e=>{e.preventDefault();if(valid&&!disabled)void submit({op:'period_cap',org,key:crypto.randomUUID(),target:cap.period,body:{expected_version:cap.version,limit_microcredits:value}});}}>
      <label>月上限（微积分） <input inputMode="numeric" maxLength={19} value={value} onChange={e=>setValue(e.target.value)} disabled={disabled}/></label>
      <Button htmlType="submit" disabled={!valid||disabled}>保存 {cap.period} 上限</Button>
    </form>}
  </section>;
}

export function TeamComputeUsage(props:EditorProps&{sessionId:string}){
  const {org,sessionId}=props;
  const [open,setOpen]=useState(false),[input,setInput]=useState(''),[period,setPeriod]=useState('');
  const query=useQuery({queryKey:['team',sessionId,org,'compute-usage',period],enabled:open,
    queryFn:({signal})=>api.computeUsageMonth(org,period||undefined,signal),retry:false,gcTime:0,
    refetchInterval:open?5000:false,refetchIntervalInBackground:false});
  const data=open&&!query.isError?query.data:undefined;
  const month=data?.period;
  const cap=useQuery({queryKey:['team',sessionId,org,'period-cap',month],enabled:!!month&&open,
    queryFn:({signal})=>api.periodCap(org,month!,signal),retry:false,gcTime:0,refetchInterval:open?5000:false});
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
    {month&&cap.isError&&<p role="alert">当前无法核对单月上限。</p>}
    {month&&!cap.isError&&cap.data?.period===month&&<PeriodLimit key={month+':'+cap.data.version} cap={cap.data} {...props}/>}
  </details></Card>;
}
