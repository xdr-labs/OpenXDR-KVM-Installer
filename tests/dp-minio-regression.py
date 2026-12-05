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
dp_minio_settings_valid 192.168.122.1 http stellar-backup us-east-1
dp_minio_settings_valid 10.20.7.98 http stellar-backup us-east-1
for scheme in https ftp ""; do
    if dp_minio_settings_valid 10.20.7.98 "$scheme" stellar-backup us-east-1; then exit 1; fi
done
for ip in 0.0.0.0 8.8.8.8 127.0.0.1 192.168.122.256; do
    if dp_minio_settings_valid "$ip" http stellar-backup us-east-1; then exit 1; fi
done
for b in 'Abc' 'ab' 'a/b' 'x;touch' 'foo*' 'foo..bar'; do
    if dp_minio_settings_valid 10.20.7.98 http "$b" us-east-1; then exit 1; fi
done
''')
policy=json.loads(bash(helpers+"\ndp_minio_policy stellar-backup"))
assert policy["Statement"]==[
    {"Effect":"Allow","Action":["s3:ListBucket"],"Resource":["arn:aws:s3:::stellar-backup"]},
    {"Effect":"Allow","Action":["s3:GetObject","s3:PutObject","s3:DeleteObject"],"Resource":["arn:aws:s3:::stellar-backup/*"]}]
mock=r'''
DRY_RUN=1
ip() { echo '2: mgt inet 10.20.7.98/24'; }
whiptail_inputbox() { [[ "$1" != *Artifacts* ]] || exit 96; printf '%s\n' "$3"; }
whiptail() { echo "UNEXPECTED TRANSPORT MENU" >&2; exit 98; }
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
bash(helpers+fn("step_14_configure_minio_backup")+mock+r'''
whiptail_yesno() { [[ "$1" != "STEP 14 - HTTP WARNING" ]]; }
rc=0; step_14_configure_minio_backup || rc=$?
[[ "$rc" == 2 ]]
''')
assert "SUCCESS_COMMAND_SHOWN" in bash(helpers+fn("step_14_configure_minio_backup")+mock+r'''
DRY_RUN=0
whiptail_msgbox() {
    if [[ "$1" == "STEP 14 - MinIO ready" ]]; then
        [[ "$2" == *"cat /etc/xdr-minio/connection.txt"* ]] || exit 97
        echo "SUCCESS_COMMAND_SHOWN"
    fi
}
dp_minio_install() {
    [[ "$#" == 3 && "$1" == 10.20.7.98 && "$2" == stellar-backup && "$3" == us-east-1 ]]
}
step_14_configure_minio_backup
''')
assert not re.search(r"nfs",s,re.I)
assert '"14_configure_minio_backup"' in s
assert 'dp_minio_install "$ip" "$bucket" "$region"' in s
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
step14=s[s.index("# --- STEP 14: MinIO S3 backup storage ---"):s.index("\nmenu_config() {",s.index("# --- STEP 14: MinIO S3 backup storage ---"))]
assert 'scheme=http' in step14
assert "STEP 14 - Artifacts" not in step14
assert "virbr0" not in fn("step_14_configure_minio_backup")
assert "public.crt" not in step14 and "private.key" not in step14
assert "STEP 14 - Transport" not in step14
assert "scheme=http" in fn("step_14_configure_minio_backup")
assert "cat /etc/xdr-minio/connection.txt" in fn("step_14_configure_minio_backup")


assert s.index('dp_minio_download "$stage"') < s.index('install -d -m 0700 "$cfg"')
assert "sha256sum -c SHA256SUMS" in fn("dp_minio_download")
assert "https://github.com/minio/minio/releases/download/" in fn("dp_minio_download")
assert "https://github.com/minio/mc/releases/download/" in fn("dp_minio_download")
assert 'dp_minio_artifacts_valid "$stage"' in fn("dp_minio_download")
# DRY_RUN and failed downloads never reach artifact validation or install.
bash(fn("dp_minio_download")+r'''
DRY_RUN=1
curl() { exit 98; }
log() { :; }
if dp_minio_download /nonexistent; then exit 1; fi
DRY_RUN=0
uname() { echo x86_64; }
curl() { return 22; }
dp_minio_artifacts_valid() { exit 98; }
if dp_minio_download /nonexistent; then exit 1; fi
''')
# Corrupted payloads must fail the real pinned checksum check.
bash(fn("dp_minio_download")+r'''
DRY_RUN=0
log() { :; }
uname() { echo x86_64; }
curl() { printf wrong > "${@: -1}"; }
dp_minio_artifacts_valid() { exit 98; }
d=$(mktemp -d); trap 'rm -rf -- "$d"' EXIT
if dp_minio_download "$d"; then exit 1; fi
''')
print("PASS MinIO private endpoint, scoped policy, DRY_RUN, cancellation, artifact preflight, menu replacement")
