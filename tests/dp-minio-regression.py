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
dp_minio_settings_valid 192.0.2.5 http stellar-backup us-east-1
for ip in 0.0.0.0 127.0.0.1 169.254.1.1 224.1.1.1 255.255.255.255 192.168.122.256; do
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
whiptail_inputbox() { echo "UNEXPECTED FRESH INSTALL INPUT" >&2; exit 96; }
whiptail() { echo "UNEXPECTED TRANSPORT MENU" >&2; exit 98; }
whiptail_msgbox() { :; }
whiptail_yesno() { echo "UNEXPECTED FRESH INSTALL CONFIRMATION" >&2; exit 95; }
dp_minio_install() { echo 'UNEXPECTED INSTALL' >&2; exit 99; }
log() { :; }
'''
bash(helpers+fn("step_14_configure_minio_backup")+mock+"\nstep_14_configure_minio_backup")
bash(helpers+fn("step_14_configure_minio_backup")+mock+r'''
ip() { return 1; }
MGT_IP_ADDR=10.20.7.98
step_14_configure_minio_backup
DRY_RUN=0
rc=0; step_14_configure_minio_backup || rc=$?
[[ "$rc" == 1 ]]
''')
bash(helpers+fn("step_14_configure_minio_backup")+mock+r'''
ip() { printf '%s\n' '2: mgt inet 10.20.7.98/24' '2: mgt inet 10.20.7.99/24'; }
rc=0; step_14_configure_minio_backup || rc=$?
[[ "$rc" == 1 ]]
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
assert "bucket=stellar-backup" in fn("step_14_configure_minio_backup")
assert "region=us-east-1" in fn("step_14_configure_minio_backup")
assert "whiptail_inputbox" not in fn("step_14_configure_minio_backup")
assert "whiptail_yesno" not in fn("step_14_configure_minio_backup")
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

# Existing install: exercise actual update transaction on a private fixture;
# substitute only filesystem root, fixture ownership, service and S3 operations.
existing=fn("dp_minio_existing_settings").replace("== 0:700",'== "$(id -u):700"')
private=fn("dp_minio_private_file").replace("== 0:600:1",'== "$(id -u):600:1"')
a=s.index("\ndp_minio_rebind() (")+1
rebind=s[a:s.index("\n)\n",a)+3]
rebind=rebind.replace("cfg=/etc/xdr-minio bin=/opt/xdr-minio/bin",'cfg="$fixture/cfg" bin="$fixture/bin"')
rebind=rebind.replace('"$EUID" == 0','"$EUID" == "$(id -u)"')
rebind=rebind.replace('/stellar-backup','"$fixture/data"').replace('== \'xdr-minio:xdr-minio 750\'','== "$(id -un):$(id -gn) 750"')
# quoted data path in stat is safe in fixture; avoid a doubled quote
rebind=rebind.replace('"$fixture/data"', '"$fixture/data"')
bash(helpers+private+existing+rebind+r'''
fixture=$(mktemp -d); trap 'rm -rf -- "$fixture"' EXIT
mkdir -m 700 "$fixture/cfg"; mkdir -m 750 "$fixture/data"; mkdir "$fixture/bin"
cfg="$fixture/cfg"
umask 077
printf '10.20.7.98|http|stellar-backup|us-east-1\n' > "$cfg/settings"
cp "$cfg/settings" "$cfg/setup-complete"
printf 'MINIO_ROOT_USER=unchanged\nMINIO_ROOT_PASSWORD=unchanged\nMINIO_BIND=10.20.7.98:9000\n' > "$cfg/server.env"
printf 'Endpoint URL: http://10.20.7.98:9000\nBucket: stellar-backup\nAccess Token: xdrdp0123456789abcdef\nSecret Token: 0123456789abcdef0123456789abcdef0123456789abcdef\nRegion: us-east-1\n' > "$cfg/connection.txt"
printf 'backup-data' > "$fixture/data/object"
printf '#!/bin/bash\n[[ "$MC_HOST_xdrdp" == *"@192.168.10.100:9000" ]]\n' > "$fixture/bin/mc"
cp "$fixture/bin/mc" "$fixture/bin/minio"
chmod 700 "$fixture/bin/"*
DRY_RUN=0
log() { :; }
ip() { echo '2: mgt inet 192.168.10.100/24'; }
ss() { :; }
systemctl() { return 0; }
dp_minio_ready() { return 0; }
sleep() { :; }
before=$(grep -v '^Endpoint URL:' "$cfg/connection.txt")
if dp_minio_rebind 192.168.10.101; then exit 51; fi
[[ "$(cat "$cfg/settings")" == 10.20.7.98\|http\|stellar-backup\|us-east-1 ]]
DRY_RUN=1
if dp_minio_rebind 192.168.10.100; then exit 52; fi
DRY_RUN=0
ss() { echo busy; }
if dp_minio_rebind 192.168.10.100; then exit 53; fi
ss() { :; }
# Failed restart restores all four files, then a successful retry updates them.
oldsum=$(sha256sum "$cfg/settings" "$cfg/setup-complete" "$cfg/server.env" "$cfg/connection.txt")
systemctl() { [[ "$1" != restart ]]; }
if dp_minio_rebind 192.168.10.100; then exit 54; fi
[[ "$(sha256sum "$cfg/settings" "$cfg/setup-complete" "$cfg/server.env" "$cfg/connection.txt")" == "$oldsum" ]]
systemctl() { return 0; }
dp_minio_rebind 192.168.10.100
[[ "$(dp_minio_existing_settings "$cfg")" == 192.168.10.100\|http\|stellar-backup\|us-east-1 ]]
[[ "$(grep -v '^Endpoint URL:' "$cfg/connection.txt")" == "$before" ]]
[[ "$(cat "$fixture/data/object")" == backup-data ]]
grep -qx 'MINIO_ROOT_PASSWORD=unchanged' "$cfg/server.env"
dp_minio_rebind 192.168.10.100
''')
bash(helpers+fn("dp_minio_rebind_menu")+mock+r'''
dp_minio_existing_settings() { echo '10.20.7.98|http|stellar-backup|us-east-1'; }
dp_minio_rebind() { exit 98; }
whiptail_inputbox() { [[ "$1" == 'STEP 14 - Change MinIO IP' ]] || exit 96; echo 10.20.7.99; }
whiptail_yesno() { [[ "$1" == 'STEP 14 - Confirm IP change' ]]; }
dp_minio_rebind_menu
whiptail_yesno() { return 1; }
rc=0; dp_minio_rebind_menu || rc=$?
[[ "$rc" == 2 ]]
''')
print("PASS existing MinIO IP rebind, rollback, active-connection refusal, DRY_RUN, credential/data preservation")

# HTTP is an expected configuration, not a warning. Genuine failures still fail.
assert "MINIO-TLS" not in fn("dp_minio_validation")
assert "HTTP WARNING" not in fn("step_14_configure_minio_backup")
validation=fn("dp_minio_validation").replace("cfg=/etc/xdr-minio",'cfg="$fixture/cfg"').replace("/etc/systemd/system/xdr-minio.service",'$fixture/unit').replace("/opt/xdr-minio/bin/",'$fixture/bin/').replace("/stellar-backup",'$fixture/data').replace("!= 0:700",'!= "$(id -u):700"').replace("== 'xdr-minio:xdr-minio 750'",'== "$(id -un):$(id -gn) 750"')
bash(helpers+private+validation+r'''
fixture=$(mktemp -d); trap 'rm -rf -- "$fixture"' EXIT
installer_validation_item() { echo "$1 $2"; }
systemctl() { return 0; }
dp_minio_ready() { return 0; }
[[ "$(dp_minio_validation)" == 'INFO MINIO' ]]
mkdir -m 700 "$fixture/cfg"; mkdir -m 750 "$fixture/data"; mkdir "$fixture/bin"
umask 077
printf '10.20.7.98|http|stellar-backup|us-east-1\n' > "$fixture/cfg/settings"
cp "$fixture/cfg/settings" "$fixture/cfg/setup-complete"
touch "$fixture/cfg/server.env" "$fixture/cfg/connection.txt"
touch "$fixture/bin/minio" "$fixture/bin/mc"; chmod 700 "$fixture/bin/"*
[[ "$(dp_minio_validation)" == 'OK MINIO' ]]
dp_minio_ready() { return 1; }
[[ "$(dp_minio_validation)" == 'FAIL MINIO' ]]
dp_minio_ready() { return 0; }
systemctl() { return 1; }
[[ "$(dp_minio_validation)" == 'FAIL MINIO' ]]
systemctl() { return 0; }
chmod 644 "$fixture/cfg/connection.txt"
[[ "$(dp_minio_validation)" == 'FAIL MINIO' ]]
chmod 600 "$fixture/cfg/connection.txt"
printf 'invalid\n' > "$fixture/cfg/setup-complete"
[[ "$(dp_minio_validation)" == 'FAIL MINIO' ]]
''')
print("PASS HTTP normal validation, real failure checks, no extra HTTP warning confirmation")
