#!/usr/bin/env python3
"""Offline STEP 14 regression. No real host/service changes."""
import json,pathlib,re,subprocess
root=pathlib.Path(__file__).resolve().parents[1]
s=(root/"DP-Installer.sh").read_text()
def fn(n):
    a=s.index("\n"+n+"() {")+1
    return s[a:s.index("\n}\n",a)+3]
def bash(code):
    return subprocess.run(["bash","-c","set -euo pipefail\n"+code],text=True,capture_output=True,check=True,timeout=15).stdout
helpers=fn("dp_minio_settings_valid")+fn("dp_minio_policy")
bash(helpers+r'''
dp_minio_settings_valid 192.168.122.1 https stellar-backup us-east-1
dp_minio_settings_valid 10.20.7.98 http stellar-backup us-east-1
for ip in 0.0.0.0 8.8.8.8 127.0.0.1 192.168.122.256; do
    if dp_minio_settings_valid "$ip" https stellar-backup us-east-1; then exit 1; fi
done
for b in 'Abc' 'ab' 'a/b' 'x;touch' 'foo*' 'foo..bar'; do
    if dp_minio_settings_valid 10.20.7.98 https "$b" us-east-1; then exit 1; fi
done
''')
policy=json.loads(bash(helpers+"\ndp_minio_policy stellar-backup"))
assert policy["Statement"]==[
    {"Effect":"Allow","Action":["s3:ListBucket"],"Resource":["arn:aws:s3:::stellar-backup"]},
    {"Effect":"Allow","Action":["s3:GetObject","s3:PutObject","s3:DeleteObject"],"Resource":["arn:aws:s3:::stellar-backup/*"]}]
mock=r'''
DRY_RUN=1
ip() { echo '2: virbr0 inet 192.168.122.1/24'; }
whiptail_inputbox() { printf '%s\n' "$3"; }
whiptail() { echo https >&2; }
whiptail_msgbox() { :; }
whiptail_yesno() { return 0; }
dp_minio_install() { echo 'UNEXPECTED INSTALL' >&2; exit 99; }
log() { :; }
'''
bash(helpers+fn("step_14_configure_minio_backup")+mock+"\nstep_14_configure_minio_backup")
bash(helpers+fn("step_14_configure_minio_backup")+mock+r'''
whiptail_inputbox() { return 1; }
rc=0; step_14_configure_minio_backup || rc=$?
[[ "$rc" == 2 ]]
''')
assert not re.search(r"nfs",s,re.I)
assert '"14_configure_minio_backup"' in s
assert 'dp_minio_install "$ip" "$scheme" "$bucket" "$region" "$stage"' in s
assert "127.0.0.1:9001" in s and "MINIO_BROWSER=off" in s
# Data root and default bucket share the same memorable name.
assert "/stellarcyber-minio" not in s
assert "data=/stellar-backup " in s
assert "RequiresMountsFor=/stellar-backup" in s
assert "ReadWritePaths=/stellar-backup" in s
assert "--certs-dir /opt/xdr-minio/certs /stellar-backup" in s
assert "/stellar-backup" in fn("dp_minio_validation")
assert "Data: /stellar-backup" in fn("step_14_configure_minio_backup")
assert " stellar-backup)" in fn("step_14_configure_minio_backup")

assert s.index('dp_minio_artifacts_valid "$stage"') < s.index('install -d -m 0700 "$cfg"')
print("PASS MinIO private endpoint, scoped policy, DRY_RUN, cancellation, artifact preflight, menu replacement")
