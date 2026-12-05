#!/usr/bin/env python3
"""Isolated DP OOM recovery regression."""
import pathlib
root=pathlib.Path(__file__).resolve().parents[1]
s=(root/"DP-Installer.sh").read_text()
# Exercise actual embedded OOM matching predicate, not a second implementation.
body=s.split("<<'OOM_RECOVERY_PY'\n",1)[1].split("\nOOM_RECOVERY_PY\n",1)[0]
ns={"__name__":"fixture"};exec(compile(body,"oom","exec"),ns)
boot="87a2d7f5-6b67-4d42-95e4-b5b707b94324"
record=dict(version=1,name="dl-worker1",pid=1234,uuid="87a2d7f5-6b67-4d42-95e4-b5b707b94325",boot=boot,start_ticks=120,recorded_us=100_000_000,cgroups=["/machine.slice/test.scope"])
event=dict(_BOOT_ID=boot.replace("-",""),__MONOTONIC_TIMESTAMP="200000000",MESSAGE="oom-kill:constraint=CONSTRAINT_NONE,task_memcg=/machine.slice/test.scope,task=qemu-system-x86,pid=1234,uid=64055")
ok=lambda r,e,now=300_000_000:ns["matching_event"](r,[e],now,boot)
assert ok(record,event)
for msg in (event["MESSAGE"].replace("pid=1234,","pid=12345,"),event["MESSAGE"].replace("test.scope","other.scope"),"Out of memory: Killed process 1234 (qemu-system-x86)",event["MESSAGE"].replace("qemu-system-x86","python3")):
    assert not ok(record,{**event,"MESSAGE":msg})
assert not ok(record,{**event,"_BOOT_ID":"different"})
assert not ok(record,{**event,"__MONOTONIC_TIMESTAMP":"99999999"})
assert not ok(record,event,now=900_000_001)
assert not ok({**record,"boot":"different"},event)
assert not ok({**record,"name":"../other"},event)
assert "shut off (crashed)" in body and "PENDING.exists()" in body and "LOCK_NB" in body
print("PASS_OOM_exact_PID_boot_cgroup_time_and_lifecycle_guards")
