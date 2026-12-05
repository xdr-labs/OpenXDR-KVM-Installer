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
assert "unrelated VM exists" in storage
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
assert "STEP 07] Existing Sensor VM preserved" in sensor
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
mark_modified() { modified=1; }
''' + fn(source,'run_cmd') + fn(source,'run_cmd_linkscan') + r'''
run_cmd_linkscan mark_modified
[[ "$modified" == 0 ]]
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
