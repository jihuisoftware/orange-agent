"""Local comparison only. Forward typed receipts for one owned real read to a no-network Codex process."""
import json
from pathlib import Path
import queue
import re
import subprocess
import threading
import uuid
from linux_platform_inputs import local_image_id

def container_args(docker,image,volume,profile):
    if not re.fullmatch(r"orange-reference-[0-9a-f]{32}",volume):raise ValueError("Owned volume required")
    return [*docker,"run","--rm","--pull=never","--platform","linux/arm64","--network","none","--read-only","--cap-drop","ALL",
            "--security-opt","no-new-privileges","--pids-limit","128","--memory","768m","--tmpfs","/tmp:rw,nosuid,nodev,mode=1777,size=96m",
            "--tmpfs","/root:rw,nosuid,nodev,mode=0700,size=64m","--mount","type=volume,source="+volume+",target=/opt/reference,readonly",
            "--env","ORANGE_REFERENCE_PROFILE="+profile,"--entrypoint","python3","-i",image,"-B","-u","/opt/reference/reference.py"]

class LiveReference:
    def __init__(self,root,volume,context):
        self.docker=["docker","--context",context]
        lock=json.loads((root/"config/linux-platform-arm64.lock.json").read_bytes())
        image=local_image_id(self.docker,lock["build_image"])
        self.name="orange-codex-live-"+uuid.uuid4().hex
        cmd=container_args(self.docker,image,volume,"live-orange")
        pos=cmd.index("--rm")+1;cmd[pos:pos]=["--name",self.name]
        self.proc=subprocess.Popen(cmd,stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True,bufsize=1)
        self.messages=queue.Queue()
        def read():
            try:
                for line in self.proc.stdout:
                    if len(line)>65536:raise ValueError("Oversize sidecar message")
                    self.messages.put(json.loads(line))
            except Exception as e:self.messages.put(e)
            finally:self.messages.put(None)
        threading.Thread(target=read,daemon=True).start()
        self.proposal=None;self.result_sent=False;self.final=None
    def receive(self,kind):
        msg=self.messages.get(timeout=125)
        if isinstance(msg,Exception):raise msg
        if not isinstance(msg,dict) or msg.get("type")!=kind:
            raise RuntimeError("Missing expected sidecar event "+kind)
        return msg
    def send(self,msg):
        self.proc.stdin.write(json.dumps(msg)+"\n");self.proc.stdin.flush()
    def begin(self):
        first=self.receive("provider_request")
        assert first["ordinal"]==1 and set(first["catalogue"])=={"request_user_input","orange_read_file"}
    def agree(self,call,arguments):
        self.send(dict(type="tool_proposal",call=call,arguments=arguments))
        actual=self.receive("sidecar_proposal")
        assert actual["call"]==call and actual["arguments"]==arguments and actual["name"]=="orange_read_file"
        self.proposal=call
    def deliver(self,result):
        assert self.proposal and not self.result_sent and isinstance(result,str) and len(result.encode())<32768
        self.send(dict(type="committed_tool_result",call=self.proposal,text=result))
        second=self.receive("provider_request")
        assert second["ordinal"]==2 and second["result_id_matched"] and second["result_text_matched"]
        self.result_sent=True
    def finish(self,text):
        assert self.result_sent and text
        self.send(dict(type="committed_final",text=text))
        report=self.receive("sidecar_completed")
        assert report["provider_requests"]==2 and report["reviewed_tool_calls"]==1 and report["final_text_matched"]
        if self.proc.wait(timeout=30):raise ValueError("Reference process failed after terminal receipt")
        self.final=report
        return report
    def close(self):
        if self.proc.poll() is None:
            subprocess.run([*self.docker,"rm","-f",self.name],capture_output=True,timeout=25)
            self.proc.terminate()
            self.proc.wait(timeout=20)
        self.proc.stdin.close();self.proc.stdout.close()
