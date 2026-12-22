#!/usr/bin/env python3
"""Session-paired loopback MCP companion. All tools operate exclusively on submitted data."""
import argparse
import base64
import csv
import hashlib
import hmac
import os
from pathlib import Path
import secrets
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import io
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
import re
import struct
import wave
import zlib

VERSION = '2025-11-25'
MAX_BODY = 1024 * 1024 + 4096
MAX_MEDIA = 640 * 1024
TEXT = dict(type='string', minLength=1, maxLength=16000)


def check(ok):
    if not ok:
        raise ValueError('unsupported input')


def obj(properties, required=None):
    return dict(type='object', properties=properties, required=list(properties) if required is None else required,
                additionalProperties=False)


def tool(name, description, schema, output):
    return dict(name=name, description=description, inputSchema=schema, outputSchema=obj(output),
                annotations=dict(readOnlyHint=True, openWorldHint=False, destructiveHint=False))


def media(mime):
    return dict(type='string', contentEncoding='base64', contentMediaType=mime, maxLength=873816)


NUMBER = dict(type='integer', minimum=0)
STRINGS = dict(type='array', items=dict(type='string'))
TOOLS = [
    tool('text_metrics', '统计文字、行数和 UTF-8 字节数。', obj({'text': TEXT}),
         dict(characters=NUMBER, lines=NUMBER, bytes=NUMBER)),
    tool('csv_profile', '检查 CSV 表头与每列空值。首行作为表头。', obj({'csv': TEXT}),
         dict(rows=NUMBER, headers=STRINGS, empty=dict(type='array', items=NUMBER))),
    tool('markdown_tasks', '从 Markdown 提取待办项目，跳过代码围栏。', obj({'markdown': TEXT}),
         dict(open=STRINGS, done=NUMBER)),
    tool('calendar_events', '读取 iCalendar 文本中的事件标题和开始时间，不联网。', obj({'calendar': TEXT}),
         dict(events=dict(type='array',items=obj(dict(title=dict(type='string'),start=dict(type='string')))))),
    tool('png_info', '核对 PNG 数据块，返回尺寸、颜色类型和原图。', obj({'media_base64': media('image/png')}),
         dict(width=NUMBER,height=NUMBER,channels=NUMBER)),
    tool('wav_clip', '从 16 位 PCM WAV 截取片段，返回音频和峰值。默认截取开头一秒。',
         obj(dict(media_base64=media('audio/wav'),start_ms=NUMBER,length_ms=dict(type='integer',minimum=1,maximum=10000)),['media_base64']),
         dict(frames=NUMBER, rate=NUMBER, channels=NUMBER, peak=NUMBER)),
]


def png_info(data):
    check(data[:8] == b'\x89PNG\r\n\x1a\n')
    offset=8
    info=None
    images=0
    while offset+12<=len(data):
        size,kind=struct.unpack_from('>I4s',data,offset)
        end=offset+12+size
        check(end<=len(data))
        check(zlib.crc32(data[offset+4:end-4])==struct.unpack_from('>I',data,end-4)[0])
        if kind==b'IHDR':
            check(offset==8 and size==13)
            w,h,depth,color,compression,method,interlace=struct.unpack_from('>IIBBBBB',data,offset+8)
            check(0<w<=4096 and 0<h<=4096 and w*h<=8388608 and depth==8 and color in [2,6])
            check(not (compression or method or interlace))
            info=dict(width=w,height=h,channels=3 if color==2 else 4)
        if kind==b'IDAT':
            images+=1
        if kind==b'IEND':
            check(images>0 and info and size==0 and end==len(data))
            return info
        offset=end
    raise ValueError('incomplete PNG')


def clip(data,start,length):
    check(type(start) is int and type(length) is int and start>=0 and 0<length<=10000)
    with wave.open(io.BytesIO(data),'rb') as source:
        rate=source.getframerate()
        channels=source.getnchannels()
        check(8000<=rate<=48000 and channels in [1,2] and source.getsampwidth()==2 and source.getcomptype()=='NONE')
        first=rate*start//1000
        count=min(source.getnframes()-first,rate*length//1000)
        check(0<count and count*channels*2+44<=MAX_MEDIA)
        source.setpos(first)
        frames=source.readframes(count)
        check(len(frames)==count*channels*2)
    buffer=io.BytesIO()
    with wave.open(buffer,'wb') as out:
        out.setframerate(rate)
        out.setnchannels(channels)
        out.setsampwidth(2)
        out.writeframes(frames)
    peak=max(abs(n) for n, in struct.iter_unpack('<h',frames))
    return dict(frames=count,rate=rate,channels=channels,peak=peak),buffer.getvalue()


def summary(name, result):
    if name=='text_metrics':
        return f"{result['characters']} 个字符，{result['lines']} 行，UTF-8 共 {result['bytes']} 字节。"
    if name=='csv_profile':
        missing=[f"第 {i} 列缺 {n} 项" for i,n in enumerate(result['empty'],1) if n]
        status='，'.join(missing[:5]) if missing else '没有空值'
        if len(missing)>5:
            status+=f"。另有 {len(missing)-5} 列含空值"
        return f"共 {result['rows']} 行数据，{len(result['headers'])} 列。{status}。"
    if name=='calendar_events':
        return f"找到 {len(result['events'])} 个日历事件。保留原始开始时间，未展开重复事件。"
    if name=='markdown_tasks':
        return f"剩余 {len(result['open'])} 项待办，已完成 {result['done']} 项。"
    if name=='png_info':
        mode='RGB' if result['channels']==3 else 'RGBA'
        return f"图片尺寸为 {result['width']} × {result['height']} 像素，颜色模式为 {mode}。"
    if name=='wav_clip':
        duration=result['frames']*1000/result['rate']
        return f"音频片段长 {duration:.1f} 毫秒，采样率 {result['rate']} Hz，{result['channels']} 声道。"
    raise ValueError('unknown tool')


def execute(name,args):
    schema=next(t['inputSchema'] for t in TOOLS if t['name']==name)
    check(isinstance(args,dict) and set(schema['required'])<=args.keys()<=schema['properties'].keys())
    extra=[]
    if 'media_base64' in args:
        data=base64.b64decode(args['media_base64'],validate=True)
        check(0<len(data)<=MAX_MEDIA)
        if name=='png_info':
            result=png_info(data)
            extra=[dict(type='image',mimeType='image/png',data=args['media_base64'])]
        else:
            result,body=clip(data,args.get('start_ms',0),args.get('length_ms',1000))
            extra=[dict(type='audio',mimeType='audio/wav',data=base64.b64encode(body).decode())]
    else:
        value=next(iter(args.values()))
        check(isinstance(value,str) and 0<len(value)<=16000 and '\0' not in value)
        if name=='text_metrics':
            result=dict(characters=len(value),lines=len(value.splitlines()),bytes=len(value.encode()))
        elif name=='csv_profile':
            reader=csv.reader(io.StringIO(value,newline=''),strict=True)
            names=next(reader)
            check(0<len(names)<=128 and len(set(names))==len(names) and all(h.strip() for h in names))
            empty=[0]*len(names)
            count=0
            for row in reader:
                check(len(row)==len(names))
                count+=1
                for i,cell in enumerate(row):
                    empty[i]+=int(not cell.strip())
            result=dict(rows=count,headers=names,empty=empty)
        elif name=='markdown_tasks':
            todo=[]
            done=0
            fence=None
            for line in value.splitlines():
                line=line.strip()
                if fence:
                    if line.startswith(fence):
                        fence=None
                elif line.startswith(('```','~~~')):
                    fence=line[:3]
                elif m:=re.fullmatch(r'[-*+]\s+\[([ xX])\]\s+(.+)',line):
                    if m[1]==' ':
                        todo.append(m[2])
                    else:
                        done+=1
            result=dict(open=todo,done=done)
        elif name=='calendar_events':
            events=[]
            event=None
            lines=re.sub(r'\r?\n[ \t]','',value).splitlines()
            check(lines[0]=='BEGIN:VCALENDAR' and lines[-1]=='END:VCALENDAR')
            for line in lines:
                key,_,data=line.partition(':')
                key=key.split(';')[0].upper()
                if line=='BEGIN:VEVENT':
                    check(event is None)
                    event={}
                elif line=='END:VEVENT':
                    check(event and set(event)=={'title','start'})
                    events.append(event)
                    event=None
                elif event is not None and key in ('SUMMARY','DTSTART'):
                    field='title' if key=='SUMMARY' else 'start'
                    check(field not in event and data)
                    event[field]=data
            check(event is None)
            result=dict(events=events)
        else:
            raise ValueError('unknown tool')
    text=json.dumps(result,separators=(',',':'),ensure_ascii=False)
    check(len(text.encode())<=24000)
    return dict(content=[dict(type='text',text=summary(name,result)),dict(type='text',text=text),*extra],structuredContent=result,isError=False)


class Handler(BaseHTTPRequestHandler):
    def log_message(self,*_):
        pass

    def setup(self):
        super().setup()
        self.connection.settimeout(5)

    def finish_response(self,status,payload=None):
        body=b'' if payload is None else json.dumps(payload,separators=(',',':'),ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header('Cache-Control','no-store')
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def identity(self):
        return dict(name='orange-tools',version='1.0.0')

    def do_POST(self):
        if self.path!='/mcp' or self.headers.get_all('Host')!=[f'127.0.0.1:{self.server.server_port}'] or self.headers.get('Origin') is not None:
            self.finish_response(403)
            return
        if self.headers.get_all('Content-Type')!=['application/json'] and getattr(self.server,'grant',None):
            self.finish_response(400)
            return
        try:
            check(self.headers.get_content_type()=='application/json' and 'Transfer-Encoding' not in self.headers)
            check(len(self.headers.get_all('Content-Length',[]))==1)
            n=int(self.headers['Content-Length'])
            check(0<n<=MAX_BODY)
            raw=self.rfile.read(n)
            check(len(raw)==n)
            req=json.loads(raw)
            check(req['jsonrpc']=='2.0' and isinstance(req.get('params',{}),dict))
            method=req['method']
            if method!='initialize':
                check(self.headers.get('MCP-Protocol-Version')==VERSION)
            if method=='notifications/initialized' and 'id' not in req:
                self.finish_response(202)
                return
            rid=req['id']
            check(type(rid) in (str,int))
        except (KeyError,TypeError,ValueError,RecursionError):
            self.finish_response(400)
            return
        if getattr(self.server,'grant',None) and not self.server.grant.active():
            return self.finish_response(401)
        data=req.get('params',{})
        reply=dict(jsonrpc='2.0',id=rid)
        if method=='initialize':
            reply['result']=dict(protocolVersion=VERSION,capabilities={'tools':{'listChanged':False}},
                                 serverInfo=self.identity())
        elif method=='tools/list' and data.get('cursor') in (None,'media'):
            reply['result']=dict(tools=TOOLS[4:]) if data.get('cursor') else dict(tools=TOOLS[:4],nextCursor='media')
        elif method=='tools/call':
            try:
                reply['result']=execute(data['name'],data.get('arguments',{}))
            except (KeyError,TypeError,ValueError,IndexError,OverflowError,EOFError,StopIteration,struct.error,csv.Error,wave.Error):
                reply['result']=dict(isError=True,content=[dict(type='text',text='Invalid or unsupported input')])
        elif method=='ping':
            reply['result']={}
        else:
            reply['error']=dict(code=-32601,message='Unsupported method')
        self.finish_response(200,reply)

    def do_GET(self):
        self.finish_response(405)


class Server(HTTPServer):
    def handle_error(self,*_):
        # Do not log user content, socket details or a remote traceback.
        pass



class Session:
    """Single-use pairing and one non-renewable, memory-only session."""
    def __init__(self):
        self.secret=secrets.token_urlsafe(24)
        self.token=None
        self.deadline=time.monotonic()+180

    def active(self):
        return time.monotonic()<self.deadline

    def authorized(self,headers,pair=False):
        key=self.secret if pair else self.token
        return (self.active() and key is not None and len(headers)==1 and headers[0].isascii()
                and hmac.compare_digest(headers[0],'Bearer '+key))

    def redeem(self):
        self.secret=None
        self.token=secrets.token_urlsafe(32)
        self.deadline=time.monotonic()+900
        return self.token

    def revoke(self):
        self.deadline=0
        self.token=self.secret=None


class PrivateHandler(Handler):
    def identity(self):
        return dict(name='orange-tools-paired',version='2.0.0')

    def do_POST(self):
        grant=self.server.grant
        if (self.headers.get_all('Host')!=[f'127.0.0.1:{self.server.server_port}']
                or 'Origin' in self.headers or 'Transfer-Encoding' in self.headers):
            return self.finish_response(403)
        if not grant.authorized(self.headers.get_all('Authorization',[]),self.path=='/pair'):
            return self.finish_response(401)
        if self.path in ('/pair','/revoke','/check'):
            if self.headers.get_all('Content-Length')!=['0']:
                return self.finish_response(400)
            if self.path=='/check':return self.finish_response(204)
            if self.path=='/revoke':
                grant.revoke()
                return self.finish_response(204)
            return self.finish_response(200,dict(token=grant.redeem()))
        super().do_POST()


class CertificateHandler(BaseHTTPRequestHandler):
    # No session material on this listener. The client pins the SHA-256
    # from the terminal before using the certificate for any TLS request.
    def log_message(self,*_):pass

    def do_GET(self):
        if (self.path!='/certificate' or 'Authorization' in self.headers or 'Origin' in self.headers or
                self.headers.get_all('Host')!=[f'127.0.0.1:{self.server.server_port}']):
            self.send_error(403)
            return
        self.send_response(200)
        self.send_header('Content-Type','application/pkix-cert')
        self.send_header('Cache-Control','no-store')
        self.send_header('Content-Length',str(len(self.server.der)))
        self.end_headers()
        self.wfile.write(self.server.der)


class LocalServer(Server):
    def get_request(self):
        conn,addr=super().get_request()
        conn.settimeout(3)
        try:
            if hasattr(self,'context'):
                conn=self.context.wrap_socket(conn,server_side=True)
            return conn,addr
        except OSError:
            conn.close()
            raise


def certificate():
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version=ssl.TLSVersion.TLSv1_2
    with tempfile.TemporaryDirectory(prefix='oa-local-cert-') as root:
        cert,key,config=(Path(root)/name for name in ('leaf.pem','key.pem','request.cnf'))
        config.write_text("""[req]
distinguished_name=subject
prompt=no
x509_extensions=extensions
[subject]
CN=Orange Tools
[extensions]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1
""")
        subprocess.run(['/usr/bin/openssl','req','-config',config,'-x509','-newkey','rsa:2048','-nodes',
                        '-days','1','-sha256','-out',cert,'-keyout',key],check=True,timeout=15,
                        stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,env={'PATH':'/usr/bin:/bin'})
        ctx.load_cert_chain(cert,key)
        return ctx,ssl.PEM_cert_to_DER_cert(cert.read_text())


def serve_paired(port,show):
    ctx,der=certificate()
    grant=Session()
    with LocalServer(('127.0.0.1',port),PrivateHandler) as service, LocalServer(('127.0.0.1',0),CertificateHandler) as public:
        service.context,service.grant,service.timeout=ctx,grant,.4
        public.der=der
        digest=base64.urlsafe_b64encode(hashlib.sha256(der).digest()).decode().rstrip('=')
        task=threading.Thread(target=public.serve_forever,kwargs={'poll_interval':.15},daemon=True)
        task.start()
        try:
            show(f'ot2.{service.server_port}.{public.server_port}.{digest}.{grant.secret}')
            while grant.active():
                service.handle_request()
        finally:
            grant.revoke()
            public.shutdown()
            task.join(4)


def main():
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--port',type=int,default=0)
    opts=parser.parse_args()
    if opts.port!=0 and not 1024<=opts.port<=65535:
        parser.error('expected 0 or 1024..65535')
    if not sys.stdout.isatty():
        parser.error('请从本机终端运行。配对码不能重定向到文件。')
    def display(code):
        print('Orange Tools · 在桌面“工具与扩展”中粘贴下面的一次性配对码。')
        print('3 分钟内有效。请勿分享。配对后最多使用 15 分钟。按 Ctrl+C 可停止。')
        print(code,flush=True)
    try:
        serve_paired(opts.port,display)
    except KeyboardInterrupt:
        pass
    except (OSError,subprocess.SubprocessError):
        sys.exit('无法启动本机工具。请检查端口是否已占用及系统 OpenSSL。')
    print('本次连接已关闭。再次使用请重新打开 Orange-Tools.command。')


if __name__=='__main__':
    main()
