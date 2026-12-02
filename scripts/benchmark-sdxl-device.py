#!/usr/bin/env python3.12
"""Measure the fixed SDXL template on an explicitly selected local GPU; preserve incomplete runs."""
import argparse
import csv
import re
import hashlib
import json
import os
from pathlib import Path
import selectors
import signal
import subprocess
import sys
import time
import uuid

from sdxl_device_recovery import store_journal

ROOT = Path(__file__).resolve().parent
PROFILE = "sdxl-base-1.0-euler-fp16-cuda-v1"
PROMPT = "A single orange on a white plate."
LIMIT = 65536


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def byte_requirement(value):
    if not re.fullmatch(r"0|[1-9][0-9]{0,19}",value) or int(value)>2**64-1:
        raise argparse.ArgumentTypeError("Expected an unsigned 64-bit byte count")
    return int(value)


def memory_capacity(required, free, total):
    if not required:
        return "not_requested"
    if total is not None:
        if total<=0 or (free is not None and free>total):
            return "unknown"
        if total<required:
            return "insufficient"
    if free is None:
        return "unknown"
    return "insufficient" if free<required else "sufficient"


def linux_available_memory():
    try:
        entries=Path("/proc/meminfo").read_text().splitlines()
    except OSError:
        return None
    values=[re.fullmatch(r"MemAvailable:\s+([0-9]+) kB",line) for line in entries if line.startswith("MemAvailable:")]
    if len(values)!=1 or values[0] is None:
        return None
    return int(values[0][1])*1024


def assess_memory(required_ram, required_gpu, available_ram, container_limit, gpu_total_mib, gpu_free_mib):
    ram=memory_capacity(required_ram,available_ram,None)
    if required_ram>container_limit:
        ram="insufficient"
    gpu_free=None if gpu_free_mib is None else gpu_free_mib*1024**2
    gpu_total=None if gpu_total_mib is None else gpu_total_mib*1024**2
    gpu=memory_capacity(required_gpu,gpu_free,gpu_total)
    decision="within_observed_memory"
    if "insufficient" in (ram,gpu):
        decision="skip_insufficient_memory"
    elif "unknown" in (ram,gpu):
        decision="unknown"
    elif not (required_ram or required_gpu):
        decision="not_requested"
    return {"required_system_memory_bytes":str(required_ram),"required_single_gpu_memory_bytes":str(required_gpu),
            "available_system_memory_bytes":None if available_ram is None else str(available_ram),
            "container_limit_bytes":str(container_limit),"selected_gpu_total_mib":None if gpu_total_mib is None else str(gpu_total_mib),"selected_gpu_free_mib":None if gpu_free_mib is None else str(gpu_free_mib),
            "system_memory":ram,"single_gpu_memory":gpu,"decision":decision}


def execute(command, request, cancel_at_step):
    started = time.monotonic()
    completed = 0
    cancelled = False
    emitted = bytearray()
    fragment = b""
    error_bytes = 0
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        try:
            process.stdin.write(json.dumps(request).encode())
            process.stdin.close()
            with selectors.DefaultSelector() as selector:
                selector.register(process.stdout, selectors.EVENT_READ)
                selector.register(process.stderr, selectors.EVENT_READ)
                while selector.get_map():
                    require(time.monotonic()-started < 2000, "Benchmark deadline exceeded")
                    for key, _ in selector.select(timeout=1):
                        part = os.read(key.fileobj.fileno(), 8192)
                        if not part:
                            selector.unregister(key.fileobj)
                        elif key.fileobj is process.stdout:
                            emitted.extend(part)
                            require(len(emitted) <= LIMIT, "Receipt exceeds limit")
                        else:
                            error_bytes += len(part)
                            require(error_bytes <= LIMIT, "Diagnostics exceed limit")
                            lines = (fragment + part).split(b"\n")
                            fragment = lines.pop()
                            for line in lines:
                                if not line.startswith(b"{"):
                                    continue
                                event = json.loads(line)
                                require(type(event.get("completed_steps")) is int and event == {
                                    "phase":"denoising", "attempt_id":request["attempt_id"], "completed_steps":completed+1
                                } and completed < 25, "Unexpected benchmark progress")
                                completed += 1
                                if cancel_at_step and not cancelled:
                                    process.send_signal(signal.SIGTERM)
                                    cancelled = True
            status = process.wait(timeout=20)
        finally:
            if process.poll() is None:
                process.terminate()
                try: process.wait(timeout=120)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=10)
    return status, bytes(emitted), completed, cancelled, time.monotonic()-started


def validate_receipt(value, request, output):
    from sdxl_png import inspect_png, MAX_PNG
    require(value["attempt_id"] == request["attempt_id"] and value["model_version"] == PROFILE and value["seed"] == request["seed"]
            and value["gpu_release_observed"] is True and value["steps"] == 25 and value["media_type"] == "image/png"
            and (value["width"],value["height"]) == (1024,1024), "Wrong output receipt")
    require(type(value["peak_allocated_bytes"]) is int and type(value["peak_reserved_bytes"]) is int
            and 0 < value["peak_allocated_bytes"] <= value["peak_reserved_bytes"], "Missing GPU memory measurements")
    with output.open("rb") as stream:
        require(0 < os.fstat(stream.fileno()).st_size == value["bytes"] <= MAX_PNG, "Unexpected published size")
        try:
            content=inspect_png(stream.read(MAX_PNG+1))
        except (OSError,ValueError) as error:
            raise RuntimeError("Published PNG could not be verified") from error
        require(all(value[key]==measured for key,measured in content.items()),"Published pixels or bytes changed")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--qualification", required=True, type=Path)
    parser.add_argument("--qualification-sha256", required=True)
    parser.add_argument("--gpu-uuid",required=True)
    parser.add_argument("--weights",type=Path,required=True)
    parser.add_argument("--work-root",type=Path,required=True)
    parser.add_argument("--reports",type=Path,required=True,help="Existing private directory outside weights and work-root")
    parser.add_argument("--context",default="default")
    parser.add_argument("--required-system-memory-bytes",type=byte_requirement,default=0,help="Minimum RAM for this model profile")
    parser.add_argument("--required-single-gpu-memory-bytes",type=byte_requirement,default=0,help="Minimum available VRAM on the selected GPU")
    args = parser.parse_args()
    require(sys.platform=="linux" and os.getuid()!=0,"Physical benchmark requires the non-root owner on the target Linux host")
    from importlib.util import module_from_spec,spec_from_file_location
    spec=spec_from_file_location("orange_target",ROOT/"run-linux-sdxl-attempt.py")
    supervisor=module_from_spec(spec)
    spec.loader.exec_module(supervisor)
    return benchmark(args,supervisor)


def observe_gpu(device, with_free):
    smi=next((p for p in (Path("/usr/bin/nvidia-smi"),Path("/usr/lib/wsl/lib/nvidia-smi")) if p.is_file()),None)
    if smi is None:
        raise FileNotFoundError("NVIDIA driver observation unavailable")
    columns="uuid,name,driver_version,memory.total"+(",memory.free" if with_free else "")
    output=subprocess.check_output([smi,"-i",device,"--query-gpu="+columns,"--format=csv,noheader,nounits"],
                                   text=True,timeout=8,env={"PATH":"/usr/bin:/bin","LC_ALL":"C"})
    rows=list(csv.reader(output.splitlines(),skipinitialspace=True))
    require(len(rows)==1,"Expected exactly one selected GPU")
    fields=rows[0]
    require(len(fields)==(5 if with_free else 4) and fields[0].lower()==device.lower() and re.fullmatch(r"[0-9]+",fields[3]),"Incomplete physical device inventory")
    details={"name":fields[1],"driver_version":fields[2],"total_memory_mib":int(fields[3])}
    free=int(fields[4]) if with_free and re.fullmatch(r"[0-9]+",fields[4]) else None
    return details,free


def benchmark(args,supervisor):
    require(re.fullmatch(r"GPU-[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}",args.gpu_uuid),"One specific GPU required")
    work=supervisor.local_dir(args.work_root)
    weights=supervisor.local_dir(args.weights)
    reports=supervisor.local_dir(args.reports)
    require(not any(a.is_relative_to(b) for a,b in [(reports,weights),(weights,reports),(reports,work),(work,reports)]),
            "Report directory overlaps model or device state")
    require(len(args.qualification_sha256)==64 and hashlib.sha256(args.qualification.read_bytes()).hexdigest()==args.qualification_sha256,
            "Different operator-approved qualification")
    import tempfile
    suite=Path(tempfile.mkdtemp(prefix="sdxl-benchmark-",dir=reports))
    report={"model":PROFILE,"gpu":args.gpu_uuid,"qualification_sha256":args.qualification_sha256,"cases":[],"status":"running",
            "public_worker_admission":False}
    def save():
        store_journal(suite,report)
    save()
    try:
        needed=bool(args.required_system_memory_bytes or args.required_single_gpu_memory_bytes)
        for kind,seed in [("first",7341),("repeat",7341),("invalid-seed",-1),("cancel-after-step",7342),("after-cancel",7341)]:
            if needed or not report["cases"]:
                try:
                    driver, free = observe_gpu(args.gpu_uuid, needed)
                except (OSError, subprocess.SubprocessError):
                    if not needed:
                        raise
                    driver, free = None, None
                if driver is not None:
                    report["driver"] = driver
                if needed:
                    assessment = assess_memory(args.required_system_memory_bytes, args.required_single_gpu_memory_bytes,
                                               linux_available_memory(), supervisor.CONTAINER_MEMORY_GIB * 1024**3,
                                               None if driver is None else driver["total_memory_mib"], free)
                    report.setdefault("model_memory_checks", []).append({"case":kind, **assessment})
                    decision = assessment["decision"]
                    if decision in ("skip_insufficient_memory", "unknown") or driver is None:
                        reason = decision if decision != "within_observed_memory" else "driver_unavailable"
                        report.update(status="blocked_environment", reason=reason)
                        save()
                        print(suite/"attempt.json", flush=True)
                        return 3 if decision == "skip_insufficient_memory" else 2
                save()
            request={"protocol":1,"attempt_id":str(uuid.uuid4()),"model_version":PROFILE,"prompt":PROMPT,"seed":seed}
            output=suite/(kind+".png")
            cmd=[sys.executable,ROOT/"run-linux-sdxl-attempt.py","--qualification",args.qualification,"--qualification-sha256",args.qualification_sha256,
                 "--gpu-uuid",args.gpu_uuid,"--weights",weights,"--work-root",work,"--output",output,"--context",args.context,"--observe-progress"]
            baseline=supervisor.gpu_usage(args.gpu_uuid)
            status,raw,steps,cancelled,elapsed=execute(cmd,request,kind=="cancel-after-step")
            require(not (work/("gpu-"+args.gpu_uuid.lower())/"attempt.json").exists(), "Target device still fenced")
            require(supervisor.recovered_gpu(args.gpu_uuid,baseline),"Missing independent final driver observations")
            row={"case":kind,"attempt_id":request["attempt_id"],"elapsed_seconds":elapsed,"observed_steps":steps,
                 "status":status,"baseline_used_mib":baseline,"observed_quiescence":True}
            if status == supervisor.MEMORY_EXHAUSTED_EXIT:
                require(kind != "invalid-seed" and not raw and not output.exists(),"Unexpected output or execution for memory-blocked attempt")
                report.update(status="blocked_environment",reason="confirmed_container_oom",blocked_case=row)
                save()
                print(suite/"attempt.json",flush=True)
                return status
            if kind in ("cancel-after-step","invalid-seed"):
                require(status!=0 and not raw and not output.exists(), "Failed request published an artifact")
                if kind=="cancel-after-step":require(cancelled and 0<steps<25,"Cancellation did not follow an actual step")
                else:require(steps==0 and not cancelled,"Rejected request executed")
            else:
                require(status==0 and not cancelled,"Physical generation failed")
                receipt=json.loads(raw)
                validate_receipt(receipt,request,output)
                require(receipt["device_uuid"]==args.gpu_uuid,"Different physical device")
                row["receipt"]=receipt
            report["cases"].append(row)
            save()
        report["repeat_pixels_equal"]=len({case["receipt"]["rgb_sha256"] for case in report["cases"] if "receipt" in case})==1
        report["status"]="passed_local_development_benchmark"
        save()
        print(suite/"attempt.json",flush=True)
    except BaseException as error:
        report.update(status="incomplete",failure_type=type(error).__name__)
        save()
        raise


if __name__=="__main__":
    sys.exit(main())
