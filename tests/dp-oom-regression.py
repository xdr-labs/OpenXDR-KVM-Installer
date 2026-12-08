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
# An installer session can defer the five-minute recovery cron for >10 min.
# Same-boot, same recorded QEMU identity remains eligible until recovery.
assert ok(record,event,now=900_000_001)
assert not ok({**record,"boot":"different"},event)
assert not ok({**record,"name":"../other"},event)
assert "shut off (crashed)" in body and "PENDING.exists()" in body and "LOCK_NB" in body
print("PASS_OOM_exact_PID_boot_cgroup_time_and_lifecycle_guards")

# Real recovery routine with isolated runtime records and mocked virsh.
# A failed start must preserve the event for the next cron run; a successful
# start must not consume the newly written QEMU identity.
import tempfile, json, subprocess
with tempfile.TemporaryDirectory(prefix="dp-oom-retry-") as tmp:
    d=pathlib.Path(tmp)
    old={**record,"pid":2147483646}
    crash={**event,"MESSAGE":event["MESSAGE"].replace("pid=1234,","pid=2147483646,")}
    raw=json.dumps(old)+"\n"
    meta=d/(old["name"]+".lkg.meta.json")
    pid=d/(old["name"]+".lkg")
    done=d/(old["name"]+".lkg.recovered")
    meta.write_text(raw); pid.write_text(str(old["pid"])+"\n")
    ns.update(RUN=d,PENDING=d/"rename.pending",boot=lambda:boot,mono=lambda:900_000_001,
              read_safe=lambda p,limit=8192:p.read_text())
    calls=[]
    state=["shut off (crashed)"]
    fail=[True]
    fresh={**old,"pid":2147483645,"recorded_us":900_000_001}
    def vir(*args):
        if args[0]=="domuuid":return old["uuid"]
        if args[0]=="domstate":return state[0]
        if args[0]=="start":
            calls.append(args)
            if fail[0]:raise subprocess.CalledProcessError(1,["virsh","start"])
            # Simulate the concurrent start hook writing the next generation.
            meta.write_text(json.dumps(fresh)+"\n");pid.write_text(str(fresh["pid"])+"\n")
            return ""
        raise AssertionError(args)
    ns["vir"]=vir
    state[0]="shut off (shutdown)"
    assert not ns["recover_one"](meta,[crash]) and not calls
    state[0]="shut off (crashed)"
    (d/"rename.pending").touch()
    assert not ns["recover_one"](meta,[crash]) and not calls
    (d/"rename.pending").unlink()
    try:ns["recover_one"](meta,[crash])
    except subprocess.CalledProcessError:pass
    else:raise AssertionError("failed start was accepted")
    assert len(calls)==1 and meta.read_text()==raw and not done.exists()
    fail[0]=False
    assert ns["recover_one"](meta,[crash])
    assert len(calls)==2 and done.read_text()==raw
    assert json.loads(meta.read_text())==fresh
    # Even if the old generation remains on disk, success is not replayed.
    meta.write_text(raw);pid.write_text(str(old["pid"])+"\n")
    assert not ns["recover_one"](meta,[crash]) and len(calls)==2
print("PASS OOM delayed recovery, failed-start retry, successful-generation deduplication and fresh identity preservation")


# Test the actual renderers, atomic helper installation, and live-domain seeding
# against a temporary filesystem and mocked libvirt (no guest lifecycle calls).
import subprocess,tempfile,re,os
def fn(n):
    a=s.index('\n'+n+'() {\n')+1
    return s[a:s.index('\n}\n',a)+3]
with tempfile.TemporaryDirectory(prefix="dp-oom-upgrade-") as tmp:
    d=pathlib.Path(tmp)
    funcs='\n'.join(fn(n) for n in ('dp_oom_recorder_content','dp_oom_checker_content','dp_install_oom_helpers'))
    # The test changes only the destination and privilege guard.
    funcs=funcs.replace('/usr/bin/last_known_good_pid',str(d/'last_known_good_pid')).replace('/usr/bin/check_vm_state',str(d/'check_vm_state')).replace('/usr/bin/.xdr-oom.',str(d/'.xdr-oom.')).replace('"$EUID" == 0','"$EUID" == "$(id -u)"').replace('== 0:1','== "$(id -u):1"')
    # Recorder rendering must stay exactly the already-qualified implementation.
    script=funcs+r'''
log() { :; }
virsh() {
  case "$*" in
    *'list --name') printf 'dl-master\nda-worker1\nother-vm\n';;
    *'domstate dl-master'|*'domstate da-worker1') echo running;;
    *) return 99;;
  esac
}
timeout() { [[ "$1" == 25 && "$2" == "$fixture/last_known_good_pid" ]]; echo "$3" >> "$fixture/seeded"; }
DRY_RUN=1
dp_install_oom_helpers
[[ ! -e "$fixture/check_vm_state" ]]
DRY_RUN=0
dp_install_oom_helpers
[[ "$(cat "$fixture/seeded")" == $'dl-master\nda-worker1' ]]
[[ -x "$fixture/check_vm_state" && -x "$fixture/last_known_good_pid" ]]
bash -n "$fixture/check_vm_state"; bash -n "$fixture/last_known_good_pid"
'''
    subprocess.run(['bash','-euo','pipefail','-c',script],env={**os.environ,'fixture':tmp},check=True)
print("PASS OOM upgrade DRY_RUN, atomic helper install, master/worker identity seeding")
