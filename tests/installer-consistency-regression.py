#!/usr/bin/env python3
"""Offline regression checks; never source installer entrypoints or change the host."""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FILES = ("DP-Installer.sh", "AIO-Sensor-Installer.sh", "Sensor-Installer.sh")
contents = {name: (ROOT / name).read_text() for name in FILES}

def fn(source, name):
    m = re.search(r"(?m)^" + re.escape(name) + r"\(\) \{$", source)
    assert m, f"function not found: {name}"
    end = source.find("\n}\n", m.start())
    assert end >= 0, f"unterminated function: {name}"
    return source[m.start():end + 3]

def bash(source):
    p = subprocess.run(["bash", "-c", "set -euo pipefail\n" + source],
                       capture_output=True, text=True, timeout=10)
    assert p.returncode == 0, f"Bash error: {p.stderr}; output={p.stdout}"

for filename, source in contents.items():
    subprocess.run(["bash", "-n", str(ROOT / filename)], check=True, timeout=10)
    assert "set -euo pipefail" in source
    assert "installer_vm_budget_check()" in source
    mock_host = """
log() { :; }
getconf() { echo 96; }
awk() { if [[ "$*" == *'/proc/meminfo'* ]]; then echo 256; else command awk "$@"; fi; }
"""
    bash(mock_host + fn(source, "installer_host_budget") + fn(source, "installer_vm_budget_check") + """
installer_vm_budget_check test 42 136 46 80
! installer_vm_budget_check test 48 150 48 80
! installer_vm_budget_check test 42 136 46 100
! installer_vm_budget_check test 0 8
! installer_vm_budget_check test '1; touch /tmp/bad' 4
! installer_vm_budget_check test 08 4
""")
    print("PASS", filename, "syntax, host resource budget and bad-input rejection")

dp = contents["DP-Installer.sh"]
aio = contents["AIO-Sensor-Installer.sh"]
sensor = contents["Sensor-Installer.sh"]

# STEP 05 must ignore disconnected hostmgmt routes on fresh installs and
# reruns without modifying unrelated sysctl entries or performing DRY_RUN writes.
sensor05 = fn(sensor, "step_05_kernel_tuning")
tuning = sensor05[sensor05.index('  local sysctl_params='):sensor05.index('  # 3) KSM disable')]
key = "net.ipv4.conf.all.ignore_routes_with_linkdown"
with tempfile.TemporaryDirectory(prefix="sensor-linkdown-") as d:
    cfg = Path(d) / "sysctl.conf"
    script = 'log(){ :; }\nrun_cmd(){ :; }\ntune(){\n' + tuning.replace("/etc/sysctl.conf", str(cfg)) + '\n}\n'
    for initial in (
        "# unrelated\nnet.ipv4.conf.all.arp_filter = 0\n",
        "# XDR Installer kernel tuning\nnet.ipv4.ip_forward = 1\nvm.min_free_kbytes = 1048576\n",
        "# XDR Installer kernel tuning\n" + key + " = 0\n",
        "# XDR Installer kernel tuning\n" + key + " = 1\n",
    ):
        cfg.write_text(initial)
        bash(script + "DRY_RUN=1; tune")
        assert cfg.read_text() == initial, "STEP05 DRY_RUN changed sysctl fixture"
        bash(script + "DRY_RUN=0; tune")
        applied = cfg.read_text()
        values = re.findall(r"(?m)^\s*" + re.escape(key) + r"\s*=\s*(\d+)\s*$", applied)
        assert values == ["1"], f"STEP05 linkdown setting missing or duplicated: {values}"
        for line in initial.splitlines():
            if not line.startswith(key):
                assert line in applied.splitlines(), f"unrelated setting changed: {line}"
        bash(script + "DRY_RUN=0; tune")
        assert cfg.read_text() == applied, "STEP05 rerun is not idempotent"
print("PASS Sensor STEP05 linkdown routing: fresh, existing, stale, DRY_RUN, idempotence")

bash(fn(dp, "dp_partition_path") + """
[[ $(dp_partition_path /dev/sda) == /dev/sda1 ]]
[[ $(dp_partition_path /dev/nvme0n1) == /dev/nvme0n1p1 ]]
[[ $(dp_partition_path /dev/mmcblk0) == /dev/mmcblk0p1 ]]
! dp_partition_path '/dev/bad;name'
""")
storage=fn(dp,"dp_storage_preflight")
assert "protected.intersection(selected)" in storage
assert "selected disk belongs to OS ancestry/VG" in storage
assert "vg_dl spans an unselected PV" in storage
assert "mounted data device" in storage
assert "unrelated VG" in storage
assert "unrelated VM uses reset storage" in storage
assert fn(dp,"step_07_lvm_storage").count("dp_storage_preflight ") == 2
print("PASS DP storage: NVMe naming, disk identity and LVM fail-closed")

assert "disk_first_partition_path()" in aio
assert 'elif ! sudo pvremove -y "${pv}"' in aio
assert "[DRY-RUN] VG expansion simulated" in aio
assert "numa_default_vm_vcpus" in aio
assert "numa_validate_guest_request" in aio
assert "existing AIO VM is present" in aio
assert aio.index("This operation is IRREVERSIBLE.") < aio.index("If an existing AIO VM is present")
print("PASS AIO: retains current NUMA policy, safe PV removal and VM cleanup ordering")

assert "-o vg_free" in sensor
assert 'confirm_destroy_vm "${SENSOR_VM}" "STEP 07 - Sensor Image/LV Preparation"' in sensor
sensor07=fn(sensor,'step_07_sensor_download')
assert sensor07.index('installer_download_validated') < sensor07.index('virsh undefine ${SENSOR_VM} --nvram')
assert 'Sensor VM identity changed after confirmation' in sensor07
assert 'another VM uses Sensor directory' in sensor07
assert "installer_download_validated()" in sensor
assert "installer_same_device()" in sensor
assert "validate_sensor_qcow2_candidate" in sensor
assert "Sensor VM disk" in sensor
assert "return 2" in sensor
assert "dpkg-query -W" in sensor
assert "Root filesystem is not on an identifiable LVM VG" in sensor
print("PASS Sensor: real VG free extents, image source, mount identity and cancel state")

with tempfile.TemporaryDirectory() as td:
    valid = Path(td) / "aella-modular-ds-6.5.0.qcow2"
    invalid = Path(td) / "aella-dataprocessor-6.5.0.qcow2"
    valid.write_bytes(b"QFI\xfb" + bytes(2 * 1024 * 1024))
    invalid.write_bytes(valid.read_bytes())
    mock = """
qemu-img() { printf 'image: mock\\nfile format: qcow2\\nvirtual size: 350 GiB\\n'; }
"""
    bash(mock + fn(sensor, "validate_qcow2_image") +
         fn(sensor, "validate_sensor_qcow2_candidate") +
         f"""
validate_sensor_qcow2_candidate '{valid}' 6.5.0
! validate_sensor_qcow2_candidate '{invalid}' 6.5.0
! validate_sensor_qcow2_candidate '{valid}' 6.4.9
""")
print("INSTALLER_CONSISTENCY_REGRESSION=PASS")

# Exercise the VG/PV scope check with wholly synthetic inventory output.
for filename, source in contents.items():
    bash('log() { :; }\n' + fn(source, 'installer_verify_pv_scope') + r'''
report=$'/dev/sdb1|vg_dl\n/dev/sdc1|vg_dl\n/dev/sde1|vg_other'
installer_verify_pv_scope '/dev/sdb1 /dev/sdc1' "$report" 'ubuntu-vg'
! installer_verify_pv_scope '/dev/sdb1' "$report" 'ubuntu-vg'
! installer_verify_pv_scope '/dev/sdb1 /dev/sdc1' '/dev/sdb1|ubuntu-vg' 'ubuntu-vg'
''')
    bash('''
LOG_FILE=$(mktemp)
trap 'rm -f "$LOG_FILE"' EXIT
DRY_RUN=1
STEP01_LINK_SCAN_REAL=1
log() { :; }
modified=0
sudo() { [[ "$*" == "ip link set fixture-nic up" ]] && printf 'called\n'; }
''' + fn(source,'run_cmd') + fn(source,'run_cmd_linkscan') + r'''
run_cmd_linkscan "sudo ip link set fixture-nic up"
grep -qx called "$LOG_FILE"
! run_cmd_linkscan 'touch /tmp/forbidden'
: > "$LOG_FILE"
STEP01_LINK_SCAN_REAL=0
run_cmd_linkscan "sudo ip link set fixture-nic up"
! grep -qx called "$LOG_FILE"
DRY_RUN=0
if run_cmd 'false'; then exit 77; fi
''')
    print('PASS',filename,'PV membership, DRY_RUN link scan, real command failure')

for name in ('step_10_dl_master_deploy_v621', 'step_11_da_master_deploy_v621',
             'step_10_dl_master_deploy', 'step_11_da_master_deploy'):
    source = fn(dp,name)
    assert source.index("dp_deploy_preflight ") < source.index("local -a cluster_vms")
    assert source.index("confirm_destroy_vm_batch ") < source.index("cleanup_dl_da_vm_and_images ")
    assert source.count("dp_deploy_preflight ") == 2
    assert source.index("cleanup_dl_da_vm_and_images ") < source.index('"${deploy_args[@]}"')
    assert 'eval "${CMD}"' not in source
for source,functions in ((aio,('step_09_aio_deploy','step_11_sensor_deploy')),
                         (sensor,('step_08_sensor_deploy',))):
    for name in functions:
        body=fn(source,name)
        assert body.index('installer_vm_budget_check') < body.index('if ! confirm_destroy_vm')

# The 3 STEP 07 implementations fail closed instead of silently guessing storage.
assert fn(dp,"step_07_lvm_storage").count("dp_storage_preflight ") == 2
assert aio.count('installer_verify_wipe_scope "${DATA_SSD_LIST}"') == 1
assert sensor.count('installer_verify_pv_scope()') == 1
assert aio.count('[DRY-RUN] VG expansion simulated') == 1
assert sensor.count('[DRY-RUN] VG expansion simulated') == 1
print('PASS deployment ordering and mixed-disk fail-closed safety gates')
print('INSTALLER_FULL_CONSISTENCY=PASS')

# Broadcom boot timing: simulate the sysfs state machine, never touch host PCI.
vf_helpers = '\n'.join(fn(dp, n) for n in (
    'dp_cluster_pf_path', 'dp_validate_pf_capacity', 'dp_cluster_vfs',
    'dp_cluster_prepare_vfs', 'dp_cluster_vf_postup'))
bash(vf_helpers + r'''
log() { :; }
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
pf="$t/bus/pci/devices/0000:5c:00.1"
mkdir -p "$pf" "$t/class/net/cltr0" "$t/bus/pci/devices/0000:5c:00.0"
ln -s "$pf" "$t/class/net/cltr0/device"
printf '8\n' > "$pf/sriov_totalvfs"
printf '0\n' > "$pf/sriov_numvfs"
printf '0x1002\n' > "$t/class/net/cltr0/flags"
CLTR0_NIC_PCI=0000:5c:00.1
CLTR0_NIC_EFFECTIVE=cltr0
CLUSTER_NIC_TYPE=SRIOV
DRY_RUN=0
# Mock only the asynchronous kernel enumeration, not the VF count writes.
dp_cluster_vfs() { [[ "$(cat "$pf/sriov_numvfs")" -ge 2 ]]; }
if dp_cluster_prepare_vfs "$t"; then exit 41; fi
[[ "$(cat "$pf/sriov_numvfs")" == 0 ]]
printf '0x1003\n' > "$t/class/net/cltr0/flags"
DRY_RUN=1
if dp_cluster_prepare_vfs "$t"; then exit 42; fi
[[ "$(cat "$pf/sriov_numvfs")" == 0 ]]
DRY_RUN=0
CLUSTER_NIC_TYPE=BRIDGE
if dp_cluster_prepare_vfs "$t"; then exit 43; fi
[[ "$(cat "$pf/sriov_numvfs")" == 0 ]]
CLUSTER_NIC_TYPE=SRIOV
dp_cluster_prepare_vfs "$t"
[[ "$(cat "$pf/sriov_numvfs")" == 2 ]]
dp_cluster_prepare_vfs "$t"
printf '4\n' > "$pf/sriov_numvfs"
dp_cluster_prepare_vfs "$t"
[[ "$(cat "$pf/sriov_numvfs")" == 4 ]]
printf '1\n' > "$pf/sriov_numvfs"
if dp_cluster_prepare_vfs "$t"; then exit 44; fi
[[ "$(cat "$pf/sriov_numvfs")" == 1 ]]
printf '0\n' > "$pf/sriov_numvfs"
ln -s "$pf" "$pf/virtfn1"
if dp_cluster_prepare_vfs "$t"; then exit 45; fi
[[ "$(cat "$pf/sriov_numvfs")" == 0 ]]
rm "$pf/virtfn1"
ln -sfn "$t/bus/pci/devices/0000:5c:00.0" "$t/class/net/cltr0/device"
if dp_cluster_prepare_vfs "$t"; then exit 46; fi
[[ "$(cat "$pf/sriov_numvfs")" == 0 ]]
''')
# Run the emitted boot command against a simulated sysfs; the ip stub models UP.
bash(vf_helpers + r'''
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
pf="$t/bus/pci/devices/0000:5c:00.1"
mkdir -p "$pf" "$t/class/net/cltr0" "$t/bin"
ln -s "$pf" "$t/class/net/cltr0/device"
echo 8 > "$pf/sriov_totalvfs"; echo 0 > "$pf/sriov_numvfs"
printf '#!/bin/sh\n[ "$*" = "link set dev cltr0 up" ]\n' > "$t/bin/ip"
chmod +x "$t/bin/ip"; export PATH="$t/bin:$PATH"
line=$(dp_cluster_vf_postup 0000:5c:00.1 2)
cmd=${line#*post-up }
cmd=${cmd//\/sys/$t}
bash -n <<< "$cmd"
bash -c "$cmd"
[[ "$(cat "$pf/sriov_numvfs")" == 2 ]]
echo 4 > "$pf/sriov_numvfs"; bash -c "$cmd"
[[ "$(cat "$pf/sriov_numvfs")" == 4 ]]
echo 1 > "$pf/sriov_numvfs"
if bash -c "$cmd"; then exit 47; fi
[[ "$(cat "$pf/sriov_numvfs")" == 1 ]]
if dp_cluster_vf_postup '0000:5c:00.1;bad' 2; then exit 48; fi
''')
for name in ('step_12_sriov_cpu_affinity_v621','step_12_sriov_cpu_affinity'):
    body=fn(dp,name)
    assert body.index('allow-empty') < body.index('STEP 12 Execution Confirmation')
    assert body.index('STEP 12 Execution Confirmation') < body.index('dp_cluster_prepare_vfs')
    assert body.index('dp_cluster_prepare_vfs') < body.index('dp_cluster_persist_vfs') < body.index('virsh shutdown')
    assert 'dp_cluster_vfs || true' not in body
assert 'dp_cluster_vf_postup' in fn(dp,'step_03_nic_ifupdown')
assert 'ATTR{device/sriov_numvfs}' not in fn(dp,'step_03_nic_ifupdown')
print('PASS SR-IOV PF UP sequencing, zero-only creation, existing VF preservation, bridge/DRY_RUN/identity guards and boot command')

# STEP03 must consume Configuration mode and STEP01 identities, never prompt
# for mode again. Drive its actual DRY_RUN function with isolated sysfs and
# UI/command stubs; no host configuration writes.
step03=fn(dp,'step_03_nic_ifupdown')
assert 'whiptail --' not in step03
assert 'CLUSTER_NIC_TYPE="$cluster_nic_type"' not in step03
assert 'dp_cluster_vf_postup' in step03
with tempfile.TemporaryDirectory(prefix='step03-config-mode-') as temp:
    t=Path(temp)
    for nic in ('nic-mgt','nic-cluster','nic-host'):
        (t/'sys/class/net'/nic).mkdir(parents=True)
    helpers='\n'.join(fn(dp,n) for n in ('step03_normalize_prefix_input','step03_cidr_to_netmask','step03_netmask_to_prefix','step03_read_ifupdown_field','dp_validate_management_ipv4','dp_cluster_vf_postup'))
    fixture=r"""
log() { printf '%s\n' "$*" >> "$t/log"; }
load_config() { :; }
save_config() { printf '%s|%s|%s|%s|%s\n' "$CLUSTER_NIC_TYPE" "$MGT_IP_ADDR" "$MGT_IP_PREFIX" "$MGT_GW" "$MGT_DNS" > "$t/config-saved"; }
save_config_var() { [[ "$1" != CLUSTER_NIC_TYPE ]]; }
step03_cleanup_previous_mgt_mode() { :; }
resolve_ifname_by_identity() { case "$1" in 0000:01:00.0) echo nic-mgt;; 0000:02:00.0) echo nic-cluster;; 0000:03:00.0) echo nic-host;; esac; }
check_unique_identities() { [[ "$1" == 0000:01:00.0 && "$3" == 0000:02:00.0 && "$5" == 0000:03:00.0 ]]; }
dp_cluster_pf_path() { echo "$t/pf"; }
dp_validate_pf_capacity() { printf 'capacity:%s\n' "$2" >> "$t/prompts"; [[ "$cap" == yes ]]; }
whiptail() { echo unexpected-mode-menu >&2; return 99; }
whiptail_msgbox() { printf 'message:%s\n' "$1" >> "$t/prompts"; }
whiptail_inputbox() {
 printf '%s\n' "$1" >> "$t/prompts"
 case "$1" in
  'STEP 03 - mgt IP setup') [[ "$cancel" != yes ]] || return 1; echo 10.20.7.98;;
  'STEP 03 - mgt Prefix') echo /24;;
  'STEP 03 - gateway') echo 10.20.7.1;;
  'STEP 03 - DNS') echo '8.8.8.8 8.8.4.4';;
  *) return 99;;
 esac
}
run_cmd() { [[ "$DRY_RUN" == 1 ]]; }
dpkg() { return 0; }
DRY_RUN=1
MGT_NIC=nic-mgt;CLTR0_NIC=nic-cluster;HOST_NIC=nic-host
MGT_NIC_PCI=0000:01:00.0;CLTR0_NIC_PCI=0000:02:00.0;HOST_NIC_PCI=0000:03:00.0
CLTR0_NUMVFS=2
MGT_REDUNDANCY_MODE=single
for mode in BRIDGE SRIOV INVALID; do
  CLUSTER_NIC_TYPE="$mode"; cap=yes; cancel=no
  : > "$t/prompts"; : > "$t/log"
  rc=0; step_03_nic_ifupdown || rc=$?
  [[ "$CLUSTER_NIC_TYPE" == "$mode" ]]
  if [[ "$mode" == INVALID ]]; then
    [[ "$rc" == 1 ]]; ! grep -q 'mgt IP setup' "$t/prompts"; continue
  fi
  [[ "$rc" == 0 ]]
  [[ "$(cat "$t/config-saved")" == "$mode|10.20.7.98|24|10.20.7.1|8.8.8.8 8.8.4.4" ]]
  [[ "$(grep '^STEP 03 - ' "$t/prompts" | paste -sd '|')" == 'STEP 03 - mgt IP setup|STEP 03 - mgt Prefix|STEP 03 - gateway|STEP 03 - DNS' ]]
  grep -q 'address 10.20.7.98' "$t/log"
  grep -q 'gateway 10.20.7.1' "$t/log"
  grep -q 'address 192.168.0.100' "$t/log"
  grep -q 'KERNELS=="0000:02:00.0", NAME:="cltr0"' "$t/log"
  if [[ "$mode" == SRIOV ]]; then
    grep -q 'capacity:2' "$t/prompts"
    grep -q 'post-up .*sriov_numvfs' "$t/log"
    ! grep -q 'bridge_ports cltr0' "$t/log"
  else
    ! grep -q 'capacity:' "$t/prompts"
    ! grep -q 'post-up .*sriov_numvfs' "$t/log"
    grep -q 'bridge_ports cltr0' "$t/log"
  fi
done
CLUSTER_NIC_TYPE=SRIOV;cap=no;cancel=no; : > "$t/prompts"; : > "$t/log"
rc=0; step_03_nic_ifupdown || rc=$?
[[ "$rc" == 1 && "$CLUSTER_NIC_TYPE" == SRIOV ]]
! grep -q 'mgt IP setup' "$t/prompts"
! grep -q 'Will write' "$t/log"
CLUSTER_NIC_TYPE=BRIDGE;cap=yes;cancel=yes; : > "$t/prompts"; : > "$t/log"
rc=0; step_03_nic_ifupdown || rc=$?
[[ "$rc" == 2 && "$CLUSTER_NIC_TYPE" == BRIDGE ]]
! grep -q 'Will write' "$t/log"
"""
    # All read-only sysfs and ifupdown reads are scoped to the fixture.
    body=step03.replace('/sys/class/net/',str(t)+'/sys/class/net/').replace('/etc/network/',str(t)+'/etc/network/')
    bash("t="+str(t)+"\n"+helpers+"\n"+body+"\n"+fixture)
print('PASS STEP03 saved Bridge/SR-IOV modes, STEP01 identities, IP prompt order, rendered config, invalid mode/PF refusal and cancel')


# Exercise the actual strict VF topology check, including shared IOMMU groups.
bash(vf_helpers + r'''
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
pf="$t/bus/pci/devices/0000:5c:00.1"
mkdir -p "$pf"
echo 8 > "$pf/sriov_totalvfs"
CLTR0_NIC_PCI=0000:5c:00.1
for i in 0 1; do
    vf="$t/bus/pci/devices/0000:5c:03.$i"
    group="$t/groups/$i"
    mkdir -p "$vf" "$group/devices"
    ln -s "$vf" "$pf/virtfn$i"
    ln -s "$pf" "$vf/physfn"
    ln -s "$group" "$vf/iommu_group"
    ln -s "$vf" "$group/devices/${vf##*/}"
done
[[ "$(dp_cluster_vfs "$t")" == $'0000:5c:03.0\n0000:5c:03.1' ]]
ln -s "$pf" "$t/groups/1/devices/${pf##*/}"
if dp_cluster_vfs "$t"; then exit 49; fi
''')
# Persistence fixture uses a temporary tree and substitutes the fixture owner
# only; the real installer checks root ownership and the exact legacy stanza.
persist = fn(dp, 'dp_cluster_persist_vfs').replace(
    '/etc/network/interfaces.d/', '$t/').replace(
    '== 0:0:1', '== "$(id -u):$(id -g):1"')
bash(vf_helpers + '\n' + persist + r'''
log() { :; }
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
fixture_pf="$t/pf/0000:5c:00.1"; mkdir -p "$fixture_pf"
dp_cluster_pf_path() { printf '%s\n' "$fixture_pf"; }
DRY_RUN=0; CLUSTER_NIC_TYPE=SRIOV
cfg="$t/00-cltr0.cfg"
printf 'auto cltr0\niface cltr0 inet manual\n' > "$cfg"
chmod 600 "$cfg"
dp_cluster_persist_vfs
grep -q 'post-up /bin/sh -ec' "$cfg"
[[ "$(stat -c %a "$cfg")" == 600 ]]
before=$(sha256sum "$cfg")
dp_cluster_persist_vfs
[[ "$(sha256sum "$cfg")" == "$before" ]]
echo '# local custom config' >> "$cfg"
before=$(sha256sum "$cfg")
if dp_cluster_persist_vfs; then exit 50; fi
[[ "$(sha256sum "$cfg")" == "$before" ]]
''')
print('PASS strict VF IOMMU isolation and scoped, idempotent persistence')

# Redeployment uses the original XML-backed disk after a VM rename and an
# absolute deploy-script path even when the working directory changes.
bash(fn(dp,'dp_resolve_deploy_script') + r'''
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
cd "$t"; printf '#!/bin/bash\necho ok\n' > deploy.sh
p=$(dp_resolve_deploy_script ./deploy.sh)
mkdir images; cd images
[[ "$(bash "$p")" == ok ]]
ln -s "$p" linked
if dp_resolve_deploy_script linked; then exit 51; fi
''')
import os
import xml.etree.ElementTree as ET
artifact_py=fn(dp,'dp_vm_artifact_manifest').split("<<'DP_ARTIFACT_PY'\n",1)[1].split('\nDP_ARTIFACT_PY',1)[0]
ns={}
exec(compile(artifact_py.rsplit('\ntry:\n    files, directory = manifest',1)[0],'<artifact-manifest>','exec'),ns)
with tempfile.TemporaryDirectory(prefix='dp-rename-artifacts-') as temp:
    base=Path(temp)/'images'; directory=base/'dl-master'; directory.mkdir(parents=True)
    disk=directory/'dl-master.raw'; disk.write_bytes(b'disk')
    companion=directory/'dl-master.xml'; companion.write_text('xml')
    def xml(path):
        x=ET.Element('domain'); ds=ET.SubElement(x,'devices'); d=ET.SubElement(ds,'disk',device='disk',type='file')
        ET.SubElement(d,'target',dev='vda'); ET.SubElement(d,'source',file=str(path))
        return x
    foreign=base/'foreign.raw'; foreign.write_bytes(b'other')
    roots={'dl-worker1':disk,'da-master':foreign}
    def vir(*args):
        if args[0]=='list': return '\n'.join(roots)
        if args[0]=='domstate': return 'shut off'
        return ET.tostring(xml(roots[args[1]]),encoding='unicode')
    ns['vir']=vir
    files, folder=ns['manifest']('dl-worker1',temp)
    assert set(files)=={disk,companion} and folder==directory
    def reject():
        try: ns['manifest']('dl-worker1',temp)
        except (ValueError,OSError): return
        raise AssertionError('unsafe artifact accepted')
    roots['da-master']=disk; reject(); roots['da-master']=foreign
    rogue=directory/'foreign.txt'; rogue.write_text('x'); reject(); rogue.unlink()
    rogue=base/'hardlink'; os.link(disk,rogue); reject(); rogue.unlink()
    companion.unlink(); companion.symlink_to(foreign); reject(); companion.unlink()
    companion.write_text('xml')
    assert disk.exists() and foreign.exists()
for name in ('step_10_dl_master_deploy_v621','step_11_da_master_deploy_v621','step_10_dl_master_deploy','step_11_da_master_deploy'):
    body=fn(dp,name)
    assert body.index('dp_resolve_deploy_script') < body.index('dp_deploy_preflight')
assert 'dp_vm_artifact_manifest' in fn(dp,'dp_deploy_preflight')
assert 'dp_vm_artifact_manifest' in fn(dp,'cleanup_dl_da_vm_and_images')
print('PASS P1 absolute deploy path and renamed XML-backed disk manifest, shared/foreign/linked artifact refusal')

# Exact legacy udev migration, including retry after a failed initramfs rebuild.
# Execute the production Python body with temporary rule paths and owner fixture.
from unittest.mock import patch
import sys
vf_code=fn(dp,'dp_cluster_clean_early_vf_rules').split("<<'DP_VF_RULES_PY' || rc=$?\n",1)[1].split('\nDP_VF_RULES_PY',1)[0]
with tempfile.TemporaryDirectory(prefix='dp-vf-migration-') as tmp:
    d=Path(tmp)
    paths=[d/'etc/udev/rules.d',d/'usr/lib/udev/rules.d']
    for p in paths:p.mkdir(parents=True)
    backup=d/'backup';backup.mkdir()
    marker=d/'pending'
    prefix='# XDR Installer persistent interface names (declarative)\n'
    row='ACTION=="add", SUBSYSTEM=="net", KERNELS=="0000:5c:00.1", NAME:="cltr0"'
    legacy=row+', ATTR{device/sriov_numvfs}="2"'
    other='ACTION=="add", SUBSYSTEM=="net", KERNELS=="0000:84:00.0", NAME:="mgt"\n'
    files=[p/'99-custom-ifnames.rules' for p in paths]
    code=vf_code.replace('"/etc/udev/rules.d","/usr/lib/udev/rules.d"',repr(str(paths[0]))+','+repr(str(paths[1]))).replace('m.st_uid!=0','m.st_uid!=os.getuid()').replace('str(p).startswith("/etc/")','"/etc/" in str(p)')
    def run(expected):
        try:
            with patch.object(sys,'argv',['fixture','0000:5c:00.1','2',str(backup),str(marker)]):
                exec(compile(code,'vf-migration','exec'),{})
        except SystemExit as exc: assert exc.code==expected
        else: assert expected==0
    for f in files:
        f.write_text(prefix+other+legacy+'\n'); f.chmod(0o644)
    files[1].write_text(prefix+other+legacy.replace('"2"','"4"')+'\n')
    run(1)
    assert legacy in files[0].read_text() and not marker.exists()
    files[1].write_text(prefix+other+legacy+'\n')
    run(0)
    assert marker.exists() and all(f.read_text()==prefix+other+row+'\n' for f in files)
    assert len(list(backup.iterdir()))==2
    run(0) # idempotent, retry marker remains
    assert marker.exists()
assert 'update-initramfs -u -k all' in fn(dp,'dp_cluster_clean_early_vf_rules')
assert 'udevadm trigger' not in fn(dp,'dp_cluster_clean_early_vf_rules')
assert '[[ "${CLUSTER_NIC_TYPE:-BRIDGE}" == SRIOV ]] || return 0' in fn(dp,'dp_cluster_clean_early_vf_rules')
print('PASS legacy VF rule migration, preflight both files, bridge skip and durable retry')

# Management routing table must exist before libvirt network autostart.
# Exercise the existing installer helper and its conflict refusal.
rt=fn(dp,'dp_ensure_rt_mgt')
bash(rt+r'''
log() { :; }
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
mkdir -p "$t/etc" "$t/usr" "$t/share"
ip() { case "$*" in *'route show table 100') echo 'Error: ipv4: FIB table does not exist.' >&2; return 2;; *'rule show') :;; *) return 99;; esac; }
dp_ensure_rt_mgt "$t/etc" "$t/usr" "$t/share"
[[ "$(cat "$t/etc/rt_tables.d/100-xdr-mgt.conf")" == '100 rt_mgt' ]]
dp_ensure_rt_mgt "$t/etc" "$t/usr" "$t/share"
echo '100 other' > "$t/usr/rt_tables"
if dp_ensure_rt_mgt "$t/etc" "$t/usr" "$t/share"; then exit 91; fi
''')
assert 'ip -4 route show table rt_mgt' in fn(dp,'dp_boot_recovery_validation')
assert 'installer_validation_item FAIL DP-RT-MGT' in fn(dp,'dp_boot_recovery_validation')
print('PASS persistent management routing table and boot validation')

# Actual production firewall planner and transaction, tested on temporary files.
# No iptables, virsh, systemctl or filesystem changes outside the fixture.
import sys,os
from unittest.mock import patch
fw=fn(dp,'dp_saved_firewall')
code=fw.split("<<'DP_SAVED_FW_PY'\n",1)[1].split("\nDP_SAVED_FW_PY",1)[0]
defs=code.rsplit("\ntry:sys.exit(main())",1)[0]
with tempfile.TemporaryDirectory(prefix='dp-saved-fw-') as tmp:
    p=Path(tmp)/'rules.v4'
    with patch.object(sys,'argv',['fixture','check',str(p)]):
        ns={}
        exec(compile(defs.replace('st.st_uid!=0','st.st_uid!=os.getuid()').replace('os.geteuid()!=0','False'),'fw','exec'),ns)
    # Preserve policies, user ACLs, ordering, unrelated tables and comments.
    admin="-A INPUT -s 10.20.7.0/24 -p tcp -m tcp --dport 22 -j ACCEPT\n"
    custom="-A PREROUTING -i mgt -p tcp -m tcp --dport 12345 -j DNAT --to-destination 192.168.122.2:12345\n"
    base="*filter\n:INPUT DROP [0:0]\n:FORWARD DROP [0:0]\n:OUTPUT ACCEPT [0:0]\n"+admin+"COMMIT\n*nat\n:PREROUTING ACCEPT [0:0]\n:POSTROUTING ACCEPT [0:0]\n"+custom+"COMMIT\n*mangle\n:POSTROUTING ACCEPT [0:0]\nCOMMIT\n"
    original=base
    for table in ('filter','nat','mangle'):
        lines=[]
        for chain,parent in ns['chains'][table].items():
            lines.append(f':{chain} - [0:0]\n')
            # duplicate jumps, as observed on all four deployed hosts
            lines.extend([f'-A {parent} -j {chain}\n']*2)
        for rule in sorted(ns['known'][table]|ns['xdr'].get(table,set())):
            lines.extend([rule+'\n']*2)
        a=original.index('COMMIT\n',original.index('*'+table+'\n'))
        original=original[:a]+''.join(lines)+original[a:]
    assert ns['plan'](original)==(base,sum(1 for line in original.splitlines() if line not in base.splitlines()))
    assert ns['plan'](base)==(base,0)
    # Independent fixture: standard libvirt DHCP checksum rule, not generated
    # from the production allowlist. Other interfaces remain unsupported.
    dhcp='*mangle\n:POSTROUTING ACCEPT [0:0]\n:LIBVIRT_PRT - [0:0]\n-A POSTROUTING -j LIBVIRT_PRT\n-A LIBVIRT_PRT -o virbr0 -p udp -m udp --dport 68 -j CHECKSUM --checksum-fill\nCOMMIT\n'
    assert ns['plan'](dhcp)==('*mangle\n:POSTROUTING ACCEPT [0:0]\nCOMMIT\n',3)
    try:ns['plan'](dhcp.replace('-o virbr0','-o otherbr'))
    except ValueError:pass
    else:raise AssertionError('foreign DHCP checksum rule accepted')

    for bad in ('-A LIBVIRT_PRT -j DROP','-A PREROUTING -s 10.0.0.0/8 -j LIBVIRT_PRT'):
        candidate=original.replace('*nat\n','*nat\n'+bad+'\n',1)
        try:ns['plan'](candidate)
        except ValueError:pass
        else:raise AssertionError("custom libvirt rule accepted")
    p.write_text(original);p.chmod(0o600)
    assert ns['main']()==3 and p.read_text()==original
    ns['topology']=lambda:None
    ns['mode']='preview'
    assert ns['main']()==0 and p.read_text()==original
    ns['mode']='apply'
    old_run=ns['subprocess'].run
    def test_restore(args,**kw):
        assert args==['iptables-restore','--test'] and kw['input']==base
        return subprocess.CompletedProcess(args,0)
    with patch.object(ns['subprocess'],'run',side_effect=subprocess.CalledProcessError(1,['iptables-restore'])):
        try:ns['main']()
        except subprocess.CalledProcessError:pass
        else:raise AssertionError('failed restore test accepted')
    assert p.read_text()==original
    with patch.object(ns['subprocess'],'run',side_effect=test_restore):
        assert ns['main']()==0
        assert ns['main']()==0
    assert p.read_text()==base
    backups=list(p.parent.glob('rules.v4.xdr-backup.*'))
    assert len(backups)==1 and backups[0].read_text()==original
assert 'dp_saved_firewall apply || return 1' in dp.split('step_08_libvirt_hooks() {',1)[1].split('step_09_dp_download() {',1)[0]
assert 'dp_saved_firewall apply || return 1' in dp.split('step_13_install_dp_cli() {',1)[1].split('# --- STEP 14:',1)[0]
assert 'dp_firewall_boot_validation' in fn(dp,'dp_boot_recovery_validation')
print('PASS exact managed runtime firewall migration, custom rule preservation, preview, restore-test refusal, atomic backup and idempotence')

# Owner contract: no automatic OS VG expansion. Existing target LV capacity
# is reclaimed only for the explicitly requested reset.
body=fn(dp,'step_07_lvm_storage')
assert 'dp_os_vg_expand' not in dp
assert 'automatic expansion is not performed' in fn(dp,'dp_storage_preflight')
assert '1090*1024**3' in fn(dp,'dp_storage_preflight')
assert body.index('dp_storage_preflight ') < body.index('cleanup_dl_da_vm_and_images ')
assert body.index('free_bytes >= 1090*1024**3') < body.index('lvcreate --yes --wipesignatures y -L 545G')
assert 'RESET DL DA DATA' not in body
print('PASS STEP07 capacity preflight, no automatic OS VG expansion and final size check')

# A stored override is not a recommendation to silently rewrite it.
bash(fn(dp,'dp_apply_resource_defaults')+next(line for line in dp.splitlines() if line.startswith('dp_plan_value() {'))+'\n'+r'''
dp_resource_recommendations(){ printf '%s\n' DL_VCPUS=42 DA_VCPUS=46 TOTAL_MEMORY_GB=503 INSTALLED_MEMORY_GB=512 DA_MEMORY_GB=220; }
dp_memory_plan(){ printf '%s\n' DL_MEMORY_GB=220; }
DL_VCPUS=50 DA_VCPUS=49 DL_MEMORY_GB=166 DA_MEMORY_GB=178
dp_apply_resource_defaults
[[ "$DL_VCPUS/$DA_VCPUS/$DL_MEMORY_GB/$DA_MEMORY_GB" == 50/49/166/178 ]]
unset DL_VCPUS DA_VCPUS DL_MEMORY_GB DA_MEMORY_GB
dp_apply_resource_defaults
[[ "$DL_VCPUS/$DA_VCPUS/$DL_MEMORY_GB/$DA_MEMORY_GB" == 42/46/220/220 ]]
''')
print('PASS saved resource overrides preserved, new defaults unchanged')

# Both NIC families use the selected mode; no new mode selection or forced
# VF creation on Bridge. Run STEP06's real driver section with a fake PF.
driver_section=fn(dp,'step_06_ntpsec').split('  # 0) Summarize current time / NTP state',1)[0]+'\n  return 0\n}\n'
with tempfile.TemporaryDirectory(prefix='nic-mode-') as tmp:
    t=Path(tmp)
    (t/'pf').mkdir()
    for name in ('i40e','ice','bnxt_en'):
        (t/name).mkdir()
    driver_section=driver_section.replace('/tmp/xdr_step06_info.txt',str(t/'info'))
    bash('t='+str(t)+'\n'+driver_section+r'''
load_config(){ :; }
log(){ printf '%s\n' "$*" >> "$t/log"; }
dp_cluster_pf_path(){ echo "$t/pf"; }
dp_validate_pf_capacity(){ echo vf-check >> "$t/log"; }
modprobe(){ [[ "$*" == '-n vfio-pci' ]]; }
modinfo(){ return 0; }
lsmod(){ :; }
run_cmd(){ echo "$*" >> "$t/log"; [[ "$*" == *modprobe* ]]; }
DRY_RUN=1
for driver in i40e ice bnxt_en; do
  ln -sfn "$t/$driver" "$t/pf/driver"
  for mode in BRIDGE SRIOV; do
    : > "$t/log"
    CLUSTER_NIC_TYPE="$mode"
    step_06_ntpsec
    [[ "$CLUSTER_NIC_TYPE" == "$mode" ]]
    if [[ "$mode" == BRIDGE ]]; then
      ! grep -q vf-check "$t/log"
      ! grep -q 'Would build and install' "$t/log"
    else
      grep -q vf-check "$t/log"
      if [[ "$driver" == bnxt_en ]]; then
        ! grep -q 'Would build and install' "$t/log"
      else
        grep -q 'Would build and install' "$t/log"
      fi
    fi
  done
done
''')
print('PASS Intel i40e/ice and Broadcom bnxt_en, both Bridge/SRIOV STEP06 paths')

# Simulation must mark success, without executing a reboot. Skips must be
# distinct from cancellation.
run=fn(dp,'run_step')
assert 'STEP SIMULATED' not in run
assert 'RUN_STEP_STATUS="SKIPPED"' in run
assert 'RUN_STEP_STATUS="DONE"' in run
assert 'save_state "${step_id}"' in run
assert 'reboot' in run and 'Auto reboot is not executed' in run
for name in ('AIO-Sensor-Installer.sh','Sensor-Installer.sh'):
    menu=fn(contents[name],'main_menu')
    for label in ('Auto execute all steps (continue from next step based on current state)','Select and run specific step only','Configuration (DRY_RUN, etc.)','Full configuration validation','Script usage guide','View log'):
        assert label in menu
print('PASS restored menu labels, DRY_RUN completion and skip/resume contracts')

# Independent behavior tests for the remaining original-flow restorations.
# A stopped/defined guest is not a reason to reject default-network repair.
bash(fn(dp,'dp_default_net_replace_safe')+r'''
log(){ :; }
virsh(){
 case "$1:$2" in
  list:--name) printf '%s\n' "$active";;
  dumpxml:guest) printf '%s\n' "$fixture_xml";;
  *) return 99;;
 esac
}
active=''
dp_default_net_replace_safe
active=guest
fixture_xml='<domain><devices><interface type="bridge"><source bridge="other"/></interface></devices></domain>'
dp_default_net_replace_safe
fixture_xml='<domain><devices><interface type="network"><source network="default"/></interface></devices></domain>'
! dp_default_net_replace_safe
fixture_xml='<domain><devices><interface type="bridge"><source bridge="virbr0"/></interface></devices></domain>'
! dp_default_net_replace_safe
fixture_xml='<broken'
! dp_default_net_replace_safe
''')
print('PASS STEP04 actual active network conflict only')
# Old versions retain optional checksum; modern versions fail on missing
# checksum or mismatch. Invalid image structure never becomes acceptable.
bash(fn(dp,'dp_image_format_ok')+fn(dp,'dp_verify_image')+r'''
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
printf fixture > "$t/image"
log(){ :; }
qemu-img(){ printf '{"format":"%s"}\n' "$fixture_format"; }
whiptail_yesno(){ [[ "$answer" == yes ]]; }
fixture_format=qcow2;answer=no
! dp_verify_image "$t/image"
dp_verify_image "$t/image" legacy
dp_verify_image "$t/image" legacy-confirm
printf '%040d\n' 0 > "$t/image.sha1"
! dp_verify_image "$t/image" strict
! dp_verify_image "$t/image" legacy
! dp_verify_image "$t/image" legacy-confirm
answer=yes
dp_verify_image "$t/image" legacy-confirm
! dp_verify_image "$t/image" strict
sha1sum "$t/image" > "$t/image.sha1"
dp_verify_image "$t/image" strict
fixture_format=raw
! dp_verify_image "$t/image" legacy-confirm
''')
print('PASS original legacy checksum choice, strict modern checksum and image format')
# Verify that the original whole-host allocation policy is not silently
# changed by a shared helper; use a non-divisible capacity to test rounding.
bash(fn(aio,'installer_host_budget')+r'''
getconf(){ echo 96; }
awk(){ echo 251; }
[[ "$(installer_host_budget)" == "96 251 4 30" ]]
''')
print('PASS original AIO/Sensor host reserve calculation')

# Verify exact production storage/PCI preflights against synthetic inventory,
# including an unrelated domain with independent or conflicting resources.
import json
from unittest.mock import patch
import sys
storage_py=fn(dp,'dp_storage_preflight').split("<<'PY'\n",1)[1].split('\nPY\n',1)[0]
def test_storage(source_path, free=1200):
    osnode={'kname':'sda','path':'/dev/sda','type':'disk','size':2000*1024**3,'ro':False,'rm':False,'mountpoints':[None]}
    data_nodes=[{'kname':n,'path':'/dev/'+n,'type':'disk','size':2000*1024**3,'ro':False,'rm':False,'mountpoints':[None]} for n in ('sdb','sdc')]
    def fake(args,**kw):
        if args[:2]==('lsblk','-s'): return 'sda disk\n'
        if args[0]=='lsblk': return json.dumps({'blockdevices':[osnode,*data_nodes]})
        if args[0]=='pvs': return json.dumps({'report':[{'pv':[{'pv_name':'/dev/sda1','vg_name':'ubuntu-vg'}]}]})
        if args[0]=='lvs': return json.dumps({'report':[{'lv':[]}]})
        if args[0]=='vgs': return json.dumps({'report':[{'vg':[{'vg_name':'ubuntu-vg','vg_free':str(free*1024**3)}]}]})
        if args[:2]==('virsh','list'): return 'unrelated\n'
        if args[:2]==('virsh','dumpxml'): return '<domain><devices><disk><source file="'+source_path+'"/></disk></devices></domain>'
        raise AssertionError(args)
    with patch.object(sys,'argv',['fixture','/dev/ubuntu-vg/root','ubuntu-vg','sdb','sdc']),patch.object(subprocess,'check_output',side_effect=fake):
        try:
            exec(compile(storage_py,'storage-fixture','exec'),{})
        except SystemExit as e:
            return e.code
        return 0
assert test_storage('/var/lib/libvirt/images/unrelated.qcow2')==0
assert test_storage('/stellar/dl/images/unrelated.qcow2')==1
assert test_storage('/dev/sdb')==1
assert test_storage('/var/lib/libvirt/images/unrelated.qcow2',free=1000)==1
print('PASS STEP07 independent domain allowed, actual storage conflict/capacity rejected')

pci_py=fn(dp,'dp_step12_preflight').split("<<'PREFLIGHT'\n",1)[1].split('\nPREFLIGHT\n',1)[0]
with tempfile.TemporaryDirectory(prefix='step12-pci-') as d:
    pf=Path(d)/'0000:5c:00.1';pf.mkdir()
    vf=Path(d)/'0000:5c:03.0';vf.mkdir()
    (pf/'virtfn0').symlink_to(vf)
    def test_pci(guest_xml):
        def fake(args,**kw):
            if args[:2]==['virsh','list']: return 'dl-master\nda-master\nother\n'
            if args[:2]==['virsh','dumpxml']:
                return guest_xml if args[2]=='other' else '<domain><devices/></domain>'
            raise AssertionError(args)
        with patch.object(sys,'argv',['fixture','dl-master','da-master','BRIDGE',str(pf),'']),patch.object(subprocess,'check_output',side_effect=fake):
            try:
                exec(compile(pci_py,'pci-fixture','exec'),{})
            except SystemExit as e:
                return e.code
            return 0
    assert test_pci('<domain><devices/></domain>')==0
    assert test_pci('<domain><devices><hostdev type="pci"><source><address domain="0x0000" bus="0x5c" slot="0x03" function="0x0"/></source></hostdev></devices></domain>')==1
    assert test_pci('<domain><devices><disk><source dev="/dev/mapper/vg_dl-lv_dl"/></disk></devices></domain>')==1
print('PASS STEP12 independent domain allowed, actual VF and data conflict rejected')

bash(next(l for l in dp.splitlines() if l.startswith('dp_plan_value() {'))+'\n'+fn(dp,'dp_validate_deploy_peer')+r'''
log(){ :; }
dp_validate_resource_pair(){ [[ "$*" == "42 46 220 84" || "$*" == "42 44 220 200" ]]; }
dp_peer_resources(){ printf '%s\n' "$fixture_peer"; }
dp_installed_memory_gib(){ echo 512; }
dp_da_minimum_gib(){ echo 84; }
dp_vm_resources(){ printf 'PEER_CPU=1\nPEER_RAM_GIB=4\n'; }
dp_memory_total_gib(){ echo 503; }
getconf(){ echo 96; }
virsh(){ printf '%s\n' "$fixture_active"; }
DL_VCPUS=42 DA_VCPUS=46 DL_MEMORY_GB=220 DA_MEMORY_GB=230 DRY_RUN=0
fixture_peer=PEER_NAME=; fixture_active=''
DP_DEPLOY_PEER_SNAPSHOT="$fixture_peer"
dp_validate_deploy_peer DL
[[ "$DA_MEMORY_GB" == 230 ]]
fixture_peer=$'PEER_NAME=da-master\nPEER_CPU=44\nPEER_RAM_GIB=200'
! dp_validate_deploy_peer DL
DP_DEPLOY_PEER_SNAPSHOT="$fixture_peer"
fixture_active='other'
dp_validate_deploy_peer DL
[[ "$DA_VCPUS/$DA_MEMORY_GB" == 46/230 ]]
getconf(){ echo 90; }
! dp_validate_deploy_peer DL
''')
print('PASS peer snapshot and actual remaining capacity without rewriting saved settings')

sensor_cleanup=fn(sensor,'step_07_sensor_download').split("<<'SENSOR_CLEANUP_CHECK'\n",1)[1].split('\nSENSOR_CLEANUP_CHECK\n',1)[0]
with tempfile.TemporaryDirectory(prefix='sensor-cleanup-') as d:
    root=Path(d)/'mds';root.mkdir()
    disk=root/'mds.raw';disk.write_text('fixture')
    seed=Path(d)/'seed.iso';seed.write_text('fixture')
    def check_sensor_cleanup(root_disk,other_disk=None):
        def fake(args,**kw):
            if args[:2]==['virsh','list']: return 'mds\nother\n'
            if args[:2]==['virsh','domstate']: return 'shut off\n'
            if args[:2]==['virsh','dumpxml']:
                if args[2]=='other':
                    return '<domain><devices>'+('' if not other_disk else '<disk><source file="'+str(other_disk)+'"/></disk>')+'</devices></domain>'
                return '<domain><devices><disk type="file" device="disk"><source file="'+str(root_disk)+'"/></disk><disk type="file" device="cdrom"><source file="'+str(seed)+'"/></disk></devices></domain>'
            raise AssertionError(args)
        with patch.object(sys,'argv',['fixture','mds',str(root)]),patch.object(subprocess,'check_output',side_effect=fake):
            try:exec(compile(sensor_cleanup,'sensor-cleanup-fixture','exec'),{})
            except SystemExit as e:return e.code
            return 0
    assert check_sensor_cleanup(disk)==0
    assert check_sensor_cleanup(seed)==1
    assert check_sensor_cleanup(disk,disk)==1
    assert disk.exists() and seed.exists()
print('PASS STEP07 Sensor original cleanup confirmation, scoped storage guard and no foreign-media deletion')
