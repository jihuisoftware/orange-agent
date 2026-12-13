"""Personal User API acceptance driver. No real device registration."""
import json
from pathlib import Path
import re
import subprocess
import tempfile
import time
from urllib.parse import urlsplit, parse_qs
import uuid

from environment import APP, tool_environment


def qualify(sql, login, tls, bridge, user, owner, *, live=None):
    env, tools = tool_environment()
    env.update(CARGO_NET_OFFLINE="true", CARGO_BUILD_JOBS="1", CARGO_INCREMENTAL="0",
               CARGO_PROFILE_DEV_DEBUG="0", CARGO_PROFILE_TEST_DEBUG="0",
               ORANGE_PAIR_LIBRARY=str(bridge.resolve(strict=True)))
    if live is not None:
        env.update(live.inspection_environment())
    interrupt_job = live is not None and hasattr(live, "submit_order")
    prefix = "interrupt,resume," if interrupt_job else ""
    if interrupt_job:
        env["ORANGE_TEST_INTERRUPT_JOB"] = "1"
    actions = prefix + ("pause,resume,drain,resume" if live is not None else "pause,resume")
    with tempfile.TemporaryDirectory(prefix="orange-device-") as private, tempfile.TemporaryFile() as log:
        tmp = Path(private).resolve()
        (tmp / "host").mkdir(mode=0o700)
        (tmp / "ca.pem").write_bytes((tls / "ca.pem").read_bytes())
        env["ORANGE_PAIR_WORK"] = str(tmp)
        cmd = [tools["flutter"], "--suppress-analytics", "test", "--no-pub",
               "--reporter", "expanded", "acceptance/personal_supply_test.dart"]
        child = subprocess.Popen(cmd, cwd=APP, env=env, stdout=log, stderr=subprocess.STDOUT)
        codes = []
        scopes = (("supply-settings", "supply:settings"), ("supply", "supply:read"), ("supply-interrupt", "supply:interrupt"), ("supply-control", "supply:manage"))
        changes = ("SELECT string_agg(action,',' ORDER BY applied_revision) "
                   "FROM personal_supply_changes WHERE node_id='desktop-device'")
        active = "SELECT count(*) FROM personal_job_grants WHERE desktop_scope LIKE 'supply:%' AND NOT revoked"
        try:
            end = time.monotonic() + 300
            while child.poll() is None:
                if (tmp / "start").is_file():
                    route, scope = scopes[len(codes)]
                    url = urlsplit((tmp / "start").read_text())
                    (tmp / "start").unlink()
                    assert url.scheme == "https" and url.netloc == "127.0.0.1:43122"
                    assert url.path == "/api/v1/auth/desktop-" + route and not url.fragment
                    query = parse_qs(url.query, strict_parsing=True)
                    assert set(query) == {"grant", "verifier"} and all(len(v) == 1 for v in query.values())
                    assert re.fullmatch("[a-f0-9]{64}", query["verifier"][0])
                    grant = str(uuid.UUID(query["grant"][0]))
                    code = login(url.path + "?" + url.query)
                    codes.append(code)
                    assert sql(f"SELECT user_id,owner_id,desktop_scope FROM personal_job_pairings "
                               f"WHERE pairing_id='{grant}' AND NOT accepted") == f"{user}|{owner}|{scope}"
                    assert sql(active) == "0"
                    if interrupt_job and scope == "supply:manage":
                        assert sql(changes) == "interrupt"
                    else:
                        assert not sql(changes)
                    if live is None:
                        sql("UPDATE worker_sessions SET last_seen_at=clock_timestamp(),"
                            "expires_at=clock_timestamp()+interval '45 seconds' WHERE node_id='interrupt-device'")
                        sql("UPDATE worker_sessions SET last_seen_at=clock_timestamp(),"
                            "expires_at=clock_timestamp()+interval '45 seconds' WHERE node_id='desktop-device'")
                    else:
                        live.assert_connected()
                    pending = tmp / "input.pending"
                    pending.touch(mode=0o600)
                    pending.write_text(json.dumps(dict(proof=code, grant=grant)))
                    pending.replace(tmp / "input.json")
                if interrupt_job and (tmp / "run-order").is_file():
                    (tmp / "run-order").unlink()
                    assert len(codes)==3 and sql(active)=="1" and not sql(changes)
                    live.submit_order()
                    (tmp / "running-order").touch()
                if interrupt_job and (tmp / "cancel-order").is_file():
                    (tmp / "cancel-order").unlink()
                    assert sql(changes)=="interrupt"
                    live.check_cancelled()
                    (tmp / "order-cleaned").touch()
                if (tmp / "heartbeat").exists():
                    assert live is None and sql(changes) == "pause"
                    assert sql(active) == "1"
                    (tmp / "heartbeat").unlink()
                    sql("UPDATE worker_sessions SET last_seen_at=clock_timestamp(),"
                        "expires_at=clock_timestamp()+interval '45 seconds' WHERE node_id='desktop-device'")
                if live is not None and (tmp / "stop-worker").exists():
                    assert sql(changes) == prefix + "pause,resume,drain"
                    (tmp / "stop-worker").unlink()
                    live.stop()
                if live is not None and (tmp / "restart-worker").exists():
                    assert sql(changes) == prefix + "pause,resume,drain"
                    (tmp / "restart-worker").unlink()
                    live.restart()
                if len(codes) == 4 and not (tmp / "revoked").exists() and sql(changes) == actions:
                    if sql(active) == "0":
                        (tmp / "revoked").touch()
                if time.monotonic() > end:
                    raise TimeoutError("desktop supply test exceeded deadline")
                time.sleep(.1)
            log.seek(0)
            report = log.read().decode(errors="replace")
            for code in codes:
                report = report.replace(code, "[redacted]")
            print(re.sub(r"o[jsciw]1\.[a-f0-9.-]+", "[redacted]", report), flush=True)
            assert child.returncode == 0 and "+1: All tests passed!" in report
            assert len(codes) == 4 and sql(changes) == actions
            assert sql(active) == "0" and sql("SELECT count(*) FROM job_settlements") == "0"
            assert sql("SELECT mode,revision FROM personal_supply_policy WHERE node_id='desktop-device'") == ("enabled|6" if interrupt_job else "enabled|4" if live is not None else "enabled|2")
            assert sql("SELECT days,zone,revision FROM personal_setting_changes WHERE node_id='desktop-device' AND kind='window'") == "127|Asia/Tokyo|1"
            assert sql("SELECT minimum_first,minimum_output FROM provider_rate_revisions WHERE node_id='desktop-device' AND modality='text'") == "1600|4800"
            print("PASS Flutter confirmed independent weekly settings and two exact net price thresholds",flush=True)
            for record in (tmp / "host").rglob("*.sqlite*"):
                content = record.read_bytes()
                assert all(code.encode() not in content for code in codes)
                assert not re.search(rb"o[sciw]1\.[a-f0-9-]{36}\.", content)
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=15)
    if live is not None:
        live.assert_connected()
        print("PASS Flutter and native verifier, real mTLS Worker heartbeats, pause, resume, drain across process exit, reconnect, explicit resume and revocation", flush=True)
        return
    print("PASS Flutter + native bridge + HTTPS + OIDC + PostgreSQL, separate scopes, pages, cancel, pause, heartbeat fixture, resume and disconnect", flush=True)
