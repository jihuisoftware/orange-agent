import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { Alert, Button, Card, Input } from 'antd';
import { Link } from 'react-router';
import { ApiFailure,uploadIntentRateNotice } from '../api/client';
import { ComputeClient } from '../api/compute-client';
import { sha256,type InspectedImage } from '../api/compute-contracts';
import type { UserSession } from '../api/contracts';

export function ImageOutputInspection({ api, session, invalidate, sharingHref, canUpload=true }: {
  api: ComputeClient; session: UserSession; invalidate: () => void; sharingHref?: (resource:string) => string; canUpload?:boolean;
}) {
  const [upload, setUpload] = useState('');
  const [result, setResult] = useState<InspectedImage>();
  const [error, setError] = useState('');
  const [pending, setPending] = useState(false);
  const active = useRef<AbortController | null>(null);
  const picker=useRef<HTMLInputElement>(null);
  const [file,setFile]=useState<File>();
  const retireFile=useCallback(()=>{
    setFile(undefined);
    if(picker.current) picker.current.value='';
  },[]);

  const clear = useCallback(() => {
    active.current?.abort();
    active.current = null;
    setResult(undefined);
    setPending(false);
    setError('');
  }, []);
  useEffect(() => {
    const retire = () => { clear(); retireFile();setUpload(''); };
    const hide = () => { if (document.hidden) retire(); };
    document.addEventListener('visibilitychange', hide);
    window.addEventListener('offline', retire);
    return () => {
      document.removeEventListener('visibilitychange', hide);
      window.removeEventListener('offline', retire);
      active.current?.abort();
      active.current = null;
    };
  }, [clear,retireFile]);
  useEffect(() => {
    if (!result || pending) return;
    const timer = window.setTimeout(clear, 15000);
    return () => window.clearTimeout(timer);
  }, [result, pending, clear]);

  async function inspect(event: FormEvent) {
    event.preventDefault();
    clear();
    const current = new AbortController();
    active.current = current;
    setPending(true);
    try {
      const next = await api.inspectImage(session, upload.trim(), current.signal);
      if (active.current === current && !document.hidden) setResult(next);
    } catch (reason) {
      if (active.current !== current) return;
      if (reason instanceof ApiFailure && reason.status === 401) { invalidate(); return; }
      setError('无法核对该图像，请检查上传记录 ID、内容权限和文件格式。');
    } finally {
      if (active.current === current) { active.current = null; setPending(false); }
    }
  }

  async function uploadFile() {
    if (!file || active.current || !canUpload) return;
    const id=upload.trim()||crypto.randomUUID();
    if(!/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/.test(id)) {setError('上传记录 ID 无效。');return;}
    if(file.size===0||file.size>(16<<20)) {setError('请选择不超过 16 MiB 的 PNG 文件。');return;}
    clear();setUpload(id);setPending(true);
    const current=new AbortController();active.current=current;
    try {
      const hash=await sha256(new Uint8Array(await file.arrayBuffer()));
      if(current.signal.aborted) return;
      const request={upload_id:id,size_bytes:String(file.size),media_type:'image/png' as const,sha256:hash};
      const original=await api.beginUpload(session,request,current.signal);
      if(original.state==='staging') await api.putImage(session,request,file,current.signal);
      else if(original.state!=='available') throw Error('UPLOAD_UNAVAILABLE');
      const inspected=await api.inspectImage(session,id,current.signal);
      if(active.current===current && !document.hidden) {setResult(inspected);retireFile();}
    } catch(reason) {
      if(active.current!==current) return;
      if(reason instanceof ApiFailure && reason.status===401) { invalidate();return; }
      setError(uploadIntentRateNotice(reason) ?? '未确认图像可用。重试会先核对同一上传记录，请保留其 ID。');
    } finally {if(active.current===current) {active.current=null;setPending(false);}}
  }

  async function download() {
    if (!result || active.current) return;
    const current=new AbortController();
    active.current=current;setPending(true);setError('');
    try {
      const bytes=await api.downloadImage(session,upload.trim(),result,current.signal);
      if (active.current!==current || document.hidden) return;
      const url=URL.createObjectURL(new Blob([bytes],{type:'image/png'}));
      const link=document.createElement('a');
      link.href=url;link.download=result.artifact_id+'.png';
      try {link.click();} finally {window.setTimeout(()=>URL.revokeObjectURL(url),1000);}
    } catch(reason) {
      if (active.current!==current) return;
      setResult(undefined);
      if (reason instanceof ApiFailure && reason.status===401) {invalidate();return;}
      setError('图像下载未完成，请重新核对内容权限和版本。');
    } finally {if(active.current===current) {active.current=null;setPending(false);}}
  }

  return <Card><details onToggle={event => { if (!event.currentTarget.open) {clear();retireFile();} }}>
    <summary>核对已存图像</summary>
    <form onSubmit={inspect}>
      <label>图像上传记录 ID
        <Input value={upload} maxLength={128} onChange={event => { clear(); setUpload(event.target.value); }} />
      </label>
      <Button htmlType="submit" loading={pending} disabled={!/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/.test(upload.trim())}>
        校验 PNG
      </Button>
    </form>
    {canUpload && <div>
      <label>选择图像文件<input ref={picker} type="file" accept=".png,image/png" disabled={pending}
        onChange={event=>{clear();setFile(event.currentTarget.files?.[0]);}} /></label>
      <Button disabled={!file || pending} onClick={()=>void uploadFile()}>上传并校验 PNG</Button>
    </div>}
    {error && <Alert type="error" title={error} />}
    {result && <dl aria-label="图像校验结果">
      <dt>资源 ID</dt><dd>{result.artifact_id} {sharingHref && <Link to={sharingHref(result.artifact_id)}>管理共享权限</Link>}</dd>
      <dt>版本</dt><dd>{result.version_id}</dd>
      <dt>图像</dt><dd>{result.content.width} × {result.content.height} RGB PNG · {result.content.bytes} 字节</dd>
      <dt>文件 SHA-256</dt><dd><code>{result.content.sha256}</code></dd>
      <dt>像素 SHA-256</dt><dd><code>{result.content.rgb_sha256}</code></dd>
    </dl>}
    {result && <Button disabled={pending} onClick={()=>void download()}>下载已校验 PNG</Button>}
  </details></Card>;
}
