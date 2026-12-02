#!/usr/bin/env python3.12
"""Test the progress/cancellation protocol and kernel mount parsing without claiming a GPU observation."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch

from sdxl_progress import StepObserver

ROOT=Path(__file__).resolve().parents[1]
def module(name,path):
    spec=importlib.util.spec_from_file_location(name,path)
    value=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


def check_memory_decisions(benchmark, png, receipt):
    supervisor = module("sdxl_target", ROOT/"scripts/run-linux-sdxl-attempt.py")
    mib = 1024**2
    cap = supervisor.CONTAINER_MEMORY_GIB * 1024**3
    device = "GPU-00000000-0000-0000-0000-000000000001"
    paths = [png.parent/name for name in ("work", "weights", "reports")]
    for path in paths:
        path.mkdir(mode=0o700)
    work, weights, reports = paths
    qualification = ROOT/"distribution/sdxl-linux/qualification.json"
    args = argparse.Namespace(gpu_uuid=device, work_root=work, weights=weights, reports=reports, context="default",
                              qualification=qualification, qualification_sha256=hashlib.sha256(qualification.read_bytes()).hexdigest())
    driver = {"name":"fixture", "driver_version":"fixture", "total_memory_mib":8}

    def run_sample(requested_ram, requested_gpu, ram, samples, expected, successful_cases):
        args.required_system_memory_bytes = requested_ram
        args.required_single_gpu_memory_bytes = requested_gpu
        before = set(reports.iterdir())
        def execute_fixture(cmd, request, cancel):
            assert successful_cases == 1 and not cancel
            output = Path(cmd[cmd.index("--output")+1])
            output.write_bytes(png.read_bytes())
            value = dict(receipt, attempt_id=request["attempt_id"], seed=request["seed"], device_uuid=device)
            return 0, json.dumps(value).encode(), 25, False, 0.01
        with (patch.object(benchmark, "observe_gpu", side_effect=[(driver,v) for v in samples]) as probe,
              patch.object(benchmark, "linux_available_memory", return_value=ram),
              patch.object(supervisor, "gpu_usage", return_value=1) as usage,
              patch.object(supervisor, "recovered_gpu", return_value=True) as recovered,
              patch.object(benchmark, "execute", side_effect=execute_fixture) as launch):
            status = benchmark.benchmark(args, supervisor)
        assert status == (3 if expected == "skip_insufficient_memory" else 2)
        assert launch.call_count == usage.call_count == recovered.call_count == successful_cases
        assert all(c.args == (device,True) for c in probe.call_args_list)
        added, = set(reports.iterdir()) - before
        result = json.loads((added/"attempt.json").read_bytes())
        assert result["status"] == "blocked_environment" and result["reason"] == expected
        assert result["public_worker_admission"] is False and "repeat_pixels_equal" not in result
        assert len(result["cases"]) == successful_cases == len(list(added.glob("*.png")))
        checks = result["model_memory_checks"]
        assert [c["case"] for c in checks] == ["first","repeat"][:len(samples)]
        assert checks[-1]["required_system_memory_bytes"] == str(requested_ram)
        assert checks[-1]["required_single_gpu_memory_bytes"] == str(requested_gpu)
        assert checks[-1]["decision"] == expected and not list(work.iterdir())
    run_sample(mib+1, 0, mib, [2], "skip_insufficient_memory", 0)
    run_sample(cap+1, 0, cap+2, [2], "skip_insufficient_memory", 0)
    run_sample(0, 2*mib+1, None, [2], "skip_insufficient_memory", 0)
    run_sample(0, 8*mib+1, None, [None], "skip_insufficient_memory", 0)
    run_sample(0, 2*mib, None, [None], "unknown", 0)
    run_sample(1, 0, None, [2], "unknown", 0)
    run_sample(0, 2*mib, None, [9], "unknown", 0)
    run_sample(mib, 2*mib, mib, [2,1], "skip_insufficient_memory", 1)
    # An attach exit code alone cannot distinguish ordinary SIGKILL from OOM.
    killed = {"Running": False, "Status":"exited", "OOMKilled":True, "ExitCode":137}
    assert supervisor.confirmed_oom(killed,137)
    for changes, attached in (({"OOMKilled":False},137), ({"OOMKilled":"true"},137), ({"Status":"running"},137),
                              ({"Running":True},137), ({"ExitCode":1},137), ({},1)):
        assert not supervisor.confirmed_oom({**killed,**changes}, attached)
    args.required_system_memory_bytes = args.required_single_gpu_memory_bytes = 0
    for released in (True,False):
        before = set(reports.iterdir())
        with (patch.object(benchmark,"observe_gpu",return_value=(driver,None)),
              patch.object(supervisor,"gpu_usage",return_value=1),
              patch.object(supervisor,"recovered_gpu",return_value=released),
              patch.object(benchmark,"execute",return_value=(3,b"",0,False,0.01)) as ran):
            if released:
                assert benchmark.benchmark(args,supervisor) == 3
            else:
                try:
                    benchmark.benchmark(args,supervisor)
                except RuntimeError as error:
                    assert "final driver observations" in str(error)
                else:
                    raise AssertionError("Unconfirmed release counted as an environment skip")
        journal, = set(reports.iterdir()) - before
        result = json.loads((journal/"attempt.json").read_bytes())
        assert ran.call_count == 1 and not result["cases"] and not list(journal.glob("*.png"))
        assert result["public_worker_admission"] is False
        if released:
            assert result["status"] == "blocked_environment" and result["reason"] == "confirmed_container_oom"
            assert result["blocked_case"]["case"] == "first" and result["blocked_case"]["observed_quiescence"]
        else:
            assert result["status"] == "incomplete" and "blocked_case" not in result
    assert benchmark.assess_memory(0,0,None,cap,8,None)["decision"] == "not_requested"


def main():
    runner=module("sdxl_runner",ROOT/"distribution/sdxl-linux/runner.py")
    benchmark=module("sdxl_benchmark",ROOT/"scripts/benchmark-sdxl-device.py")
    def mount(where,flags):
        return f"401 7 0:1 / {where} {flags},relatime - ext4 /dev/fixture rw\n"
    fixed=mount("/weights","ro")
    assert runner.readonly_weights(fixed)
    assert runner.readonly_weights(fixed+mount("/weights/tokenizer","ro"))
    for records in ("",mount("/elsewhere","ro"),mount("/weights","rw"),fixed+mount("/weights/unet","rw"),fixed+fixed):
        assert not runner.readonly_weights(records)
    try:runner.readonly_weights("unknown")
    except runner.Rejected:pass
    else:raise AssertionError("Unreadable mount info accepted")
    def step(n):
        return {"phase":"denoising","completed_steps":n,"attempt_id":"sample"}
    with tempfile.TemporaryFile() as stream:
        observer=StepObserver("sample")
        wire=json.dumps(step(1)).encode()+b"\n"
        stream.write(wire[:5]);stream.flush()
        assert not observer.read(stream.fileno()) and stream.tell()==5
        stream.write(wire[5:]);stream.flush()
        assert observer.read(stream.fileno())==[step(1)] and stream.tell()==len(wire)
        assert not observer.read(stream.fileno())
        for n in range(2,26):stream.write(json.dumps(step(n)).encode()+b"\n")
        stream.write(b'{"phase":"complete"}\n');stream.flush()
        assert len(observer.read(stream.fileno()))==24
    for invalid in [step(2),dict(step(1),completed_steps=True),dict(step(1),prompt="private"),{"phase":"complete"}]:
        with tempfile.TemporaryFile() as stream:
            stream.write(json.dumps(invalid).encode()+b"\n");stream.flush()
            try:StepObserver("sample").read(stream.fileno())
            except ValueError:pass
            else:raise AssertionError("Invalid progress accepted")
    request={"attempt_id":"sample"}
    cmd=[sys.executable,"-c","import sys,time;sys.stdin.read();print("+repr(json.dumps(step(1)))+",file=sys.stderr,flush=True);time.sleep(30)"]
    status,raw,steps,terminated,_=benchmark.execute(cmd,request,True)
    assert status!=0 and not raw and steps==1 and terminated
    from PIL import Image
    with tempfile.TemporaryDirectory() as tmp:
        png=Path(tmp)/"result.png"
        image=Image.new("RGB",(1024,1024),(235,116,40))
        image.putpixel((512,512),(50,25,0))
        image.save(png)
        request={"attempt_id":"fixture","seed":6}
        receipt={**request,"model_version":benchmark.PROFILE,"steps":25,"gpu_release_observed":True,"media_type":"image/png",
                 "width":1024,"height":1024,"bytes":png.stat().st_size,"sha256":hashlib.sha256(png.read_bytes()).hexdigest(),
                 "rgb_sha256":hashlib.sha256(image.tobytes()).hexdigest(),"peak_allocated_bytes":1,"peak_reserved_bytes":2}
        benchmark.validate_receipt(receipt,request,png)
        for field,value in (("rgb_sha256","0"*64),("peak_allocated_bytes",0),("steps",24),("width",1000),("media_type","image/jpeg")):
            try:benchmark.validate_receipt({**receipt,field:value},request,png)
            except RuntimeError:pass
            else:raise AssertionError("Unqualified PNG or sample accepted")
        check_memory_decisions(benchmark, png, receipt)
        png.write_bytes(png.read_bytes()[:-7])
        try:benchmark.validate_receipt(receipt,request,png)
        except RuntimeError:pass
        else:raise AssertionError("Damaged output accepted")
    print("PASS memory boundaries, container cap, incomplete device readings and preserving completed cases on skip")
    print("PASS mount namespace policies, partial progress reads, fixed step identity and real process cancellation after a fixture step; no GPU benchmark claimed")


if __name__=="__main__":
    main()
