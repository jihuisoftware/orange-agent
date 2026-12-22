import {useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import {Alert,Button,Spin} from 'antd';
import {Link} from 'react-router';
import {CapabilityClient,knownReference,type ModelCapabilities as Receipt} from '../api/model-capabilities';
import type {UserSession} from '../api/contracts';

const api=new CapabilityClient();
const names={'MP-01':'Responses','MP-02':'Chat Completions','MP-03':'Embeddings','MP-04':'Orange Inference'};
const usage:Record<string,string>={optional_terminal_native_totals:'可选的最终 token 总量',required_batch_prompt_and_total_tokens:'整批输入与总 token 数',versioned_meter_receipt:'版本化计量回执'};
const cancel:Record<string,string>={stop_request_and_discard_uncommitted_output:'停止请求并丢弃未提交输出',cancel_entire_batch:'取消整批请求',request_then_confirm_at_executor:'由执行端确认取消'};
const modalities={text:'文本生成',embedding:'文本向量',image:'图像生成',transcription:'语音转写'};
function Details({receipt}:{receipt:Receipt}){
  const d=receipt.descriptor,i=d.interface;
  return <section className="model-capability-detail" aria-label="已核对的能力">
    <h2>{modalities[i.modality]}</h2><dl>
      <dt>运行时</dt><dd>{d.runtime.engine}</dd>
      {i.modality==='text' && d.text_generation && <>
        <dt>上下文窗口</dt><dd>{i.context_tokens} token</dd><dt>单次输出上限</dt><dd>{d.text_generation.max_output_tokens} token，受剩余上下文约束</dd>
        <dt>工具定义上限</dt><dd>{d.text_generation.max_tool_definitions}</dd>
      </>}
      {i.modality==='embedding' && <><dt>向量维数</dt><dd>{i.dimensions}</dd><dt>批量上限</dt><dd>{i.max_batch} 段，每段最多 {i.max_tokens_per_text} token</dd></>}
      {i.modality==='image' && <><dt>输出尺寸</dt><dd>{i.width} × {i.height}</dd><dt>采样步数</dt><dd>{i.steps}</dd></>}
      {i.modality==='transcription' && <><dt>音频格式</dt><dd>{i.sample_rate} Hz，{i.channels} 声道</dd><dt>时长上限</dt><dd>{i.max_decoded_ms/1000} 秒</dd></>}
    </dl>
    <h3>协议与取消</h3>
    <table><thead><tr><th>协议</th><th>用量回执</th><th>取消边界</th></tr></thead>
      <tbody>{d.protocols.map(p=><tr key={p.profile}><td>{p.profile} · {names[p.profile]}</td><td>{usage[p.usage]}</td><td>{cancel[p.cancellation]}</td></tr>)}</tbody></table>
    <details><summary>版本摘要</summary><dl>
      <dt>模型清单 SHA-256</dt><dd><code>{d.manifest_sha256}</code></dd><dt>能力 SHA-256</dt><dd><code>{receipt.capability_sha256}</code></dd>
      {d.chat_template && <><dt>聊天模板 SHA-256</dt><dd><code>{d.chat_template.template_sha256}</code></dd><dt>GGUF 模板</dt><dd>{d.chat_template.metadata_key}，{d.chat_template.utf8_bytes} 字节</dd></>}
    </dl></details>
  </section>;
}
export default function ModelCapabilities({session}:{session:UserSession}){
  const [selected,setSelected]=useState('');
  const root=['model-capabilities',session.session_id,session.user_id];
  const list=useQuery({queryKey:[...root,'list'],queryFn:({signal})=>api.references(signal),retry:false,gcTime:0,refetchOnWindowFocus:'always'});
  const rows=list.isError?[]:list.data??[];
  const model=rows.find(r=>r.model_version===selected)??rows.find(r=>r.model_version==='qwen-local-test-v1')??rows[0];
  const lookup=useQuery({queryKey:[...root,model?.model_version,model?.manifest_sha256],queryFn:({signal})=>api.capabilities(model!,signal),
    enabled:Boolean(model && knownReference(model) && !list.isError),retry:false,gcTime:0,refetchOnWindowFocus:'always'});
  return <><div className="page-heading"><div><h1>模型能力</h1><p>查看固定版本的协议、上限和模板。提交算力任务时需另行核对节点与报价。</p></div><div><Link to="/tasks">返回模型任务</Link> <Button disabled={list.isFetching} onClick={async()=>{const refreshed=await list.refetch();if(!refreshed.isError && model && knownReference(model)){await lookup.refetch();}}}>核对模型清单</Button></div></div>
    {list.isError?<Alert type="error" title="无法读取模型清单" action={<Button onClick={()=>void list.refetch()}>重试</Button>}/>:
      list.isPending?<Spin aria-label="正在加载模型清单"/>:!model?<p role="status">没有可见参考模型。</p>:
      <><label>参考模型 <select value={model.model_version} onChange={e=>setSelected(e.target.value)}>{rows.map(row=><option key={row.model_version}>{row.model_version}</option>)}</select></label>
        {!knownReference(model)?<p role="status">当前客户端尚未核对这个版本。</p>:lookup.isError?<Alert type="error" title="无法核对模型能力" action={<Button onClick={()=>void lookup.refetch()}>重新核对</Button>}/>:
          list.isFetching||lookup.isFetching||!lookup.data?<p role="status">正在核对能力回执…</p>:<Details receipt={lookup.data}/>}
      </>}
  </>;
}
