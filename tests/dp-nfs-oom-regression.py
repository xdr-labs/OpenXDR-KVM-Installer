#!/usr/bin/env python3
"""Isolated DP NFS and OOM regression; no host or VM changes."""
import copy, json, pathlib, re, subprocess, tempfile, os
root=pathlib.Path(__file__).resolve().parents[1]
s=(root/"DP-Installer.sh").read_text()
def fn(n):
    a=s.index("\n"+n+"() {")+1
    return s[a:s.index("\n}\n",a)+3]
names=("xdr_nfs_normalize_clients","xdr_nfs_export_line",
       "xdr_nfs_backup_write_exports_block","xdr_nfs_verify_managed_block")
with tempfile.TemporaryDirectory() as t:
    p=pathlib.Path(t); script=p/"test.sh"
    script.write_text("set -euo pipefail\n"+"\n".join(fn(n) for n in names)+r"""
[[ "$(xdr_nfs_normalize_clients multi '10.20.7.99, 192.168.122.2')" == '10.20.7.99 192.168.122.2' ]]
[[ "$(xdr_nfs_normalize_clients cidr '192.168.122.2/24')" == '192.168.122.0/24' ]]
for bad in '*' '10.20.7.99;touch' '192.168.122.256' '10.20.7.99 10.20.7.99' '10.20.7.99/24'; do
  if xdr_nfs_normalize_clients multi "$bad"; then exit 8; fi
done
if xdr_nfs_normalize_clients single '10.20.7.99 192.168.122.2'; then exit 9; fi
printf '# unrelated\n/other 10.1.2.3(ro)\n' > exports
xdr_nfs_backup_write_exports_block /stellarcyber '10.20.7.99 192.168.122.2' exports
xdr_nfs_verify_managed_block /stellarcyber '10.20.7.99 192.168.122.2' exports
if xdr_nfs_verify_managed_block /stellarcyber '10.20.7.99' exports; then exit 10; fi
grep -Fx '/other 10.1.2.3(ro)' exports
cp exports original
xdr_nfs_backup_write_exports_block /stellarcyber '10.20.7.99 192.168.122.2' exports
cmp original exports
xdr_nfs_backup_write_exports_block /stellarcyber '10.20.7.99' exports
xdr_nfs_verify_managed_block /stellarcyber '10.20.7.99' exports
! grep -qF '192.168.122.2' exports
printf '# XDR_NFS_BACKUP_BEGIN\n' >> exports
cp exports malformed
if xdr_nfs_backup_write_exports_block /stellarcyber '10.20.7.99' exports; then exit 11; fi
cmp exports malformed
ln -s original link
if xdr_nfs_backup_write_exports_block /stellarcyber '10.20.7.99' link; then exit 12; fi
echo PASS_NFS_EXACT_CLIENTS
""")
    subprocess.run(["bash",str(script)],cwd=t,check=True,timeout=20)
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
