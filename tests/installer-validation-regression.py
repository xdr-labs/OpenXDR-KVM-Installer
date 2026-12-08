#!/usr/bin/env python3
"""Read-only mocked regression checks for the common Full Validation menu."""
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ("DP-Installer.sh", "AIO-Sensor-Installer.sh", "Sensor-Installer.sh")

def run(source: str) -> str:
    result = subprocess.run(
        ["bash", "-c", "set -euo pipefail\n" + source],
        cwd=ROOT, capture_output=True, text=True, timeout=25
    )
    if result.returncode:
        raise AssertionError(
            f"Bash mock failed (rc={result.returncode}):\n"
            f"STDOUT:\n{result.stdout[-3000:]}\nSTDERR:\n{result.stderr[-3000:]}"
        )
    return result.stdout

lib = (ROOT / "lib/installer-validation.sh").read_text()
assert "set +e" not in lib and "set -e" not in lib
assert re.search(r"(?i)cat[^\n]*\$\{?CONFIG_FILE", lib) is None
for name in SCRIPTS:
    script = (ROOT / name).read_text()
    subprocess.run(["bash", "-n", str(ROOT/name)], check=True)
    assert script.count('"4" "Full configuration validation"') == 1
    assert script.count("menu_full_validation() {") == 1
    assert script.count("build_validation_summary() {") == 1
    assert script.count("# BEGIN GENERATED INSTALLER VALIDATION") == 1
print("PASS validation menu identical and engine embedded exactly once")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
dpkg-query() { return 1; }
if installer_validation_installed linux-generic-hwe-24.04; then exit 11; fi
dpkg-query() { printf 'install ok installed'; }
installer_validation_installed linux-generic-hwe-24.04
dpkg-query() { printf 'deinstall ok config-files'; }
if installer_validation_installed linux-generic-hwe-24.04; then exit 12; fi
''')
print("PASS HWE absent, installed, and removed states")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '#!/usr/bin/env bash\ntrue\n' > "$work/deploy.sh"
printf 'qcow2 test fixture' > "$work/test.qcow2"
installer_validation_executable_script "$work/deploy.sh"
qemu-img() {
    case "${QEMU_FORMAT:-}" in
      qcow2) printf '{"format":"qcow2","virtual-size":10485760}\n';;
      raw) printf '{"format":"raw","virtual-size":10485760}\n';;
      empty) printf '{"format":"qcow2","virtual-size":0}\n';;
      *) return 1 ;;
    esac
}
QEMU_FORMAT=qcow2
installer_validation_qcow2 "$work/test.qcow2"
QEMU_FORMAT=raw
if installer_validation_qcow2 "$work/test.qcow2"; then exit 1; fi
QEMU_FORMAT=empty
if installer_validation_qcow2 "$work/test.qcow2"; then exit 1; fi
printf '<html>Unauthorized</html>\n' > "$work/deploy.sh"
if installer_validation_executable_script "$work/deploy.sh"; then exit 1; fi
''')
print("PASS artifact rejects malformed shell, wrong QCOW2 format and zero virtual size")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
lvs() { return 0; }
findmnt() {
  if [[ "$1" == "--mountpoint" ]]; then return 0; fi
  if [[ "$*" == *SOURCE* ]]; then printf '/dev/vg/wrong\n'; else printf 'ext4\n'; fi
}
readlink() { printf '%s\n' "${@: -1}"; }
lsblk() {
  case "${@: -1}" in
    /dev/vg/expected) printf '253:1\n';;
    /dev/vg/wrong) printf '253:2\n';;
    *) return 1 ;;
  esac
}
installer_validation_fs_entry() { return 0; }
report=$(installer_validation_mount /stellar/test vg/expected TEST)
printf '%s\n' "$report" | grep -qF '[FAIL] TEST-SOURCE'
printf '%s\n' "$report" | grep -qF '[OK] TEST-FS'
''')
print("PASS storage rejects wrong mount source even when mounted and ext4")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
virsh() {
  case "$1" in
    dominfo) printf 'Name: mds\nCPU(s): 8\nMax memory: 16777216 KiB\n';;
    domstate) printf 'running\n';;
    domblklist) return 0;;
    *) return 1;;
  esac
}
good=$(installer_validation_vm mds 8 16 SENSOR)
printf '%s\n' "$good" | grep -qF '[OK] VM-SENSOR-CPU'
printf '%s\n' "$good" | grep -qF '[OK] VM-SENSOR-RAM'
bad=$(installer_validation_vm mds 9 20 SENSOR)
printf '%s\n' "$bad" | grep -qF '[FAIL] VM-SENSOR-CPU'
printf '%s\n' "$bad" | grep -qF '[FAIL] VM-SENSOR-RAM'
''')
print("PASS VM vCPU/RAM correct and mismatched configurations")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '[OK] GOOD\n[WARN] PARTIAL\n       Action: Review warning.\n[FAIL] BAD\n       Action: Repair problem.\n[INFO] NOTE\n' > "$work/report"
summary=$(build_validation_summary "$work/report")
printf '%s\n' "$summary" | grep -qF 'Overall status: [FAIL]'
printf '%s\n' "$summary" | grep -qF 'OK=1  WARN=1  FAIL=1  INFO=1'
printf '%s\n' "$summary" | grep -qF 'Repair problem.'
''')
print("PASS status counters and blocking severity precedence")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
INSTALLER_PROFILE=dp
screen_count=0
mktemp() { command mktemp "$work/validator.XXXXXXXX"; }
installer_validation_report() { printf '[OK] ONE valid\n[WARN] TWO review\n'; }
show_textbox() {
  [[ "$1" == 'Full Configuration Validation Summary' ]] || exit 19
  [[ -s "$2" ]] || exit 20
  screen_count=$((screen_count + 1))
}
whiptail_yesno() { return 1; }
whiptail_msgbox() { [[ "$1" == "Validation Completed" ]]; }
before="$-"
menu_full_validation
[[ "$-" == "$before" ]]
[[ "$screen_count" == 1 ]]
[[ $(find "$work" -type f | wc -l) == 0 ]]
''')
print("PASS menu return, shell options unchanged and temporary files cleaned")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFIG_FILE="$work/config"; STATE_FILE="$work/state"
STEP_IDS=(01_hw_detect 10_install_dp_cli); NUM_STEPS=2
printf '%s\n' 'ACPS_PASSWORD="SENSITIVE_AUDIT_SENTINEL"' > "$CONFIG_FILE"
printf 'LAST_COMPLETED_STEP="10_install_dp_cli"\n' > "$STATE_FILE"
ACPS_PASSWORD=SENSITIVE_AUDIT_SENTINEL
DRY_RUN=1
dpkg-query() { return 1; }
virsh() { return 1; }
ip() { return 1; }
systemctl() { return 1; }
findmnt() { return 1; }
lvs() { return 1; }
sysctl() { return 1; }
swapon() { return 0; }
run_cmd() { echo 'MUTATION VIOLATION' >&2; exit 42; }
for profile in dp aio-sensor sensor; do
  installer_validation_report "$profile" > "$work/$profile.report"
  grep -qF '[FAIL] KERNEL' "$work/$profile.report"
  if grep -qF '[OK] KERNEL' "$work/$profile.report"; then exit 43; fi
  if grep -qF 'SENSITIVE_AUDIT_SENTINEL' "$work/$profile.report"; then exit 44; fi
  if grep -qF 'MUTATION VIOLATION' "$work/$profile.report"; then exit 45; fi
  grep -qF "[INFO] Installer profile: $profile" "$work/$profile.report"
done
''')
print("PASS all three profiles report missing HWE, protect secrets and avoid mutations")
print("INSTALLER_VALIDATION_REGRESSION=PASS")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
installer_validation_same_block() {
  [[ "$1" == /dev/vg/expected && "$2" == /dev/vg/expected ]]
}
printf '/dev/vg/expected /stellar/test ext4 defaults 0 2\n' > "$work/fstab"
installer_validation_fs_entry /stellar/test ext4 /dev/vg/expected "$work/fstab"
printf '/dev/vg/wrong /stellar/test ext4 defaults 0 2\n' > "$work/fstab"
if installer_validation_fs_entry /stellar/test ext4 /dev/vg/expected "$work/fstab"; then exit 1; fi
printf '/dev/vg/expected /stellar/test xfs defaults 0 2\n' > "$work/fstab"
if installer_validation_fs_entry /stellar/test ext4 /dev/vg/expected "$work/fstab"; then exit 1; fi
printf '/dev/vg/expected /stellar/test ext4 defaults 0 2\n/dev/vg/expected /stellar/test ext4 defaults 0 2\n' > "$work/fstab"
if installer_validation_fs_entry /stellar/test ext4 /dev/vg/expected "$work/fstab"; then exit 1; fi
''')
print("PASS fstab source device, filesystem type, and duplicate-entry enforcement")

run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
virsh() {
  case "$1" in
    dominfo) return 0;;
    dumpxml)
      if [[ "${XML_VARIANT:-valid}" == valid ]]; then
        printf '<domain><devices><interface type="network"/><vcpupin vcpu="0" cpuset="0"/><hostdev mode="subsystem" type="pci"/></devices></domain>\n'
      else
        printf '<domain><devices><interface type="network"/></devices></domain>\n'
      fi ;;
    *) return 1;;
  esac
}
XML_VARIANT=valid
pass=$(installer_validation_vm_xml mds SENSOR pci 0000:01:00.0)
printf '%s\n' "$pass" | grep -qF '[OK] VM-SENSOR-NET'
printf '%s\n' "$pass" | grep -qF '[OK] VM-SENSOR-PIN'
printf '%s\n' "$pass" | grep -qF '[OK] VM-SENSOR-SPAN'
XML_VARIANT=missing
fail=$(installer_validation_vm_xml mds SENSOR pci 0000:01:00.0)
printf '%s\n' "$fail" | grep -qF '[FAIL] VM-SENSOR-SPAN'
printf '%s\n' "$fail" | grep -qF '[WARN] VM-SENSOR-PIN'
''')
print("PASS PCI hostdev and vCPU-pinning checks distinguish missing configuration")
print("INSTALLER_VALIDATION_EXTENDED_REGRESSION=PASS")

# A streaming producer must be allowed to finish after the first match.
run(r'''
source lib/installer-common.sh
source lib/installer-validation.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFIG_FILE="$work/config"; STATE_FILE="$work/state"
STEP_IDS=(01_hw_detect); NUM_STEPS=1
touch "$CONFIG_FILE"
printf 'LAST_COMPLETED_STEP="01_hw_detect"\n' > "$STATE_FILE"
dpkg-query() { return 1; }
systemctl() { return 1; }
ip() { return 1; }
findmnt() { return 1; }
lvs() { return 1; }
sysctl() { return 1; }
swapon() { return 0; }
virsh() {
  if [[ "$1" == net-info ]]; then
    printf 'Active: yes\n'
    # Enough later output to reproduce early-reader SIGPIPE reliably.
    head -c 1048576 /dev/zero | tr "\000" x
    printf "\n"
  else return 1; fi
}
installer_validation_report dp > "$work/report"
grep -F "[OK] NAT " "$work/report" >/dev/null
if grep -F "[FAIL] NAT " "$work/report" >/dev/null; then exit 1; fi
''')
print("PASS streaming NAT producer under pipefail")
