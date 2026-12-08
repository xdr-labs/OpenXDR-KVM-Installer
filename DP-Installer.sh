#!/usr/bin/env bash
#
# XDR Install Framework (SSH + Whiptail-based TUI)
# Interactive host and VM deployment. DRY_RUN controls host-changing commands.

set -euo pipefail

# Serialize interactive installer sessions without leaking lock FDs into
# long-lived QEMU hooks or background jobs.
if [[ "$BASH_SOURCE" == "$0" ]]; then
  if (( EUID != 0 )); then
    echo "ERROR: Run the DP Installer as root." >&2
    exit 1
  fi
  command -v flock >/dev/null || { echo "ERROR: flock is required." >&2; exit 1; }
  _xdr_lock_dir=/run/xdr-installer
  if [[ ! -e "$_xdr_lock_dir" ]]; then
    (umask 077; mkdir "$_xdr_lock_dir") || [[ -d "$_xdr_lock_dir" ]] || exit 1
  fi
  [[ ! -L "$_xdr_lock_dir" && -d "$_xdr_lock_dir" &&
     "$(stat -c '%u:%a' "$_xdr_lock_dir")" == 0:700 ]] || {
    echo "ERROR: Unsafe installer runtime lock directory." >&2; exit 1;
  }
  _xdr_lock="$_xdr_lock_dir/installer.lock"
  if [[ -e "$_xdr_lock" || -L "$_xdr_lock" ]]; then
    [[ ! -L "$_xdr_lock" && -f "$_xdr_lock" &&
       "$(stat -c '%u:%h' "$_xdr_lock")" == 0:1 ]] || {
      echo "ERROR: Unsafe installer lock file." >&2; exit 1;
    }
  fi
  _xdr_umask=$(umask)
  umask 077
  exec flock -n -E 75 --close "$_xdr_lock" bash -c     'umask "$1"; source "$2"' xdr-installer "$_xdr_umask" "$(realpath -- "$0")"
fi

#######################################
# Basic settings
#######################################

BASE_DIR="/root/xdr-installer"
STATE_DIR="${BASE_DIR}/state"
STEPS_DIR="${BASE_DIR}/steps"

STATE_FILE="${STATE_DIR}/xdr_install.state"
LOG_FILE="${STATE_DIR}/xdr_install.log"
CONFIG_FILE="${STATE_DIR}/xdr_install.conf" 

# Values are loaded from CONFIG instead of being hardcoded
DRY_RUN=1   # Default (overridden in load_config)

# Host auto reboot settings
ENABLE_AUTO_REBOOT=1                 # 1: auto reboot after STEP, 0: no auto reboot
AUTO_REBOOT_AFTER_STEP_ID="03_nic_ifupdown 05_kernel_tuning"

# Ensure whiptail is installed
if ! command -v whiptail >/dev/null 2>&1; then
  echo "ERROR: whiptail is required. Please install first:"
  echo "  sudo apt update && sudo apt install -y whiptail"
  exit 1
fi

# Create directories
mkdir -p "${STATE_DIR}" "${STEPS_DIR}"

#######################################
# STEP definitions
#  - Managed via ID and NAME arrays
#######################################

# STEP IDs (internal use, state tracking)
STEP_IDS=(
  "01_hw_detect"
  "02_hwe_kernel"
  "03_nic_ifupdown"
  "04_kvm_libvirt"
  "05_kernel_tuning"
  "06_ntpsec"
  "07_lvm_storage"
  "08_libvirt_hooks"
  "09_dp_download"
  "10_dl_master_deploy"
  "11_da_master_deploy"
  "12_sriov_cpu_affinity"
  "13_install_dp_cli"
  "14_configure_minio_backup"
)

# STEP display names (shown in UI)
STEP_NAMES=(
  "Detect and select hardware / NIC / disks"
  "Install HWE kernel"
  "Rename NICs / switch to ifupdown and configure networking"
  "Install and configure KVM / Libvirt"
  "Tune kernel parameters / KSM / swap"
  "Configure SR-IOV drivers (iavf/i40evf) + NTPsec"
  "LVM storage (DL/DA root + data)"
  "libvirt hooks and OOM recovery scripts"
  "Download DP image and deployment scripts"
  "Deploy DL-master VM"
  "Deploy DA-master VM"
  "SR-IOV / CPU Affinity / PCI Passthrough"
  "Install DP Appliance CLI package"
  "Configure MinIO S3 Backup Storage"
)

NUM_STEPS=${#STEP_IDS[@]}

INSTALLER_PROFILE="dp"

# BEGIN GENERATED INSTALLER COMMON
#!/usr/bin/env bash
# Canonical shared helpers, embedded in all three standalone installers.
# This library defines functions only; importing it never runs installer steps.

installer_terminal_size() {
  local rows cols
  rows=$(tput lines 2>/dev/null) || rows=25
  cols=$(tput cols 2>/dev/null) || cols=100
  [[ "${rows}" =~ ^[1-9][0-9]*$ ]] || rows=25
  [[ "${cols}" =~ ^[1-9][0-9]*$ ]] || cols=100
  printf '%s %s\n' "${rows}" "${cols}"
}

calc_dialog_size() {
  local min_height="${1:-10}" min_width="${2:-70}" rows cols height width
  read -r rows cols < <(installer_terminal_size)
  height=$((rows - 2)); width=$((cols - 4))
  (( height > 35 )) && height=35
  (( width > 100 )) && width=100
  (( height < min_height && rows > min_height + 2 )) && height="${min_height}"
  (( width < min_width && cols > min_width + 4 )) && width="${min_width}"
  (( height < 4 )) && height=4
  (( width < 10 )) && width=10
  printf '%s %s\n' "${height}" "${width}"
}

calc_menu_size() {
  local count="$1" min_width="${2:-80}" min_height="${3:-10}" rows cols height width list_height
  read -r rows cols < <(installer_terminal_size)
  height=$((rows - 2)); width=$((cols - 4))
  (( height > 40 )) && height=40
  (( width > 120 )) && width=120
  (( height < 10 )) && height=10
  (( width < 10 )) && width=10
  list_height=$((count + 1))
  (( list_height < min_height )) && list_height="${min_height}"
  (( list_height > height - 8 )) && list_height=$((height - 8))
  (( list_height < 1 )) && list_height=1
  printf '%s %s %s\n' "${height}" "${width}" "${list_height}"
}

center_message() {
  printf '%s\n' "$1"
}

center_menu_message() {
  printf '%s\n' "$1"
}

whiptail_msgbox() {
  local height width
  read -r height width < <(calc_dialog_size "${3:-10}" "${4:-70}")
  whiptail --title "$1" --msgbox "$2" "${height}" "${width}" || true
}

whiptail_yesno() {
  local height width rc
  read -r height width < <(calc_dialog_size "${3:-10}" "${4:-70}")
  if whiptail --title "$1" --yesno "$2" "${height}" "${width}"; then
    return 0
  else
    rc=$?
    return "${rc}"
  fi
}

whiptail_inputbox() {
  local height width result
  read -r height width < <(calc_dialog_size "${4:-10}" "${5:-70}")
  if result=$(whiptail --title "$1" --inputbox "$2" "${height}" "${width}" "${3:-}" 3>&1 1>&2 2>&3); then
    printf '%s\n' "${result}"
    return 0
  fi
  return 1
}

whiptail_passwordbox() {
  local height width result
  read -r height width < <(calc_dialog_size "${4:-10}" "${5:-70}")
  if result=$(whiptail --title "$1" --passwordbox "$2" "${height}" "${width}" "${3:-}" 3>&1 1>&2 2>&3); then
    printf '%s\n' "${result}"
    return 0
  fi
  return 1
}

show_textbox() {
  local height width
  read -r height width < <(calc_dialog_size 10 70)
  whiptail --title "$1" --scrolltext --textbox "$2" "${height}" "${width}" || true
}

installer_redact_message() {
  local message="$1" key secret
  for key in ACPS_PASSWORD AIO_OTP DL_OTP DA_OTP _AIO_OTP _DL_OTP _DA_OTP; do
    secret="${!key:-}"
    [[ -z "${secret}" ]] || message="${message//"${secret}"/[REDACTED]}"
  done
  printf '%s\n' "${message}"
}

log() {
  local message
  message=$(installer_redact_message "$*")
  printf '[%s] %s\n' "$(date '+%F %T')" "${message}" | tee -a "${LOG_FILE}"
}

run_cmd() {
  local cmd="$*" rc=0
  local -a statuses=()
  if [[ "${DRY_RUN:-1}" -eq 1 ]]; then
    log "[DRY-RUN] ${cmd}"
    return 0
  fi
  log "[RUN] ${cmd}"
  # Capture both statuses inside the condition: preserve caller shell options.
  if eval "${cmd}" 2>&1 | tee -a "${LOG_FILE}"; then
    return 0
  else
    statuses=("${PIPESTATUS[@]}")
    rc="${statuses[0]}"
    (( rc != 0 )) || rc="${statuses[1]}"
    log "[ERROR] Command failed (rc=${rc}): ${cmd}"
    return "${rc}"
  fi
}

run_cmd_linkscan() {
  local cmd="$*"
  if [[ "${DRY_RUN:-1}" == 1 && "${STEP01_LINK_SCAN_REAL:-1}" == 1 ]]; then
    # Preserve STEP01's original temporary physical link-scan exception.
    # No other command may bypass simulation through this helper.
    if [[ "$cmd" =~ ^sudo\ ip\ link\ set\ [A-Za-z0-9_.:-]+\ (up|down)$ ]]; then
      local DRY_RUN=0
      log "[RUN-LINKSCAN] $cmd"
      run_cmd "$cmd"
      return $?
    fi
    log '[ERROR] Invalid STEP01 link-scan command.'
    return 1
  fi
  run_cmd "$cmd"
}

# Pure preflight: never remove a VG that spans an unselected PV or the root VG.
installer_verify_pv_scope() {
  local selected_devices="$1" pv_report="$2" root_vg="${3:-}" pv vg
  local -A selected=() affected=()
  for pv in ${selected_devices}; do selected["${pv}"]=1; done
  while IFS='|' read -r pv vg; do
    pv="${pv//[[:space:]]/}"; vg="${vg//[[:space:]]/}"
    [[ -n "${pv}" && -n "${vg}" && "${vg}" != '-' ]] || continue
    if [[ -n "${selected[${pv}]:-}" ]]; then affected["${vg}"]=1; fi
  done <<< "${pv_report}"
  if [[ -n "${root_vg}" && -n "${affected[${root_vg}]:-}" ]]; then
    log "[ERROR] Refusing to modify root volume group: ${root_vg}"
    return 1
  fi
  while IFS='|' read -r pv vg; do
    pv="${pv//[[:space:]]/}"; vg="${vg//[[:space:]]/}"
    [[ -n "${pv}" && -n "${vg}" && "${vg}" != '-' ]] || continue
    if [[ -n "${affected[${vg}]:-}" && -z "${selected[${pv}]:-}" ]]; then
      log "[ERROR] VG ${vg} includes an unselected PV ${pv}; disk wipe blocked."
      return 1
    fi
  done <<< "${pv_report}"
  return 0
}

# Read-only, whole-disk safety gate before any disk wipe or VM cleanup.
installer_verify_wipe_scope() {
  local disks="$1" disk dev fields typ bytes removable readonly mountpoints node
  local selected_devices="" pv_report root_dev root_vg=""
  [[ -n "${disks//[[:space:]]/}" ]] || { log '[ERROR] Empty disk selection'; return 1; }
  command -v pvs >/dev/null 2>&1 || { log '[ERROR] LVM tools unavailable'; return 1; }
  for disk in ${disks}; do
    [[ "${disk}" =~ ^[a-zA-Z0-9_-]+$ ]] || { log '[ERROR] Invalid disk identifier'; return 1; }
    dev="/dev/${disk}"
    [[ -b "${dev}" ]] || { log "[ERROR] Missing block disk: ${dev}"; return 1; }
    fields=$(lsblk -dn -b -o TYPE,SIZE,RM,RO "${dev}" 2>/dev/null) || return 1
    read -r typ bytes removable readonly <<< "${fields}"
    if [[ "${typ}" != disk || ! "${bytes}" =~ ^[1-9][0-9]*$ || "${removable}" != 0 || "${readonly}" != 0 ]]; then
      log "[ERROR] Disk is removable, read-only, empty, or not a whole disk: ${dev}"
      return 1
    fi
    mountpoints=$(lsblk -nr -o MOUNTPOINTS "${dev}" 2>/dev/null) || return 1
    if [[ -n "${mountpoints//[[:space:]]/}" ]]; then
      log "[ERROR] Disk has mounted filesystems or active swap: ${dev}"
      return 1
    fi
    while IFS= read -r node; do
      [[ -n "${node}" ]] || continue
      selected_devices+="$(readlink -f -- "${node}") "
    done < <(lsblk -nrpo NAME "${dev}")
  done
  pv_report=$(pvs --noheadings --separator '|' -o pv_name,vg_name 2>/dev/null) || { log '[ERROR] Unable to inspect VG memberships'; return 1; }
  root_dev=$(findmnt -n -o SOURCE / 2>/dev/null) || return 1
  root_vg=$(lvs --noheadings -o vg_name "${root_dev}" 2>/dev/null | awk 'NF {print $1; exit}') || true
  installer_verify_pv_scope "${selected_devices}" "${pv_report}" "${root_vg}"
}

installer_host_budget() {
  local cpus mem_gib keep_cpus keep_mem_gib
  cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null) || return 1
  mem_gib=$(awk '/^MemTotal:/ {print int($2 / 1048576); exit}' /proc/meminfo) || return 1
  [[ "${cpus}" =~ ^[1-9][0-9]{0,5}$ && "${mem_gib}" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  # Original AIO/Sensor resource policy; validate capacity without inventing
  # a new reserve or altering the original rounding.
  keep_cpus=4
  keep_mem_gib=$((mem_gib * 12 / 100))
  printf '%s %s %s %s\n' "${cpus}" "${mem_gib}" "${keep_cpus}" "${keep_mem_gib}"
}

installer_vm_budget_check() {
  local role="$1" vm_cpus="$2" vm_mem_gb="$3" peer_cpus="${4:-0}" peer_mem_gb="${5:-0}"
  local value budget host_cpus host_mem_gb keep_cpus keep_mem_gb
  for value in "${vm_cpus}" "${vm_mem_gb}" "${peer_cpus}" "${peer_mem_gb}"; do
    [[ "${value}" =~ ^(0|[1-9][0-9]{0,5})$ ]] || { log "[ERROR] ${role}: invalid resource value '${value}'"; return 1; }
  done
  budget=$(installer_host_budget) || { log "[ERROR] ${role}: host resource discovery failed"; return 1; }
  read -r host_cpus host_mem_gb keep_cpus keep_mem_gb <<< "${budget}"
  if (( vm_cpus < 1 || vm_mem_gb < 1 || vm_cpus + peer_cpus > host_cpus - keep_cpus || vm_mem_gb + peer_mem_gb > host_mem_gb - keep_mem_gb )); then
    log "[ERROR] ${role}: requested ${vm_cpus}+${peer_cpus} vCPUs and ${vm_mem_gb}+${peer_mem_gb} GiB; guest budget is $((host_cpus-keep_cpus)) vCPUs and $((host_mem_gb-keep_mem_gb)) GiB."
    return 1
  fi
  log "[PREFLIGHT] ${role}: host CPU and memory capacity verified."
  return 0
}

normalize_pci() {
  local pci="${1,,}"
  [[ -n "${pci}" ]] || { printf '\n'; return 0; }
  if [[ "${pci}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
    printf '%s\n' "${pci}"
  elif [[ "${pci}" =~ ^[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
    printf '0000:%s\n' "${pci}"
  else
    return 1
  fi
}

get_admin_state() {
  local line flags
  line=$(ip -o link show dev "$1" 2>/dev/null) || { printf 'UNKNOWN\n'; return 0; }
  flags="${line#*<}"; flags="${flags%%>*}"
  case ",${flags}," in
    *,UP,*) printf 'UP\n' ;;
    *) printf 'DOWN\n' ;;
  esac
}

get_step_index_by_id() {
  local i
  for ((i=0; i<NUM_STEPS; i++)); do
    if [[ "${STEP_IDS[$i]}" == "$1" ]]; then printf '%s\n' "$i"; return 0; fi
  done
  printf '%s\n' -1
}
# END GENERATED INSTALLER COMMON

# BEGIN GENERATED INSTALLER VALIDATION
#!/usr/bin/env bash
# Shared read-only Full Configuration Validation. Embedded in each standalone installer.
# This module never changes host configuration, VM state, disk metadata, or installer state.
# Output is structured so OK/WARN/FAIL counts and action guidance are consistent.

installer_validation_item() {
  local severity="$1" code="$2" message="$3" action="${4:-}"
  printf '[%s] %-20s %s\n' "${severity}" "${code}" "${message}"
  [[ -z "${action}" ]] || printf '       Action: %s\n' "${action}"
}

installer_validation_os_field() {
  local key="$1"
  [[ -r /etc/os-release ]] || return 1
  awk -F= -v k="${key}" '$1==k {v=$2; gsub(/^"|"$/, "", v); print v; exit}' /etc/os-release
}

installer_validation_installed() {
  local package="$1" status
  command -v dpkg-query >/dev/null 2>&1 || return 1
  status=$(dpkg-query -W -f='${Status}' "${package}" 2>/dev/null) || return 1
  [[ "${status}" == 'install ok installed' ]]
}

installer_validation_executable_script() {
  local file="$1"
  [[ -s "${file}" ]] || return 1
  head -n 1 "${file}" 2>/dev/null | grep -E >/dev/null '^#![[:space:]]*/.*(bash|sh)([[:space:]]|$)' || return 1
  if head -c 4096 "${file}" | LC_ALL=C grep -Ei >/dev/null '<!doctype[[:space:]]+html|<html([[:space:]>])|404[[:space:]]+not[[:space:]]+found|access[[:space:]]+denied|unauthorized'; then
    return 1
  fi
  bash -n "${file}" >/dev/null 2>&1
}

installer_validation_qcow2() {
  local file="$1" info
  [[ -s "${file}" ]] || return 1
  command -v qemu-img >/dev/null 2>&1 || return 2
  # The qemu-img JSON fields are matched as complete, fixed keys; no code is evaluated.
  info=$(LC_ALL=C qemu-img info --output=json "${file}" 2>/dev/null) || return 1
  printf '%s\n' "${info}" | grep -E >/dev/null '"format"[[:space:]]*:[[:space:]]*"qcow2"' || return 1
  printf '%s\n' "${info}" | grep -E >/dev/null '"virtual-size"[[:space:]]*:[[:space:]]*[1-9][0-9]*([,}]|[[:space:]])' || return 1
}

installer_validation_fs_entry() {
  local mount_dir="$1" actual_type="$2" expected_device="$3" table="${4:-/etc/fstab}"
  local fstab_source fstab_type selected_device record
  local -a entries=()
  [[ -r "${table}" ]] || return 1
  mapfile -t entries < <(awk -v dir="${mount_dir}" '
    /^[[:space:]]*(#|$)/ {next}
    $2==dir && NF>=3 {print $1 "|" $3}
  ' "${table}")
  # Duplicate fstab entries must not be reported as a successful reboot configuration.
  (( ${#entries[@]} == 1 )) || return 1
  record="${entries[0]}"
  fstab_source="${record%%|*}"
  fstab_type="${record#*|}"
  [[ "${fstab_type}" == "${actual_type}" ]] || return 1
  case "${fstab_source}" in
    UUID=*) selected_device="/dev/disk/by-uuid/${fstab_source#UUID=}" ;;
    PARTUUID=*) selected_device="/dev/disk/by-partuuid/${fstab_source#PARTUUID=}" ;;
    LABEL=*) selected_device="/dev/disk/by-label/${fstab_source#LABEL=}" ;;
    /dev/*) selected_device="${fstab_source}" ;;
    *) return 1 ;;
  esac
  installer_validation_same_block "${expected_device}" "${selected_device}"
}

installer_validation_same_block() {
  local expected="$1" actual="$2" a b
  a=$(readlink -f -- "${expected}" 2>/dev/null) || return 1
  b=$(readlink -f -- "${actual}" 2>/dev/null) || return 1
  a=$(lsblk -dn -o MAJ:MIN "${a}" 2>/dev/null | awk 'NF {print $1; exit}') || return 1
  b=$(lsblk -dn -o MAJ:MIN "${b}" 2>/dev/null | awk 'NF {print $1; exit}') || return 1
  [[ -n "${a}" && "${a}" == "${b}" ]]
}

installer_validation_mount() {
  local mount_dir="$1" volume="$2" label="$3" actual_src actual_fs expected_fs
  if ! command -v lvs >/dev/null 2>&1 || ! lvs "${volume}" >/dev/null 2>&1; then
    installer_validation_item FAIL "${label}-LV" "Required LV missing: ${volume}" 'Review the storage provisioning step.'
    return 0
  fi
  installer_validation_item OK "${label}-LV" "Logical volume exists: ${volume}"

  if ! command -v findmnt >/dev/null 2>&1 || ! findmnt --mountpoint "${mount_dir}" >/dev/null 2>&1; then
    installer_validation_item FAIL "${label}-MOUNT" "Mount point is not mounted: ${mount_dir}" 'Review fstab and the storage provisioning step.'
    return 0
  fi
  actual_src=$(findmnt -nr --mountpoint "${mount_dir}" -o SOURCE 2>/dev/null) || actual_src=""
  actual_fs=$(findmnt -nr --mountpoint "${mount_dir}" -o FSTYPE 2>/dev/null) || actual_fs=""
  if ! installer_validation_same_block "/dev/${volume}" "${actual_src}"; then
    installer_validation_item FAIL "${label}-SOURCE" "Mount ${mount_dir} is not backed by expected LV ${volume}" 'Check the mounted block-device identity before proceeding.'
  else
    installer_validation_item OK "${label}-SOURCE" "Mount source matches its expected LV."
  fi
  case "${actual_fs}" in
    ext4) installer_validation_item OK "${label}-FS" 'Mounted filesystem is ext4.' ;;
    xfs) installer_validation_item WARN "${label}-FS" 'Mounted filesystem is xfs rather than installer default ext4.' 'Verify compatibility and preserve the actual filesystem type.' ;;
    *) installer_validation_item FAIL "${label}-FS" "Missing/unsupported filesystem type: ${actual_fs:-unknown}" 'Check the actual filesystem; do not format existing data blindly.' ;;
  esac
  if installer_validation_fs_entry "${mount_dir}" "${actual_fs}" "/dev/${volume}"; then
    installer_validation_item OK "${label}-FSTAB" 'fstab mount point, filesystem and backing device match.'
  else
    installer_validation_item FAIL "${label}-FSTAB" 'fstab is missing, duplicated, or disagrees with the actual filesystem or LV identity.' 'Fix the source/type mismatch before the next reboot.'
  fi
}

installer_validation_service() {
  local unit="$1" code="$2" mandatory="${3:-yes}"
  if ! command -v systemctl >/dev/null 2>&1; then
    installer_validation_item FAIL "${code}" 'systemctl is unavailable.'
  elif systemctl is-active --quiet "${unit}" 2>/dev/null; then
    installer_validation_item OK "${code}" "Service is active: ${unit}"
  elif [[ "${mandatory}" == yes ]]; then
    installer_validation_item FAIL "${code}" "Required service is inactive: ${unit}" 'Inspect service status and the relevant installer step.'
  else
    installer_validation_item WARN "${code}" "Optional service is inactive: ${unit}" 'Check whether the optional feature is required.'
  fi
}

installer_validation_interface() {
  local name="$1" role="$2" required="${3:-yes}"
  if ! command -v ip >/dev/null 2>&1 || ! ip link show dev "${name}" >/dev/null 2>&1; then
    if [[ "${required}" == yes ]]; then
      installer_validation_item FAIL "NIC-${role}" "Required interface is missing: ${name}" 'Review NIC identity mapping and network configuration.'
    else
      installer_validation_item WARN "NIC-${role}" "Optional interface is missing: ${name}"
    fi
    return 0
  fi
  installer_validation_item OK "NIC-${role}" "Interface exists: ${name}"
}

installer_validation_vm() {
  local vm="$1" expected_cpu="${2:-}" expected_gib="${3:-}" role="$4" info actual_cpu actual_mem state xml
  if ! command -v virsh >/dev/null 2>&1 || ! info=$(virsh dominfo "${vm}" 2>/dev/null); then
    installer_validation_item FAIL "VM-${role}" "Libvirt domain missing or inaccessible: ${vm}" 'Review the VM deployment step.'
    return 0
  fi
  state=$(virsh domstate "${vm}" 2>/dev/null | head -n 1) || state=""
  if [[ "${state}" == running ]]; then
    installer_validation_item OK "VM-${role}" "Domain ${vm} is running."
  else
    installer_validation_item WARN "VM-${role}" "Domain ${vm} exists but is not running (${state:-unknown})." 'Inspect the VM console and service status.'
  fi
  actual_cpu=$(printf '%s\n' "${info}" | awk -F: '/^CPU\(s\):/ {gsub(/[[:space:]]/, "", $2); print $2; exit}')
  actual_mem=$(printf '%s\n' "${info}" | awk -F: '/^Max memory:/ {gsub(/[[:space:]]/, "", $2); print $2; exit}')
  if [[ "${expected_cpu}" =~ ^[1-9][0-9]*$ ]]; then
    if [[ "${actual_cpu}" == "${expected_cpu}" ]]; then
      installer_validation_item OK "VM-${role}-CPU" "Configured vCPUs: ${actual_cpu}"
    else
      installer_validation_item FAIL "VM-${role}-CPU" "Expected ${expected_cpu} vCPUs, libvirt reports ${actual_cpu:-unknown}." 'Review saved VM resources and deployment configuration.'
    fi
  else
    installer_validation_item WARN "VM-${role}-CPU" 'No recorded positive vCPU target is available.'
  fi
  if [[ "${expected_gib}" =~ ^[1-9][0-9]*$ && "${actual_mem}" =~ ^[0-9]+KiB$ ]]; then
    local actual_kib="${actual_mem%KiB}" expected_kib=$((expected_gib * 1048576))
    if [[ "${actual_kib}" == "${expected_kib}" ]]; then
      installer_validation_item OK "VM-${role}-RAM" "Configured memory: ${expected_gib} GiB"
    else
      installer_validation_item FAIL "VM-${role}-RAM" "Expected ${expected_gib} GiB, libvirt reports ${actual_mem}." 'Check domain XML memory and the saved configuration.'
    fi
  elif [[ "${expected_gib}" =~ ^[1-9][0-9]*$ ]]; then
    installer_validation_item WARN "VM-${role}-RAM" 'Could not read libvirt maximum memory consistently.'
  else
    installer_validation_item WARN "VM-${role}-RAM" 'No recorded positive memory target is available.'
  fi
  local disks
  disks=$(virsh domblklist "${vm}" --details 2>/dev/null) || disks=""
  if [[ -z "${disks}" ]] ||
     ! printf '%s\n' "${disks}" | awk '$2=="disk" && $4!="" && $4!="-" {found=1} END {exit !found}'; then
    installer_validation_item FAIL "VM-${role}-DISK" 'No attached libvirt disk with a backing source was verified.'
  else
    installer_validation_item OK "VM-${role}-DISK" 'At least one libvirt VM disk backing source is attached.'
  fi
}

installer_validation_vm_disk_size() {
  local vm="$1" role="$2" expected_gb="${3:-}" mount_dir="${4:-}" host_lv="${5:-}"
  local disks source disk_real mount_real info bytes host_gb host_capacity_gb actual_gb
  if ! command -v virsh >/dev/null 2>&1 || ! virsh dominfo "${vm}" >/dev/null 2>&1; then return 0; fi
  disks=$(virsh domblklist "${vm}" --details 2>/dev/null) || disks=""
  source=$(printf '%s\n' "${disks}" | awk '$2=="disk" && $4 ~ /^\// {print $4; exit}')
  if [[ -z "${source}" ]]; then
    installer_validation_item FAIL "VM-${role}-SIZE" 'Unable to identify a local guest disk backing path.'
    return 0
  fi
  if [[ -n "${mount_dir}" ]]; then
    disk_real=$(readlink -f "${source}" 2>/dev/null) || disk_real=''
    mount_real=$(readlink -f "${mount_dir}" 2>/dev/null) || mount_real=''
    if [[ -z "${mount_real}" || "${disk_real}" != "${mount_real}/"* ]]; then
      installer_validation_item FAIL "VM-${role}-PATH" 'VM disk is not stored inside its expected host LV mount.' 'Check the domain disk backing source.'
    else
      installer_validation_item OK "VM-${role}-PATH" 'Guest disk is located on its expected host mount.'
    fi
  fi
  if ! command -v qemu-img >/dev/null 2>&1; then
    installer_validation_item WARN "VM-${role}-SIZE" 'qemu-img is missing; VM disk virtual capacity cannot be verified.'
    return 0
  fi
  if [[ "${INSTALLER_PROFILE:-}" == dp ]] && [[ "$(LC_ALL=C virsh domstate "$vm" 2>/dev/null)" == running ]]; then
    bytes=$(LC_ALL=C virsh domblkinfo "$vm" vda 2>/dev/null | awk '$1=="Capacity:" {print $2;exit}') || bytes=""
    info="{\"virtual-size\":$bytes}"
  else
    info=$(qemu-img info --output=json "$source" 2>/dev/null) || {
    installer_validation_item FAIL "VM-${role}-SIZE" 'Cannot read VM disk virtual capacity from qemu-img.'
    return 0
    }
  fi
  bytes=$(printf '%s' "${info}" | tr -d '\n' | sed -n 's/.*"virtual-size"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p')
  if [[ ! "${bytes}" =~ ^[1-9][0-9]*$ ]]; then
    installer_validation_item FAIL "VM-${role}-SIZE" 'VM disk has missing or invalid virtual capacity.'
    return 0
  fi
  actual_gb=$(((bytes + 1073741823) / 1073741824))
  if [[ "${expected_gb}" =~ ^[1-9][0-9]{0,5}$ ]]; then
    if (( actual_gb < expected_gb )); then
      installer_validation_item FAIL "VM-${role}-SIZE" "VM disk is ${actual_gb} GiB, less than the requested ${expected_gb} GiB." 'Review deployment disk allocation.'
    elif (( actual_gb > expected_gb + (expected_gb + 9) / 10 )); then
      installer_validation_item WARN "VM-${role}-SIZE" "VM disk is ${actual_gb} GiB, much larger than saved ${expected_gb} GiB."
    else
      installer_validation_item OK "VM-${role}-SIZE" "VM virtual disk capacity: ${actual_gb} GiB."
    fi
  else
    installer_validation_item WARN "VM-${role}-SIZE" "Actual VM disk is ${actual_gb} GiB, but no saved disk target exists."
  fi
  if [[ -n "${host_lv}" && "${actual_gb}" =~ ^[1-9][0-9]*$ ]]; then
    host_gb=$(lvs --noheadings --units g --nosuffix -o lv_size "${host_lv}" 2>/dev/null | awk 'NF {print int($1); exit}') || host_gb=''
    if [[ "${host_gb}" =~ ^[1-9][0-9]*$ ]]; then
      if (( actual_gb + 30 <= host_gb )); then
        installer_validation_item OK "VM-${role}-HEADROOM" "Host LV ${host_gb} GiB leaves at least 30 GiB beyond guest virtual disk."
      else
        installer_validation_item FAIL "VM-${role}-HEADROOM" "Host LV ${host_gb} GiB is too small for guest ${actual_gb} GiB plus 30 GiB reserve."
      fi
    else
      installer_validation_item WARN "VM-${role}-HEADROOM" 'Unable to query host logical volume capacity.'
    fi
  fi
}

installer_validation_vm_xml() {
  local vm="$1" role="$2" attach_mode="${3:-none}" span_pcis="${4:-}" xml count expected
  [[ -n "${vm}" ]] || return 0
  if ! command -v virsh >/dev/null 2>&1 || ! virsh dominfo "${vm}" >/dev/null 2>&1; then
    return 0
  fi
  xml=$(virsh dumpxml "${vm}" --inactive 2>/dev/null) || {
    installer_validation_item FAIL "VM-${role}-XML" 'Unable to read saved libvirt VM XML.'
    return 0
  }
  if printf '%s\n' "${xml}" | grep -E >/dev/null "<interface[[:space:]]+type=['\"](bridge|network)['\"]"; then
    installer_validation_item OK "VM-${role}-NET" 'A bridged or libvirt network management NIC is defined.'
  else
    installer_validation_item FAIL "VM-${role}-NET" 'No expected virtio/network interface definition found.'
  fi
  if printf '%s\n' "${xml}" | grep >/dev/null '<vcpupin[[:space:]]'; then
    installer_validation_item OK "VM-${role}-PIN" 'vCPU pinning rules are present in the libvirt XML.'
  else
    installer_validation_item WARN "VM-${role}-PIN" 'No vCPU pinning rules are present in the libvirt XML.' 'Review the CPU affinity step.'
  fi
  case "${attach_mode}" in
    pci|sriov)
      if [[ -z "${span_pcis//[[:space:]]/}" ]]; then
        installer_validation_item INFO "VM-${role}-SPAN" 'No expected SPAN PCI list recorded; passthrough cannot be compared.'
      else
        count=$(printf '%s\n' "${xml}" | grep -c '<hostdev[[:space:]]' || true)
        expected=$(wc -w <<< "${span_pcis}")
        if (( count >= expected && count > 0 )); then
          installer_validation_item OK "VM-${role}-SPAN" "Found ${count} hostdev interfaces for ${expected} expected PCI device(s)."
        else
          installer_validation_item FAIL "VM-${role}-SPAN" "Expected at least ${expected} passed-through PCI device(s), XML has ${count}." 'Review SPAN device selection and PCI passthrough.'
        fi
      fi
      ;;
    bridge)
      if printf '%s\n' "${xml}" | grep -E >/dev/null "<interface[[:space:]]+type=['\"]bridge['\"]"; then
        installer_validation_item OK "VM-${role}-SPAN" 'SPAN/network bridge interface exists.'
      else
        installer_validation_item WARN "VM-${role}-SPAN" 'SPAN/network bridge interface is absent.'
      fi
      ;;
    *) installer_validation_item INFO "VM-${role}-SPAN" 'No optional passthrough verification requested.' ;;
  esac
}

installer_validation_numa() {
  local vm="$1" role="$2" node="$3" topology policy
  [[ -d /sys/devices/system/node/node1 ]] || {
    installer_validation_item INFO "NUMA-${role}" 'Single-node host: strict NUMA allocation is not required.'
    return 0
  }
  policy=$(virsh numatune "${vm}" --config 2>/dev/null) || {
    installer_validation_item FAIL "NUMA-${role}" 'Cannot read libvirt NUMA policy.' 'Review CPU affinity configuration.'
    return 0
  }
  if printf '%s\n' "${policy}" | grep -Ei >/dev/null 'mode[[:space:]]*:[[:space:]]*strict' &&
     printf '%s\n' "${policy}" | grep -E >/dev/null "nodeset[[:space:]]*:[[:space:]]*${node}([[:space:]]|$)"; then
    installer_validation_item OK "NUMA-${role}" "Strict NUMA memory binding to host node ${node} confirmed."
  else
    installer_validation_item FAIL "NUMA-${role}" "Expected strict NUMA node ${node} is not configured." 'Review CPU/NUMA affinity step.'
  fi
  local pin
  pin=$(virsh vcpupin "${vm}" --config 2>/dev/null) || pin=""
  if [[ -z "${pin}" || "${pin}" != *"CPU Affinity"* ]]; then
    installer_validation_item WARN "NUMA-${role}-PIN" 'Per-vCPU CPU affinity could not be confirmed.'
  else
    installer_validation_item OK "NUMA-${role}-PIN" 'vCPU pinning list is available.'
  fi
}

installer_validation_artifact() {
  local code="$1" script_file="$2" image_file="$3" rc
  if installer_validation_executable_script "${script_file}"; then
    installer_validation_item OK "${code}-SCRIPT" 'Deployment script exists and passes Bash syntax and content checks.'
  else
    installer_validation_item FAIL "${code}-SCRIPT" "Missing/invalid deployment script: ${script_file}" 'Re-run the matching download step; reject HTML/login responses.'
  fi
  if installer_validation_qcow2 "${image_file}"; then
    installer_validation_item OK "${code}-IMAGE" 'Matching QCOW2 image has a valid format and positive virtual size.'
  else
    rc=$?
    if [[ "${rc}" -eq 2 ]]; then
      installer_validation_item WARN "${code}-IMAGE" 'qemu-img is unavailable; downloaded QCOW2 format cannot be verified.'
    else
      installer_validation_item FAIL "${code}-IMAGE" "Missing, malformed or wrong-format QCOW2: ${image_file}" 'Re-run image download; confirm the selected product and version.'
    fi
  fi
}

installer_validation_host_resources() {
  local profile="$1" cpu1="$2" mem1="$3" cpu2="${4:-0}" mem2="${5:-0}" value capacity hostcpus hostmem reserved_cpus reserved_mem
  for value in "${cpu1}" "${mem1}" "${cpu2}" "${mem2}"; do
    if [[ ! "${value}" =~ ^(0|[1-9][0-9]{0,5})$ ]]; then
      installer_validation_item FAIL RESOURCE 'Saved VM resource values are missing or invalid.' 'Correct saved vCPU and memory settings.'
      return 0
    fi
  done
  if ! capacity=$(installer_host_budget 2>/dev/null); then
    installer_validation_item WARN RESOURCE 'Cannot determine online CPU/RAM capacity.'
    return 0
  fi
  read -r hostcpus hostmem reserved_cpus reserved_mem <<< "${capacity}"
  if (( cpu1 < 1 || mem1 < 1 || cpu1 + cpu2 > hostcpus - reserved_cpus || mem1 + mem2 > hostmem - reserved_mem )); then
    installer_validation_item FAIL RESOURCE "Combined VM request: $((cpu1+cpu2)) vCPUs and $((mem1+mem2)) GiB; safe host budget: $((hostcpus-reserved_cpus)) vCPUs and $((hostmem-reserved_mem)) GiB." 'Reduce allocated vCPUs/RAM; keep host reserves available.'
  else
    installer_validation_item OK RESOURCE "VM resources fit safe host budget ($((hostcpus-reserved_cpus)) vCPUs / $((hostmem-reserved_mem)) GiB)."
  fi
}

installer_validation_report() {
  local profile="${1:-${INSTALLER_PROFILE:-}}" os_id os_version kernel_package root_source root_vg version script image
  local cpu_brand='' sensor_cpu='' sensor_mem='' aio_cpu='' aio_mem='' dl_cpu='' dl_mem='' da_cpu='' da_mem=''
  local nat_mode='yes' guest_xml='' source=''
  printf '[INFO] Full Configuration Validation\n'
  printf '[INFO] Installer profile: %s\n' "${profile:-unknown}"
  printf '[INFO] Checked at: %s\n' "$(date '+%F %T')"
  printf '[INFO] Mode: read-only (no configuration, state, VM or disk modifications)\n'
  printf '[INFO] DRY_RUN=%s does not suppress or simulate validation.\n\n' "${DRY_RUN:-1}"

  case "${profile}" in
    dp|aio-sensor|sensor) ;;
    *) installer_validation_item FAIL PROFILE "Unsupported validation profile: ${profile:-unknown}"; return 0 ;;
  esac

  # Do not print or source the config here: it contains credentials.
  if [[ -r "${CONFIG_FILE:-/nonexistent}" ]]; then
    installer_validation_item OK CONFIG 'Installer configuration is readable (contents withheld).'
  else
    installer_validation_item FAIL CONFIG 'Installer configuration file is absent or unreadable.'
  fi
  if [[ -r "${STATE_FILE:-/nonexistent}" ]]; then
    local completed step_end
    completed=$(sed -n 's/^LAST_COMPLETED_STEP="//p' "${STATE_FILE}" 2>/dev/null | head -n 1)
    completed="${completed%\"}"
    step_end="${STEP_IDS[$((NUM_STEPS-1))]}"
    if [[ "${completed}" == "${step_end}" ]]; then
      installer_validation_item OK STATE "Last recorded installer step completed: ${completed}"
    else
      installer_validation_item WARN STATE "Last recorded step is ${completed:-unknown} (expected ${step_end})." 'Verify whether any steps were intentionally skipped.'
    fi
  else
    installer_validation_item FAIL STATE 'Installer state file is missing or unreadable.'
  fi

  os_id=$(installer_validation_os_field ID 2>/dev/null) || os_id=''
  os_version=$(installer_validation_os_field VERSION_ID 2>/dev/null) || os_version=''
  if [[ "${os_id}" != ubuntu ]]; then
    installer_validation_item FAIL OS "Unsupported host OS: ${os_id:-unknown}" 'Check the supported Ubuntu installation requirements.'
  else
    installer_validation_item OK OS "Ubuntu ${os_version:-unknown} detected."
  fi
  case "${os_version}" in
    20.04|22.04|24.04) kernel_package="linux-generic-hwe-${os_version}" ;;
    26.04) kernel_package=linux-generic ;;
    *) kernel_package='' ;;
  esac
  if [[ -z "${kernel_package}" ]]; then
    installer_validation_item WARN KERNEL 'No validated HWE package rule exists for this Ubuntu version.'
  elif installer_validation_installed "${kernel_package}"; then
    installer_validation_item OK KERNEL "Required kernel meta-package installed: ${kernel_package}"
  else
    installer_validation_item FAIL KERNEL "Kernel meta-package missing: ${kernel_package}" 'Review the kernel installation step and active kernel.'
  fi
  if [[ -c /dev/kvm ]]; then
    installer_validation_item OK KVM 'Hardware acceleration device /dev/kvm is available.'
  else
    installer_validation_item FAIL KVM '/dev/kvm is missing or is not a character device.' 'Check CPU virtualization and BIOS settings.'
  fi
  if installer_validation_installed ifupdown; then
    installer_validation_item OK IFUPDOWN 'ifupdown package is installed.'
  else
    installer_validation_item FAIL IFUPDOWN 'ifupdown package is missing.'
  fi
  if command -v systemctl >/dev/null 2>&1 &&
     { systemctl is-active --quiet libvirtd 2>/dev/null || systemctl is-active --quiet virtqemud.socket 2>/dev/null; }; then
    installer_validation_item OK LIBVIRT 'libvirt daemon or virtqemud socket is active.'
  else
    installer_validation_item FAIL LIBVIRT 'libvirt daemon/socket is not active.' 'Review the KVM/libvirt installation step.'
  fi

  if [[ "${profile}" == sensor && "${SENSOR_NET_MODE:-nat}" == bridge ]]; then nat_mode=no; fi
  if [[ "${profile}" == sensor && "${nat_mode}" == no ]]; then
    installer_validation_interface host host-uplink
    installer_validation_interface data sensor-data
    installer_validation_interface br-data sensor-bridge
  else
    installer_validation_interface mgt management
    installer_validation_interface hostmgmt host-access no
    if [[ "${profile}" == dp ]]; then
      installer_validation_interface cltr0 cluster
    fi
  fi
  if [[ "${nat_mode}" == yes ]]; then
    installer_validation_interface virbr0 NAT-bridge
    if command -v virsh >/dev/null 2>&1 && virsh net-info default 2>/dev/null | grep -E >/dev/null 'Active:[[:space:]]*yes'; then
      installer_validation_item OK NAT 'Default libvirt NAT network is active.'
    else
      installer_validation_item FAIL NAT 'Default libvirt NAT network is missing or inactive.'
    fi
    local ip_forward
    ip_forward=$(sysctl -n net.ipv4.ip_forward 2>/dev/null) || ip_forward=''
    if [[ "${ip_forward}" == 1 ]]; then
      installer_validation_item OK FORWARD 'IPv4 packet forwarding is enabled.'
    else
      installer_validation_item FAIL FORWARD 'IPv4 packet forwarding is not enabled.' 'Review kernel networking tuning.'
    fi
  else
    installer_validation_item INFO NAT 'Bridge network mode selected; NAT checks do not apply.'
  fi
  if [[ "${profile}" == dp ]]; then
    local cluster_mode="${CLUSTER_NIC_TYPE:-BRIDGE}"
    if [[ "${cluster_mode}" == SRIOV ]]; then
      if [[ -d /sys/kernel/iommu_groups ]] && ls -A /sys/kernel/iommu_groups 2>/dev/null | grep >/dev/null .; then
        installer_validation_item OK IOMMU 'IOMMU groups are present for SR-IOV.'
      else
        installer_validation_item FAIL IOMMU 'No IOMMU groups found for SR-IOV deployment.'
      fi
    else
      installer_validation_item INFO IOMMU 'Cluster bridge mode; SR-IOV is not mandatory.'
    fi
  fi

  local ksm='' swap_count=''
  if [[ -r /sys/kernel/mm/ksm/run ]]; then
    ksm=$(cat /sys/kernel/mm/ksm/run 2>/dev/null) || ksm=''
    if [[ "${ksm}" == 0 ]]; then
      installer_validation_item OK KSM 'Kernel samepage merging is disabled.'
    else
      installer_validation_item WARN KSM 'Kernel samepage merging is not disabled.' 'Review kernel tuning.'
    fi
  else
    installer_validation_item INFO KSM 'Kernel KSM runtime flag is unavailable.'
  fi
  if command -v swapon >/dev/null 2>&1; then
    swap_count=$(swapon --noheadings --show=NAME 2>/dev/null | wc -l)
    if [[ "${swap_count}" =~ ^[[:space:]]*0$ ]]; then
      installer_validation_item OK SWAP 'Active swap devices: 0'
    else
      installer_validation_item WARN SWAP 'Swap is currently active.' 'Review optional swap disablement.'
    fi
  fi
  if command -v sysctl >/dev/null 2>&1; then
    local min_free
    min_free=$(sysctl -n vm.min_free_kbytes 2>/dev/null) || min_free=''
    if [[ "${min_free}" == 1048576 ]]; then
      installer_validation_item OK TUNING 'vm.min_free_kbytes matches the installer value.'
    else
      installer_validation_item WARN TUNING "vm.min_free_kbytes differs from installer target (actual: ${min_free:-unknown})."
    fi
  fi
  installer_validation_service ntpsec TIMESYNC no
  if [[ -x /etc/libvirt/hooks/qemu ]]; then
    installer_validation_item OK HOOK 'QEMU hook is executable.'
  else
    installer_validation_item WARN HOOK 'QEMU hook is missing or not executable.' 'Review the libvirt hooks step.'
  fi
  if [[ "${nat_mode}" == yes ]]; then
    if [[ -x /etc/libvirt/hooks/network ]]; then
      installer_validation_item OK NETWORK-HOOK 'libvirt network hook is executable.'
    else
      installer_validation_item WARN NETWORK-HOOK 'libvirt NAT network hook is missing or not executable.'
    fi
  fi

  root_source=$(findmnt -nr -o SOURCE / 2>/dev/null) || root_source=''
  root_vg=$(lvs --noheadings -o vg_name "${root_source}" 2>/dev/null | awk 'NF {print $1; exit}') || root_vg=''
  if [[ -z "${root_vg}" ]]; then
    installer_validation_item FAIL ROOT-VG 'Root filesystem LVM group could not be identified.' 'Do not assume the VG is ubuntu-vg; inspect the actual filesystem.'
  else
    installer_validation_item OK ROOT-VG "Detected root VG: ${root_vg}"
  fi

  case "${profile}" in
    dp)
      if [[ -n "${root_vg}" ]]; then
        installer_validation_mount /stellar/dl "${root_vg}/lv_dl_root" DL
        installer_validation_mount /stellar/da "${root_vg}/lv_da_root" DA
      fi
      dl_cpu="${DL_VCPUS:-42}"; dl_mem="${DL_MEMORY_GB:-136}"
      da_cpu="${DA_VCPUS:-46}"; da_mem="${DA_MEMORY_GB:-80}"
      if command -v dp_validate_resource_pair >/dev/null; then
        if dp_validate_resource_pair "$dl_cpu" "$da_cpu" "$dl_mem" "$da_mem" >/dev/null 2>&1; then
          installer_validation_item OK RESOURCE 'DP NUMA CPU and memory reserve policy verified.'
        else
          installer_validation_item FAIL RESOURCE 'DP resource plan exceeds NUMA or memory reserve constraints.'
        fi
      else
        installer_validation_host_resources dp "$dl_cpu" "$dl_mem" "$da_cpu" "$da_mem"
      fi
      local dl_name="${DL_HOSTNAME:-${DL_VM_NAME:-dl-master}}"
      local da_name="${DA_HOSTNAME:-${DA_VM_NAME:-da-master}}"
      installer_validation_vm "${dl_name}" "${dl_cpu}" "${dl_mem}" DL
      installer_validation_vm_disk_size "${dl_name}" DL "${DL_DISK_GB:-500}" /stellar/dl "${root_vg:+${root_vg}/lv_dl_root}"
      installer_validation_vm "${da_name}" "${da_cpu}" "${da_mem}" DA
      installer_validation_vm_disk_size "${da_name}" DA "${DA_DISK_GB:-500}" /stellar/da "${root_vg:+${root_vg}/lv_da_root}"
      local dp_span_mode=none
      if [[ "${CLUSTER_NIC_TYPE:-BRIDGE}" == SRIOV ]]; then dp_span_mode=sriov; fi
      installer_validation_vm_xml "${dl_name}" DL "${dp_span_mode}" "${CLTR0_NIC_PCI:-}"
      installer_validation_vm_xml "${da_name}" DA "${dp_span_mode}" "${CLTR0_NIC_PCI:-}"
      if command -v dp_verify_step12 >/dev/null; then
        if (DRY_RUN=0; dp_verify_step12 "$dl_name" "$da_name" "${CLUSTER_NIC_TYPE:-BRIDGE}" "${CLUSTER_BRIDGE_NAME:-br-cluster}" /sys read-only) >/dev/null 2>&1; then
          installer_validation_item OK DP-STEP12 'Exact live/persistent CPU, RAM, NUMA, NIC and data LV checks passed.'
        else
          installer_validation_item FAIL DP-STEP12 'Exact live/persistent DP topology does not match the configured policy.'
        fi
      fi
      version="${DP_VERSION:-}"
      if [[ ! "${version}" =~ ^[0-9]+([.][0-9]+){1,3}$ ]]; then
        installer_validation_item FAIL VERSION 'DP_VERSION is invalid or unset.'
      else
        script=virt_deploy_uvp_centos.sh
        image="aella-dataprocessor-${version}.qcow2"
        if dpkg --compare-versions "${version}" ge 6.5.0; then
          script=virt_deploy_uvp_ubuntu2404.sh
          image="aella-dataprocessor-ubuntu2404-${version}.qcow2"
        fi
        installer_validation_artifact DP "/stellar/dl/images/${script}" "/stellar/dl/images/${image}"
        installer_validation_artifact DA "/stellar/da/images/$script" "/stellar/da/images/$image"
        if command -v dp_validate_cdrom_sources >/dev/null; then
          local cdrom_result role vm
          for role in dl da; do
            if [[ "$role" == dl ]]; then vm=$dl_name; else vm=$da_name; fi
            if cdrom_result=$(dp_validate_cdrom_sources "$vm" "$role" "$version" 2>&1); then
              installer_validation_item OK "DP-${role^^}-CDROM" "$cdrom_result"
            else
              installer_validation_item WARN "DP-${role^^}-CDROM" "${cdrom_result:-Unable to verify Cloud-init media}" 'Review the required seed media; do not eject blindly.'
            fi
          done
        fi
      fi
      if command -v dp_boot_recovery_validation >/dev/null; then dp_boot_recovery_validation; fi
      if command -v dp_minio_validation >/dev/null; then
        dp_minio_validation
      else
        installer_validation_item INFO MINIO 'Optional MinIO validation is unavailable.'
      fi
      ;;
    aio-sensor)
      if [[ -n "${root_vg}" ]]; then
        installer_validation_mount /stellar/aio "${root_vg}/lv_aio_root" AIO
        installer_validation_mount /var/lib/libvirt/images/mds "${root_vg}/lv_sensor_root_mds" SENSOR
      fi
      aio_cpu="${AIO_VCPUS:-${AIO_VCPUS_PER_VM:-}}"; aio_mem="${AIO_MEMORY_GB:-}"
      sensor_cpu="${SENSOR_VCPUS:-${SENSOR_VCPUS_PER_VM:-}}"
      sensor_mem="${SENSOR_MEMORY_MB:-${SENSOR_MEMORY_MB_PER_VM:-}}"
      if [[ "${sensor_mem}" =~ ^[1-9][0-9]*$ ]]; then
        sensor_mem=$(((sensor_mem + 1023) / 1024))
      else sensor_mem=''; fi
      installer_validation_host_resources aio-sensor "${aio_cpu}" "${aio_mem}" "${sensor_cpu}" "${sensor_mem}"
      installer_validation_vm "${AIO_HOSTNAME:-aio}" "${aio_cpu}" "${aio_mem}" AIO
      installer_validation_vm_disk_size "${AIO_HOSTNAME:-aio}" AIO "${AIO_DISK_GB:-}" /stellar/aio "${root_vg:+${root_vg}/lv_aio_root}"
      installer_validation_vm mds "${sensor_cpu}" "${sensor_mem}" SENSOR
      installer_validation_vm_disk_size mds SENSOR "${SENSOR_DISK_SIZE_GB:-}" /var/lib/libvirt/images/mds "${root_vg:+${root_vg}/lv_sensor_root_mds}"
      installer_validation_vm_xml "${AIO_HOSTNAME:-aio}" AIO none
      installer_validation_vm_xml mds SENSOR "${SPAN_ATTACH_MODE:-pci}" "${SENSOR_SPAN_VF_PCIS_MDS:-${SENSOR_SPAN_VF_PCIS:-}}"
      if command -v virsh >/dev/null 2>&1 && virsh dominfo "${AIO_HOSTNAME:-aio}" >/dev/null 2>&1; then installer_validation_numa "${AIO_HOSTNAME:-aio}" AIO 0; fi
      if command -v virsh >/dev/null 2>&1 && virsh dominfo mds >/dev/null 2>&1; then installer_validation_numa mds SENSOR 1; fi
      version="${AIO_VERSION:-${DP_VERSION:-}}"
      if [[ "${version}" =~ ^[0-9]+([.][0-9]+){1,3}$ ]]; then
        installer_validation_artifact AIO /stellar/aio/images/virt_deploy_uvp_centos.sh "/stellar/aio/images/aella-dataprocessor-${version}.qcow2"
      else
        installer_validation_item FAIL VERSION 'AIO_VERSION is invalid or unset.'
      fi
      version="${SENSOR_VERSION:-}"
      if [[ "${version}" =~ ^[0-9]+([.][0-9]+){1,3}$ ]]; then
        installer_validation_artifact SENSOR /var/lib/libvirt/images/mds/images/virt_deploy_modular_ds.sh "/var/lib/libvirt/images/mds/images/aella-modular-ds-${version}.qcow2"
      else
        installer_validation_item FAIL SENSOR-VERSION 'SENSOR_VERSION is invalid or unset.'
      fi
      ;;
    sensor)
      if [[ -n "${root_vg}" ]]; then
        installer_validation_mount /var/lib/libvirt/images/mds "${root_vg}/lv_sensor_root" SENSOR
      fi
      sensor_cpu="${SENSOR_VCPUS:-}"
      sensor_mem="${SENSOR_MEMORY_MB:-}"
      if [[ "${sensor_mem}" =~ ^[1-9][0-9]*$ ]]; then
        sensor_mem=$(((sensor_mem + 1023) / 1024))
      else sensor_mem=''; fi
      installer_validation_host_resources sensor "${sensor_cpu}" "${sensor_mem}"
      installer_validation_vm mds "${sensor_cpu}" "${sensor_mem}" SENSOR
      installer_validation_vm_disk_size mds SENSOR "${SENSOR_DISK_SIZE_GB:-}" /var/lib/libvirt/images/mds "${root_vg:+${root_vg}/lv_sensor_root}"
      installer_validation_vm_xml mds SENSOR "${SPAN_ATTACH_MODE:-pci}" "${SENSOR_SPAN_VF_PCIS:-}"
      version="${SENSOR_VERSION:-}"
      if [[ "${version}" =~ ^[0-9]+([.][0-9]+){1,3}$ ]]; then
        installer_validation_artifact SENSOR /var/lib/libvirt/images/mds/images/virt_deploy_modular_ds.sh "/var/lib/libvirt/images/mds/images/aella-modular-ds-${version}.qcow2"
      else
        installer_validation_item FAIL SENSOR-VERSION 'SENSOR_VERSION is invalid or unset.'
      fi
      ;;
  esac

  if [[ -x /opt/dp_cli_venv/bin/python ]] &&
     { [[ -x /usr/local/bin/aella_cli ]] || [[ "$profile" == dp && -x /usr/bin/aella_cli ]]; }; then
    installer_validation_item OK CLI 'DP Appliance CLI entry point and virtual environment are present.'
  else
    installer_validation_item FAIL CLI 'DP Appliance CLI installation is incomplete.' 'Review the CLI installation step.'
  fi
}

build_validation_summary() {
  local report="$1" ok=0 warn=0 fail=0 info=0 state
  [[ -r "${report}" ]] || { printf '[FAIL] Validation report unavailable.\n'; return 1; }
  ok=$(awk '/^\[OK\]/ {n++} END {print n+0}' "${report}")
  warn=$(awk '/^\[WARN\]/ {n++} END {print n+0}' "${report}")
  fail=$(awk '/^\[FAIL\]/ {n++} END {print n+0}' "${report}")
  info=$(awk '/^\[INFO\]/ {n++} END {print n+0}' "${report}")
  state=PASS
  (( fail > 0 )) && state=FAIL
  if (( fail == 0 && warn > 0 )); then state=WARN; fi
  printf 'Full Configuration Validation\n'
  printf 'Overall status: [%s]\n' "${state}"
  printf 'Checks: OK=%s  WARN=%s  FAIL=%s  INFO=%s\n\n' "${ok}" "${warn}" "${fail}" "${info}"
  if (( fail > 0 )); then
    printf 'Blocking checks must be corrected before considering the installation valid.\n'
  elif (( warn > 0 )); then
    printf 'No blocking checks failed, but warnings need review.\n'
  else
    printf 'All required checks completed successfully.\n'
  fi
  printf '\nIssues and recommended actions:\n'
  if (( fail + warn == 0 )); then
    printf 'No failures or warnings detected.\n'
  else
    awk '/^\[(FAIL|WARN)\]/ { print; show=1; next }
         /^       Action:/ && show {print; next}
         {show=0}' "${report}"
  fi
  printf '\nChoose Yes to view all detailed checks, or No to return to the main menu.\n'
}

menu_full_validation() {
  local profile="${INSTALLER_PROFILE:-}" report_file summary_file rc=0
  report_file=$(mktemp /tmp/xdr-validation-detail.XXXXXXXX) || return 1
  summary_file=$(mktemp /tmp/xdr-validation-summary.XXXXXXXX) || {
    rm -f -- "${report_file}"
    return 1
  }
  # No load_config, load_state, host mutation or shell option toggling is permitted.
  if ! installer_validation_report "${profile}" > "${report_file}"; then
    printf '[FAIL] Validation engine failed unexpectedly.\n' >> "${report_file}"
  fi
  if ! build_validation_summary "${report_file}" > "${summary_file}"; then
    rm -f -- "${report_file}" "${summary_file}"
    return 1
  fi
  show_textbox 'Full Configuration Validation Summary' "${summary_file}" || true
  if whiptail_yesno 'View Detailed Log' "$(center_message 'Do you want to view the detailed validation log?\n\nThis will show all command outputs and detailed information.')"; then
    # The original pager alters errexit internally. Isolate it so the menu
    # can return without changing its caller's shell options.
    if [[ "$profile" == dp ]]; then
      (show_paged 'Full Configuration Validation Results (Detailed Log)' "${report_file}") || true
    else
      (show_paged 'Full Configuration Validation Results (Detailed Log)' "${report_file}" no-clear) || true
    fi
  fi
  rm -f -- "${report_file}" "${summary_file}"
  if [[ "$profile" == dp ]]; then
    whiptail_msgbox 'Validation Completed' 'Full configuration validation has completed.\n\nYou are now returning to the main menu.\n\n(This is not a script exit.)' 14 75 || true
  fi
  return 0
}
# END GENERATED INSTALLER VALIDATION

# Calculate whiptail menu dimensions dynamically

# Calculate whiptail dialog dimensions for simple dialogs (msgbox, yesno, inputbox, etc.)

# Center-align message text by adding empty lines

# Center-align menu by calculating proper spacing based on terminal height

# Wrapper function for whiptail msgbox with dynamic sizing, centering, and ESC handling

# Wrapper function for whiptail yesno with dynamic sizing, centering, and ESC handling

# Wrapper function for whiptail inputbox with dynamic sizing, centering, and ESC handling

# Wrapper function for whiptail passwordbox with dynamic sizing, centering, and ESC handling

# Shared whiptail textbox helper (scrollable)

#######################################
# View long output via less (color + safe for set -e / set -u)
# Usage:
#   1) Pass only content          : show_paged "$big_message"
#   2) Pass title and file path   : show_paged "Title" "/path/to/file"
#######################################
show_paged() {
  local title file tmpfile no_clear

  # ANSI color definitions
  local RED="\033[1;31m"
  local GREEN="\033[1;32m"
  local BLUE="\033[1;34m"
  local CYAN="\033[1;36m"
  local YELLOW="\033[1;33m"
  local RESET="\033[0m"

  # --- Argument handling (safe with set -u) ---
  no_clear="0"
  if [[ $# -eq 1 ]]; then
    # Single argument: content string only
    title="XDR Installer info"
    tmpfile=$(mktemp)
    printf "%s\n" "$1" > "$tmpfile"
    file="$tmpfile"
  elif [[ $# -ge 2 ]]; then
    # Two or more args: 1 = title, 2 = file path
    title="$1"
    file="$2"
    if [[ "${3:-}" == "no-clear" ]]; then
      no_clear="1"
    fi
  else
    echo "show_paged: no content provided" >&2
    return 1
  fi

  if [[ "${no_clear}" -eq 0 ]]; then
    clear
  fi
  echo -e "${CYAN}============================================================${RESET}"
  echo -e "  ${YELLOW}${title}${RESET}"
  echo -e "${CYAN}============================================================${RESET}"
  echo
  echo -e "${GREEN}※ Space/↓: next page, ↑: previous, q: quit${RESET}"
  echo

  # --- Protect less: avoid set -e bailouts here ---
  set +e
  less -R "${file}"
  local rc=$?
  set -e
  # ----------------------------------------------------

  # In single-arg mode we created tmpfile; remove if present
  [[ -n "${tmpfile:-}" ]] && rm -f "$tmpfile"

  # Always treat as success regardless of less return code
  return 0
}



#######################################
# Common utility functions
#######################################


# Run command in DRY_RUN-aware mode


append_fstab_if_missing() {
  local line="$1"
  local mount_point="$2"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    if grep -qE "[[:space:]]${mount_point}[[:space:]]" /etc/fstab 2>/dev/null; then
      log "[DRY-RUN] remove existing /etc/fstab entries for: ${mount_point}"
    fi
    log "[DRY-RUN] add the following line to /etc/fstab: ${line}"
  else
    if grep -qE "[[:space:]]${mount_point}[[:space:]]" /etc/fstab 2>/dev/null; then
      local esc_mount_point="${mount_point//\//\\/}"
      sed -i "/[[:space:]]${esc_mount_point}[[:space:]]/d" /etc/fstab
      log "Removed existing /etc/fstab entries for: ${mount_point}"
    fi
    echo "${line}" >> /etc/fstab
    log "Added entry to /etc/fstab: ${line}"
  fi
}

#######################################
# Bridge runtime creation/UP guarantee (NO-CARRIER allowed)
# Purpose: Ensure bridge exists and is admin UP for VM attach
#          NO-CARRIER (operstate DOWN) is acceptable and not a failure condition
#######################################
ensure_bridge_up_no_carrier_ok() {
  local bridge_name="$1"
  local phys_nic="$2"
  local _DRY="${DRY_RUN:-0}"

  log "[Bridge Ensure] Ensuring bridge ${bridge_name} is ready for VM attach (NO-CARRIER allowed)"

  # 1) Check bridge existence and create
  if ! ip link show dev "${bridge_name}" >/dev/null 2>&1; then
    log "[Bridge Ensure] Bridge ${bridge_name} does not exist, creating it"
    if [[ "${_DRY}" -eq 1 ]]; then
      log "[DRY-RUN] ip link add name ${bridge_name} type bridge"
    else
      ip link add name "${bridge_name}" type bridge 2>/dev/null || {
        log "[ERROR] Failed to create bridge ${bridge_name}"
        return 1
      }
      log "[Bridge Ensure] Bridge ${bridge_name} created"
    fi
  else
    log "[Bridge Ensure] Bridge ${bridge_name} already exists"
  fi

  # 2) Ensure bridge admin UP
  if [[ "${_DRY}" -eq 1 ]]; then
    log "[DRY-RUN] ip link set dev ${bridge_name} up"
  else
    ip link set dev "${bridge_name}" up 2>/dev/null || {
      log "[ERROR] Failed to set bridge ${bridge_name} admin UP"
      return 1
    }
    log "[Bridge Ensure] Bridge ${bridge_name} set to admin UP"
  fi

  # 3) Physical NIC admin UP (bring up before enslave)
  if [[ -n "${phys_nic}" ]]; then
    if ip link show dev "${phys_nic}" >/dev/null 2>&1; then
      if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] ip link set dev ${phys_nic} up"
      else
        ip link set dev "${phys_nic}" up 2>/dev/null || true
        log "[Bridge Ensure] Physical NIC ${phys_nic} set to admin UP"
      fi

      # 4) Enslave physical NIC to bridge (set master)
      local current_master
      current_master="$(ip link show dev "${phys_nic}" 2>/dev/null | grep -oP 'master \K\w+' || echo "")"
      if [[ "${current_master}" != "${bridge_name}" ]]; then
        if [[ "${_DRY}" -eq 1 ]]; then
          log "[DRY-RUN] ip link set dev ${phys_nic} master ${bridge_name}"
        else
          ip link set dev "${phys_nic}" master "${bridge_name}" 2>/dev/null || {
            log "[WARN] Failed to enslave ${phys_nic} to ${bridge_name}, but continuing"
          }
          log "[Bridge Ensure] Physical NIC ${phys_nic} enslaved to bridge ${bridge_name}"
        fi
      else
        log "[Bridge Ensure] Physical NIC ${phys_nic} is already enslaved to ${bridge_name}"
      fi
    else
      log "[WARN] Physical NIC ${phys_nic} does not exist, skipping enslave"
    fi
  fi

  # 5) Disable STP/forward_delay (same as Sensor-Installer)
  if [[ "${_DRY}" -eq 1 ]]; then
    log "[DRY-RUN] echo 0 > /sys/class/net/${bridge_name}/bridge/stp_state"
    log "[DRY-RUN] echo 0 > /sys/class/net/${bridge_name}/bridge/forward_delay"
  else
    if [[ -f "/sys/class/net/${bridge_name}/bridge/stp_state" ]]; then
      echo 0 > "/sys/class/net/${bridge_name}/bridge/stp_state" 2>/dev/null || true
      log "[Bridge Ensure] Bridge ${bridge_name} STP disabled"
    fi
    if [[ -f "/sys/class/net/${bridge_name}/bridge/forward_delay" ]]; then
      echo 0 > "/sys/class/net/${bridge_name}/bridge/forward_delay" 2>/dev/null || true
      log "[Bridge Ensure] Bridge ${bridge_name} forward_delay set to 0"
    fi
  fi

  # 6) Final admin UP check (operstate not enforced)
  if [[ "${_DRY}" -eq 0 ]]; then
    if ! ip -o link show dev "${bridge_name}" 2>/dev/null | grep -q "<.*UP.*>"; then
      log "[ERROR] Bridge ${bridge_name} exists but cannot be set ADMIN-UP"
      return 1
    fi
  fi

  # 7) Check operstate (log only, not a failure condition)
  if [[ "${_DRY}" -eq 0 ]]; then
    local operstate
    operstate="$(cat /sys/class/net/${bridge_name}/operstate 2>/dev/null || echo unknown)"
    local admin_flags
    admin_flags="$(ip -o link show dev "${bridge_name}" 2>/dev/null | grep -o '<.*>' || echo 'unknown')"

    if [[ "${operstate}" != "up" ]]; then
      log "[WARN] Bridge ${bridge_name} operstate=${operstate} (NO-CARRIER is acceptable for VM attach)"
    else
      log "[Bridge Ensure] Bridge ${bridge_name} operstate=up"
    fi

    log "[Bridge Ensure] Bridge ${bridge_name} - exists: yes, admin flags: ${admin_flags}, operstate: ${operstate} (acceptable)"
  fi

  log "[Bridge Ensure] Bridge ${bridge_name} is ready for VM attach"
  return 0
}


#######################################
# Config management (CONFIG_FILE)
#######################################

# CONFIG_FILE is already defined above
# Example: CONFIG_FILE="${STATE_DIR}/xdr-installer.conf"

dp_expand_cpu_list() {
    local input="$1" part first last i
    local -a parts=()
    [[ "$input" =~ ^(0|[1-9][0-9]*)(-(0|[1-9][0-9]*))?(,(0|[1-9][0-9]*)(-(0|[1-9][0-9]*))?)*$ ]] || return 1
    IFS=, read -r -a parts <<< "$input"
    for part in "${parts[@]}"; do
        first=${part%%-*}; last=${part##*-}
        [[ ${#first} -le 6 && ${#last} -le 6 ]] || return 1
        (( first <= last && last <= 262143 )) || return 1
        for (( i=first; i<=last; i++ )); do printf '%s\n' "$i"; done
    done
}

dp_numa_cpu_plan() {
    local sys="${1:-/sys/devices/system}" requested_dl="${2:-}" requested_da="${3:-}"
    local expanded id sib c node reserve count valid n max_dl max_da dl_count da_count
    local -a n0=() n1=() host=() dl=() da=() group=() eligible0=() eligible1=() ids=()
    local -A online=() membership=() reserved=() seen=() group_seen=()
    for c in "$sys/cpu/online" "$sys/node/node0/cpulist" "$sys/node/node1/cpulist"; do
        [[ -r "$c" ]] || { printf 'Missing CPU topology: %s\n' "$c" >&2; return 1; }
    done
    expanded=$(dp_expand_cpu_list "$(<"$sys/cpu/online")") || return 1
    while IFS= read -r id; do online["$id"]=1; done <<< "$expanded"
    for node in 0 1; do
        expanded=$(dp_expand_cpu_list "$(<"$sys/node/node$node/cpulist")") || return 1
        while IFS= read -r id; do
            [[ ${online[$id]+x} ]] || continue
            [[ ! ${membership[$id]+x} ]] || { printf 'Overlapping NUMA CPU IDs\n' >&2; return 1; }
            membership["$id"]=$node
            if (( node == 0 )); then n0+=("$id"); else n1+=("$id"); fi
        done <<< "$expanded"
    done
    ((${#n0[@]} > 6 && ${#n1[@]} > 2)) || { printf 'Insufficient online CPUs for NUMA 0/1 host reserve 6/2\n' >&2; return 1; }
    mapfile -t n0 < <(printf '%s\n' "${n0[@]}" | sort -n)
    mapfile -t n1 < <(printf '%s\n' "${n1[@]}" | sort -n)
    for node in 0 1; do
        if (( node == 0 )); then ids=("${n0[@]}"); reserve=6; else ids=("${n1[@]}"); reserve=2; fi
        count=0
        for id in "${ids[@]}"; do
            [[ ! ${seen[$id]+x} ]] || continue
            c="$sys/cpu/cpu$id/topology/thread_siblings_list"
            [[ -r "$c" ]] || { printf 'Missing SMT topology: %s\n' "$c" >&2; return 1; }
            expanded=$(dp_expand_cpu_list "$(<"$c")") || return 1
            group=(); group_seen=(); valid=0
            while IFS= read -r sib; do
                [[ ${online[$sib]+x} ]] || continue
                [[ ${membership[$sib]:-missing} == "$node" && ! ${seen[$sib]+x} ]] || { printf 'Inconsistent NUMA/SMT topology\n' >&2; return 1; }
                [[ ! ${group_seen[$sib]+x} ]] || continue
                group_seen["$sib"]=1; group+=("$sib")
                [[ "$sib" != "$id" ]] || valid=1
            done <<< "$expanded"
            (( valid )) || return 1
            for sib in "${group[@]}"; do seen["$sib"]=1; done
            if (( count + ${#group[@]} <= reserve )); then
                for sib in "${group[@]}"; do host+=("$sib"); reserved["$sib"]=1; done
                count=$((count+${#group[@]}))
            fi
            (( count != reserve )) || break
        done
        (( count == reserve )) || { printf 'Cannot reserve %s logical CPUs in NUMA %s without splitting SMT siblings\n' "$reserve" "$node" >&2; return 1; }
    done
    for id in "${n0[@]}"; do [[ ${reserved[$id]+x} ]] || eligible0+=("$id"); done
    for id in "${n1[@]}"; do [[ ${reserved[$id]+x} ]] || eligible1+=("$id"); done
    max_dl=${#eligible0[@]}; max_da=${#eligible1[@]}
    dl_count=${requested_dl:-$max_dl}; da_count=${requested_da:-$max_da}
    for c in "$dl_count" "$da_count"; do
        [[ "$c" =~ ^[1-9][0-9]{0,5}$ ]] || { printf 'Invalid vCPU override\n' >&2; return 1; }
    done
    (( dl_count <= max_dl && da_count <= max_da )) || { printf 'vCPU override exceeds NUMA capacity or host reserve (6/2)\n' >&2; return 1; }
    dl=("${eligible0[@]:0:dl_count}"); da=("${eligible1[@]:0:da_count}")
    printf 'HOST_CPU_IDS=%s\n' "$(IFS=,; echo "${host[*]}")"
    printf 'DL_VCPUS=%s\nDL_CPU_IDS=%s\n' "$dl_count" "$(IFS=,; echo "${dl[*]}")"
    printf 'DA_VCPUS=%s\nDA_CPU_IDS=%s\n' "$da_count" "$(IFS=,; echo "${da[*]}")"
}

# BEGIN DP hardware compatibility helpers (standalone installer)
dp_host_preflight() {
  local release_file="${1:-/etc/os-release}" cpu_file="${2:-/proc/cpuinfo}"
  local id version
  id=$(awk -F= '$1=="ID" {gsub(/"/,"",$2); print $2}' "$release_file") || return 1
  version=$(awk -F= '$1=="VERSION_ID" {gsub(/"/,"",$2); print $2}' "$release_file") || return 1
  [[ "$id" == ubuntu && "$version" == 24.04 ]] || { log '[ERROR] Ubuntu 24.04 LTS is required.'; return 1; }
  grep -Eq '^vendor_id[[:space:]]*:[[:space:]]*GenuineIntel$' "$cpu_file" || { log '[ERROR] An Intel CPU host is required.'; return 1; }
}

# RAM is counted in whole usable GiB, with no rounding up of host capacity.
# NUMA interleave in STEP 12 is confined to nodes 0 and 1; exclude other nodes.
dp_memory_total_gib() {
  local sys="${1:-/sys/devices/system}" m0 m1 total physical
  m0=$(awk '/MemTotal:/ {print $4; exit}' "$sys/node/node0/meminfo") || return 1
  m1=$(awk '/MemTotal:/ {print $4; exit}' "$sys/node/node1/meminfo") || return 1
  [[ "$m0" =~ ^[1-9][0-9]{0,11}$ && "$m1" =~ ^[1-9][0-9]{0,11}$ ]] || return 1
  total=$(((m0+m1)/1048576))
  if [[ "$sys" == /sys/devices/system ]]; then
    physical=$(awk '$1=="MemTotal:" {print int($2/1048576); exit}' /proc/meminfo) || return 1
    [[ "$physical" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
    (( total <= physical )) || total=$physical
  fi
  printf '%s\n' "$total"
}

# DMI reports installed DIMM capacity; MemTotal alone cannot identify a SKU.
# Unknown/unavailable DMI uses the manual, balanced suggestion, not a guessed SKU.
dp_installed_memory_gib() {
  local total
  total=$(LC_ALL=C dmidecode -t 17 2>/dev/null | awk '/^[[:space:]]+Size: [0-9]+ (GB|MB|TB)$/ {v=$2; if($3=="MB")v/=1024; if($3=="TB")v*=1024; sum+=v; n++} END{if(n && sum==int(sum)) printf "%d\n",sum; else exit 1}') || return 1
  [[ "$total" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  printf '%s\n' "$total"
}

# Installer allocation floor, not a claim of vendor minimum requirements.
dp_da_minimum_gib() {
  printf '84\n'
}

dp_memory_plan() {
  local total="$1" da="${2:-}" dl="${3:-}" installed="${4:-0}" budget profile max_dl min_da
  [[ "$total" =~ ^[1-9][0-9]{0,5}$ && "$installed" =~ ^(0|[1-9][0-9]{0,5})$ ]] || return 1
  budget=$((total-20))
  min_da=$(dp_da_minimum_gib "$installed")
  ((budget > min_da)) || return 1
  case "$installed" in
    256) profile=256; da=${da:-84};;
    512) profile=512; da=${da:-220};;
    *) profile=MANUAL; da=${da:-$((budget/2))};;
  esac
  [[ "$da" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  ((da >= min_da && budget > da)) || return 1
  max_dl=$((budget-da))
  if [[ -z "$dl" ]]; then
    if [[ "$profile" == 512 ]]; then
      dl=220
      ((dl <= max_dl)) || dl=$max_dl
    else
      dl=$max_dl
    fi
  fi
  [[ "$dl" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  ((dl+da <= budget)) || return 1
  printf 'TOTAL_MEMORY_GB=%s\nINSTALLED_MEMORY_GB=%s\nRAM_PROFILE=%s\nDL_MEMORY_GB=%s\nDA_MEMORY_GB=%s\nRAM_BUDGET_GB=%s\nHOST_RESERVE_GB=%s\n' "$total" "$installed" "$profile" "$dl" "$da" "$budget" "$((total-dl-da))"
}

dp_resource_recommendations() {
  local sys="${1:-/sys/devices/system}" plan total memory installed="${2:-}"
  plan=$(dp_numa_cpu_plan "$sys") || return 1
  total=$(dp_memory_total_gib "$sys") || return 1
  if [[ -z "$installed" ]]; then installed=$(dp_installed_memory_gib) || installed=0; fi
  memory=$(dp_memory_plan "$total" "" "" "$installed") || { log '[ERROR] Insufficient RAM for the selected profile and host reserve.' >&2; return 1; }
  printf '%s\n%s\n' "$plan" "$memory"
}

dp_plan_value() { awk -F= -v key="$2" '$1==key {print $2; exit}' <<< "$1"; }

dp_validate_resource_pair() {
  local dc="$1" ac="$2" dm="$3" am="$4" sys="${5:-/sys/devices/system}" total v installed="${6:-}"
  for v in "$dc" "$ac" "$dm" "$am"; do
    [[ "$v" =~ ^[1-9][0-9]{0,5}$ ]] || { log '[ERROR] CPU and RAM must be positive integers.'; return 1; }
  done
  dp_numa_cpu_plan "$sys" "$dc" "$ac" >/dev/null || return 1
  total=$(dp_memory_total_gib "$sys") || return 1
  if [[ -z "$installed" ]]; then installed=$(dp_installed_memory_gib) || installed=0; fi
  dp_memory_plan "$total" "$am" "$dm" "$installed" >/dev/null || { log "[ERROR] Invalid RAM plan: DA >= $(dp_da_minimum_gib "$installed") GiB and DL+DA <= $((total-20)) GiB (host reserve >= 20 GiB)."; return 1; }
}

dp_apply_resource_defaults() {
  local plan memory total installed
  if plan=$(dp_resource_recommendations 2>/dev/null); then
    local max_dl max_da
    max_dl=$(dp_plan_value "$plan" DL_VCPUS); max_da=$(dp_plan_value "$plan" DA_VCPUS)
    : "${DL_VCPUS:=$max_dl}"
    : "${DA_VCPUS:=$max_da}"
    : "${DA_MEMORY_GB:=$(dp_plan_value "$plan" DA_MEMORY_GB)}"
    total=$(dp_plan_value "$plan" TOTAL_MEMORY_GB)
    installed=$(dp_plan_value "$plan" INSTALLED_MEMORY_GB)
    if memory=$(dp_memory_plan "$total" "$DA_MEMORY_GB" "" "$installed"); then
      : "${DL_MEMORY_GB:=$(dp_plan_value "$memory" DL_MEMORY_GB)}"
    fi
  fi
  # Keep the menu usable on unsupported hosts; deployment preflight rejects zero/invalid values.
  : "${DL_VCPUS:=0}"; : "${DA_VCPUS:=0}"; : "${DL_MEMORY_GB:=0}"; : "${DA_MEMORY_GB:=0}"
  : "${DP_RAM_POLICY_REV:=0}"
}

# Read the peer VM's maximum configured/live allocation, not its current resident RSS.
# Existing deployments must never be silently resized to make a new allocation fit.
dp_vm_resources() {
  local vm="$1"
  python3 - "$vm" <<'PYRES'
import subprocess, sys, xml.etree.ElementTree as E
try:
    cpus, memory = [], []
    units={'b':1,'byte':1,'bytes':1,'kib':1024,'mib':1024**2,'gib':1024**3,'tib':1024**4,'kb':1000,'mb':1000**2,'gb':1000**3,'tb':1000**4,'k':1024,'m':1024**2,'g':1024**3,'t':1024**4}
    for extra in (['--inactive'], []):
        root=E.fromstring(subprocess.check_output(['virsh','dumpxml',sys.argv[1]]+extra,text=True))
        v=root.find('vcpu'); m=root.find('memory')
        cpus.append(int(v.text)); memory.append(int(m.text)*units[m.get('unit','KiB').lower()])
    if min(cpus)<=0 or min(memory)<=0: raise ValueError('invalid resource data')
    print('PEER_CPU='+str(max(cpus)))
    print('PEER_RAM_GIB='+str((max(memory)+1024**3-1)//1024**3))
except (subprocess.CalledProcessError, OSError, E.ParseError, ValueError, AttributeError, KeyError) as exc:
    print('Cannot verify VM resources: '+str(exc), file=sys.stderr); sys.exit(1)
PYRES
}

dp_peer_resources() {
  local role="$1" prefix names vm found=''
  case "$role" in DL) prefix=da-;; DA) prefix=dl-;; *) return 1;; esac
  names=$(virsh list --all --name) || return 1
  while IFS= read -r vm; do
    [[ "$vm" == "$prefix"* ]] || continue
    [[ -z "$found" && "$vm" =~ ^(dl|da)-[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || return 1
    found="$vm"
  done <<< "$names"
  printf 'PEER_NAME=%s\n' "$found"
  [[ -z "$found" ]] || dp_vm_resources "$found" || return 1
}

# STEP 10 requests DL RAM only. Reserve DA's policy floor automatically.
# STEP 11 requests DA RAM only, constrained by the actual deployed DL.
dp_prompt_deploy_memory() {
  local role="$1" total budget peer='' peer_name='' peer_ram answer installed base min_da effective_dl
  local dl_default da_default max_dl max_da reserve
  total=$(dp_memory_total_gib) || return 1
  budget=$((total-20))
  installed=$(dp_installed_memory_gib) || installed=0
  base=$(dp_memory_plan "$total" "" "" "$installed") || { log '[ERROR] Host does not meet minimum RAM policy.'; return 1; }
  min_da=$(dp_da_minimum_gib "$installed") || return 1
  if [[ "${DRY_RUN:-0}" != 1 ]]; then
    peer=$(dp_peer_resources "$role") || return 1
    peer_name=$(dp_plan_value "$peer" PEER_NAME)
  fi
  # Use the peer's actual allocation for validation, not to overwrite its saved settings.
  DP_DEPLOY_PEER_SNAPSHOT="$peer"
  peer_ram=$(dp_plan_value "$peer" PEER_RAM_GIB)
  if [[ "$role" == DL ]]; then
    reserve=$min_da
    if [[ -n "$peer_name" ]]; then
      [[ "$peer_ram" =~ ^[1-9][0-9]{0,5}$ ]] && ((peer_ram >= min_da)) || return 1
      reserve=$peer_ram
    fi
    max_dl=$((budget-reserve))
    ((max_dl >= 1)) || return 1
    dl_default=$(dp_plan_value "$base" DL_MEMORY_GB)
    if [[ "${DL_MEMORY_GB:-}" =~ ^[1-9][0-9]{0,5}$ ]] && ((DL_MEMORY_GB <= max_dl)); then
      dl_default=$DL_MEMORY_GB
    fi
    ((dl_default <= max_dl)) || dl_default=$max_dl
    while :; do
      answer=$(whiptail_inputbox 'STEP 10 - DL Memory Configuration' "Configure DL-master RAM only. Usable RAM: $total GiB. Host reserve: at least 20 GiB. DA protected: $reserve GiB (configured in STEP 11). Enter DL RAM: 1-$max_dl GiB. Recommended: $dl_default GiB." "$dl_default" 14 80) || return 2
      if [[ "$answer" =~ ^[1-9][0-9]{0,5}$ ]] && ((answer <= max_dl)); then break; fi
      whiptail_msgbox 'STEP 10 - Invalid DL RAM' "Enter an integer from 1 to $max_dl GiB. At least $reserve GiB for DA and 20 GiB for the KVM host must remain." 12 80
    done
    DL_MEMORY_GB="$answer"
    dp_memory_plan "$total" "$reserve" "$DL_MEMORY_GB" "$installed" >/dev/null || return 1
  elif [[ "$role" == DA ]]; then
    effective_dl="${peer_ram:-${DL_MEMORY_GB:-}}"
    [[ "$effective_dl" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
    max_da=$((budget-effective_dl))
    ((max_da >= min_da)) || { log "[ERROR] Existing/planned DL leaves less than $min_da GiB for DA. Reduce DL allocation before deploying DA."; return 1; }
    da_default=$(dp_plan_value "$base" DA_MEMORY_GB)
    if [[ "${DA_MEMORY_GB:-}" =~ ^[1-9][0-9]{0,5}$ ]] && ((DA_MEMORY_GB >= min_da && DA_MEMORY_GB <= max_da)); then
      da_default=$DA_MEMORY_GB
    fi
    ((da_default <= max_da)) || da_default=$max_da
    while :; do
      answer=$(whiptail_inputbox 'STEP 11 - DA Memory Configuration' "Configure DA-master RAM only. DL allocated: $effective_dl GiB. Host reserve: at least 20 GiB. Enter DA RAM: $min_da-$max_da GiB. Recommended: $da_default GiB." "$da_default" 14 80) || return 2
      if [[ "$answer" =~ ^[1-9][0-9]{0,5}$ ]] && ((answer >= min_da && answer <= max_da)); then break; fi
      whiptail_msgbox 'STEP 11 - Invalid DA RAM' "Enter an integer from $min_da to $max_da GiB. At least 20 GiB must remain for the KVM host." 12 80
    done
    DA_MEMORY_GB="$answer"
    dp_memory_plan "$total" "$DA_MEMORY_GB" "$effective_dl" "$installed" >/dev/null || return 1
  else return 1
  fi
  DP_RAM_POLICY_REV=2
}

# Re-read the opposite role before each deployment preflight; fail if it has
# changed since the user's allocation prompt rather than overcommitting RAM.
dp_validate_deploy_peer() {
  local role="$1" peer='' name cpu ram installed
  local dc="$DL_VCPUS" ac="$DA_VCPUS" dm="$DL_MEMORY_GB" am="$DA_MEMORY_GB"
  if [[ "${DRY_RUN:-0}" != 1 ]]; then
    peer=$(dp_peer_resources "$role") || return 1
    [[ "$peer" == "${DP_DEPLOY_PEER_SNAPSHOT:-}" ]] || { log '[ERROR] Peer VM allocation changed; rerun the resource selection.'; return 1; }
    name=$(dp_plan_value "$peer" PEER_NAME)
  else
    name=''
  fi
  if [[ -n "$name" ]]; then
    cpu=$(dp_plan_value "$peer" PEER_CPU); ram=$(dp_plan_value "$peer" PEER_RAM_GIB)
    if [[ "$role" == DL ]]; then ac="$cpu"; am="$ram"; else dc="$cpu"; dm="$ram"; fi
  elif [[ "$role" == DL ]]; then
    installed=$(dp_installed_memory_gib) || installed=0
    am=$(dp_da_minimum_gib "$installed") || return 1
  fi
  dp_validate_resource_pair "$dc" "$ac" "$dm" "$am" || return 1
  if [[ "${DRY_RUN:-0}" != 1 ]]; then
    local active vm res extra_cpu=0 extra_ram=0 total_cpu total_ram
    active=$(virsh list --name) || return 1
    while IFS= read -r vm; do
      [[ -n "$vm" ]] || continue
      case "$vm" in dl-*|da-*) continue;; esac
      res=$(dp_vm_resources "$vm") || return 1
      extra_cpu=$((extra_cpu+$(dp_plan_value "$res" PEER_CPU)))
      extra_ram=$((extra_ram+$(dp_plan_value "$res" PEER_RAM_GIB)))
    done <<< "$active"
    if ((extra_cpu || extra_ram)); then
      total_cpu=$(getconf _NPROCESSORS_ONLN) || return 1
      total_ram=$(dp_memory_total_gib) || return 1
      ((dc+ac+extra_cpu<=total_cpu-8 && dm+am+extra_ram<=total_ram-20)) || {
        log '[ERROR] Insufficient CPU/RAM after accounting for other running VMs and the existing host reserve.'
        return 1
      }
    fi
  fi
}

dp_cluster_pf_path() {
  local pci="${CLTR0_NIC_PCI:-${CLTR0_PCI:-}}" path sys="${1:-/sys}"
  if [[ -n "$pci" ]]; then
    [[ "$pci" =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$ ]] || return 1
    path="$sys/bus/pci/devices/$pci"
  else
    local nic="${CLTR0_NIC_EFFECTIVE:-${CLTR0_NIC:-cltr0}}"
    [[ "$nic" =~ ^[A-Za-z0-9_.:-]+$ ]] || return 1
    path="$sys/class/net/$nic/device"
  fi
  [[ -d "$path" && ! -e "$path/physfn" ]] || return 1
  readlink -f "$path"
}

dp_validate_pf_capacity() {
  local pf="$1" requested="$2" total
  [[ "$requested" =~ ^[1-9][0-9]{0,3}$ ]] && (( requested >= 2 )) || return 1
  [[ -r "$pf/sriov_totalvfs" ]] || return 1
  total=$(<"$pf/sriov_totalvfs")
  [[ "$total" =~ ^[0-9]{1,5}$ ]] && (( total >= requested )) || return 1
}

dp_cluster_vfs() {
  local pf vf addr parent group sys="${1:-/sys}" i
  pf=$(dp_cluster_pf_path "$sys") || return 1
  dp_validate_pf_capacity "$pf" 2 || return 1
  for i in 0 1; do
    vf=$(readlink -e "$pf/virtfn$i") || return 1
    parent=$(readlink -e "$vf/physfn") || return 1
    [[ "$parent" == "$pf" && -e "$vf/iommu_group" ]] || return 1
    addr=${vf##*/}; [[ "$addr" =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$ ]] || return 1
    group=$(readlink -e "$vf/iommu_group") || return 1
    # Refuse a group shared with another PCI function; never weaken IOMMU isolation.
    local -a devices=("$group"/devices/*)
    [[ ${#devices[@]} -eq 1 && ${devices[0]##*/} == "$addr" ]] || return 1
    printf '%s\n' "$addr"
  done
}

# Broadcom bnxt_en rejects VF creation while the PF is administratively DOWN.
# Preserve existing VFs; never reset a nonzero VF allocation or another PF.
dp_cluster_prepare_vfs() {
  local sys="${1:-/sys}" pf nic="${CLTR0_NIC_EFFECTIVE:-cltr0}" requested="${CLTR0_NUMVFS:-2}" count flags
  [[ "${DRY_RUN:-0}" == 0 && "${CLUSTER_NIC_TYPE:-BRIDGE}" == SRIOV ]] || return 1
  pf=$(dp_cluster_pf_path "$sys") || return 1
  dp_validate_pf_capacity "$pf" "$requested" || return 1
  [[ "$nic" =~ ^[A-Za-z0-9_.:-]+$ && "$(readlink -e "$sys/class/net/$nic/device")" == "$pf" ]] || { log '[ERROR] Cluster NIC/PF identity mismatch.' >&2; return 1; }
  count=$(<"$pf/sriov_numvfs") || return 1
  [[ "$count" =~ ^(0|[1-9][0-9]{0,4})$ ]] || return 1
  if (( count == 0 )); then
    flags=$(<"$sys/class/net/$nic/flags") || return 1
    [[ "$flags" =~ ^0x[0-9a-fA-F]+$ ]] && (( flags & 1 )) || { log '[ERROR] Cluster PF is DOWN; bring the configured cluster interface UP before retrying.' >&2; return 1; }
    if compgen -G "$pf/virtfn*" >/dev/null; then return 1; fi
    log "[STEP SR-IOV] Enabling $requested VFs on ${pf##*/} after interface UP." >&2
    printf '%s\n' "$requested" > "$pf/sriov_numvfs" || { log '[ERROR] Kernel rejected VF creation; inspect kernel log.' >&2; return 1; }
    count=$(<"$pf/sriov_numvfs") || return 1
  fi
  [[ "$count" =~ ^[1-9][0-9]{0,4}$ ]] && (( count >= requested )) || { log '[ERROR] Insufficient existing VFs; refusing to reset an allocation.' >&2; return 1; }
  # The kernel creates virtfn links synchronously; validate role and IOMMU isolation.
  dp_cluster_vfs "$sys" >/dev/null || { log '[ERROR] VF identity/IOMMU validation failed.' >&2; return 1; }
}

# Generate the persistent ifupdown configuration for the selected PF only.
# Run after ifup, not during udev add (which may precede driver readiness).
dp_cluster_vf_postup() {
  local pci="$1" requested="$2"
  [[ "$pci" =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$ && "$requested" =~ ^[1-9][0-9]{0,3}$ ]] && (( requested >= 2 )) || return 1
  printf '    post-up /bin/sh -ec '\''p=/sys/bus/pci/devices/%s; test "$(readlink -e /sys/class/net/cltr0/device)" = "$(readlink -e "$p")"; test ! -e "$p/physfn"; ip link set dev cltr0 up; test "$(cat "$p/sriov_totalvfs")" -ge %s; n=$(cat "$p/sriov_numvfs"); if [ "$n" -eq 0 ]; then echo %s > "$p/sriov_numvfs"; fi; test "$(cat "$p/sriov_numvfs")" -ge %s'\''\n' "$pci" "$requested" "$requested" "$requested"
}

# Repair only the unmodified legacy installer-generated cltr0 stanza when
# STEP 12 is retried on an already deployed host. No network restart.
dp_cluster_persist_vfs() {
  local cfg=/etc/network/interfaces.d/00-cltr0.cfg pf current expected tmp old post mode
  [[ "${DRY_RUN:-0}" == 0 && "${CLUSTER_NIC_TYPE:-BRIDGE}" == SRIOV ]] || return 1
  pf=$(dp_cluster_pf_path) || return 1
  [[ -f "$cfg" && ! -L "$cfg" && "$(stat -c '%u:%g:%h' "$cfg")" == 0:0:1 ]] && mode=$(stat -c %a "$cfg") && [[ "$mode" == 644 || "$mode" == 600 || "$mode" == 640 ]] || { log '[ERROR] Unsafe or missing cluster interface config.'; return 1; }
  old=$'auto cltr0\niface cltr0 inet manual'
  post=$(dp_cluster_vf_postup "${pf##*/}" "${CLTR0_NUMVFS:-2}") || return 1
  expected="$old"$'\n'"$post"
  current=$(cat "$cfg") || return 1
  [[ "$current" != "$expected" ]] || return 0
  [[ "$current" == "$old" ]] || { log '[ERROR] Custom cluster interface config; refusing to overwrite. Reconcile the VF post-up configuration before retry.'; return 1; }
  tmp=$(mktemp /etc/network/interfaces.d/.xdr-cltr0.XXXXXX) || return 1
  if ! printf '%s\n' "$expected" > "$tmp" || ! chmod "$mode" "$tmp" || [[ "$(cat "$cfg")" != "$current" ]] || ! mv -T -- "$tmp" "$cfg"; then
    rm -f -- "$tmp"
    return 1
  fi
  log '[STEP 12] Persistent cluster VF initialization configured for next boot.'
}

dp_partition_path() {
  local disk="$1"
  [[ "$disk" =~ ^/dev/[a-zA-Z0-9]+$ ]] || return 1
  if [[ "$disk" =~ [0-9]$ ]]; then printf '%sp1\n' "$disk"; else printf '%s1\n' "$disk"; fi
}

dp_root_disks() {
  local root="${1:-}" out
  [[ -n "$root" ]] || root=$(findmnt -n -o SOURCE /) || return 1
  out=$(lsblk -s -nr -o KNAME,TYPE "$root") || return 1
  out=$(awk '$2=="disk" {print $1}' <<< "$out" | sort -u)
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}

dp_disk_identity() {
  local disk="$1" wwn serial model size
  [[ "$disk" =~ ^[a-zA-Z0-9]+$ && -b "/dev/$disk" ]] || return 1
  wwn=$(lsblk -dn -o WWN "/dev/$disk" | xargs) || return 1
  serial=$(lsblk -dn -o SERIAL "/dev/$disk" | xargs) || return 1
  model=$(lsblk -dn -o MODEL "/dev/$disk" | xargs) || return 1
  size=$(lsblk -bdn -o SIZE "/dev/$disk" | xargs) || return 1
  [[ -n "$wwn" || -n "$serial" ]] || return 1
  [[ "$size" =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s:%s\n' "$disk" "$(printf '%s\n' "$wwn" "$serial" "$model" "$size" | sha256sum | awk '{print $1}')"
}

dp_disk_identities() {
  local disk identity fingerprint
  local -A seen=()
  for disk in "$@"; do
    identity=$(dp_disk_identity "$disk") || return 1
    fingerprint=${identity#*:}
    [[ ! ${seen[$fingerprint]+x} ]] || { log '[ERROR] Duplicate data disk identity.' >&2; return 1; }
    seen["$fingerprint"]=1
    printf '%s\n' "$identity"
  done
}

dp_storage_preflight() {
  local root="$1" osvg="$2"; shift 2
  python3 - "$root" "$osvg" "$@" <<'PY'
import json, os, re, subprocess, sys
root, osvg, *selected = sys.argv[1:]
def fail(message):
    print('Storage preflight rejected: '+message, file=sys.stderr); sys.exit(1)
def command(*args):
    return subprocess.check_output(args, text=True)
def report(kind, fields):
    return json.loads(command(kind+'s','--reportformat','json','--units','b','--nosuffix','-o',fields))['report'][0][kind]
def flatten(node):
    yield node
    for child in node.get('children', []): yield from flatten(child)
def canon(path): return os.path.realpath(path)
def ancestors(path):
    rows=command('lsblk','-s','-nr','-o','KNAME,TYPE',path).splitlines()
    disks={row.split()[0] for row in rows if row.split()[-1:] == ['disk']}
    if not disks: fail('unresolved physical ancestry: '+path)
    return disks
try:
    if not re.fullmatch(r'[a-zA-Z0-9_+.-]+',osvg) or osvg=='vg_dl': fail('invalid OS volume group')
    if len(selected)<2 or len(set(selected))!=len(selected) or any(not re.fullmatch(r'[A-Za-z0-9]+',d) for d in selected): fail('at least two distinct data disks required for striping')
    ls=json.loads(command('lsblk','-J','--tree','-b','-o','KNAME,PATH,TYPE,SIZE,RO,RM,MOUNTPOINTS'))['blockdevices']
    pv=report('pv','pv_name,vg_name'); lv=report('lv','vg_name,lv_name,lv_path,lv_size,lv_attr'); vg=report('vg','vg_name,vg_free')
    protected=ancestors(root)
    os_pvs=[p for p in pv if p['vg_name'].strip()==osvg]
    if not os_pvs: fail('OS VG PV list missing')
    for p in os_pvs: protected |= ancestors(p['pv_name'].strip())
    if protected.intersection(selected): fail('selected disk belongs to OS ancestry/VG')
    root_targets={'lv_dl_root':'/stellar/dl','lv_da_root':'/stellar/da'}
    target_paths={canon('/dev/'+osvg+'/'+x):m for x,m in root_targets.items()}
    if canon(root) in target_paths: fail('root filesystem is an installer target LV')
    selected_paths=set()
    byname={n['kname']:n for n in ls if n['type']=='disk'}
    for d in selected:
        if d not in byname: fail('missing disk '+d)
        n=byname[d]
        if n['ro'] or n['rm'] or int(n['size'])<=0: fail('read-only/removable/empty disk '+d)
        for c in flatten(n):
            if c['type'] not in ('disk','part','lvm'): fail('unexpected device stack '+c['kname'])
            if any(c.get('mountpoints') or []): fail('mounted data device '+c['kname'])
            if c['ro']: fail('read-only child '+c['kname'])
            if c['type'] in ('disk','part'): selected_paths.add(canon(c['path']))
    for p in pv:
        path=canon(p['pv_name'].strip()); group=p['vg_name'].strip()
        if path in selected_paths and group not in ('','vg_dl'): fail('unrelated VG '+group)
        if group=='vg_dl' and path not in selected_paths: fail('vg_dl spans an unselected PV')
    roots=[]
    for row in lv:
        group,name=row['vg_name'].strip(),row['lv_name'].strip()
        if group=='vg_dl' and (name!='lv_dl' or not row['lv_attr'].startswith('-')): fail('unrelated/non-standard LV in vg_dl')
        if group==osvg and name in root_targets:
            if canon(row['lv_path'].strip())!=canon('/dev/'+osvg+'/'+name): fail('root LV path mismatch')
            if not row['lv_attr'].startswith('-'): fail('non-standard root LV')
            roots.append(row)
    for n in ls:
        for c in flatten(n):
            path=canon(c['path'])
            if path in target_paths and any(m and m!=target_paths[path] for m in c.get('mountpoints') or []): fail('unexpected root LV mount')
            for m in c.get('mountpoints') or []:
                if m in root_targets.values() and target_paths.get(path)!=m: fail('wrong device mounted at '+m)
    free=[int(float(v['vg_free'])) for v in vg if v['vg_name'].strip()==osvg]
    if len(free)!=1: fail('cannot determine OS VG free space')
    if free[0]+sum(int(float(v['lv_size'])) for v in roots)<1090*1024**3:
        fail('insufficient OS VG space for two 545 GiB root LVs; automatic expansion is not performed')
    import xml.etree.ElementTree as ET
    domains=command('virsh','list','--all','--name').splitlines()
    reset_paths=selected_paths | set(target_paths) | {canon('/dev/vg_dl/lv_dl')}
    for vm in domains:
        if not vm or re.fullmatch(r'(dl|da)-[A-Za-z0-9][A-Za-z0-9.-]*',vm): continue
        # Other guests remain untouched. Check actual reset-storage references.
        for extra in (['--inactive'],[]):
            xml=ET.fromstring(command('virsh','dumpxml',vm,*extra))
            for src in xml.findall('.//source'):
                paths=[src.get(k) for k in ('file','dev','dir','path') if src.get(k)]
                if src.get('pool') and src.get('volume'):
                    paths.append(command('virsh','vol-path','--pool',src.get('pool'),src.get('volume')).strip())
                for raw in paths:
                    if not raw.startswith('/'): continue
                    path=canon(raw)
                    if path in reset_paths or any(path==m or path.startswith(m+'/') for m in root_targets.values()):
                        fail('unrelated VM uses reset storage: '+vm)
    print('Storage scope verified: OS protected; selected data disks and exact DL/DA LVs only.')
except (subprocess.CalledProcessError, OSError, ValueError, KeyError, IndexError, TypeError, SyntaxError) as exc: fail(str(exc))
PY
}

dp_image_format_ok() {
  local image="$1" format
  [[ -f "$image" && ! -L "$image" && -s "$image" ]] || return 1
  format=$(qemu-img info --output=json "$image" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["format"] if not d.get("backing-filename") else "backed")') || return 1
  [[ "$format" == qcow2 ]]
}

dp_verify_image() {
  local image="$1" policy="${2:-strict}" expected actual
  dp_image_format_ok "$image" || return 1
  if [[ -f "$image.sha1" ]]; then
    expected=$(awk 'NF {print tolower($1);exit}' "$image.sha1") || return 1
    actual=$(sha1sum "$image" | awk '{print $1}') || return 1
    if [[ "$expected" =~ ^[0-9a-f]{40}$ && "$actual" == "$expected" ]]; then
      return 0
    fi
    if [[ "$policy" == legacy-confirm ]]; then
      # Preserve the original legacy STEP09 operator choice. This does not
      # claim vendor integrity for an explicitly accepted mismatch.
      if whiptail_yesno "STEP 09 - sha1 verification failed" "sha1 verification failed.\n\nFile may be corrupted.\n\nProceed anyway?\n\n[Yes] continue\n[No] stop STEP 09"; then
        log "[WARN] Operator accepted legacy checksum mismatch; subsequent local digest checks copy consistency only."
        return 0
      fi
    fi
    return 1
  elif [[ "$policy" == legacy-confirm || "$policy" == legacy ]]; then
    log "[WARN] Legacy image has no vendor checksum; QCOW2 format checked, vendor integrity not established."
    return 0
  fi
  log "[ERROR] Missing checksum for $image. Run STEP 09."
  return 1
}

dp_verify_mount() {
  local dir="$1" name="$2" root vg source fstype
  root=$(findmnt -n -o SOURCE /) || return 1
  vg=$(lvs --noheadings -o vg_name "$root" | xargs) || return 1
  [[ -n "$vg" && "$vg" != vg_dl ]] || return 1
  source=$(findmnt -n -o SOURCE -M "$dir") || return 1
  fstype=$(findmnt -n -o FSTYPE -M "$dir") || return 1
  [[ "$fstype" == ext4 && "$(readlink -f "$source")" == "$(readlink -f "/dev/$vg/$name")" ]]
}

dp_wait_running() {
  local vm="$1" timeout="${2:-240}" elapsed=0
  while ((elapsed < timeout)); do
    [[ "$(LC_ALL=C virsh domstate "$vm" 2>/dev/null)" == running ]] && return 0
    sleep 3; elapsed=$((elapsed+3))
  done
  log "[ERROR] VM $vm did not reach running state."
  return 1
}

dp_step12_cpu_plan() {
  local dl="$1" da="$2" dc ac plan
  if [[ "${DRY_RUN:-0}" == 1 ]]; then dc="$DL_VCPUS"; ac="$DA_VCPUS"; else
    dc=$(virsh vcpucount "$dl" --maximum --config) || return 1
    ac=$(virsh vcpucount "$da" --maximum --config) || return 1
  fi
  plan=$(dp_numa_cpu_plan /sys/devices/system "$dc" "$ac") || return 1
  printf '%s\n' "$plan"
}

# Validate the dedicated DP domain set and cluster device ownership before any
# shutdown, PCI detach, or XML regeneration. Bridge mode never removes a foreign
# hostdev; an old VF that can no longer be identified requires manual resolution.
dp_step12_preflight() {
  local dl="$1" da="$2" mode="$3" sys="${4:-/sys}" phase="${5:-strict}" dlres dares pf='' vfs=''
  [[ "${DRY_RUN:-0}" != 1 ]] || return 0
  [[ "$dl" =~ ^dl-[A-Za-z0-9][A-Za-z0-9.-]*$ && "$da" =~ ^da-[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || return 1
  [[ "$mode" == BRIDGE || "$mode" == SRIOV ]] || return 1
  dlres=$(dp_vm_resources "$dl") || return 1
  dares=$(dp_vm_resources "$da") || return 1
  dp_validate_resource_pair "$(dp_plan_value "$dlres" PEER_CPU)" "$(dp_plan_value "$dares" PEER_CPU)" "$(dp_plan_value "$dlres" PEER_RAM_GIB)" "$(dp_plan_value "$dares" PEER_RAM_GIB)" || return 1
  pf=$(dp_cluster_pf_path "$sys") || { log '[ERROR] Cannot resolve selected cluster PF.'; return 1; }
  if [[ "$mode" == SRIOV ]]; then
    if ! vfs=$(dp_cluster_vfs "$sys"); then
      [[ "$phase" == allow-empty && "$(cat "$pf/sriov_numvfs" 2>/dev/null)" == 0 ]] && ! compgen -G "$pf/virtfn*" >/dev/null || { log '[ERROR] Cluster VFs unavailable or unsafe.'; return 1; }
      dp_validate_pf_capacity "$pf" "${CLTR0_NUMVFS:-2}" || return 1
      vfs=''
    fi
  fi
  python3 - "$dl" "$da" "$mode" "$pf" "$vfs" <<'PREFLIGHT'
import os, pathlib, subprocess, sys, xml.etree.ElementTree as E
DL, DA, mode, pf, vfs = sys.argv[1:]
def check(ok, message):
    if not ok: raise ValueError(message)
def address(dev):
    a=dev.find('source/address')
    check(dev.get('type')=='pci' and a is not None,'unexpected non-PCI hostdev')
    return '%04x:%02x:%02x.%x'%tuple(int(a.get(k,'-1'),16) for k in ('domain','bus','slot','function'))
try:
    names={x for x in subprocess.check_output(['virsh','list','--all','--name'],text=True).splitlines() if x}
    check({DL,DA}<=names,'selected DL and DA domains are required')
    allowed={os.path.basename(os.path.realpath(x)) for x in pathlib.Path(pf).glob('virtfn*') if x.exists()}
    expected=vfs.splitlines()
    # Other domains are not modified. Detect actual selected VF/data conflicts.
    for vm in names-{DL,DA}:
        for extra in (['--inactive'],[]):
            xml=E.fromstring(subprocess.check_output(['virsh','dumpxml',vm]+extra,text=True))
            for dev in xml.findall('devices/hostdev'):
                if dev.get('type')=='pci':
                    check(address(dev) not in allowed | {os.path.basename(pf)},vm+': selected PF/VF is in use')
            for src in xml.findall('devices/disk/source'):
                for path in (src.get('dev'),src.get('file')):
                    if path: check(os.path.realpath(path)!=os.path.realpath('/dev/mapper/vg_dl-lv_dl'),vm+': DL data volume is in use')
    for index,vm in enumerate((DL,DA)):
        for extra in (['--inactive'],[]):
            xml=E.fromstring(subprocess.check_output(['virsh','dumpxml',vm]+extra,text=True))
            found=[address(d) for d in xml.findall('devices/hostdev')]
            data=[d for d in xml.findall('devices/disk') if d.find('target') is not None and d.find('target').get('dev')=='vdb']
            if data:
                check(index==0 and len(data)==1 and data[0].find('source') is not None,vm+': unexpected data disk')
                src=data[0].find('source')
                check(os.path.realpath(src.get('dev') or src.get('file') or '')==os.path.realpath('/dev/mapper/vg_dl-lv_dl'),vm+': existing vdb is not the selected data LV')
            check(len(found)==len(set(found)) and set(found)<=allowed,vm+': unrelated or duplicate PCI hostdev; refusing changes')
            if mode=='SRIOV':
                check(not found or found==[expected[index]],vm+': existing VF does not match selected role; resolve before retry')
    print('STEP 12 preflight: domain, RAM, CPU and PCI ownership verified')
except (OSError, subprocess.CalledProcessError, E.ParseError, ValueError, TypeError, IndexError) as exc:
    print('STEP 12 preflight rejected: '+str(exc),file=sys.stderr); sys.exit(1)
PREFLIGHT
}

dp_verify_step12() {
  [[ "${DRY_RUN:-0}" != 1 ]] || return 0
  local dl="$1" da="$2" mode="$3" bridge="$4" sys="${5:-/sys}" plan vfs='' dlres dares wait_mode="${6:-wait}"
  [[ "$mode" == BRIDGE || "$mode" == SRIOV ]] || return 1
  plan=$(dp_step12_cpu_plan "$dl" "$da") || return 1
  if [[ "$wait_mode" == read-only ]]; then
    [[ "$(LC_ALL=C virsh domstate "$dl" 2>/dev/null)" == running &&
       "$(LC_ALL=C virsh domstate "$da" 2>/dev/null)" == running ]] || return 1
  else
    dp_wait_running "$dl" || return 1
    dp_wait_running "$da" || return 1
  fi
  dlres=$(dp_vm_resources "$dl") || return 1
  dares=$(dp_vm_resources "$da") || return 1
  dp_validate_resource_pair "$(dp_plan_value "$dlres" PEER_CPU)" "$(dp_plan_value "$dares" PEER_CPU)" "$(dp_plan_value "$dlres" PEER_RAM_GIB)" "$(dp_plan_value "$dares" PEER_RAM_GIB)" || return 1
  if [[ "$mode" == SRIOV ]]; then vfs=$(dp_cluster_vfs "$sys") || return 1; fi
  python3 - "$dl" "$da" "$mode" "$bridge" "$plan" "$vfs" "$sys" <<'PYVERIFY'
import os, subprocess, sys, xml.etree.ElementTree as E
DL, DA, mode, bridge, plan, vfs, sysroot=sys.argv[1:]
p=dict(line.split('=',1) for line in plan.splitlines()); vf=vfs.splitlines()
units={'b':1,'byte':1,'bytes':1,'kib':1024,'mib':1024**2,'gib':1024**3,'tib':1024**4,'kb':1000,'mb':1000**2,'gb':1000**3,'tb':1000**4,'k':1024,'m':1024**2,'g':1024**3,'t':1024**4}
def check(ok, message):
    if not ok: raise ValueError(message)
def mem_bytes(xml):
    m=xml.find('memory'); return int(m.text)*units[m.get('unit','KiB').lower()]
try:
    for index,(vm,role) in enumerate(((DL,'DL'),(DA,'DA'))):
        expected=p[role+'_CPU_IDS'].split(','); mem=[]
        for extra in ([],['--inactive']):
            xml=E.fromstring(subprocess.check_output(['virsh','dumpxml',vm]+extra,text=True))
            pins={int(x.get('vcpu')):x.get('cpuset') for x in xml.findall('cputune/vcpupin')}
            check(xml.findtext('vcpu')==str(len(expected)) and pins==dict(enumerate(expected)),vm+': CPU affinity')
            mem.append(mem_bytes(xml)); check(mem[-1]>0,vm+': memory allocation')
            n=xml.find('numatune/memory'); check(n is not None and n.get('mode')=='interleave' and n.get('nodeset')=='0-1',vm+': NUMA')
            disks=[d for d in xml.findall('devices/disk') if d.find('target') is not None and d.find('target').get('dev')=='vdb']
            if role=='DL':
                check(len(disks)==1 and os.path.realpath((disks[0].find('source').get('dev') or disks[0].find('source').get('file') or ''))==os.path.realpath('/dev/mapper/vg_dl-lv_dl'),vm+': DL data disk')
            else: check(not disks,vm+': unexpected DA data disk')
            check(any(d.get('device')=='disk' and d.find('target') is not None and d.find('target').get('dev')=='vda' for d in xml.findall('devices/disk')),vm+': root disk')
            bridges=[x.get('bridge') for x in xml.findall('devices/interface/source')]
            check(bridges.count('virbr0')==1,vm+': management bridge')
            hostdevs=xml.findall('devices/hostdev')
            if mode=='BRIDGE':
                check(bridges.count(bridge)==1 and not hostdevs,vm+': cluster bridge / stale PCI')
            else:
                expected_vf=vf[index]
                check(len(hostdevs)==1 and hostdevs[0].get('type')=='pci' and hostdevs[0].get('managed')=='yes',vm+': unexpected hostdev')
                x=hostdevs[0].find('source/address')
                found='%04x:%02x:%02x.%x'%tuple(int(x.get(k,'-1'),16) for k in ('domain','bus','slot','function'))
                check(found==expected_vf and bridge not in bridges,vm+': VF ownership / stale cluster bridge')
                driver=os.path.join(sysroot,'bus/pci/devices',expected_vf,'driver')
                check(os.path.islink(driver) and os.path.basename(os.path.realpath(driver))=='vfio-pci',vm+': VF is not bound to vfio-pci')
        check(mem[0]==mem[1],vm+': persistent/live memory mismatch')
        print(vm+': persistent/live CPU, RAM, NUMA, cluster NIC and disk verified')
except (OSError, subprocess.CalledProcessError, E.ParseError, ValueError, AttributeError, IndexError, TypeError, KeyError) as e:
    print('STEP 12 postcheck failed: '+str(e),file=sys.stderr); sys.exit(1)
PYVERIFY
}
# END DP hardware compatibility helpers

# Resolve the selected script before any confirmation or change of CWD.
dp_resolve_deploy_script() {
  [[ -f "$1" && ! -L "$1" && -s "$1" ]] || return 1
  realpath -e -- "$1"
}

# Produce a validated manifest of installer-owned files for one exact domain.
# The root disk's XML path, not its current domain name, identifies its directory.
# Never credit or remove a shared, external, linked or unrecognized artifact.
dp_vm_artifact_manifest() {
  python3 - "$1" "$2" <<'DP_ARTIFACT_PY'
import os, pathlib, re, stat, subprocess, sys, xml.etree.ElementTree as E
def vir(*args):
    return subprocess.check_output(["virsh", *args], text=True, env={**os.environ, "LC_ALL": "C"})
def require(ok, message):
    if not ok:
        raise ValueError(message)
def documents(name):
    yield E.fromstring(vir("dumpxml", name, "--inactive"))
    if vir("domstate", name).strip() != "shut off":
        yield E.fromstring(vir("dumpxml", name))
def root_disk(xml):
    disks = [d for d in xml.findall("devices/disk") if d.get("device") == "disk"
             and d.find("target") is not None and d.find("target").get("dev") == "vda"]
    require(len(disks) == 1 and disks[0].get("type") == "file", "expected one file-backed vda")
    d = disks[0]
    require(not d.findall(".//backingStore/source"), "backing chain is not installer-owned")
    source = d.find("source")
    require(source is not None and source.get("file"), "missing root source")
    return pathlib.Path(source.get("file"))
def manifest(name, install):
    role = name.split("-", 1)[0]
    valid = re.compile(role + r"-[A-Za-z0-9][A-Za-z0-9.-]*")
    require(role in ("dl", "da") and valid.fullmatch(name) and ".." not in name, "bad domain name")
    base = pathlib.Path(install) / "images"
    require(str(base.resolve(strict=True)) == str(base) and base.is_dir(), "unsafe image directory")
    names = vir("list", "--all", "--name").split()
    require(name in names, "domain not found")
    roots = [root_disk(x) for x in documents(name)]
    disk = roots[0]
    require(all(x == disk for x in roots), "live/inactive root paths disagree")
    require(disk.suffix in (".raw", ".qcow2") and valid.fullmatch(disk.stem)
            and ".." not in disk.stem, "unrecognized root filename")
    require(disk.parent == base or disk.parent == base / disk.stem, "root outside installer layout")
    require(disk.resolve(strict=True) == disk, "linked root path")
    device = base.stat().st_dev
    directory = disk.parent if disk.parent != base else None
    if directory:
        require(directory.stat().st_dev == device and not directory.is_mount(), "nested mount")
        allowed = {disk.name, disk.stem + ".log", disk.stem + ".xml", disk.stem + "-cidata.iso"}
        files = sorted(directory.iterdir())
        require(all(f.name in allowed for f in files), "unrecognized files in VM directory")
    else:
        files = [disk]
        for suffix in (".log", ".xml", "-cidata.iso"):
            f = base / (disk.stem + suffix)
            if os.path.lexists(f):
                files.append(f)
    require(disk in files, "root file missing")
    require(all(not any(c in str(f) for c in ("\n", "\r", "\t")) for f in files), "unsafe path delimiter")
    for f in files:
        st = f.lstat()
        require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_dev == device
                and f.resolve(strict=True) == f and not f.is_mount(), "non-exclusive or unsafe artifact")
    owned = set(files)
    for other in names:
        if other == name:
            continue
        for xml in documents(other):
            for source in xml.findall(".//source"):
                for key in ("file", "dev"):
                    value = source.get(key)
                    if value:
                        path = pathlib.Path(value).resolve()
                        require(path not in owned and (directory is None or directory not in path.parents),
                                "another domain references VM artifacts")
    return files, directory
try:
    files, directory = manifest(sys.argv[1], sys.argv[2])
    for f in files:
        print("F\t" + str(f))
    if directory:
        print("D\t" + str(directory))
except (OSError, subprocess.CalledProcessError, E.ParseError, ValueError) as e:
    print("VM artifact validation failed: " + str(e), file=sys.stderr)
    sys.exit(1)
DP_ARTIFACT_PY
}

dp_deploy_preflight() {
  local role="$1" vm="$2" image="$3" script="$4" dir="$5" disk="$6" rootlv plan budget required available reclaimed=0 old name
  [[ "$role" == DL || "$role" == DA ]] || return 1
  [[ "$vm" =~ ^(dl|da)-[A-Za-z0-9][A-Za-z0-9.-]*$ && "$vm" != *..* ]] || return 1
  [[ "$disk" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  dp_validate_deploy_peer "$role" || return 1
  if [[ "$role" == DL ]]; then rootlv=lv_dl_root; else rootlv=lv_da_root; fi
  if [[ "${DRY_RUN:-0}" == 1 ]]; then log '[DRY-RUN] Would verify root mount, image, checksum and capacity.'; return 0; fi
  dp_verify_mount "$dir" "$rootlv" || { log '[ERROR] Incorrect VM storage mount.'; return 1; }
  [[ -f "$script" && ! -L "$script" && -s "$script" ]] && bash -n "$script" || return 1
  local image_policy=strict
  if ! version_ge "${DP_VERSION:-0}" 6.5.0; then image_policy=legacy; fi
  dp_verify_image "$image" "$image_policy" || { log '[ERROR] Image validation failed. Run STEP 09.'; return 1; }
  available=$(df -B1 --output=avail "$dir" | awk 'NR==2 {print $1}') || return 1
  [[ "$available" =~ ^[0-9]+$ ]] || return 1
  old=$(virsh list --all --name) || return 1
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if [[ "$name" == "${role,,}"-* && "$name" =~ ^(dl|da)-[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
      local manifest kind path bytes
      manifest=$(dp_vm_artifact_manifest "$name" "$dir") || return 1
      while IFS=$'\t' read -r kind path; do
        [[ "$kind" == F ]] || continue
        [[ "$path" != "$script" && "$path" != "$image" ]] || return 1
        bytes=$(stat -c '%b' -- "$path") || return 1
        [[ "$bytes" =~ ^[0-9]+$ ]] || return 1
        reclaimed=$((reclaimed+bytes*512))
      done <<< "$manifest"
    fi
  done <<< "$old"
  required=$((disk*1073741824)); ((available+reclaimed >= required)) || { log '[ERROR] Insufficient VM root storage.'; return 1; }
}

dp_install_root_fstab() {
  local dl="$1" da="$2" fstab=/etc/fstab tmp backup
  [[ "${DRY_RUN:-0}" != 1 ]] || return 0
  tmp=$(mktemp /etc/.xdr-fstab.XXXXXX) || return 1
  backup=$(mktemp /etc/fstab.xdr-backup.XXXXXX) || { rm -f "$tmp"; return 1; }
  if ! cp -a -- "$fstab" "$backup" || ! cp --preserve=mode,ownership -- "$fstab" "$tmp" || ! awk '$1 ~ /^#/ || ($2!="/stellar/dl" && $2!="/stellar/da")' "$fstab" > "$tmp" || ! printf '%s /stellar/dl ext4 defaults,noatime 0 2\n%s /stellar/da ext4 defaults,noatime 0 2\n' "$dl" "$da" >> "$tmp" || ! findmnt --verify --tab-file "$tmp" >/dev/null 2>&1 || ! mv -f -- "$tmp" "$fstab"; then
    rm -f -- "$tmp"; log "[ERROR] fstab update failed; backup: $backup"; return 1
  fi
}


load_config() {
  if [[ -f "${CONFIG_FILE}" ]]; then
    # shellcheck disable=SC1090
    . "${CONFIG_FILE}"
  fi

  # Defaults (set only if missing)
  : "${DRY_RUN:=1}"  # Default DRY_RUN=1 (safe mode)
  : "${STEP01_LINK_SCAN_REAL:=1}"
  : "${DP_VERSION:=6.5.0}"
  : "${ACPS_USERNAME:=}"
  : "${ACPS_BASE_URL:=https://acps.stellarcyber.ai}"
  : "${ACPS_PASSWORD:=}"

  # Auto reboot defaults
  : "${ENABLE_AUTO_REBOOT:=1}"
  : "${AUTO_REBOOT_AFTER_STEP_ID:="03_nic_ifupdown 05_kernel_tuning"}"

  # Ensure NIC / disk selections are always defined
  : "${MGT_NIC:=}"
  : "${MGT_REDUNDANCY_MODE:=single}"
  : "${MGT_ACTIVE_NIC:=}"
  : "${MGT_PASSIVE_NIC:=}"
  : "${MGT_ACTIVE_NIC_PCI:=}"
  : "${MGT_ACTIVE_NIC_MAC:=}"
  : "${MGT_PASSIVE_NIC_PCI:=}"
  : "${MGT_PASSIVE_NIC_MAC:=}"
  : "${MGT_ACTIVE_NIC_SELECTED:=}"
  : "${MGT_PASSIVE_NIC_SELECTED:=}"
  : "${MGT_ACTIVE_NIC_EFFECTIVE:=}"
  : "${MGT_PASSIVE_NIC_EFFECTIVE:=}"
  : "${MGT_BOND_NAME:=mgt}"
  : "${MGT_BOND_PRIMARY_NAME:=mgtpri}"
  : "${MGT_BOND_BACKUP_NAME:=mgtbak}"
  : "${CLTR0_NIC:=}"
  : "${HOST_NIC:=}"
  : "${DATA_SSD_LIST:=}"
  : "${DATA_SSD_IDENTITIES:=}"
  : "${DP_RAM_POLICY_REV:=0}"
  : "${DL_HOSTNAME:=dl-master}"
  : "${DA_HOSTNAME:=da-master}"

  # Load renamed interface names if available
  : "${MGT_NIC_RENAMED:=}"
  : "${CLTR0_NIC_RENAMED:=}"
  : "${HOST_NIC_RENAMED:=}"

  # NIC identity (selected at STEP 01, stable across reboots)
  : "${MGT_NIC_SELECTED:=}"
  : "${CLTR0_NIC_SELECTED:=}"
  : "${HOST_NIC_SELECTED:=}"

  # NIC identity by PCI/MAC (stable hardware identifiers)
  : "${MGT_NIC_PCI:=}"
  : "${CLTR0_NIC_PCI:=}"
  : "${HOST_NIC_PCI:=}"

  : "${MGT_NIC_MAC:=}"
  : "${CLTR0_NIC_MAC:=}"
  : "${HOST_NIC_MAC:=}"

  # Compatibility (deprecated, use *_NIC_PCI/*_NIC_MAC instead)
  : "${MGT_PCI:=}"
  : "${CLTR0_PCI:=}"
  : "${HOST_PCI:=}"
  : "${MGT_MAC:=}"
  : "${CLTR0_MAC:=}"
  : "${HOST_MAC:=}"

  # Effective alias identity (measured after STEP 03)
  : "${MGT_EFFECTIVE_PCI:=}"
  : "${CLTR0_EFFECTIVE_PCI:=}"
  : "${HOST_EFFECTIVE_PCI:=}"
  : "${MGT_EFFECTIVE_MAC:=}"
  : "${CLTR0_EFFECTIVE_MAC:=}"
  : "${HOST_EFFECTIVE_MAC:=}"

  # Effective interface names (current names after STEP 03 rename)
  : "${MGT_NIC_EFFECTIVE:=}"
  : "${CLTR0_NIC_EFFECTIVE:=}"
  : "${HOST_NIC_EFFECTIVE:=}"

  : "${RENAMED_CONFLICT_IFACES:=}"

  # Cluster Interface Type (SRIOV or BRIDGE)
  : "${CLUSTER_NIC_TYPE:=BRIDGE}"
  : "${CLUSTER_BRIDGE_NAME:=br-cluster}"

  # VM configuration defaults (can be overridden from config file)
  dp_apply_resource_defaults
  : "${DL_DISK_GB:=500}"
  : "${DA_DISK_GB:=500}"


  # MGT network (STEP 03)
  : "${MGT_IP_ADDR:=}"
  : "${MGT_IP_PREFIX:=}"
  : "${MGT_GW:=}"
  : "${MGT_DNS:=}"
}


save_config() {
  # Create directory for CONFIG_FILE
  mkdir -p "$(dirname "${CONFIG_FILE}")"

  # Escape quotes inside values to keep config intact
  local esc_dp_version esc_acps_user esc_acps_pass esc_acps_url
  esc_dp_version=${DP_VERSION//\"/\\\"}
  printf -v esc_acps_user "%q" "$ACPS_USERNAME"
  printf -v esc_acps_pass "%q" "$ACPS_PASSWORD"
  printf -v esc_acps_url "%q" "$ACPS_BASE_URL"

  # Also escape NIC / disk values
  local esc_mgt_nic esc_cltr0_nic esc_host_nic esc_data_ssd esc_cluster_nic_type esc_cluster_bridge_name
  esc_mgt_nic=${MGT_NIC//\"/\\\"}
  esc_cltr0_nic=${CLTR0_NIC//\"/\\\"}
  esc_host_nic=${HOST_NIC//\"/\\\"}
  esc_data_ssd=${DATA_SSD_LIST//\"/\\\"}
  esc_cluster_nic_type=${CLUSTER_NIC_TYPE//\"/\\\"}
  esc_cluster_bridge_name=${CLUSTER_BRIDGE_NAME//\"/\\\"}
  local esc_mgt_redundancy_mode esc_mgt_active_nic esc_mgt_passive_nic
  esc_mgt_redundancy_mode=${MGT_REDUNDANCY_MODE//\"/\\\"}
  esc_mgt_active_nic=${MGT_ACTIVE_NIC//\"/\\\"}
  esc_mgt_passive_nic=${MGT_PASSIVE_NIC//\"/\\\"}

  # VM configuration values (set defaults if not already set)
  dp_apply_resource_defaults
  : "${DL_DISK_GB:=500}"
  : "${DA_DISK_GB:=500}"


  : "${MGT_REDUNDANCY_MODE:=single}"
  : "${MGT_BOND_NAME:=mgt}"
  : "${MGT_BOND_PRIMARY_NAME:=mgtpri}"
  : "${MGT_BOND_BACKUP_NAME:=mgtbak}"
  : "${MGT_IP_ADDR:=}"
  : "${MGT_IP_PREFIX:=}"
  : "${MGT_GW:=}"
  : "${MGT_DNS:=}"

  local config_tmp
  config_tmp=$(mktemp "$(dirname "$CONFIG_FILE")/.xdr-install-config.XXXXXXXX") || return 1
  if ! cat > "$config_tmp" <<EOF
# xdr-installer configuration (auto-generated)
DRY_RUN=${DRY_RUN}
DP_VERSION="${esc_dp_version}"
ACPS_USERNAME=${esc_acps_user}
ACPS_PASSWORD=${esc_acps_pass}
ACPS_BASE_URL=${esc_acps_url}
ENABLE_AUTO_REBOOT=${ENABLE_AUTO_REBOOT}
AUTO_REBOOT_AFTER_STEP_ID="${AUTO_REBOOT_AFTER_STEP_ID}"

# NIC / disk selected in STEP 01
MGT_NIC="${esc_mgt_nic}"
MGT_REDUNDANCY_MODE="${esc_mgt_redundancy_mode}"
MGT_ACTIVE_NIC="${esc_mgt_active_nic}"
MGT_PASSIVE_NIC="${esc_mgt_passive_nic}"
MGT_ACTIVE_NIC_PCI="${MGT_ACTIVE_NIC_PCI//\"/\\\"}"
MGT_PASSIVE_NIC_PCI="${MGT_PASSIVE_NIC_PCI//\"/\\\"}"
MGT_ACTIVE_NIC_MAC="${MGT_ACTIVE_NIC_MAC//\"/\\\"}"
MGT_PASSIVE_NIC_MAC="${MGT_PASSIVE_NIC_MAC//\"/\\\"}"
MGT_ACTIVE_NIC_SELECTED="${MGT_ACTIVE_NIC_SELECTED//\"/\\\"}"
MGT_PASSIVE_NIC_SELECTED="${MGT_PASSIVE_NIC_SELECTED//\"/\\\"}"
MGT_ACTIVE_NIC_EFFECTIVE="${MGT_ACTIVE_NIC_EFFECTIVE//\"/\\\"}"
MGT_PASSIVE_NIC_EFFECTIVE="${MGT_PASSIVE_NIC_EFFECTIVE//\"/\\\"}"
MGT_BOND_NAME="${MGT_BOND_NAME//\"/\\\"}"
MGT_BOND_PRIMARY_NAME="${MGT_BOND_PRIMARY_NAME//\"/\\\"}"
MGT_BOND_BACKUP_NAME="${MGT_BOND_BACKUP_NAME//\"/\\\"}"
CLTR0_NIC="${esc_cltr0_nic}"
HOST_NIC="${esc_host_nic}"
DATA_SSD_LIST="${esc_data_ssd}"

# NIC identity (stable)
MGT_NIC_SELECTED="${MGT_NIC_SELECTED//\"/\\\"}"
CLTR0_NIC_SELECTED="${CLTR0_NIC_SELECTED//\"/\\\"}"
HOST_NIC_SELECTED="${HOST_NIC_SELECTED//\"/\\\"}"

# NIC identity by PCI/MAC (stable hardware identifiers)
MGT_NIC_PCI="${MGT_NIC_PCI//\"/\\\"}"
CLTR0_NIC_PCI="${CLTR0_NIC_PCI//\"/\\\"}"
HOST_NIC_PCI="${HOST_NIC_PCI//\"/\\\"}"

MGT_NIC_MAC="${MGT_NIC_MAC//\"/\\\"}"
CLTR0_NIC_MAC="${CLTR0_NIC_MAC//\"/\\\"}"
HOST_NIC_MAC="${HOST_NIC_MAC//\"/\\\"}"

# Compatibility (deprecated)
MGT_PCI="${MGT_PCI//\"/\\\"}"
CLTR0_PCI="${CLTR0_PCI//\"/\\\"}"
HOST_PCI="${HOST_PCI//\"/\\\"}"
MGT_MAC="${MGT_MAC//\"/\\\"}"
CLTR0_MAC="${CLTR0_MAC//\"/\\\"}"
HOST_MAC="${HOST_MAC//\"/\\\"}"

# Effective alias identity (measured after STEP 03)
MGT_EFFECTIVE_PCI="${MGT_EFFECTIVE_PCI//\"/\\\"}"
CLTR0_EFFECTIVE_PCI="${CLTR0_EFFECTIVE_PCI//\"/\\\"}"
HOST_EFFECTIVE_PCI="${HOST_EFFECTIVE_PCI//\"/\\\"}"
MGT_EFFECTIVE_MAC="${MGT_EFFECTIVE_MAC//\"/\\\"}"
CLTR0_EFFECTIVE_MAC="${CLTR0_EFFECTIVE_MAC//\"/\\\"}"
HOST_EFFECTIVE_MAC="${HOST_EFFECTIVE_MAC//\"/\\\"}"

# Effective interface names (current names after STEP 03 rename)
MGT_NIC_EFFECTIVE="${MGT_NIC_EFFECTIVE//\"/\\\"}"
CLTR0_NIC_EFFECTIVE="${CLTR0_NIC_EFFECTIVE//\"/\\\"}"
HOST_NIC_EFFECTIVE="${HOST_NIC_EFFECTIVE//\"/\\\"}"

# Alias conflict rename history
RENAMED_CONFLICT_IFACES="${RENAMED_CONFLICT_IFACES//\"/\\\"}"

# Cluster Interface Type (SRIOV or BRIDGE)
CLUSTER_NIC_TYPE="${esc_cluster_nic_type}"
CLUSTER_BRIDGE_NAME="${esc_cluster_bridge_name}"

# MGT network (STEP 03)
MGT_IP_ADDR="${MGT_IP_ADDR//\"/\\\"}"
MGT_IP_PREFIX="${MGT_IP_PREFIX//\"/\\\"}"
MGT_GW="${MGT_GW//\"/\\\"}"
MGT_DNS="${MGT_DNS//\"/\\\"}"

# VM configuration (set in STEP 10/11)
DATA_SSD_IDENTITIES="${DATA_SSD_IDENTITIES:-}"
DP_RAM_POLICY_REV=${DP_RAM_POLICY_REV:-0}
DL_HOSTNAME="${DL_HOSTNAME:-dl-master}"
DA_HOSTNAME="${DA_HOSTNAME:-da-master}"
DL_VCPUS=${DL_VCPUS}
DL_MEMORY_GB=${DL_MEMORY_GB}
DL_DISK_GB=${DL_DISK_GB}
DA_VCPUS=${DA_VCPUS}
DA_MEMORY_GB=${DA_MEMORY_GB}
DA_DISK_GB=${DA_DISK_GB}

EOF
  then
    rm -f -- "$config_tmp"
    return 1
  fi
  if ! chmod 600 "$config_tmp" || ! mv -fT -- "$config_tmp" "$CONFIG_FILE"; then
    rm -f -- "$config_tmp"
    return 1
  fi
}


# Keep compatibility with existing calls to save_config_var by updating
# variables internally and re-calling save_config()
save_config_var() {
  local key="$1"
  local value="$2"

  case "${key}" in
    DRY_RUN)        DRY_RUN="${value}" ;;
    DP_VERSION)     DP_VERSION="${value}" ;;
    ACPS_USERNAME)  ACPS_USERNAME="${value}" ;;
    ACPS_PASSWORD)  ACPS_PASSWORD="${value}" ;;
    ACPS_BASE_URL)  ACPS_BASE_URL="${value}" ;;
    ENABLE_AUTO_REBOOT)        ENABLE_AUTO_REBOOT="${value}" ;;
    AUTO_REBOOT_AFTER_STEP_ID) AUTO_REBOOT_AFTER_STEP_ID="${value}" ;;

    # Add additional keys here
    MGT_NIC)        MGT_NIC="${value}" ;;
    MGT_REDUNDANCY_MODE) MGT_REDUNDANCY_MODE="${value}" ;;
    MGT_ACTIVE_NIC) MGT_ACTIVE_NIC="${value}" ;;
    MGT_PASSIVE_NIC) MGT_PASSIVE_NIC="${value}" ;;
    MGT_ACTIVE_NIC_PCI) MGT_ACTIVE_NIC_PCI="${value}" ;;
    MGT_PASSIVE_NIC_PCI) MGT_PASSIVE_NIC_PCI="${value}" ;;
    MGT_ACTIVE_NIC_MAC) MGT_ACTIVE_NIC_MAC="${value}" ;;
    MGT_PASSIVE_NIC_MAC) MGT_PASSIVE_NIC_MAC="${value}" ;;
    MGT_ACTIVE_NIC_SELECTED) MGT_ACTIVE_NIC_SELECTED="${value}" ;;
    MGT_PASSIVE_NIC_SELECTED) MGT_PASSIVE_NIC_SELECTED="${value}" ;;
    MGT_ACTIVE_NIC_EFFECTIVE) MGT_ACTIVE_NIC_EFFECTIVE="${value}" ;;
    MGT_PASSIVE_NIC_EFFECTIVE) MGT_PASSIVE_NIC_EFFECTIVE="${value}" ;;
    MGT_BOND_NAME) MGT_BOND_NAME="${value}" ;;
    MGT_BOND_PRIMARY_NAME) MGT_BOND_PRIMARY_NAME="${value}" ;;
    MGT_BOND_BACKUP_NAME) MGT_BOND_BACKUP_NAME="${value}" ;;
    CLTR0_NIC)      CLTR0_NIC="${value}" ;;
    HOST_NIC)       HOST_NIC="${value}" ;;
    DATA_SSD_LIST)  DATA_SSD_LIST="${value}" ;;
    DATA_SSD_IDENTITIES) DATA_SSD_IDENTITIES="${value}" ;;
    DL_HOSTNAME) DL_HOSTNAME="${value}" ;;
    DA_HOSTNAME) DA_HOSTNAME="${value}" ;;
    DL_VCPUS) DL_VCPUS="${value}" ;;
    DA_VCPUS) DA_VCPUS="${value}" ;;
    DL_MEMORY_GB) DL_MEMORY_GB="${value}" ;;
    DA_MEMORY_GB) DA_MEMORY_GB="${value}" ;;
    CLUSTER_NIC_TYPE) CLUSTER_NIC_TYPE="${value}" ;;
    CLUSTER_BRIDGE_NAME) CLUSTER_BRIDGE_NAME="${value}" ;;
    MGT_NIC_RENAMED) MGT_NIC_RENAMED="${value}" ;;
    CLTR0_NIC_RENAMED) CLTR0_NIC_RENAMED="${value}" ;;
    HOST_NIC_RENAMED) HOST_NIC_RENAMED="${value}" ;;
    # NIC selection and mapping info
    MGT_SELECTED_IFNAME) MGT_SELECTED_IFNAME="${value}" ;;
    MGT_SELECTED_PCI) MGT_SELECTED_PCI="${value}" ;;
    MGT_SELECTED_MAC) MGT_SELECTED_MAC="${value}" ;;
    MGT_TARGET_NAME) MGT_TARGET_NAME="${value}" ;;
    MGT_EFFECTIVE_IFNAME) MGT_EFFECTIVE_IFNAME="${value}" ;;
    MGT_NIC_SELECTED) MGT_NIC_SELECTED="${value}" ;;
    CLTR0_NIC_SELECTED) CLTR0_NIC_SELECTED="${value}" ;;
    HOST_NIC_SELECTED) HOST_NIC_SELECTED="${value}" ;;

    MGT_NIC_PCI) MGT_NIC_PCI="${value}" ;;
    CLTR0_NIC_PCI) CLTR0_NIC_PCI="${value}" ;;
    HOST_NIC_PCI) HOST_NIC_PCI="${value}" ;;

    MGT_NIC_MAC) MGT_NIC_MAC="${value}" ;;
    CLTR0_NIC_MAC) CLTR0_NIC_MAC="${value}" ;;
    HOST_NIC_MAC) HOST_NIC_MAC="${value}" ;;

    # Compatibility
    MGT_PCI) MGT_PCI="${value}" ;;
    CLTR0_PCI) CLTR0_PCI="${value}" ;;
    HOST_PCI) HOST_PCI="${value}" ;;
    MGT_MAC) MGT_MAC="${value}" ;;
    CLTR0_MAC) CLTR0_MAC="${value}" ;;
    HOST_MAC) HOST_MAC="${value}" ;;

    MGT_EFFECTIVE_PCI) MGT_EFFECTIVE_PCI="${value}" ;;
    CLTR0_EFFECTIVE_PCI) CLTR0_EFFECTIVE_PCI="${value}" ;;
    HOST_EFFECTIVE_PCI) HOST_EFFECTIVE_PCI="${value}" ;;
    MGT_EFFECTIVE_MAC) MGT_EFFECTIVE_MAC="${value}" ;;
    CLTR0_EFFECTIVE_MAC) CLTR0_EFFECTIVE_MAC="${value}" ;;
    HOST_EFFECTIVE_MAC) HOST_EFFECTIVE_MAC="${value}" ;;

    MGT_NIC_EFFECTIVE) MGT_NIC_EFFECTIVE="${value}" ;;
    CLTR0_NIC_EFFECTIVE) CLTR0_NIC_EFFECTIVE="${value}" ;;
    HOST_NIC_EFFECTIVE) HOST_NIC_EFFECTIVE="${value}" ;;

    RENAMED_CONFLICT_IFACES) RENAMED_CONFLICT_IFACES="${value}" ;;

    # Compatibility (keep for backward compatibility)
    MGT_SELECTED_IFNAME) MGT_NIC_SELECTED="${value}" ;;
    CLTR0_SELECTED_IFNAME) CLTR0_NIC_SELECTED="${value}" ;;
    HOST_SELECTED_IFNAME) HOST_NIC_SELECTED="${value}" ;;
    MGT_SELECTED_PCI) MGT_PCI="${value}" ;;
    CLTR0_SELECTED_PCI) CLTR0_PCI="${value}" ;;
    HOST_SELECTED_PCI) HOST_PCI="${value}" ;;
    MGT_SELECTED_MAC) MGT_MAC="${value}" ;;
    CLTR0_SELECTED_MAC) CLTR0_MAC="${value}" ;;
    HOST_SELECTED_MAC) HOST_MAC="${value}" ;;
    MGT_TARGET_NAME) ;; # Ignore, not needed
    CLTR0_TARGET_NAME) ;; # Ignore, not needed
    HOST_TARGET_NAME) ;; # Ignore, not needed
    MGT_EFFECTIVE_IFNAME) ;; # Ignore, always "mgt"
    CLTR0_EFFECTIVE_IFNAME) ;; # Ignore, always "cltr0"
    HOST_EFFECTIVE_IFNAME) ;; # Ignore, always "hostmgmt"
    MGT_IP_ADDR) MGT_IP_ADDR="${value}" ;;
    MGT_IP_PREFIX) MGT_IP_PREFIX="${value}" ;;
    MGT_GW) MGT_GW="${value}" ;;
    MGT_DNS) MGT_DNS="${value}" ;;
    *)
      # Ignore unknown keys for now (extend here if needed)
      ;;
    esac

  save_config
}


#######################################
# Version compare helpers (DP_VERSION)
#######################################
version_ge() { dpkg --compare-versions "$1" ge "$2"; }
version_gt() { dpkg --compare-versions "$1" gt "$2"; }
version_le() { dpkg --compare-versions "$1" le "$2"; }
version_lt() { dpkg --compare-versions "$1" lt "$2"; }


#######################################
# NIC identity helpers (PCI/MAC/resolve)
#######################################

get_if_pci() {
  local ifname="$1"
  if [[ -z "$ifname" || ! -e "/sys/class/net/${ifname}/device" ]]; then
    echo ""
    return 0
  fi
  readlink -f "/sys/class/net/${ifname}/device" 2>/dev/null | awk -F/ '{print $NF}'
}

get_if_mac() {
  local ifname="$1"
  if [[ -z "$ifname" || ! -e "/sys/class/net/${ifname}/address" ]]; then
    echo ""
    return 0
  fi
  cat "/sys/class/net/${ifname}/address" 2>/dev/null || echo ""
}

resolve_ifname_by_pci() {
  local pci
  pci="$(normalize_pci "$1")"
  [[ -z "$pci" ]] && { echo ""; return 0; }

  local iface iface_pci
  for iface in /sys/class/net/*; do
    local name
    name="$(basename "$iface")"
    iface_pci="$(get_if_pci "$name")"
    if [[ "$iface_pci" == "$pci" ]]; then
      echo "$name"
      return 0
    fi
  done
  echo ""
}

# Free reserved alias name by renaming current holder to a short temp name.
# This prevents: "Failed to rename ... to 'cltr0': File exists"
free_reserved_name() {
  local alias="$1"       # mgt|cltr0|hostmgmt
  local desired_pci="$2" # 0000:xx:yy.z
  local desired_mac="$3" # optional
  local conflict_log_var="$4" # name of variable to append logs (RENAMED_CONFLICT_IFACES)

  desired_pci="$(normalize_pci "$desired_pci")"

  if ! ip link show "$alias" >/dev/null 2>&1; then
    return 0
  fi

  local cur_pci cur_mac
  cur_pci="$(get_if_pci "$alias")"
  cur_mac="$(get_if_mac "$alias")"

  # If current alias already points to desired NIC -> nothing to do
  if [[ -n "$desired_pci" && "$cur_pci" == "$desired_pci" ]]; then
    return 0
  fi
  if [[ -z "$desired_pci" && -n "$desired_mac" && "$cur_mac" == "$desired_mac" ]]; then
    return 0
  fi

  # We must free the alias name by renaming the current holder.
  # Linux IFNAME length limit is 15, so keep it short & deterministic.
  local tmp=""
  case "$alias" in
    mgt) tmp="mgtold" ;;
    cltr0) tmp="cltold" ;;
    hostmgmt) tmp="hmgold" ;;
    *) tmp="old" ;;
  esac

  # Find available tmp name (tmp0..tmp9)
  local i candidate
  for i in 0 1 2 3 4 5 6 7 8 9; do
    candidate="${tmp}${i}"
    if ! ip link show "$candidate" >/dev/null 2>&1; then
      tmp="$candidate"
      break
    fi
  done

  log "[STEP 03] Alias name conflict: '${alias}' is held by PCI=${cur_pci:-?}, MAC=${cur_mac:-?} but desired PCI=${desired_pci:-?}, MAC=${desired_mac:-?}"
  log "[STEP 03] Freeing alias '${alias}' by renaming it to '${tmp}'"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would run: ip link set ${alias} down; ip link set ${alias} name ${tmp}"
  else
    ip link set "$alias" down >/dev/null 2>&1 || true
    ip link set "$alias" name "$tmp" >/dev/null 2>&1 || true
  fi

  # Append conflict record into RENAMED_CONFLICT_IFACES
  # Format: alias:cur_pci->tmp
  local rec="${alias}:${cur_pci:-unknown}->${tmp}"
  if [[ -n "${!conflict_log_var:-}" ]]; then
    eval "$conflict_log_var=\"${!conflict_log_var};${rec}\""
  else
    eval "$conflict_log_var=\"${rec}\""
  fi
}


#######################################
# PDF-based UEFI/XML patch function (for DP_VERSION >= 6.3)
#######################################
apply_pdf_xml_patch() {
  local vm_name="$1"
  local mem_kb="$2"
  local vcpu="$3"
  local bridge_name="$4"
  local disk_path="$5"

  log "[PATCH] ${vm_name} :: PDF guide-based UEFI/XML conversion and Cloud-Init application starting"

  # 1. Stop VM and undefine existing definition
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] virsh destroy ${vm_name} || true"
  else
    local destroy_out
    if destroy_out="$(virsh destroy "${vm_name}" 2>&1)"; then
      log "[PATCH] ${vm_name}: virsh destroy completed"
    else
      log "[WARN] ${vm_name}: virsh destroy failed (likely not running): ${destroy_out}"
    fi
  fi
  run_cmd "virsh undefine ${vm_name} --nvram || virsh undefine ${vm_name} || true"
  # 2. Disk format conversion (QCOW2 -> RAW)
  # virt_deploy script may have created .qcow2 file (or file without extension)
  local qcow_disk="${disk_path%.*}.qcow2"
  # If raw file doesn't exist but qcow2 does, perform conversion
  if [[ ! -f "${disk_path}" ]] && [[ -f "${qcow_disk}" ]]; then
    log "[PATCH] Converting QCOW2 -> RAW... (${qcow_disk} -> ${disk_path})"
    run_cmd "qemu-img convert -f qcow2 -O raw ${qcow_disk} ${disk_path}" || return 1
    # Remove original qcow2 (free space)
    run_cmd "rm -f ${qcow_disk}" || return 1
  elif [[ -f "${disk_path}" ]]; then
    log "[PATCH] RAW file already exists, skipping conversion: ${disk_path}"
  else
    log "[ERROR] Cannot find source disk image to convert."
    return 1
  fi

  # 3. Copy OVMF NVRAM file (PDF Page 3)
  local nvram_path="/var/lib/libvirt/qemu/nvram/${vm_name}_VARS.fd"
  if [[ ! -f "${nvram_path}" ]]; then
    log "[PATCH] Copying OVMF VARS file (/usr/share/OVMF/OVMF_VARS_4M.fd)"
    run_cmd "cp /usr/share/OVMF/OVMF_VARS_4M.fd ${nvram_path}" || return 1
    run_cmd "chmod 600 ${nvram_path}" || return 1
    run_cmd "chown libvirt-qemu:kvm ${nvram_path}" || return 1
  fi

  # 4. Create Cloud-Init ISO (for automatic partition expansion)
  local seed_iso="/var/lib/libvirt/images/${vm_name}-seed.iso"
  local user_data="/tmp/user-data-${vm_name}"
  local meta_data="/tmp/meta-data-${vm_name}"

  # meta-data
  echo "instance-id: ${vm_name}" > "${meta_data}"
  echo "local-hostname: ${vm_name}" >> "${meta_data}"

  # user-data (automates manual work from PDF Page 5: growpart, resize2fs)
  cat <<CLOUD > "${user_data}"
#cloud-config
bootcmd:
  - [ growpart, /dev/vda, 1 ]
  - [ resize2fs, /dev/vda1 ]
CLOUD

  log "[PATCH] Creating Cloud-Init ISO: ${seed_iso}"
  run_cmd "cloud-localds ${seed_iso} ${user_data} ${meta_data}" || return 1
  # 5. Generate UEFI XML (reflects PDF content + Bridge + Raw Disk + Cloud-Init ISO)
  local tmp_xml="/tmp/${vm_name}_uefi.xml"

  cat <<EOF > "${tmp_xml}"
<domain type='kvm'>
  <name>${vm_name}</name>
  <memory unit='KiB'>${mem_kb}</memory>
  <currentMemory unit='KiB'>${mem_kb}</currentMemory>
  <vcpu placement='static'>${vcpu}</vcpu>
  <os>
    <type arch='x86_64' machine='pc-q35-8.2'>hvm</type>
    <loader readonly='yes' type='pflash'>/usr/share/OVMF/OVMF_CODE_4M.fd</loader>
    <nvram>${nvram_path}</nvram>
    <boot dev='hd'/>
  </os>
  <features>
    <acpi/>
    <apic/>
  </features>
  <cpu mode='host-passthrough' check='none'/>
  <clock offset='utc'/>
  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>destroy</on_crash>
  <devices>
    <emulator>/usr/bin/qemu-system-x86_64</emulator>
    <disk type='file' device='disk'>
      <driver name='qemu' type='raw'/>
      <source file='${disk_path}'/>
      <target dev='vda' bus='virtio'/>
      <address type='pci' domain='0x0000' bus='0x04' slot='0x00' function='0x0'/>
    </disk>
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='${seed_iso}'/>
      <target dev='sda' bus='sata'/>
      <readonly/>
    </disk>
    <interface type='bridge'>
      <source bridge='${bridge_name}'/>
      <model type='virtio'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x03' function='0x0'/>
    </interface>
    <console type='pty'>
      <target type='virtio' port='0'/>
    </console>
  </devices>
</domain>
EOF

  log "[PATCH] Defining and applying UEFI XML"
  run_cmd "virsh define ${tmp_xml}" || return 1
}


#######################################
# State management
#######################################

# State file format (plain text):
# LAST_COMPLETED_STEP=01_hw_detect
# LAST_RUN_TIME=2025-11-28 20:00:00

load_state() {
  if [[ -f "${STATE_FILE}" ]]; then
    local prev_opts="$-"
    set +e
    set +u
    local tmp_state
    tmp_state="$(mktemp)"
    # Keep only simple KEY=VALUE lines, strip CRLF to avoid source errors.
    tr -d '\r' < "${STATE_FILE}" | grep -E '^[A-Z0-9_]+=.*$' > "${tmp_state}" || true
    # shellcheck disable=SC1090
    source "${tmp_state}" 2>/dev/null || true
    rm -f "${tmp_state}" || true
    [[ "${prev_opts}" == *e* ]] && set -e || set +e
    [[ "${prev_opts}" == *u* ]] && set -u || set +u
  else
    LAST_COMPLETED_STEP=""
    LAST_RUN_TIME=""
  fi
}

save_state() {
  local step_id="$1"
  cat > "${STATE_FILE}" <<EOF
LAST_COMPLETED_STEP="${step_id}"
LAST_RUN_TIME="$(date '+%F %T')"

# NIC identity and effective names (updated after STEP 01/03)
MGT_NIC="${MGT_NIC}"
MGT_REDUNDANCY_MODE="${MGT_REDUNDANCY_MODE:-single}"
MGT_ACTIVE_NIC="${MGT_ACTIVE_NIC:-}"
MGT_PASSIVE_NIC="${MGT_PASSIVE_NIC:-}"
MGT_ACTIVE_NIC_PCI="${MGT_ACTIVE_NIC_PCI:-}"
MGT_ACTIVE_NIC_MAC="${MGT_ACTIVE_NIC_MAC:-}"
MGT_PASSIVE_NIC_PCI="${MGT_PASSIVE_NIC_PCI:-}"
MGT_PASSIVE_NIC_MAC="${MGT_PASSIVE_NIC_MAC:-}"
MGT_ACTIVE_NIC_EFFECTIVE="${MGT_ACTIVE_NIC_EFFECTIVE:-}"
MGT_PASSIVE_NIC_EFFECTIVE="${MGT_PASSIVE_NIC_EFFECTIVE:-}"
MGT_BOND_NAME="${MGT_BOND_NAME:-mgt}"
MGT_BOND_PRIMARY_NAME="${MGT_BOND_PRIMARY_NAME:-mgtpri}"
MGT_BOND_BACKUP_NAME="${MGT_BOND_BACKUP_NAME:-mgtbak}"
CLTR0_NIC="${CLTR0_NIC}"
HOST_NIC="${HOST_NIC}"
MGT_NIC_PCI="${MGT_NIC_PCI}"
CLTR0_NIC_PCI="${CLTR0_NIC_PCI}"
HOST_NIC_PCI="${HOST_NIC_PCI}"
MGT_NIC_MAC="${MGT_NIC_MAC}"
CLTR0_NIC_MAC="${CLTR0_NIC_MAC}"
HOST_NIC_MAC="${HOST_NIC_MAC}"
MGT_NIC_EFFECTIVE="${MGT_NIC_EFFECTIVE}"
CLTR0_NIC_EFFECTIVE="${CLTR0_NIC_EFFECTIVE}"
HOST_NIC_EFFECTIVE="${HOST_NIC_EFFECTIVE}"
EOF
}


get_next_step_index() {
  load_state
  if [[ -z "${LAST_COMPLETED_STEP}" ]]; then
    # Nothing done yet → start from index 0
    echo "0"
    return
  fi
  local idx
  idx=$(get_step_index_by_id "${LAST_COMPLETED_STEP}") || idx=-1
  if (( idx < 0 )); then
    # Unknown state → restart from 0
    echo "0"
    return
  fi
  local next=$((idx + 1))
  if (( next >= NUM_STEPS )); then
    # All steps completed
    echo "${NUM_STEPS}"
  else
    echo "${next}"
  fi
}

#######################################
# STEP execution (skeleton)
#######################################

run_step() {
  local idx="$1"
  local step_id="${STEP_IDS[$idx]}"
  local step_name="${STEP_NAMES[$idx]}"
  RUN_STEP_STATUS="UNKNOWN"
  if ! dp_host_preflight; then
    RUN_STEP_STATUS="FAILED"
    whiptail_msgbox "Unsupported host" "Ubuntu 24.04 LTS on an Intel CPU is required."
    return 0
  fi

  # STEP 06 always includes SR-IOV driver installation + NTPsec
  if [[ "${step_id}" == "06_ntpsec" ]]; then
    step_name="Configure SR-IOV drivers (iavf/i40evf) + NTPsec"
  fi

  # Confirm whether to run this STEP
  # Calculate dialog size dynamically and center message
  local dialog_dims
  dialog_dims=$(calc_dialog_size 12 70)
  local dialog_height dialog_width
  read -r dialog_height dialog_width <<< "${dialog_dims}"
  local centered_msg
  centered_msg=$(center_message "${step_name}\n\nRun this step now?")

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail --title "XDR Installer - ${step_id}" \
           --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
  local confirm_rc=$?
  set -e

  if [[ ${confirm_rc} -ne 0 ]]; then
    # Treat cancel as normal flow (not an error)
    log "User canceled running STEP ${step_id}."
    RUN_STEP_STATUS="CANCELED"
    return 0   # Must return 0 here to avoid set -e firing in main case
  fi

  log "===== STEP START: ${step_id} - ${step_name} ====="

  local rc=0

  # Invoke each STEP's implementation
  case "${step_id}" in
    "01_hw_detect")
      step_01_hw_detect || rc=$?
      ;;
    "02_hwe_kernel")
      step_02_hwe_kernel || rc=$?
      ;;
    "03_nic_ifupdown")
      step_03_nic_ifupdown || rc=$?
      ;;
    "04_kvm_libvirt")
      step_04_kvm_libvirt || rc=$?
      ;;
    "05_kernel_tuning")
      step_05_kernel_tuning || rc=$?
      ;;
    "06_ntpsec")
      step_06_ntpsec || rc=$?
      ;;
    "07_lvm_storage")
      step_07_lvm_storage || rc=$?
      ;;
    "08_libvirt_hooks")
      step_08_libvirt_hooks || rc=$?
      ;;
    "09_dp_download")
      step_09_dp_download || rc=$?
      ;;
    "10_dl_master_deploy")
      step_10_dl_master_deploy || rc=$?
      ;;
    "11_da_master_deploy")
      step_11_da_master_deploy || rc=$?
      ;;
    "12_sriov_cpu_affinity")
      step_12_sriov_cpu_affinity || rc=$?
      ;;
    "13_install_dp_cli")
      step_13_install_dp_cli || rc=$?
      ;;
    "14_configure_minio_backup")
      step_14_configure_minio_backup || rc=$?
      ;;
    *)
      log "ERROR: Undefined STEP ID: ${step_id}"
      rc=1
      ;;
  esac

  # Check if step was canceled (return code 2) vs failed (return code 1)
  if [[ "${rc}" -eq 2 ]]; then
    # Step was canceled by user - don't save state, don't reboot
    log "===== STEP CANCELED: ${step_id} - ${step_name} ====="
    RUN_STEP_STATUS="CANCELED"
    return 0
  elif [[ "${rc}" -eq 3 && ( "$step_id" == 02_hwe_kernel || "$step_id" == 07_lvm_storage ) ]]; then
    RUN_STEP_STATUS="SKIPPED"
    log "===== STEP SKIPPED (already configured): ${step_id} ====="
    if ! save_state "${step_id}"; then
      RUN_STEP_STATUS="FAILED"
    fi
    return 0
  elif [[ "${rc}" -eq 0 ]]; then
    RUN_STEP_STATUS="DONE"
    log "===== STEP DONE: ${step_id} - ${step_name} ====="
    if ! save_state "${step_id}"; then
      RUN_STEP_STATUS="FAILED"
      log "[ERROR] STEP state could not be saved."
      return 0
    fi

    ###############################################
    # Shared auto reboot handling
    ###############################################
    if [[ "${ENABLE_AUTO_REBOOT}" -eq 1 ]]; then
      # Support multiple STEP IDs in AUTO_REBOOT_AFTER_STEP_ID
      for reboot_step in ${AUTO_REBOOT_AFTER_STEP_ID}; do
        if [[ "${step_id}" == "${reboot_step}" ]]; then
          log "AUTO_REBOOT_AFTER_STEP_ID=${AUTO_REBOOT_AFTER_STEP_ID} contains current STEP=${step_id} → performing auto reboot."

          whiptail_msgbox "Auto reboot" "STEP ${step_id} (${step_name}) completed successfully.\n\nThe system will reboot automatically." 12 70

          if [[ "${DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] Auto reboot is not executed."
            # If DRY_RUN, just exit this block and continue down to return 0
          else
            reboot
            # Ensure the shell exits immediately after issuing reboot
            exit 0
          fi

          # Once reboot handled in this STEP, no need to check others
          break
        fi
      done
    fi
  else
    RUN_STEP_STATUS="FAILED"
    log "===== STEP FAILED (rc=${rc}): ${step_id} - ${step_name} ====="
    whiptail_msgbox "STEP failed - ${step_id}" "An error occurred while running STEP ${step_id} (${step_name}).\n\nCheck logs and rerun the STEP if needed.\nThe installer can continue to run." 14 80
  fi

  # Always return 0 so set -e is not triggered here
  return 0
  }


#######################################
# Hardware detection utilities
#######################################

is_step01_excluded_iface() {
  local name="$1"
  [[ -z "${name}" ]] && return 0
  [[ "${name}" == "lo" ]] && return 0
  [[ "${name}" =~ ^(virbr|vnet|br|docker|tap|tun|vxlan|flannel|cni|cali|kube|veth|ovs) ]] && return 0
  [[ -d "/sys/class/net/${name}/bridge" ]] && return 0
  [[ ! -e "/sys/class/net/${name}/device" ]] && return 0
  [[ -e "/sys/class/net/${name}/device/physfn" ]] && return 0
  return 1
}

list_step01_phys_nics() {
  local nic_path name
  for nic_path in /sys/class/net/*; do
    name="${nic_path##*/}"
    if is_step01_excluded_iface "${name}"; then
      continue
    fi
    echo "${name}"
  done
}

list_auto_ifaces() {
  local f
  for f in /etc/network/interfaces /etc/network/interfaces.d/*; do
    [[ -f "${f}" ]] || continue
    awk '
      tolower($1)=="auto" {
        for (i=2; i<=NF; i++) print $i
      }
    ' "${f}" 2>/dev/null || true
  done | sort -u
}


step01_write_admin_state_snapshot() {
  local state_file="$1"
  local nic
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would write STEP 01 admin snapshot: ${state_file}"
    return 0
  fi
  mkdir -p "${STATE_DIR}" 2>/dev/null || true
  {
    echo "# nic|admin_state|mac"
    for nic in "${STEP01_CANDIDATE_NICS[@]}"; do
      echo "${nic}|${STEP01_ADMIN_STATE[${nic}]}|${STEP01_MAC[${nic}]}"
    done
  } > "${state_file}"
}

step01_get_link_state() {
  local nic="$1"
  local et_out link_state

  link_state="unknown"

  if command -v ethtool >/dev/null 2>&1; then
    et_out="$(ethtool "${nic}" 2>/dev/null || true)"
    if echo "${et_out}" | grep -q "Link detected: yes"; then
      echo "yes"
      return 0
    fi
    if echo "${et_out}" | grep -q "Link detected: no"; then
      link_state="no"
    fi
  fi

  if [[ -f "/sys/class/net/${nic}/carrier" ]]; then
    local carrier
    carrier="$(cat "/sys/class/net/${nic}/carrier" 2>/dev/null || echo "")"
    if [[ "${carrier}" == "1" ]]; then
      echo "yes"
      return 0
    elif [[ "${carrier}" == "0" && "${link_state}" != "yes" ]]; then
      echo "no"
      return 0
    fi
  fi

  if [[ -f "/sys/class/net/${nic}/operstate" ]]; then
    local operstate
    operstate="$(cat "/sys/class/net/${nic}/operstate" 2>/dev/null || echo "")"
    if [[ "${operstate}" == "up" ]]; then
      echo "yes"
      return 0
    fi
    if [[ "${operstate}" == "down" || "${operstate}" == "dormant" ]]; then
      echo "no"
      return 0
    fi
  fi

  echo "${link_state}"
}

step01_get_link_state_with_retry() {
  local nic="$1"
  local retries interval attempt state

  retries="${STEP01_LINK_RETRIES:-5}"
  interval="${STEP01_LINK_INTERVAL:-2}"
  attempt=1

  while true; do
    state="$(step01_get_link_state "${nic}")"
    if [[ "${state}" == "yes" ]]; then
      echo "yes"
      return 0
    fi
    if (( attempt >= retries )); then
      echo "${state}"
      return 0
    fi
    sleep "${interval}"
    attempt=$((attempt + 1))
  done
}

step01_prepare_link_scan() {
  local cleanup_mode="${STEP01_LINK_CLEANUP_MODE:-B}"
  local state_file="${STATE_DIR}/step01_admin_state.txt"
  local nics auto_list nic mac admin_state

  nics="$(list_step01_phys_nics || true)"
  if [[ -z "${nics}" ]]; then
    log "[STEP 01] No physical NIC candidates found for link scan (skip)"
    return 0
  fi

  declare -gA STEP01_ADMIN_STATE STEP01_LINK_STATE STEP01_MAC
  declare -ga STEP01_CANDIDATE_NICS STEP01_TEMP_UP_NICS
  STEP01_CANDIDATE_NICS=()
  STEP01_TEMP_UP_NICS=()

  while IFS= read -r nic; do
    [[ -z "${nic}" ]] && continue
    STEP01_CANDIDATE_NICS+=("${nic}")
    mac="$(get_if_mac "${nic}")"
    admin_state="$(get_admin_state "${nic}")"
    STEP01_MAC["${nic}"]="${mac}"
    STEP01_ADMIN_STATE["${nic}"]="${admin_state}"
  done <<< "${nics}"

  step01_write_admin_state_snapshot "${state_file}"
  log "[STEP 01] Temp admin-up target NICs: ${STEP01_CANDIDATE_NICS[*]}"

  auto_list="$(list_auto_ifaces || true)"

  for nic in "${STEP01_CANDIDATE_NICS[@]}"; do
    if echo "${auto_list}" | grep -qx "${nic}"; then
      log "[STEP 01] Skip temp up (auto iface): ${nic}"
      continue
    fi
    if [[ "${STEP01_ADMIN_STATE[${nic}]}" == "UP" ]]; then
      log "[STEP 01] Skip temp up (already UP): ${nic}"
      continue
    fi
    STEP01_TEMP_UP_NICS+=("${nic}")
  done

  if [[ ${#STEP01_TEMP_UP_NICS[@]} -gt 0 ]]; then
    log "[STEP 01] Executing temp admin-up: ${STEP01_TEMP_UP_NICS[*]}"
    for nic in "${STEP01_TEMP_UP_NICS[@]}"; do
      run_cmd_linkscan "sudo ip link set ${nic} up" || true
    done
  fi

  local initial_wait retries interval total_wait
  initial_wait="${STEP01_LINK_INITIAL_WAIT:-3}"
  retries="${STEP01_LINK_RETRIES:-5}"
  interval="${STEP01_LINK_INTERVAL:-2}"
  total_wait=$(( initial_wait + interval * (retries - 1) ))
  log "[STEP 01] Link scan in progress. This can take longer depending on NIC count (often 10~20s). Please wait..."

  # Allow link to settle after admin up
  sleep "${initial_wait}"

  local remaining_nics round
  remaining_nics=("${STEP01_CANDIDATE_NICS[@]}")
  round=1
  while true; do
    local new_remaining=()
    for nic in "${remaining_nics[@]}"; do
      local link_state
      link_state="$(step01_get_link_state "${nic}")"
      STEP01_LINK_STATE["${nic}"]="${link_state}"
      if [[ "${link_state}" != "yes" ]]; then
        new_remaining+=("${nic}")
      fi
    done
    remaining_nics=("${new_remaining[@]}")
    if [[ ${#remaining_nics[@]} -eq 0 || ${round} -ge ${retries} ]]; then
      break
    fi
    sleep "${interval}"
    round=$((round + 1))
  done

  for nic in "${STEP01_CANDIDATE_NICS[@]}"; do
    log "[STEP 01] Link detected: ${nic}=${STEP01_LINK_STATE[${nic}]:-unknown}"
  done

  log "[STEP 01] Link scan cleanup policy: ${cleanup_mode}"
  for nic in "${STEP01_CANDIDATE_NICS[@]}"; do
    local link_state orig_state
    link_state="${STEP01_LINK_STATE[${nic}]}"
    orig_state="${STEP01_ADMIN_STATE[${nic}]}"

    if [[ "${cleanup_mode}" == "A" ]]; then
      if [[ "${orig_state}" == "DOWN" ]]; then
        run_cmd_linkscan "sudo ip link set ${nic} down" || true
        log "[STEP 01] Cleanup(A): ${nic} -> DOWN (restore)"
      else
        log "[STEP 01] Cleanup(A): ${nic} -> keep ${orig_state}"
      fi
      continue
    fi

    if [[ "${link_state}" == "yes" ]]; then
      run_cmd_linkscan "sudo ip link set ${nic} up" || true
      log "[STEP 01] Cleanup(B): ${nic} -> keep UP (link yes)"
    else
      if [[ "${orig_state}" == "DOWN" ]]; then
        run_cmd_linkscan "sudo ip link set ${nic} down" || true
        log "[STEP 01] Cleanup(B): ${nic} -> restore DOWN (link ${link_state})"
      else
        log "[STEP 01] Cleanup(B): ${nic} -> keep ${orig_state} (link ${link_state})"
      fi
    fi
  done
}

list_nic_candidates() {
  list_step01_phys_nics || true
}

# STEP 01 display-only helpers copied from the AIO/Sensor installer.
# They enrich NIC menu descriptions and keep long text inside the whiptail border
# without changing selected values or deployment logic.
step01_get_pci_driver() {
  local pci driver_path
  pci=$(normalize_pci "$1")
  driver_path=$(readlink -f "/sys/bus/pci/devices/${pci}/driver" 2>/dev/null || true)
  [[ -n "${driver_path}" ]] && basename "${driver_path}"
}

step01_get_pci_description() {
  local pci desc vendor device
  pci=$(normalize_pci "$1")
  if [[ -n "${pci}" ]] && command -v lspci >/dev/null 2>&1; then
    desc=$(lspci -Dnn -s "${pci}" 2>/dev/null | head -n 1 | cut -d' ' -f2- || true)
  fi
  if [[ -z "${desc:-}" ]]; then
    vendor=$(cat "/sys/bus/pci/devices/${pci}/vendor" 2>/dev/null || echo "unknown")
    device=$(cat "/sys/bus/pci/devices/${pci}/device" 2>/dev/null || echo "unknown")
    desc="vendor=${vendor}, device=${device}"
  fi
  echo "${desc}"
}

step01_get_compact_pci_description() {
  local pci desc
  pci=$(normalize_pci "$1")
  desc=$(step01_get_pci_description "${pci}")
  printf '%s\n' "${desc}" | sed -E \
    -e 's/^(Ethernet|Network) controller \[[^]]+\]:[[:space:]]*//' \
    -e 's/Broadcom Inc\. and subsidiaries/Broadcom/g' \
    -e 's/Intel Corporation/Intel/g' \
    -e 's/[[:space:]]+Ethernet Controller([[:space:]]|$)/ /g' \
    -e 's/[[:space:]]+\(rev [^)]+\)$//' \
    -e 's/[[:space:]]+/ /g' \
    -e 's/^[[:space:]]+//' \
    -e 's/[[:space:]]+$//'
}

step01_clip_menu_text() {
  local text="$1"
  local max_len="${2:-90}"
  (( max_len < 4 )) && max_len=4
  if (( ${#text} <= max_len )); then
    printf '%s\n' "${text}"
  else
    printf '%s...\n' "${text:0:max_len-3}"
  fi
}

step01_calc_wide_menu_size() {
  local item_count="$1"
  local min_width="${2:-100}"
  local min_height="${3:-10}"
  local max_width="${4:-160}"
  local dims dialog_height ignored_width menu_height terminal_width available_width dialog_width

  dims=$(calc_menu_size "${item_count}" 80 "${min_height}")
  read -r dialog_height ignored_width menu_height <<< "${dims}"

  terminal_width=$(tput cols 2>/dev/null || echo 100)
  [[ -z "${terminal_width}" ]] && terminal_width=100
  available_width=$((terminal_width - 6))
  (( available_width < 20 )) && available_width=20

  dialog_width="${available_width}"
  (( dialog_width > max_width )) && dialog_width="${max_width}"
  if (( dialog_width < min_width && available_width >= min_width )); then
    dialog_width="${min_width}"
  fi
  (( dialog_width > available_width )) && dialog_width="${available_width}"

  echo "${dialog_height} ${dialog_width} ${menu_height}"
}

step01_copy_menu_with_clipped_descriptions() {
  local source_name="$1"
  local destination_name="$2"
  local stride="$3"
  local max_description="$4"
  local -n source_ref="${source_name}"
  local -n destination_ref="${destination_name}"
  local i

  destination_ref=()
  for ((i=0; i<${#source_ref[@]}; i+=stride)); do
    destination_ref+=("${source_ref[i]}" "$(step01_clip_menu_text "${source_ref[i+1]}" "${max_description}")")
    if (( stride == 3 )); then
      destination_ref+=("${source_ref[i+2]}")
    fi
  done
}

# Find interface name by PCI address
# Excludes virtual interfaces (lo, virbr*, vnet*, docker*, br-*, ovs*)
find_if_by_pci() {
  local pci="$1"
  [[ -z "$pci" ]] && { echo ""; return 0; }

  pci="$(normalize_pci "$pci")"

  local iface name iface_pci
  for iface in /sys/class/net/*; do
    name="$(basename "$iface")"
    # Skip virtual interfaces
    [[ "$name" =~ ^(lo|virbr|vnet|tap|docker|br-|ovs) ]] && continue

    iface_pci="$(get_if_pci "$name")"
    if [[ "$iface_pci" == "$pci" ]]; then
      echo "$name"
      return 0
    fi
  done
  echo ""
}

# Find interface name by MAC address
# Excludes virtual interfaces (lo, virbr*, vnet*, docker*, br-*, ovs*)
find_if_by_mac() {
  local mac="$1"
  [[ -z "$mac" ]] && { echo ""; return 0; }

  local iface name iface_mac
  for iface in /sys/class/net/*; do
    name="$(basename "$iface")"
    # Skip virtual interfaces
    [[ "$name" =~ ^(lo|virbr|vnet|tap|docker|br-|ovs) ]] && continue

    iface_mac="$(get_if_mac "$name")"
    if [[ "$iface_mac" == "$mac" ]]; then
      echo "$name"
      return 0
    fi
  done
  echo ""
}

# Resolve interface name by preferred name, PCI, or MAC (in that order)
# Returns the first available match
resolve_if_name() {
  local preferred_name="$1"
  local pci="$2"
  local mac="$3"

  # 1) Check preferred name first
  if [[ -n "$preferred_name" ]] && [[ -e "/sys/class/net/$preferred_name" ]]; then
    # Verify it's not a virtual interface
    if [[ ! "$preferred_name" =~ ^(lo|virbr|vnet|tap|docker|br-|ovs) ]]; then
      echo "$preferred_name"
      return 0
    fi
  fi

  # 2) Try PCI
  if [[ -n "$pci" ]]; then
    local found_by_pci
    found_by_pci="$(find_if_by_pci "$pci")"
    if [[ -n "$found_by_pci" ]]; then
      echo "$found_by_pci"
      return 0
    fi
  fi

  # 3) Try MAC
  if [[ -n "$mac" ]]; then
    local found_by_mac
    found_by_mac="$(find_if_by_mac "$mac")"
    if [[ -n "$found_by_mac" ]]; then
      echo "$found_by_mac"
      return 0
    fi
  fi

  # 4) Not found
  echo ""
}

# Normalize MAC address: convert to lowercase and remove spaces/colons normalization
normalize_mac() {
  local mac="$1"
  [[ -z "$mac" ]] && { echo ""; return 0; }
  # Convert to lowercase, remove spaces, ensure colon-separated format
  echo "$mac" | tr '[:upper:]' '[:lower:]' | tr -d ' ' | sed 's/-/:/g'
}

# Resolve interface name by PCI/MAC identity (source of truth)
# Priority: PCI first, then MAC, then empty string
# Usage: resolve_ifname_by_identity <pci> <mac>
resolve_ifname_by_identity() {
  local pci="$1"
  local mac="$2"

  # Normalize inputs
  if [[ -n "$pci" ]]; then
    pci="$(normalize_pci "$pci")"
  fi
  if [[ -n "$mac" ]]; then
    mac="$(normalize_mac "$mac")"
  fi

  # 1) Try PCI first (most reliable)
  if [[ -n "$pci" ]]; then
    local found_by_pci
    found_by_pci="$(find_if_by_pci "$pci")"
    if [[ -n "$found_by_pci" ]]; then
      echo "$found_by_pci"
      return 0
    fi
  fi

  # 2) Try MAC if PCI failed or not available
  if [[ -n "$mac" ]]; then
    local found_by_mac
    found_by_mac="$(find_if_by_mac "$mac")"
    if [[ -n "$found_by_mac" ]]; then
      echo "$found_by_mac"
      return 0
    fi
  fi

  # 3) Not found
  echo ""
}

# Get effective NIC name for subsequent steps (STEP 12, etc.)
# Priority: 1) EFFECTIVE, 2) resolve by identity, 3) fallback to original
# Usage: get_effective_nic <NIC_TYPE> where NIC_TYPE is MGT, CLTR0, or HOST
get_effective_nic() {
  local nic_type="$1"
  local effective_var="" pci_var="" mac_var="" fallback_var=""

  case "$nic_type" in
    MGT)
      effective_var="MGT_NIC_EFFECTIVE"
      pci_var="MGT_NIC_PCI"
      mac_var="MGT_NIC_MAC"
      fallback_var="MGT_NIC"
      ;;
    CLTR0)
      effective_var="CLTR0_NIC_EFFECTIVE"
      pci_var="CLTR0_NIC_PCI"
      mac_var="CLTR0_NIC_MAC"
      fallback_var="CLTR0_NIC"
      ;;
    HOST)
      effective_var="HOST_NIC_EFFECTIVE"
      pci_var="HOST_NIC_PCI"
      mac_var="HOST_NIC_MAC"
      fallback_var="HOST_NIC"
      ;;
    *)
      echo ""
      return 1
      ;;
  esac

  # 1) Use EFFECTIVE if available and interface exists
  local effective_name="${!effective_var:-}"
  if [[ -n "$effective_name" ]] && ip link show "$effective_name" >/dev/null 2>&1; then
    echo "$effective_name"
    return 0
  fi

  # 2) Resolve by identity (PCI/MAC)
  local pci_val="${!pci_var:-}"
  local mac_val="${!mac_var:-}"
  if [[ -n "$pci_val" ]] || [[ -n "$mac_val" ]]; then
    local resolved
    resolved="$(resolve_ifname_by_identity "$pci_val" "$mac_val")"
    if [[ -n "$resolved" ]]; then
      echo "$resolved"
      return 0
    fi
  fi

  # 3) Fallback to original variable
  local fallback_name="${!fallback_var:-}"
  if [[ -n "$fallback_name" ]] && ip link show "$fallback_name" >/dev/null 2>&1; then
    echo "$fallback_name"
    return 0
  fi

  # 4) Not found
  echo ""
  return 1
}

# Build udev rule string for a given alias
# Usage: build_udev_rule <alias> <pci> <mac> <extra_attrs>
# Returns rule string, uses PCI if available, otherwise MAC
build_udev_rule() {
  local alias="$1"
  local pci="$2"
  local mac="$3"
  local extra_attrs="$4"

  local rule=""
  if [[ -n "$pci" ]]; then
    pci="$(normalize_pci "$pci")"
    rule="ACTION==\"add\", SUBSYSTEM==\"net\", KERNELS==\"${pci}\", NAME:=\"${alias}\""
  elif [[ -n "$mac" ]]; then
    mac="$(normalize_mac "$mac")"
    rule="ACTION==\"add\", SUBSYSTEM==\"net\", ATTR{address}==\"${mac}\", NAME:=\"${alias}\""
  else
    echo ""
    return 1
  fi

  if [[ -n "$extra_attrs" ]]; then
    rule="${rule}, ${extra_attrs}"
  fi

  echo "$rule"
}

# Get interface identity (PCI and MAC) by interface name
# Returns: "pci|mac" format
get_if_identity_by_name() {
  local ifname="$1"
  [[ -z "$ifname" ]] && { echo "|"; return 0; }

  local pci mac
  pci="$(get_if_pci "$ifname")"
  mac="$(get_if_mac "$ifname")"
  mac="$(normalize_mac "$mac")"

  echo "${pci}|${mac}"
}

# Check if target alias name is occupied by wrong NIC
# Returns 0 if OK (free or correct), 1 if conflict
check_name_conflict() {
  local alias="$1"        # mgt|cltr0|hostmgmt
  local desired_pci="$2"  # Expected PCI (normalized)
  local desired_mac="$3"  # Expected MAC (normalized)

  if ! ip link show "$alias" >/dev/null 2>&1; then
    return 0  # Name is free, no conflict
  fi

  # Get current occupant's identity
  local current_identity
  current_identity="$(get_if_identity_by_name "$alias")"
  local current_pci="${current_identity%%|*}"
  local current_mac="${current_identity#*|}"

  # Normalize for comparison
  if [[ -n "$desired_pci" ]]; then
    desired_pci="$(normalize_pci "$desired_pci")"
  fi
  if [[ -n "$current_pci" ]]; then
    current_pci="$(normalize_pci "$current_pci")"
  fi
  if [[ -n "$desired_mac" ]]; then
    desired_mac="$(normalize_mac "$desired_mac")"
  fi
  if [[ -n "$current_mac" ]]; then
    current_mac="$(normalize_mac "$current_mac")"
  fi

  # Check if current occupant matches desired
  local matches=0
  if [[ -n "$desired_pci" && -n "$current_pci" && "$current_pci" == "$desired_pci" ]]; then
    matches=1
  elif [[ -z "$desired_pci" && -n "$desired_mac" && -n "$current_mac" && "$current_mac" == "$desired_mac" ]]; then
    matches=1
  fi

  if [[ $matches -eq 1 ]]; then
    return 0  # Correct NIC already has this name
  fi

  # Conflict: wrong NIC occupies the name
  log "[ERROR] Name conflict: alias '${alias}' is occupied by PCI=${current_pci:-?}, MAC=${current_mac:-?}, but desired PCI=${desired_pci:-?}, MAC=${desired_mac:-?}"
  return 1
}

# Check for external udev/systemd-networkd rules that conflict with our target names
# Returns 0 if no conflict, 1 if conflict found
check_external_rules_conflict() {
  local udev_file="$1"  # Our managed udev file to exclude from search
  local conflict_file="/tmp/xdr_nic_conflict.txt"
  local conflicts_found=0

  > "$conflict_file"  # Clear conflict file

  # Check udev rules (exclude our managed file and backup files)
  local udev_conflicts
  udev_conflicts=$(
    grep -rE 'NAME:="mgt"|NAME:="cltr0"|NAME:="hostmgmt"' /etc/udev/rules.d /lib/udev/rules.d 2>/dev/null \
      | grep -v "^${udev_file}:" \
      | grep -vE '\.bak(:|$)' \
      || true
  )
  if [[ -n "$udev_conflicts" ]]; then
    echo "=== udev rules conflicts ===" >> "$conflict_file"
    echo "$udev_conflicts" >> "$conflict_file"
    echo "" >> "$conflict_file"
    conflicts_found=1
  fi

  # Check systemd-networkd
  if [[ -d /etc/systemd/network ]] || [[ -d /lib/systemd/network ]]; then
    local systemd_conflicts
    systemd_conflicts=$(grep -rE 'Name=mgt|Name=cltr0|Name=hostmgmt' /etc/systemd/network /lib/systemd/network 2>/dev/null || true)
    if [[ -n "$systemd_conflicts" ]]; then
      echo "=== systemd-networkd conflicts ===" >> "$conflict_file"
      echo "$systemd_conflicts" >> "$conflict_file"
      echo "" >> "$conflict_file"
      conflicts_found=1
    fi
  fi

  if [[ $conflicts_found -eq 1 ]]; then
    return 1
  fi

  return 0
}

# Check that mgt/cltr0/hostmgmt have unique identities (no duplicate PCI/MAC)
# Returns 0 if all unique, 1 if duplicates found
check_unique_identities() {
  local mgt_pci="$1"
  local mgt_mac="$2"
  local cltr0_pci="$3"
  local cltr0_mac="$4"
  local host_pci="$5"
  local host_mac="$6"
  local mgt_bak_pci="${7:-}"
  local mgt_bak_mac="${8:-}"

  # Normalize all values
  if [[ -n "$mgt_pci" ]]; then
    mgt_pci="$(normalize_pci "$mgt_pci")"
  fi
  if [[ -n "$cltr0_pci" ]]; then
    cltr0_pci="$(normalize_pci "$cltr0_pci")"
  fi
  if [[ -n "$host_pci" ]]; then
    host_pci="$(normalize_pci "$host_pci")"
  fi
  if [[ -n "$mgt_bak_pci" ]]; then
    mgt_bak_pci="$(normalize_pci "$mgt_bak_pci")"
  fi
  if [[ -n "$mgt_mac" ]]; then
    mgt_mac="$(normalize_mac "$mgt_mac")"
  fi
  if [[ -n "$cltr0_mac" ]]; then
    cltr0_mac="$(normalize_mac "$cltr0_mac")"
  fi
  if [[ -n "$host_mac" ]]; then
    host_mac="$(normalize_mac "$host_mac")"
  fi
  if [[ -n "$mgt_bak_mac" ]]; then
    mgt_bak_mac="$(normalize_mac "$mgt_bak_mac")"
  fi

  # Check PCI duplicates (if PCI is available)
  if [[ -n "$mgt_pci" && -n "$cltr0_pci" && "$mgt_pci" == "$cltr0_pci" ]]; then
    log "[ERROR] Duplicate identity: mgt and cltr0 share the same PCI: ${mgt_pci}"
    return 1
  fi
  if [[ -n "$mgt_pci" && -n "$host_pci" && "$mgt_pci" == "$host_pci" ]]; then
    log "[ERROR] Duplicate identity: mgt and hostmgmt share the same PCI: ${mgt_pci}"
    return 1
  fi
  if [[ -n "$cltr0_pci" && -n "$host_pci" && "$cltr0_pci" == "$host_pci" ]]; then
    log "[ERROR] Duplicate identity: cltr0 and hostmgmt share the same PCI: ${cltr0_pci}"
    return 1
  fi

  # Management bond backup slave (active-passive): must differ from mgt primary, cltr0, host
  if [[ -n "$mgt_bak_pci" ]]; then
    if [[ -n "$mgt_pci" && "$mgt_bak_pci" == "$mgt_pci" ]]; then
      log "[ERROR] Duplicate identity: mgt primary and backup share the same PCI: ${mgt_pci}"
      return 1
    fi
    if [[ -n "$cltr0_pci" && "$mgt_bak_pci" == "$cltr0_pci" ]]; then
      log "[ERROR] Duplicate identity: mgt backup and cltr0 share the same PCI: ${mgt_bak_pci}"
      return 1
    fi
    if [[ -n "$host_pci" && "$mgt_bak_pci" == "$host_pci" ]]; then
      log "[ERROR] Duplicate identity: mgt backup and hostmgmt share the same PCI: ${mgt_bak_pci}"
      return 1
    fi
  fi

  # Check MAC duplicates (if PCI is not available, use MAC)
  if [[ -z "$mgt_pci" && -z "$cltr0_pci" ]]; then
    if [[ -n "$mgt_mac" && -n "$cltr0_mac" && "$mgt_mac" == "$cltr0_mac" ]]; then
      log "[ERROR] Duplicate identity: mgt and cltr0 share the same MAC: ${mgt_mac}"
      return 1
    fi
  fi
  if [[ -z "$mgt_pci" && -z "$host_pci" ]]; then
    if [[ -n "$mgt_mac" && -n "$host_mac" && "$mgt_mac" == "$host_mac" ]]; then
      log "[ERROR] Duplicate identity: mgt and hostmgmt share the same MAC: ${mgt_mac}"
      return 1
    fi
  fi
  if [[ -z "$cltr0_pci" && -z "$host_pci" ]]; then
    if [[ -n "$cltr0_mac" && -n "$host_mac" && "$cltr0_mac" == "$host_mac" ]]; then
      log "[ERROR] Duplicate identity: cltr0 and hostmgmt share the same MAC: ${cltr0_mac}"
      return 1
    fi
  fi

  if [[ -n "$mgt_bak_mac" ]]; then
    if [[ -z "$mgt_pci" && -z "$cltr0_pci" && -n "$mgt_mac" && -n "$cltr0_mac" && "$mgt_bak_mac" == "$cltr0_mac" ]]; then
      log "[ERROR] Duplicate identity: mgt backup and cltr0 share the same MAC: ${mgt_bak_mac}"
      return 1
    fi
    if [[ -z "$mgt_pci" && -z "$host_pci" && -n "$mgt_mac" && -n "$host_mac" && "$mgt_bak_mac" == "$host_mac" ]]; then
      log "[ERROR] Duplicate identity: mgt backup and hostmgmt share the same MAC: ${mgt_bak_mac}"
      return 1
    fi
    if [[ -n "$mgt_mac" && "$mgt_bak_mac" == "$mgt_mac" ]]; then
      log "[ERROR] Duplicate identity: mgt primary and backup share the same MAC: ${mgt_mac}"
      return 1
    fi
  fi

  return 0
}

list_disk_candidates() {
  local roots inventory name type ro rm size model
  roots=$(dp_root_disks) || { log '[ERROR] Root disk ancestry unresolved.' >&2; return 1; }
  inventory=$(lsblk -dn -o KNAME,TYPE,RO,RM,SIZE,MODEL) || return 1
  while read -r name type ro rm size model; do
    [[ "$type" == disk && "$ro" == 0 && "$rm" == 0 && "$size" != 0B ]] || continue
    grep -Fxq "$name" <<< "$roots" && continue
    printf '%s %s_%s\n' "$name" "$size" "${model// /_}"
  done <<< "$inventory"
  return 0
}

#######################################
# DRY-RUN skeleton implementations for each STEP
# (actual logic not yet implemented here)
#######################################

step_01_hw_detect() {
  log "[STEP 01] Detect and select hardware / NIC / disks"

  # Load latest config (optional, avoid failure)
  if type load_config >/dev/null 2>&1; then
    load_config
  fi

  # Set defaults to avoid set -u issues (empty when undefined)
  : "${MGT_NIC:=}"
  : "${MGT_REDUNDANCY_MODE:=single}"
  : "${MGT_ACTIVE_NIC:=}"
  : "${MGT_PASSIVE_NIC:=}"
  : "${CLTR0_NIC:=}"
  : "${HOST_NIC:=}"
  : "${DATA_SSD_LIST:=}"

  local mgt_mode="${MGT_REDUNDANCY_MODE:-single}"
  if [[ "${mgt_mode}" != "single" && "${mgt_mode}" != "active-passive" ]]; then
    mgt_mode="single"
  fi

  ########################
  # 0) Reuse existing selections?
  ########################
  local mgt_display cltr0_display host_display
  mgt_display="${MGT_NIC_EFFECTIVE:-${MGT_NIC}}"
  cltr0_display="${CLTR0_NIC_EFFECTIVE:-${CLTR0_NIC}}"
  host_display="${HOST_NIC_EFFECTIVE:-${HOST_NIC}}"

  if [[ "${mgt_mode}" == "single" ]] && \
     [[ -n "${MGT_NIC}" && -n "${CLTR0_NIC}" && -n "${HOST_NIC}" && -n "${DATA_SSD_LIST}" ]]; then
    set +e
    whiptail_yesno "STEP 01 - Reuse previous selections" "The following values are already set:\n\n- MGT_REDUNDANCY_MODE: ${mgt_mode}\n- MGT_NIC: ${mgt_display}\n- CLTR0_NIC: ${cltr0_display}\n- HOST_NIC: ${host_display}\n- DATA_SSD_LIST: ${DATA_SSD_LIST}\n\nReuse these and skip STEP 01?\n\n(Choose No to re-select NICs/disks.)"
    local reuse_rc=$?
    set -e

    if [[ ${reuse_rc} -eq 0 ]]; then
      log "User chose to reuse existing STEP 01 selections (skip STEP 01)."
      save_config_var "MGT_NIC"       "${MGT_NIC}"
      save_config_var "CLTR0_NIC"     "${CLTR0_NIC}"
      save_config_var "HOST_NIC"      "${HOST_NIC}"
      save_config_var "DATA_SSD_LIST" "${DATA_SSD_LIST}"
      return 0
    fi
  elif [[ "${mgt_mode}" == "active-passive" ]] && \
       [[ -n "${MGT_ACTIVE_NIC}" && -n "${MGT_PASSIVE_NIC}" && -n "${CLTR0_NIC}" && -n "${HOST_NIC}" && -n "${DATA_SSD_LIST}" ]]; then
    set +e
    whiptail_yesno "STEP 01 - Reuse previous selections" "The following values are already set:\n\n- MGT_REDUNDANCY_MODE: active-passive\n- Logical mgt: mgt (bond)\n- MGT active NIC:  ${MGT_ACTIVE_NIC}\n- MGT passive NIC: ${MGT_PASSIVE_NIC}\n- CLTR0_NIC: ${cltr0_display}\n- HOST_NIC: ${host_display}\n- DATA_SSD_LIST: ${DATA_SSD_LIST}\n\nReuse these and skip STEP 01?\n\n(Choose No to re-select NICs/disks.)"
    local reuse_rc=$?
    set -e
    if [[ ${reuse_rc} -eq 0 ]]; then
      log "User chose to reuse existing STEP 01 selections (skip STEP 01)."
      save_config_var "MGT_NIC"       "${MGT_NIC:-mgt}"
      save_config_var "MGT_ACTIVE_NIC" "${MGT_ACTIVE_NIC}"
      save_config_var "MGT_PASSIVE_NIC" "${MGT_PASSIVE_NIC}"
      save_config_var "CLTR0_NIC"     "${CLTR0_NIC}"
      save_config_var "HOST_NIC"      "${HOST_NIC}"
      save_config_var "DATA_SSD_LIST" "${DATA_SSD_LIST}"
      return 0
    fi
  fi


  ########################
  # 1) List NIC candidates
  ########################
  local nics nic_list nic name idx

  # STEP 01 link scan: temp admin UP + ethtool detection + cleanup
  step01_prepare_link_scan || log "[STEP 01] Link scan completed with warnings (continuing)"

  # Guard against list_nic_candidates failure under set -e
  nics="$(list_nic_candidates || true)"

  if [[ -z "${nics}" ]]; then
    whiptail_msgbox "STEP 01 - NIC detection failed" "No usable NICs found.\n\nCheck ip link output and adjust the script." 12 70
    log "No NIC candidates. Check ip link output."
    return 1
  fi

  nic_list=()
  idx=0
  while IFS= read -r name; do
    # Display link, speed, duplex, IPv4, PCI, driver, and adapter model.
    local ipinfo speed duplex et_out link_state
    local nic_pci nic_driver nic_pci_desc

    # Keep the menu readable by showing IPv4 here. Stable PCI/driver/model
    # information is included in the same description.
    ipinfo=$(ip -o -4 addr show dev "${name}" 2>/dev/null | awk '{print $4}' | paste -sd "," -)
    [[ -z "${ipinfo}" ]] && ipinfo="(no IPv4)"

    # Defaults
    speed="Unknown"
    duplex="Unknown"
    link_state="${STEP01_LINK_STATE[${name}]:-unknown}"

    # Fetch Speed / Duplex via ethtool
    if command -v ethtool >/dev/null 2>&1; then
      # Protect from ethtool failure under set -e
      et_out=$(ethtool "${name}" 2>/dev/null || true)

      # Speed:
      tmp_speed=$(printf '%s\n' "${et_out}" | awk -F': ' '/Speed:/ {print $2; exit}')
      [[ -n "${tmp_speed}" ]] && speed="${tmp_speed}"

      # Duplex:
      tmp_duplex=$(printf '%s\n' "${et_out}" | awk -F': ' '/Duplex:/ {print $2; exit}')
      [[ -n "${tmp_duplex}" ]] && duplex="${tmp_duplex}"
    fi

    nic_pci="$(get_if_pci "${name}")"
    [[ -n "${nic_pci}" ]] && nic_pci="$(normalize_pci "${nic_pci}")"
    nic_driver="$(step01_get_pci_driver "${nic_pci}")"
    [[ -z "${nic_driver}" ]] && nic_driver="none"
    nic_pci_desc="$(step01_get_compact_pci_description "${nic_pci}")"

    nic_list+=("${name}" "link=${link_state}, speed=${speed}, duplex=${duplex}, ip=${ipinfo}, pci=${nic_pci:-unknown}, driver=${nic_driver}, ${nic_pci_desc}")
    ((idx++))
  done <<< "${nics}"

  ########################
  # 2) Select mgt NIC(s)
  ########################
  local mgt_nic=""
  local mgt_nic_active=""
  local mgt_nic_passive=""
  # Use the same wide, bounded NIC display as the AIO/Sensor installer.
  local menu_dims
  menu_dims=$(step01_calc_wide_menu_size "${idx}" 110 8 160)
  local menu_height menu_width menu_list_height
  read -r menu_height menu_width menu_list_height <<< "${menu_dims}"
  local nic_menu_items=()
  local nic_description_width=$((menu_width - 28))
  (( nic_description_width < 12 )) && nic_description_width=12
  step01_copy_menu_with_clipped_descriptions nic_list nic_menu_items 2 "${nic_description_width}"

  if [[ "${mgt_mode}" == "single" ]]; then
    local msg_content="Choose the management (mgt) NIC.\nThis is the external uplink for VM management traffic (NAT/bridge side).\nDo NOT select the hostmgmt NIC here.\nCurrent: ${mgt_display:-<none>}\n"
    local centered_msg
    centered_msg=$(center_menu_message "${msg_content}" "${menu_height}")
    mgt_nic=$(whiptail --title "STEP 01 - Select mgt NIC" \
                       --menu "${centered_msg}" \
                       "${menu_height}" "${menu_width}" "${menu_list_height}" \
                       "${nic_menu_items[@]}" \
                       3>&1 1>&2 2>&3) || {
      log "User canceled mgt NIC selection."
      return 1
    }
    log "Selected mgt NIC: ${mgt_nic}"
    MGT_NIC="${mgt_nic}"
    save_config_var "MGT_NIC" "${MGT_NIC}"
    save_config_var "MGT_NIC_SELECTED" "${mgt_nic}"
    save_config_var "MGT_NIC_PCI" "$(get_if_pci "${mgt_nic}")"
    save_config_var "MGT_NIC_MAC" "$(get_if_mac "${mgt_nic}")"
    save_config_var "MGT_PCI" "$(get_if_pci "${mgt_nic}")"
    save_config_var "MGT_MAC" "$(get_if_mac "${mgt_nic}")"
    save_config_var "MGT_ACTIVE_NIC" ""
    save_config_var "MGT_PASSIVE_NIC" ""
    save_config_var "MGT_ACTIVE_NIC_SELECTED" ""
    save_config_var "MGT_PASSIVE_NIC_SELECTED" ""
    save_config_var "MGT_ACTIVE_NIC_PCI" ""
    save_config_var "MGT_ACTIVE_NIC_MAC" ""
    save_config_var "MGT_PASSIVE_NIC_PCI" ""
    save_config_var "MGT_PASSIVE_NIC_MAC" ""
  else
    local msg_a msg_b centered_a centered_b
    msg_a="Choose the preferred active management NIC (mgtpri).\nIt becomes the primary bond slave (${MGT_BOND_PRIMARY_NAME:-mgtpri}) after STEP 03.\nCurrent: ${MGT_ACTIVE_NIC:-<none>}\n"
    centered_a=$(center_menu_message "${msg_a}" "${menu_height}")
    mgt_nic_active=$(whiptail --title "STEP 01 - Select mgt active NIC (primary)" \
                       --menu "${centered_a}" \
                       "${menu_height}" "${menu_width}" "${menu_list_height}" \
                       "${nic_menu_items[@]}" \
                       3>&1 1>&2 2>&3) || {
      log "User canceled mgt active NIC selection."
      return 1
    }
    msg_b="Choose the backup management NIC (mgtbak).\nFailover slave for the mgt bond.\nMust differ from active: ${mgt_nic_active}\nCurrent: ${MGT_PASSIVE_NIC:-<none>}\n"
    centered_b=$(center_menu_message "${msg_b}" "${menu_height}")
    mgt_nic_passive=$(whiptail --title "STEP 01 - Select mgt passive NIC (backup)" \
                       --menu "${centered_b}" \
                       "${menu_height}" "${menu_width}" "${menu_list_height}" \
                       "${nic_menu_items[@]}" \
                       3>&1 1>&2 2>&3) || {
      log "User canceled mgt passive NIC selection."
      return 1
    }
    if [[ "${mgt_nic_active}" == "${mgt_nic_passive}" ]]; then
      whiptail_msgbox "Error" "Active and passive management NICs must be different.\n\n- active : ${mgt_nic_active}\n- passive: ${mgt_nic_passive}" 12 80
      log "MGT active/passive duplicate selection"
      return 1
    fi
    MGT_NIC="mgt"
    MGT_ACTIVE_NIC="${mgt_nic_active}"
    MGT_PASSIVE_NIC="${mgt_nic_passive}"
    save_config_var "MGT_NIC" "mgt"
    save_config_var "MGT_ACTIVE_NIC" "${MGT_ACTIVE_NIC}"
    save_config_var "MGT_PASSIVE_NIC" "${MGT_PASSIVE_NIC}"
    save_config_var "MGT_ACTIVE_NIC_SELECTED" "${mgt_nic_active}"
    save_config_var "MGT_PASSIVE_NIC_SELECTED" "${mgt_nic_passive}"
    save_config_var "MGT_ACTIVE_NIC_PCI" "$(get_if_pci "${mgt_nic_active}")"
    save_config_var "MGT_ACTIVE_NIC_MAC" "$(get_if_mac "${mgt_nic_active}")"
    save_config_var "MGT_PASSIVE_NIC_PCI" "$(get_if_pci "${mgt_nic_passive}")"
    save_config_var "MGT_PASSIVE_NIC_MAC" "$(get_if_mac "${mgt_nic_passive}")"
    save_config_var "MGT_NIC_PCI" "$(get_if_pci "${mgt_nic_active}")"
    save_config_var "MGT_NIC_MAC" "$(get_if_mac "${mgt_nic_active}")"
    save_config_var "MGT_NIC_SELECTED" "${mgt_nic_active}"
    save_config_var "MGT_PCI" "$(get_if_pci "${mgt_nic_active}")"
    save_config_var "MGT_MAC" "$(get_if_mac "${mgt_nic_active}")"
    log "Selected mgt bond: active=${mgt_nic_active} passive=${mgt_nic_passive} (logical mgt)"
  fi

  ########################
  # 3) Select HOST access NIC (for direct KVM host access only)
  ########################
  local host_nic
  # Calculate menu size dynamically (reuse same calculation as mgt/cltr0 NIC)
  menu_dims=$(step01_calc_wide_menu_size "${idx}" 110 8 160)
  read -r menu_height menu_width menu_list_height <<< "${menu_dims}"

  # Center-align the menu message
  local msg_content="Select NIC for direct access (hostmgmt) to the KVM host only.\nThis is NOT the mgt NIC. It is used for host access (no VM NAT).\nIt will be configured as 192.168.0.100/24 without gateway.\n\nCurrent setting: ${HOST_NIC:-<none>}\n"
  local centered_msg
  centered_msg=$(center_menu_message "${msg_content}" "${menu_height}")

  host_nic=$(whiptail --title "STEP 01 - Select Host Access NIC" \
                      --menu "${centered_msg}" \
                      "${menu_height}" "${menu_width}" "${menu_list_height}" \
                      "${nic_menu_items[@]}" \
                      3>&1 1>&2 2>&3) || {
    log "User canceled HOST_NIC selection."
    return 1
  }

  # Prevent duplicates (same NIC as mgt/cltr0 is not allowed)
  if [[ "${mgt_mode}" == "single" ]]; then
    if [[ "${host_nic}" == "${MGT_NIC}" || "${host_nic}" == "${CLTR0_NIC}" ]]; then
      whiptail_msgbox "Error" "HOST_NIC cannot be the same as MGT_NIC or CLTR0_NIC.\n\n- MGT_NIC : ${MGT_NIC}\n- CLTR0_NIC: ${CLTR0_NIC}\n- HOST_NIC : ${host_nic}" 12 80
      log "HOST_NIC duplicate selection: ${host_nic}"
      return 1
    fi
  else
    if [[ "${host_nic}" == "${MGT_ACTIVE_NIC}" || "${host_nic}" == "${MGT_PASSIVE_NIC}" || "${host_nic}" == "${CLTR0_NIC}" ]]; then
      whiptail_msgbox "Error" "HOST_NIC cannot match mgt active/passive or CLTR0_NIC.\n\n- MGT active : ${MGT_ACTIVE_NIC}\n- MGT passive: ${MGT_PASSIVE_NIC}\n- CLTR0_NIC: ${CLTR0_NIC}\n- HOST_NIC : ${host_nic}" 14 80
      log "HOST_NIC duplicate selection: ${host_nic}"
      return 1
    fi
  fi

  log "Selected HOST_NIC: ${host_nic}"
  HOST_NIC="${host_nic}"
  save_config_var "HOST_NIC" "${HOST_NIC}"
  # Save stable identity for hostmgmt NIC (PCI/MAC - hardware identifiers)
  save_config_var "HOST_NIC_SELECTED" "${host_nic}"
  save_config_var "HOST_NIC_PCI" "$(get_if_pci "${host_nic}")"
  save_config_var "HOST_NIC_MAC" "$(get_if_mac "${host_nic}")"
  # Compatibility
  save_config_var "HOST_PCI" "$(get_if_pci "${host_nic}")"
  save_config_var "HOST_MAC" "$(get_if_mac "${host_nic}")"

  ########################
  # 4) Select cltr0 NIC
  ########################
  # Warn if cltr0 NIC matches mgt NIC
  local cltr0_nic
  # Calculate menu size dynamically (reuse same calculation as mgt NIC)
  menu_dims=$(step01_calc_wide_menu_size "${idx}" 110 8 160)
  read -r menu_height menu_width menu_list_height <<< "${menu_dims}"

  # Center-align the menu message based on terminal height
  local msg_content="Select NIC for cluster (cltr0).\n\nUsing a different NIC from mgt is recommended.\nCurrent: ${cltr0_display:-<none>}\n"
  local centered_msg
  centered_msg=$(center_menu_message "${msg_content}" "${menu_height}")

  cltr0_nic=$(whiptail --title "STEP 01 - Select cltr0 NIC" \
                      --menu "${centered_msg}" \
                      "${menu_height}" "${menu_width}" "${menu_list_height}" \
                      "${nic_menu_items[@]}" \
                      3>&1 1>&2 2>&3) || {
    log "User canceled cltr0 NIC selection."
    return 1
  }

  if [[ "${cltr0_nic}" == "${host_nic}" ]]; then
    whiptail_msgbox "Error" "cltr0 NIC cannot be the same as HOST_NIC.\n\n- HOST_NIC : ${host_nic}\n- CLTR0_NIC: ${cltr0_nic}" 12 80
    log "CLTR0_NIC duplicate selection: ${cltr0_nic}"
    return 1
  fi

  if [[ "${mgt_mode}" == "single" ]]; then
    if [[ "${cltr0_nic}" == "${mgt_nic}" ]]; then
      set +e
      whiptail_yesno "Warning" "mgt NIC and cltr0 NIC are identical.\nThis is not recommended.\nContinue anyway?"
      local warn_rc=$?
      set -e
      if [[ ${warn_rc} -ne 0 ]]; then
        log "User canceled configuration with identical NICs."
        return 2
      fi
    fi
  else
    if [[ "${cltr0_nic}" == "${MGT_ACTIVE_NIC}" || "${cltr0_nic}" == "${MGT_PASSIVE_NIC}" ]]; then
      whiptail_msgbox "Error" "cltr0 NIC cannot be the same as mgt active or passive NIC.\n\n- MGT active : ${MGT_ACTIVE_NIC}\n- MGT passive: ${MGT_PASSIVE_NIC}\n- CLTR0_NIC: ${cltr0_nic}\n\nSelect a different NIC for cltr0." 14 80
      log "CLTR0_NIC duplicates mgt bond member: ${cltr0_nic}"
      return 1
    fi
  fi

  log "Selected cltr0 NIC: ${cltr0_nic}"
  CLTR0_NIC="${cltr0_nic}"
  save_config_var "CLTR0_NIC" "${CLTR0_NIC}"   ### Change 3
  # Save stable identity for cltr0 NIC (PCI/MAC - hardware identifiers)
  save_config_var "CLTR0_NIC_SELECTED" "${cltr0_nic}"
  save_config_var "CLTR0_NIC_PCI" "$(get_if_pci "${cltr0_nic}")"
  save_config_var "CLTR0_NIC_MAC" "$(get_if_mac "${cltr0_nic}")"
  # Compatibility
  save_config_var "CLTR0_PCI" "$(get_if_pci "${cltr0_nic}")"
  save_config_var "CLTR0_MAC" "$(get_if_mac "${cltr0_nic}")"

  ########################
  # 5) Select SSDs for data
  ########################

  # Initialize variables
  local root_info="OS Disk: detection failed (needs check)"
  local disk_list=()
  local all_disks

  # List all physical disks (exclude loop, ram; include only type disk)
  # Output format: NAME SIZE MODEL
  all_disks=$(lsblk -d -n -o NAME,SIZE,MODEL,TYPE | awk '$4=="disk" {print $1, $2, $3}')

  if [[ -z "${all_disks}" ]]; then
    whiptail_msgbox "STEP 01 - Disk detection failed" "No physical disks found.\nCheck lsblk output." 12 70
    return 1
  fi

  # Iterate over disks
  while read -r d_name d_size d_model; do
  # Check if any child of the disk (/dev/d_name) is mounted at /, /boot, or /boot/efi
  # Using lsblk -r (raw) to inspect all children mountpoints
  if lsblk "/dev/${d_name}" -r -o MOUNTPOINT | grep -qE "^(/|/boot|/boot/efi)$"; then
    # OS disk found -> omit from list; keep for notice
    root_info="OS Disk: ${d_name} (${d_size}) ${d_model} -> Ubuntu Linux (excluded)"
  else
    # Data disk candidate -> add to checklist
    # Preserve ON/OFF if already selected
    local flag="OFF"
    for selected in ${DATA_SSD_LIST}; do
      if [[ "${selected}" == "${d_name}" ]]; then
        flag="ON"
        break
      fi
    done

    # Append to whiptail list
    # Display as: "sda" "1.7T_model" "OFF"
      disk_list+=("${d_name}" "${d_size}_${d_model}" "${flag}")
    fi
  done <<< "${all_disks}"

  # If no data disk candidates (e.g., only one OS disk)
  if [[ ${#disk_list[@]} -eq 0 ]]; then
    whiptail_msgbox "Warning" "No additional disks available for data.\n\nDetected OS disk:\n${root_info}" 12 70
    return 1
  fi

  # Build guidance message
  local msg_guide="Select disks for LVM/ES data.\n(Space: toggle, Enter: confirm)\n\n"
  msg_guide+="==================================================\n"
  msg_guide+=" [System protection] ${root_info}\n"
  msg_guide+="==================================================\n\n"
  msg_guide+="Select data disks from the list below:"

  # Calculate menu size dynamically for disk selection
  local disk_count=$(( ${#disk_list[@]} / 3 ))  # Each disk has 3 elements (name, desc, flag)
  menu_dims=$(calc_menu_size "${disk_count}" 90 8)
  read -r menu_height menu_width menu_list_height <<< "${menu_dims}"

  # Center-align the menu message based on terminal height
  local centered_msg
  centered_msg=$(center_menu_message "${msg_guide}\n" "${menu_height}")

  local selected_disks
  selected_disks=$(whiptail --title "STEP 01 - Select data disks" \
                             --checklist "${centered_msg}" \
                             "${menu_height}" "${menu_width}" "${menu_list_height}" \
                             "${disk_list[@]}" \
                             3>&1 1>&2 2>&3) || {
    log "User canceled disk selection."
    return 1
  }

  # whiptail output is like "sdb" "sdc" → remove quotes
  selected_disks=$(echo "${selected_disks}" | tr -d '"')

  if [[ -z "${selected_disks}" ]]; then
    whiptail_msgbox "Warning" "No disks selected.\nCannot proceed with LVM configuration." 10 70
    log "No data disk selected."
    return 1
  fi

  log "Selected data disks: ${selected_disks}"
  DATA_SSD_LIST="${selected_disks}"
  local -a identity_disks=()
  read -r -a identity_disks <<< "$DATA_SSD_LIST"
  DATA_SSD_IDENTITIES=$(dp_disk_identities "${identity_disks[@]}" | sort | xargs) || { log '[ERROR] Cannot establish stable data disk identities.'; return 1; }
  save_config_var "DATA_SSD_LIST" "${DATA_SSD_LIST}" || return 1


  ########################
  # 5) Show summary
  ########################
  local summary
  if [[ "${mgt_mode}" == "single" ]]; then
    summary=$(cat <<EOF
═══════════════════════════════════════════════════════════
  STEP 01: Hardware Detection and Selection - Complete
═══════════════════════════════════════════════════════════

✅ SELECTED HARDWARE:
  • MGT_REDUNDANCY_MODE:      ${mgt_mode}
  • Management NIC (mgt):     ${MGT_NIC}
  • Cluster NIC (cltr0):      ${CLTR0_NIC}
  • Host access NIC:          ${HOST_NIC} (will set 192.168.0.100/24, no gateway in STEP 03)
  • Data disks (LVM):         ${DATA_SSD_LIST}

📁 CONFIGURATION:
  • Config file: ${CONFIG_FILE}
  • Settings saved successfully

💡 IMPORTANT NOTES:
  • These selections will be used in subsequent steps
  • STEP 03 will configure network using mgt NIC
  • STEP 07 will configure LVM using selected data disks
  • To change selections, re-run STEP 01

📝 NEXT STEPS:
  • Proceed to STEP 02 (HWE Kernel Installation)
EOF
)
  else
    summary=$(cat <<EOF
═══════════════════════════════════════════════════════════
  STEP 01: Hardware Detection and Selection - Complete
═══════════════════════════════════════════════════════════

✅ SELECTED HARDWARE:
  • MGT_REDUNDANCY_MODE:      active-passive (Linux bonding active-backup)
  • Logical management iface: mgt (bond master after STEP 03 / reboot)
  • MGT active NIC (mgtpri):  ${MGT_ACTIVE_NIC}
  • MGT passive NIC (mgtbak): ${MGT_PASSIVE_NIC}
  • Cluster NIC (cltr0):      ${CLTR0_NIC}
  • Host access NIC:          ${HOST_NIC} (will set 192.168.0.100/24, no gateway in STEP 03)
  • Data disks (LVM):         ${DATA_SSD_LIST}

📁 CONFIGURATION:
  • Config file: ${CONFIG_FILE}
  • Settings saved successfully

💡 IMPORTANT NOTES:
  • These selections will be used in subsequent steps
  • STEP 03 will write bond + udev; reboot applies mgt/mgtpri/mgtbak
  • STEP 07 will configure LVM using selected data disks
  • To change selections, re-run STEP 01

📝 NEXT STEPS:
  • Proceed to STEP 02 (HWE Kernel Installation)
EOF
)
  fi

  whiptail_msgbox "STEP 01 complete" "${summary}"

  ### Optional: save once more for safety
  if type save_config >/dev/null 2>&1; then
    save_config
  fi

  # When successful, caller will persist state via save_state
}


step_02_hwe_kernel() {
  log "[STEP 02] Install HWE kernel"
  load_config

  local pkg_name="linux-generic-hwe-24.04"
  local tmp_status="/tmp/xdr_step02_status.txt"

  #######################################
  # 0) Check current kernel / package state
  #######################################
  local cur_kernel hwe_installed hwe_status_detail
  cur_kernel=$(uname -r 2>/dev/null || echo "unknown")

  # Check HWE package installation status
  # Check if linux-image-generic-hwe-24.04 is installed via dpkg -l | grep hwe
  hwe_installed="no"
  hwe_status_detail="not installed"

  if dpkg -l 2>/dev/null | grep hwe | grep -q "linux-image-generic-hwe-24.04"; then
    hwe_installed="yes"
    hwe_status_detail="HWE kernel installed (linux-image-generic-hwe-24.04)"
  fi

  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 02: HWE (Hardware Enablement) Kernel Installation"
    echo "═══════════════════════════════════════════════════════════"
    echo
    echo "📋 CURRENT STATUS:"
    echo "  • Current kernel version: ${cur_kernel}"
    echo "  • HWE kernel status: ${hwe_installed}"
    if [[ "${hwe_installed}" == "yes" ]]; then
      echo "    ✅ ${hwe_status_detail}"
    else
      echo "    ⚠️  ${hwe_status_detail}"
      echo "    Expected package: ${pkg_name}"
    fi
    echo
    echo "🔧 ACTIONS TO BE PERFORMED:"
    echo "  1. Update package lists (apt update)"
    echo "  2. Upgrade all packages (apt full-upgrade -y)"
    echo "  3. Install HWE kernel package (${pkg_name})"
    echo "     └─ Will be skipped if already installed"
    echo
    echo "⚠️  IMPORTANT NOTES:"
    echo "  • Even after installing the new HWE kernel, it will NOT take effect"
    echo "    until the system is rebooted"
    echo "  • The current kernel (${cur_kernel}) will remain active until reboot"
    echo "  • Automatic reboot will occur after STEP 03 completes"
    echo "  • There will be a second reboot after STEP 05 completes"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes will be made"
    fi
  } > "${tmp_status}"


  # After computing cur_kernel/hwe_installed, show summary textbox

  if [[ "${hwe_installed}" == "yes" ]]; then
    local skip_msg="HWE kernel is already detected on this system.\n\n"
    skip_msg+="Status: ${hwe_status_detail}\n"
    skip_msg+="Current kernel: ${cur_kernel}\n\n"
    skip_msg+="Do you want to skip this STEP?\n\n"
    skip_msg+="(Yes: Skip / No: Continue with package update and verification)"

    # Temporarily disable set -e to handle cancel gracefully
    set +e
    whiptail_yesno "STEP 02 - HWE Kernel Already Detected" "${skip_msg}" 18 80
    local skip_rc=$?
    set -e

    if [[ ${skip_rc} -eq 0 ]]; then
      log "User chose to skip STEP 02 entirely (HWE kernel already detected: ${hwe_status_detail})."
      return 3
    elif [[ ${skip_rc} -ne 1 ]]; then
      return 2
    fi
  fi


  show_textbox "STEP 02 - HWE kernel overview" "${tmp_status}"

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail_yesno "STEP 02 - confirmation" "Proceed with these actions?\n\n(Yes: continue / No: cancel)"
  local confirm_rc=$?
  set -e

  if [[ ${confirm_rc} -ne 0 ]]; then
    log "User canceled STEP 02 execution."
    return 2  # Return 2 to indicate cancellation
  fi


  #######################################
  # 1) apt update / full-upgrade
  #######################################
  log "[STEP 02] Running apt update / full-upgrade"
  run_cmd "sudo apt update" || return 1
  run_cmd "sudo DEBIAN_FRONTEND=noninteractive apt full-upgrade -y" || return 1
  #######################################
  # 2) Install HWE kernel package
  #######################################
  if [[ "${hwe_installed}" == "yes" ]]; then
    log "[STEP 02] ${pkg_name} already installed → skipping install"
  else
    log "[STEP 02] Installing ${pkg_name}"
    run_cmd "sudo DEBIAN_FRONTEND=noninteractive apt install -y ${pkg_name}" || return 1
  fi

  #######################################
  # 3) Post-install summary
  #######################################
  local new_kernel hwe_now hwe_now_detail
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    # In DRY-RUN we don't install; reuse existing uname -r and status
    new_kernel="${cur_kernel}"
    hwe_now="${hwe_installed}"
    hwe_now_detail="${hwe_status_detail}"
  else
    # In real run, re-check current kernel and HWE package status
    new_kernel=$(uname -r 2>/dev/null || echo "unknown")
    hwe_now="no"
    hwe_now_detail="not installed"

    # Re-check HWE status: Check if linux-image-generic-hwe-24.04 is installed via dpkg -l | grep hwe
    if dpkg -l 2>/dev/null | grep hwe | grep -q "linux-image-generic-hwe-24.04"; then
      hwe_now="yes"
      hwe_now_detail="HWE kernel installed (linux-image-generic-hwe-24.04)"
    fi
  fi

  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 02: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
    fi
    echo "📊 KERNEL STATUS:"
    echo "  • Previous kernel: ${cur_kernel}"
    echo "  • Current kernel:  ${new_kernel}"
    echo "  • HWE kernel status: ${hwe_now}"
    if [[ "${hwe_now}" == "yes" ]]; then
      echo "    ✅ ${hwe_now_detail}"
    else
      echo "    ⚠️  ${hwe_now_detail}"
      echo "    Expected package: ${pkg_name}"
    fi
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "ℹ️  In real execution mode, the HWE kernel would be installed"
      echo "   and activated after the next reboot."
    else
      if [[ "${hwe_now}" == "yes" ]]; then
        echo "✅ HWE kernel package is now installed"
      else
        echo "⚠️  HWE kernel package installation status: ${hwe_now}"
      fi
    fi
    echo
    echo "📝 NEXT STEPS:"
    echo "  • The new HWE kernel is installed but NOT yet active"
    echo "  • Current kernel (${new_kernel}) remains active until reboot"
    echo "  • The new HWE kernel will become active after the first reboot"
    echo "  • Automatic reboot will occur after STEP 03 completes"
    echo "    (if AUTO_REBOOT_AFTER_STEP_ID includes '03_nic_ifupdown')"
    echo "  • A second reboot will occur after STEP 05 completes"
    echo "    (if AUTO_REBOOT_AFTER_STEP_ID includes '05_kernel_tuning')"
    echo
    echo "💡 TIP: You can verify the new kernel after reboot with:"
    echo "   uname -r"
  } > "${tmp_status}"


  [[ "${DRY_RUN}" -eq 1 || "${hwe_now}" == yes ]] || { log "[ERROR] HWE package verification failed."; return 1; }
  show_textbox "STEP 02 summary" "${tmp_status}"

  # Reboot happens once after STEP 05 via common logic (AUTO_REBOOT_AFTER_STEP_ID)
  log "[STEP 02] HWE kernel step completed. New kernel applies after host reboot."

  return 0
}


#######################################
# STEP 03 - Bridge Mode (Cluster Interface)
#######################################
step_03_bridge_mode() {
  log "[STEP 03 Bridge Mode] Preparing persistent cluster bridge config (Declarative, no runtime network changes)"
  load_config

  if [[ -z "${CLTR0_NIC:-}" ]]; then
    whiptail_msgbox "STEP 03 - Bridge Mode" "CLTR0_NIC is not configured.\n\nSelect cluster NIC in STEP 01 first." 12 70
    log "CLTR0_NIC missing; cannot proceed."
    return 1
  fi

  local bridge_name="${CLUSTER_BRIDGE_NAME:-br-cluster}"

  #######################################
  # 1) Resolve selected NICs by identity (sysfs-only presence check)
  # NOTE: Do NOT use ip/link/addr/route/ifup/ifdown in STEP 03.
  #######################################
  local desired_cltr0_if desired_mgt_if
  desired_cltr0_if="$(resolve_ifname_by_identity "${CLTR0_NIC_PCI:-}" "${CLTR0_NIC_MAC:-}")"
  desired_mgt_if="$(resolve_ifname_by_identity "${MGT_NIC_PCI:-}" "${MGT_NIC_MAC:-}")"

  [[ -z "${desired_cltr0_if}" ]] && desired_cltr0_if="${CLTR0_NIC}"
  [[ -z "${desired_mgt_if}" ]] && desired_mgt_if="${MGT_NIC:-}"

  if [[ ! -d "/sys/class/net/${desired_cltr0_if}" ]]; then
    whiptail_msgbox "STEP 03 - Bridge Mode" "Cannot find selected cluster NIC in the system.\n\nSelected: ${CLTR0_NIC}\nResolved: ${desired_cltr0_if}\nPCI: ${CLTR0_NIC_PCI:-<none>}\nMAC: ${CLTR0_NIC_MAC:-<none>}\n\nRe-run STEP 01 and select the correct NIC." 16 85
    log "[ERROR] Cluster NIC not found in /sys/class/net: ${desired_cltr0_if}"
    return 1
  fi

  # Prevent selecting the same physical NIC for mgt and cluster (prefer identity compare)
  local br_mgt_mode="${MGT_REDUNDANCY_MODE:-single}"
  if [[ "${br_mgt_mode}" == "active-passive" ]]; then
    local br_pri br_bak
    br_pri="$(resolve_ifname_by_identity "${MGT_ACTIVE_NIC_PCI:-}" "${MGT_ACTIVE_NIC_MAC:-}")"
    br_bak="$(resolve_ifname_by_identity "${MGT_PASSIVE_NIC_PCI:-}" "${MGT_PASSIVE_NIC_MAC:-}")"
    [[ -z "${br_pri}" ]] && br_pri="${MGT_ACTIVE_NIC:-}"
    [[ -z "${br_bak}" ]] && br_bak="${MGT_PASSIVE_NIC:-}"
    if [[ -n "${MGT_ACTIVE_NIC_PCI:-}" && -n "${CLTR0_NIC_PCI:-}" && "${MGT_ACTIVE_NIC_PCI}" == "${CLTR0_NIC_PCI}" ]]; then
      whiptail_msgbox "STEP 03 - Bridge Mode" "Cluster NIC and an mgt bond member cannot be the same physical NIC (same PCI).\n\nMGT active PCI: ${MGT_ACTIVE_NIC_PCI}\nCLTR0 PCI: ${CLTR0_NIC_PCI}\n\nPlease select different NICs in STEP 01." 14 80
      log "[ERROR] Duplicate PCI: mgt active and cltr0"
      return 1
    fi
    if [[ -n "${MGT_PASSIVE_NIC_PCI:-}" && -n "${CLTR0_NIC_PCI:-}" && "${MGT_PASSIVE_NIC_PCI}" == "${CLTR0_NIC_PCI}" ]]; then
      whiptail_msgbox "STEP 03 - Bridge Mode" "Cluster NIC and an mgt bond member cannot be the same physical NIC (same PCI).\n\nMGT passive PCI: ${MGT_PASSIVE_NIC_PCI}\nCLTR0 PCI: ${CLTR0_NIC_PCI}\n\nPlease select different NICs in STEP 01." 14 80
      log "[ERROR] Duplicate PCI: mgt passive and cltr0"
      return 1
    fi
    if [[ -z "${MGT_ACTIVE_NIC_PCI:-}" && -z "${MGT_PASSIVE_NIC_PCI:-}" ]]; then
      if [[ "${desired_cltr0_if}" == "${br_pri}" || "${desired_cltr0_if}" == "${br_bak}" ]]; then
        whiptail_msgbox "STEP 03 - Bridge Mode" "Cluster NIC and Management bond member cannot be the same interface.\n\nCLTR0: ${desired_cltr0_if}\n\nPlease select different NICs in STEP 01." 12 75
        log "[ERROR] Duplicate ifname: cltr0 vs mgt bond member"
        return 1
      fi
    fi
  else
    if [[ -n "${MGT_NIC_PCI:-}" && -n "${CLTR0_NIC_PCI:-}" && "${MGT_NIC_PCI}" == "${CLTR0_NIC_PCI}" ]]; then
      whiptail_msgbox "STEP 03 - Bridge Mode" "Cluster NIC and Management NIC cannot be the same physical NIC (same PCI).\n\nMGT PCI: ${MGT_NIC_PCI}\nCLTR0 PCI: ${CLTR0_NIC_PCI}\n\nPlease select different NICs in STEP 01." 14 80
      log "[ERROR] Duplicate PCI selection: mgt and cltr0 are the same (${MGT_NIC_PCI})"
      return 1
    fi
    if [[ -z "${MGT_NIC_PCI:-}" && -n "${desired_mgt_if}" && "${desired_mgt_if}" == "${desired_cltr0_if}" ]]; then
      whiptail_msgbox "STEP 03 - Bridge Mode" "Cluster NIC and Management NIC cannot be the same interface.\n\nMGT: ${desired_mgt_if}\nCLTR0: ${desired_cltr0_if}\n\nPlease select different NICs in STEP 01." 12 75
      log "[ERROR] Duplicate ifname selection: mgt=${desired_mgt_if} cltr0=${desired_cltr0_if}"
      return 1
    fi
  fi

  #######################################
  # 2) Write persistent bridge configuration (interfaces.d)
  # - Use 'cltr0' as the port name because udev will rename the chosen NIC to cltr0 after reboot.
  # - Do NOT embed ip commands (pre-up/post-up) here to keep the config clean.
  #######################################
  log "[STEP 03 Bridge Mode] Writing persistent bridge config under /etc/network/interfaces.d"

  local iface_dir="/etc/network/interfaces.d"
  local bridge_cfg="${iface_dir}/03-${bridge_name}.cfg"
  local bridge_bak="${bridge_cfg}.$(date +%Y%m%d-%H%M%S).bak"

  if [[ "${DRY_RUN}" -eq 0 ]]; then
    mkdir -p "${iface_dir}"
    if [[ -f "${bridge_cfg}" ]]; then
      cp -a "${bridge_cfg}" "${bridge_bak}" || true
      log "Backed up existing ${bridge_cfg}: ${bridge_bak}"
    fi
  fi

  local bridge_content
  bridge_content=$(cat <<EOF
 auto cltr0
 iface cltr0 inet manual

 auto ${bridge_name}
 iface ${bridge_name} inet manual
     bridge_ports cltr0
     bridge_stp off
     bridge_fd 0
EOF
)

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will write to ${bridge_cfg}:\n${bridge_content}"
  else
    printf "%s\n" "${bridge_content}" > "${bridge_cfg}"
    log "[STEP 03 Bridge Mode] Persistent bridge config saved to ${bridge_cfg}"
  fi

  #######################################
  # 3) Ensure /etc/network/interfaces sources interfaces.d
  #######################################
  local iface_file="/etc/network/interfaces"
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    if [[ ! -f "${iface_file}" ]]; then
      printf "%s\n" "source /etc/network/interfaces.d/*" > "${iface_file}"
      printf "%s\n" "" >> "${iface_file}"
      printf "%s\n" "auto lo" >> "${iface_file}"
      printf "%s\n" "iface lo inet loopback" >> "${iface_file}"
      log "[STEP 03 Bridge Mode] Created ${iface_file} with source line"
    else
      if ! grep -qE '^[[:space:]]*source[[:space:]]+/etc/network/interfaces\.d/\*' "${iface_file}" 2>/dev/null; then
        # Insert at top for deterministic include
        sed -i '1i source /etc/network/interfaces.d/*' "${iface_file}" 2>/dev/null || true
        log "[STEP 03 Bridge Mode] Added source line to ${iface_file}"
      fi
    fi
  fi

  #######################################
  # 4) Summary (declarative)
  #######################################
  local summary
  summary=$(cat <<EOF
 ═══════════════════════════════════════════════════════════
   STEP 03: Bridge Mode Configuration - Prepared
 ═══════════════════════════════════════════════════════════

 ✅ FILES WRITTEN (no runtime network changes):
   • ${bridge_cfg}
     - bridge: ${bridge_name}
     - port  : cltr0 (udev will rename the selected NIC to cltr0 after reboot)

 ✅ NOTES:
   • This step only prepares persistent configuration.
   • The bridge will be created/activated after reboot (or networking restart).
   • VM bridge attach occurs in STEP 12.
EOF
)

  whiptail_msgbox "STEP 03 Bridge Mode prepared" "${summary}"

  log "[STEP 03 Bridge Mode] Declarative bridge configuration finished."
  return 0
}

# Detect rendered mgt mode from existing files (best-effort; no errors).
detect_existing_mgt_render_mode() {
  local mgt_cfg="/etc/network/interfaces.d/01-mgt.cfg"
  if [[ -f "${mgt_cfg}" ]]; then
    if grep -q 'bond-mode active-backup' "${mgt_cfg}" 2>/dev/null; then
      echo "active-passive"
      return 0
    fi
    if grep -qE '^[[:space:]]*iface[[:space:]]+mgt[[:space:]]+inet[[:space:]]+static' "${mgt_cfg}" 2>/dev/null; then
      echo "single"
      return 0
    fi
  fi
  local bond_mod="/etc/modules-load.d/xdr-installer-mgt-bond.conf"
  if [[ -f "${bond_mod}" ]]; then
    echo "active-passive"
    return 0
  fi
  echo "unknown"
  return 0
}

# Normalize CIDR prefix input (accepts "27" or "/27").
step03_normalize_prefix_input() {
  local p="$1"
  p="${p//$'\r'/}"
  p="${p#"${p%%[![:space:]]*}"}"
  p="${p%"${p##*[![:space:]]}"}"
  p="${p#/}"
  [[ "${p}" =~ ^[0-9]+$ ]] || return 1
  (( p >= 1 && p <= 32 )) || return 1
  echo "${p}"
  return 0
}

# Convert prefix length to dotted-decimal netmask.
step03_cidr_to_netmask() {
  local pfx
  pfx="$(step03_normalize_prefix_input "$1")" || return 1
  local mask=$(( 0xffffffff << (32 - pfx) & 0xffffffff ))
  printf "%d.%d.%d.%d\n" \
    $(( (mask>>24) & 255 )) $(( (mask>>16) & 255 )) $(( (mask>>8) & 255 )) $(( mask & 255 ))
}

# Convert dotted-decimal netmask back to prefix length (for defaults on re-run).
step03_netmask_to_prefix() {
  local nm="$1"
  local o1 o2 o3 o4 val cnt expected
  nm="${nm//$'\r'/}"
  nm="${nm#"${nm%%[![:space:]]*}"}"
  nm="${nm%"${nm##*[![:space:]]}"}"
  [[ -n "${nm}" ]] || return 1
  IFS=. read -r o1 o2 o3 o4 <<< "${nm}" || return 1
  [[ "${o1}" =~ ^[0-9]+$ && "${o2}" =~ ^[0-9]+$ && "${o3}" =~ ^[0-9]+$ && "${o4}" =~ ^[0-9]+$ ]] || return 1
  val=$(( (o1<<24) | (o2<<16) | (o3<<8) | o4 ))
  cnt=0
  while (( val > 0 )); do
    cnt=$((cnt + (val & 1)))
    val=$((val >> 1))
  done
  expected=$(( (0xffffffff << (32 - cnt)) & 0xffffffff ))
  (( expected == ( (o1<<24) | (o2<<16) | (o3<<8) | o4 ) )) || return 1
  echo "${cnt}"
  return 0
}

# Read an ifupdown option from a fragment file (indentation-tolerant; safe on mawk).
step03_read_ifupdown_field() {
  local file="$1" key="$2"
  [[ -f "${file}" ]] || return 0
  case "${key}" in
    address|netmask|gateway)
      awk -v k="${key}" '
        $0 ~ "^[[:space:]]*" k "[[:space:]]+" { print $2; exit }
      ' "${file}" 2>/dev/null || true
      ;;
    dns-nameservers)
      awk '
        /^[[:space:]]*dns-nameservers[[:space:]]+/ {
          sub(/^[[:space:]]*dns-nameservers[[:space:]]+/, "")
          print
          exit
        }
      ' "${file}" 2>/dev/null || true
      ;;
    bridge_ports)
      awk '
        /^[[:space:]]*bridge_ports[[:space:]]+/ {
          sub(/^[[:space:]]*bridge_ports[[:space:]]+/, "")
          print
          exit
        }
      ' "${file}" 2>/dev/null || true
      ;;
  esac
}

# Validate 01-mgt.cfg content matches target redundancy mode (after write).
step03_validate_mgt_cfg_written() {
  local mgt_cfg="$1"
  local mode="$2"
  local bn_pri="${3:-mgtpri}"
  local bn_bak="${4:-mgtbak}"
  if [[ ! -f "${mgt_cfg}" ]]; then
    log "[ERROR] STEP 03: ${mgt_cfg} missing after write"
    return 1
  fi
  if [[ "${mode}" == "single" ]]; then
    if grep -qE 'bond-mode|bond-slaves|bond-primary' "${mgt_cfg}" 2>/dev/null; then
      log "[ERROR] STEP 03: single-mode ${mgt_cfg} must not contain bond-mode, bond-slaves, or bond-primary"
      return 1
    fi
  else
    if ! grep -q 'bond-mode active-backup' "${mgt_cfg}" 2>/dev/null; then
      log "[ERROR] STEP 03: active-passive ${mgt_cfg} must contain bond-mode active-backup"
      return 1
    fi
    if ! grep -qF "bond-slaves ${bn_pri} ${bn_bak}" "${mgt_cfg}" 2>/dev/null; then
      log "[ERROR] STEP 03: active-passive ${mgt_cfg} must contain bond-slaves ${bn_pri} ${bn_bak}"
      return 1
    fi
    if ! grep -qF "bond-primary ${bn_pri}" "${mgt_cfg}" 2>/dev/null; then
      log "[ERROR] STEP 03: active-passive ${mgt_cfg} must contain bond-primary ${bn_pri}"
      return 1
    fi
  fi
  return 0
}

# Remove script-owned mgt artifacts before rewriting for single <-> active-passive transition (declarative only; no ip/ifup).
step03_cleanup_previous_mgt_mode() {
  local target_mode="$1"
  local mgt_cfg="/etc/network/interfaces.d/01-mgt.cfg"
  local bond_modfile="/etc/modules-load.d/xdr-installer-mgt-bond.conf"
  local detected
  detected="$(detect_existing_mgt_render_mode)"
  log "[STEP 03] Existing MGT mode: ${detected}"
  log "[STEP 03] Target MGT mode: ${target_mode}"
  if [[ "${detected}" != "${target_mode}" ]]; then
    log "[STEP 03] Cleaning stale MGT configuration for mode transition: ${detected} → ${target_mode}"
  else
    log "[STEP 03] Re-rendering MGT configuration in same mode: ${target_mode}"
  fi
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would remove ${mgt_cfg}"
    if [[ "${target_mode}" == "single" ]]; then
      log "[DRY-RUN] Would remove ${bond_modfile}"
    fi
    return 0
  fi
  rm -f "${mgt_cfg}" 2>/dev/null || true
  if [[ "${target_mode}" == "single" ]]; then
    rm -f "${bond_modfile}" 2>/dev/null || true
  fi
}


step_03_nic_ifupdown() {
  log "[STEP 03] NIC naming / ifupdown switch and network config (Declarative, no runtime ip changes)"
  load_config

  #######################################
  # Design goal:
  # - DO NOT run: ip link / ip addr / ip route (no runtime network changes)
  # - Only write udev + ifupdown config files
  # - Validate by file checks + sysfs presence only
  #######################################

  # Basic sanity checks (must have NIC selections from STEP 01)
  if [[ -z "${MGT_NIC:-}" || -z "${CLTR0_NIC:-}" || -z "${HOST_NIC:-}" ]]; then
    whiptail_msgbox "STEP 03 - Missing NIC settings" "MGT_NIC/CLTR0_NIC/HOST_NIC is not configured.\n\nSelect NICs in STEP 01 first." 12 70
    log "ERROR: Missing NIC settings. Run STEP 01 first."
    return 1
  fi

  # Configuration is the sole mode selector. STEP 03 applies the saved
  # topology to the NIC identities selected in STEP 01, without re-selection.
  local cluster_nic_type="${CLUSTER_NIC_TYPE:-BRIDGE}"
  if [[ "$cluster_nic_type" != BRIDGE && "$cluster_nic_type" != SRIOV ]]; then
    whiptail_msgbox 'STEP 03 - Invalid cluster mode' 'Set Cluster Interface Type in Configuration before running STEP 03.' 12 80
    return 1
  fi
  if [[ "$cluster_nic_type" == SRIOV ]]; then
    local pf
    pf=$(dp_cluster_pf_path) || { log '[ERROR] Selected cluster PF is unavailable. Re-run STEP 01.'; return 1; }
    dp_validate_pf_capacity "$pf" "${CLTR0_NUMVFS:-2}" || {
      whiptail_msgbox 'STEP 03 - SR-IOV unavailable' 'Selected cluster PF cannot supply the configured VFs. Check STEP 01 or change Cluster Interface Type in Configuration.' 12 85
      return 1
    }
  fi
  : "${CLUSTER_BRIDGE_NAME:=br-cluster}"

  local mgt_mode="${MGT_REDUNDANCY_MODE:-single}"
  if [[ "${mgt_mode}" != "single" && "${mgt_mode}" != "active-passive" ]]; then
    mgt_mode="single"
  fi
  local bn_mgt="${MGT_BOND_NAME:-mgt}"
  local bn_pri="${MGT_BOND_PRIMARY_NAME:-mgtpri}"
  local bn_bak="${MGT_BOND_BACKUP_NAME:-mgtbak}"
  local bond_modfile="/etc/modules-load.d/xdr-installer-mgt-bond.conf"

  if [[ "${mgt_mode}" == "active-passive" ]]; then
    if [[ -z "${MGT_ACTIVE_NIC_PCI:-}" || -z "${MGT_PASSIVE_NIC_PCI:-}" ]]; then
      whiptail_msgbox "STEP 03 - Missing mgt bond settings" "active-passive mode requires MGT_ACTIVE_NIC / MGT_PASSIVE_NIC PCI identity from STEP 01.\n\nRe-run STEP 01." 12 78
      log "ERROR: MGT bond PCI identity missing"
      return 1
    fi
  fi

  # Parse existing mgt config from files (best-effort)
  parse_mgt_from_interfaces() {
    local f="/etc/network/interfaces"
    local fd="/etc/network/interfaces.d"
    local ip="" netmask="" gw="" dns=""

    if [[ -f "${fd}/01-mgt.cfg" ]]; then
      ip="$(step03_read_ifupdown_field "${fd}/01-mgt.cfg" "address")"
      netmask="$(step03_read_ifupdown_field "${fd}/01-mgt.cfg" "netmask")"
      gw="$(step03_read_ifupdown_field "${fd}/01-mgt.cfg" "gateway")"
      dns="$(step03_read_ifupdown_field "${fd}/01-mgt.cfg" "dns-nameservers")"
    fi

    if [[ -z "${ip}" && -f "${f}" ]]; then
      ip="$(step03_read_ifupdown_field "${f}" "address")"
      netmask="$(step03_read_ifupdown_field "${f}" "netmask")"
      gw="$(step03_read_ifupdown_field "${f}" "gateway")"
      dns="$(step03_read_ifupdown_field "${f}" "dns-nameservers")"
    fi

    echo "${ip}|${netmask}|${gw}|${dns}"
  }

  #######################################
  # 1) Resolve desired interfaces by identity (PCI/MAC) using sysfs-only helpers
  #######################################
  local resolved_mgt resolved_cltr0 resolved_host
  local desired_mgt_if desired_cltr0_if desired_host_if
  local desired_mgt_pri_if desired_mgt_bak_if
  resolved_cltr0="$(resolve_ifname_by_identity "${CLTR0_NIC_PCI:-}" "${CLTR0_NIC_MAC:-}")"
  resolved_host="$(resolve_ifname_by_identity "${HOST_NIC_PCI:-}" "${HOST_NIC_MAC:-}")"
  desired_cltr0_if="${resolved_cltr0:-${CLTR0_NIC}}"
  desired_host_if="${resolved_host:-${HOST_NIC}}"

  if [[ "${mgt_mode}" == "single" ]]; then
    resolved_mgt="$(resolve_ifname_by_identity "${MGT_NIC_PCI:-}" "${MGT_NIC_MAC:-}")"
    desired_mgt_if="${resolved_mgt:-${MGT_NIC}}"
    if [[ ! -d "/sys/class/net/${desired_mgt_if}" ]]; then
      whiptail_msgbox "STEP 03 - NIC Not Found" "MGT_NIC '${desired_mgt_if}' does not exist on this system.\n\nRe-run STEP 01 and select correct NIC." 12 70
      log "ERROR: MGT_NIC '${desired_mgt_if}' not found in /sys/class/net"
      return 1
    fi
  else
    desired_mgt_pri_if="$(resolve_ifname_by_identity "${MGT_ACTIVE_NIC_PCI:-}" "${MGT_ACTIVE_NIC_MAC:-}")"
    desired_mgt_bak_if="$(resolve_ifname_by_identity "${MGT_PASSIVE_NIC_PCI:-}" "${MGT_PASSIVE_NIC_MAC:-}")"
    [[ -z "${desired_mgt_pri_if}" ]] && desired_mgt_pri_if="${MGT_ACTIVE_NIC:-}"
    [[ -z "${desired_mgt_bak_if}" ]] && desired_mgt_bak_if="${MGT_PASSIVE_NIC:-}"
    if [[ ! -d "/sys/class/net/${desired_mgt_pri_if}" ]]; then
      whiptail_msgbox "STEP 03 - NIC Not Found" "MGT active NIC '${desired_mgt_pri_if}' does not exist on this system.\n\nRe-run STEP 01 and select correct NIC." 12 70
      log "ERROR: MGT active NIC '${desired_mgt_pri_if}' not found in /sys/class/net"
      return 1
    fi
    if [[ ! -d "/sys/class/net/${desired_mgt_bak_if}" ]]; then
      whiptail_msgbox "STEP 03 - NIC Not Found" "MGT passive NIC '${desired_mgt_bak_if}' does not exist on this system.\n\nRe-run STEP 01 and select correct NIC." 12 70
      log "ERROR: MGT passive NIC '${desired_mgt_bak_if}' not found in /sys/class/net"
      return 1
    fi
    desired_mgt_if="${desired_mgt_pri_if}"
  fi

  # Validate existence via sysfs only
  if [[ ! -d "/sys/class/net/${desired_host_if}" ]]; then
    whiptail_msgbox "STEP 03 - NIC Not Found" "HOST_NIC '${desired_host_if}' does not exist on this system.\n\nRe-run STEP 01 and select correct NIC." 12 70
    log "ERROR: HOST_NIC '${desired_host_if}' not found in /sys/class/net"
    return 1
  fi
  if [[ ! -d "/sys/class/net/${desired_cltr0_if}" ]]; then
    whiptail_msgbox "STEP 03 - NIC Not Found" "CLTR0_NIC '${desired_cltr0_if}' does not exist on this system.\n\nRe-run STEP 01 and select correct NIC." 12 70
    log "ERROR: CLTR0_NIC '${desired_cltr0_if}' not found in /sys/class/net"
    return 1
  fi

  #######################################
  # 2) Collect mgt IP settings (NO runtime detection; parse from files/config or ask)
  #######################################
  local parsed ip0 nm0 gw0 dns0
  parsed="$(parse_mgt_from_interfaces)"
  ip0="${parsed%%|*}"; parsed="${parsed#*|}"
  nm0="${parsed%%|*}"; parsed="${parsed#*|}"
  gw0="${parsed%%|*}"; parsed="${parsed#*|}"
  dns0="${parsed}"

  # Config file values override parsed if present (optional)
  local def_ip="${MGT_IP_ADDR:-$ip0}"
  local def_prefix="${MGT_IP_PREFIX:-}"
  local def_gw="${MGT_GW:-$gw0}"
  local def_dns="${MGT_DNS:-$dns0}"

  if [[ -z "${def_prefix}" && -n "${nm0}" ]]; then
    def_prefix="$(step03_netmask_to_prefix "${nm0}" 2>/dev/null || true)"
  fi
  if [[ -z "${def_prefix}" ]]; then
    def_prefix="24"
  fi
  if [[ -z "${def_dns}" ]]; then
    def_dns="8.8.8.8 8.8.4.4"
  fi

  local new_ip new_prefix new_gw new_dns
  new_ip="$(whiptail_inputbox "STEP 03 - mgt IP setup" "Enter IP address for mgt interface.\nExample: 10.4.0.210" "${def_ip}" 10 70)" || return 2
  [[ -z "${new_ip}" ]] && return 1

  while true; do
    new_prefix="$(whiptail_inputbox "STEP 03 - mgt Prefix" "Enter subnet prefix length (/ value).\nExamples: 24, 27, /27" "${def_prefix}" 10 70)" || return 1
    [[ -z "${new_prefix}" ]] && return 1
    if new_prefix="$(step03_normalize_prefix_input "${new_prefix}")"; then
      break
    fi
    whiptail_msgbox "STEP 03 - Invalid prefix" "Invalid subnet prefix.\n\nEnter a number from 1 to 32.\nExamples: 24, 27, /27" 12 75
  done

  new_gw="$(whiptail_inputbox "STEP 03 - gateway" "Enter default gateway IP.\nExample: 10.4.0.254" "${def_gw}" 10 70)" || return 2
  [[ -z "${new_gw}" ]] && return 1

  new_dns="$(whiptail_inputbox "STEP 03 - DNS" "Enter DNS servers separated by spaces.\nExample: 8.8.8.8 8.8.4.4" "${def_dns}" 10 80)" || return 2
  [[ -z "${new_dns}" ]] && return 1

  local netmask
  netmask="$(step03_cidr_to_netmask "${new_prefix}")" || {
    whiptail_msgbox "STEP 03 - Invalid prefix" "Could not convert prefix /${new_prefix} to netmask." 10 70
    return 1
  }

  dp_validate_management_ipv4 "${new_ip}" "${new_prefix}" "${new_gw}" "${new_dns}" || {
    whiptail_msgbox 'STEP 03 - Invalid management network' 'Check IPv4 address, prefix, on-link gateway and DNS addresses.' 12 80
    return 1
  }

  #######################################
  # 3) Build udev rules (declarative only)
  #######################################
  local udev_file="/etc/udev/rules.d/99-custom-ifnames.rules"
  local udev_lib_file="/usr/lib/udev/rules.d/99-custom-ifnames.rules"

  # Determine PCI for udev matching (use stored PCI from STEP 01; fallback to sysfs path)
  local mgt_pci cltr0_pci host_pci mgt_bak_pci=""
  if [[ "${mgt_mode}" == "single" ]]; then
    mgt_pci="${MGT_NIC_PCI:-}"
    if [[ -z "${mgt_pci}" ]]; then
      mgt_pci="$(readlink -f "/sys/class/net/${desired_mgt_if}/device" 2>/dev/null | awk -F'/' '{print $NF}' || true)"
    fi
  else
    mgt_pci="${MGT_ACTIVE_NIC_PCI:-}"
    mgt_bak_pci="${MGT_PASSIVE_NIC_PCI:-}"
    if [[ -z "${mgt_pci}" ]]; then
      mgt_pci="$(readlink -f "/sys/class/net/${desired_mgt_pri_if}/device" 2>/dev/null | awk -F'/' '{print $NF}' || true)"
    fi
    if [[ -z "${mgt_bak_pci}" ]]; then
      mgt_bak_pci="$(readlink -f "/sys/class/net/${desired_mgt_bak_if}/device" 2>/dev/null | awk -F'/' '{print $NF}' || true)"
    fi
  fi
  cltr0_pci="${CLTR0_NIC_PCI:-}"
  host_pci="${HOST_NIC_PCI:-}"
  if [[ -z "${cltr0_pci}" ]]; then
    cltr0_pci="$(readlink -f "/sys/class/net/${desired_cltr0_if}/device" 2>/dev/null | awk -F'/' '{print $NF}' || true)"
  fi
  if [[ -z "${host_pci}" ]]; then
    host_pci="$(readlink -f "/sys/class/net/${desired_host_if}/device" 2>/dev/null | awk -F'/' '{print $NF}' || true)"
  fi

  if [[ -z "${mgt_pci}" || -z "${cltr0_pci}" || -z "${host_pci}" ]]; then
    whiptail_msgbox "STEP 03 - PCI info error" "Cannot fetch PCI bus info for selected NICs.\n\nmgt=${desired_mgt_if} pci=${mgt_pci:-?}\ncltr0=${desired_cltr0_if} pci=${cltr0_pci:-?}\nhostmgmt=${desired_host_if} pci=${host_pci:-?}\n\nCheck hardware/BIOS or re-run STEP 01." 14 80
    log "ERROR: PCI info missing for one or more NICs."
    return 1
  fi
  if [[ "${mgt_mode}" == "active-passive" && -z "${mgt_bak_pci}" ]]; then
    whiptail_msgbox "STEP 03 - PCI info error" "Cannot fetch PCI for mgt passive NIC.\n\nRe-run STEP 01." 12 70
    log "ERROR: mgt passive PCI missing"
    return 1
  fi

  # Uniqueness check (no duplicate identity)
  if ! check_unique_identities "${mgt_pci}" "" "${cltr0_pci}" "" "${host_pci}" "" "${mgt_bak_pci}" ""; then
    whiptail_msgbox "STEP 03 - Duplicate NIC Selection" "Selected NICs are duplicated.\n\nThe same NIC is assigned to more than one role (mgt/cltr0/hostmgmt).\n\nPlease select different NICs in STEP 01." 12 70
    log "[ERROR] Duplicate identity detected - STEP 03 failed"
    return 1
  fi

  MGT_IP_ADDR="$new_ip"; MGT_IP_PREFIX="$new_prefix"; MGT_GW="$new_gw"; MGT_DNS="$new_dns"
  save_config || return 1
  step03_cleanup_previous_mgt_mode "${mgt_mode}" || return 1
  local numvfs is_sriov_mode
  numvfs="${CLTR0_NUMVFS:-2}"
  is_sriov_mode=1
  if [[ "${cluster_nic_type}" == "BRIDGE" ]]; then
    is_sriov_mode=0
  fi

  local udev_content
  if [[ "${mgt_mode}" == "single" ]]; then
    udev_content=$(cat <<EOF
# XDR Installer persistent interface names (declarative)
ACTION=="add", SUBSYSTEM=="net", KERNELS=="${mgt_pci}", NAME:="mgt"
ACTION=="add", SUBSYSTEM=="net", KERNELS=="${cltr0_pci}", NAME:="cltr0"
ACTION=="add", SUBSYSTEM=="net", KERNELS=="${host_pci}", NAME:="hostmgmt"
EOF
)
  else
    udev_content=$(cat <<EOF
# XDR Installer persistent interface names (declarative)
ACTION=="add", SUBSYSTEM=="net", KERNELS=="${mgt_pci}", NAME:="${bn_pri}"
ACTION=="add", SUBSYSTEM=="net", KERNELS=="${mgt_bak_pci}", NAME:="${bn_bak}"
ACTION=="add", SUBSYSTEM=="net", KERNELS=="${cltr0_pci}", NAME:="cltr0"
ACTION=="add", SUBSYSTEM=="net", KERNELS=="${host_pci}", NAME:="hostmgmt"
EOF
)
  fi

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will write to ${udev_file}:\n${udev_content}"
    log "[DRY-RUN] Will write to ${udev_lib_file}:\n${udev_content}"
    log "[DRY-RUN] Would run: sudo udevadm control --reload-rules"
    log "[DRY-RUN] Would run: sudo update-initramfs -u -k all"
  else
    printf "%s\n" "${udev_content}" > "${udev_file}"
    printf "%s\n" "${udev_content}" > "${udev_lib_file}"
    chmod 644 "${udev_file}" || true
    chmod 644 "${udev_lib_file}" || true
    run_cmd "sudo udevadm control --reload-rules || true"
    log "[STEP 03] Updating initramfs to apply udev rename on reboot"
    run_cmd "sudo update-initramfs -u -k all" || return 1
    if command -v lsinitramfs >/dev/null 2>&1; then
      log "[STEP 03] Checking initramfs for ${udev_lib_file}"
      lsinitramfs "/boot/initrd.img-$(uname -r)" 2>/dev/null | grep -F "${udev_lib_file}" >/dev/null || true
    fi

    # bonding module for mgt active-backup (persistent)
    if [[ "${mgt_mode}" == "active-passive" ]]; then
      printf '%s\n' 'bonding' > "${bond_modfile}"
      chmod 644 "${bond_modfile}" || true
      log "[STEP 03] Wrote ${bond_modfile} (bonding)"
    else
      rm -f "${bond_modfile}" 2>/dev/null || true
    fi
  fi

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    if [[ "${mgt_mode}" == "active-passive" ]]; then
      log "[DRY-RUN] Would write ${bond_modfile} with: bonding"
    else
      log "[DRY-RUN] Would remove ${bond_modfile} if present (single mgt mode)"
    fi
  fi

  if [[ "${is_sriov_mode}" -eq 1 ]]; then
    log "[STEP 03] SR-IOV VF creation is deferred until cluster interface UP at boot."
  fi

  # Save effective ifnames for later steps (state stability)
  if [[ "${mgt_mode}" == "single" ]]; then
    save_config_var "MGT_NIC_EFFECTIVE" "mgt"
    save_config_var "MGT_ACTIVE_NIC_EFFECTIVE" ""
    save_config_var "MGT_PASSIVE_NIC_EFFECTIVE" ""
  else
    save_config_var "MGT_NIC_EFFECTIVE" "mgt"
    save_config_var "MGT_ACTIVE_NIC_EFFECTIVE" "${bn_pri}"
    save_config_var "MGT_PASSIVE_NIC_EFFECTIVE" "${bn_bak}"
  fi
  save_config_var "CLTR0_NIC_EFFECTIVE" "cltr0"
  save_config_var "HOST_NIC_EFFECTIVE" "hostmgmt"

  #######################################
  # 4) Write ifupdown config files (declarative only)
  #######################################
  local iface_file="/etc/network/interfaces"
  local iface_dir="/etc/network/interfaces.d"
  local mgt_cfg="${iface_dir}/01-mgt.cfg"
  local host_cfg="${iface_dir}/02-hostmgmt.cfg"
  local cltr0_cfg="${iface_dir}/00-cltr0.cfg"
  local br_cfg="${iface_dir}/03-${CLUSTER_BRIDGE_NAME}.cfg"

  if [[ "${DRY_RUN}" -eq 0 ]]; then
    mkdir -p "${iface_dir}"
  fi

  # Ensure /etc/network/interfaces has source line and lo only
  local iface_content
  iface_content=$(cat <<EOF
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback
EOF
)

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will write to ${iface_file}:\n${iface_content}"
  else
    printf "%s\n" "${iface_content}" > "${iface_file}"
  fi

  # mgt config in interfaces.d (preferred)
  local mgt_content
  if [[ "${mgt_mode}" == "single" ]]; then
    mgt_content=$(cat <<EOF
auto mgt
iface mgt inet static
    address ${new_ip}
    netmask ${netmask}
    gateway ${new_gw}
    dns-nameservers ${new_dns}
EOF
)
  else
    mgt_content=$(cat <<EOF
auto ${bn_pri}
iface ${bn_pri} inet manual
    bond-master ${bn_mgt}
    bond-primary yes

auto ${bn_bak}
iface ${bn_bak} inet manual
    bond-master ${bn_mgt}

auto ${bn_mgt}
iface ${bn_mgt} inet static
    address ${new_ip}
    netmask ${netmask}
    gateway ${new_gw}
    dns-nameservers ${new_dns}
    bond-slaves ${bn_pri} ${bn_bak}
    bond-mode active-backup
    bond-miimon 100
    bond-updelay 200
    bond-downdelay 200
    bond-primary ${bn_pri}
    bond-primary-reselect always
EOF
)
  fi
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will write to ${mgt_cfg}:\n${mgt_content}"
  else
    printf "%s\n" "${mgt_content}" > "${mgt_cfg}"
    if ! step03_validate_mgt_cfg_written "${mgt_cfg}" "${mgt_mode}" "${bn_pri}" "${bn_bak}"; then
      return 1
    fi
  fi

  # hostmgmt fixed IP (no gateway)
  local host_content
  host_content=$(cat <<EOF
auto hostmgmt
iface hostmgmt inet static
    address 192.168.0.100
    netmask 255.255.255.0
EOF
)
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will write to ${host_cfg}:\n${host_content}"
  else
    printf "%s\n" "${host_content}" > "${host_cfg}"
  fi

  # cltr0: manual
  local cltr0_content
  cltr0_content=$(cat <<EOF
auto cltr0
iface cltr0 inet manual
EOF
)
  if [[ "$is_sriov_mode" == 1 ]]; then
    local vf_postup
    vf_postup=$(dp_cluster_vf_postup "$cltr0_pci" "$numvfs") || return 1
    cltr0_content+=$'\n'"$vf_postup"
  fi
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will write to ${cltr0_cfg}:\n${cltr0_content}"
  else
    printf "%s\n" "${cltr0_content}" > "${cltr0_cfg}"
  fi

  # Bridge mode: create persistent bridge config ONLY (no runtime create/up)
  if [[ "${cluster_nic_type}" == "BRIDGE" ]]; then
    local br_content
    br_content=$(cat <<EOF
auto ${CLUSTER_BRIDGE_NAME}
iface ${CLUSTER_BRIDGE_NAME} inet manual
    bridge_ports cltr0
    bridge_stp off
    bridge_fd 0
EOF
)
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Will write to ${br_cfg}:\n${br_content}"
    else
      printf "%s\n" "${br_content}" > "${br_cfg}"
    fi
  else
    # If SR-IOV mode, remove stale bridge cfg if exists
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      rm -f "${br_cfg}" 2>/dev/null || true
    fi
  fi

  #######################################
  # 4-1) File-based verification (no runtime checks)
  #######################################
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[STEP 03] DRY-RUN: Skipping file-based verification"
  else
    normalize_value() {
      echo "$1" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
    }

    normalize_list() {
      echo "$1" | tr '\t' ' ' | tr -d '\r' | sed 's/[[:space:]]\+/ /g;s/^[[:space:]]*//;s/[[:space:]]*$//'
    }

    # Helper: ensure all expected dns tokens are present
    dns_contains_all() {
      local expected="$1" actual="$2"
      local token
      for token in ${expected}; do
        if ! echo " ${actual} " | grep -q " ${token} "; then
          return 1
        fi
      done
      return 0
    }

    # Helper: list missing dns tokens for error reporting
    dns_missing_tokens() {
      local expected="$1" actual="$2"
      local token missing=""
      for token in ${expected}; do
        if ! echo " ${actual} " | grep -q " ${token} "; then
          missing="${missing} ${token}"
        fi
      done
      echo "${missing# }"
    }

    local verify_failed=0
    local verify_errors=""

    if [[ "${mgt_mode}" == "single" ]]; then
      if [[ ! -f "${udev_file}" ]] || [[ ! -f "${udev_lib_file}" ]] || \
         ! grep -qE "KERNELS==\"${mgt_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"mgt\"" "${udev_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${cltr0_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"cltr0\"" "${udev_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${host_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"hostmgmt\"" "${udev_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${mgt_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"mgt\"" "${udev_lib_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${cltr0_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"cltr0\"" "${udev_lib_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${host_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"hostmgmt\"" "${udev_lib_file}" 2>/dev/null; then
        verify_failed=1
        verify_errors="${verify_errors}\n- udev rules missing or invalid: ${udev_file}"
        verify_errors="${verify_errors}\n- udev rules missing or invalid: ${udev_lib_file}"
        verify_errors="${verify_errors}\n  expected: mgt=${mgt_pci}, cltr0=${cltr0_pci}, hostmgmt=${host_pci}"
      fi
    else
      if [[ ! -f "${udev_file}" ]] || [[ ! -f "${udev_lib_file}" ]] || \
         ! grep -qE "KERNELS==\"${mgt_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"${bn_pri}\"" "${udev_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${mgt_bak_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"${bn_bak}\"" "${udev_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${cltr0_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"cltr0\"" "${udev_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${host_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"hostmgmt\"" "${udev_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${mgt_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"${bn_pri}\"" "${udev_lib_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${mgt_bak_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"${bn_bak}\"" "${udev_lib_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${cltr0_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"cltr0\"" "${udev_lib_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${host_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"hostmgmt\"" "${udev_lib_file}" 2>/dev/null; then
        verify_failed=1
        verify_errors="${verify_errors}\n- udev rules missing or invalid (mgt bond): ${udev_file}"
        verify_errors="${verify_errors}\n- udev rules missing or invalid: ${udev_lib_file}"
        verify_errors="${verify_errors}\n  expected: ${bn_pri}=${mgt_pci}, ${bn_bak}=${mgt_bak_pci}, cltr0=${cltr0_pci}, hostmgmt=${host_pci}"
      fi
    fi

    if [[ ! -f "${iface_file}" ]] || \
       ! grep -qE '^[[:space:]]*source[[:space:]]+/etc/network/interfaces\.d/\*' "${iface_file}" 2>/dev/null || \
       ! grep -qE '^[[:space:]]*auto[[:space:]]+lo([[:space:]]|$)' "${iface_file}" 2>/dev/null || \
       ! grep -qE '^[[:space:]]*iface[[:space:]]+lo[[:space:]]+inet[[:space:]]+loopback([[:space:]]|$)' "${iface_file}" 2>/dev/null; then
      verify_failed=1
      verify_errors="${verify_errors}\n- /etc/network/interfaces is missing required base content"
      verify_errors="${verify_errors}\n  expected: source line + lo stanza"
    fi

    local mgt_addr mgt_netmask mgt_gw mgt_dns
    mgt_addr="$(step03_read_ifupdown_field "${mgt_cfg}" "address")"
    mgt_netmask="$(step03_read_ifupdown_field "${mgt_cfg}" "netmask")"
    mgt_gw="$(step03_read_ifupdown_field "${mgt_cfg}" "gateway")"
    mgt_dns="$(step03_read_ifupdown_field "${mgt_cfg}" "dns-nameservers")"
    mgt_addr="$(normalize_value "${mgt_addr}")"
    mgt_netmask="$(normalize_value "${mgt_netmask}")"
    mgt_gw="$(normalize_value "${mgt_gw}")"
    mgt_dns="$(normalize_list "${mgt_dns}")"

    if [[ "${mgt_mode}" == "single" ]]; then
      if [[ ! -f "${mgt_cfg}" ]] || \
         ! grep -qE '^[[:space:]]*iface[[:space:]]+mgt[[:space:]]+inet[[:space:]]+static' "${mgt_cfg}" 2>/dev/null || \
         [[ "${mgt_addr}" != "${new_ip}" ]] || \
         [[ "${mgt_netmask}" != "${netmask}" ]] || \
         [[ "${mgt_gw}" != "${new_gw}" ]] || \
         [[ -z "${mgt_dns}" ]] || ! dns_contains_all "${new_dns}" "${mgt_dns}"; then
        verify_failed=1
        verify_errors="${verify_errors}\n- mgt config invalid: ${mgt_cfg}"
        verify_errors="${verify_errors}\n  expected: address=${new_ip} netmask=${netmask} gateway=${new_gw} dns=${new_dns}"
        verify_errors="${verify_errors}\n  actual  : address=${mgt_addr:-<empty>} netmask=${mgt_netmask:-<empty>} gateway=${mgt_gw:-<empty>} dns=${mgt_dns:-<empty>}"
        if [[ -n "${mgt_dns}" ]]; then
          local dns_missing
          dns_missing="$(dns_missing_tokens "${new_dns}" "${mgt_dns}")"
          if [[ -n "${dns_missing}" ]]; then
            verify_errors="${verify_errors}\n  dns missing: ${dns_missing}"
          fi
        fi
      fi
    else
      if [[ ! -f "${mgt_cfg}" ]] || \
         ! grep -qE "^[[:space:]]*iface[[:space:]]+${bn_mgt}[[:space:]]+inet[[:space:]]+static" "${mgt_cfg}" 2>/dev/null || \
         ! grep -qE '^[[:space:]]*bond-mode[[:space:]]+active-backup' "${mgt_cfg}" 2>/dev/null || \
         ! grep -qE '^[[:space:]]*bond-slaves[[:space:]]+' "${mgt_cfg}" 2>/dev/null || \
         [[ "${mgt_addr}" != "${new_ip}" ]] || \
         [[ "${mgt_netmask}" != "${netmask}" ]] || \
         [[ "${mgt_gw}" != "${new_gw}" ]] || \
         [[ -z "${mgt_dns}" ]] || ! dns_contains_all "${new_dns}" "${mgt_dns}"; then
        verify_failed=1
        verify_errors="${verify_errors}\n- mgt bond config invalid: ${mgt_cfg}"
        verify_errors="${verify_errors}\n  expected: iface ${bn_mgt} static + active-backup + bond-slaves; address=${new_ip} netmask=${netmask} gateway=${new_gw} dns=${new_dns}"
        verify_errors="${verify_errors}\n  actual  : address=${mgt_addr:-<empty>} netmask=${mgt_netmask:-<empty>} gateway=${mgt_gw:-<empty>} dns=${mgt_dns:-<empty>}"
      fi
    fi

    local host_addr host_netmask
    host_addr="$(step03_read_ifupdown_field "${host_cfg}" "address")"
    host_netmask="$(step03_read_ifupdown_field "${host_cfg}" "netmask")"
    host_addr="$(normalize_value "${host_addr}")"
    host_netmask="$(normalize_value "${host_netmask}")"
    if [[ ! -f "${host_cfg}" ]] || \
       ! grep -qE '^[[:space:]]*iface[[:space:]]+hostmgmt[[:space:]]+inet[[:space:]]+static' "${host_cfg}" 2>/dev/null || \
       [[ "${host_addr}" != "192.168.0.100" ]] || \
       [[ "${host_netmask}" != "255.255.255.0" ]]; then
      verify_failed=1
      verify_errors="${verify_errors}\n- hostmgmt config invalid: ${host_cfg}"
      verify_errors="${verify_errors}\n  expected: address=192.168.0.100 netmask=255.255.255.0"
      verify_errors="${verify_errors}\n  actual  : address=${host_addr:-<empty>} netmask=${host_netmask:-<empty>}"
    fi

    if [[ ! -f "${cltr0_cfg}" ]] || \
       ! grep -qE '^[[:space:]]*iface[[:space:]]+cltr0[[:space:]]+inet[[:space:]]+manual([[:space:]]|$)' "${cltr0_cfg}" 2>/dev/null; then
      verify_failed=1
      verify_errors="${verify_errors}\n- cltr0 config invalid: ${cltr0_cfg}"
      verify_errors="${verify_errors}\n  expected: iface cltr0 inet manual"
    fi

    if [[ "${cluster_nic_type}" == "BRIDGE" ]]; then
      local br_ports
      br_ports="$(step03_read_ifupdown_field "${br_cfg}" "bridge_ports")"
      br_ports="$(normalize_list "${br_ports}")"
      if [[ ! -f "${br_cfg}" ]] || \
         ! grep -qE "^[[:space:]]*iface[[:space:]]+${CLUSTER_BRIDGE_NAME}[[:space:]]+inet[[:space:]]+manual([[:space:]]|$)" "${br_cfg}" 2>/dev/null || \
         [[ -z "${br_ports}" ]] || ! echo " ${br_ports} " | grep -q " cltr0 "; then
        verify_failed=1
        verify_errors="${verify_errors}\n- bridge config invalid: ${br_cfg}"
        verify_errors="${verify_errors}\n  expected: iface ${CLUSTER_BRIDGE_NAME} inet manual + bridge_ports cltr0"
        verify_errors="${verify_errors}\n  actual  : bridge_ports=${br_ports:-<empty>}"
      fi
    else
      if [[ -f "${br_cfg}" ]]; then
        verify_failed=1
        verify_errors="${verify_errors}\n- stale bridge config exists in SR-IOV mode: ${br_cfg}"
      fi
    fi

    if [[ "${verify_failed}" -eq 1 ]]; then
      whiptail_msgbox "STEP 03 - File Verification Failed" "Configuration file verification failed.\n\n${verify_errors}\n\nPlease check the files and re-run the step." 16 85
      log "[ERROR] STEP 03 file verification failed:${verify_errors}"
      return 1
    fi

    log "[STEP 03] File-based verification passed"
  fi

  #######################################
  # 5) Disable netplan, enable ifupdown (no network restart here)
  #######################################
  log "[STEP 03] Install ifupdown and disable netplan (no restart)"
  local missing_pkgs=()
  dpkg -s ifupdown >/dev/null 2>&1 || missing_pkgs+=("ifupdown")
  dpkg -s net-tools >/dev/null 2>&1 || missing_pkgs+=("net-tools")
  if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
    log "[STEP 03] Missing packages: ${missing_pkgs[*]} (apt update required)"
    run_cmd "sudo apt update" || return 1
    run_cmd "sudo apt install -y ${missing_pkgs[*]}" || return 1
  else
    log "[STEP 03] Packages already installed (skip apt update/install)"
  fi

  if compgen -G "/etc/netplan/*.yaml" > /dev/null; then
    log "[STEP 03] Moving netplan config files to /etc/netplan/disabled"
    run_cmd "sudo mkdir -p /etc/netplan/disabled" || return 1
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      local netplan_file
      for netplan_file in /etc/netplan/*.yaml; do
        [[ ! -e "/etc/netplan/disabled/${netplan_file##*/}" ]] || { log '[ERROR] Netplan backup filename collision; preserve both files and reconcile before reboot.'; return 1; }
      done
    fi
    run_cmd "sudo mv /etc/netplan/*.yaml /etc/netplan/disabled/" || return 1
  else
    log "No netplan yaml files to move (may already be relocated)."
  fi

  log "[STEP 03] Disable systemd-networkd/netplan services; enable legacy networking service (no restart)"
  log "[STEP 03] Leave the running network service untouched until reboot."
  run_cmd "sudo systemctl disable systemd-networkd || true"
  run_cmd "sudo systemctl mask systemd-networkd || true"
  run_cmd "sudo systemctl mask systemd-networkd-wait-online || true"
  run_cmd "sudo systemctl unmask networking || true"
  run_cmd "sudo systemctl enable networking || true"
  #######################################
  # 6) Summary (reboot required for udev rename + ifupdown apply)
  #######################################
  local summary
  if [[ "${mgt_mode}" == "single" ]]; then
    summary=$(cat <<EOF
═══════════════════════════════════════════════════════════
  STEP 03: Network Configuration - Complete (Declarative)
═══════════════════════════════════════════════════════════

✅ FILES WRITTEN (declarative configuration; applied after reboot):
  • udev rules: ${udev_file}
    - ${mgt_pci}   → mgt
    - ${cltr0_pci} → cltr0
    - ${host_pci}  → hostmgmt

  • ifupdown:
    - ${iface_file}
    - ${mgt_cfg}
    - ${host_cfg}
    - ${cltr0_cfg}
EOF
)
  else
    summary=$(cat <<EOF
═══════════════════════════════════════════════════════════
  STEP 03: Network Configuration - Complete (Declarative)
═══════════════════════════════════════════════════════════

✅ FILES WRITTEN (declarative configuration; applied after reboot):
  • udev rules: ${udev_file}
    - ${mgt_pci}   → ${bn_pri} (bond primary slave)
    - ${mgt_bak_pci} → ${bn_bak} (bond backup slave)
    - ${cltr0_pci} → cltr0
    - ${host_pci}  → hostmgmt
  • bonding module: ${bond_modfile}

  • ifupdown:
    - ${iface_file}
    - ${mgt_cfg} (active-backup bond ${bn_mgt})
    - ${host_cfg}
    - ${cltr0_cfg}
EOF
)
  fi

  if [[ "${cluster_nic_type}" == "BRIDGE" ]]; then
    summary="${summary}
    - ${br_cfg} (bridge ${CLUSTER_BRIDGE_NAME} uses cltr0)"
  fi

  summary="${summary}

✅ mgt IP plan (applied after reboot / networking restart):
  - mgt: ${new_ip}/${new_prefix} (netmask ${netmask})
  - gw : ${new_gw}
  - dns: ${new_dns}

✅ hostmgmt (applied after reboot / networking restart):
  - hostmgmt: 192.168.0.100/24 (no gateway)

⚠️ REBOOT REQUIRED:
  - udev rename + ifupdown config are applied on reboot (or explicit networking restart).
  - This step intentionally does NOT restart networking to avoid SSH disruption.
"

  whiptail_msgbox "STEP 03 complete" "${summary}"

  log "[STEP 03] Declarative network configuration finished. Reboot required for apply."
  return 0
}


# STEP 04: validate the actual persistent and active network definitions.
dp_default_net_xml_ok() {
  python3 -c 'import sys,xml.etree.ElementTree as E
try:
 r=E.parse(sys.stdin).getroot(); f=r.find("forward"); b=r.find("bridge"); ips=r.findall("ip")
 ok=(r.tag=="network" and r.findtext("name")=="default" and f is not None and f.get("mode")=="nat" and b is not None and b.get("name")=="virbr0" and len(ips)==1 and ips[0].get("address")=="192.168.122.1" and (ips[0].get("netmask")=="255.255.255.0" or ips[0].get("prefix")=="24") and r.find(".//dhcp") is None)
except (E.ParseError,ValueError): ok=False
sys.exit(0 if ok else 1)'
}

dp_default_net_desired() {
  local info xml
  info=$(LC_ALL=C virsh net-info default) || return 1
  grep -qiE '^Active:[[:space:]]+yes[[:space:]]*$' <<< "$info" || return 1
  grep -qiE '^Persistent:[[:space:]]+yes[[:space:]]*$' <<< "$info" || return 1
  grep -qiE '^Autostart:[[:space:]]+yes[[:space:]]*$' <<< "$info" || return 1
  xml=$(virsh net-dumpxml default) || return 1
  dp_default_net_xml_ok <<< "$xml" || return 1
  xml=$(virsh net-dumpxml default --inactive) || return 1
  dp_default_net_xml_ok <<< "$xml"
}

# Existing inactive guests do not prevent recreating the default network.
# Refuse only when an active guest actually depends on the affected bridge.
dp_default_net_replace_safe() {
  local domains vm xml
  domains=$(virsh list --name) || return 1
  while IFS= read -r vm; do
    [[ -n "$vm" ]] || continue
    xml=$(virsh dumpxml "$vm") || return 1
    if ! python3 -c 'import sys,xml.etree.ElementTree as E
r=E.fromstring(sys.stdin.read())
sys.exit(any(x.get("network")=="default" or x.get("bridge")=="virbr0" for x in r.findall("devices/interface/source")))' <<< "$xml"; then
      log "[ERROR] STEP 04: active guest $vm uses the default network; shut it down before network replacement."
      return 1
    fi
  done <<< "$domains"
}

dp_default_net_restore() {
  local backup="$1" existed="$2" active="$3" autostart="$4" info names
  dp_default_net_replace_safe || return 1
  names=$(virsh net-list --all --name) || return 1
  if grep -Fxq default <<< "$names"; then
    info=$(LC_ALL=C virsh net-info default) || return 1
    if grep -qiE '^Active:[[:space:]]+yes[[:space:]]*$' <<< "$info"; then
      virsh net-destroy default || return 1
    fi
    virsh net-undefine default || return 1
  fi
  [[ "$existed" == yes ]] || return 0
  virsh net-define "$backup" || return 1
  if [[ "$autostart" == yes ]]; then virsh net-autostart default || return 1
  else virsh net-autostart default --disable || return 1; fi
  if [[ "$active" == yes ]]; then virsh net-start default || return 1; fi
  info=$(LC_ALL=C virsh net-info default) || return 1
  grep -qiE "^Active:[[:space:]]+${active}[[:space:]]*$" <<< "$info" || return 1
  grep -qiE "^Autostart:[[:space:]]+${autostart}[[:space:]]*$" <<< "$info" || return 1
  # The persistent definition may be normalized by libvirt, so check UUID.
  local uuid restored
  uuid=$(python3 -c 'import sys,xml.etree.ElementTree as E; print(E.parse(sys.argv[1]).getroot().findtext("uuid") or "")' "$backup") || return 1
  restored=$(virsh net-uuid default) || return 1
  [[ -n "$uuid" && "$uuid" == "$restored" ]]
}

dp_default_net_replace() {
  local newxml="$1" state_dir="$2" names info existed=no active=no autostart=no backup
  dp_default_net_xml_ok < "$newxml" || return 1
  dp_default_net_replace_safe || return 1
  names=$(virsh net-list --all --name) || return 1
  backup=$(mktemp "$state_dir/default.xml.rollback.XXXXXX") || return 1
  chmod 600 "$backup" || return 1
  if grep -Fxq default <<< "$names"; then
    existed=yes
    info=$(LC_ALL=C virsh net-info default) || return 1
    grep -qiE '^Persistent:[[:space:]]+yes[[:space:]]*$' <<< "$info" || { log '[ERROR] Refusing to replace a transient default network.'; return 1; }
    active=$(awk -F: '$1=="Active" {gsub(/[[:space:]]/,"",$2);print tolower($2)}' <<< "$info")
    autostart=$(awk -F: '$1=="Autostart" {gsub(/[[:space:]]/,"",$2);print tolower($2)}' <<< "$info")
    [[ "$active" =~ ^(yes|no)$ && "$autostart" =~ ^(yes|no)$ ]] || return 1
    virsh net-dumpxml default --inactive > "$backup" || return 1
    python3 -c 'import sys,xml.etree.ElementTree as E; r=E.parse(sys.argv[1]).getroot();sys.exit(0 if r.findtext("name")=="default" and r.findtext("uuid") else 1)' "$backup" || return 1
    # A divergent active network cannot be faithfully restored from one XML.
    if [[ "$active" == yes ]]; then
      local live persistent
      live=$(virsh net-dumpxml default) || return 1
      persistent=$(cat "$backup") || return 1
      [[ "$live" == "$persistent" ]] || { log '[ERROR] Active and persistent default network definitions differ; manual reconciliation required.'; return 1; }
    fi
  fi
  dp_default_net_replace_safe || return 1
  if [[ "$active" == no && -e /sys/class/net/virbr0 ]]; then
    log '[ERROR] Inactive default network has an existing virbr0. Verify no guest/bridge members and reconcile stale libvirt network resources before replacement.'
    return 1
  fi
  log "[STEP 04] Network rollback snapshot: $backup (existed=$existed active=$active autostart=$autostart)"
  local failed=0
  if [[ "$existed" == yes ]]; then
    if [[ "$active" == yes ]]; then virsh net-destroy default || return 1; fi
    virsh net-undefine default || failed=1
  fi
  if [[ "$failed" == 0 ]]; then
    virsh net-define "$newxml" && virsh net-autostart default && virsh net-start default && dp_default_net_desired || failed=1
  fi
  if [[ "$failed" == 1 ]]; then
    if dp_default_net_restore "$backup" "$existed" "$active" "$autostart"; then
      log '[STEP 04] Replacement failed; original network restored.'
    else
      log "[ERROR] STEP 04 rollback failed; preserve snapshot $backup and restore from local console."
    fi
    return 1
  fi
  log '[STEP 04] Default network replacement verified.'
}

# Reject malformed management configuration before modifying any network files.
dp_validate_management_ipv4() {
  python3 - "$@" <<'PY'
import sys, ipaddress
try:
 ip,prefix,gw,dns=sys.argv[1:]
 n=ipaddress.IPv4Interface(f'{ip}/{prefix}')
 g=ipaddress.IPv4Address(gw)
 servers=[ipaddress.IPv4Address(s) for s in dns.split()]
 if not servers or n.ip.is_unspecified or n.ip.is_multicast or g.is_unspecified or g.is_multicast or g==n.ip: raise ValueError()
 if g not in n.network: raise ValueError()
 if n.network.prefixlen < 31 and (n.ip in (n.network.network_address,n.network.broadcast_address) or g in (n.network.network_address,n.network.broadcast_address)): raise ValueError()
except (ValueError,TypeError): sys.exit(1)
PY
}

# Explicitly reserve a free policy-routing table for the network hook. Preserve
# a valid pre-existing rt_mgt mapping, and never adopt an occupied ID.
dp_ensure_rt_mgt() {
  local etc_root="${1:-/etc/iproute2}" usr_root="${2:-/usr/lib/iproute2}" share_root="${3:-/usr/share/iproute2}" info id family routes rules dst tmp
  info=$(python3 - "$etc_root" "$usr_root" "$share_root" <<'PY'
import pathlib,sys
entries=set()
for root in map(pathlib.Path,sys.argv[1:]):
 for p in [root/'rt_tables', *sorted((root/'rt_tables.d').glob('*.conf'))]:
  if not p.exists(): continue
  for line in p.read_text().splitlines():
   fields=line.split('#',1)[0].split()
   if len(fields)!=2: continue
   try: entries.add((int(fields[0],16) if fields[0].lower().startswith('0x') else int(fields[0],10),fields[1]))
   except ValueError: continue
matches={i for i,n in entries if n=='rt_mgt'}
if len(matches)>1: sys.exit('Conflicting rt_mgt IDs')
if matches:
 i=matches.pop()
 if not (1<=i<=4294967295 and i not in (253,254,255)) or any(x==i and n!='rt_mgt' for x,n in entries): sys.exit('Reserved or conflicting rt_mgt table')
 print('existing',i)
else:
 if any(i==100 for i,n in entries): sys.exit('Routing table 100 already named')
 print('new',100)
PY
) || { log '[ERROR] Cannot establish an unambiguous rt_mgt table mapping.'; return 1; }
  read -r info id <<< "$info"
  [[ "$id" =~ ^[0-9]+$ ]] || return 1
  if [[ "$info" == existing ]]; then return 0; fi
  for family in -4 -6; do
    if routes=$(LC_ALL=C ip "$family" route show table "$id" 2>&1); then
      [[ -z "$routes" ]] || { log '[ERROR] Routing table 100 contains existing routes.'; return 1; }
    else
      [[ "$routes" == *'FIB table does not exist'* ]] || { log '[ERROR] Cannot inspect routing table 100.'; return 1; }
    fi
    rules=$(LC_ALL=C ip "$family" rule show) || return 1
    if grep -Eq "lookup[[:space:]]+${id}([[:space:]]|$)" <<< "$rules"; then log '[ERROR] Routing table 100 has existing policy rules.'; return 1; fi
  done
  dst="$etc_root/rt_tables.d/100-xdr-mgt.conf"
  mkdir -p -- "${dst%/*}" || return 1
  [[ ! -e "$dst" && ! -L "$dst" ]] || return 1
  tmp=$(mktemp "${dst%/*}/.xdr-mgt.XXXXXX") || return 1
  if ! printf '%s rt_mgt\n' "$id" > "$tmp" || ! chmod 644 "$tmp" || ! ln -- "$tmp" "$dst"; then rm -f -- "$tmp"; return 1; fi
  rm -f -- "$tmp" || return 1
  log "[INFO] Created rt_mgt routing table mapping: $id"
}

# Never publish a truncated download as the final filename. Keep a unique
# same-directory temporary file and only replace the target on successful curl.
dp_download_atomic() (
  local url="$1" auth="$2" name temp
  name=${url##*/}
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$name" != *..* && ! -L "$name" ]] || return 1
  temp=$(mktemp "./.${name}.partial.XXXXXX") || return 1
  trap 'rm -f -- "$temp"' EXIT
  trap 'exit 1' HUP INT TERM
  # Verify the server certificate and refuse cleartext credential transport.
  # For a private CA, install the trusted CA in the host trust store first.
  curl --fail --proto '=https' -u "$auth" --output "$temp" "$url" || return 1
  [[ -s "$temp" ]] || return 1
  chmod 644 "$temp" || return 1
  mv -fT -- "$temp" "$name" || return 1
)

step_04_kvm_libvirt() {
  log "[STEP 04] Install KVM / Libvirt and pin default network (virbr0)"
  load_config

  #######################################
  # Helper functions for STEP 04
  #######################################

  # Check if systemd unit is active (service or socket)
  is_systemd_unit_active_or_socket() {
    local svc="$1"
    # svc: libvirtd or virtlogd
    if systemctl is-active --quiet "${svc}" 2>/dev/null; then
      return 0
    fi
    if systemctl is-active --quiet "${svc}.socket" 2>/dev/null; then
      return 0
    fi
    return 1
  }

  # Check if default network is in desired state (virsh-based)
  is_default_net_desired_state() { dp_default_net_desired; }

  # Wait for default network to reach desired state (polling)
  wait_for_default_net_desired_state() {
    local timeout_sec="${1:-30}"
    local interval_sec="${2:-1}"
    local waited=0

    while (( waited < timeout_sec )); do
      if is_default_net_desired_state; then
        return 0
      fi
      sleep "$interval_sec"
      waited=$((waited + interval_sec))
    done

    # Debug outputs (do not exit here; caller decides)
    log "[STEP 04] default network not in desired state after ${timeout_sec}s. Debug:"
    log "[STEP 04] virsh net-list --all:"
    virsh net-list --all 2>&1 | sed 's/^/[STEP 04]   /' || true
    log "[STEP 04] virsh net-info default:"
    virsh net-info default 2>&1 | sed 's/^/[STEP 04]   /' || true
    log "[STEP 04] virsh net-dumpxml default (first 200 lines):"
    virsh net-dumpxml default 2>&1 | sed -n '1,200p' | sed 's/^/[STEP 04]   /' || true
    return 1
  }

  local tmp_info="/tmp/xdr_step04_info.txt"
  : > "${tmp_info}"

  #######################################
  # 0) Summarize current KVM/Libvirt status
  #######################################
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 04: KVM and Libvirt Installation"
    echo "═══════════════════════════════════════════════════════════"
    echo
    echo "📋 CURRENT STATUS:"
    echo
    echo "1️⃣  CPU Virtualization Support:"
    local logical_cpus
    logical_cpus=$(nproc 2>/dev/null || echo "0")
    if [[ "${logical_cpus}" -gt 0 ]]; then
      # Check for virtualization flags
      if grep -qE '(vmx|svm)' /proc/cpuinfo 2>/dev/null; then
        echo "  ✅ Virtualization support detected"
        echo "  📊 System has ${logical_cpus} logical CPUs (vCPUs)"
        echo "     (Hyper-threading enabled: physical cores × 2)"
      else
        echo "  ⚠️  No virtualization flags found (check BIOS settings)"
        echo "  📊 System has ${logical_cpus} logical CPUs (vCPUs)"
      fi
    else
      echo "  ⚠️  Unable to determine CPU count"
    fi
    echo
    echo "2️⃣  KVM/Libvirt Package Status:"
    local pkg_status
    pkg_status=$(dpkg -l | egrep 'qemu-kvm|libvirt-daemon-system|libvirt-clients|virtinst|bridge-utils|qemu-utils|virt-viewer|genisoimage|net-tools|cpu-checker|ipset|ipcalc-ng' 2>/dev/null || echo "(no packages found)")
    if [[ "${pkg_status}" == *"(no packages found)"* ]]; then
      echo "  ⚠️  No KVM/Libvirt packages installed"
    else
      echo "  📦 Installed packages:"
      echo "${pkg_status}" | sed 's/^/    /'
    fi
    echo
    echo "3️⃣  libvirtd Service Status:"
    local libvirtd_status
    libvirtd_status=$(systemctl is-active libvirtd 2>/dev/null)
    if [[ -z "${libvirtd_status}" ]] || [[ "${libvirtd_status}" != "active" ]]; then
      libvirtd_status="inactive"
    fi
    if [[ "${libvirtd_status}" == "active" ]]; then
      echo "  ✅ libvirtd is active"
    else
      echo "  ⚠️  libvirtd service is inactive"
    fi
    echo
    echo "4️⃣  Libvirt Networks:"
    virsh net-list --all 2>/dev/null || echo "  ⚠️  No libvirt networks found (libvirt may not be installed)"
    echo
    echo "🔧 ACTIONS TO BE PERFORMED:"
    echo "  1. Install KVM and required packages"
    echo "  2. Enable and start libvirtd service"
    echo "  3. Configure default libvirt network (virbr0)"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes will be made"
    fi
  } >> "${tmp_info}"

  show_textbox "STEP 04 - Current KVM/Libvirt status" "${tmp_info}"

  # Calculate dialog size dynamically and center message
  local dialog_dims
  dialog_dims=$(calc_dialog_size 13 80)
  local dialog_height dialog_width
  read -r dialog_height dialog_width <<< "${dialog_dims}"
  local centered_msg
  centered_msg=$(center_message "Proceed with KVM/Libvirt package install and default network configuration?")

  if ! whiptail --title "STEP 04 - confirmation" \
                 --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
  then
    log "User canceled STEP 04 execution."
    return 2
  fi

  if [[ "${DRY_RUN}" -eq 0 ]] && command -v virsh >/dev/null 2>&1; then
    if ! dp_default_net_desired; then dp_default_net_replace_safe || return 1; fi
  fi

  #######################################
  # 1) Install KVM and required packages (per docs)
  #######################################
  if [[ "${DRY_RUN}" -eq 0 ]]; then dp_ensure_rt_mgt || return 1; fi
  log "[STEP 04] Installing KVM and required packages (per docs)"

  run_cmd "sudo apt-get update" || return 1
  run_cmd "sudo apt-get install -y qemu-kvm libvirt-daemon-system libvirt-clients virtinst \
qemu-utils virt-viewer genisoimage net-tools cpu-checker ipset make gcc ipcalc-ng bridge-utils" || return 1
  #######################################
  # 2) libvirtd / virtlogd enable --now
  #######################################
  log "[STEP 04] libvirtd / virtlogd enable --now"

  run_cmd "sudo systemctl enable --now libvirtd" || return 1
  run_cmd "sudo systemctl enable --now virtlogd" || return 1
  # Wait for services to become active (with retry logic, considering socket-activation)
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    log "[STEP 04] Waiting for libvirtd/virtlogd to become active (service or socket)..."
    local tries=10
    local i
    for i in $(seq 1 "$tries"); do
      if is_systemd_unit_active_or_socket libvirtd && is_systemd_unit_active_or_socket virtlogd; then
        log "[STEP 04] libvirtd/virtlogd are active (service or socket)"
        break
      fi
      sleep 1
    done

    if ! is_systemd_unit_active_or_socket libvirtd; then
      log "[WARN] libvirtd not active (service/socket) after wait"
      log "[STEP 04] Debug: systemctl status libvirtd --no-pager:"
      systemctl status libvirtd --no-pager 2>&1 | sed 's/^/[STEP 04]   /' || true
    fi

    if ! is_systemd_unit_active_or_socket virtlogd; then
      log "[WARN] virtlogd not active (service/socket) after wait"
      log "[STEP 04] Debug: systemctl status virtlogd --no-pager:"
      systemctl status virtlogd --no-pager 2>&1 | sed 's/^/[STEP 04]   /' || true
    fi
  else
    log "[DRY-RUN] Would wait for libvirtd/virtlogd services to become active"
  fi

  # Verification commands – no real execution in DRY_RUN
  log "[STEP 04] KVM settings check commands (lsmod, kvm-ok, systemctl status libvirtd)"
  run_cmd "lsmod | grep kvm || echo 'kvm module is not loaded.'"
  run_cmd "kvm-ok || echo 'kvm-ok failed (check cpu-checker package)'"
  run_cmd "sudo systemctl status libvirtd --no-pager || true"
  #######################################
  # 3) Check default network state
  #######################################
  local default_net_xml_final="/etc/libvirt/qemu/networks/default.xml"
  local need_redefine=0

  if is_default_net_desired_state; then
    need_redefine=0
    log "[STEP 04] Default network already in desired state (virsh). Skipping redefine."
  else
    need_redefine=1
    log "[STEP 04] Default network NOT in desired state (virsh). Redefining..."
  fi

  #######################################
  # 4) Enforce default network per docs (if needed)
  #######################################
  if [[ "${need_redefine}" -eq 1 ]]; then
    log "[STEP 04] Redefining default network to DHCP-less NAT 192.168.122.0/24 (virbr0)."

    if [[ "${DRY_RUN}" -eq 0 ]]; then
      dp_default_net_replace_safe || return 1
      mkdir -p "${STATE_DIR}" || return 1
    fi
    local new_xml="${STATE_DIR}/default.xml"

    # Desired final form: NAT, virbr0, 192.168.122.1/24, no DHCP block
    local net_xml_content
    net_xml_content=$(cat <<'EOF'
<network>
  <name>default</name>
  <forward mode='nat'>
    <nat>
      <port start='1024' end='65535'/>
    </nat>
  </forward>
  <bridge name='virbr0' stp='on' delay='0'/>
  <ip address='192.168.122.1' netmask='255.255.255.0'>
  </ip>
</network>
EOF
)

    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Will write the following default network XML to ${new_xml}:\n${net_xml_content}"
    else
      printf "%s\n" "${net_xml_content}" > "${new_xml}" || return 1
      log "Saved new default network XML to ${new_xml}."
    fi

    if [[ "${DRY_RUN}" -eq 0 ]]; then
      dp_default_net_replace "${new_xml}" "${STATE_DIR}" || return 1
      wait_for_default_net_desired_state 30 1 || return 1
    else
      log "[DRY-RUN] Would verify empty domain inventory and transactionally replace default network."
    fi


  else
    log "[STEP 04] Default network already in desired state (virsh). Skipping redefine."
  fi

  #######################################
  # 5) Final status summary
  #######################################
  : > "${tmp_info}"
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 04: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
    fi
    echo "📊 INSTALLATION STATUS:"
    echo
    echo "1️⃣  Libvirt Networks:"
    local net_list
    net_list=$(virsh net-list --all 2>/dev/null || echo "  ⚠️  Unable to list networks")
    if [[ "${net_list}" != *"Unable to list"* ]]; then
      echo "${net_list}" | sed 's/^/  /'
    else
      echo "  ${net_list}"
    fi
    echo
    echo "2️⃣  Default Network Configuration:"
    if [[ -f "${default_net_xml_final}" ]]; then
      echo "  ✅ Network XML file exists: ${default_net_xml_final}"
      echo "  📋 Key configuration:"
      grep -E "<network>|<name>|<forward|<bridge|<ip|<dhcp" "${default_net_xml_final}" 2>/dev/null | sed 's/^/    /' || echo "    (unable to parse)"
    else
      echo "  ⚠️  Network XML file not found: ${default_net_xml_final}"
    fi
    echo
    echo "3️⃣  Service Status:"
    local libvirtd_status
    libvirtd_status=$(systemctl is-active libvirtd 2>/dev/null)
    if [[ -z "${libvirtd_status}" ]] || [[ "${libvirtd_status}" != "active" ]]; then
      libvirtd_status="inactive"
    fi
    if [[ "${libvirtd_status}" == "active" ]]; then
      echo "  ✅ libvirtd service is active"
    else
      echo "  ⚠️  libvirtd service is inactive"
    fi
    echo
    echo "💡 IMPORTANT NOTES:"
    echo "  • Default network (virbr0) is configured with:"
    echo "    - IP range: 192.168.122.0/24"
    echo "    - DHCP: Disabled (as required by hooks)"
    echo "  • /etc/libvirt/hooks/network and qemu scripts"
    echo "    assume virbr0 network configuration"
    echo
    echo "📝 NEXT STEPS:"
    echo "  • Proceed to STEP 05 (Kernel Tuning) - 1 step later"
    echo "  • After STEP 05 completes, system will reboot automatically"
    echo "  • After reboot, proceed to STEP 06 (SR-IOV + NTPsec)"
  } > "${tmp_info}"

  show_textbox "STEP 04 - Summary" "${tmp_info}"

  #######################################
  # 6) Validate prerequisites and handle errors
  #######################################

  # In DRY_RUN, skip validation but do not return
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[STEP 04] Skipping prerequisite validation in DRY-RUN."
  else
    local fail_reasons=()

    # 1) virsh / kvm-ok commands exist
    if ! command -v virsh >/dev/null 2>&1; then
      fail_reasons+=(" - virsh command (libvirt-clients package) is missing.")
    fi

    if ! command -v kvm-ok >/dev/null 2>&1; then
      fail_reasons+=(" - kvm-ok command (cpu-checker package) is missing.")
    fi

    # 2) KVM kernel module loaded
    if ! grep -q '^kvm ' /proc/modules; then
      fail_reasons+=(" - kvm kernel module is not loaded.")
    fi

    # 3) libvirtd / virtlogd service state (considering socket-activation)
    if ! is_systemd_unit_active_or_socket libvirtd; then
      fail_reasons+=(" - libvirtd service/socket is not active.")
    fi

    if ! is_systemd_unit_active_or_socket virtlogd; then
      fail_reasons+=(" - virtlogd service/socket is not active.")
    fi

    # 4) default network (virbr0) configuration state (virsh-based)
    if ! is_default_net_desired_state; then
      fail_reasons+=(" - default network is not in desired state (virsh check failed).")
    fi

    # 5) Guidance on failure and return rc=1
    if ((${#fail_reasons[@]} > 0)); then
      local msg="The following items are not properly installed/configured:\n\n"
      local r
      for r in "${fail_reasons[@]}"; do
        msg+="$r\n"
      done
      msg+="\n[STEP 04] Rerun KVM / Libvirt installation and default network (virbr0) setup, then check logs."

      log "[STEP 04] Prerequisite validation failed → returning rc=1"

      # Debug outputs for troubleshooting
      log "[STEP 04] Debug: systemctl status libvirtd --no-pager:"
      systemctl status libvirtd --no-pager 2>&1 | sed 's/^/[STEP 04]   /' || true
      log "[STEP 04] Debug: systemctl status virtlogd --no-pager:"
      systemctl status virtlogd --no-pager 2>&1 | sed 's/^/[STEP 04]   /' || true
      log "[STEP 04] Debug: virsh net-list --all:"
      virsh net-list --all 2>&1 | sed 's/^/[STEP 04]   /' || true
      log "[STEP 04] Debug: virsh net-info default:"
      virsh net-info default 2>&1 | sed 's/^/[STEP 04]   /' || true
      log "[STEP 04] Debug: virsh net-dumpxml default (first 200 lines):"
      virsh net-dumpxml default 2>&1 | sed -n '1,200p' | sed 's/^/[STEP 04]   /' || true

      whiptail_msgbox "STEP 04 validation failed" "${msg}"
      return 1
    fi
  fi

  log "[STEP 04] Prerequisite validation complete – ready for next step."

  # save_state is called from run_step()
}



step_05_kernel_tuning() {
  log "[STEP 05] Kernel tuning / KSM / Swap / IOMMU"
  load_config

  # DRY_RUN default handling
  local _DRY="${DRY_RUN:-0}"

  local tmp_info="/tmp/xdr_step05_info.txt"
  : > "${tmp_info}"

  #######################################
  # 0) Summarize current state
  #######################################
  {
    echo "Current kernel / memory status"
    echo "--------------------------------"
    echo
    echo "# vm.min_free_kbytes"
    sysctl vm.min_free_kbytes 2>/dev/null || echo "Failed to read vm.min_free_kbytes"
    echo
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 05: Kernel Tuning and System Configuration"
    echo "═══════════════════════════════════════════════════════════"
    echo
    echo "📋 CURRENT STATUS:"
    echo
    echo "1️⃣  Kernel Parameters:"
    local ip_forward
    ip_forward=$(sysctl net.ipv4.ip_forward 2>/dev/null || echo "Failed to read")
    echo "  • net.ipv4.ip_forward: ${ip_forward}"
    local arp_filter
    arp_filter=$(sysctl net.ipv4.conf.all.arp_filter 2>/dev/null || echo "not set")
    echo "  • net.ipv4.conf.all.arp_filter: ${arp_filter}"
    local ignore_routes
    ignore_routes=$(sysctl net.ipv4.conf.all.ignore_routes_with_linkdown 2>/dev/null || echo "not set")
    echo "  • net.ipv4.conf.all.ignore_routes_with_linkdown: ${ignore_routes}"
    echo
    echo "2️⃣  KSM (Kernel Same-page Merging) Status:"
    if [[ -f /sys/kernel/mm/ksm/run ]]; then
      local ksm_state
      ksm_state=$(cat /sys/kernel/mm/ksm/run)
      if [[ "${ksm_state}" == "0" ]]; then
        echo "  ✅ KSM is currently disabled (0)"
      else
        echo "  ⚠️  KSM is currently enabled (${ksm_state})"
      fi
    else
      echo "  ⚠️  KSM control file not found"
    fi
    echo
    echo "3️⃣  Swap Status:"
    local swap_info
    swap_info=$(swapon --show 2>/dev/null || echo "No active swap")
    if [[ "${swap_info}" == *"No active"* ]]; then
      echo "  ✅ ${swap_info}"
    else
      echo "  📋 Active swap devices:"
      echo "${swap_info}" | sed 's/^/    /'
    fi
    echo
    echo "4️⃣  GRUB Configuration:"
    if grep -q 'intel_iommu=on' /etc/default/grub 2>/dev/null && grep -q 'iommu=pt' /etc/default/grub 2>/dev/null; then
      echo "  ✅ IOMMU parameters already configured in GRUB"
    else
      echo "  ⚠️  IOMMU parameters not found in GRUB"
    fi
    echo
    echo "🔧 ACTIONS TO BE PERFORMED:"
    echo "  1. Configure kernel parameters (vm.min_free_kbytes, ARP settings)"
    echo "  2. Disable KSM (Kernel Same-page Merging)"
    echo "  3. Disable swap (swapoff -a, comment /swap.img in /etc/fstab)"
    echo "  4. Add IOMMU parameters to GRUB (intel_iommu=on iommu=pt)"
    echo "  5. Update GRUB configuration (update-grub)"
    echo
    echo "⚠️  IMPORTANT NOTES:"
    echo "  • GRUB changes require reboot to take effect"
    echo "  • This script will automatically reboot immediately after this step"
    echo "  • Swap will be disabled (all active swap will be turned off)"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes will be made"
    fi
  } >> "${tmp_info}"

  show_textbox "STEP 05 - Current kernel/Swap status" "${tmp_info}"

  # Calculate dialog size dynamically and center message
  local dialog_dims
  dialog_dims=$(calc_dialog_size 15 80)
  local dialog_height dialog_width
  read -r dialog_height dialog_width <<< "${dialog_dims}"
  local centered_msg
  centered_msg=$(center_message "Apply kernel params, disable KSM, disable Swap, and configure IOMMU per docs?\n\n(Yes: continue / No: cancel)")

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail --title "STEP 05 - confirmation" \
           --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
  local confirm_rc=$?
  set -e
  
  if [[ ${confirm_rc} -ne 0 ]]; then
    log "User canceled STEP 05."
    return 2  # Return 2 to indicate cancellation (not error, but not success)
  fi

  #######################################
  # 0-1) Add IOMMU parameters to GRUB (intel_iommu=on iommu=pt)
  #######################################
  local grub_file="/etc/default/grub"
  local grub_backup="/etc/default/grub.xdr-backup.$(date +%Y%m%d-%H%M%S)"

  if [[ -f "${grub_file}" ]]; then
    log "[STEP 05] Backing up GRUB config: ${grub_backup}"

    if [[ "${_DRY}" -eq 1 ]]; then
      log "[DRY-RUN] sudo cp ${grub_file} ${grub_backup}"
    else
      sudo cp "${grub_file}" "${grub_backup}"
    fi

    # Append intel_iommu=on iommu=pt to GRUB_CMDLINE_LINUX if missing
    if grep -q '^GRUB_CMDLINE_LINUX=' "${grub_file}"; then
      if grep -q 'intel_iommu=on' "${grub_file}" && grep -q 'iommu=pt' "${grub_file}"; then
        log "[STEP 05] intel_iommu=on iommu=pt already present in GRUB_CMDLINE_LINUX."
      else
        log "[STEP 05] Adding intel_iommu=on iommu=pt to GRUB_CMDLINE_LINUX."

        if [[ "${_DRY}" -eq 1 ]]; then
          log "[DRY-RUN] sudo sed -i -E 's/^(GRUB_CMDLINE_LINUX=\"[^\"]*)\"/\\1 intel_iommu=on iommu=pt\"/' ${grub_file}"
        else
          sudo sed -i -E 's/^(GRUB_CMDLINE_LINUX=")([^"]*)(")/\1\2 intel_iommu=on iommu=pt\3/' "${grub_file}"
        fi
      fi
    else
      log "[STEP 05] GRUB_CMDLINE_LINUX not found; adding new entry."

      if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] echo 'GRUB_CMDLINE_LINUX=\"intel_iommu=on iommu=pt\"' | sudo tee -a ${grub_file}"
      else
        echo 'GRUB_CMDLINE_LINUX="intel_iommu=on iommu=pt"' | sudo tee -a "${grub_file}" >/dev/null
      fi
    fi

    # Run update-grub
    log "[STEP 05] Running update-grub"
    run_cmd "sudo update-grub" || return 1
  else
    log "[WARN] ${grub_file} not found. Skipping GRUB/IOMMU configuration."
  fi

  #######################################
  # 1) Add XDR kernel parameter block to sysctl.conf
  #######################################
  local SYSCTL_FILE="/etc/sysctl.conf"
  local SYSCTL_BACKUP="/etc/sysctl.conf.backup.$(date +%Y%m%d-%H%M%S)"
  local TUNING_TAG_BEGIN="# XDR_KERNEL_TUNING_BEGIN"
  local TUNING_TAG_END="# XDR_KERNEL_TUNING_END"

  log "[STEP 05] Add kernel parameters to /etc/sysctl.conf (XDR block)"

  # Check if block already exists
  if grep -q "${TUNING_TAG_BEGIN}" "${SYSCTL_FILE}" 2>/dev/null; then
    log "[STEP 05] XDR kernel tuning block already present in ${SYSCTL_FILE} → skip add"
  else
    # Backup
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      cp -a "${SYSCTL_FILE}" "${SYSCTL_BACKUP}"
      log "Backed up existing ${SYSCTL_FILE} to ${SYSCTL_BACKUP}"
    else
      log "[DRY-RUN] Would back up ${SYSCTL_FILE} to ${SYSCTL_BACKUP}"
    fi

    # Parameter block from documentation
    local tuning_block
    tuning_block=$(cat <<EOF

${TUNING_TAG_BEGIN}
# ARP tuning (prevent ARP flux)
net.ipv4.conf.all.arp_filter = 1
net.ipv4.conf.default.arp_filter = 1
net.ipv4.conf.all.arp_announce = 2
net.ipv4.conf.default.arp_announce = 2
net.ipv4.conf.all.arp_ignore = 2

# Ignore routes when link is down
#net.ipv4.conf.data1g.ignore_routes_with_linkdown = 1
#net.ipv4.conf.data10g.ignore_routes_with_linkdown = 1
net.ipv4.conf.all.ignore_routes_with_linkdown = 1

# Reserve free memory (~1GB) to mitigate OOM
vm.min_free_kbytes = 1048576
${TUNING_TAG_END}
EOF
)

    if [[ "${DRY_RUN}" -eq 0 ]]; then
      printf "%s\n" "${tuning_block}" | sudo tee -a "${SYSCTL_FILE}" >/dev/null
      log "[STEP 05] Added XDR kernel tuning block to ${SYSCTL_FILE}"
    else
      log "[DRY-RUN] Would append XDR kernel tuning block to ${SYSCTL_FILE}"
    fi
  fi  # tuning block add

  # 1-1) Explicitly enable IPv4 forwarding (net.ipv4.ip_forward)
  if grep -q "^#\?net\.ipv4\.ip_forward" "${SYSCTL_FILE}"; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Would set net.ipv4.ip_forward = 1 in ${SYSCTL_FILE}"
    else
      sudo sed -i -E 's|^#?net\.ipv4\.ip_forward *=.*$|net.ipv4.ip_forward = 1|' "${SYSCTL_FILE}"
      log "Set net.ipv4.ip_forward to 1 in ${SYSCTL_FILE}"
    fi
  else
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Would append net.ipv4.ip_forward = 1 to ${SYSCTL_FILE}"
    else
      echo "net.ipv4.ip_forward = 1" | sudo tee -a "${SYSCTL_FILE}" >/dev/null
      log "Appended net.ipv4.ip_forward = 1 to ${SYSCTL_FILE}"
    fi
  fi

  # Apply / verify sysctl
  log "[STEP 05] Apply kernel parameters via sysctl -p"
  run_cmd "sudo sysctl -p ${SYSCTL_FILE}" || return 1
  log "[STEP 05] Check net.ipv4.ip_forward state"
  run_cmd "grep net.ipv4.ip_forward /etc/sysctl.conf || echo '#net.ipv4.ip_forward=1 (commented)'"
  run_cmd "sysctl net.ipv4.ip_forward" || return 1
  #######################################
  # 2) Disable KSM ( /etc/default/qemu-kvm )
  #######################################
  log "[STEP 05] Disable KSM (KSM_ENABLED=0)"

  local QEMU_DEFAULT="/etc/default/qemu-kvm"
  local QEMU_BACKUP="/etc/default/qemu-kvm.backup.$(date +%Y%m%d-%H%M%S)"

  if [[ -f "${QEMU_DEFAULT}" ]]; then
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      cp -a "${QEMU_DEFAULT}" "${QEMU_BACKUP}"
      log "Backed up existing ${QEMU_DEFAULT}: ${QEMU_BACKUP}"
    else
      log "[DRY-RUN] Would back up ${QEMU_DEFAULT} to ${QEMU_BACKUP}"
    fi

    # If KSM_ENABLED exists set to 0, otherwise append
    if grep -q "^KSM_ENABLED=" "${QEMU_DEFAULT}" 2>/dev/null; then
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] Would set KSM_ENABLED=0 in ${QEMU_DEFAULT}"
      else
        sudo sed -i 's/^KSM_ENABLED=.*/KSM_ENABLED=0/' "${QEMU_DEFAULT}"
        log "Set KSM_ENABLED to 0 in ${QEMU_DEFAULT}"
      fi
    else
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] Would append 'KSM_ENABLED=0' to ${QEMU_DEFAULT}"
      else
        echo "KSM_ENABLED=0" | sudo tee -a "${QEMU_DEFAULT}" >/dev/null
        log "Appended KSM_ENABLED=0 to ${QEMU_DEFAULT}"
      fi
    fi
  else
    log "[STEP 05] ${QEMU_DEFAULT} not found → skip KSM setting"
  fi

  # Disable KSM immediately by writing 0 to /sys/kernel/mm/ksm/run
  if [[ -f /sys/kernel/mm/ksm/run ]]; then
    log "[STEP 05] Disabling KSM immediately by writing 0 to /sys/kernel/mm/ksm/run"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Would run: echo 0 | sudo tee /sys/kernel/mm/ksm/run"
    else
      echo 0 | sudo tee /sys/kernel/mm/ksm/run >/dev/null
      log "Disabled KSM: /sys/kernel/mm/ksm/run = 0"
    fi
  else
    log "[STEP 05] /sys/kernel/mm/ksm/run not found → skip immediate KSM disable"
  fi

  # Restart qemu-kvm to apply KSM setting
  if systemctl list-unit-files 2>/dev/null | grep -q '^qemu-kvm\.service'; then
    log "[STEP 05] Restarting qemu-kvm to apply KSM setting."

    # Use run_cmd to honor DRY_RUN
    run_cmd "sudo systemctl restart qemu-kvm" || return 1
    # Check KSM state after restart
    if [[ -f /sys/kernel/mm/ksm/run ]]; then
      local ksm_after_restart
      ksm_after_restart=$(cat /sys/kernel/mm/ksm/run 2>/dev/null)
      log "[STEP 05] qemu-kvm restart → current /sys/kernel/mm/ksm/run: ${ksm_after_restart}"
      # If KSM is still enabled after restart, disable it again
      if [[ "${ksm_after_restart}" != "0" ]] && [[ "${DRY_RUN}" -eq 0 ]]; then
        log "[STEP 05] KSM was re-enabled after qemu-kvm restart, disabling again"
        echo 0 | sudo tee /sys/kernel/mm/ksm/run >/dev/null
        log "Disabled KSM again: /sys/kernel/mm/ksm/run = 0"
      fi
    fi
  else
    log "[STEP 05] qemu-kvm service unit not found; skip restart."
    if [[ -f /sys/kernel/mm/ksm/run ]]; then
      log "[STEP 05] Current /sys/kernel/mm/ksm/run:"
      cat /sys/kernel/mm/ksm/run >> "${LOG_FILE}" 2>&1
    fi
  fi

  #######################################
  # 3) Disable swap and clean /swap.img (optional)
  #######################################
  local do_swapoff=0
  local do_zeroize=0

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail_yesno "STEP 05 - disable Swap" "Disable Swap per docs and comment /swap.img in /etc/fstab.\n\nProceed now?"
  local swap_rc=$?
  set -e

  if [[ ${swap_rc} -eq 0 ]]; then
    do_swapoff=1
  else
    log "[STEP 05] User chose to skip Swap disable."
  fi

  if [[ "${do_swapoff}" -eq 1 ]]; then
    log "[STEP 05] Running swapoff -a and commenting /swap.img in /etc/fstab"

    # 3-1) swapoff -a
    run_cmd "sudo swapoff -a" || return 1
    # 3-2) Comment /swap.img entry in /etc/fstab
    local FSTAB_FILE="/etc/fstab"
    local FSTAB_BACKUP="/etc/fstab.backup.$(date +%Y%m%d-%H%M%S)"

    if [[ -f "${FSTAB_FILE}" ]]; then
      if [[ "${DRY_RUN}" -eq 0 ]]; then
        cp -a "${FSTAB_FILE}" "${FSTAB_BACKUP}"
        log "Backed up existing ${FSTAB_FILE}: ${FSTAB_BACKUP}"
      else
        log "[DRY-RUN] Would back up ${FSTAB_FILE} to ${FSTAB_BACKUP}"
      fi

      if grep -q "/swap.img" "${FSTAB_FILE}" 2>/dev/null; then
        if [[ "${DRY_RUN}" -eq 1 ]]; then
          log "[DRY-RUN] Would comment /swap.img entry in ${FSTAB_FILE}"
        else
          sudo sed -i 's|^\([^#].*swap.img.*\)|#\1|' "${FSTAB_FILE}"
          log "Commented /swap.img entry in ${FSTAB_FILE}"
        fi
      else
        log "[STEP 05] No /swap.img entry in ${FSTAB_FILE} → skip commenting"
      fi
    else
      log "[STEP 05] ${FSTAB_FILE} not found → skip Swap fstab handling"
    fi

    # 3-3) Optional zeroize /swap.img
    if [[ -f /swap.img ]]; then
      # Temporarily disable set -e to handle cancel gracefully
      set +e
      whiptail_yesno "STEP 05 - swap.img Zeroize" "/swap.img exists.\nDocs recommend zeroize with dd + truncate (takes time).\n\nProceed now?"
      local zeroize_rc=$?
      set -e

      if [[ ${zeroize_rc} -eq 0 ]]; then
        do_zeroize=1
      else
        log "[STEP 05] User skipped /swap.img zeroize."
      fi
    else
      log "[STEP 05] /swap.img not present → skip zeroize"
    fi

    if [[ "${do_zeroize}" -eq 1 ]]; then
      log "[STEP 05] Zeroizing /swap.img (dd + truncate)"

      # Per docs: dd if=/dev/zero of=/swap.img bs=1M count=8192 status=progress
      #            truncate -s 0 /swap.img
      run_cmd "sudo dd if=/dev/zero of=/swap.img bs=1M count=8192 status=progress" || return 1
      run_cmd "sudo truncate -s 0 /swap.img" || return 1
    fi
  fi

  #######################################
  # 4) Final summary
  #######################################
  : > "${tmp_info}"
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 05: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
    fi
    echo "📊 KERNEL PARAMETERS:"
    echo
    echo "1️⃣  Memory Management (vm.min_free_kbytes):"
    local min_free
    min_free=$(sysctl vm.min_free_kbytes 2>/dev/null || echo "Failed to read")
    if [[ "${min_free}" != *"Failed"* ]]; then
      echo "  ✅ ${min_free}"
    else
      echo "  ⚠️  ${min_free}"
    fi
    echo
    echo "2️⃣  Network ARP Settings:"
    echo "  • arp_filter (all):     $(sysctl net.ipv4.conf.all.arp_filter 2>/dev/null | awk '{print $3}')"
    echo "  • arp_filter (default):  $(sysctl net.ipv4.conf.default.arp_filter 2>/dev/null | awk '{print $3}')"
    echo "  • arp_announce (all):    $(sysctl net.ipv4.conf.all.arp_announce 2>/dev/null | awk '{print $3}')"
    echo "  • arp_announce (default): $(sysctl net.ipv4.conf.default.arp_announce 2>/dev/null | awk '{print $3}')"
    echo "  • arp_ignore (all):      $(sysctl net.ipv4.conf.all.arp_ignore 2>/dev/null | awk '{print $3}')"
    echo "  • ignore_routes_with_linkdown: $(sysctl net.ipv4.conf.all.ignore_routes_with_linkdown 2>/dev/null | awk '{print $3}')"
    echo
    echo "3️⃣  KSM (Kernel Same-page Merging) Status:"
    if [[ -f /sys/kernel/mm/ksm/run ]]; then
      local ksm_state
      ksm_state=$(cat /sys/kernel/mm/ksm/run)
      if [[ "${ksm_state}" == "0" ]]; then
        echo "  ✅ KSM is disabled (0)"
      else
        echo "  ⚠️  KSM is enabled (${ksm_state})"
      fi
    else
      echo "  ⚠️  KSM control file not found"
    fi
    echo
    echo "4️⃣  Swap Status:"
    local swap_info
    swap_info=$(swapon --show 2>/dev/null || echo "No active swap")
    if [[ "${swap_info}" == *"No active"* ]]; then
      echo "  ✅ ${swap_info}"
    else
      echo "  📋 Active swap devices:"
      echo "${swap_info}" | sed 's/^/    /'
    fi
    echo
    echo "5️⃣  GRUB Configuration:"
    if grep -q 'intel_iommu=on' /etc/default/grub 2>/dev/null && grep -q 'iommu=pt' /etc/default/grub 2>/dev/null; then
      echo "  ✅ IOMMU parameters (intel_iommu=on iommu=pt) configured"
    else
      echo "  ⚠️  IOMMU parameters not found in GRUB"
    fi
    echo
    echo "💡 IMPORTANT NOTES:"
    echo "  • GRUB changes require reboot to take effect"
    echo "  • Automatic reboot will occur immediately after this step"
    echo "    (if AUTO_REBOOT_AFTER_STEP_ID includes '05_kernel_tuning')"
    echo
    echo "📝 NEXT STEPS:"
    echo "  • System will reboot automatically immediately after this step (if configured)"
    echo "  • After reboot, proceed to STEP 06 (SR-IOV + NTPsec)"
  } >> "${tmp_info}"

  show_textbox "STEP 05 - Summary" "${tmp_info}"

  # STEP 05 is considered complete here (save_state is called from run_step)
}




step_06_ntpsec() {
  load_config

  log "[STEP 06] Install SR-IOV driver (iavf/i40evf) + configure NTPsec"

  local tmp_info="/tmp/xdr_step06_info.txt"
  : > "${tmp_info}"

  local mode="${CLUSTER_NIC_TYPE:-BRIDGE}" pf driver
  pf=$(dp_cluster_pf_path) || { log '[ERROR] Selected cluster NIC unavailable. Run STEP 01.'; return 1; }
  [[ -L "$pf/driver" ]] || { log '[ERROR] Selected cluster NIC has no bound driver.'; return 1; }
  driver=$(basename "$(readlink -f "$pf/driver")") || return 1
  case "$mode" in
    BRIDGE) ;;
    SRIOV)
      dp_validate_pf_capacity "$pf" "${CLTR0_NUMVFS:-2}" || return 1
      modprobe -n vfio-pci >/dev/null 2>&1 || { log '[ERROR] vfio-pci is unavailable.'; return 1; }
      ;;
    *) return 1 ;;
  esac
  printf 'Cluster NIC mode: %s\nHost PF driver: %s\n' "$mode" "$driver" >> "$tmp_info"
  case "$mode:$driver" in
    SRIOV:i40e|SRIOV:ice)
  #######################################
  # 0) Install SR-IOV iavf(i40evf) driver
  #######################################
  log "[STEP 06] Starting SR-IOV iavf(i40evf) driver install"

  local iavf_url="https://github.com/intel/ethernet-linux-iavf/releases/download/v4.13.16/iavf-4.13.16.tar.gz"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would install packages needed to build iavf driver"
    log "[DRY-RUN] Would download iavf driver from: ${iavf_url}"
    log "[DRY-RUN] Would build and install iavf driver"
  elif modinfo iavf >/dev/null 2>&1 || modinfo i40evf >/dev/null 2>&1; then
    log "[STEP 06] Existing HWE VF driver available; skip external build."
  else
    echo "=== Installing packages needed to build iavf driver (apt-get) ==="
    run_cmd "sudo apt-get update -y" || return 1
    run_cmd "sudo apt-get install -y build-essential linux-headers-$(uname -r) curl" || return 1

    echo
    echo "=== Downloading iavf driver archive (curl progress below) ==="
    (
      cd /tmp || exit 1
      curl -fL -o iavf-4.13.16.tar.gz "${iavf_url}" || exit 1
    )
    local rc=$?
    if [[ "${rc}" -ne 0 ]]; then
      log "[ERROR] Failed to download iavf driver (rc=${rc})"
      whiptail_msgbox "STEP 06 - iavf download failed" "Failed to download iavf driver (${iavf_url}).\n\nCheck network or GitHub access and retry." 12 80
      return 1
    fi
    echo "=== iavf driver download complete ==="
    log "[STEP 06] iavf driver download complete"

    echo
    echo "=== Building / installing iavf driver (may take time) ==="
    (
      cd /tmp || exit 1
      tar xzf iavf-4.13.16.tar.gz || exit 1
      cd iavf-4.13.16/src || exit 1
      make || exit 1
      sudo make install || exit 1
      sudo depmod -a
    )
    rc=$?
    if [[ "${rc}" -ne 0 ]]; then
      log "[ERROR] Failed to build/install iavf driver (rc=${rc})"
      whiptail_msgbox "STEP 06 - iavf build/install failed" "Failed to build or install iavf driver.\n\nCheck /var/log/xdr-installer.log." 12 80
      return 1
    fi
    echo "=== iavf driver build / install complete ==="
    log "[STEP 06] iavf driver build / install complete"
  fi

  #######################################
  # 1) Verify/apply SR-IOV VF driver (iavf/i40evf)
  #######################################
  log "[STEP 06] Attempting to load iavf/i40evf modules"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would load iavf/i40evf modules"
  else
    run_cmd "sudo modprobe iavf 2>/dev/null || sudo modprobe i40evf 2>/dev/null" || return 1
  fi

  {
    echo "--------------------------------------"
    echo "[SR-IOV] iavf(i40evf) driver install and load"
    echo "  - URL : ${iavf_url}"
    echo
    echo "# lsmod | grep -E '^(iavf|i40evf)\\b'"
    lsmod | grep -E '^(iavf|i40evf)\b' || echo "No loaded iavf/i40evf modules."
    echo
  } >> "${tmp_info}"


      ;;
    *)
      log "[STEP 06] $mode / $driver: retaining native HWE driver; Intel VF build not required."
      ;;
  esac

  #######################################
  # 0) Summarize current time / NTP state
  #######################################
  {
    echo "Current time / NTP status"
    echo "--------------------------------"
    echo
    echo "# timedatectl"
    timedatectl 2>/dev/null || echo "timedatectl failed"
    echo
    echo "# ntpsec package status (dpkg -l ntpsec)"
    dpkg -l ntpsec 2>/dev/null || echo "No ntpsec package info"
    echo
    echo "# ntpsec service state (systemctl is-active ntpsec)"
    local ntpsec_check
    ntpsec_check=$(systemctl is-active ntpsec 2>/dev/null)
    if [[ -z "${ntpsec_check}" ]] || [[ "${ntpsec_check}" != "active" ]]; then
      echo "inactive"
    else
      echo "${ntpsec_check}"
    fi
    echo
    echo "# ntpq -p (if available)"
    ntpq -p 2>/dev/null || echo "ntpq -p failed or ntpsec not installed"
  } >> "${tmp_info}"

  show_textbox "STEP 06 - SR-IOV driver install / NTP status" "${tmp_info}"

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail_yesno "STEP 06 - confirmation" "After configuring the applicable NIC driver, configure NTPsec on the host.\n\nProceed?"
  local confirm_rc=$?
  set -e

  if [[ ${confirm_rc} -ne 0 ]]; then
    log "User canceled STEP 06."
    return 2  # Return 2 to indicate cancellation
  fi


  #######################################
  # 1) Install NTPsec
  #######################################
  log "[STEP 06] Installing NTPsec package"

  run_cmd "sudo apt-get update" || return 1
  run_cmd "sudo apt-get install -y ntpsec" || return 1
  #######################################
  # 2) Back up /etc/ntpsec/ntp.conf
  #######################################
  local NTP_CONF="/etc/ntpsec/ntp.conf"
  local NTP_CONF_BACKUP="/etc/ntpsec/ntp.conf.orig.$(date +%Y%m%d-%H%M%S)"

  if [[ -f "${NTP_CONF}" ]]; then
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      sudo cp -a "${NTP_CONF}" "${NTP_CONF_BACKUP}"
      log "Backed up existing ${NTP_CONF} to ${NTP_CONF_BACKUP}."
    else
      log "[DRY-RUN] Would back up ${NTP_CONF} to ${NTP_CONF_BACKUP}"
    fi
  else
    log "[STEP 06] ${NTP_CONF} not found (check ntpsec install state)"
  fi

  #######################################
  # 3) Comment default Ubuntu NTP pool/server entries
  #######################################
  log "[STEP 06] Commenting default Ubuntu NTP pool/server entries"

  if [[ -f "${NTP_CONF}" ]]; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Would comment pool/server entries in ${NTP_CONF} (0~3 ubuntu pool, ntp.ubuntu.com)"
    else
      sudo sed -i 's/^pool 0.ubuntu.pool.ntp.org iburst/#pool 0.ubuntu.pool.ntp.org iburst/' "${NTP_CONF}"
      sudo sed -i 's/^pool 1.ubuntu.pool.ntp.org iburst/#pool 1.ubuntu.pool.ntp.org iburst/' "${NTP_CONF}"
      sudo sed -i 's/^pool 2.ubuntu.pool.ntp.org iburst/#pool 2.ubuntu.pool.ntp.org iburst/' "${NTP_CONF}"
      sudo sed -i 's/^pool 3.ubuntu.pool.ntp.org iburst/#pool 3.ubuntu.pool.ntp.org iburst/' "${NTP_CONF}"
      sudo sed -i 's/^server ntp.ubuntu.com iburst/#server ntp.ubuntu.com iburst/' "${NTP_CONF}"
    fi
  fi

  #######################################
  # 4) Comment restrict default kod ... line
  #######################################
  log "[STEP 06] Commenting out restrict default kod ... rule"

  if [[ -f "${NTP_CONF}" ]]; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Would comment 'restrict default kod nomodify nopeer noquery limited' in ${NTP_CONF}"
    else
      sudo sed -i 's/^restrict default kod nomodify nopeer noquery limited/#restrict default kod nomodify nopeer noquery limited/' "${NTP_CONF}"
    fi
  fi

  #######################################
  # 5) Add Google NTP + us.pool servers, tinker panic 0, restrict default
  #######################################
  log "[STEP 06] Add Google NTP servers plus tinker panic 0, restrict default"

  local TAG_BEGIN="# XDR_NTPSEC_CONFIG_BEGIN"
  local TAG_END="# XDR_NTPSEC_CONFIG_END"

  if [[ -f "${NTP_CONF}" ]]; then
    if grep -q "${TAG_BEGIN}" "${NTP_CONF}" 2>/dev/null; then
      log "[STEP 06] XDR_NTPSEC_CONFIG block already present in ${NTP_CONF} → skip add"
    else
      local ntp_block
      ntp_block=$(cat <<EOF

${TAG_BEGIN}
# Alternate NTP servers (per docs)
server time1.google.com prefer
server time2.google.com
server time3.google.com
server time4.google.com
server 0.us.pool.ntp.org
server 1.us.pool.ntp.org

# Allow large time offsets to be corrected
tinker panic 0

# Update restrict rule
restrict default nomodify nopeer noquery notrap
${TAG_END}
EOF
)
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] Would append block to ${NTP_CONF}:\n${ntp_block}"
      else
        printf "%s\n" "${ntp_block}" | sudo tee -a "${NTP_CONF}" >/dev/null
        log "Added XDR_NTPSEC_CONFIG block to ${NTP_CONF}"
      fi
    fi
  else
    log "[STEP 06] ${NTP_CONF} missing; cannot append NTP server settings."
  fi

  #######################################
  # 6) Restart and verify NTPsec
  #######################################
  log "[STEP 06] Restart NTPsec and check status"

  run_cmd "sudo systemctl restart ntpsec" || return 1
  run_cmd "systemctl status ntpsec --no-pager || true"
  run_cmd "ntpq -p || true"
  #######################################
  # 7) Final summary
  #######################################
  : > "${tmp_info}"
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 06: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
      echo "ℹ️  In real execution mode, the following would be performed:"
      echo "   • SR-IOV driver (iavf/i40evf) installation"
      echo "   • NTPsec package installation and configuration"
      echo
    fi
    echo "📊 SR-IOV DRIVER STATUS:"
    echo
    local sriov_modules
    sriov_modules=$(lsmod | grep -E '^(iavf|i40evf)\b' 2>/dev/null || echo "No loaded modules")
    if [[ "$mode" == BRIDGE || ( "$driver" != i40e && "$driver" != ice ) ]]; then
      echo "  • Native PF driver: $driver (Intel iavf not applicable)"
    elif [[ "${sriov_modules}" == *"No loaded"* ]]; then
      echo "  ⚠️  ${sriov_modules}"
      echo "     (Driver may need to be loaded manually or after reboot)"
    else
      echo "  ✅ Loaded SR-IOV driver modules:"
      echo "${sriov_modules}" | sed 's/^/    /'
    fi
    echo
    echo "📊 NTPsec CONFIGURATION STATUS:"
    echo
    echo "1️⃣  NTPsec Configuration File:"
    if [[ -f "${NTP_CONF}" ]]; then
      echo "  ✅ Configuration file exists: ${NTP_CONF}"
      echo "  📋 XDR_NTPSEC_CONFIG section:"
      local ntp_config
      ntp_config=$(grep -n -A5 -B2 "${TAG_BEGIN}" "${NTP_CONF}" 2>/dev/null || echo "    (XDR_NTPSEC_CONFIG section not found)")
      echo "${ntp_config}" | sed 's/^/    /'
    else
      echo "  ⚠️  Configuration file not found: ${NTP_CONF}"
      echo "     (NTPsec may not be installed)"
    fi
    echo
    echo "2️⃣  NTPsec Service Status:"
    local ntpsec_status
    # Capture output and suppress stderr
    ntpsec_status=$(systemctl is-active ntpsec 2>/dev/null || echo "")
    # systemctl is-active returns "active", "inactive", "activating", "deactivating", "failed", or empty
    # If empty or not "active", consider it inactive
    if [[ -z "${ntpsec_status}" ]] || [[ "${ntpsec_status}" != "active" ]]; then
      echo "  ⚠️  ntpsec service is inactive"
    else
      echo "  ✅ ntpsec service is active"
    fi
    echo
    echo "3️⃣  NTP Synchronization Status:"
    local ntpq_output
    ntpq_output=$(ntpq -p 2>/dev/null || echo "Unable to query NTP servers")
    if [[ "${ntpq_output}" == *"Unable"* ]]; then
      echo "  ⚠️  ${ntpq_output}"
      echo "     (NTPsec may not be running or not yet synchronized)"
    else
      echo "  📋 NTP peer status:"
      echo "${ntpq_output}" | sed 's/^/    /'
    fi
    echo
    echo "💡 IMPORTANT NOTES:"
    echo "  • SR-IOV driver modules should be loaded after the previous reboot (STEP 05)"
    echo "  • If modules are not loaded, a manual reboot may be needed"
    echo "  • NTPsec synchronization may take a few minutes"
    echo "  • Verify NTP sync with: ntpq -p"
    echo
    echo "📝 NEXT STEPS:"
    echo "  • Proceed to STEP 07 (LVM Storage Configuration)"
  } >> "${tmp_info}"

  show_textbox "STEP 06 - SR-IOV(iavf/i40evf) + NTPsec summary" "${tmp_info}"

  # save_state is called from run_step()
}


dp_step07_summary() {
  local report
  report=$(mktemp /tmp/xdr_step07_df.XXXXXX) || return 1
  {
    printf 'STEP 07: Execution Summary\n\n'
    [[ "$DRY_RUN" != 1 ]] || printf 'DRY-RUN MODE: No actual changes were made\n\n'
    printf '1. Mount Points:\n'
    df -h | grep -E '/stellar/(dl|da)' || printf 'No /stellar/dl or /stellar/da mount info found.\n'
    printf '\n2. Logical Volumes:\n'
    lvs || printf 'Unable to list logical volumes.\n'
    printf '\n3. Disk Layout (lsblk):\n'
    lsblk || printf 'Unable to list block devices.\n'
    printf '\n4. Directory Ownership:\n'
    stat -c '%n %U:%G' /stellar /stellar/dl /stellar/da 2>/dev/null || true
    printf '\nNEXT STEPS: Proceed to STEP 08 (Libvirt Hooks Configuration).\n'
  } > "$report"
  show_textbox "STEP 07 summary" "$report" || true
  rm -f -- "$report"
}

step_07_lvm_storage() {
  log '[STEP 07] Start LVM storage configuration'
  load_config
  local root_dev UBUNTU_VG d current_ids recorded_ids rootlv path target active open_count domains vm selected_pv p rows stripes
  local -a disks=() old_pvs=() parts=() vms=() children=()
  local -A selected_devices=()
  root_dev=$(findmnt -n -o SOURCE /) || return 1
  UBUNTU_VG=$(lvs --noheadings -o vg_name "$root_dev" | xargs) || return 1
  [[ -n "$UBUNTU_VG" ]] || { log '[ERROR] Cannot resolve OS VG.'; return 1; }
  read -r -a disks <<< "${DATA_SSD_LIST:-}"
  if lvs vg_dl/lv_dl >/dev/null 2>&1 && dp_verify_mount /stellar/dl lv_dl_root && dp_verify_mount /stellar/da lv_da_root; then
    if whiptail_yesno 'STEP 07 - appears already configured' 'DL/DA and data volumes already exist. Skip this STEP?'; then
      log '[STEP 07] Reset skipped by user.'; return 3
    else
      local skip_rc=$?
      [[ "$skip_rc" == 1 ]] || return 2
    fi
  fi
  dp_storage_preflight "$root_dev" "$UBUNTU_VG" "${disks[@]}" || return 1
  current_ids=$(dp_disk_identities "${disks[@]}" | sort) || { log '[ERROR] Selected disk identity unavailable.'; return 1; }
  recorded_ids=$(tr ' ' '\n' <<< "${DATA_SSD_IDENTITIES:-}" | sed '/^$/d' | sort)
  if [[ -n "$recorded_ids" && "$recorded_ids" != "$current_ids" ]]; then
    log '[ERROR] Data disk identities changed. Rerun STEP 01.'; return 1
  fi
  local tmp_info
  tmp_info=$(mktemp /tmp/xdr_step07_disks.XXXXXX) || return 1
  {
    printf 'STEP 07: LVM Storage Configuration - Pre-Execution\n\nWARNING: All DL/DA VMs, root LV contents (including cached images), and data on the selected disks will be permanently deleted.\n\n'
    printf 'OS VG: %s (OS root and unrelated LVs preserved)\n' "$UBUNTU_VG"
    printf 'Root LVs to recreate: %s/lv_dl_root and %s/lv_da_root (545 GiB each)\n' "$UBUNTU_VG" "$UBUNTU_VG"
    printf 'Data LV: vg_dl/lv_dl (%s-way striped LVM)\n\n' "${#disks[@]}"
    for d in "${disks[@]}"; do lsblk -o NAME,SIZE,MODEL,TYPE,MOUNTPOINTS "/dev/$d" || return 1; done
    printf '\nSelected disk identities:\n%s\n\nMode: DRY_RUN=%s\n' "$current_ids" "$DRY_RUN"
  } > "$tmp_info"
  show_textbox 'STEP 07 - Pre-execution warning and actions' "$tmp_info" || { rm -f "$tmp_info"; return 2; }
  rm -f "$tmp_info"
  if ! whiptail_yesno 'STEP 07 - WARNING' "Permanently reset DL Root, DA Root and all data on ${DATA_SSD_LIST}? The OS LV is preserved. Continue?"; then return 2; fi
  domains=$(virsh list --all --name) || return 1
  while IFS= read -r vm; do
    if [[ "$vm" =~ ^(dl|da)-[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then vms+=("$vm"); fi
  done <<< "$domains"
  if ((${#vms[@]})); then
    confirm_destroy_vm_batch 'STEP 07 - LVM Storage' "$(printf '%s\n' "${vms[@]}")" 'DL/DA' || return 2
  fi
  # Recheck scope and identity after the confirmation, before any storage mutation.
  dp_storage_preflight "$root_dev" "$UBUNTU_VG" "${disks[@]}" || return 1
  [[ "$(dp_disk_identities "${disks[@]}" | sort)" == "$current_ids" ]] || return 1
  [[ "$(virsh list --all --name)" == "$domains" ]] || { log '[ERROR] VM set changed during confirmation.'; return 1; }
  if [[ "$DRY_RUN" == 1 ]]; then
    log '[DRY-RUN] Would delete confirmed VMs and recreate the exact three LVs, mount root volumes, and verify the resulting layout.'
    dp_step07_summary
    return 0
  fi
  # Enumerate selected PVs before changing metadata; never derive VG scope from a guessed device name.
  rows=$(pvs --noheadings -o pv_name) || return 1
  for d in "${disks[@]}"; do
    local child_rows child kind
    child_rows=$(lsblk -nr -o PATH,TYPE "/dev/$d") || return 1
    while read -r child kind; do
      [[ "$kind" == disk || "$kind" == part ]] || continue
      selected_devices["$(readlink -f "$child")"]=1
    done <<< "$child_rows"
  done
  while read -r p; do
    [[ -n "$p" ]] || continue
    if [[ ${selected_devices[$(readlink -f "$p")]+x} ]]; then old_pvs+=("$p"); fi
  done <<< "$rows"
  for vm in "${vms[@]}"; do
    case "$vm" in
      dl-*) dp_verify_mount /stellar/dl lv_dl_root && dp_vm_artifact_manifest "$vm" /stellar/dl >/dev/null || return 1 ;;
      da-*) dp_verify_mount /stellar/da lv_da_root && dp_vm_artifact_manifest "$vm" /stellar/da >/dev/null || return 1 ;;
      *) return 1 ;;
    esac
  done
  for vm in "${vms[@]}"; do
    cleanup_dl_da_vm_and_images "$vm" /stellar/dl /stellar/da 0 || return 1
  done
  local remaining expected_remaining
  remaining=$(virsh list --all --name) || return 1
  expected_remaining=$(printf '%s\n' "$domains" | awk 'NF && !/^(dl|da)-[A-Za-z0-9][A-Za-z0-9.-]*$/')
  [[ "$(printf '%s\n' "$remaining" | awk 'NF' | sort)" == "$(printf '%s\n' "$expected_remaining" | awk 'NF' | sort)" ]] || { log '[ERROR] VM inventory changed or a target VM still exists; refusing volume reset.'; return 1; }
  sync || return 1
  udevadm settle || return 1
  # Unmount only the two verified root mounts and require all target LVs to be closed.
  for rootlv in lv_dl_root lv_da_root; do
    target="/stellar/${rootlv#lv_}"; target="${target%_root}"
    if findmnt -rn -M "$target" >/dev/null; then
      dp_verify_mount "$target" "$rootlv" || return 1
      umount -- "$target" || return 1
    fi
  done
  local -a remove_lvs=()
  for path in "/dev/$UBUNTU_VG/lv_dl_root" "/dev/$UBUNTU_VG/lv_da_root" /dev/vg_dl/lv_dl; do
    if lvs "$path" >/dev/null 2>&1; then
      active=$(lvs --noheadings -o lv_active "$path" | xargs) || return 1
      if [[ "$active" == active ]]; then
        open_count=$(dmsetup info -c --noheadings -o open "$path" | xargs) || return 1
        [[ "$open_count" == 0 ]] || { log "[ERROR] LV is still open: $path"; return 1; }
      fi
      remove_lvs+=("$path")
    fi
  done
  for path in "${remove_lvs[@]}"; do lvremove --yes "$path" || return 1; done
  if vgs vg_dl >/dev/null 2>&1; then vgremove --yes vg_dl || return 1; fi
  for p in "${old_pvs[@]}"; do pvremove --yes "$p" || return 1; done
  # Disk identities must still match before the partition reset.
  [[ "$(dp_disk_identities "${disks[@]}" | sort)" == "$current_ids" ]] || return 1
  for d in "${disks[@]}"; do
    local child_rows child kind
    child_rows=$(lsblk -nr -o PATH,TYPE "/dev/$d") || return 1
    while read -r child kind; do
      if [[ "$kind" == part ]]; then wipefs -a "$child" || return 1; fi
    done <<< "$child_rows"
    wipefs -a "/dev/$d" || return 1
    parted -s "/dev/$d" mklabel gpt || return 1
    parted -s "/dev/$d" mkpart primary ext4 1MiB 100% || return 1
    partprobe "/dev/$d" || return 1
    parts+=("$(dp_partition_path "/dev/$d")")
  done
  udevadm settle || return 1
  for d in "${!disks[@]}"; do
    p=${parts[d]}
    local tries
    for ((tries=0;tries<20;tries++)); do [[ -b "$p" ]] && break; sleep 1; done
    [[ -b "$p" && "$(lsblk -no PKNAME "$p" | xargs)" == "${disks[d]}" ]] || return 1
  done
  pvcreate --yes --zero y "${parts[@]}" || return 1
  vgcreate vg_dl "${parts[@]}" || return 1
  stripes=${#parts[@]}
  lvcreate --yes --wipesignatures y --extents 100%FREE --stripes "$stripes" --name lv_dl vg_dl || return 1
  local free_bytes
  free_bytes=$(vgs --noheadings --units b --nosuffix -o vg_free "$UBUNTU_VG" | awk 'NF{printf "%.0f", $1}') || return 1
  [[ "$free_bytes" =~ ^[0-9]+$ ]] && (( free_bytes >= 1090*1024**3 )) || { log '[ERROR] Insufficient OS VG capacity after reset.'; return 1; }
  for rootlv in lv_dl_root lv_da_root; do
    lvcreate --yes --wipesignatures y -L 545G -n "$rootlv" "$UBUNTU_VG" || return 1
  done
  for path in "/dev/$UBUNTU_VG/lv_dl_root" "/dev/$UBUNTU_VG/lv_da_root" /dev/vg_dl/lv_dl; do
    mkfs.ext4 -F "$path" || return 1
    [[ "$(blkid -p -s TYPE -o value "$path")" == ext4 ]] || return 1
  done
  mkdir -p /stellar/dl /stellar/da || return 1
  dp_install_root_fstab "/dev/$UBUNTU_VG/lv_dl_root" "/dev/$UBUNTU_VG/lv_da_root" || return 1
  systemctl daemon-reload || return 1
  mount /stellar/dl || return 1
  mount /stellar/da || return 1
  dp_verify_mount /stellar/dl lv_dl_root || return 1
  dp_verify_mount /stellar/da lv_da_root || return 1
  [[ "$(lvs --noheadings -o segtype,stripes vg_dl/lv_dl | xargs)" == "striped $stripes" ]] || return 1
  if id stellar >/dev/null 2>&1; then chown stellar:stellar /stellar /stellar/dl /stellar/da || return 1; fi
  DATA_SSD_IDENTITIES=$(tr '\n' ' ' <<< "$current_ids" | xargs)
  save_config || return 1
  log '[STEP 07] Verified full DL/DA root and data LV reset. STEP 09 must download fresh images.'
  dp_step07_summary
  return 0
}

dp_oom_recorder_content() {
  cat <<'EOF'
#!/bin/bash
exec python3 - "$@" <<'OOM_RECOVERY_PY'
import fcntl, json, os, pathlib, re, stat, subprocess, sys, tempfile, time
RUN = pathlib.Path("/run/libvirt/qemu")
LOCK = pathlib.Path("/run/xdr-installer/installer.lock")
PENDING = pathlib.Path("/root/xdr-installer/state/rename-vm.pending")
NAME = re.compile(r"(?:dl|da)-(?:master|worker[1-9][0-9]{0,5})")
UUID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")

def read_safe(p, limit=8192):
    fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        m = os.fstat(f.fileno())
        if not stat.S_ISREG(m.st_mode) or m.st_uid != 0 or m.st_nlink != 1:
            raise ValueError("Untrusted runtime record")
        b = f.read(limit+1)
        if len(b)>limit: raise ValueError("Oversized runtime record")
        return b.decode()

def atomic(p, data):
    fd, tmp = tempfile.mkstemp(prefix="."+p.name+".", dir=p.parent)
    try:
        with os.fdopen(fd,"w") as f:
            os.fchmod(f.fileno(),0o600); f.write(data); f.flush(); os.fsync(f.fileno())
        os.replace(tmp,p)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)

def vir(*args):
    return subprocess.check_output(["virsh","-c","qemu:///system",*args],
        text=True,stderr=subprocess.DEVNULL,timeout=30,env={**os.environ,"LC_ALL":"C"}).strip()

def boot():
    return pathlib.Path("/proc/sys/kernel/random/boot_id").read_text().strip()

def mono():
    return time.monotonic_ns()//1000

def identity(pid):
    p=pathlib.Path("/proc")/str(pid)
    cmd=(p/"cmdline").read_bytes().split(b"\0")
    if not cmd or not pathlib.Path(os.fsdecode(cmd[0])).name.startswith("qemu-system-"):
        raise ValueError("Not a QEMU process")
    uuid=cmd[cmd.index(b"-uuid")+1].decode()
    if not UUID.fullmatch(uuid): raise ValueError("Invalid QEMU UUID")
    start=int((p/"stat").read_text().rsplit(")",1)[1].split()[19])
    cg=(p/"cgroup").read_text().splitlines()
    cgroups=[x.split(":",2)[2] for x in cg if x.count(":")>=2]
    cgroups=sorted(set(x for x in cgroups if x!="/" and x.startswith("/")))
    if not cgroups: raise ValueError("No QEMU cgroup identity")
    return uuid, start, cgroups

def record(name):
    if not NAME.fullmatch(name): return
    for _ in range(60):
        try:
            pid=int(read_safe(RUN/(name+".pid"),128).strip())
            if pid<=1: raise ValueError("Invalid PID")
            u,start,cgroups=identity(pid)
            # The hook launches this asynchronously; avoid accepting a PID
            # from a different domain or a previous launch.
            if vir("domuuid",name)!=u or vir("domstate",u)!="running":
                raise ValueError("Domain not running")
            if identity(pid)!=(u,start,cgroups) or int(read_safe(RUN/(name+".pid"),128))!=pid:
                raise ValueError("QEMU identity changed")
            r={"version":1,"name":name,"pid":pid,"uuid":u,"boot":boot(),"start_ticks":start,
               "recorded_us":mono(),"cgroups":cgroups}
            atomic(RUN/(name+".lkg"),str(pid)+"\n")
            atomic(RUN/(name+".lkg.meta.json"),json.dumps(r)+"\n")
            return
        except (OSError,ValueError,IndexError,subprocess.SubprocessError):
            time.sleep(5)
    raise SystemExit(1)

def matching_event(r, entries, now, current_boot):
    # Require the exact current boot, a kernel event AFTER the last observed
    # identity, exact PID and exact QEMU cgroup. A generic "Killed process"
    # line or PID prefix is never enough. Installer maintenance can defer the
    # cron job; do not expire a proven crash solely due to that deferral.
    try:
        if (r["version"]!=1 or r["boot"]!=current_boot or
            type(r["pid"]) is not int or r["pid"]<=1 or
            type(r["start_ticks"]) is not int or r["start_ticks"]<=0 or
            type(r["recorded_us"]) is not int or r["recorded_us"]>now or
            not UUID.fullmatch(r["uuid"]) or not NAME.fullmatch(r["name"]) or
            not isinstance(r["cgroups"],list) or not r["cgroups"]): return False
        for x in entries:
            if x.get("_BOOT_ID","")!=current_boot.replace("-",""): continue
            ts=int(x.get("__MONOTONIC_TIMESTAMP","0"))
            if not r["recorded_us"]<=ts<=now: continue
            m=re.search(r"(?:^| )oom-kill:.*(?:^|,)task_memcg=([^,]+),task=(qemu-system[^,]*),pid=([0-9]+)(?:,|$)",x.get("MESSAGE",""))
            if m and int(m[3])==r["pid"] and m[1] in r["cgroups"]:
                return True
    except (KeyError,TypeError,ValueError): pass
    return False

def recover():
    # Coordinate with the same global lock as the Installer. Do not restart
    # while deployment/rename is active. Missing or unsafe state => no action.
    if not LOCK.parent.exists():
        LOCK.parent.mkdir(mode=0o700,exist_ok=True)
    m=LOCK.parent.lstat()
    if not stat.S_ISDIR(m.st_mode) or m.st_uid!=0 or m.st_mode&0o077:return
    fd=os.open(LOCK,os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,"w") as lock:
        m=os.fstat(lock.fileno())
        if not stat.S_ISREG(m.st_mode) or m.st_uid!=0 or m.st_nlink!=1:return
        try: fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return
        if PENDING.exists() or PENDING.is_symlink():return
        try:
            output=subprocess.check_output(["journalctl","-k","-b","--grep=oom-kill:","-o","json","--no-pager"],
                text=True,timeout=20,stderr=subprocess.DEVNULL)
            entries=[json.loads(x) for x in output.splitlines() if x]
        except (OSError,ValueError,subprocess.SubprocessError):return
        for file in RUN.glob("*.lkg.meta.json"):
            try:
                recover_one(file,entries)
            except (OSError,KeyError,ValueError,subprocess.SubprocessError):
                continue

def recover_one(file, entries):
    name=file.name.removesuffix(".lkg.meta.json")
    if not NAME.fullmatch(name):return False
    raw=read_safe(file)
    r=json.loads(raw); pid=int(read_safe(RUN/(name+".lkg"),128))
    if r["name"]!=name or r["pid"]!=pid or not matching_event(r,entries,mono(),boot()):return False
    if (pathlib.Path("/proc")/str(pid)).exists():return False
    if any((RUN/(name+x)).exists() or (RUN/(name+x)).is_symlink() for x in (".pid",".xml")):return False
    u=r["uuid"]
    if vir("domuuid",name)!=u or vir("domstate",u,"--reason")!="shut off (crashed)":return False
    # Retain the exact evidence until virsh start succeeds. The asynchronous
    # QEMU hook may already have recorded a new identity when start returns;
    # never delete or overwrite that newer record. Mark only this generation
    # as recovered, so a subsequent cron invocation cannot replay it.
    consumed=RUN/(name+".lkg.recovered")
    try:
        if read_safe(consumed)==raw:return False
    except FileNotFoundError:
        pass
    if PENDING.exists() or PENDING.is_symlink() or read_safe(file)!=raw:return False
    vir("start",u)
    atomic(consumed,raw)
    return True

def main():
    if os.geteuid()!=0:raise SystemExit(1)
    if len(sys.argv)!=2:raise SystemExit(2)
    if sys.argv[1]=="--recover":recover()
    else:record(sys.argv[1])

if __name__=="__main__":main()
OOM_RECOVERY_PY
EOF
}

dp_oom_checker_content() {
  cat <<'EOF'
#!/bin/bash
# Legacy numeric-only LKG records are intentionally not sufficient for recovery.
exec /usr/bin/last_known_good_pid --recover
EOF
}

# Install only the two recovery executables; safe to refresh running domains
# without reapplying NAT hooks, stopping guests, or changing cluster mode.
dp_install_oom_helpers() {
  local file tmp renderer names name
  if [[ "${DRY_RUN:-1}" == 1 ]]; then
    log '[DRY-RUN] Would update OOM recovery helpers and record running DL/DA identities.'
    return 0
  fi
  [[ "$EUID" == 0 ]] || return 1
  names=$(virsh -c qemu:///system list --name) || return 1
  for file in /usr/bin/check_vm_state /usr/bin/last_known_good_pid; do
    if [[ -e "$file" || -L "$file" ]]; then
      [[ -f "$file" && ! -L "$file" && "$(stat -c '%u:%h' "$file")" == 0:1 ]] || return 1
    fi
  done
  # Atomic replacement avoids partially written executables during cron.
  for file in /usr/bin/last_known_good_pid /usr/bin/check_vm_state; do
    renderer=dp_oom_recorder_content
    [[ "$file" != /usr/bin/check_vm_state ]] || renderer=dp_oom_checker_content
    tmp=$(mktemp /usr/bin/.xdr-oom.XXXXXX) || return 1
    if ! "$renderer" > "$tmp" || ! bash -n "$tmp" || ! chmod 0755 "$tmp" || ! mv -T -- "$tmp" "$file"; then
      rm -f -- "$tmp"; return 1
    fi
  done
  while IFS= read -r name; do
    [[ "$name" =~ ^(dl|da)-(master|worker[1-9][0-9]{0,5})$ ]] || continue
    # Skip paused/nonrunning guests; normal start hook records them later.
    [[ "$(LC_ALL=C virsh -c qemu:///system domstate "$name")" == running ]] || continue
    timeout 25 /usr/bin/last_known_good_pid "$name" || { log "[ERROR] Cannot record live QEMU identity: $name"; return 1; }
  done <<< "$names"
  log '[STEP 08] OOM helpers updated; running DL/DA identities recorded.'
}

# Remove only the exact old generated VF assignment, never rename or trigger NICs.
# A persistent retry marker ensures a failed initramfs rebuild is not forgotten.
dp_cluster_clean_early_vf_rules() {
  local pf cfg expected post backup marker file rc
  [[ "${CLUSTER_NIC_TYPE:-BRIDGE}" == SRIOV ]] || return 0
  [[ "${DRY_RUN:-1}" == 0 ]] || return 0
  [[ "$EUID" == 0 ]] || return 1
  pf=$(dp_cluster_pf_path) || return 1
  cfg=/etc/network/interfaces.d/00-cltr0.cfg
  post=$(dp_cluster_vf_postup "${pf##*/}" "${CLTR0_NUMVFS:-2}") || return 1
  expected=$'auto cltr0\niface cltr0 inet manual\n'"$post"
  [[ "$(cat "$cfg")" == "$expected" ]] || return 1
  marker="$STATE_DIR/vf-initramfs.pending"
  backup=$(mktemp -d /root/xdr-vf-boot-backup.XXXXXX) || return 1
  # Preflight both files before writing either. Preserve all unrelated rules.
  rc=0
  python3 - "${pf##*/}" "${CLTR0_NUMVFS:-2}" "$backup" "$marker" <<'DP_VF_RULES_PY' || rc=$?
import os,pathlib,re,stat,sys,tempfile
pci,num,backup,marker=sys.argv[1:]
paths=[pathlib.Path(d)/"99-custom-ifnames.rules" for d in ("/etc/udev/rules.d","/usr/lib/udev/rules.d")]
old=f'ACTION=="add", SUBSYSTEM=="net", KERNELS=="{pci}", NAME:="cltr0", ATTR{{device/sriov_numvfs}}="{num}"'
new=old.split(", ATTR{",1)[0]
changes=[]
for p in paths:
    m=p.lstat()
    if not stat.S_ISREG(m.st_mode) or m.st_uid!=0 or m.st_nlink!=1 or m.st_mode&0o022:raise SystemExit(1)
    text=p.read_text()
    if not text.startswith("# XDR Installer persistent interface names (declarative)\n"):raise SystemExit(1)
    lines=text.splitlines()
    if lines.count(old)+lines.count(new)!=1:raise SystemExit(1)
    if any("sriov_numvfs" in l and l!=old for l in lines):raise SystemExit(1)
    if old in lines:changes.append((p,m,text,text.replace(old+"\n",new+"\n")))
if not changes:raise SystemExit(0)
# Root-only recovery copies and durable intent before touching rules.
for p,m,text,newtext in changes:
    (pathlib.Path(backup)/("etc.rules" if str(p).startswith("/etc/") else "usr.rules")).write_text(text)
fd=os.open(marker,os.O_CREAT|os.O_WRONLY|os.O_NOFOLLOW,0o600)
os.close(fd)
for p,m,text,newtext in changes:
    if p.read_text()!=text:raise SystemExit(1)
    fd,tmp=tempfile.mkstemp(prefix=".xdr-vf-",dir=p.parent)
    try:
        with os.fdopen(fd,"w") as f:
            os.fchmod(f.fileno(),stat.S_IMODE(m.st_mode));f.write(newtext);f.flush();os.fsync(f.fileno())
        os.replace(tmp,p)
    finally:
        if os.path.exists(tmp):os.unlink(tmp)
DP_VF_RULES_PY
  ((rc==0)) || { log "[ERROR] VF rule migration refused or failed. Backup: $backup"; return 1; }
  if [[ -e "$marker" ]]; then
    udevadm control --reload-rules || return 1
    update-initramfs -u -k all || { log '[ERROR] Initramfs rebuild failed; retry before reboot.'; return 1; }
    rm -f -- "$marker"
    log "[STEP 12] Legacy early VF creation removed; initramfs rebuilt. Backup: $backup"
  fi
}

# Libvirt owns its default-network chains; persisting its generated snapshot
# creates a second copy on each boot. XDR hook rules are also runtime-owned.
# Preserve all other administrator rules and ipset ACLs. Refuse unknown contents/references rather than guessing.
dp_saved_firewall() {
  local mode="${1:-check}" file="${2:-/etc/iptables/rules.v4}"
  if [[ "$mode" == apply && "${DRY_RUN:-1}" == 1 ]]; then
    log '[DRY-RUN] Would remove only known default-network and QEMU runtime rules from saved IPv4 firewall.'
    return 0
  fi
  [[ -e "$file" || -L "$file" ]] || return 0
  python3 - "$mode" "$file" <<'DP_SAVED_FW_PY'
import os,re,stat,subprocess,sys,tempfile,pathlib,xml.etree.ElementTree as ET
mode,path=sys.argv[1:];p=pathlib.Path(path)
chains={"mangle":{"LIBVIRT_PRT":"POSTROUTING"},
        "nat":{"LIBVIRT_PRT":"POSTROUTING"},
        "filter":{"LIBVIRT_INP":"INPUT","LIBVIRT_OUT":"OUTPUT",
                  "LIBVIRT_FWI":"FORWARD","LIBVIRT_FWO":"FORWARD","LIBVIRT_FWX":"FORWARD"}}
# Exact iptables-save representation for the supported virbr0 /24 NAT network.
known={
 "mangle":{"-A LIBVIRT_PRT -o virbr0 -p udp -m udp --dport 68 -j CHECKSUM --checksum-fill"},
 "nat":{
 "-A LIBVIRT_PRT -s 192.168.122.0/24 -d 224.0.0.0/24 -j RETURN",
 "-A LIBVIRT_PRT -s 192.168.122.0/24 -d 255.255.255.255/32 -j RETURN",
 "-A LIBVIRT_PRT -s 192.168.122.0/24 ! -d 192.168.122.0/24 -p tcp -j MASQUERADE --to-ports 1024-65535",
 "-A LIBVIRT_PRT -s 192.168.122.0/24 ! -d 192.168.122.0/24 -p udp -j MASQUERADE --to-ports 1024-65535",
 "-A LIBVIRT_PRT -s 192.168.122.0/24 ! -d 192.168.122.0/24 -j MASQUERADE"},
 "filter":{
 "-A LIBVIRT_FWI -d 192.168.122.0/24 -o virbr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT",
 "-A LIBVIRT_FWI -o virbr0 -j REJECT --reject-with icmp-port-unreachable",
 "-A LIBVIRT_FWO -s 192.168.122.0/24 -i virbr0 -j ACCEPT",
 "-A LIBVIRT_FWO -i virbr0 -j REJECT --reject-with icmp-port-unreachable",
 "-A LIBVIRT_FWX -i virbr0 -o virbr0 -j ACCEPT"}}
for proto in ("tcp","udp"):
 for chain,iface,ports in (("LIBVIRT_INP","-i",(53,67)),("LIBVIRT_OUT","-o",(53,68))):
  for port in ports:known["filter"].add(f"-A {chain} {iface} virbr0 -p {proto} -m {proto} --dport {port} -j ACCEPT")
# These are the exact rules emitted by the managed QEMU hook (all roles).
# Remove the saved FORWARD accepts as well, so the start hook can insert them
# above libvirt's reject jumps instead of finding a stale rule below them.
xdr={"nat":set(),"filter":set()}
for role,addr,ssh,tcp,udp in (
 ("dl","192.168.122.2",2222,(*range(6640,6649),8443),()),
 ("da","192.168.122.3",2223,(8888,8889),(162,)),
 ("datasensor","192.168.122.4",2224,(514,2055,"5000:6000"),(514,2055,"5000:6000",4789,8472))):
 xdr["filter"].add(f"-A FORWARD -d {addr}/32 -o virbr0 -j ACCEPT")
 for proto,ports in (("tcp",(*tcp,ssh)),("udp",udp)):
  for port in ports:
   dest=22 if port==ssh else str(port).replace(":","-")
   xdr["nat"].add(f"-A PREROUTING ! -s {addr}/32 -i mgt -p {proto} -m {proto} --dport {port} -j DNAT --to-destination {addr}:{dest}")
for port in (80,443):
 xdr["nat"].add(f"-A PREROUTING -i mgt -p tcp -m set ! --match-set ui src -m tcp --dport {port} -j DNAT --to-destination 192.168.122.2:{port}")
xdr["nat"].add("-A PREROUTING -i hostmgmt -p tcp -m tcp --dport 443 -j DNAT --to-destination 192.168.122.2:443")
def plan(data):
 table=None;out=[];removed=0
 for line in data.splitlines(keepends=True):
  x=line.strip()
  if x.startswith("*"):table=x[1:]
  if x=="COMMIT":table=None
  managed=chains.get(table,{})
  # Match actual chain names, not arbitrary text/comment substrings.
  if not x or x.startswith("#"):
   out.append(line);continue
  if x.startswith(":"):
   name=x.split()[0][1:]
   if name in managed:
    if not re.fullmatch(r":"+name+r" - \[\d+:\d+\]",x):raise ValueError("unexpected libvirt chain declaration")
    removed+=1;continue
  elif x.startswith("-A "):
   if x in xdr.get(table,set()):
    removed+=1;continue
   parts=x.split()
   if parts[1] in managed or any(parts[i] in ("-j","--jump","-g","--goto") and parts[i+1] in managed for i in range(len(parts)-1)):
    if x not in known.get(table,set()) and x not in {f"-A {parent} -j {name}" for name,parent in managed.items()}:
     raise ValueError("custom or unsupported rule in saved libvirt chain")
    removed+=1;continue
  out.append(line)
 return "".join(out),removed
def topology():
 # Only migrate when the installed hooks can recreate the managed rules.
 hook=pathlib.Path("/etc/libvirt/hooks/qemu")
 hst=hook.lstat()
 if not stat.S_ISREG(hst.st_mode) or hst.st_uid!=0 or hst.st_nlink!=1 or hst.st_mode&0o022 or not hst.st_mode&0o111:raise ValueError("unsafe QEMU hook")
 h=hook.read_text()
 if not all(x in h for x in ("xdr_iptables_rule() {","xdr_iptables_rule add FORWARD","xdr_iptables_rule add -t nat PREROUTING","GUEST_IP=192.168.122.2","GUEST_IP=192.168.122.3","GUEST_IP=192.168.122.4")):
  raise ValueError("run STEP 08 to install the current managed QEMU hook first")
 subprocess.run(["bash","-n",str(hook)],check=True,timeout=5)
 # This is deliberately restricted to the one default management NAT network.
 names=subprocess.check_output(["virsh","-c","qemu:///system","net-list","--all","--name"],text=True,timeout=10).split()
 if names!=["default"]:raise ValueError("unsupported libvirt network inventory")
 info=subprocess.check_output(["virsh","-c","qemu:///system","net-info","default"],text=True,timeout=10,env={**os.environ,"LC_ALL":"C"})
 if not re.search(r"(?m)^Autostart:\s+yes\s*$",info):raise ValueError("default network is not autostarted")
 root=ET.fromstring(subprocess.check_output(["virsh","-c","qemu:///system","net-dumpxml","default","--inactive"],text=True,timeout=10))
 f,b=root.find("forward"),root.find("bridge");ips=root.findall("ip")
 if f is None or f.get("mode")!="nat" or b is None or b.get("name")!="virbr0" or len(ips)!=1 or ips[0].get("address")!="192.168.122.1" or not (ips[0].get("netmask")=="255.255.255.0" or ips[0].get("prefix")=="24"):
  raise ValueError("unsupported default network topology")
def main():
 st=p.lstat()
 if not stat.S_ISREG(st.st_mode) or st.st_uid!=0 or st.st_nlink!=1 or st.st_mode&0o022:raise ValueError("unsafe saved firewall file")
 original=p.read_bytes()
 candidate,count=plan(original.decode("utf-8"))
 if not count:print("Saved firewall contains no known libvirt/QEMU runtime rules.");return 0
 if mode=="check":print(f"Saved firewall contains {count} libvirt/QEMU runtime entries.");return 3
 topology()
 if mode=="preview":print(f"Would remove {count} libvirt/QEMU runtime entries; other rules unchanged.");return 0
 if mode!="apply":raise ValueError("unsupported mode")
 if os.geteuid()!=0:raise ValueError("root required")
 # Validate without loading firewall rules. Never reload or flush live tables.
 subprocess.run(["iptables-restore","--test"],input=candidate,text=True,check=True,timeout=20)
 backupfd,backup=tempfile.mkstemp(prefix=p.name+".xdr-backup.",dir=p.parent)
 with os.fdopen(backupfd,"wb") as f:
  f.write(original);f.flush();os.fsync(f.fileno())
 fd,tmp=tempfile.mkstemp(prefix=".xdr-fw.",dir=p.parent)
 try:
  with os.fdopen(fd,"wb") as f:
   os.fchmod(f.fileno(),stat.S_IMODE(st.st_mode));os.fchown(f.fileno(),st.st_uid,st.st_gid)
   f.write(candidate.encode("utf-8"));f.flush();os.fsync(f.fileno())
  now=p.lstat()
  if (now.st_dev,now.st_ino,now.st_mtime_ns,now.st_size)!=(st.st_dev,st.st_ino,st.st_mtime_ns,st.st_size) or p.read_bytes()!=original:raise ValueError("saved firewall changed concurrently")
  os.replace(tmp,p)
  dirfd=os.open(p.parent,os.O_DIRECTORY);os.fsync(dirfd);os.close(dirfd)
 finally:
  if os.path.exists(tmp):os.unlink(tmp)
 print(f"Removed {count} saved libvirt/QEMU runtime entries. Backup: {backup}")
 return 0
try:sys.exit(main())
except (ValueError,OSError,subprocess.SubprocessError,ET.ParseError) as exc:
 print("Saved firewall unchanged or requires review: "+str(exc),file=sys.stderr);sys.exit(1)
DP_SAVED_FW_PY
}

dp_firewall_boot_validation() {
  local result
  if grep -q '^xdr_iptables_rule()' /etc/libvirt/hooks/qemu 2>/dev/null; then
    installer_validation_item OK DP-NAT-HOOK 'Idempotent QEMU NAT hook installed.'
  else
    installer_validation_item WARN DP-NAT-HOOK 'Legacy QEMU NAT hook may duplicate rules.' 'Run STEP 08.'
  fi
  if command -v iptables-save >/dev/null && result=$(iptables-save 2>/dev/null); then
    if awk '/^\*/{table=$0} /^-A / && ($2 ~ /^LIBVIRT_/ || / -j LIBVIRT_/ || / -j DNAT .*192\.168\.122\.[234]:/ || /-d 192\.168\.122\.[234]\/32 -o virbr0 -j ACCEPT$/) {key=table SUBSEP $0;if(seen[key]++)dup=1} END{exit dup?1:0}' <<< "$result"; then
      installer_validation_item OK DP-NAT-RUNTIME 'No duplicate managed NAT/forwarding rules.'
    else
      installer_validation_item WARN DP-NAT-RUNTIME 'Duplicate managed NAT/forwarding rules detected.' 'Run STEP 08 and reboot in a maintenance window.'
    fi
  else
    installer_validation_item INFO DP-NAT-RUNTIME 'Runtime firewall could not be inspected.'
  fi
  if result=$(dp_saved_firewall check 2>&1); then
    installer_validation_item OK DP-NAT-SAVED 'No saved libvirt/QEMU runtime entries.'
  else
    installer_validation_item WARN DP-NAT-SAVED 'Saved firewall contains runtime entries or needs review.' 'Run STEP 08; review custom rules before reboot.'
  fi
}

dp_boot_recovery_validation() {
  dp_firewall_boot_validation
  local f routes
  if routes=$(LC_ALL=C ip -4 route show table rt_mgt 2>&1) || [[ "$routes" == *'FIB table does not exist'* ]]; then
    installer_validation_item OK DP-RT-MGT 'Management routing table name is recognized.'
  else
    installer_validation_item FAIL DP-RT-MGT 'Management routing table name is missing or invalid.' 'Run STEP 08 before reboot.'
  fi
  if cmp -s /usr/bin/last_known_good_pid <(dp_oom_recorder_content) &&
     cmp -s /usr/bin/check_vm_state <(dp_oom_checker_content) &&
     [[ -x /usr/bin/last_known_good_pid && -x /usr/bin/check_vm_state ]]; then
    installer_validation_item OK DP-OOM 'Current OOM recovery helpers installed.'
  else
    installer_validation_item WARN DP-OOM 'OOM recovery helpers need updating.' 'Run STEP 08.'
  fi
  if [[ "${CLUSTER_NIC_TYPE:-BRIDGE}" == SRIOV ]]; then
    local pf post expected
    if pf=$(dp_cluster_pf_path) && post=$(dp_cluster_vf_postup "${pf##*/}" "${CLTR0_NUMVFS:-2}") &&
       expected=$'auto cltr0\niface cltr0 inet manual\n'"$post" &&
       [[ "$(cat /etc/network/interfaces.d/00-cltr0.cfg 2>/dev/null)" == "$expected" &&
          -f /etc/udev/rules.d/99-custom-ifnames.rules && -f /usr/lib/udev/rules.d/99-custom-ifnames.rules &&
          ! -e "$STATE_DIR/vf-initramfs.pending" ]] &&
       ! grep -qs 'sriov_numvfs' /etc/udev/rules.d/99-custom-ifnames.rules /usr/lib/udev/rules.d/99-custom-ifnames.rules; then
      installer_validation_item OK DP-VF-BOOT 'Cluster VF initialization is configured after interface UP.'
    else
      installer_validation_item WARN DP-VF-BOOT 'Cluster VF boot configuration needs updating.' 'Run STEP 12 before reboot.'
    fi
  fi
}

step_08_libvirt_hooks() {
  log "[STEP 08] Install libvirt hooks (/etc/libvirt/hooks/network, /etc/libvirt/hooks/qemu)"
  load_config

  local tmp_info="/tmp/xdr_step08_info.txt"
  : > "${tmp_info}"

  #######################################
  # 0) Summarize current hooks state
  #######################################
  {
    echo "/etc/libvirt/hooks directory and scripts status"
    echo "-------------------------------------------"
    echo
    echo "# Directory existence"
    if [[ -d /etc/libvirt/hooks ]]; then
      echo "/etc/libvirt/hooks directory exists."
      echo
      echo "# /etc/libvirt/hooks/network (first 20 lines if present)"
      if [[ -f /etc/libvirt/hooks/network ]]; then
        sed -n '1,20p' /etc/libvirt/hooks/network
      else
        echo "(no network script)"
      fi
      echo
      echo "# /etc/libvirt/hooks/qemu (first 20 lines if present)"
      if [[ -f /etc/libvirt/hooks/qemu ]]; then
        sed -n '1,20p' /etc/libvirt/hooks/qemu
      else
        echo "(no qemu script)"
      fi
    else
      echo "/etc/libvirt/hooks directory does not exist yet."
    fi
  } >> "${tmp_info}"

  show_textbox "STEP 08 - Current hooks state" "${tmp_info}"

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail_yesno "STEP 08 - confirmation" "Create/overwrite /etc/libvirt/hooks/network and qemu scripts per docs.\n\nProceed?"
  local confirm_rc=$?
  set -e

  if [[ ${confirm_rc} -ne 0 ]]; then
    log "User canceled STEP 08."
    return 2  # Return 2 to indicate cancellation
  fi


  #######################################
  # 1) Create /etc/libvirt/hooks directory
  #######################################
  if [[ "${DRY_RUN}" -eq 0 ]]; then dp_ensure_rt_mgt || return 1; fi
  log "[STEP 08] Create /etc/libvirt/hooks directory if missing"
  run_cmd "sudo mkdir -p /etc/libvirt/hooks" || return 1
  #######################################
  # 2) Create /etc/libvirt/hooks/network (per docs)
  #######################################
  local HOOK_NET="/etc/libvirt/hooks/network"
  local HOOK_NET_BAK="/etc/libvirt/hooks/network.backup.$(date +%Y%m%d-%H%M%S)"

  log "[STEP 08] Create/update ${HOOK_NET}"

  if [[ -f "${HOOK_NET}" ]]; then
    log "[STEP 08] Backing up existing ${HOOK_NET}"
    run_cmd "sudo cp -a ${HOOK_NET} ${HOOK_NET_BAK}" || return 1
    log "Backed up existing ${HOOK_NET} to ${HOOK_NET_BAK}."
  fi

  local net_hook_content
  net_hook_content=$(cat <<'EOF'
#!/bin/bash
# Last Update: 2020-01-06
# Update the following variables to fit your setup

if [ "$1" = "default" ]; then
    MGT_BR_NET='192.168.122.0/24'
    MGT_BR_IP='192.168.122.1'
    MGT_BR_DEV='virbr0'
    RT='rt_mgt'

    if [ "$2" = "stopped" ] || [ "$2" = "reconnect" ]; then
        ip route del $MGT_BR_NET via $MGT_BR_IP dev $MGT_BR_DEV table $RT
        ip rule del from $MGT_BR_NET table $RT
    fi

    if [ "$2" = "started" ] || [ "$2" = "reconnect" ]; then
        ip route add $MGT_BR_NET via $MGT_BR_IP dev $MGT_BR_DEV table $RT
        ip rule add from $MGT_BR_NET table $RT
    fi
fi
EOF
)

  log "[STEP 08] Writing network hook script to ${HOOK_NET}"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would write the following to ${HOOK_NET}:\n${net_hook_content}"
  else
    printf "%s\n" "${net_hook_content}" | run_cmd "sudo tee ${HOOK_NET} >/dev/null" || return 1
  fi

  run_cmd "sudo chmod +x ${HOOK_NET}" || return 1
  #######################################
  # 3) Create /etc/libvirt/hooks/qemu (full version)
  #######################################
  local HOOK_QEMU="/etc/libvirt/hooks/qemu"
  local HOOK_QEMU_BAK="/etc/libvirt/hooks/qemu.backup.$(date +%Y%m%d-%H%M%S)"

  log "[STEP 08] Create/update ${HOOK_QEMU} (full NAT + OOM restart script)"

  if [[ -f "${HOOK_QEMU}" ]]; then
    log "[STEP 08] Backing up existing ${HOOK_QEMU}"
    run_cmd "sudo cp -a ${HOOK_QEMU} ${HOOK_QEMU_BAK}" || return 1
    log "Backed up existing ${HOOK_QEMU} to ${HOOK_QEMU_BAK}."
  fi

  local qemu_hook_content
  qemu_hook_content=$(cat <<'EOF'
#!/bin/bash
# Last Update: 2025-11-27 (unified mgt network)
# IMPORTANT: Change the "VM NAME" string to match your actual VM Name.
# In order to create rules to other VMs, just duplicate the below block and configure
# it accordingly.

case "${1:-}" in dl-master|da-master|datasensor) ;; *) exit 0 ;; esac
case "${2:-}" in start|stopped|reconnect) ;; *) exit 0 ;; esac
exec 9>/run/lock/xdr-libvirt-nat.lock || exit 1
flock -w 30 9 || exit 1
# Idempotent exact-match NAT/forwarding operations. Do not flush any chain.
# The generated hook calls these only for its own known DL/DA/data sensor rules.
xdr_iptables_rule() {
  local action="$1" table=filter chain rc n; shift
  if [[ "${1:-}" == -t ]]; then table="$2"; shift 2; fi
  chain="$1"; shift
  [[ "$table" == nat || "$table" == filter ]] || return 1
  [[ "$chain" == PREROUTING || "$chain" == FORWARD ]] || return 1
  if [[ "$action" == add ]]; then
    if /sbin/iptables -w 10 -t "$table" -C "$chain" "$@" >/dev/null 2>&1; then return 0; else rc=$?; fi
    [[ "$rc" == 1 ]] || return "$rc"
    /sbin/iptables -w 10 -t "$table" -I "$chain" "$@"
  elif [[ "$action" == delete ]]; then
    # Reconnect and stop also clean old duplicate copies of this exact rule.
    for ((n=0;n<128;n++)); do
      if /sbin/iptables -w 10 -t "$table" -C "$chain" "$@" >/dev/null 2>&1; then
        /sbin/iptables -w 10 -t "$table" -D "$chain" "$@" || return 1
      else
        rc=$?; [[ "$rc" == 1 ]] && return 0; return "$rc"
      fi
    done
    return 1
  else return 1
  fi
}

# UI exception list (internal management IP addresses of DLm, DAm, SDS)
# Unified topology: DL = 192.168.122.2, DA = 192.168.122.3
# If datasensor is attached to virbr0 as 192.168.122.4, add it below
UI_EXC_LIST=(192.168.122.2 192.168.122.3)
IPSET_UI='ui'

# Create ipset ui if missing + add exception IPs
if [[ "${2}" != stopped ]]; then
  ipset create "$IPSET_UI" hash:ip -exist || exit 1
  for IP in "${UI_EXC_LIST[@]}"; do
    ipset add "$IPSET_UI" "$IP" -exist || exit 1
  done
fi

########################
# dl-master NAT / forwarding
########################
if [ "${1}" = "dl-master" ]; then
  GUEST_IP=192.168.122.2
  HOST_SSH_PORT=2222
  GUEST_SSH_PORT=22
  UI_PORTS=(80 443)
  TCP_PORTS=(6640 6641 6642 6643 6644 6645 6646 6647 6648 8443)
  BRIDGE='virbr0'
  MGT_INTF='mgt'

  if [ "${2}" = "stopped" ] || [ "${2}" = "reconnect" ]; then
    xdr_iptables_rule delete FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT || exit 1
    xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT || exit 1
    for PORT in ${TCP_PORTS[@]}; do
      #/sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p tcp -m set ! --match-set $IPSET_CM src --dport $PORT -j DNAT --to $GUEST_IP:$PORT
      xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
    done
    for PORT in ${UI_PORTS[@]}; do
      xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p tcp -m set ! --match-set $IPSET_UI src --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
      #/sbin/iptables -t nat -D PREROUTING -p tcp ! -s 192.168.122.0/23 --dport $UI_PORT -j DNAT --to $GUEST_IP:PORT
    done
    # Remove additional DNAT for DL Web UI via hostmgmt
    xdr_iptables_rule delete -t nat PREROUTING -i hostmgmt -p tcp --dport 443 -j DNAT --to $GUEST_IP:443 || exit 1
  fi

  if [ "${2}" = "start" ] || [ "${2}" = "reconnect" ]; then
    xdr_iptables_rule add FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT || exit 1
    xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT || exit 1
    for PORT in ${TCP_PORTS[@]}; do
      #/sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p tcp -m set ! --match-set $IPSET_CM src --dport $PORT -j DNAT --to $GUEST_IP:$PORT
      xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
    done
    for PORT in ${UI_PORTS[@]}; do
      xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p tcp -m set ! --match-set $IPSET_UI src --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
      #/sbin/iptables -t nat -I PREROUTING -p tcp ! -s 192.168.122.0/23 --dport $UI_PORT -j DNAT --to $GUEST_IP:PORT
    done
    # Additional DNAT for DL Web UI via hostmgmt (HTTPS only)
      xdr_iptables_rule add -t nat PREROUTING -i hostmgmt -p tcp --dport 443 -j DNAT --to $GUEST_IP:443 || exit 1
    # save last known good pid
    /usr/bin/last_known_good_pid "${1}" 9>&- > /dev/null 2>&1 &
  fi
fi

########################
# da-master NAT / forwarding
#  - Unified topology: DA also uses virbr0 + mgt for mgmt/data
########################
if [ "${1}" = "da-master" ]; then
  # Internal IP unified to 192.168.122.3
  GUEST_IP=192.168.122.3
  HOST_SSH_PORT=2223
  GUEST_SSH_PORT=22
  TCP_PORTS=(8888 8889)
  UDP_PORTS=(162)
  BRIDGE='virbr0'
  MGT_INTF='mgt'

  if [ "${2}" = "stopped" ] || [ "${2}" = "reconnect" ]; then
    xdr_iptables_rule delete FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT || exit 1
    xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT || exit 1
    for PORT in ${TCP_PORTS[@]}; do
      xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
    done
    for PORT in ${UDP_PORTS[@]}; do
      xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
    done
  fi

  if [ "${2}" = "start" ] || [ "${2}" = "reconnect" ]; then
    xdr_iptables_rule add FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT || exit 1
    xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT || exit 1
    for PORT in ${TCP_PORTS[@]}; do
      xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
    done
    for PORT in ${UDP_PORTS[@]}; do
      xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
    done
    # save last known good pid
    /usr/bin/last_known_good_pid "${1}" 9>&- > /dev/null 2>&1 &
  fi
fi

########################
# datasensor NAT / forwarding (optional)
#  - Use only if datasensor VM is needed
#  - Example when attaching datasensor to virbr0 as 192.168.122.4
#  - If not using datasensor VM, this whole block can be removed
########################
if [ "${1}" = "datasensor" ]; then
  # Update the following variables to fit your setup
  GUEST_IP=192.168.122.4
  HOST_SSH_PORT=2224
  GUEST_SSH_PORT=22
  TCP_PORTS=(514 2055 5000:6000)
  VXLAN_PORTS=(4789 8472)
  UDP_PORTS=(514 2055 5000:6000)
  BRIDGE='virbr0'
  MGT_INTF='mgt'

  if [ "${2}" = "stopped" ] || [ "${2}" = "reconnect" ]; then
    xdr_iptables_rule delete FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT || exit 1
    xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT || exit 1
    for PORT in ${TCP_PORTS[@]}; do
      if [[ $PORT =~ ":" ]]; then
        DNAT_PORT=$(echo $PORT | tr -s ":" "-")
        xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$DNAT_PORT || exit 1
      else
        xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
      fi
    done

    for PORT in ${UDP_PORTS[@]}; do
      if [[ $PORT =~ ":" ]]; then
        DNAT_PORT=$(echo $PORT | tr -s ":" "-")
        xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$DNAT_PORT || exit 1
      else
        xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
      fi
    done
    for PORT in ${VXLAN_PORTS[@]}; do
      xdr_iptables_rule delete -t nat PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
    done
  fi

  if [ "${2}" = "start" ] || [ "${2}" = "reconnect" ]; then
    xdr_iptables_rule add FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT || exit 1
    xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT || exit 1
    for PORT in ${TCP_PORTS[@]}; do
      if [[ $PORT =~ ":" ]]; then
        DNAT_PORT=$(echo $PORT | tr -s ":" "-")
        xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$DNAT_PORT || exit 1
      else
        xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
      fi
    done

    for PORT in ${UDP_PORTS[@]}; do
      if [[ $PORT =~ ":" ]]; then
        DNAT_PORT=$(echo $PORT | tr -s ":" "-")
        xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$DNAT_PORT || exit 1
      else
        xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
      fi
    done
    for PORT in ${VXLAN_PORTS[@]}; do
      xdr_iptables_rule add -t nat PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT || exit 1
    done
    # save last known good pid
    /usr/bin/last_known_good_pid "${1}" 9>&- > /dev/null 2>&1 &
  fi
fi
EOF
)

  # Render exact role conditions using the configured domain identities.
  local hook_dl_name="${DL_HOSTNAME:-dl-master}" hook_da_name="${DA_HOSTNAME:-da-master}"
  [[ "$hook_dl_name" =~ ^dl-[A-Za-z0-9][A-Za-z0-9.-]*$ && "$hook_da_name" =~ ^da-[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || {
    log "[ERROR] Invalid configured DP VM name for hook generation."
    return 1
  }
  qemu_hook_content=$(printf '%s\n' "$qemu_hook_content" | python3 -c '
import re, sys
text=sys.stdin.read()
for role,name in zip(("dl","da"),sys.argv[1:]):
    old=role+"-master"
    q=chr(34)
    prefix="if [ "+q+chr(36)+"{1}"+q+" = "+q
    suffix=q+" ]; then"
    expected=prefix+old+suffix
    if text.count(expected)!=1:
        raise SystemExit("Missing or ambiguous QEMU hook role condition")
    text=text.replace(expected, prefix+name+suffix)
    gate="case "+q+chr(36)+"{1:-}"+q+" in "
    end=") ;; *) exit 0 ;; esac"
    lines=text.splitlines(keepends=True)
    found=[i for i,line in enumerate(lines) if line.startswith(gate) and line.rstrip("\n").endswith(end)]
    if len(found)!=1:
        raise SystemExit("Missing or ambiguous QEMU hook allowlist")
    i=found[0]
    names=lines[i].rstrip("\n")[len(gate):-len(end)].split("|")
    if names.count(old)!=1 or (name!=old and name in names):
        raise SystemExit("Invalid QEMU hook allowlist")
    lines[i]=gate+"|".join(name if n==old else n for n in names)+end+"\n"
    text="".join(lines)
    text=re.sub(r"(?m)^(# )"+re.escape(old)+r"(?= NAT / forwarding\b)",lambda m:m[1]+name,text)
sys.stdout.write(text)
' "$hook_dl_name" "$hook_da_name") || return 1

  log "[STEP 08] Writing qemu hook script to ${HOOK_QEMU}"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would write the following to ${HOOK_QEMU}:\n${qemu_hook_content}"
  else
    printf "%s\n" "${qemu_hook_content}" | run_cmd "sudo tee ${HOOK_QEMU} >/dev/null" || return 1
  fi

  run_cmd "sudo chmod +x ${HOOK_QEMU}" || return 1
  ########################################
  # 4) Install OOM recovery scripts (last_known_good_pid, check_vm_state)
  ########################################
  log "[STEP 08] Installing OOM recovery scripts (last_known_good_pid, check_vm_state)"

  local _DRY="${DRY_RUN:-0}"

  dp_install_oom_helpers || return 1
  dp_saved_firewall apply || return 1

  # 3) Add cron (run check_vm_state every 5 minutes)
  if [[ "${_DRY}" -eq 1 ]]; then
    log "[DRY-RUN] Would add the following two lines to root crontab:"
    log "  SHELL=/bin/bash"
    log "  */5 * * * * /bin/bash /usr/bin/check_vm_state > /dev/null 2>&1"
  else
    # Preserve existing crontab; ensure SHELL and check_vm_state lines
    local tmp_cron added_flag
    tmp_cron="$(mktemp)"
    added_flag="0"

    # Dump existing crontab (create empty if none)
    if ! sudo crontab -l 2>/dev/null > "${tmp_cron}"; then
      : > "${tmp_cron}"
    fi

    # Add SHELL=/bin/bash if missing
    if ! grep -q '^SHELL=' "${tmp_cron}"; then
      echo "SHELL=/bin/bash" >> "${tmp_cron}"
      added_flag="1"
    fi

    # Add check_vm_state line if missing
    if ! grep -q 'check_vm_state' "${tmp_cron}"; then
      echo "*/5 * * * * /bin/bash /usr/bin/check_vm_state > /dev/null 2>&1" >> "${tmp_cron}"
      added_flag="1"
    fi

    # Apply updated crontab
    run_cmd "sudo crontab ${tmp_cron}" || return 1
    rm -f "${tmp_cron}"

    if [[ "${added_flag}" = "1" ]]; then
      log "[STEP 08] Added/updated SHELL=/bin/bash and check_vm_state entries in root crontab."
    else
      log "[STEP 08] root crontab already has SHELL=/bin/bash and check_vm_state entries."
    fi
  fi



  #######################################
  # 5) Final summary
  #######################################
  : > "${tmp_info}"
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 08: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
    fi
    echo "📊 LIBVIRT HOOKS STATUS:"
    echo
    echo "1️⃣  Network Hook Script:"
    if [[ -f /etc/libvirt/hooks/network ]]; then
      echo "  ✅ File exists: /etc/libvirt/hooks/network"
      echo "  📋 First 30 lines:"
      sed -n '1,30p' /etc/libvirt/hooks/network | sed 's/^/    /'
    else
      echo "  ⚠️  File not found: /etc/libvirt/hooks/network"
    fi
    echo
    echo "2️⃣  QEMU Hook Script:"
    if [[ -f /etc/libvirt/hooks/qemu ]]; then
      echo "  ✅ File exists: /etc/libvirt/hooks/qemu"
      echo "  📋 First 40 lines:"
      sed -n '1,40p' /etc/libvirt/hooks/qemu | sed 's/^/    /'
    else
      echo "  ⚠️  File not found: /etc/libvirt/hooks/qemu"
    fi
    echo
    echo "3️⃣  OOM Recovery Scripts:"
    if [[ -f /usr/bin/last_known_good_pid ]]; then
      echo "  ✅ last_known_good_pid script installed"
    else
      echo "  ⚠️  last_known_good_pid script not found"
    fi
    if [[ -f /usr/bin/check_vm_state ]]; then
      echo "  ✅ check_vm_state script installed"
    else
      echo "  ⚠️  check_vm_state script not found"
    fi
    echo
    echo "4️⃣  Cron Job Status:"
    if sudo crontab -l 2>/dev/null | grep -q "check_vm_state"; then
      echo "  ✅ check_vm_state cron job is configured"
    else
      echo "  ⚠️  check_vm_state cron job not found"
    fi
    echo
    echo "💡 IMPORTANT NOTES:"
    echo "  • Hooks will be triggered automatically when VMs start/stop"
    echo "  • Network hook manages routing for virbr0 network"
    echo "  • QEMU hook manages iptables NAT rules for VM access"
    echo "  • OOM recovery requires a fresh matching QEMU identity and kernel OOM event; uncertain or intentional stops are not restarted."
    echo
    echo "📝 NEXT STEPS:"
    echo "  • Proceed to STEP 09 (DP Download)"
  } >> "${tmp_info}"

  show_textbox "STEP 08 - Summary" "${tmp_info}"

  # save_state handled in run_step()
}


#######################################
# DP_VERSION >= 6.2.1: versioned Step 09~12 implementations (6.5+ uses official Ubuntu 24.04 UEFI deploy script)
#######################################

kt621_patch_legacy_deploy_script() {
  local script_path="$1"
  # Fail closed when the vendor script does not have the expected 6.2.0 structure.
  # Never rewrite an unrecognized vendor deploy script.
  python3 - "${script_path}" <<'KT621_DEPLOY_PY'
import os, pathlib, re, sys, tempfile
path = pathlib.Path(sys.argv[1])
data = path.read_text()
marker = '# KT621_UEFI_SEED_PRESERVED_V1'
if marker in data:
    print('[KT621] Deploy-script compatibility patch already present.')
    sys.exit(0)
if '--disk ${CI_ISO},device=cdrom' not in data or 'genisoimage -output ${CI_ISO}' not in data:
    raise SystemExit('[KT621] Unknown legacy deploy script: cloud-init generation signature missing; refusing to patch.')
replacements = [
    (r'^virsh change-media \$\{NODE_DOMAIN\} hda --eject --config[^\n]*$',
     marker + '\n# Keep the original cloud-init cidata ISO attached in persistent domain XML.'),
    (r'^rm \$\{USER_DATA\} \$\{META_DATA\} \$\{VENDOR_DATA\} \$\{CI_ISO\}\s*$',
     'rm ${USER_DATA} ${META_DATA} ${VENDOR_DATA}\n# KT621: keep ${CI_ISO} on disk for first UEFI boot.'),
    (r'^check_installation_status \$\{IP\}\s*$',
     'echo "[KT621] Guest service-readiness check deferred until after STEP 12 UEFI conversion."'),
]
for pattern, replacement in replacements:
    data, count = re.subn(pattern, lambda _m: replacement, data, flags=re.MULTILINE)
    if count != 1:
        raise SystemExit('[KT621] Unexpected legacy deploy script signature (' + pattern[:45] + '). No file changed.')
fd, tmp = tempfile.mkstemp(prefix='.kt621-deploy-', dir=str(path.parent))
try:
    os.fchmod(fd, path.stat().st_mode & 0o777)
    with os.fdopen(fd, 'w') as f:
        f.write(data)
    os.replace(tmp, path)
except BaseException:
    if os.path.exists(tmp): os.unlink(tmp)
    raise
print('[KT621] Kept the provisioning ISO and deferred 8003 service readiness check until UEFI conversion.')
KT621_DEPLOY_PY
}

# Validate and transform libvirt XML using Python's built-in XML parser.
# inspect: prints UEFI or BIOS only if the entire domain is safe to convert.
# generate: builds a Q35+OVMF XML while preserving UUID, CPU/RAM, raw disk,
#           original cloud-init ISO, management NIC bridge/MAC, and selected
#           non-PCI guest devices. NEVER modifies the guest's disk contents.
kt621_xml_tool() {
  local action="$1" source_xml="$2" target_xml="${3:-}" vm="${4:-}" firmware="${5:-}" nvram="${6:-}"
  python3 - "${action}" "${source_xml}" "${target_xml}" "${vm}" "${firmware}" "${nvram}" <<'KT621_XML_PY'
import copy
import os
import sys
import xml.etree.ElementTree as ET

action, source, output, vm, firmware, nvram = sys.argv[1:]
try:
    root = ET.parse(source).getroot()
    if root.tag != 'domain' or root.findtext('name') != vm:
        raise ValueError('domain name or XML root mismatch')
    devices = root.find('devices')
    system = root.find('os')
    if devices is None or system is None:
        raise ValueError('incomplete domain XML')
    loader = system.find('loader')
    nvram_node = system.find('nvram')
    if (loader is None) != (nvram_node is None):
        raise ValueError('partial UEFI configuration (loader/nvram mismatch); manual review required')
    if loader is not None:
        if loader.get('type') != 'pflash' or not loader.text or not nvram_node.text:
            raise ValueError('unexpected existing firmware configuration; refusing to overwrite')
        print('UEFI')
        sys.exit(0)
    if action == 'verify':
        raise ValueError('expected UEFI but domain is still BIOS')

    os_type = system.find('type')
    if os_type is None or os_type.get('arch') != 'x86_64':
        raise ValueError('unexpected guest architecture')

    disk_nodes = [d for d in devices.findall('disk') if d.get('device') == 'disk']
    if len(disk_nodes) != 1:
        raise ValueError('BIOS domain must have exactly one root disk; refusing to drop attached data disks')
    primary_disk = disk_nodes[0]
    disk_target = primary_disk.find('target')
    disk_driver = primary_disk.find('driver')
    disk_source = primary_disk.find('source')
    if (disk_target is None or disk_target.get('dev') != 'vda' or disk_target.get('bus') != 'virtio'
        or disk_driver is None or disk_driver.get('type') != 'raw' or disk_source is None
        or not disk_source.get('file') or not os.path.isfile(disk_source.get('file'))):
        raise ValueError('expected intact raw/vda/virtio root disk created by KT legacy deploy script')

    cdroms = [d for d in devices.findall('disk') if d.get('device') == 'cdrom']
    provision = [d for d in cdroms if d.find('source') is not None and
                 (d.find('source').get('file') or '').endswith('-cidata.iso')]
    if len(provision) != 1:
        raise ValueError('original -cidata.iso missing from domain XML; refusing to lose node_role/OTP/IP provisioning data')
    seed_path = provision[0].find('source').get('file')
    if not os.path.isfile(seed_path):
        raise ValueError('original provisioning ISO not found on disk: ' + seed_path)
    if len(cdroms) != 1:
        raise ValueError('extra CD-ROMs present; refusing to discard unknown media')

    interfaces = devices.findall('interface')
    if len(interfaces) != 1 or interfaces[0].get('type') != 'bridge' or interfaces[0].find('source') is None:
        raise ValueError('expected exactly one legacy management bridge interface')
    if not interfaces[0].find('source').get('bridge'):
        raise ValueError('management bridge missing')
    if devices.find('hostdev') is not None:
        raise ValueError('hostdev is already configured; refusing to discard PCI passthrough')
    # virt-install's standard SPICE graphical defaults can include a sound card,
    # an audio backend, and USB redirection.  These are *known* optional devices;
    # preserve all three rather than dropping them or rejecting a valid domain.
    # Any other, unrecognized device still fails closed below.
    allowed = {'emulator', 'disk', 'interface', 'controller', 'serial', 'console',
               'channel', 'input', 'graphics', 'video', 'memballoon', 'rng',
               'sound', 'audio', 'redirdev'}
    extra = {x.tag for x in devices if x.tag not in allowed}
    if extra:
        raise ValueError('unknown VM device(s) requiring manual preservation: ' + ', '.join(sorted(extra)))
    if action == 'inspect':
        print('BIOS')
        sys.exit(0)
    if action != 'generate':
        raise ValueError('unrecognized XML operation')

    # Preserve the original domain UUID, memory/vCPU, CPU feature flags,
    # clock and power policy. Change only the firmware/board and safely rebuild
    # the device topology for Q35 (do NOT retain i440fx PCI addresses).
    os_type.set('machine', 'pc-q35-8.2')
    loader = ET.Element('loader', {'readonly': 'yes', 'type': 'pflash'})
    loader.text = firmware
    new_nvram = ET.Element('nvram')
    new_nvram.text = nvram
    system.insert(1, loader)
    system.insert(2, new_nvram)
    if system.find('boot') is None:
        ET.SubElement(system, 'boot', {'dev': 'hd'})

    fresh = ET.Element('devices')
    emulator = devices.find('emulator')
    if emulator is not None:
        fresh.append(copy.deepcopy(emulator))
    ET.SubElement(fresh, 'controller', {'type': 'pci', 'index': '0', 'model': 'pcie-root'})
    ET.SubElement(fresh, 'controller', {'type': 'sata', 'index': '0'})
    # On an i440fx VM, USB redirection and USB tablet/keyboard are frequently
    # backed by PIIX3/ICH9 USB controllers. Those controllers are tied to the
    # old PCI topology and intentionally are NOT carried to Q35. Rebuild an
    # equivalent USB controller before preserving their guest-facing devices.
    needs_usb = (bool(devices.findall('redirdev')) or
                 any(x.get('bus') == 'usb' for x in devices.findall('input')))
    if needs_usb:
        ET.SubElement(fresh, 'controller',
                      {'type': 'usb', 'index': '0', 'model': 'qemu-xhci', 'ports': '15'})
    for original in (primary_disk, provision[0]):
        cloned = copy.deepcopy(original)
        for a in list(cloned):
            if a.tag in ('address', 'alias', 'boot'):
                cloned.remove(a)
        if original.get('device') == 'cdrom':
            target = cloned.find('target')
            if target is None:
                target = ET.SubElement(cloned, 'target')
            target.set('dev', 'sda')
            target.set('bus', 'sata')
            if cloned.find('readonly') is None:
                ET.SubElement(cloned, 'readonly')
        fresh.append(cloned)
    nic = copy.deepcopy(interfaces[0])
    for a in list(nic):
        if a.tag in ('address', 'alias'):
            nic.remove(a)
    fresh.append(nic)

    # Match the tested official Ubuntu 24.04 deployment's ttyS0 console.
    serial = ET.SubElement(fresh, 'serial', {'type': 'pty'})
    serial_target = ET.SubElement(serial, 'target', {'type': 'isa-serial', 'port': '0'})
    ET.SubElement(serial_target, 'model', {'name': 'isa-serial'})
    console = ET.SubElement(fresh, 'console', {'type': 'pty'})
    ET.SubElement(console, 'target', {'type': 'serial', 'port': '0'})

    # Preserve other guest channels, video, SPICE redirection and audio.
    # Strip generated i440fx PCI/USB placement so libvirt assigns valid Q35
    # root ports / fresh xHCI USB ports automatically, keeping device settings.
    for tag in ('channel', 'input', 'graphics', 'video', 'memballoon', 'rng',
                'sound', 'audio', 'redirdev'):
        for x in devices.findall(tag):
            cloned = copy.deepcopy(x)
            for elem in list(cloned.iter()):
                for child in list(elem):
                    if child.tag in ('address', 'alias'):
                        elem.remove(child)
            # KT621 v3: the legacy virt-install BIOS VM may carry a QXL
            # video device.  Preserving QXL caused Linux DRM/TTM VRAM BO
            # allocation failures and console freezes after UEFI conversion.
            # Use a supported VirtIO GPU and keep video/graphics debugging
            # available; only the VIDEO model is changed, not other devices.
            if tag == 'video':
                model = cloned.find('model')
                if model is not None and model.get('type') == 'qxl':
                    heads = model.get('heads', '1')
                    primary = model.get('primary', 'yes')
                    model.attrib.clear()  # drop QXL-specific ram/vram/vgamem
                    model.attrib.update({'type': 'virtio', 'heads': heads,
                                         'primary': primary})
            fresh.append(cloned)
    if devices.find('graphics') is None:
        vnc = ET.SubElement(fresh, 'graphics',
                            {'type': 'vnc', 'port': '-1', 'autoport': 'yes', 'listen': '127.0.0.1'})
        ET.SubElement(vnc, 'listen', {'type': 'address', 'address': '127.0.0.1'})
    if devices.find('video') is None:
        video = ET.SubElement(fresh, 'video')
        ET.SubElement(video, 'model', {'type': 'virtio', 'heads': '1', 'primary': 'yes'})
    # Fail closed if any known guest-facing device went missing as the
    # topology changed.  Only firmware, PCI/USB controllers, and console
    # wiring are intentionally regenerated.
    for tag in ('disk', 'interface', 'channel', 'input', 'graphics',
                'memballoon', 'rng', 'sound', 'audio', 'redirdev'):
        if len(fresh.findall(tag)) != len(devices.findall(tag)):
            raise ValueError('conversion would drop a ' + tag + ' device')
    if devices.find('video') is not None and len(fresh.findall('video')) != len(devices.findall('video')):
        raise ValueError('conversion would drop a video device')
    root.remove(devices)
    root.append(fresh)
    ET.indent(root, space='  ')
    ET.ElementTree(root).write(output, encoding='unicode', xml_declaration=True)
    print('BIOS_TO_UEFI_READY')
except (ET.ParseError, OSError, ValueError) as exc:
    print('[KT621] XML safety validation failed: ' + str(exc), file=sys.stderr)
    sys.exit(1)
KT621_XML_PY
}

###############################################################################
# KT DP 6.2.1: non-disruptive video maintenance for already-UEFI domains.
# Unlike BIOS->UEFI conversion, this preserves the COMPLETE libvirt definition,
# replacing only the QXL video model in persistent XML. No VM stop/start here.
# The new device becomes live after a later, planned guest shutdown and start.
###############################################################################
kt621_video_xml_tool() {
  local action="$1" source="$2" destination="${3:-}" vm="${4:-}"
  python3 - "${action}" "${source}" "${destination}" "${vm}" <<'KT621_VIDEO_XML_PY'
import pathlib
import re
import sys
import xml.etree.ElementTree as ET

action, source, destination, vm = sys.argv[1:]
try:
    text = pathlib.Path(source).read_text()
    root = ET.fromstring(text)
    if root.tag != 'domain' or root.findtext('name') != vm:
        raise ValueError('VM name or XML root mismatch')
    os_section = root.find('os')
    if os_section is None or os_section.find('loader') is None or os_section.find('nvram') is None:
        raise ValueError('VM is not configured with OVMF UEFI (manual review required)')
    if os_section.find('loader').get('type') != 'pflash':
        raise ValueError('unsupported UEFI loader type')
    devices = root.find('devices')
    if devices is None:
        raise ValueError('VM device list missing')
    videos = devices.findall('video')
    if len(videos) != 1:
        raise ValueError('expected exactly one video device; refusing to change others')
    model = videos[0].find('model')
    if model is None or model.get('type') not in ('qxl', 'virtio'):
        raise ValueError('unsupported video model (only qxl or virtio is accepted)')
    current = model.get('type')
    if action == 'inspect':
        print(current.upper())
        sys.exit(0)
    if action == 'verify':
        if current != 'virtio':
            raise ValueError('persistent video model is still ' + current)
        print('VIRTIO')
        sys.exit(0)
    if action != 'generate' or current != 'qxl':
        raise ValueError('requested a video change on an unexpected model/action')
    heads = model.get('heads', '1')
    primary = model.get('primary', 'yes')
    if not heads.isdigit() or not 1 <= int(heads) <= 16 or primary not in ('yes', 'no'):
        raise ValueError('unexpected QXL video configuration')

    # Make a surgical XML edit to preserve the exact guest definition and all
    # devices (including hostdev, disks, NICs, CD-ROM, UEFI, CPU and metadata).
    blocks = list(re.finditer(r'<video\b[^>]*>.*?</video>', text, flags=re.DOTALL))
    if len(blocks) != 1:
        raise ValueError('could not identify exactly one <video> XML block')
    block = blocks[0].group(0)
    model_matches = list(re.finditer(r'<model\b[^>]*?/>', block, flags=re.DOTALL))
    if len(model_matches) != 1:
        raise ValueError('unexpected video model XML; manual review required')
    old_tag = model_matches[0].group(0)
    if not re.search(r"""\btype\s*=\s*([\"'])qxl\1""", old_tag):
        raise ValueError('the model element is not an unambiguous QXL element')
    new_tag = "<model type='virtio' heads='{}' primary='{}'/>".format(heads, primary)
    changed_block = block[:model_matches[0].start()] + new_tag + block[model_matches[0].end():]
    updated = text[:blocks[0].start()] + changed_block + text[blocks[0].end():]

    # XML and semantics must be identical except for the video model.
    expected = ET.fromstring(text)
    expected_model = expected.find('./devices/video/model')
    expected_model.attrib.clear()
    expected_model.attrib.update({'type': 'virtio', 'heads': heads, 'primary': primary})
    actual = ET.fromstring(updated)
    if ET.tostring(expected, encoding='unicode') != ET.tostring(actual, encoding='unicode'):
        raise ValueError('unexpected changes to VM XML; refusing to write')
    if not destination:
        raise ValueError('output XML path missing')
    pathlib.Path(destination).write_text(updated)
    print('QXL_TO_VIRTIO_READY')
except (OSError, ET.ParseError, ValueError) as exc:
    print('[KT621] Video XML validation failed: {}'.format(exc), file=sys.stderr)
    sys.exit(1)
KT621_VIDEO_XML_PY
}

kt621_both_uefi() (
  # Read-only probe: never change a VM while deciding which STEP 12 path to use.
  local vm xml mode
  for vm in "$@"; do
    [[ "${vm}" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
    xml="$(mktemp)" || return 1
    if ! virsh dumpxml "${vm}" --inactive > "${xml}" 2>/dev/null; then
      rm -f "${xml}"
      return 1
    fi
    mode="$(kt621_xml_tool inspect "${xml}" '' "${vm}" 2>/dev/null)"
    rm -f "${xml}"
    [[ "${mode}" == 'UEFI' ]] || return 1
  done
  return 0
)

kt621_video_repair_one() (
  local vm="$1" backup_dir="$2"
  umask 077
  [[ "${vm}" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
  if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
    log "[ERROR] KT621 ${vm}: cannot inspect undefined VM"
    return 1
  fi
  local original new_xml check_xml mode result
  original="$(mktemp "${backup_dir}/${vm}.video-original.XXXXXXXX.xml")" || return 1
  if ! virsh dumpxml "${vm}" --inactive > "${original}"; then
    log "[ERROR] KT621 ${vm}: persistent XML backup failed"
    return 1
  fi
  if ! mode="$(kt621_video_xml_tool inspect "${original}" '' "${vm}")"; then
    log "[ERROR] KT621 ${vm}: persistent XML is not safe for video repair"
    return 1
  fi
  if [[ "${mode}" == 'VIRTIO' ]]; then
    rm -f "${original}"
    log "[KT621] ${vm}: persistent video already VirtIO; nothing to change"
    return 0
  fi
  new_xml="${original%.xml}.virtio.xml"
  if ! result="$(kt621_video_xml_tool generate "${original}" "${new_xml}" "${vm}")" || \
     [[ "${result}" != 'QXL_TO_VIRTIO_READY' || ! -s "${new_xml}" ]]; then
    log "[ERROR] KT621 ${vm}: video XML preparation failed; existing definition kept"
    return 1
  fi

  # Redefining a running persistent domain updates NEXT-BOOT configuration;
  # do not request shutdown/reboot or modify its live device list.
  if ! virsh define "${new_xml}"; then
    log "[ERROR] KT621 ${vm}: virsh define failed; trying to restore saved XML"
    virsh define "${original}" || log "[ERROR] KT621 ${vm}: XML rollback failed; backup ${original}"
    return 1
  fi
  check_xml="${original%.xml}.verify.xml"
  if ! virsh dumpxml "${vm}" --inactive > "${check_xml}" || \
     [[ "$(kt621_video_xml_tool verify "${check_xml}" '' "${vm}" 2>/dev/null)" != 'VIRTIO' ]]; then
    log "[ERROR] KT621 ${vm}: persistent VirtIO video verification failed; restoring XML backup"
    virsh define "${original}" || log "[ERROR] KT621 ${vm}: XML rollback failed; backup ${original}"
    return 1
  fi
  log "[KT621] ${vm}: persistent QXL -> VirtIO video updated; original XML: ${original}"
  if [[ "$(virsh domstate "${vm}" 2>/dev/null | head -n1)" == 'running' ]]; then
    log "[KT621] ${vm}: LIVE QXL remains until a later planned guest shutdown/start; no VM restart was requested"
  fi
  return 0
)

kt621_video_stage() {
  local vm dir tmp status
  dir="${STATE_DIR}/kt621-uefi-backups"
  if ! mkdir -p "${dir}" || ! chmod 700 "${dir}"; then
    log '[ERROR] KT621 video repair: cannot create secured XML backup directory'
    return 1
  fi
  # Preflight BOTH VMs before editing either persistent domain.
  for vm in "$@"; do
    tmp="$(mktemp)" || return 1
    if ! virsh dumpxml "${vm}" --inactive > "${tmp}" || \
       ! status="$(kt621_video_xml_tool inspect "${tmp}" '' "${vm}")"; then
      rm -f "${tmp}"
      log "[ERROR] KT621 ${vm}: video preflight failed; no video XML changes attempted"
      return 1
    fi
    rm -f "${tmp}"
    log "[KT621] ${vm}: persistent video preflight=${status}"
  done
  for vm in "$@"; do
    kt621_video_repair_one "${vm}" "${dir}" || return 1
  done
  return 0
}

kt621_ovmf_paths() {
  KT621_OVMF_CODE='/usr/share/OVMF/OVMF_CODE_4M.fd'
  KT621_OVMF_VARS='/usr/share/OVMF/OVMF_VARS_4M.fd'
  if [[ ! -f "${KT621_OVMF_CODE}" || ! -f "${KT621_OVMF_VARS}" ]]; then
    log '[ERROR] KT DP 6.2.1 requires OVMF_CODE_4M.fd and OVMF_VARS_4M.fd. Install the Ubuntu ovmf package first.'
    return 1
  fi
}

kt621_uefi_preflight_one() {
  local vm="$1" output="$2" backup_dir="$3"
  if [[ ! "${vm}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    log "[ERROR] KT621 invalid VM name: ${vm}"
    return 1
  fi
  if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
    log "[ERROR] KT621 expected VM not defined: ${vm}"
    return 1
  fi
  local xml_file="${backup_dir}/${vm}.preflight.xml"
  if ! virsh dumpxml "${vm}" --inactive > "${xml_file}"; then
    log "[ERROR] KT621 could not read ${vm} inactive XML"
    return 1
  fi
  local status
  if ! status="$(kt621_xml_tool inspect "${xml_file}" '' "${vm}")"; then
    log "[ERROR] KT621 ${vm}: incompatible VM definition; keeping VM untouched."
    return 1
  fi
  printf -v "${output}" '%s' "${status}"
  log "[KT621] ${vm} firmware=${status}; preflight OK"
}

kt621_uefi_convert_one() {
  local vm="$1" preflight_xml="$2" backup_dir="$3"
  local current_state
  current_state="$(virsh domstate "${vm}" 2>/dev/null | tr -d '\r' | head -n1)"
  if [[ "${current_state}" != 'shut off' ]]; then
    if ! whiptail_yesno "KT DP 6.2.1 - Confirm VM power-off" \
      "${vm} is currently ${current_state}.\n\nFor the 6.2.1 BIOS->UEFI change, the VM MUST be completely powered off.\n\nForce power off this VM with virsh destroy? This interrupts any in-guest activity.\n\n[Yes] Force power off / [No] Abort without changing the VM." 17 86; then
      log "[KT621] ${vm}: user declined forced power-off; no firmware change made"
      return 2
    fi
    if ! virsh destroy "${vm}"; then
      log "[ERROR] KT621 ${vm}: virsh destroy failed; aborting"
      return 1
    fi
    current_state="$(virsh domstate "${vm}" 2>/dev/null | tr -d '\r' | head -n1)"
    if [[ "${current_state}" != 'shut off' ]]; then
      log "[ERROR] KT621 ${vm}: not shut off after destroy: ${current_state}"
      return 1
    fi
  fi

  # Backup exact inactive XML in a persistent root-only location. Never delete
  # or convert the existing raw disk and never undefine the VM/NVRAM.
  local original="${backup_dir}/${vm}.original.$(date +%Y%m%d-%H%M%S).xml"
  if ! cp "${preflight_xml}" "${original}"; then
    log "[ERROR] KT621 ${vm}: unable to back up domain XML"
    return 1
  fi
  local new_xml="${backup_dir}/${vm}.uefi.$(date +%Y%m%d-%H%M%S).xml"
  local nvram="${KT621_NVRAM_DIR:-/var/lib/libvirt/qemu/nvram}/${vm}_VARS.fd"
  local xml_state
  if ! xml_state="$(kt621_xml_tool generate "${original}" "${new_xml}" "${vm}" "${KT621_OVMF_CODE}" "${nvram}")" \
      || [[ "${xml_state}" != 'BIOS_TO_UEFI_READY' ]] || [[ ! -s "${new_xml}" ]]; then
    log "[ERROR] KT621 ${vm}: unable to generate safe UEFI XML"
    return 1
  fi
  if [[ ! -f "${nvram}" ]]; then
    if ! mkdir -p "$(dirname "${nvram}")" || ! cp "${KT621_OVMF_VARS}" "${nvram}"; then
      log "[ERROR] KT621 ${vm}: failed to create UEFI NVRAM"
      return 1
    fi
    chown libvirt-qemu:kvm "${nvram}" 2>/dev/null || chown libvirt:libvirt "${nvram}" 2>/dev/null || true
    chmod 600 "${nvram}" || return 1
  fi
  if ! virsh define "${new_xml}"; then
    log "[ERROR] KT621 ${vm}: virsh define rejected UEFI XML. Previous VM definition is retained."
    log "[KT621] Original domain XML backup: ${original}"
    return 1
  fi
  local check_xml="${backup_dir}/${vm}.defined-check.xml"
  if ! virsh dumpxml "${vm}" --inactive > "${check_xml}" || \
     [[ "$(kt621_xml_tool verify "${check_xml}" '' "${vm}" 2>/dev/null)" != 'UEFI' ]]; then
    log "[ERROR] KT621 ${vm}: firmware verification failed after virsh define; attempting XML rollback"
    virsh define "${original}" || log "[ERROR] KT621 ${vm}: rollback failed; original XML saved at ${original}"
    return 1
  fi
  log "[KT621] ${vm}: UEFI Q35/OVMF and serial ttyS0 defined. Original XML: ${original}"
  log '[KT621] Root disk and original cloud-init cidata ISO were preserved unchanged.'
  return 0
}

kt621_uefi_stage() {
  local dl="$1" da="$2" dry="$3"
  if [[ "${dry}" -eq 1 ]]; then
    log "[DRY-RUN] KT621 UEFI: would inspect ${dl} and ${da}, preserve their original cloud-init ISO, back up XML, then convert BIOS domains to Q35/OVMF (no changes made)."
    return 0
  fi
  if [[ "${dl}" == "${da}" ]]; then
    log '[ERROR] KT621 DL and DA names are identical; refusing to operate'
    return 1
  fi
  local scratch
  scratch="$(mktemp -d "${STATE_DIR}/kt621-preflight.XXXXXXXX")" || return 1
  chmod 700 "${scratch}" || return 1
  local dl_mode='' da_mode=''
  # Full preflight of BOTH domains precedes any power-off or XML change.
  if ! kt621_uefi_preflight_one "${dl}" dl_mode "${scratch}" || \
     ! kt621_uefi_preflight_one "${da}" da_mode "${scratch}"; then
    rm -rf "${scratch}"
    return 1
  fi
  if [[ "${dl_mode}" == 'BIOS' || "${da_mode}" == 'BIOS' ]]; then
    if ! kt621_ovmf_paths; then
      rm -rf "${scratch}"
      return 1
    fi
  fi
  if [[ "${dry}" -eq 1 ]]; then
    log "[DRY-RUN] KT621 firmware action for ${dl}=${dl_mode} / ${da}=${da_mode}; no VM changes"
    rm -rf "${scratch}"
    return 0
  fi
  local backup_dir="${STATE_DIR}/kt621-uefi-backups"
  if ! mkdir -p "${backup_dir}" || ! chmod 700 "${backup_dir}"; then
    rm -rf "${scratch}"
    return 1
  fi
  local vm mode rc=0
  for vm in "${dl}" "${da}"; do
    if [[ "${vm}" == "${dl}" ]]; then mode="${dl_mode}"; else mode="${da_mode}"; fi
    if [[ "${mode}" == 'UEFI' ]]; then
      log "[KT621] ${vm}: existing OVMF UEFI detected; preserving firmware and checking video separately"
      continue
    fi
    if ! kt621_uefi_convert_one "${vm}" "${scratch}/${vm}.preflight.xml" "${backup_dir}"; then
      rc=1
      break
    fi
  done
  rm -rf "${scratch}"
  return "${rc}"
}

kt621_verify_running() {
  local vm state tmp state_xml
  for vm in "$@"; do
    if ! state="$(virsh domstate "${vm}" 2>/dev/null)" || [[ "${state}" != 'running' ]]; then
      log "[ERROR] KT621 ${vm}: VM not running after STEP 12 (state=${state:-unknown})"
      return 1
    fi
    state_xml="$(mktemp)" || return 1
    if ! virsh dumpxml "${vm}" --inactive > "${state_xml}" || \
       [[ "$(kt621_xml_tool verify "${state_xml}" '' "${vm}" 2>/dev/null)" != 'UEFI' ]]; then
      rm -f "${state_xml}"
      log "[ERROR] KT621 ${vm}: VM running but UEFI configuration verification failed"
      return 1
    fi
    if [[ "$(kt621_video_xml_tool verify "${state_xml}" '' "${vm}" 2>/dev/null)" != 'VIRTIO' ]]; then
      rm -f "${state_xml}"
      log "[ERROR] KT621 ${vm}: persistent VirtIO video is not configured"
      return 1
    fi
    rm -f "${state_xml}"
    log "[KT621] ${vm}: running with OVMF UEFI and persistent VirtIO video definition"
  done
}

step_09_dp_download_v621() {
  log "[STEP 09] Download DP deploy script and image (versioned logic for DP_VERSION >= 6.2.1)"
  load_config
  local tmp_info="/tmp/xdr_step09_info.txt"

  #######################################
  # 0) Check configuration values
  #######################################
  local ver="${DP_VERSION:-}"
  local acps_user="${ACPS_USERNAME:-}"
  local acps_pass="${ACPS_PASSWORD:-}"
  local acps_url="${ACPS_BASE_URL:-https://acps.stellarcyber.ai}"

  # Check required values
  local missing=""
  [[ -z "${ver}"       ]] && missing+="\n - DP_VERSION"
  [[ -z "${acps_user}" ]] && missing+="\n - ACPS_USERNAME"
  [[ -z "${acps_pass}" ]] && missing+="\n - ACPS_PASSWORD"

  if [[ -n "${missing}" ]]; then
    local msg="The following items are missing in config:${missing}\n\nSet them in Settings, then rerun."
    log "[STEP 09] Missing config values: ${missing}"
    whiptail_msgbox "STEP 09 - Missing config" "${msg}" 15 70
    log "[STEP 09] Missing required download configuration."
    return 1
  fi

  # Normalize URL (trim trailing slash)
  acps_url="${acps_url%/}"

  #######################################
  # 1) Prepare download directory
  #######################################
  local dl_img_dir="/stellar/dl/images"
  log "[STEP 09] Download directory: ${dl_img_dir}"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] sudo mkdir -p ${dl_img_dir}"
  else
    sudo mkdir -p "${dl_img_dir}"
  fi

  #######################################
  # 2) Define download targets/URLs
  #######################################
  # Version-specific deploy artifacts
  #   6.2.1 ~ 6.4.x : existing compatibility path (legacy deploy script + STEP 12 UEFI workaround for 6.3/6.4)
  #   6.5.0+        : official Ubuntu 24.04 UEFI deploy script and original image filename (no rename)
  local script_ver="6.2.0"
  local dp_script="virt_deploy_uvp_centos.sh"
  local remote_qcow2="aella-dataprocessor-ubuntu2404-py2-${ver}.qcow2"
  local remote_xml="aella-dataprocessor-ubuntu2404-py2-${ver}.xml"
  local local_qcow2="aella-dataprocessor-${ver}.qcow2"
  local is_ubuntu2404_official=0

  if version_ge "${ver}" "6.5.0"; then
    is_ubuntu2404_official=1
    script_ver="${ver}"
    dp_script="virt_deploy_uvp_ubuntu2404.sh"
    remote_qcow2="aella-dataprocessor-ubuntu2404-${ver}.qcow2"
    remote_xml=""
    local_qcow2="${remote_qcow2}"
  fi
  local remote_sha1="${remote_qcow2}.sha1"

  # URL assembly
  local url_script="${acps_url}/release/${script_ver}/dataprocessor/${dp_script}"
  local url_qcow2="${acps_url}/release/${ver}/dataprocessor/${remote_qcow2}"
  local url_xml=""
  [[ -n "${remote_xml}" ]] && url_xml="${acps_url}/release/${ver}/dataprocessor/${remote_xml}"
  local url_sha1="${acps_url}/release/${ver}/dataprocessor/${remote_sha1}"

  log "[STEP 09] Configuration summary:"
  log "  - DP_VERSION     = ${ver}"
  log "  - ACPS_BASE_URL  = ${acps_url}"
  log "  - Remote filename: ${remote_qcow2}"
  log "  - Local filename  : ${local_qcow2}"

  #######################################
  # 2-A) Remove non-target DP images before reinstall
  #######################################
  # Keep only the image name(s) valid for the requested DP_VERSION.
  # This removes older/newer (and obsolete alternate-name) DP images so
  # enough free space is available before the target image is downloaded.
  local cleanup_dir cleanup_file cleanup_name
  local keep_sha1_remote="${remote_qcow2}.sha1"
  local keep_sha1_local="${local_qcow2}.sha1"

  for cleanup_dir in "${dl_img_dir}" "/stellar/da/images"; do
    if [[ ! -d "${cleanup_dir}" ]]; then
      continue
    fi

    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] [STEP 09] Would remove non-target DP images from ${cleanup_dir} (keep: ${remote_qcow2}, ${local_qcow2})"
      continue
    fi

    log "[STEP 09] Cleaning non-target DP images from ${cleanup_dir}..."

    while IFS= read -r -d '' cleanup_file; do
      cleanup_name=$(basename "${cleanup_file}")
      if [[ "${cleanup_name}" == "${remote_qcow2}" || "${cleanup_name}" == "${local_qcow2}" ]]; then
        log "[STEP 09] Keeping target-version qcow2: ${cleanup_file}"
        continue
      fi

      log "[STEP 09] Removing non-target qcow2: ${cleanup_file}"
      sudo rm -f "${cleanup_file}" "${cleanup_file}.sha1" || log "[WARN] Failed to remove ${cleanup_file}"
    done < <(find "${cleanup_dir}" -maxdepth 1 -type f -name 'aella-dataprocessor-*.qcow2' -print0 2>/dev/null || true)

    # Remove orphan SHA1 files that do not belong to the requested target image.
    while IFS= read -r -d '' cleanup_file; do
      cleanup_name=$(basename "${cleanup_file}")
      if [[ "${cleanup_name}" == "${keep_sha1_remote}" || "${cleanup_name}" == "${keep_sha1_local}" ]]; then
        continue
      fi

      log "[STEP 09] Removing non-target/orphan SHA1: ${cleanup_file}"
      sudo rm -f "${cleanup_file}" || log "[WARN] Failed to remove ${cleanup_file}"
    done < <(find "${cleanup_dir}" -maxdepth 1 -type f -name 'aella-dataprocessor-*.qcow2.sha1' -print0 2>/dev/null || true)
  done

  #######################################
  # 3-A) Check for local qcow2 >= 1GB reuse
  #######################################
  local use_local_qcow=0
  local found_local_file=""
  local found_size=""
  local search_dir="."

  # Find newest *.qcow2 >= 1GB (1000M)
  found_local_file="$(
    find "${search_dir}" -maxdepth 1 -type f -name '*.qcow2' -size +1000M -printf '%T@ %p\n' 2>/dev/null \
      | sort -nr \
      | head -n1 \
      | awk '{print $2}'
  )"

  if [[ -n "${found_local_file}" ]]; then
    found_size="$(ls -lh "${found_local_file}" 2>/dev/null | awk '{print $5}')"

    local msg
    msg="Found a qcow2 (>=1GB) in current directory.\n\n"
    msg+="  File: ${found_local_file}\n"
    msg+="  Size: ${found_size}\n\n"
    msg+="Use this file to skip download?\n"
    msg+="(If selected, file will be saved as '${local_qcow2}')"

    # Temporarily disable set -e to handle cancel gracefully
    set +e
    whiptail_yesno "STEP 09 - reuse local qcow2" "${msg}"
    local reuse_rc=$?
    set -e

    if [[ ${reuse_rc} -eq 0 ]]; then
      use_local_qcow=1
      log "[STEP 09] User chose to use local qcow2 file (${found_local_file})."

      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] sudo cp \"${found_local_file}\" \"${dl_img_dir}/${remote_qcow2}\""
      else
        # Copy as remote_qcow2 (long name) for SHA1 verification
        sudo cp "${found_local_file}" "${dl_img_dir}/${remote_qcow2}"
        log "[STEP 09] Copied local file to ${dl_img_dir}/${remote_qcow2} (for verification)"
      fi
    else
      log "[STEP 09] User chose to download from server instead."
    fi
  else
    log "[STEP 09] No qcow2 >=1GB in current directory → will download."
  fi

  #######################################
  # 3-B) Force Refresh (always re-download script/XML/SHA1)
  #######################################
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will remove existing script/XML/SHA1 files"
    [[ "${use_local_qcow}" -eq 0 ]] && log "[DRY-RUN] Will remove existing image files"
  else
    # Always remove the selected script/SHA1 to ensure latest versions.
    sudo rm -f "${dl_img_dir}/${dp_script}" \
               "${dl_img_dir}/${remote_sha1}" \
               "${dl_img_dir}/*.sha1" 2>/dev/null || true
    if [[ -n "${remote_xml}" ]]; then
      sudo rm -f "${dl_img_dir}/${remote_xml}" "${dl_img_dir}/*.xml" 2>/dev/null || true
    fi

    # Remove image only if not using local file
    if [[ "${use_local_qcow}" -eq 0 ]]; then
      if [[ -f "${dl_img_dir}/${local_qcow2}" || -f "${dl_img_dir}/${remote_qcow2}" ]]; then
        log "[STEP 09] Force Refresh: removing existing qcow2 images"
        sudo rm -f "${dl_img_dir}/${local_qcow2}" "${dl_img_dir}/${remote_qcow2}"
      fi
    else
      log "[STEP 09] Using local file, skipping image removal."
    fi
  fi

  #######################################
  # 3-C) Perform downloads
  #######################################
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] (password is not shown in logs)"
    log "[DRY-RUN] Script: ${url_script}"
    [[ -n "${url_xml}" ]] && log "[DRY-RUN] XML:    ${url_xml}"
    log "[DRY-RUN] SHA1:   ${url_sha1}"
    if [[ "${use_local_qcow}" -eq 0 ]]; then
      log "[DRY-RUN] Image:  ${url_qcow2}"
    fi
  else
    (
      cd "${dl_img_dir}" || exit 1

      # 1) Deploy script (always)
      log "[STEP 09] Starting ${dp_script} download..."
      if [[ "${is_ubuntu2404_official}" -eq 1 ]]; then
        dp_download_atomic "${url_script}" "${acps_user}:${acps_pass}" || {
          log "[ERROR] ${dp_script} download failed"
          exit 1
        }
      else
        dp_download_atomic "${url_script}" "${acps_user}:${acps_pass}" || {
          log "[ERROR] ${dp_script} download failed"
          exit 1
        }
      fi

      # 2) XML is used only by the 6.2.1 ~ 6.4 compatibility path.
      if [[ -n "${remote_xml}" ]]; then
        log "[STEP 09] Starting ${remote_xml} download..."
        dp_download_atomic "${url_xml}" "${acps_user}:${acps_pass}" || {
          log "[WARN] XML download failed (continuing)"
        }
      fi

      # 3) SHA1 file
      log "[STEP 09] Starting ${remote_sha1} download..."
      if [[ "${is_ubuntu2404_official}" -eq 1 ]]; then
        dp_download_atomic "${url_sha1}" "${acps_user}:${acps_pass}" || {
          log "[ERROR] SHA1 download failed for ${remote_sha1}"
          exit 1
        }
      else
        dp_download_atomic "${url_sha1}" "${acps_user}:${acps_pass}" || {
          log "[WARN] SHA1 download failed (legacy verification may be skipped)."
        }
      fi

      # 4) qcow2 (only if not using local file)
      if [[ "${use_local_qcow}" -eq 0 ]]; then
        log "[STEP 09] Starting image download: ${remote_qcow2}"
        echo "=== Downloading ${remote_qcow2} (curl progress below) ==="
        if [[ "${is_ubuntu2404_official}" -eq 1 ]]; then
          dp_download_atomic "${url_qcow2}" "${acps_user}:${acps_pass}" || {
            log "[ERROR] ${remote_qcow2} download failed"
            exit 1
          }
        else
          dp_download_atomic "${url_qcow2}" "${acps_user}:${acps_pass}" || {
            log "[ERROR] ${remote_qcow2} download failed"
            exit 1
          }
        fi
        echo "=== ${remote_qcow2} download complete ==="
        log "[STEP 09] Image download complete"
      else
        log "[STEP 09] Using local image, skipping download."
      fi
    )

    local rc=$?
    if [[ "${rc}" -ne 0 ]]; then
      log "[STEP 09] Download error; aborting STEP 09 (rc=${rc})"
      return 1
    fi
  fi

  #######################################
  # 4) Execute permission, SHA1 verification, and rename
  #######################################
  local _DRY="${DRY_RUN:-0}"

  if [[ "${_DRY}" -eq 0 ]]; then
    # 4-1) Add execute permission to script
    if [[ -f "${dl_img_dir}/${dp_script}" ]]; then
      sudo chmod +x "${dl_img_dir}/${dp_script}"
      log "[STEP 09] Granted execute permission to ${dl_img_dir}/${dp_script}"
    else
      log "[STEP 09] WARN: ${dl_img_dir}/${dp_script} missing; skipping chmod."
    fi

    # 4-2) SHA1 verification
    local verified_sha1=""
    if [[ "${is_ubuntu2404_official}" -eq 1 ]]; then
      # 6.5+ must never continue past a failed or missing checksum.
      if [[ ! -f "${dl_img_dir}/${remote_sha1}" || ! -f "${dl_img_dir}/${remote_qcow2}" ]]; then
        log "[ERROR] DP 6.5+ requires both image and SHA1 file; verification cannot be skipped."
        return 1
      fi

      local expected_sha1 actual_sha1
      expected_sha1="$(awk 'NF {print $1; exit}' "${dl_img_dir}/${remote_sha1}" | tr 'A-F' 'a-f')"
      actual_sha1="$(sha1sum "${dl_img_dir}/${remote_qcow2}" | awk '{print $1}' | tr 'A-F' 'a-f')"

      if [[ ! "${expected_sha1}" =~ ^[0-9a-f]{40}$ ]] || [[ "${expected_sha1}" != "${actual_sha1}" ]]; then
        log "[ERROR] SHA1 verification failed for ${remote_qcow2}. Expected=${expected_sha1:-invalid}, Actual=${actual_sha1:-unknown}"
        return 1
      fi

      verified_sha1="${actual_sha1}"
      # The Ubuntu 24.04 deploy script runs sha1sum -c from the caller's CWD.
      # Store an absolute image path so the second verification is location-independent.
      printf '%s  %s\n' "${verified_sha1}" "${dl_img_dir}/${remote_qcow2}" | sudo tee "${dl_img_dir}/${remote_sha1}" >/dev/null
      log "[STEP 09] SHA1 verification succeeded (strict 6.5+ mode)."
    else
      # Legacy images retain their original optional-checksum flow.
      dp_verify_image "${dl_img_dir}/${remote_qcow2}" legacy-confirm || { log '[ERROR] Legacy image/checksum validation failed.'; return 1; }
      verified_sha1=$(sha1sum "${dl_img_dir}/${remote_qcow2}" | awk '{print $1}') || return 1
    fi

    # 4-3) Keep the official 6.5+ filename unchanged; preserve legacy rename behavior below 6.5.
    if [[ -f "${dl_img_dir}/${remote_qcow2}" ]]; then
      if [[ "${is_ubuntu2404_official}" -eq 0 ]]; then
        if [[ "${remote_qcow2}" != "${local_qcow2}" ]]; then
          log "[STEP 09] Renaming: ${remote_qcow2} -> ${local_qcow2}"
          sudo mv "${dl_img_dir}/${remote_qcow2}" "${dl_img_dir}/${local_qcow2}"
        fi

        # Local digest preserves copy consistency even when the legacy
        # operator accepted an unavailable or mismatched vendor checksum.
        printf '%s  %s\n# Legacy local consistency digest; see STEP 09 verification log.\n' "$verified_sha1" "${dl_img_dir}/${local_qcow2}" | sudo tee "${dl_img_dir}/${local_qcow2}.sha1" >/dev/null || return 1
        if [[ "$remote_sha1" != "${local_qcow2}.sha1" ]]; then sudo rm -f "${dl_img_dir}/${remote_sha1}" || return 1; fi
      else
        log "[STEP 09] DP 6.5+: preserving official image filename: ${remote_qcow2}"
      fi
    fi

    #######################################
    # 5) Patch the selected deploy script only where required by this installer
    #######################################
    local target_script="${dl_img_dir}/${dp_script}"
    local hardcoded_image_name="${local_qcow2}"

    if [[ -f "${target_script}" ]]; then
      if [[ "${is_ubuntu2404_official}" -eq 1 ]]; then
        log "[STEP 09] Preparing virt_deploy_uvp_ubuntu2404.sh for DP Installer integration"

        # STEP 08 is authoritative for /etc/libvirt/hooks/qemu. Disable only the
        # deploy-script calls that would add duplicate DL/DA NAT rules.
        sudo sed -i '/^[[:space:]]*gen_qemu_hook_file[[:space:]]*$/s|gen_qemu_hook_file|: # disabled by DP Installer; STEP 08 owns /etc/libvirt/hooks/qemu|' "${target_script}"

        # The installer policy is strict: a failed checksum must abort deployment.
        if grep -q 'Checksum failed. Continue anyway?' "${target_script}"; then
          sudo sed -i '/read -e -p "Checksum failed\. Continue anyway?/,/\[\[ ! \$choice =~ \^\[Yy\]\$ \]\] && exit 1/c\    echo "Checksum failed. Deployment aborted by DP Installer policy."\n    exit 1' "${target_script}"
        fi

        if grep -Eq '^[[:space:]]*gen_qemu_hook_file[[:space:]]*$' "${target_script}"; then
          log "[ERROR] Failed to disable Ubuntu 24.04 deploy-script qemu hook management."
          return 1
        fi
        if grep -q 'Checksum failed. Continue anyway?' "${target_script}"; then
          log "[ERROR] Failed to enforce strict checksum policy in ${dp_script}."
          return 1
        fi

        log "[STEP 09] Ubuntu 24.04 deploy script prepared (STEP 08 hook ownership + strict checksum)."
      else
        log "[STEP 09] Patching virt_deploy_uvp_centos.sh (Short Name + ACPS_BASE_URL)"

        # 1. IMAGE variable patch
        sed -i "s|^#\?IMAGE=\${DIR}/\${IMAGE_NAME}|IMAGE=\${DIR}/${hardcoded_image_name}|" "${target_script}"

        # 2. uvp_package_url patch (use ACPS_BASE_URL, not FS_SERVER or apsdev)
        sed -i "s|^#\?uvp_package_url=.*|uvp_package_url=${acps_url}/release/\${RELEASE}/dataprocessor/${hardcoded_image_name}|" "${target_script}"

        log "[STEP 09] virt_deploy_uvp_centos.sh patched (IMAGE, uvp_package_url)."
      fi
    fi

    if [[ "$ver" == 6.2.1 ]]; then
      kt621_patch_legacy_deploy_script "$target_script" || return 1
      bash -n "$target_script" || return 1
    fi

    #######################################
    # 6) Copy to DA image directory
    #######################################
    local da_img_dir="/stellar/da/images"

    run_cmd "sudo mkdir -p ${da_img_dir}" || return 1
    # Copy image using the version-appropriate filename.
    if [[ -f "${dl_img_dir}/${local_qcow2}" ]]; then
      run_cmd "sudo cp ${dl_img_dir}/${local_qcow2} ${da_img_dir}/" || return 1
    else
      log "[WARN] ${local_qcow2} missing; skipping DA image copy."
    fi

    # Copy script
    if [[ -f "${dl_img_dir}/${dp_script}" ]]; then
      run_cmd "sudo cp ${dl_img_dir}/${dp_script} ${da_img_dir}/" || return 1
    else
      log "[WARN] ${dp_script} missing; skipping DA script copy."
    fi

    [[ -n "$verified_sha1" && -f "${da_img_dir}/${local_qcow2}" && -f "${da_img_dir}/${dp_script}" ]] || return 1
    if [[ "$is_ubuntu2404_official" == 1 ]]; then
      printf '%s  %s\n' "$verified_sha1" "${da_img_dir}/${local_qcow2}"
    else
      printf '%s  %s\n# Legacy local consistency digest; see STEP 09 verification log.\n' "$verified_sha1" "${da_img_dir}/${local_qcow2}"
    fi | sudo tee "${da_img_dir}/${local_qcow2}.sha1" >/dev/null || return 1
    dp_verify_image "${dl_img_dir}/${local_qcow2}" || return 1
    dp_verify_image "${da_img_dir}/${local_qcow2}" || return 1
  else
    # DRY_RUN mode
    log "[DRY-RUN] chmod, SHA1 verification, Rename, script patching, file copying skipped"
  fi

  #######################################
  # 7) Final summary
  #######################################
  : > "${tmp_info}"
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 09: Execution Summary (v621)"
    echo "═══════════════════════════════════════════════════════════"
    if [[ "${use_local_qcow}" -eq 1 ]]; then
      echo "# Image source: Local file reuse"
      echo "  - Original: ${found_local_file}"
    else
      echo "# Image source: Downloaded from server"
      echo "  - Remote: ${remote_qcow2}"
    fi
    echo
    echo "# Final local name: ${local_qcow2}"
    echo "  (This filename is used in Step 10/11)"
    echo
    echo "# Deploy script: ${dp_script}"
    echo "# Download path: ${dl_img_dir}"
    if [[ "${is_ubuntu2404_official}" -eq 1 ]]; then
      echo "# DP 6.5+ mode: official Ubuntu 24.04 filename preserved; strict SHA1 enabled"
    else
      echo "# Compatibility mode: legacy deploy script patch retained"
    fi
    echo "# ACPS_BASE_URL: ${acps_url}"
  } >> "${tmp_info}"

  show_textbox "STEP 09 - Summary (v621)" "${tmp_info}"
}

# Show the AELDEV-65301 workaround warning only for DP 6.3.x ~ 6.4.x
show_v63_deployment_warning_and_confirm() {
  local step_num="$1"
  local role="$2"
  local tmp_file
  tmp_file=$(mktemp)
  cat << 'WARN_EOF' > "${tmp_file}"
IMPORTANT: Ubuntu 24.04 compatibility deployment (v6.3.x ~ v6.4.x)

- Starting from version 6.3, DP is deployed on Ubuntu 24.04-based images, which differs from the previous deployment method.

- From version 6.3, due to bug AELDEV-65301, the deployment script may continuously output the following message and may not complete normally:

  Starting install...
  Creating domain...
  Domain creation completed.
  The installation is running in the background, and it may takes up to 30 minutes
  You can exit this script anytime
  Mon, 01 Dec 2025 20:15:13 -0800 SSH to dl-master-new using 192.168.122.2 with username 'aella'.
  You can deploy another node now!
  Checking the system service completed...
  ..........................

- When the above message (with dots) continues to appear, press CTRL+C on your keyboard to force exit and complete the DL/DA deployment.

- After force exiting the DL/DA deployment and running Step 12, the deployment will complete normally.
WARN_EOF
  show_textbox "STEP ${step_num} - ${role} Deployment (v6.3.x ~ v6.4.x) - Read Before Proceeding" "${tmp_file}"
  rm -f "${tmp_file}"
  whiptail_yesno "Proceed with ${role} deployment?" "Do you want to proceed with the ${role} deployment?\n\n(You will need to press CTRL+C when the dots appear to complete deployment, then run Step 12.)" 14 80
}

step_10_dl_master_deploy_v621() {
  local STEP_ID="10_dl_master_deploy"

  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 10. DL-master VM deployment (v621) ====="

  # Load configuration
  if type load_config >/dev/null 2>&1; then
    load_config
  fi

  local _DRY_RUN="${DRY_RUN:-0}"

  # AELDEV-65301 manual workaround applies only to 6.3.x ~ 6.4.x.
  local _STEP10_VER="${DP_VERSION:-}"
  if [[ -n "${_STEP10_VER}" ]] && version_ge "${_STEP10_VER}" "6.3.0" && version_lt "${_STEP10_VER}" "6.5.0"; then
    if ! show_v63_deployment_warning_and_confirm "10" "DL"; then
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] User canceled. Skipping DL-master deploy."
    return 2
    fi
  fi

  # VM hostname input (KT v1.8 feature)
  local default_hostname="${DL_HOSTNAME:-dl-master}"
  local vm_name_input

  vm_name_input=$(whiptail_inputbox "STEP 10 - DL VM name (Role) Configuration" "Enter hostname for DL VM.\n\n(Example: dl-master, dl-worker1, dl-worker2 ...)\n\n※ Important: This name is used for NVRAM filename (\${VM_NAME}_VARS.fd)." "${default_hostname}" 15 70)
  if [[ $? -ne 0 ]] || [[ -z "${vm_name_input}" ]]; then
    vm_name_input="dl-master"
  fi

  DL_HOSTNAME="${vm_name_input}"

  # Save to config

  log "[STEP 10] Selected VM name: ${DL_HOSTNAME}"

  local DL_CLUSTERSIZE="${DL_CLUSTERSIZE:-1}"
  local DL_VCPUS="${DL_VCPUS:-42}"
  local DL_MEMORY_GB="${DL_MEMORY_GB:-0}"
  local DA_MEMORY_GB="${DA_MEMORY_GB:-0}" DA_VCPUS="${DA_VCPUS:-0}"
  local DP_RAM_POLICY_REV="${DP_RAM_POLICY_REV:-0}"
  local DL_DISK_GB="${DL_DISK_GB:-500}"           # GB

  local DL_INSTALL_DIR="${DL_INSTALL_DIR:-/stellar/dl}"
  local DL_BRIDGE="${DL_BRIDGE:-virbr0}"
  local DL_IMAGE_DIR="${DL_INSTALL_DIR}/images"
  local DA_INSTALL_DIR="${DA_INSTALL_DIR:-/stellar/da}"

  local DL_IP="${DL_IP:-192.168.122.2}"
  local DL_NETMASK="${DL_NETMASK:-255.255.255.0}"
  local DL_GW="${DL_GW:-192.168.122.1}"
  local DL_DNS="${DL_DNS:-8.8.8.8}"


  # DP_VERSION check
  local _DP_VERSION="${DP_VERSION:-}"
  if [[ -z "${_DP_VERSION}" ]]; then
    whiptail_msgbox "STEP 10 - DL deploy" "DP_VERSION is not set.\nSet it in Settings and rerun.\nSkipping this step." 12 80
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DP_VERSION not set. Skipping DL-master deploy."
    return 1
  fi

  # Select the deploy script/image for the requested DP version.
  local DP_DEPLOY_SCRIPT="virt_deploy_uvp_centos.sh"
  local QCOW2_BASENAME="aella-dataprocessor-${_DP_VERSION}.qcow2"
  local IS_DP_65_PLUS=0
  if version_ge "${_DP_VERSION}" "6.5.0"; then
    IS_DP_65_PLUS=1
    DP_DEPLOY_SCRIPT="virt_deploy_uvp_ubuntu2404.sh"
    QCOW2_BASENAME="aella-dataprocessor-ubuntu2404-${_DP_VERSION}.qcow2"
  fi

  # Safety: cleanup_dl_da_vm_and_images() already removed only the VM artifacts
  # explicitly authorized by exact-name confirmation. Do not delete additional
  # hostname/role directories that were not tied to a confirmed libvirt domain.

  # Host MGT IP
  local MGT_NIC_NAME="${MGT_NIC:-mgt}"
  local HOST_MGT_IP
  HOST_MGT_IP="$(ip -o -4 addr show "${MGT_NIC_NAME}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"

  if [[ -z "${HOST_MGT_IP}" ]]; then
    HOST_MGT_IP="$(whiptail_inputbox "STEP 10 - DL deploy" "Enter host management interface (${MGT_NIC_NAME}) IP.\n(Example: 10.4.0.210)" "" 12 80)"
    if [[ $? -ne 0 ]] || [[ -z "${HOST_MGT_IP}" ]]; then
      whiptail_msgbox "STEP 10 - DL deploy" "Host management IP not available.\nSkipping DL-master deploy." 10 70
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] HOST_MGT_IP not available. Skipping."
      return 2
    fi
  fi

  # Locate the version-appropriate deploy script.
  local DP_SCRIPT_PATH_CANDIDATES=()
  if [[ -n "${DP_SCRIPT_PATH:-}" && "$(basename "${DP_SCRIPT_PATH}")" == "${DP_DEPLOY_SCRIPT}" ]]; then
    DP_SCRIPT_PATH_CANDIDATES+=("${DP_SCRIPT_PATH}")
  fi
  DP_SCRIPT_PATH_CANDIDATES+=("${DL_IMAGE_DIR}/${DP_DEPLOY_SCRIPT}")
  DP_SCRIPT_PATH_CANDIDATES+=("${DL_INSTALL_DIR}/${DP_DEPLOY_SCRIPT}")
  DP_SCRIPT_PATH_CANDIDATES+=("./${DP_DEPLOY_SCRIPT}")

  local DP_SCRIPT_PATH=""
  local c
  for c in "${DP_SCRIPT_PATH_CANDIDATES[@]}"; do
    if [[ -f "${c}" ]]; then
      DP_SCRIPT_PATH=$(dp_resolve_deploy_script "${c}") || return 1
      break
    fi
  done

  if [[ -z "${DP_SCRIPT_PATH}" ]]; then
    whiptail_msgbox "STEP 10 - DL deploy" "Could not find ${DP_DEPLOY_SCRIPT}.\nComplete STEP 09 first.\nSkipping this step." 14 80
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] ${DP_DEPLOY_SCRIPT} not found. Skipping."
    return 1
  fi

  # Check DL image
  # Step 10 always uses --nodownload=true since Step 09 already downloaded the image
  local QCOW2_PATH="${DL_IMAGE_DIR}/${QCOW2_BASENAME}"
  local DL_NODOWNLOAD="true"

  if [[ ! -f "${QCOW2_PATH}" ]]; then
    if [[ "${IS_DP_65_PLUS}" -eq 1 ]]; then
      log "[ERROR] DP 6.5+ DL qcow2 image not found: ${QCOW2_PATH}"
      whiptail_msgbox "STEP 10 - DL deploy" "Required DP 6.5+ image was not found:\n${QCOW2_PATH}\n\nRun STEP 09 again before deployment." 14 85
      return 1
    fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] WARNING: DL qcow2 image not found at ${QCOW2_PATH}. Will run with --nodownload=true (Step 09 should have downloaded it)."
  fi

  if [[ "${IS_DP_65_PLUS}" -eq 1 && ! -f "${QCOW2_PATH}.sha1" ]]; then
    log "[ERROR] DP 6.5+ DL SHA1 file not found: ${QCOW2_PATH}.sha1"
    whiptail_msgbox "STEP 10 - DL deploy" "Required DP 6.5+ SHA1 file was not found:\n${QCOW2_PATH}.sha1\n\nRun STEP 09 again before deployment." 14 85
    return 1
  fi

  # Check mount
  if ! mount | grep -q "on ${DL_INSTALL_DIR} "; then
    whiptail_msgbox "STEP 10 - DL deploy" "${DL_INSTALL_DIR} is not mounted.\nComplete STEP 07 first.\nSkipping this step." 14 80
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] ${DL_INSTALL_DIR} not mounted. Skipping."
    return 1
  fi

  # DL OTP
  local _DL_OTP="${DL_OTP:-}"
  if [[ -z "${_DL_OTP}" ]]; then
    _DL_OTP="$(whiptail_passwordbox "STEP 10 - DL deploy" "Enter OTP for DL-master (issued from Stellar Cyber)." "")"
    if [[ $? -ne 0 ]] || [[ -z "${_DL_OTP}" ]]; then
      whiptail_msgbox "STEP 10 - DL deploy" "No OTP provided. Skipping DL-master deploy." 10 70
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL_OTP not provided. Skipping."
      return 2
    fi
    DL_OTP="${_DL_OTP}"
  fi

  # DL memory input
  dp_prompt_deploy_memory "DL" || return $?

  local _CPU_INPUT recommended_cpu recommended_plan
  recommended_plan=$(dp_numa_cpu_plan /sys/devices/system) || return 1
  recommended_cpu=$(dp_plan_value "$recommended_plan" DL_VCPUS)
  _CPU_INPUT=$(whiptail_inputbox "STEP 10 - DL vCPU" "Enter vCPU count. Detected NUMA recommendation: ${recommended_cpu}." "${DL_VCPUS}" 12 75) || return 2
  [[ "$_CPU_INPUT" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  DL_VCPUS="$_CPU_INPUT"
  local DL_MEMORY_MB=$(( DL_MEMORY_GB * 1024 ))

  # Build command
  local CMD
  local -a deploy_args=(
    "--hostname=${DL_HOSTNAME}"
    "--cluster-size=${DL_CLUSTERSIZE}"
    "--release=${_DP_VERSION}"
    "--local-ip=${HOST_MGT_IP}"
    "--node-role=DL-master"
    "--bridge=${DL_BRIDGE}"
    "--CPUS=${DL_VCPUS}"
    "--MEM=${DL_MEMORY_MB}"
    "--DISKSIZE=${DL_DISK_GB}"
    "--nodownload=${DL_NODOWNLOAD}"
    "--installdir=${DL_INSTALL_DIR}"
    "--OTP=${_DL_OTP}"
    "--ip=${DL_IP}"
    "--netmask=${DL_NETMASK}"
    "--gw=${DL_GW}"
    "--dns=${DL_DNS}"
  )
  CMD="Deploy ${DL_HOSTNAME} (${_DP_VERSION}) from ${DL_IMAGE_DIR}; credentials omitted"

  dp_deploy_preflight "DL" "${DL_HOSTNAME}" "${QCOW2_PATH}" "${DP_SCRIPT_PATH}" "${DL_INSTALL_DIR}" "${DL_DISK_GB}" || return 1
  # Final confirmation
  local SUMMARY
  SUMMARY="Deploy DL-master VM with:

  Hostname      : ${DL_HOSTNAME}
  Cluster size  : ${DL_CLUSTERSIZE}
  DP version    : ${_DP_VERSION}
  Host MGT IP   : ${HOST_MGT_IP}
  Bridge        : ${DL_BRIDGE}
  vCPU          : ${DL_VCPUS}
  Memory        : ${DL_MEMORY_GB} GB (${DL_MEMORY_MB} MB)
  Disk size     : ${DL_DISK_GB} GB
  installdir    : ${DL_INSTALL_DIR}
  VM IP         : ${DL_IP}
  Netmask       : ${DL_NETMASK}
  Gateway       : ${DL_GW}
  DNS           : ${DL_DNS}
  nodownload    : ${DL_NODOWNLOAD}
  Script path   : ${DP_SCRIPT_PATH}

Run ${DP_DEPLOY_SCRIPT} with these settings?"

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail_yesno "STEP 10 - DL deploy" "${SUMMARY}"
  local confirm_rc=$?
  set -e

  if [[ ${confirm_rc} -ne 0 ]]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] User canceled DL-master deploy."
    return 2  # Return 2 to indicate cancellation
  fi

  echo
  local -a cluster_vms=()
  local domain_list vm
  domain_list=$(virsh list --all --name) || return 1
  while IFS= read -r vm; do
    [[ "$vm" == dl-* ]] && cluster_vms+=("$vm")
  done <<< "$domain_list"
  if ((${#cluster_vms[@]})); then
    confirm_destroy_vm_batch "STEP 10 - DL deployment" "$(printf '%s\n' "${cluster_vms[@]}")" "DL" || return 2
  fi
  if [[ "${_DRY_RUN}" == 0 ]]; then
    dp_deploy_preflight "DL" "${DL_HOSTNAME}" "${QCOW2_PATH}" "${DP_SCRIPT_PATH}" "${DL_INSTALL_DIR}" "${DL_DISK_GB}" || return 1
    [[ "$(virsh list --all --name)" == "$domain_list" ]] || return 1
    for vm in "${cluster_vms[@]}"; do cleanup_dl_da_vm_and_images "$vm" "$DL_INSTALL_DIR" "$DA_INSTALL_DIR" 0 || return 1; done
    [[ ! -e "${DL_IMAGE_DIR}/${DL_HOSTNAME}" ]] || { log '[ERROR] Unassociated VM directory exists; refusing implicit overwrite.'; return 1; }
    save_config || return 1
  fi
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] Running DL-master deploy command:"
  echo "  ${CMD}"
  echo

  if [[ "${_DRY_RUN}" -eq 1 ]]; then
    echo "[DRY_RUN] Command not executed (DRY_RUN=1)."
    whiptail_msgbox "STEP 10 - DL deploy (DRY RUN)" "DRY_RUN mode.\n\nCommand printed but not executed:\n\n${CMD}" 20 80
    if type mark_step_done >/dev/null 2>&1; then
      mark_step_done "${STEP_ID}"
    fi
    return 0
  fi

  if [[ "${_DP_VERSION}" == 6.2.1 ]]; then
    grep -Fq 'KT621_UEFI_SEED_PRESERVED_V1' "$DP_SCRIPT_PATH" || { log '[ERROR] Run STEP09 with KT 6.2.1 compatibility before deployment.'; return 1; }
  fi
  # Actual execution
  (cd "${DL_IMAGE_DIR}" && sudo bash "${DP_SCRIPT_PATH}" -- "${deploy_args[@]}")
  local RC=$?

  if [[ ${RC} -ne 0 ]]; then
    whiptail_msgbox "STEP 10 - DL deploy" "${DP_DEPLOY_SCRIPT} exited with code ${RC}.\nCheck status via virsh list / virsh console ${DL_HOSTNAME}." 14 80
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL-master deploy failed with RC=${RC}."
    return ${RC}
  fi

  # Validation
  if virsh dominfo "${DL_HOSTNAME}" >/dev/null 2>&1; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL-master VM '${DL_HOSTNAME}' successfully created/updated."
  else
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] WARNING: virt_deploy script finished, but virsh dominfo ${DL_HOSTNAME} failed."
  fi

  if [[ "${_DP_VERSION}" == 6.2.1 ]]; then
    local kt_tmp kt_mode
    kt_tmp=$(mktemp) || return 1
    if ! virsh dumpxml "${DL_HOSTNAME}" --inactive > "$kt_tmp" || ! kt_mode=$(kt621_xml_tool inspect "$kt_tmp" '' "${DL_HOSTNAME}") || [[ "$kt_mode" != BIOS ]]; then
      rm -f "$kt_tmp"; return 1
    fi
    rm -f "$kt_tmp"
    whiptail_msgbox "KT 6.2.1 - STEP 10 staged" "VM staged. Complete STEP 12 for UEFI conversion and guest provisioning. Guest readiness is not yet verified." 14 80
    return 0
  fi

  # Monitor VM until running state, then wait 10 seconds
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] Monitoring DL-master VM '${DL_HOSTNAME}' until running state..."
  local monitor_timeout=180  # 3 minutes timeout
  local monitor_interval=2   # Check every 2 seconds
  local monitor_elapsed=0
  local vm_running=0

  while (( monitor_elapsed < monitor_timeout )); do
    if virsh dominfo "${DL_HOSTNAME}" >/dev/null 2>&1; then
      local vm_state
      vm_state="$(virsh dominfo "${DL_HOSTNAME}" | awk -F': +' '/State/ {print $2}' 2>/dev/null || echo "unknown")"
      if [[ "${vm_state}" == "running" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL-master VM '${DL_HOSTNAME}' is now running. Waiting 10 seconds to confirm stability..."
        sleep 10
        if [[ "$(LC_ALL=C virsh domstate "${DL_HOSTNAME}" 2>/dev/null)" != "running" ]]; then
          (( monitor_elapsed += 10 ))
          continue
        fi
        vm_running=1
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL-master VM '${DL_HOSTNAME}' confirmed running and stable."
        break
      else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL-master VM '${DL_HOSTNAME}' state: ${vm_state} (waiting for running...)"
      fi
    else
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL-master VM '${DL_HOSTNAME}' not found yet (waiting...)"
    fi
    sleep "${monitor_interval}"
    (( monitor_elapsed += monitor_interval ))
  done

  if (( vm_running == 0 )); then
    log "[ERROR] VM deployment timed out before running state."
    return 1
  fi

  whiptail_msgbox "STEP 10 - DL deploy complete" "DL-master VM (UEFI) deployment completed.\n\nVM is running and stable.\n\nCheck logs and virsh list / virsh console ${DL_HOSTNAME} for status." 14 80

  if type mark_step_done >/dev/null 2>&1; then
    mark_step_done "${STEP_ID}"
  fi

  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 10. DL-master VM deployment (v621) ====="
  echo
}

step_11_da_master_deploy_v621() {
  local STEP_ID="11_da_master_deploy"

  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 11. DA-master VM deployment (v621) ====="

  # Load configuration
  if type load_config >/dev/null 2>&1; then
    load_config
  fi

  local _DRY_RUN="${DRY_RUN:-0}"

  # AELDEV-65301 manual workaround applies only to 6.3.x ~ 6.4.x.
  local _STEP11_VER="${DP_VERSION:-}"
  if [[ -n "${_STEP11_VER}" ]] && version_ge "${_STEP11_VER}" "6.3.0" && version_lt "${_STEP11_VER}" "6.5.0"; then
    if ! show_v63_deployment_warning_and_confirm "11" "DA"; then
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] User canceled. Skipping DA-master deploy."
    return 2
    fi
  fi

  # VM hostname input (KT v1.8 feature)
  local default_hostname="${DA_HOSTNAME:-da-master}"
  local vm_name_input

  vm_name_input=$(whiptail_inputbox "STEP 11 - DA VM name Configuration" "Enter hostname for DA VM.\n\n(Example: da-master, da-worker1, da-worker2 ...)\n\n※ This name is used for NVRAM filename (\${VM_NAME}_VARS.fd)." "${default_hostname}" 15 70)
  if [[ $? -ne 0 ]] || [[ -z "${vm_name_input}" ]]; then
    vm_name_input="da-master"
  fi

  DA_HOSTNAME="${vm_name_input}"

  # Save to config

  log "[STEP 11] Selected VM name: ${DA_HOSTNAME}"

  local DA_VCPUS="${DA_VCPUS:-46}"
  local DA_MEMORY_GB="${DA_MEMORY_GB:-0}"
  local DL_MEMORY_GB="${DL_MEMORY_GB:-0}" DL_VCPUS="${DL_VCPUS:-0}"
  local DP_RAM_POLICY_REV="${DP_RAM_POLICY_REV:-0}"
  local DA_DISK_GB="${DA_DISK_GB:-500}"           # GB

  local DA_INSTALL_DIR="${DA_INSTALL_DIR:-/stellar/da}"
  local DA_BRIDGE="${DA_BRIDGE:-virbr0}"
  local DA_IMAGE_DIR="${DA_INSTALL_DIR}/images"
  local DL_INSTALL_DIR="${DL_INSTALL_DIR:-/stellar/dl}"

  local DA_IP="${DA_IP:-192.168.122.3}"
  local DA_NETMASK="${DA_NETMASK:-255.255.255.0}"
  local DA_GW="${DA_GW:-192.168.122.1}"
  local DA_DNS="${DA_DNS:-8.8.8.8}"


  # DP_VERSION check
  local _DP_VERSION="${DP_VERSION:-}"
  if [[ -z "${_DP_VERSION}" ]]; then
    whiptail_msgbox "STEP 11 - DA Deployment" "DP_VERSION is not set.\nSet it in Settings and rerun.\nSkipping this step." 12 80
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DP_VERSION not set. Skipping DA-master deploy."
    return 1
  fi

  # Select the deploy script/image for the requested DP version.
  local DP_DEPLOY_SCRIPT="virt_deploy_uvp_centos.sh"
  local QCOW2_BASENAME="aella-dataprocessor-${_DP_VERSION}.qcow2"
  local IS_DP_65_PLUS=0
  if version_ge "${_DP_VERSION}" "6.5.0"; then
    IS_DP_65_PLUS=1
    DP_DEPLOY_SCRIPT="virt_deploy_uvp_ubuntu2404.sh"
    QCOW2_BASENAME="aella-dataprocessor-ubuntu2404-${_DP_VERSION}.qcow2"
  fi

  # Safety: cleanup_dl_da_vm_and_images() already removed only the VM artifacts
  # explicitly authorized by exact-name confirmation. Do not delete additional
  # hostname/role directories that were not tied to a confirmed libvirt domain.

  # Host MGT IP
  : "${MGT_NIC:=mgt}"
  local MGT_NIC_NAME="${MGT_NIC}"
  local HOST_MGT_IP
  HOST_MGT_IP="$(ip -o -4 addr show "${MGT_NIC_NAME}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"

  if [[ -z "${HOST_MGT_IP}" ]]; then
    HOST_MGT_IP="$(whiptail_inputbox "STEP 11 - DA deploy" "Enter host management (${MGT_NIC_NAME}) interface IP.\n(Example: 10.4.0.210)" "" 12 80)"
    if [[ $? -ne 0 ]] || [[ -z "${HOST_MGT_IP}" ]]; then
      whiptail_msgbox "STEP 11 - DA deploy" "Host management IP not available.\nSkipping DA-master deploy." 10 70
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] HOST_MGT_IP not available. Skipping."
      return 2
    fi
  fi

  # cm_fqdn (DL cluster IP, CM address)
  : "${DL_IP:=192.168.122.2}"
  local CM_FQDN="${CM_FQDN:-${DL_IP}}"

  # Locate the version-appropriate deploy script.
  local DP_SCRIPT_PATH_CANDIDATES=()
  if [[ -n "${DP_SCRIPT_PATH:-}" && "$(basename "${DP_SCRIPT_PATH}")" == "${DP_DEPLOY_SCRIPT}" ]]; then
    DP_SCRIPT_PATH_CANDIDATES+=("${DP_SCRIPT_PATH}")
  fi
  DP_SCRIPT_PATH_CANDIDATES+=("${DA_IMAGE_DIR}/${DP_DEPLOY_SCRIPT}")
  DP_SCRIPT_PATH_CANDIDATES+=("${DA_INSTALL_DIR}/${DP_DEPLOY_SCRIPT}")
  DP_SCRIPT_PATH_CANDIDATES+=("./${DP_DEPLOY_SCRIPT}")
  DP_SCRIPT_PATH_CANDIDATES+=("/root/${DP_DEPLOY_SCRIPT}")

  local DP_SCRIPT_PATH=""
  local c
  for c in "${DP_SCRIPT_PATH_CANDIDATES[@]}"; do
    if [[ -f "${c}" ]]; then
      DP_SCRIPT_PATH=$(dp_resolve_deploy_script "${c}") || return 1
      break
    fi
  done

  if [[ -z "${DP_SCRIPT_PATH}" ]]; then
    whiptail_msgbox "STEP 11 - DA Deployment" "${DP_DEPLOY_SCRIPT} file not found.\n\nComplete STEP 09 first, then run again.\nSkipping this step." 14 80
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] ${DP_DEPLOY_SCRIPT} not found. Skipping."
    return 1
  fi

  # Check DA image
  # Step 11 always uses --nodownload=true since Step 09 already downloaded the image
  local QCOW2_PATH="${DA_IMAGE_DIR}/${QCOW2_BASENAME}"
  local DA_NODOWNLOAD="true"

  if [[ ! -f "${QCOW2_PATH}" ]]; then
    if [[ "${IS_DP_65_PLUS}" -eq 1 ]]; then
      log "[ERROR] DP 6.5+ DA qcow2 image not found: ${QCOW2_PATH}"
      whiptail_msgbox "STEP 11 - DA Deployment" "Required DP 6.5+ image was not found:\n${QCOW2_PATH}\n\nRun STEP 09 again before deployment." 14 85
      return 1
    fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] WARNING: DA qcow2 image not found at ${QCOW2_PATH}. Will run with --nodownload=true (Step 09 should have downloaded it)."
  fi

  if [[ "${IS_DP_65_PLUS}" -eq 1 && ! -f "${QCOW2_PATH}.sha1" ]]; then
    log "[ERROR] DP 6.5+ DA SHA1 file not found: ${QCOW2_PATH}.sha1"
    whiptail_msgbox "STEP 11 - DA Deployment" "Required DP 6.5+ SHA1 file was not found:\n${QCOW2_PATH}.sha1\n\nRun STEP 09 again before deployment." 14 85
    return 1
  fi

  # Check mount
  if ! mount | grep -q "on ${DA_INSTALL_DIR} "; then
    whiptail_msgbox "STEP 11 - DA Deployment" "${DA_INSTALL_DIR} is not mounted.\nComplete STEP 07 first.\nSkipping this step." 14 80
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] ${DA_INSTALL_DIR} not mounted. Skipping."
    return 1
  fi

  # DA memory input
  dp_prompt_deploy_memory "DA" || return $?

  local _CPU_INPUT recommended_cpu recommended_plan
  recommended_plan=$(dp_numa_cpu_plan /sys/devices/system) || return 1
  recommended_cpu=$(dp_plan_value "$recommended_plan" DA_VCPUS)
  _CPU_INPUT=$(whiptail_inputbox "STEP 11 - DA vCPU" "Enter vCPU count. Detected NUMA recommendation: ${recommended_cpu}." "${DA_VCPUS}" 12 75) || return 2
  [[ "$_CPU_INPUT" =~ ^[1-9][0-9]{0,5}$ ]] || return 1
  DA_VCPUS="$_CPU_INPUT"
  local DA_MEMORY_MB=$(( DA_MEMORY_GB * 1024 ))

  # node_role = resource (DA node)
  local DA_NODE_ROLE="resource"

  # Build command
  local CMD
  local -a deploy_args=(
    "--hostname=${DA_HOSTNAME}"
    "--release=${_DP_VERSION}"
    "--local-ip=${HOST_MGT_IP}"
    "--cm_fqdn=${CM_FQDN}"
    "--node-role=${DA_NODE_ROLE}"
    "--bridge=${DA_BRIDGE}"
    "--CPUS=${DA_VCPUS}"
    "--MEM=${DA_MEMORY_MB}"
    "--DISKSIZE=${DA_DISK_GB}"
    "--nodownload=${DA_NODOWNLOAD}"
    "--installdir=${DA_INSTALL_DIR}"
    "--ip=${DA_IP}"
    "--netmask=${DA_NETMASK}"
    "--gw=${DA_GW}"
    "--dns=${DA_DNS}"
  )
  CMD="Deploy ${DA_HOSTNAME} (${_DP_VERSION}) from ${DA_IMAGE_DIR}; credentials omitted"

  if [[ "${IS_DP_65_PLUS}" -eq 1 ]]; then
    deploy_args+=("--planned-role=DA-master")
  fi

  dp_deploy_preflight "DA" "${DA_HOSTNAME}" "${QCOW2_PATH}" "${DP_SCRIPT_PATH}" "${DA_INSTALL_DIR}" "${DA_DISK_GB}" || return 1
  # Final confirmation
  local SUMMARY
  SUMMARY="Deploy DA-master VM with:

  Hostname        : ${DA_HOSTNAME}
  DP Version      : ${_DP_VERSION}
  Host MGT IP     : ${HOST_MGT_IP}
  CM FQDN(DL IP)  : ${CM_FQDN}
  Bridge          : ${DA_BRIDGE}
  node_role       : ${DA_NODE_ROLE}
  vCPU            : ${DA_VCPUS}
  Memory          : ${DA_MEMORY_GB} GB (${DA_MEMORY_MB} MB)
  Disk Size       : ${DA_DISK_GB} GB
  installdir      : ${DA_INSTALL_DIR}
  VM IP           : ${DA_IP}
  Netmask         : ${DA_NETMASK}
  Gateway         : ${DA_GW}
  DNS             : ${DA_DNS}
  nodownload      : ${DA_NODOWNLOAD}
  Script Path     : ${DP_SCRIPT_PATH}

Execute ${DP_DEPLOY_SCRIPT} with the above settings?"

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail_yesno "STEP 11 - DA Deployment" "${SUMMARY}"
  local confirm_rc=$?
  set -e

  if [[ ${confirm_rc} -ne 0 ]]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] User cancelled DA-master deploy."
    return 2  # Return 2 to indicate cancellation
  fi

  echo
  local -a cluster_vms=()
  local domain_list vm
  domain_list=$(virsh list --all --name) || return 1
  while IFS= read -r vm; do
    [[ "$vm" == da-* ]] && cluster_vms+=("$vm")
  done <<< "$domain_list"
  if ((${#cluster_vms[@]})); then
    confirm_destroy_vm_batch "STEP 11 - DA deployment" "$(printf '%s\n' "${cluster_vms[@]}")" "DA" || return 2
  fi
  if [[ "${_DRY_RUN}" == 0 ]]; then
    dp_deploy_preflight "DA" "${DA_HOSTNAME}" "${QCOW2_PATH}" "${DP_SCRIPT_PATH}" "${DA_INSTALL_DIR}" "${DA_DISK_GB}" || return 1
    [[ "$(virsh list --all --name)" == "$domain_list" ]] || return 1
    for vm in "${cluster_vms[@]}"; do cleanup_dl_da_vm_and_images "$vm" "$DL_INSTALL_DIR" "$DA_INSTALL_DIR" 0 || return 1; done
    [[ ! -e "${DA_IMAGE_DIR}/${DA_HOSTNAME}" ]] || { log '[ERROR] Unassociated VM directory exists; refusing implicit overwrite.'; return 1; }
    save_config || return 1
  fi
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] Running DA-master deploy command:"
  echo "  ${CMD}"
  echo

  if [[ "${_DRY_RUN}" -eq 1 ]]; then
    echo "[DRY_RUN] Command not executed (DRY_RUN=1)."
    whiptail_msgbox "STEP 11 - DA Deployment (DRY RUN)" "DRY_RUN mode.\n\nCommand printed but not executed:\n\n${CMD}" 20 80
    if type mark_step_done >/dev/null 2>&1; then
      mark_step_done "${STEP_ID}"
    fi
    return 0
  fi

  if [[ "${_DP_VERSION}" == 6.2.1 ]]; then
    grep -Fq 'KT621_UEFI_SEED_PRESERVED_V1' "$DP_SCRIPT_PATH" || { log '[ERROR] Run STEP09 with KT 6.2.1 compatibility before deployment.'; return 1; }
  fi
  # Actual execution
  (cd "${DA_IMAGE_DIR}" && sudo bash "${DP_SCRIPT_PATH}" -- "${deploy_args[@]}")
  local RC=$?

  if [[ ${RC} -ne 0 ]]; then
    whiptail_msgbox "STEP 11 - DA Deployment" "${DP_DEPLOY_SCRIPT} exited with error code ${RC}.\n\nCheck status using virsh list, virsh console ${DA_HOSTNAME}, etc." 14 80
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DA-master deploy failed with RC=${RC}."
    return ${RC}
  fi

  # Validation
  if virsh dominfo "${DA_HOSTNAME}" >/dev/null 2>&1; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DA-master VM '${DA_HOSTNAME}' successfully created/updated."
  else
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] WARNING: virt_deploy script finished, but virsh dominfo ${DA_HOSTNAME} failed."
  fi

  if [[ "${_DP_VERSION}" == 6.2.1 ]]; then
    local kt_tmp kt_mode
    kt_tmp=$(mktemp) || return 1
    if ! virsh dumpxml "${DA_HOSTNAME}" --inactive > "$kt_tmp" || ! kt_mode=$(kt621_xml_tool inspect "$kt_tmp" '' "${DA_HOSTNAME}") || [[ "$kt_mode" != BIOS ]]; then
      rm -f "$kt_tmp"; return 1
    fi
    rm -f "$kt_tmp"
    whiptail_msgbox "KT 6.2.1 - STEP 11 staged" "VM staged. Complete STEP 12 for UEFI conversion and guest provisioning. Guest readiness is not yet verified." 14 80
    return 0
  fi

  # Monitor VM until running state, then wait 10 seconds
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] Monitoring DA-master VM '${DA_HOSTNAME}' until running state..."
  local monitor_timeout=180  # 3 minutes timeout
  local monitor_interval=2   # Check every 2 seconds
  local monitor_elapsed=0
  local vm_running=0

  while (( monitor_elapsed < monitor_timeout )); do
    if virsh dominfo "${DA_HOSTNAME}" >/dev/null 2>&1; then
      local vm_state
      vm_state="$(virsh dominfo "${DA_HOSTNAME}" | awk -F': +' '/State/ {print $2}' 2>/dev/null || echo "unknown")"
      if [[ "${vm_state}" == "running" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DA-master VM '${DA_HOSTNAME}' is now running. Waiting 10 seconds to confirm stability..."
        sleep 10
        if [[ "$(LC_ALL=C virsh domstate "${DA_HOSTNAME}" 2>/dev/null)" != "running" ]]; then
          (( monitor_elapsed += 10 ))
          continue
        fi
        vm_running=1
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DA-master VM '${DA_HOSTNAME}' confirmed running and stable."
        break
      else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DA-master VM '${DA_HOSTNAME}' state: ${vm_state} (waiting for running...)"
      fi
    else
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DA-master VM '${DA_HOSTNAME}' not found yet (waiting...)"
    fi
    sleep "${monitor_interval}"
    (( monitor_elapsed += monitor_interval ))
  done

  if (( vm_running == 0 )); then
    log "[ERROR] VM deployment timed out before running state."
    return 1
  fi

  whiptail_msgbox "STEP 11 - DA Deployment Complete" "DA-master VM (UEFI) deployment completed.\n\nVM is running and stable.\n\nCheck logs and virsh list / virsh console ${DA_HOSTNAME} for status." 14 80

  if type mark_step_done >/dev/null 2>&1; then
    mark_step_done "${STEP_ID}"
  fi

  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 11. DA-master VM deployment (v621) ====="
  echo
}

#######################################
# STEP 12 - Bridge Mode Attach (v621)
#######################################
step_12_bridge_attach_v621() {
  local STEP_ID="12_bridge_attach"

  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 12. Bridge Attach + CPU Affinity + CD-ROM removal + DL data LV (v621) ====="

  # Load config
  if type load_config >/dev/null 2>&1; then
    load_config
  fi

  local _DRY="${DRY_RUN:-0}"

  # Auto-detect VM names: if DL_HOSTNAME/DA_HOSTNAME not set, look in virsh list
  local DL_VM="${DL_HOSTNAME:-}"
  local DA_VM="${DA_HOSTNAME:-}"

  # Auto-detect DL_VM
  if [[ -z "${DL_VM}" ]]; then
    log "[STEP 12 Bridge] DL_HOSTNAME not set, auto-detecting DL VM from virsh list"
    DL_VM=$(virsh list --all --name 2>/dev/null | grep -E "^dl-" | head -n1 || echo "")
    if [[ -n "${DL_VM}" ]]; then
      log "[STEP 12 Bridge] Auto-detected DL VM: ${DL_VM}"
    else
      DL_VM="dl-master"
      log "[STEP 12 Bridge] No DL VM found, using default: ${DL_VM}"
    fi
  fi

  # Auto-detect DA_VM
  if [[ -z "${DA_VM}" ]]; then
    log "[STEP 12 Bridge] DA_HOSTNAME not set, auto-detecting DA VM from virsh list"
    DA_VM=$(virsh list --all --name 2>/dev/null | grep -E "^da-" | head -n1 || echo "")
    if [[ -n "${DA_VM}" ]]; then
      log "[STEP 12 Bridge] Auto-detected DA VM: ${DA_VM}"
    else
      DA_VM="da-master"
      log "[STEP 12 Bridge] No DA VM found, using default: ${DA_VM}"
    fi
  fi

  local bridge_name="${CLUSTER_BRIDGE_NAME:-br-cluster}"
  local cluster_nic
  cluster_nic="$(resolve_ifname_by_identity "${CLTR0_NIC_PCI:-}" "${CLTR0_NIC_MAC:-}")" || return 1
  cluster_nic="${cluster_nic:-${CLTR0_NIC_EFFECTIVE:-cltr0}}"

  dp_step12_preflight "$DL_VM" "$DA_VM" BRIDGE || return 1
  local cpu_plan
  cpu_plan=$(dp_step12_cpu_plan "$DL_VM" "$DA_VM") || { log '[ERROR] VM CPU topology is invalid.'; return 1; }
  if [[ "${_DRY}" == 0 ]]; then
    [[ -b /dev/mapper/vg_dl-lv_dl ]] || { log '[ERROR] DL data LV is missing.'; return 1; }
    virsh dominfo "$DL_VM" >/dev/null 2>&1 || return 1
    virsh dominfo "$DA_VM" >/dev/null 2>&1 || return 1
  fi
  # Execution start confirmation
  local start_msg
  if [[ "${_DRY}" -eq 1 ]]; then
    start_msg="STEP 12: Bridge Attach + CPU Affinity Configuration (DRY RUN)

This will simulate the following operations:
  • Bridge interface (${bridge_name}) attach to ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration (CPU pinning)
  • NUMA memory interleave configuration
  • DL data disk attach (if applicable)
  • CD-ROM removal

⚠️  DRY RUN MODE: No actual changes will be made.

Do you want to continue?"
  else
    start_msg="STEP 12: Bridge Attach + CPU Affinity Configuration

This will perform the following operations:
  • Attach bridge interface (${bridge_name}) to ${DL_VM} and ${DA_VM}
  • Configure CPU pinning (CPU Affinity)
  • Apply NUMA memory interleave configuration
  • Attach DL data disk (if applicable)
  • Remove CD-ROM devices

⚠️  IMPORTANT: VMs will be shut down during this process.

Do you want to continue?"
  fi

  # Calculate dialog size dynamically
  local dialog_dims
  dialog_dims=$(calc_dialog_size 18 85)
  local dialog_height dialog_width
  read -r dialog_height dialog_width <<< "${dialog_dims}"
  local centered_msg
  centered_msg=$(center_message "${start_msg}")

  if ! whiptail --title "STEP 12 Execution Confirmation" \
                --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
  then
    log "User canceled STEP 12 execution."
    return 2
  fi

  ###########################################################################
  # 1. DL/DA VM shutdown (wait until completely shut down)
  ###########################################################################
  log "[STEP 12 Bridge] Requesting DL/DA VM shutdown"

  for vm in "${DL_VM}" "${DA_VM}"; do
    if virsh dominfo "${vm}" >/dev/null 2>&1; then
      local state
      state="$(virsh dominfo "${vm}" | awk -F': +' '/State/ {print $2}')"
      if [[ "${state}" != "shut off" ]]; then
        log "[STEP 12 Bridge] Requesting shutdown of ${vm}"
        if [[ "${_DRY}" -eq 1 ]]; then
          log "[DRY-RUN] virsh shutdown ${vm}"
        else
          virsh shutdown "${vm}" || return 1
        fi
      else
        log "[STEP 12 Bridge] ${vm} is already in shut off state"
      fi
    else
      log "[STEP 12 Bridge] ${vm} VM not found → skipping shutdown"
    fi
  done

  local timeout=180
  local interval=5
  local elapsed=0

  while (( _DRY == 0 && elapsed < timeout )); do
    local all_off=1
    for vm in "${DL_VM}" "${DA_VM}"; do
      if virsh dominfo "${vm}" >/dev/null 2>&1; then
        local st
        st="$(virsh dominfo "${vm}" | awk -F': +' '/State/ {print $2}')"
        if [[ "${st}" != "shut off" ]]; then
          all_off=0
        fi
      fi
    done

    if (( all_off )); then
      log "[STEP 12 Bridge] All DL/DA VMs are now in shut off state."
      break
    fi

    if (( elapsed == 60 || elapsed == 120 )); then
      for vm in "${DL_VM}" "${DA_VM}"; do
        [[ "$(LC_ALL=C virsh domstate "$vm")" == 'shut off' ]] || virsh shutdown "$vm" || return 1
      done
    fi
    sleep "${interval}"
    (( elapsed += interval ))
  done

  if (( elapsed >= timeout )); then
    log "[ERROR] VM shutdown timeout; no further configuration applied."
    return 1
  fi

  ###########################################################################
  # 2. CD-ROM removal (detach all CD-ROM devices)
  ###########################################################################
  _list_non_seed_cdrom_targets() {
    local vm="$1"
    # Extract cdrom disk sections, exclude seed ISO (required for Cloud-Init)
    # Process each CD-ROM section: if it contains seed ISO, skip it
    virsh dumpxml "${vm}" --inactive 2>/dev/null \
      | grep -B 5 -A 10 -E "device=['\"]cdrom['\"]" \
      | awk '
        BEGIN { in_cdrom=0; is_seed=0; target_dev="" }
        /device=['\''"]cdrom['\''"]/ { in_cdrom=1; is_seed=0; target_dev="" }
        /<source.*-seed\.iso/ { is_seed=1 }
        /<target/ {
          if (match($0, /dev=['\''"]([^'\''"]*)['\''"]/, arr)) {
            target_dev=arr[1]
          }
        }
        /<\/disk>/ {
          if (in_cdrom && !is_seed && target_dev != "") {
            print target_dev
          }
          in_cdrom=0
          is_seed=0
          target_dev=""
        }
      ' | sort -u
  }

  _detach_all_cdroms_config() {
    local vm="$1"
    if [[ "${DP_VERSION:-}" == 6.2.1 ]]; then
      log "[KT621] Preserving original cloud-init cidata ISO for $vm"
      return 0
    fi
    [[ -n "${vm}" ]] || return 0
    virsh dominfo "${vm}" >/dev/null 2>&1 || return 0

    # Get only non-seed CD-ROM devices (seed ISO is required for Cloud-Init)
    local devs
    devs="$(_list_non_seed_cdrom_targets "${vm}" || true)"
    [[ -n "${devs}" ]] || return 0

    local dev
    while IFS= read -r dev; do
      [[ -n "${dev}" ]] || continue
      if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] virsh detach-disk ${vm} ${dev} --config"
      else
        virsh detach-disk "${vm}" "${dev}" --config >/dev/null 2>&1 || true
        log "[STEP 12 Bridge] ${vm}: CD-ROM(${dev}) detach attempt completed (seed ISO preserved)"
      fi
    done <<< "${devs}"
  }

  _detach_all_cdroms_config "${DL_VM}"
  _detach_all_cdroms_config "${DA_VM}"

  ###########################################################################
  # 2.2. Detach all hostdev devices (SR-IOV remnants)
  ###########################################################################
  _detach_all_hostdevs_config() {
    local vm="$1"
    [[ -n "${vm}" ]] || return 0
    virsh dominfo "${vm}" >/dev/null 2>&1 || return 0

    local xml tmpdir files
    xml="$(virsh dumpxml "${vm}" --inactive 2>/dev/null || true)"
    [[ -n "${xml}" ]] || return 0

    tmpdir="$(mktemp -d)"
    echo "${xml}" | awk -v dir="${tmpdir}" '
      /<hostdev / { in_block=1; c++; file=dir "/hostdev_" c ".xml" }
      in_block { print > file }
      /<\/hostdev>/ { in_block=0 }
    '

    files="$(ls -1 "${tmpdir}"/hostdev_*.xml 2>/dev/null || true)"
    if [[ -z "${files}" ]]; then
      rm -rf "${tmpdir}"
      return 0
    fi

    local f
    for f in ${files}; do
      if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] virsh detach-device ${vm} ${f} --config"
      else
        if virsh detach-device "${vm}" "${f}" --config >/dev/null 2>&1; then
          log "[STEP 12 Bridge] ${vm}: hostdev detach (--config) completed"
        else
          log "[ERROR] ${vm}: hostdev detach failed (config)"
          rm -rf -- "${tmpdir}"
          return 1
        fi
      fi
    done

    rm -rf "${tmpdir}"
  }

  _detach_all_hostdevs_config "${DL_VM}" || return 1
  _detach_all_hostdevs_config "${DA_VM}" || return 1

  ###########################################################################
  # 2.5. Bridge runtime creation/UP guarantee (NO-CARRIER allowed)
  # Ensure bridge is created/up at runtime right before VM attach
  ###########################################################################
  log "[STEP 12 Bridge] Ensuring bridge ${bridge_name} is ready for VM attach (NO-CARRIER allowed)"

  if ! ensure_bridge_up_no_carrier_ok "${bridge_name}" "${cluster_nic}"; then
    log "[ERROR] Failed to ensure bridge ${bridge_name} is ready for VM attach"
    whiptail_msgbox "STEP 12 - Bridge Mode Error" \
      "Failed to ensure bridge ${bridge_name} is ready for VM attach.\n\nPlease check bridge configuration and permissions." \
      12 80
    return 1
  fi

  ###########################################################################
  # 3. Bridge attach (virsh attach-interface --type bridge)
  ###########################################################################
  _attach_bridge_to_vm() {
    local vm="$1"
    local bridge="$2"

    if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
      return 0
    fi

    # Check if bridge interface is already attached
    if virsh dumpxml "${vm}" 2>/dev/null | grep -q "source bridge='${bridge}'"; then
      log "[STEP 12 Bridge] ${vm}: Bridge ${bridge} is already attached → skipping"
      return 0
    fi

    if [[ "${_DRY}" -eq 1 ]]; then
      log "[DRY-RUN] virsh attach-interface ${vm} --type bridge --source ${bridge} --model virtio --config"
    else
      local out
      if ! out="$(virsh attach-interface "${vm}" --type bridge --source "${bridge}" --model virtio --config 2>&1)"; then
        log "[ERROR] ${vm}: virsh attach-interface failed (bridge=${bridge})"
        log "[ERROR] virsh message:"
        while IFS= read -r line; do
          log "  ${line}"
        done <<< "${out}"
        return 1
      else
        log "[STEP 12 Bridge] ${vm}: Bridge ${bridge} attach (--config) completed"
      fi
    fi
  }

  _attach_bridge_to_vm "${DL_VM}" "${bridge_name}" || return 1
  _attach_bridge_to_vm "${DA_VM}" "${bridge_name}" || return 1

  ###########################################################################
  # 4. CPU Affinity (virsh vcpupin --config)
  ###########################################################################
  # Check NUMA node count - skip CPU Affinity if only 1 NUMA node exists
  local numa_node_count
  numa_node_count=2 # NUMA 0 and 1 verified by dp_step12_cpu_plan

  if [[ -z "${numa_node_count}" ]] || [[ "${numa_node_count}" == "0" ]]; then
    # Fallback: try numactl if available
    if command -v numactl >/dev/null 2>&1; then
      numa_node_count=$(numactl --hardware 2>/dev/null | grep "available:" | awk '{print $2}' || echo "1")
    else
      numa_node_count="1"
    fi
  fi
  
  if [[ "${numa_node_count}" == "1" ]]; then
    log "[STEP 12 Bridge] System has only 1 NUMA node → skipping CPU Affinity configuration"
  else
    local DL_CPUS_LIST=""
    local DA_CPUS_LIST=""

    local c
    DL_CPUS_LIST="$(dp_plan_value "$cpu_plan" DL_CPU_IDS | tr ',' ' ')"
    DA_CPUS_LIST="$(dp_plan_value "$cpu_plan" DA_CPU_IDS | tr ',' ' ')"

    _apply_cpu_affinity_vm() {
      local vm="$1"
      local cpus_list="$2"

      if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
        return 0
      fi
      [[ -n "${cpus_list}" ]] || return 0

      # Maximum vCPU count (designed as DL=42, DA=46, but check based on actual XML)
      local max_vcpus
      max_vcpus="$(virsh vcpucount "${vm}" --maximum --config 2>/dev/null || echo 0)"

      if [[ "${max_vcpus}" -eq 0 ]]; then
        log "[WARN] ${vm}: Unable to determine vCPU count → skipping CPU Affinity"
        return 0
      fi

      # Convert cpus_list to array
      local arr=()
      for c in ${cpus_list}; do
        arr+=("${c}")
      done

      if [[ "${#arr[@]}" -lt "${max_vcpus}" ]]; then
        log "[WARN] ${vm}: Specified CPU list count(${#arr[@]}) is less than maximum vCPU(${max_vcpus})."
        max_vcpus="${#arr[@]}"
      fi

      local i
      for (( i=0; i<max_vcpus; i++ )); do
        local pcpu="${arr[$i]}"
        if [[ "${_DRY}" -eq 1 ]]; then
          log "[DRY-RUN] virsh vcpupin ${vm} ${i} ${pcpu} --config"
        else
          if virsh vcpupin "${vm}" "${i}" "${pcpu}" --config >/dev/null 2>&1; then
            log "[STEP 12 Bridge] ${vm}: vCPU ${i} -> pCPU ${pcpu} pin (--config) completed"
          else
            log "[ERROR] vCPU pin failed: ${vm}"
            return 1
          fi
        fi
      done
    }

    _apply_cpu_affinity_vm "${DL_VM}" "${DL_CPUS_LIST}" || return 1
    _apply_cpu_affinity_vm "${DA_VM}" "${DA_CPUS_LIST}" || return 1
  fi

  ###########################################################################
  # 5. NUMA memory interleave (virsh numatune --config)
  ###########################################################################
  _apply_numatune_vm() {
    local vm="$1"
    if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
      return 0
    fi

    if [[ "${_DRY}" -eq 1 ]]; then
      log "[DRY-RUN] virsh numatune ${vm} --mode interleave --nodeset 0-1 --config"
    else
      if virsh numatune "${vm}" --mode interleave --nodeset 0-1 --config >/dev/null 2>&1; then
        log "[STEP 12 Bridge] ${vm}: numatune mode=interleave nodeset=0-1 (--config) applied"
      else
        log "[ERROR] NUMA configuration failed: ${vm}"
        return 1
      fi
    fi
  }

  _apply_numatune_vm "${DL_VM}" || return 1
  _apply_numatune_vm "${DA_VM}" || return 1

  ###########################################################################
  # 6. DL data disk (LV) attach (vg_dl/lv_dl → vdb, --config)
  ###########################################################################
  local DATA_LV="/dev/mapper/vg_dl-lv_dl"

  # Helper: extract the full <disk>...</disk> XML block that contains target dev='vdb'
  # NOTE: In libvirt XML, <source ...> often appears BEFORE <target ...>,
  # so parsing with `grep -A ... "target dev='vdb'"` is unreliable.
  # Args:
  #   $1: vm name
  #   $2: 0=live XML, 1=inactive XML
  get_vdb_disk_block() {
    local vm_name="$1"
    local inactive="${2:-0}"
    if [[ -z "${vm_name}" ]]; then
      return 1
    fi

    local dump_cmd=(virsh dumpxml "${vm_name}")
    if [[ "${inactive}" -eq 1 ]]; then
      dump_cmd+=(--inactive)
    fi

    "${dump_cmd[@]}" 2>/dev/null | awk '
      BEGIN { in_disk=0; buf="" }
      /<disk[ >]/ { in_disk=1; buf=$0 ORS; next }
      in_disk {
        buf = buf $0 ORS
        if ($0 ~ /<\/disk>/) {
          if (buf ~ /<target[[:space:]]+dev=.vdb./) { print buf; exit }
          in_disk=0; buf=""
        }
      }
    '
  }

  if [[ -e "${DATA_LV}" ]]; then
    if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
      if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] virsh attach-disk ${DL_VM} ${DATA_LV} vdb --config"
      else
        if [[ -n "$(get_vdb_disk_block "${DL_VM}" 0 || true)" ]]; then
          log "[STEP 12 Bridge] ${DL_VM} vdb already exists → skipping data disk attach"
        else
          if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
            log "[STEP 12 Bridge] ${DL_VM} data disk(${DATA_LV}) attached as vdb (--config) completed"
          else
            log "[ERROR] DL data disk attach failed"
            return 1
          fi
        fi
      fi
    else
      log "[STEP 12 Bridge] ${DL_VM} VM not found → skipping DL data disk attach"
    fi
  else
    log "[STEP 12 Bridge] ${DATA_LV} does not exist; skipping DL data disk attach."
  fi

  ###########################################################################
  # 7. DL/DA VM restart
  ###########################################################################
  ensure_vm_bridges_ready() {
    local vm_name="$1"
    local bridges
    if ! virsh dominfo "${vm_name}" >/dev/null 2>&1; then
      return 0
    fi
    bridges="$(virsh dumpxml "${vm_name}" --inactive 2>/dev/null | grep -o "bridge='[^']*'" | cut -d"'" -f2 | sort -u || true)"
    if [[ -z "${bridges}" ]]; then
      return 0
    fi
    local br
    for br in ${bridges}; do
      if ! ip link show dev "${br}" >/dev/null 2>&1; then
        log "[STEP 12 Bridge] Bridge ${br} required by ${vm_name} but missing; creating it"
        ensure_bridge_up_no_carrier_ok "${br}" "" || return 1
      fi
    done
    return 0
  }

  ensure_vm_bridges_ready "${DL_VM}" || return 1
  ensure_vm_bridges_ready "${DA_VM}" || return 1

  for vm in "${DL_VM}" "${DA_VM}"; do
    if virsh dominfo "${vm}" >/dev/null 2>&1; then
      log "[STEP 12 Bridge] ${vm} start request"
      (( _DRY )) || virsh start "${vm}" || return 1
    fi
  done

  # Wait 5 seconds after VM start
  if [[ "${_DRY}" -eq 0 ]]; then
    log "[STEP 12 Bridge] Waiting 5 seconds after DL/DA VM start (vCPU state stabilization)"
    sleep 5
  fi

  ###########################################################################
  dp_verify_step12 "$DL_VM" "$DA_VM" BRIDGE "${CLUSTER_BRIDGE_NAME:-br-cluster}" || return 1
  if [[ "${DP_VERSION:-}" == 6.2.1 && "${_DRY}" == 0 ]]; then
    kt621_verify_running "$DL_VM" "$DA_VM" || return 1
  fi

  # 8. Basic verification results
  ###########################################################################
  local result_file="/tmp/step12_bridge_result.txt"
  rm -f "${result_file}"

  if [[ "${_DRY}" -eq 1 ]]; then
    {
      echo "===== DRY-RUN MODE: Simulation Results ====="
      echo
      echo "📊 SIMULATED OPERATIONS:"
      echo "  • Bridge interface attach to ${DL_VM} and ${DA_VM}"
      echo "  • CPU Affinity configuration"
      echo "  • NUMA memory interleave configuration"
      echo "  • DL data disk attach (if applicable)"
      echo
      echo "ℹ️  In real execution mode, the following would occur:"
      echo "  1. Bridge ${bridge_name} would be attached to ${DL_VM} and ${DA_VM}"
      echo "  2. CPU pinning would be applied"
      echo "  3. NUMA configuration would be applied"
      echo "  4. Data disk would be attached to ${DL_VM} (if available)"
      echo
      echo "📋 EXPECTED CONFIGURATION:"
      echo "  • Bridge: ${bridge_name}"
      echo "  • DL VM: ${DL_VM}"
      echo "  • DA VM: ${DA_VM}"
    } > "${result_file}"
  else
    {
      echo "===== DL vcpuinfo (${DL_VM}) ====="
      if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
        virsh vcpuinfo "${DL_VM}" 2>&1
      else
        echo "VM ${DL_VM} not found"
      fi
      echo
      echo "===== DA vcpuinfo (${DA_VM}) ====="
      if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
        virsh vcpuinfo "${DA_VM}" 2>&1
      else
        echo "VM ${DA_VM} not found"
      fi
      echo
      echo "===== DL bridge interface (${DL_VM}) ====="
      if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
        virsh dumpxml "${DL_VM}" | grep -A 5 "source bridge='${bridge_name}'" || echo "Bridge ${bridge_name} not found in XML"
      else
        echo "VM ${DL_VM} not found"
      fi
      echo
      echo "===== DA bridge interface (${DA_VM}) ====="
      if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
        virsh dumpxml "${DA_VM}" | grep -A 5 "source bridge='${bridge_name}'" || echo "Bridge ${bridge_name} not found in XML"
      else
        echo "VM ${DA_VM} not found"
      fi
    } > "${result_file}"
  fi

  # Execution completion message box
  local completion_msg
  if [[ "${_DRY}" -eq 1 ]]; then
    completion_msg="STEP 12: Bridge Attach + CPU Affinity Configuration (DRY RUN) Completed

✅ Simulation Summary:
  • Bridge interface (${bridge_name}) attach simulation for ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration simulation
  • NUMA memory interleave configuration simulation
  • DL data disk attach simulation (if applicable)
  • CD-ROM removal simulation

⚠️  DRY RUN MODE: No actual changes were made.

📋 What Would Have Been Applied:
  • Bridge interface (${bridge_name}) would be attached to VMs
  • CPU pinning would be configured
  • NUMA memory interleave would be applied
  • Data disk would be attached to ${DL_VM} (if available)
  • CD-ROM devices would be removed

💡 Next Steps:
  Set DRY_RUN=0 and rerun STEP 12 to apply actual configurations.
  Detailed simulation results are available in the log."
  else
    completion_msg="STEP 12: Bridge Attach + CPU Affinity Configuration Completed

✅ Configuration Summary:
  • Bridge interface (${bridge_name}) attached to ${DL_VM} and ${DA_VM}
  • CPU Affinity (CPU pinning) configured
  • NUMA memory interleave applied
  • DL data disk attached (if applicable)
  • CD-ROM devices removed

✅ VMs Status:
  • ${DL_VM} and ${DA_VM} have been restarted with new configurations
  • All bridge and CPU affinity settings are now active

📋 Verification:
  • Check VM CPU pinning: virsh vcpuinfo ${DL_VM}
  • Check bridge interface: virsh dumpxml ${DL_VM} | grep '${bridge_name}'
  • Check NUMA configuration: virsh numatune ${DL_VM}
  • Verify data disk: virsh dumpxml ${DL_VM} | awk '/<disk[ >]/{d=1;b=$0 ORS;next} d{b=b $0 ORS; if($0~/<\\\/disk>/){ if(b~/<target[[:space:]]+dev=.vdb./){print b; exit} d=0;b=\"\"}}'

💡 Note:
  Detailed verification results are shown below.
  VMs are ready for use with bridge interface and CPU affinity enabled."
  fi

  # Calculate dialog size dynamically
  local dialog_dims
  dialog_dims=$(calc_dialog_size 22 90)
  local dialog_height dialog_width
  read -r dialog_height dialog_width <<< "${dialog_dims}"

  whiptail_msgbox "STEP 12 - Configuration Complete" "${completion_msg}" "${dialog_height}" "${dialog_width}"

  if [[ "${_DRY}" -eq 1 ]]; then
    # Read result file content and display in message box
    local dry_run_content
    if [[ -f "${result_file}" ]]; then
      dry_run_content=$(cat "${result_file}")
      # Calculate dialog size dynamically
      local dry_dialog_dims
      dry_dialog_dims=$(calc_dialog_size 20 90)
      local dry_dialog_height dry_dialog_width
      read -r dry_dialog_height dry_dialog_width <<< "${dry_dialog_dims}"
      whiptail_msgbox "STEP 12 – Bridge Attach / CPU Affinity / DL data LV (DRY-RUN)" "${dry_run_content}" "${dry_dialog_height}" "${dry_dialog_width}"
    fi
  else
    show_textbox "STEP 12 – Bridge Attach / CPU Affinity / DL data LV verification results (v621)" "${result_file}" || true
  fi

  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 12. Bridge Attach + CPU Affinity + CD-ROM removal + DL data LV (v621) ====="
  echo
}

step_12_sriov_cpu_affinity_v621() {
  local STEP_ID="12_sriov_cpu_affinity"

  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 12. SR-IOV + CPU Affinity + CD-ROM removal + DL data LV (v621) ====="

  # Load config
  if type load_config >/dev/null 2>&1; then
    load_config
  fi

  local _DRY="${DRY_RUN:-0}"
  local _STEP12_DP_VERSION="${DP_VERSION:-}"
  _STEP12_DP_VERSION="$(echo "${_STEP12_DP_VERSION}" | tr -d '"' | xargs)"
  local APPLY_LEGACY_UEFI_WORKAROUND=0
  if [[ -n "${_STEP12_DP_VERSION}" ]] && version_ge "${_STEP12_DP_VERSION}" "6.3.0" && version_lt "${_STEP12_DP_VERSION}" "6.5.0"; then
    APPLY_LEGACY_UEFI_WORKAROUND=1
  fi

  # Auto-detect VM names: if DL_HOSTNAME/DA_HOSTNAME not set, look in virsh list
  local DL_VM="${DL_HOSTNAME:-}"
  local DA_VM="${DA_HOSTNAME:-}"

  # Auto-detect DL_VM
  if [[ -z "${DL_VM}" ]]; then
    log "[STEP 12] DL_HOSTNAME not set, auto-detecting DL VM from virsh list"
    DL_VM=$(virsh list --all --name 2>/dev/null | grep -E "^dl-" | head -n1 || echo "")
    if [[ -n "${DL_VM}" ]]; then
      log "[STEP 12] Auto-detected DL VM: ${DL_VM}"
    else
      DL_VM="dl-master"
      log "[STEP 12] No DL VM found, using default: ${DL_VM}"
    fi
  fi

  # Auto-detect DA_VM
  if [[ -z "${DA_VM}" ]]; then
    log "[STEP 12] DA_HOSTNAME not set, auto-detecting DA VM from virsh list"
    DA_VM=$(virsh list --all --name 2>/dev/null | grep -E "^da-" | head -n1 || echo "")
    if [[ -n "${DA_VM}" ]]; then
      log "[STEP 12] Auto-detected DA VM: ${DA_VM}"
    else
      DA_VM="da-master"
      log "[STEP 12] No DA VM found, using default: ${DA_VM}"
    fi
  fi

  dp_step12_preflight "$DL_VM" "$DA_VM" "${CLUSTER_NIC_TYPE:-BRIDGE}" /sys allow-empty || return 1
  local cpu_plan
  cpu_plan=$(dp_step12_cpu_plan "$DL_VM" "$DA_VM") || { log '[ERROR] VM CPU topology is invalid.'; return 1; }
  if [[ "${_DRY}" == 0 ]]; then
    [[ -b /dev/mapper/vg_dl-lv_dl ]] || { log '[ERROR] DL data LV is missing.'; return 1; }
    virsh dominfo "$DL_VM" >/dev/null 2>&1 || return 1
    virsh dominfo "$DA_VM" >/dev/null 2>&1 || return 1
  fi
  # Execution start confirmation
  local start_msg
  if [[ "${_DRY}" -eq 1 ]]; then
    start_msg="STEP 12: SR-IOV + CPU Affinity Configuration (DRY RUN)

This will simulate the following operations:
  • SR-IOV VF PCI passthrough to ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration (CPU pinning)
  • NUMA memory interleave configuration
  • DL data disk attach (if applicable)
  • CD-ROM removal

⚠️  DRY RUN MODE: No actual changes will be made.

Do you want to continue?"
  else
    start_msg="STEP 12: SR-IOV + CPU Affinity Configuration

This will perform the following operations:
  • Attach SR-IOV VF PCI devices to ${DL_VM} and ${DA_VM}
  • Configure CPU pinning (CPU Affinity)
  • Apply NUMA memory interleave configuration
  • Attach DL data disk (if applicable)
  • Remove CD-ROM devices

⚠️  IMPORTANT: VMs will be shut down during this process.

Do you want to continue?"
  fi

  # Calculate dialog size dynamically
  local dialog_dims
  dialog_dims=$(calc_dialog_size 18 85)
  local dialog_height dialog_width
  read -r dialog_height dialog_width <<< "${dialog_dims}"
  local centered_msg
  centered_msg=$(center_message "${start_msg}")

  if ! whiptail --title "STEP 12 Execution Confirmation" \
                --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
  then
    log "User canceled STEP 12 execution."
    return 2
  fi

  if [[ "${_DRY}" == 0 && "${CLUSTER_NIC_TYPE:-BRIDGE}" == SRIOV ]]; then
    dp_cluster_prepare_vfs || { whiptail_msgbox "STEP 12 - SR-IOV" "VF initialization failed. Check the cluster PF state and kernel log." 12 75; return 1; }
    dp_step12_preflight "$DL_VM" "$DA_VM" SRIOV || return 1
    dp_cluster_persist_vfs || return 1
    dp_cluster_clean_early_vf_rules || return 1
  fi

  if [[ "${_STEP12_DP_VERSION}" == 6.2.1 && "${_DRY}" == 0 ]]; then
    kt621_uefi_stage "$DL_VM" "$DA_VM" 0 || return 1
    kt621_video_stage "$DL_VM" "$DA_VM" || return 1
  fi

  # =========================================================================
  # [Moved from Step 10/11] UEFI/XML conversion and partition expansion logic (modified version)
  # =========================================================================
  if [[ "${APPLY_LEGACY_UEFI_WORKAROUND}" -eq 1 && "${_DRY}" -eq 0 ]]; then
    log "[STEP 12] Performing 6.3/6.4 compatibility UEFI/XML conversion before SR-IOV/CPU settings"

    # -----------------------------------------------------------------
    # [Important] Force load memory values from config file (fixes 186GB issue)
    # -----------------------------------------------------------------
    if [[ -f "${CONFIG_FILE}" ]]; then
      # Read DL_MEMORY_GB value directly from config file
      local cfg_dl_mem
      cfg_dl_mem=$(grep "^DL_MEMORY_GB=" "${CONFIG_FILE}" | cut -d'=' -f2 | tr -d '"')

      # Overwrite if value exists
      if [[ -n "${cfg_dl_mem}" ]]; then
        DL_MEMORY_GB="${cfg_dl_mem}"
      fi

      # Process DA_MEMORY_GB the same way
      local cfg_da_mem
      cfg_da_mem=$(grep "^DA_MEMORY_GB=" "${CONFIG_FILE}" | cut -d'=' -f2 | tr -d '"')
      if [[ -n "${cfg_da_mem}" ]]; then
        DA_MEMORY_GB="${cfg_da_mem}"
      fi
    fi

    # ------------------------------------------
    # 1) DL-master conversion
    # ------------------------------------------
    if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
      log "[STEP 12] ${DL_VM} :: Starting UEFI conversion and Raw disk processing"

      # Reset DL variables
      local dl_install_dir="${DL_INSTALL_DIR:-/stellar/dl}"
      local dl_bridge="${DL_BRIDGE:-virbr0}"
      local dl_vcpus="${DL_VCPUS:-42}"

      # [Modified] Default value changed to 136 & unified variable name to prevent typos
      # Use DL_MEMORY_GB read from config file if available, otherwise use 136
      local dl_mem_gb="${DL_MEMORY_GB:-136}"

      log "[STEP 12] DL-master memory value to apply: ${dl_mem_gb} GB"

      # Calculate KiB (use variable name dl_mem_gb correctly here)
      local dl_mem_kib=$(( dl_mem_gb * 1024 * 1024 ))

      # Default path assumption
      local dl_raw_disk="${dl_install_dir}/images/${DL_VM}/${DL_VM}.raw"

      # Call common patch function
      apply_pdf_xml_patch "${DL_VM}" "${dl_mem_kib}" "${dl_vcpus}" "${dl_bridge}" "${dl_raw_disk}"
    else
      log "[WARN] ${DL_VM} does not exist, skipping UEFI conversion."
    fi

    # ------------------------------------------
    # 2) DA-master conversion
    # ------------------------------------------
    if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
      log "[STEP 12] ${DA_VM} :: Starting UEFI conversion and Raw disk processing"

      # Reset DA variables
      local da_install_dir="${DA_INSTALL_DIR:-/stellar/da}"
      local da_bridge="${DA_BRIDGE:-virbr0}"
      local da_vcpus="${DA_VCPUS:-46}"

      # [Modified] Keep default value at 156
      local da_mem_gb="${DA_MEMORY_GB:-156}"

      log "[STEP 12] DA-master memory value to apply: ${da_mem_gb} GB"

      local da_mem_kib=$(( da_mem_gb * 1024 * 1024 ))
      local da_raw_disk="${da_install_dir}/images/${DA_VM}/${DA_VM}.raw"

      # Call common patch function
      apply_pdf_xml_patch "${DA_VM}" "${da_mem_kib}" "${da_vcpus}" "${da_bridge}" "${da_raw_disk}"
    else
      log "[WARN] ${DA_VM} does not exist, skipping UEFI conversion."
    fi

    log "[STEP 12] UEFI XML conversion complete. Now adding SR-IOV and CPU Affinity settings."
  elif [[ "${APPLY_LEGACY_UEFI_WORKAROUND}" -eq 1 ]]; then
    log "[DRY-RUN] Simulating 6.3/6.4 UEFI XML conversion and Raw conversion process in Step 12."
  else
    log "[STEP 12] DP ${_STEP12_DP_VERSION}: skipping legacy UEFI/XML regeneration; preserving deploy-script VM definition."
  fi
  # =========================================================================

  ###########################################################################
  # Seed ISO guarantee (ensure seed.iso exists if XML references it)
  ###########################################################################
  ensure_seed_iso() {
    local vm="$1"
    local seed="/var/lib/libvirt/images/${vm}-seed.iso"

    # Check if VM exists
    if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
      return 0
    fi

    # Check if XML references seed iso
    if virsh dumpxml "${vm}" 2>/dev/null | grep -q "${vm}-seed.iso"; then
      # If seed iso file is missing, generate it
      if [[ ! -f "$seed" ]]; then
        log "[STEP 12] ${vm}: seed ISO missing -> re-generate via cloud-localds: ${seed}"

        # Ensure cloud-localds is available
        if ! command -v cloud-localds >/dev/null 2>&1; then
          if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] cloud-localds not found -> would install: cloud-image-utils"
          else
            log "[STEP 12] cloud-localds not found. Installing cloud-image-utils..."
            apt-get update -y >/dev/null 2>&1 || { log "[ERROR] apt-get update failed"; return 1; }
            apt-get install -y cloud-image-utils >/dev/null 2>&1 || { log "[ERROR] apt-get install cloud-image-utils failed"; return 1; }
            command -v cloud-localds >/dev/null 2>&1 || { log "[ERROR] cloud-localds still not found after install"; return 1; }
          fi
        fi

        if [[ "${_DRY}" -eq 1 ]]; then
          log "[DRY-RUN] cloud-localds ${seed} ${user_data} ${meta_data}"
        else
          local user_data="/tmp/user-data-${vm}"
          local meta_data="/tmp/meta-data-${vm}"

          echo "instance-id: ${vm}" > "${meta_data}"
          echo "local-hostname: ${vm}" >> "${meta_data}"

          cat > "${user_data}" <<'CLOUD'
#cloud-config
bootcmd:
  - [ growpart, /dev/vda, 1 ]
  - [ resize2fs, /dev/vda1 ]
CLOUD

          cloud-localds "${seed}" "${user_data}" "${meta_data}" >/dev/null 2>&1 || { log "[ERROR] ${vm}: cloud-localds failed (${seed})"; return 1; }
          [[ -f "$seed" ]] || { log "[ERROR] ${vm}: seed ISO still missing after generation (${seed})"; return 1; }
        fi
      else
        log "[STEP 12] ${vm}: seed ISO exists: ${seed}"
      fi
    fi
  }

  # Seed ISO regeneration belongs only to the 6.3/6.4 compatibility workaround.
  if [[ "${APPLY_LEGACY_UEFI_WORKAROUND}" -eq 1 && "${_DRY}" -eq 0 ]]; then
    ensure_seed_iso "${DL_VM}"
    ensure_seed_iso "${DA_VM}"
  fi

  ###########################################################################
  # CPU PINNING RULES (NUMA separation)
  # - DL: NUMA node0 (even cores) even numbers between 4~86 → 42 cores (4,6,...,86)
  # - DA: NUMA node1 (odd cores) odd numbers between 5~95 → 46 cores (5,7,...,95)
  ###########################################################################
  # Check NUMA node count - skip CPU list generation if only 1 NUMA node exists
  local numa_node_count
  numa_node_count=2 # NUMA 0 and 1 verified by dp_step12_cpu_plan

  if [[ -z "${numa_node_count}" ]] || [[ "${numa_node_count}" == "0" ]]; then
    # Fallback: try numactl if available
    if command -v numactl >/dev/null 2>&1; then
      numa_node_count=$(numactl --hardware 2>/dev/null | grep "available:" | awk '{print $2}' || echo "1")
    else
      numa_node_count="1"
    fi
  fi

  local DL_CPUS_LIST=""
  local DA_CPUS_LIST=""

  if [[ "${numa_node_count}" != "1" ]]; then
    local c
    DL_CPUS_LIST="$(dp_plan_value "$cpu_plan" DL_CPU_IDS | tr ',' ' ')"
    DA_CPUS_LIST="$(dp_plan_value "$cpu_plan" DA_CPU_IDS | tr ',' ' ')"

    log "[STEP 12] DL CPU LIST: ${DL_CPUS_LIST}"
    log "[STEP 12] DA CPU LIST: ${DA_CPUS_LIST}"
  else
    log "[STEP 12] System has only 1 NUMA node → skipping CPU list generation for CPU Affinity"
  fi

  ###########################################################################
  # Cluster Interface Type branching
  ###########################################################################
  local cluster_nic_type="${CLUSTER_NIC_TYPE:-BRIDGE}"

  if [[ "${cluster_nic_type}" == "BRIDGE" ]]; then
    log "[STEP 12] Cluster Interface Type: BRIDGE - Executing bridge attach only"
    step_12_bridge_attach_v621
    local v621_bridge_rc=$?
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 12. SR-IOV + CPU Affinity + CD-ROM removal + DL data LV (v621) ====="
    echo
    return ${v621_bridge_rc}
  elif [[ "${cluster_nic_type}" == "SRIOV" ]]; then
    log "[STEP 12] Cluster Interface Type: SRIOV - Executing SR-IOV VF passthrough"
    # Continue with existing SR-IOV logic below
  else
    log "[ERROR] Unknown CLUSTER_NIC_TYPE: ${cluster_nic_type}"
    return 1
    # Continue with existing SR-IOV logic below
  fi

  ###########################################################################
  # 1. SR-IOV VF PCI auto-detection
  ###########################################################################
  log "[STEP 12] Auto-detecting SR-IOV VF PCI devices"

  local vf_list
  vf_list="$(dp_cluster_vfs)" || vf_list=""

  if [[ -z "${vf_list}" ]]; then
    if [[ "${_DRY}" -eq 1 ]]; then
      log "[DRY-RUN] No SR-IOV VF found, but continuing in DRY_RUN mode"
      vf_list=$'0000:00:00.0\n0000:00:00.1'  # Use placeholder VFs for dry run
    else
      whiptail_msgbox "STEP 12 - SR-IOV" "Failed to detect SR-IOV VF PCI devices.\nPlease check STEP 03 or BIOS settings." 12 70
      log "[STEP 12] No SR-IOV VF found → aborting STEP"
      return 1
    fi
  fi

  log "[STEP 12] Detected VF list:\n${vf_list}"

  local DL_VF DA_VF
  DL_VF="$(echo "${vf_list}" | sed -n '1p')"
  DA_VF="$(echo "${vf_list}" | sed -n '2p')"

  if [[ -z "${DA_VF}" ]]; then
    log "[ERROR] Two VFs on the selected PF are required."
      return 1
  fi

  ###########################################################################
  # 2. DL/DA VM shutdown (wait until completely shut down)
  ###########################################################################
  log "[STEP 12] Requesting DL/DA VM shutdown"

  for vm in "${DL_VM}" "${DA_VM}"; do
    if virsh dominfo "${vm}" >/dev/null 2>&1; then
      local state
      state="$(virsh dominfo "${vm}" | awk -F': +' '/State/ {print $2}')"
      if [[ "${state}" != "shut off" ]]; then
        log "[STEP 12] Requesting shutdown of ${vm}"
        if [[ "${_DRY}" -eq 1 ]]; then
          log "[DRY-RUN] virsh shutdown ${vm}"
        else
          virsh shutdown "${vm}" || return 1
        fi
      else
        log "[STEP 12] ${vm} is already in shut off state"
      fi
    else
      log "[STEP 12] ${vm} VM not found → skipping shutdown"
    fi
  done

  local timeout=180
  local interval=5
  local elapsed=0

  while (( _DRY == 0 && elapsed < timeout )); do
    local all_off=1
    for vm in "${DL_VM}" "${DA_VM}"; do
      if virsh dominfo "${vm}" >/dev/null 2>&1; then
        local st
        st="$(virsh dominfo "${vm}" | awk -F': +' '/State/ {print $2}')"
        if [[ "${st}" != "shut off" ]]; then
          all_off=0
        fi
      fi
    done

    if (( all_off )); then
      log "[STEP 12] All DL/DA VMs are now in shut off state."
      break
    fi

    if (( elapsed == 60 || elapsed == 120 )); then
      for vm in "${DL_VM}" "${DA_VM}"; do
        [[ "$(LC_ALL=C virsh domstate "$vm")" == 'shut off' ]] || virsh shutdown "$vm" || return 1
      done
    fi
    sleep "${interval}"
    (( elapsed += interval ))
  done

  if (( elapsed >= timeout )); then
    log "[ERROR] VM shutdown timeout; no further configuration applied."
    return 1
  fi

  ###########################################################################
  # 3. CD-ROM removal (detach all CD-ROM devices, except seed ISO)
  ###########################################################################
  _list_non_seed_cdrom_targets() {
    local vm="$1"
    # Extract cdrom disk sections, exclude seed ISO (required for Cloud-Init)
    # Process each CD-ROM section: if it contains seed ISO, skip it
    virsh dumpxml "${vm}" --inactive 2>/dev/null \
      | grep -B 5 -A 10 -E "device=['\"]cdrom['\"]" \
      | awk '
        BEGIN { in_cdrom=0; is_seed=0; target_dev="" }
        /device=['\''"]cdrom['\''"]/ { in_cdrom=1; is_seed=0; target_dev="" }
        /<source.*-seed\.iso/ { is_seed=1 }
        /<target/ {
          if (match($0, /dev=['\''"]([^'\''"]*)['\''"]/, arr)) {
            target_dev=arr[1]
          }
        }
        /<\/disk>/ {
          if (in_cdrom && !is_seed && target_dev != "") {
            print target_dev
          }
          in_cdrom=0
          is_seed=0
          target_dev=""
        }
      ' | sort -u
  }

  _detach_all_cdroms_config() {
    local vm="$1"
    if [[ "${DP_VERSION:-}" == 6.2.1 ]]; then
      log "[KT621] Preserving original cloud-init cidata ISO for $vm"
      return 0
    fi
    [[ -n "${vm}" ]] || return 0
    virsh dominfo "${vm}" >/dev/null 2>&1 || return 0

    # Get only non-seed CD-ROM devices (seed ISO is required for Cloud-Init)
    local devs
    devs="$(_list_non_seed_cdrom_targets "${vm}" || true)"
    [[ -n "${devs}" ]] || return 0

    local dev
    while IFS= read -r dev; do
      [[ -n "${dev}" ]] || continue
      if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] virsh detach-disk ${vm} ${dev} --config"
      else
        virsh detach-disk "${vm}" "${dev}" --config >/dev/null 2>&1 || true
        log "[STEP 12] ${vm}: CD-ROM(${dev}) detach attempt completed (seed ISO preserved)"
      fi
    done <<< "${devs}"
  }

  _detach_all_cdroms_config "${DL_VM}"
  _detach_all_cdroms_config "${DA_VM}"

  ###########################################################################
  # 4. VF PCI hostdev attach (virsh attach-device --config)
  ###########################################################################
  _attach_vf_to_vm() {
    local vm="$1"
    local pci="$2"

    if [[ -z "${pci}" ]]; then
      return 0
    fi
    if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
      return 0
    fi

    local domain bus slot func

    # PCI format: DDDD:BB:SS.F  (e.g., 0000:8b:11.0)
    if [[ "${pci}" =~ ^([0-9a-fA-F]{4}):([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\.([0-7])$ ]]; then
      domain="${BASH_REMATCH[1]}"
      bus="${BASH_REMATCH[2]}"
      slot="${BASH_REMATCH[3]}"
      func="${BASH_REMATCH[4]}"
    # Also handle BB:SS.F format (e.g., 8b:11.0)
    elif [[ "${pci}" =~ ^([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\.([0-7])$ ]]; then
      domain="0000"
      bus="${BASH_REMATCH[1]}"
      slot="${BASH_REMATCH[2]}"
      func="${BASH_REMATCH[3]}"
    else
      log "[ERROR] ${vm}: Unsupported PCI address format: ${pci}"
      return 1
    fi

    local d="0x${domain}"
    local b="0x${bus}"
    local s="0x${slot}"
    local f="0x${func}"

    local tmp_xml="/tmp/${vm}_vf.xml"
    cat > "${tmp_xml}" <<EOF
<hostdev mode='subsystem' type='pci' managed='yes'>
  <driver name='vfio'/>
  <source>
    <address domain='${d}' bus='${b}' slot='${s}' function='${f}'/>
  </source>
</hostdev>
EOF

    if [[ "${_DRY}" -eq 1 ]]; then
      log "[DRY-RUN] virsh attach-device ${vm} ${tmp_xml} --config"
    else
      local out
      if ! out="$(virsh attach-device "${vm}" "${tmp_xml}" --config 2>&1)"; then
        if echo "${out}" | grep -q "already in the domain configuration"; then
          log "[STEP 12] ${vm}: VF PCI(${pci}) already attached → skipping"
        else
          log "[ERROR] ${vm}: virsh attach-device failed (PCI=${pci})"
          log "[ERROR] virsh message:"
          while IFS= read -r line; do
            log "  ${line}"
          done <<< "${out}"
        fi
      else
        log "[STEP 12] ${vm}: VF PCI(${pci}) hostdev attach (--config) completed"
      fi
    fi
  }

  _attach_vf_to_vm "${DL_VM}" "${DL_VF}" || return 1
  _attach_vf_to_vm "${DA_VM}" "${DA_VF}" || return 1

  ###########################################################################
  # 5. CPU Affinity (virsh vcpupin --config)
  ###########################################################################
  # Check NUMA node count - skip CPU Affinity if only 1 NUMA node exists
  local numa_node_count
  numa_node_count=2 # NUMA 0 and 1 verified by dp_step12_cpu_plan

  if [[ -z "${numa_node_count}" ]] || [[ "${numa_node_count}" == "0" ]]; then
    # Fallback: try numactl if available
    if command -v numactl >/dev/null 2>&1; then
      numa_node_count=$(numactl --hardware 2>/dev/null | grep "available:" | awk '{print $2}' || echo "1")
    else
      numa_node_count="1"
    fi
  fi

  if [[ "${numa_node_count}" == "1" ]]; then
    log "[STEP 12] System has only 1 NUMA node → skipping CPU Affinity configuration"
  else
    _apply_cpu_affinity_vm() {
      local vm="$1"
      local cpus_list="$2"

      if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
        return 0
      fi
      [[ -n "${cpus_list}" ]] || return 0

      # Maximum vCPU count (designed as DL=42, DA=46, but check based on actual XML)
      local max_vcpus
      max_vcpus="$(virsh vcpucount "${vm}" --maximum --config 2>/dev/null || echo 0)"

      if [[ "${max_vcpus}" -eq 0 ]]; then
        log "[WARN] ${vm}: Unable to determine vCPU count → skipping CPU Affinity"
        return 0
      fi

      # Convert cpus_list to array
      local arr=()
      local c
      for c in ${cpus_list}; do
        arr+=("${c}")
      done

      if [[ "${#arr[@]}" -lt "${max_vcpus}" ]]; then
        log "[WARN] ${vm}: Specified CPU list count(${#arr[@]}) is less than maximum vCPU(${max_vcpus})."
        max_vcpus="${#arr[@]}"
      fi

      local i
      for (( i=0; i<max_vcpus; i++ )); do
        local pcpu="${arr[$i]}"
        if [[ "${_DRY}" -eq 1 ]]; then
          log "[DRY-RUN] virsh vcpupin ${vm} ${i} ${pcpu} --config"
        else
          if virsh vcpupin "${vm}" "${i}" "${pcpu}" --config >/dev/null 2>&1; then
            log "[STEP 12] ${vm}: vCPU ${i} -> pCPU ${pcpu} pin (--config) completed"
          else
            log "[ERROR] vCPU pin failed: ${vm}"
            return 1
          fi
        fi
      done
    }

    _apply_cpu_affinity_vm "${DL_VM}" "${DL_CPUS_LIST}" || return 1
    _apply_cpu_affinity_vm "${DA_VM}" "${DA_CPUS_LIST}" || return 1
  fi

  ###########################################################################
  # 6. NUMA memory interleave (virsh numatune --config)
  ###########################################################################
  _apply_numatune_vm() {
    local vm="$1"
    if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
      return 0
    fi

    if [[ "${_DRY}" -eq 1 ]]; then
      log "[DRY-RUN] virsh numatune ${vm} --mode interleave --nodeset 0-1 --config"
    else
      if virsh numatune "${vm}" --mode interleave --nodeset 0-1 --config >/dev/null 2>&1; then
        log "[STEP 12] ${vm}: numatune mode=interleave nodeset=0-1 (--config) applied"
      else
        log "[ERROR] NUMA configuration failed: ${vm}"
        return 1
      fi
    fi
  }

  _apply_numatune_vm "${DL_VM}" || return 1
  _apply_numatune_vm "${DA_VM}" || return 1

  ###########################################################################
  # 7. DL data disk (LV) attach (vg_dl/lv_dl → vdb, --config)
  ###########################################################################
  local DATA_LV="/dev/mapper/vg_dl-lv_dl"

  # Helper: extract the full <disk>...</disk> XML block that contains target dev='vdb'
  # NOTE: In libvirt XML, <source ...> often appears BEFORE <target ...>,
  # so parsing with `grep -A ... "target dev='vdb'"` is unreliable.
  # Args:
  #   $1: vm name
  #   $2: 0=live XML, 1=inactive XML
  get_vdb_disk_block() {
    local vm_name="$1"
    local inactive="${2:-0}"
    if [[ -z "${vm_name}" ]]; then
      return 1
    fi

    local dump_cmd=(virsh dumpxml "${vm_name}")
    if [[ "${inactive}" -eq 1 ]]; then
      dump_cmd+=(--inactive)
    fi

    "${dump_cmd[@]}" 2>/dev/null | awk '
      BEGIN { in_disk=0; buf="" }
      /<disk[ >]/ { in_disk=1; buf=$0 ORS; next }
      in_disk {
        buf = buf $0 ORS
        if ($0 ~ /<\/disk>/) {
          if (buf ~ /<target[[:space:]]+dev=.vdb./) { print buf; exit }
          in_disk=0; buf=""
        }
      }
    '
  }

  if [[ -e "${DATA_LV}" ]]; then
    if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
      if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] virsh attach-disk ${DL_VM} ${DATA_LV} vdb --config"
      else
        if [[ -n "$(get_vdb_disk_block "${DL_VM}" 0 || true)" ]]; then
          log "[STEP 12] ${DL_VM} vdb already exists → skipping data disk attach"
        else
          if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
            log "[STEP 12] ${DL_VM} data disk(${DATA_LV}) attached as vdb (--config) completed"
          else
            log "[ERROR] DL data disk attach failed"
            return 1
          fi
        fi
      fi
    else
      log "[STEP 12] ${DL_VM} VM not found → skipping DL data disk attach"
    fi
  else
    log "[STEP 12] ${DATA_LV} does not exist; skipping DL data disk attach."
  fi

  ###########################################################################
  # 8. DL/DA VM restart
  ###########################################################################
  for vm in "${DL_VM}" "${DA_VM}"; do
    if virsh dominfo "${vm}" >/dev/null 2>&1; then
      log "[STEP 12] ${vm} start request"
      (( _DRY )) || virsh start "${vm}" || return 1
    fi
  done

  # Wait 5 seconds after VM start
  if [[ "${_DRY}" -eq 0 ]]; then
    log "[STEP 12] Waiting 5 seconds after DL/DA VM start (vCPU state stabilization)"
    sleep 5
  fi

  ###########################################################################
  dp_verify_step12 "$DL_VM" "$DA_VM" SRIOV "${CLUSTER_BRIDGE_NAME:-br-cluster}" || return 1
  if [[ "${DP_VERSION:-}" == 6.2.1 && "${_DRY}" == 0 ]]; then
    kt621_verify_running "$DL_VM" "$DA_VM" || return 1
  fi

  # 9. Basic verification results
  ###########################################################################
  local result_file="/tmp/step12_result.txt"
  rm -f "${result_file}"

  if [[ "${_DRY}" -eq 1 ]]; then
    {
      echo "===== DRY-RUN MODE: Simulation Results ====="
      echo
      echo "📊 SIMULATED OPERATIONS:"
      echo "  • SR-IOV VF PCI passthrough to ${DL_VM} and ${DA_VM}"
      echo "  • CPU Affinity configuration"
      echo "  • NUMA memory interleave configuration"
      echo "  • DL data disk attach (if applicable)"
      echo
      echo "ℹ️  In real execution mode, the following would occur:"
      echo "  1. SR-IOV VF PCI devices would be attached to ${DL_VM} and ${DA_VM}"
      echo "  2. CPU pinning would be applied"
      echo "  3. NUMA configuration would be applied"
      echo "  4. Data disk would be attached to ${DL_VM} (if available)"
      echo
      echo "📋 EXPECTED CONFIGURATION:"
      echo "  • DL VM: ${DL_VM}"
      echo "  • DA VM: ${DA_VM}"
      if [[ -n "${DL_VF:-}" ]]; then
        echo "  • DL VF PCI: ${DL_VF}"
      fi
      if [[ -n "${DA_VF:-}" ]]; then
        echo "  • DA VF PCI: ${DA_VF}"
      fi
    } > "${result_file}"
  else
    {
      echo "===== DL vcpuinfo (${DL_VM}) ====="
      if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
        virsh vcpuinfo "${DL_VM}" 2>&1
      else
        echo "VM ${DL_VM} not found"
      fi
      echo

      echo "===== DA vcpuinfo (${DA_VM}) ====="
      if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
        virsh vcpuinfo "${DA_VM}" 2>&1
      else
        echo "VM ${DA_VM} not found"
      fi
      echo

      echo "===== DL XML (cputune / numatune / hostdev / vdb) ====="
      if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
        virsh dumpxml "${DL_VM}" 2>/dev/null | \
          grep -E 'cputune|numatune|hostdev' || true
        get_vdb_disk_block "${DL_VM}" 0 2>/dev/null || true
      else
        echo "VM ${DL_VM} not found"
      fi
      echo

      echo "===== DA XML (cputune / numatune / hostdev) ====="
      if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
        virsh dumpxml "${DA_VM}" 2>/dev/null | \
          grep -E 'cputune|numatune|hostdev' || true
      else
        echo "VM ${DA_VM} not found"
      fi
      echo
    } > "${result_file}"
  fi

  # Execution completion message box
  local completion_msg
  if [[ "${_DRY}" -eq 1 ]]; then
    completion_msg="STEP 12: SR-IOV + CPU Affinity Configuration (DRY RUN) Completed

✅ Simulation Summary:
  • SR-IOV VF PCI passthrough simulation for ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration simulation
  • NUMA memory interleave configuration simulation
  • DL data disk attach simulation (if applicable)
  • CD-ROM removal simulation

⚠️  DRY RUN MODE: No actual changes were made.

📋 What Would Have Been Applied:
  • SR-IOV VF PCI devices would be attached to VMs
  • CPU pinning would be configured
  • NUMA memory interleave would be applied
  • Data disk would be attached to ${DL_VM} (if available)
  • CD-ROM devices would be removed

💡 Next Steps:
  Set DRY_RUN=0 and rerun STEP 12 to apply actual configurations.
  Detailed simulation results are available in the log."
  else
    completion_msg="STEP 12: SR-IOV + CPU Affinity Configuration Completed

✅ Configuration Summary:
  • SR-IOV VF PCI passthrough applied to ${DL_VM} and ${DA_VM}
  • CPU Affinity (CPU pinning) configured
  • NUMA memory interleave applied
  • DL data disk attached (if applicable)
  • CD-ROM devices removed

✅ VMs Status:
  • ${DL_VM} and ${DA_VM} have been restarted with new configurations
  • All SR-IOV and CPU affinity settings are now active

📋 Verification:
  • Check VM CPU pinning: virsh vcpuinfo ${DL_VM}
  • Check SR-IOV devices: virsh dumpxml ${DL_VM} | grep hostdev
  • Check NUMA configuration: virsh numatune ${DL_VM}
  • Verify data disk: virsh dumpxml ${DL_VM} | awk '/<disk[ >]/{d=1;b=$0 ORS;next} d{b=b $0 ORS; if($0~/<\\\/disk>/){ if(b~/<target[[:space:]]+dev=.vdb./){print b; exit} d=0;b=\"\"}}'

💡 Note:
  Detailed verification results are shown below.
  VMs are ready for use with SR-IOV and CPU affinity enabled."
  fi

  # Calculate dialog size dynamically
  local dialog_dims
  dialog_dims=$(calc_dialog_size 22 90)
  local dialog_height dialog_width
  read -r dialog_height dialog_width <<< "${dialog_dims}"

  whiptail_msgbox "STEP 12 - Configuration Complete" "${completion_msg}" "${dialog_height}" "${dialog_width}"

  if [[ "${_DRY}" -eq 1 ]]; then
    # Read result file content and display in message box
    local dry_run_content
    if [[ -f "${result_file}" ]]; then
      dry_run_content=$(cat "${result_file}")
      # Calculate dialog size dynamically
      local dry_dialog_dims
      dry_dialog_dims=$(calc_dialog_size 20 90)
      local dry_dialog_height dry_dialog_width
      read -r dry_dialog_height dry_dialog_width <<< "${dry_dialog_dims}"
      whiptail_msgbox "STEP 12 – SR-IOV / CPU Affinity / DL data LV (DRY-RUN)" "${dry_run_content}" "${dry_dialog_height}" "${dry_dialog_width}"
    fi
  else
    show_textbox "STEP 12 – SR-IOV / CPU Affinity / DL data LV verification results (v621)" "${result_file}" || true
  fi

  ###########################################################################
  # 10. STEP completion marking
  ###########################################################################
  if type mark_step_done >/dev/null 2>&1; then
    mark_step_done "${STEP_ID}"
  fi

  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 12. SR-IOV + CPU Affinity + CD-ROM removal + DL data LV (v621) ====="
  echo
}


step_09_dp_download() {
  log "[STEP 09] Download DP deploy script and image (version-dependent deploy script + qcow2)"
  load_config
  local tmp_info="/tmp/xdr_step09_info.txt"

  #######################################
  # 0) Check configuration values
  #######################################
  local ver="${DP_VERSION:-}"

  # DP_VERSION gate:
  #   - <= 6.2.0      : keep existing legacy DP-Installer logic unchanged
  #   - 6.2.1 ~ 6.4.x: use compatibility Step 09 path
  #   - >= 6.5.0      : same versioned path, with official Ubuntu 24.04 deploy artifacts
  if [[ -n "${ver}" ]] && version_ge "${ver}" "6.2.1"; then
    step_09_dp_download_v621
    return
  fi

  local acps_user="${ACPS_USERNAME:-}"
  local acps_pass="${ACPS_PASSWORD:-}"
  local acps_url="${ACPS_BASE_URL:-https://acps.stellarcyber.ai}"

  # Check required values
  local missing=""
  [[ -z "${ver}"       ]] && missing+="\n - DP_VERSION"
  [[ -z "${acps_user}" ]] && missing+="\n - ACPS_USERNAME"
  [[ -z "${acps_pass}" ]] && missing+="\n - ACPS_PASSWORD"

  if [[ -n "${missing}" ]]; then
    local msg="The following items are missing in config:${missing}\n\nSet them in Settings, then rerun."
    log "[STEP 09] Missing config values: ${missing}"
    whiptail_msgbox "STEP 09 - Missing config" "${msg}" 15 70
    log "[STEP 09] Missing required download configuration."
    return 1
  fi

  # Normalize URL (trim trailing slash)
  acps_url="${acps_url%/}"

  #######################################
  # 1) Prepare download directory
  #######################################
  local dl_img_dir="/stellar/dl/images"
  log "[STEP 09] Download directory: ${dl_img_dir}"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] sudo mkdir -p ${dl_img_dir}"
  else
    sudo mkdir -p "${dl_img_dir}"
  fi

  #######################################
  # 2) Define download targets/URLs
  #######################################
  local dp_script="virt_deploy_uvp_centos.sh"
  local qcow2="aella-dataprocessor-${ver}.qcow2"
  local sha1="${qcow2}.sha1"

  local url_script="${acps_url}/release/${ver}/dataprocessor/${dp_script}"
  local url_qcow2="${acps_url}/release/${ver}/dataprocessor/${qcow2}"
  local url_sha1="${acps_url}/release/${ver}/dataprocessor/${sha1}"

  log "[STEP 09] Configuration summary:"
  log "  - DP_VERSION   = ${ver}"
  log "  - ACPS_USERNAME= ${acps_user}"
  log "  - ACPS_BASE_URL= ${acps_url}"
  log "  - download path= ${dl_img_dir}"

  #######################################
  # 3-A) Optionally reuse existing >=1GB qcow2 in current dir
  #######################################
  local use_local_qcow=0
  local local_qcow=""
  local local_qcow_size_h=""

  local search_dir="."

  # Find newest *.qcow2 >= 1GB (1000M)
  local_qcow="$(
    find "${search_dir}" -maxdepth 1 -type f -name '*.qcow2' -size +1000M -printf '%T@ %p\n' 2>/dev/null \
      | sort -nr \
      | head -n1 \
      | awk '{print $2}'
  )"

  if [[ -n "${local_qcow}" ]]; then
    local_qcow_size_h="$(ls -lh "${local_qcow}" 2>/dev/null | awk '{print $5}')"

    local msg
    msg="Found a qcow2 (>=1GB) in current directory.\n\n"
    msg+="  File: ${local_qcow}\n"
    msg+="  Size: ${local_qcow_size_h}\n\n"
    msg+="Use this file for VM deployment instead of downloading?\n\n"
    msg+="[Yes] Use this file (copy to DL image dir; skip/replace download)\n"
    msg+="[No] Keep existing download process"

    # Calculate dialog size dynamically and center message
    # Temporarily disable set -e to handle cancel gracefully
    set +e
    whiptail_yesno "STEP 09 - reuse local qcow2" "${msg}"
    local reuse_rc=$?
    set -e

    if [[ ${reuse_rc} -eq 0 ]]; then
      use_local_qcow=1
      log "[STEP 09] User chose to use local qcow2 file (${local_qcow})."

      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] sudo cp \"${local_qcow}\" \"${dl_img_dir}/${qcow2}\""
      else
        sudo mkdir -p "${dl_img_dir}"
        sudo cp "${local_qcow}" "${dl_img_dir}/${qcow2}"
        log "[STEP 09] Copied local qcow2 to ${dl_img_dir}/${qcow2}"
      fi
    else
      log "[STEP 09] User kept normal flow; not using local qcow2."
    fi
  else
    log "[STEP 09] No qcow2 >=1GB in current directory → use default download/existing files."
  fi



  #######################################
  # 3-A) Clean up old version files (if different version exists)
  #######################################
  log "[STEP 09] Checking for old version files to remove..."
  log "[STEP 09] Current version: ${ver}, Current qcow2: ${qcow2}, Current sha1: ${sha1}"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will check and remove old version files from ${dl_img_dir}"
  else
    # Find all qcow2 files and remove those that don't match current version
    log "[STEP 09] Scanning for old version qcow2 files in ${dl_img_dir}..."
    local file
    while IFS= read -r -d '' file; do
      local basename_file
      basename_file=$(basename "${file}")
      if [[ "${basename_file}" != "${qcow2}" ]]; then
        log "[STEP 09] Removing old qcow2: ${file}"
        sudo rm -f "${file}" || log "[WARN] Failed to remove ${file}"
      else
        log "[STEP 09] Keeping current version qcow2: ${basename_file}"
      fi
    done < <(find "${dl_img_dir}" -maxdepth 1 -type f -name "aella-dataprocessor-*.qcow2" -print0 2>/dev/null || true)

    # Find all sha1 files and remove those that don't match current version
    log "[STEP 09] Scanning for old version sha1 files in ${dl_img_dir}..."
    while IFS= read -r -d '' file; do
      local basename_file
      basename_file=$(basename "${file}")
      if [[ "${basename_file}" != "${sha1}" ]]; then
        log "[STEP 09] Removing old sha1: ${file}"
        sudo rm -f "${file}" || log "[WARN] Failed to remove ${file}"
      else
        log "[STEP 09] Keeping current version sha1: ${basename_file}"
      fi
    done < <(find "${dl_img_dir}" -maxdepth 1 -type f -name "aella-dataprocessor-*.qcow2.sha1" -print0 2>/dev/null || true)

    # Remove old virt_deploy_uvp_centos.sh if it exists (will be replaced with new version)
    if [[ -f "${dl_img_dir}/${dp_script}" ]]; then
      log "[STEP 09] Removing existing ${dp_script} (will be replaced with new version)"
      sudo rm -f "${dl_img_dir}/${dp_script}" || log "[WARN] Failed to remove ${dl_img_dir}/${dp_script}"
    fi

    # Also clean up DA image directory
    local da_img_dir="/stellar/da/images"
    if [[ -d "${da_img_dir}" ]]; then
      log "[STEP 09] Cleaning up old version files in ${da_img_dir}..."

      local current_da_qcow2="aella-dataprocessor-${ver}.qcow2"
      local current_da_sha1="aella-dataprocessor-${ver}.qcow2.sha1"

      # Remove old DA qcow2 files
      while IFS= read -r -d '' file; do
        local basename_file
        basename_file=$(basename "${file}")
        if [[ "${basename_file}" != "${current_da_qcow2}" ]]; then
          log "[STEP 09] Removing old DA qcow2: ${file}"
          sudo rm -f "${file}" || log "[WARN] Failed to remove ${file}"
        else
          log "[STEP 09] Keeping current version DA qcow2: ${basename_file}"
        fi
      done < <(find "${da_img_dir}" -maxdepth 1 -type f -name "aella-dataprocessor-*.qcow2" -print0 2>/dev/null || true)

      # Remove old DA sha1 files
      while IFS= read -r -d '' file; do
        local basename_file
        basename_file=$(basename "${file}")
        if [[ "${basename_file}" != "${current_da_sha1}" ]]; then
          log "[STEP 09] Removing old DA sha1: ${file}"
          sudo rm -f "${file}" || log "[WARN] Failed to remove ${file}"
        else
          log "[STEP 09] Keeping current version DA sha1: ${basename_file}"
        fi
      done < <(find "${da_img_dir}" -maxdepth 1 -type f -name "aella-dataprocessor-*.qcow2.sha1" -print0 2>/dev/null || true)

      if [[ -f "${da_img_dir}/${dp_script}" ]]; then
        log "[STEP 09] Removing existing DA ${dp_script} (will be replaced with new version)"
        sudo rm -f "${da_img_dir}/${dp_script}" || log "[WARN] Failed to remove ${da_img_dir}/${dp_script}"
      fi
    fi

    log "[STEP 09] Old version files cleanup completed"
  fi

  #######################################
  # 3-B) Check existing files (download only missing)
  #######################################
  local need_script=0
  local need_qcow2=0
  local need_sha1=0

  if [[ -f "${dl_img_dir}/${dp_script}" ]]; then
    log "[STEP 09] ${dl_img_dir}/${dp_script} already exists → skip download"
  else
    log "[STEP 09] ${dl_img_dir}/${dp_script} missing → will download"
    need_script=1
  fi

  if [[ -f "${dl_img_dir}/${qcow2}" ]]; then
    log "[STEP 09] ${dl_img_dir}/${qcow2} already exists → skip download"
  else
    log "[STEP 09] ${dl_img_dir}/${qcow2} missing → will download"
    need_qcow2=1
  fi

  if [[ -f "${dl_img_dir}/${sha1}" ]]; then
    log "[STEP 09] ${dl_img_dir}/${sha1} already exists → skip download"
  else
    log "[STEP 09] ${dl_img_dir}/${sha1} missing → will download (used for sha1 verify if present)"
    need_sha1=1
  fi

  #######################################
  # 3-C) Perform downloads
  #   - DRY_RUN=1: log commands only
  #   - DRY_RUN=0: curl missing files only
  #######################################
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] (password is not shown in logs)"

    if [[ "${need_script}" -eq 1 ]]; then
      log "[DRY-RUN] cd ${dl_img_dir} && curl --fail --proto '=https' -O -u ${acps_user}:******** ${url_script}"
    else
      log "[DRY-RUN] ${dp_script} already exists → skip download"
    fi

    if [[ "${need_qcow2}" -eq 1 ]]; then
      log "[DRY-RUN] cd ${dl_img_dir} && curl --fail --proto '=https' -O -u ${acps_user}:******** ${url_qcow2}"
    else
      log "[DRY-RUN] ${qcow2} already exists → skip download"
    fi

    if [[ "${need_sha1}" -eq 1 ]]; then
      log "[DRY-RUN] cd ${dl_img_dir} && curl --fail --proto '=https' -O -u ${acps_user}:******** ${url_sha1}"
    else
      log "[DRY-RUN] ${sha1} already exists → skip download"
    fi

  else
    # Download only missing files
    if [[ "${need_script}" -eq 0 && "${need_qcow2}" -eq 0 && "${need_sha1}" -eq 0 ]]; then
      log "[STEP 09] All required files already present; no download."
    else
      (
        cd "${dl_img_dir}" || exit 1

        # 1) Deploy script
        if [[ "${need_script}" -eq 1 ]]; then
          log "[STEP 09] Starting ${dp_script} download: ${url_script}"
          dp_download_atomic "${url_script}" "${acps_user}:${acps_pass}" || {
            log "[ERROR] ${dp_script} download failed"
            exit 1
          }
        fi

        # 2) qcow2 (large)
        if [[ "${need_qcow2}" -eq 1 ]]; then
          log "[STEP 09] Starting ${qcow2} download: ${url_qcow2}"
          echo "=== Downloading ${qcow2} (curl progress below) ==="
          dp_download_atomic "${url_qcow2}" "${acps_user}:${acps_pass}" || {
            log "[ERROR] ${qcow2} download failed"
            exit 1
          }
          echo "=== ${qcow2} download complete ==="
          log "[STEP 09] ${qcow2} download complete"
        fi

        # 3) sha1 file (used for verification if present)
        if [[ "${need_sha1}" -eq 1 ]]; then
          log "[STEP 09] Attempting to download ${sha1}: ${url_sha1}"
          if ! dp_download_atomic "${url_sha1}" "${acps_user}:${acps_pass}"; then
            log "[WARN] ${sha1} download failed (legacy verification may be skipped)."
          fi
        fi
      )
      local rc=$?
      if [[ "${rc}" -ne 0 ]]; then
        log "[STEP 09] Download error; aborting STEP 09 (rc=${rc})"
        return 1
      fi
    fi
  fi

  #######################################
  # 4) Execute permission and sha1 verification
  #######################################
  local _DRY="${DRY_RUN:-0}"

  if [[ "${_DRY}" -eq 0 ]]; then
    # 4-1) Add execute permission to script
    if [[ -f "${dl_img_dir}/${dp_script}" ]]; then
      sudo chmod +x "${dl_img_dir}/${dp_script}"
      log "[STEP 09] Granted execute permission to ${dl_img_dir}/${dp_script}"
    else
      log "[STEP 09] WARN: ${dl_img_dir}/${dp_script} missing; skipping chmod."
    fi

    # Preserve the original legacy optional-checksum flow.
    dp_verify_image "${dl_img_dir}/${qcow2}" legacy-confirm || { log '[ERROR] Legacy image/checksum validation failed.'; return 1; }
    local da_img_dir="/stellar/da/images" verified_sha1
    verified_sha1=$(sha1sum "${dl_img_dir}/${qcow2}" | awk '{print $1}') || return 1
    mkdir -p "$da_img_dir" || return 1
    cp "${dl_img_dir}/${dp_script}" "${dl_img_dir}/${qcow2}" "$da_img_dir/" || return 1
    printf '%s  %s\n# Legacy local consistency digest; see STEP 09 verification log.\n' "$verified_sha1" "${dl_img_dir}/${qcow2}" > "${dl_img_dir}/${sha1}" || return 1
    printf '%s  %s\n# Legacy local consistency digest; see STEP 09 verification log.\n' "$verified_sha1" "${da_img_dir}/${qcow2}" > "${da_img_dir}/${sha1}" || return 1
    dp_verify_image "${da_img_dir}/${qcow2}" || return 1

  else
    # DRY_RUN: log only
    if [[ -f "${dl_img_dir}/${dp_script}" ]]; then
      log "[DRY-RUN] sudo chmod +x ${dl_img_dir}/${dp_script}"
    else
      log "[DRY-RUN] (skip chmod) ${dl_img_dir}/${dp_script} missing"
    fi

    if [[ -f "${dl_img_dir}/${sha1}" ]]; then
      log "[DRY-RUN] (cd ${dl_img_dir} && sha1sum -c ${sha1})"
    else
      log "[DRY-RUN] Skip sha1sum: ${dl_img_dir}/${sha1} missing"
    fi
  fi

  #######################################
  # 5) Final summary (brief)
  #######################################
  : > "${tmp_info}"
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 09: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual downloads were made"
      echo
    fi
    echo "📊 DOWNLOAD STATUS:"
    echo
    echo "1️⃣  Download Directory:"
    echo "  📁 ${dl_img_dir}"
    local dir_list
    dir_list=$(ls -lh "${dl_img_dir}" 2>/dev/null || echo "  ⚠️  Directory missing or inaccessible")
    if [[ "${dir_list}" != *"missing"* ]]; then
      echo "  📋 Files in directory:"
      echo "${dir_list}" | sed 's/^/    /'
    else
      echo "  ${dir_list}"
    fi
    echo
    echo "2️⃣  Configuration Values Used:"
    echo "  • DP_VERSION:    ${ver}"
    echo "  • ACPS_USERNAME: ${acps_user}"
    echo "  • ACPS_BASE_URL: ${acps_url}"
    echo
    echo "3️⃣  Required Files:"
    local script_file="${dl_img_dir}/virt_deploy_uvp_centos.sh"
    local qcow2_file="${dl_img_dir}/aella-dataprocessor-${ver}.qcow2"
    if [[ -f "${script_file}" ]]; then
      echo "  ✅ Deployment script: virt_deploy_uvp_centos.sh"
    else
      echo "  ⚠️  Deployment script: virt_deploy_uvp_centos.sh (not found)"
    fi
    if [[ -f "${qcow2_file}" ]]; then
      echo "  ✅ QCOW2 image: aella-dataprocessor-${ver}.qcow2"
    else
      echo "  ⚠️  QCOW2 image: aella-dataprocessor-${ver}.qcow2 (not found)"
    fi
    echo
    echo "💡 IMPORTANT NOTES:"
    echo "  • Downloaded files will be used in STEP 10 and STEP 11"
    echo "  • Ensure all required files are present before proceeding"
    echo
    echo "📝 NEXT STEPS:"
    echo "  • Proceed to STEP 10 (DL Master VM Deployment)"
    echo "  • Then proceed to STEP 11 (DA Master VM Deployment)"
  } >> "${tmp_info}"

  show_textbox "STEP 09 - Summary" "${tmp_info}"

  # save_state handled in run_step()
}


#######################################
# STEP 10/11 dedicated helpers
#######################################
confirm_destroy_vm() {
  local vm_name="$1"
  local step_name="$2"

  if ! virsh dominfo "${vm_name}" >/dev/null 2>&1; then
    return 0
  fi

  local state
  state=$(virsh domstate "${vm_name}" 2>/dev/null | tr -d '\r')

  local msg="CRITICAL WARNING: PERMANENT VM DELETION\n\
\n\
The existing VM '${vm_name}' is defined. (State: ${state})\n\
\n\
Continuing this redeployment will:\n\
  - Force-stop '${vm_name}' if it is running\n\
  - Undefine '${vm_name}' from libvirt\n\
  - Permanently delete its installer-managed disk images, logs, and VM directory\n\
  - Interrupt services and destroy data stored only inside this VM\n\
\n\
THIS ACTION CANNOT BE UNDONE. Verify that required backups exist.\n\
\n\
Do you want to continue to the typed confirmation step?"

  local typed_name=""

  if command -v whiptail >/dev/null 2>&1; then
    local dialog_dims dialog_height dialog_width centered_msg confirm_rc
    dialog_dims=$(calc_dialog_size 22 88)
    read -r dialog_height dialog_width <<< "${dialog_dims}"
    centered_msg=$(center_message "${msg}")

    local had_errexit=0
    [[ $- == *e* ]] && had_errexit=1
    set +e
    whiptail --title "${step_name} - ${vm_name} DELETION WARNING" \
             --defaultno \
             --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
    confirm_rc=$?
    if [[ ${had_errexit} -eq 1 ]]; then set -e; else set +e; fi

    if [[ ${confirm_rc} -ne 0 ]]; then
      log "[${step_name}] ${vm_name} redeployment canceled at warning prompt."
      return 1
    fi

    if ! typed_name=$(whiptail_inputbox \
      "${step_name} - Type VM Name" \
      "To permanently delete and redeploy this VM, type its exact name below.\n\nVM name: ${vm_name}\n\nThe comparison is case-sensitive. Leaving this blank or pressing Cancel aborts the operation." \
      "" 16 88); then
      log "[${step_name}] ${vm_name} redeployment canceled at VM-name confirmation."
      return 1
    fi
  else
    echo
    echo "=============================================================="
    echo " ${step_name}: PERMANENT VM DELETION WARNING"
    echo "=============================================================="
    echo -e "${msg}"
    echo
    read -r -p "Continue to typed confirmation? (type 'yes') [default: no]: " answer
    if [[ "${answer}" != "yes" ]]; then
      log "[${step_name}] ${vm_name} redeployment canceled at warning prompt."
      return 1
    fi
    read -r -p "Type the exact VM name '${vm_name}' to continue: " typed_name
  fi

  # Ignore accidental surrounding whitespace only; keep exact, case-sensitive matching.
  typed_name="${typed_name#"${typed_name%%[![:space:]]*}"}"
  typed_name="${typed_name%"${typed_name##*[![:space:]]}"}"

  if [[ "${typed_name}" != "${vm_name}" ]]; then
    log "[${step_name}] VM-name confirmation mismatch for ${vm_name}; deletion blocked."
    if command -v whiptail >/dev/null 2>&1; then
      whiptail_msgbox "Deletion Blocked" \
        "The entered name did not exactly match '${vm_name}'.\n\nNo VM deletion was authorized. Redeployment has been canceled." \
        12 78
    else
      echo "Deletion blocked: entered VM name did not exactly match '${vm_name}'." >&2
    fi
    return 1
  fi

  log "[${step_name}] Exact VM-name confirmation accepted for ${vm_name}."
  return 0
}

list_dl_domains() {
  virsh list --all --name 2>/dev/null | awk 'NF' | grep -E '^dl-' || true
}

list_da_domains() {
  virsh list --all --name 2>/dev/null | awk 'NF' | grep -E '^da-' || true
}

confirm_destroy_vm_batch() {
  local step_name="$1"
  local vm_list="$2"
  local cluster_label="$3"
  local label="${cluster_label:-DL/DA}"

  if [[ -z "${vm_list}" ]]; then
    return 0
  fi

  local msg="CRITICAL WARNING: PERMANENT CLUSTER VM DELETION\n\
\n\
The following ${label} VMs are defined:\n\
${vm_list}\n\
\n\
Continuing this redeployment will:\n\
  - Force-stop and undefine every listed VM\n\
  - Permanently delete their installer-managed disk images, logs, and VM directories\n\
  - Interrupt the ${label} service and destroy data stored only inside these VMs\n\
\n\
THIS ACTION CANNOT BE UNDONE. Verify that required backups exist.\n\
\n\
You must type every listed VM name exactly in the next screens.\n\
Continue to typed confirmation?"

  if command -v whiptail >/dev/null 2>&1; then
    local dialog_dims dialog_height dialog_width centered_msg confirm_rc
    dialog_dims=$(calc_dialog_size 24 92)
    read -r dialog_height dialog_width <<< "${dialog_dims}"
    centered_msg=$(center_message "${msg}")

    local had_errexit=0
    [[ $- == *e* ]] && had_errexit=1
    set +e
    whiptail --title "${step_name} - ${label} VM DELETION WARNING" \
             --defaultno \
             --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
    confirm_rc=$?
    if [[ ${had_errexit} -eq 1 ]]; then set -e; else set +e; fi
    if [[ ${confirm_rc} -ne 0 ]]; then
      log "[${step_name}] ${label} redeployment canceled at warning prompt."
      return 1
    fi
  else
    echo
    echo "=============================================================="
    echo " ${step_name}: PERMANENT ${label} VM DELETION WARNING"
    echo "=============================================================="
    echo -e "${msg}"
    echo
    read -r -p "Continue to typed confirmation? (type 'yes') [default: no]: " answer
    if [[ "${answer}" != "yes" ]]; then
      log "[${step_name}] ${label} redeployment canceled at warning prompt."
      return 1
    fi
  fi

  local vm_name typed_name
  while IFS= read -r vm_name; do
    vm_name="${vm_name#"${vm_name%%[![:space:]]*}"}"
    vm_name="${vm_name%"${vm_name##*[![:space:]]}"}"
    [[ -z "${vm_name}" ]] && continue

    typed_name=""
    if command -v whiptail >/dev/null 2>&1; then
      if ! typed_name=$(whiptail_inputbox \
        "${step_name} - Confirm ${vm_name}" \
        "Type the exact VM name shown below to authorize its permanent deletion.\n\nVM name: ${vm_name}\n\nThe comparison is case-sensitive. Cancel or a mismatch aborts deletion of the entire batch." \
        "" 16 90); then
        log "[${step_name}] ${label} batch confirmation canceled while confirming ${vm_name}."
        return 1
      fi
    else
      read -r -p "Type the exact VM name '${vm_name}' to continue: " typed_name
    fi

    typed_name="${typed_name#"${typed_name%%[![:space:]]*}"}"
    typed_name="${typed_name%"${typed_name##*[![:space:]]}"}"

    if [[ "${typed_name}" != "${vm_name}" ]]; then
      log "[${step_name}] VM-name confirmation mismatch for ${vm_name}; entire batch deletion blocked."
      if command -v whiptail >/dev/null 2>&1; then
        whiptail_msgbox "Batch Deletion Blocked" \
          "The entered name did not exactly match '${vm_name}'.\n\nNo VM in this deletion batch is authorized for removal. Redeployment has been canceled." \
          13 82
      else
        echo "Batch deletion blocked: entered VM name did not exactly match '${vm_name}'." >&2
      fi
      return 1
    fi

    log "[${step_name}] Exact VM-name confirmation accepted for ${vm_name}."
  done <<< "${vm_list}"

  return 0
}

cleanup_dl_da_vm_and_images() {
  local vm_name="$1" dl_install_dir="$2" da_install_dir="$3" dry_run="$4" install_dir state
  [[ "$vm_name" =~ ^(dl|da)-[A-Za-z0-9][A-Za-z0-9.-]*$ && "$vm_name" != *..* ]] || return 1
  case "$vm_name" in dl-*) install_dir="$dl_install_dir";; da-*) install_dir="$da_install_dir";; *) return 1;; esac
  [[ "$install_dir" == /stellar/dl || "$install_dir" == /stellar/da ]] || return 1
  if [[ "$dry_run" == 1 ]]; then log "[DRY-RUN] Remove confirmed VM $vm_name and its image directory."; return 0; fi
  local manifest kind path names rootlv
  if [[ "$vm_name" == dl-* ]]; then rootlv=lv_dl_root; else rootlv=lv_da_root; fi
  dp_verify_mount "$install_dir" "$rootlv" || return 1
  manifest=$(dp_vm_artifact_manifest "$vm_name" "$install_dir") || return 1
  state=$(LC_ALL=C virsh domstate "$vm_name") || return 1
  if [[ "$state" != 'shut off' ]]; then virsh destroy "$vm_name" || return 1; fi
  [[ "$(dp_vm_artifact_manifest "$vm_name" "$install_dir")" == "$manifest" ]] || return 1
  virsh undefine "$vm_name" --nvram || virsh undefine "$vm_name" || return 1
  names=$(virsh list --all --name) || return 1
  if grep -Fxq "$vm_name" <<< "$names"; then return 1; fi
  while IFS=$'\t' read -r kind path; do
    case "$kind" in
      F) rm -f -- "$path" || return 1 ;;
      D) rmdir -- "$path" || return 1 ;;
      *) return 1 ;;
    esac
  done <<< "$manifest"
}

###############################################################################
# DL / DA VM memory setting (GB) – user input
###############################################################################
prompt_vm_memory() {
  dp_prompt_deploy_memory DL || return $?
  DL_MEM_GB="$DL_MEMORY_GB"; DA_MEM_GB="$DA_MEMORY_GB"
  DL_MEM_KIB=$((DL_MEM_GB*1024*1024)); DA_MEM_KIB=$((DA_MEM_GB*1024*1024))
}

###############################################################################
# STEP 10 - DL-master VM deployment (using virt_deploy_uvp_centos.sh)
###############################################################################
step_10_dl_master_deploy() {
    local STEP_ID="10_dl_master_deploy"

    echo
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 10. DL-master VM deployment ====="

    # Load configuration (assuming function already exists)
    if type load_config >/dev/null 2>&1; then
        load_config
    fi

    # DP_VERSION gate:
    #   - <= 6.2.0      : keep existing legacy DP-Installer logic unchanged
    #   - 6.2.1 ~ 6.4.x: use compatibility Step 10 path
    #   - >= 6.5.0      : same versioned path, with official Ubuntu 24.04 deploy artifacts
    local ver="${DP_VERSION:-}"
    if [[ -n "${ver}" ]] && version_ge "${ver}" "6.2.1"; then
      step_10_dl_master_deploy_v621
      return
    fi

    # DRY_RUN default value guard
    local _DRY_RUN="${DRY_RUN:-0}"

    # Default configuration values (can be overridden from environment variables/config file)
    local DL_HOSTNAME="${DL_HOSTNAME:-dl-master}"
    local DL_CLUSTERSIZE="${DL_CLUSTERSIZE:-1}"

    local DL_VCPUS="${DL_VCPUS:-42}"
    local DL_MEMORY_GB="${DL_MEMORY_GB:-0}"
    local DA_MEMORY_GB="${DA_MEMORY_GB:-0}" DA_VCPUS="${DA_VCPUS:-0}"
    local DP_RAM_POLICY_REV="${DP_RAM_POLICY_REV:-0}"
    local DL_DISK_GB="${DL_DISK_GB:-500}"           # in GB

    local DL_INSTALL_DIR="${DL_INSTALL_DIR:-/stellar/dl}"
    local DL_BRIDGE="${DL_BRIDGE:-virbr0}"

    local DL_IP="${DL_IP:-192.168.122.2}"
    local DL_NETMASK="${DL_NETMASK:-255.255.255.0}"
    local DL_GW="${DL_GW:-192.168.122.1}"
    local DL_DNS="${DL_DNS:-8.8.8.8}"

    # Host MGT IP (required by virt_deploy_uvp_centos.sh)
    local MGT_NIC_NAME="${MGT_NIC:-mgt}"
    local HOST_MGT_IP
    HOST_MGT_IP="$(ip -o -4 addr show "${MGT_NIC_NAME}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"

    if [[ -z "${HOST_MGT_IP}" ]]; then
        # NAT environment: reuse DL VM IP as local-ip
        HOST_MGT_IP="${DL_IP}"
        log "[STEP 10] HOST_MGT_IP empty; using DL_IP (${DL_IP}) for local-ip"
    fi

    # DP_VERSION is managed in config
    local _DP_VERSION="${DP_VERSION:-}"
    if [ -z "${_DP_VERSION}" ]; then
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] DP_VERSION not set, but continuing in DRY_RUN mode"
            _DP_VERSION="dry-run-version"  # Use placeholder for dry run
        else
            whiptail_msgbox "STEP 10 - DL deploy" "DP_VERSION is not set.\nSet it in Settings and rerun.\nSkipping this step." 12 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DP_VERSION not set. Skipping DL-master deploy."
            return 1
        fi
    fi

    # DL image directory (same as STEP 09)
    local DL_IMAGE_DIR="${DL_INSTALL_DIR}/images"
    # DA install dir for cleanup (DL/DA cluster VMs)
    local DA_INSTALL_DIR="${DA_INSTALL_DIR:-/stellar/da}"


    ############################################################
    # Safety: do not remove every directory under the DL image path.
    # cleanup_dl_da_vm_and_images() removes only VMs whose exact names
    # were entered and confirmed by the user. Unassociated stale
    # directories are preserved for explicit review.
    ############################################################

    # Locate virt_deploy_uvp_centos.sh
    # - prefer DP_SCRIPT_PATH saved from STEP 09
    # - else search /stellar/dl/images, /stellar/dl, current dir
    local DP_SCRIPT_PATH_CANDIDATES=()
    [ -n "${DP_SCRIPT_PATH:-}" ] && DP_SCRIPT_PATH_CANDIDATES+=("${DP_SCRIPT_PATH}")

    # STEP 09 standard location
    DP_SCRIPT_PATH_CANDIDATES+=("${DL_IMAGE_DIR}/virt_deploy_uvp_centos.sh")
    # Also consider old layout where it sits in DL_INSTALL_DIR
    DP_SCRIPT_PATH_CANDIDATES+=("${DL_INSTALL_DIR}/virt_deploy_uvp_centos.sh")
    # And current directory fallback
    DP_SCRIPT_PATH_CANDIDATES+=("./virt_deploy_uvp_centos.sh")

    local DP_SCRIPT_PATH=""
    local c
    for c in "${DP_SCRIPT_PATH_CANDIDATES[@]}"; do
        if [ -f "${c}" ]; then
            DP_SCRIPT_PATH=$(dp_resolve_deploy_script "${c}") || return 1
            break
        fi
    done

    if [ -z "${DP_SCRIPT_PATH}" ]; then
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] virt_deploy_uvp_centos.sh not found, but continuing in DRY_RUN mode"
            DP_SCRIPT_PATH="./virt_deploy_uvp_centos.sh"  # Use placeholder for dry run
        else
            whiptail_msgbox "STEP 10 - DL deploy" "Could not find virt_deploy_uvp_centos.sh.\nComplete STEP 09 (download script/image) first.\nSkipping this step." 14 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] virt_deploy_uvp_centos.sh not found. Skipping."
            return 1
        fi
    fi

    # Check DL image presence
    # Step 10 always uses --nodownload=true since Step 09 already downloaded the image
    local QCOW2_PATH="${DL_IMAGE_DIR}/aella-dataprocessor-${_DP_VERSION}.qcow2"
    local DL_NODOWNLOAD="true"

    if [ ! -f "${QCOW2_PATH}" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] WARNING: DL qcow2 image not found at ${QCOW2_PATH}. Will run with --nodownload=true (Step 09 should have downloaded it)."
    fi

    # Ensure DL LV is mounted on /stellar/dl
    if ! mount | grep -q "on ${DL_INSTALL_DIR} "; then
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] ${DL_INSTALL_DIR} is not mounted, but continuing in DRY_RUN mode"
        else
            whiptail_msgbox "STEP 10 - DL deploy" "${DL_INSTALL_DIR} is not mounted.\nComplete STEP 07 (LVM) and fstab setup, then rerun.\nSkipping this step." 14 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] ${DL_INSTALL_DIR} not mounted. Skipping."
            return 1
        fi
    fi

    # DL OTP: use from config or prompt/save once
    local _DL_OTP="${DL_OTP:-}"
    if [ -z "${_DL_OTP}" ]; then
        # Always prompt for OTP (both dry run and actual mode)
        local otp_prompt_msg="Enter OTP for DL-master (issued from Stellar Cyber)."
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            otp_prompt_msg="Enter OTP for DL-master (issued from Stellar Cyber).\n\n(DRY-RUN mode: You can skip this, but OTP will be required for actual deployment.)"
        fi
        _DL_OTP="$(whiptail_passwordbox "STEP 10 - DL deploy" "${otp_prompt_msg}" "")"
        if [ $? -ne 0 ] || [ -z "${_DL_OTP}" ]; then
            if [[ "${_DRY_RUN}" -eq 1 ]]; then
                log "[DRY-RUN] DL_OTP not provided, but continuing in DRY_RUN mode with placeholder"
                _DL_OTP="dry-run-otp"  # Use placeholder for dry run
            else
                whiptail_msgbox "STEP 10 - DL deploy" "No OTP provided. Skipping DL-master deploy." 10 70
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL_OTP not provided. Skipping."
                return 2
            fi
        else
            # User provided OTP - save it
            DL_OTP="${_DL_OTP}"
            if [[ "${_DRY_RUN}" -eq 1 ]]; then
                log "[DRY-RUN] DL_OTP provided by user (will be used in dry run command)"
            fi
            # Save OTP (reflect in configuration)
        fi
    fi

    ############################################################
    # Prompt for DL VM configuration (memory, vCPU, disk)
    ############################################################
    # 1) Memory
    dp_prompt_deploy_memory "DL" || return $?

    # 2) vCPU
    local _DL_VCPU_INPUT
    _DL_VCPU_INPUT="$(whiptail_inputbox "STEP 10 - DL vCPU" "Enter number of vCPUs for DL-master VM.\n\nCurrent default: ${DL_VCPUS}" "${DL_VCPUS}" 12 70)"

    if [ $? -eq 0 ] && [ -n "${_DL_VCPU_INPUT}" ]; then
        if [[ "${_DL_VCPU_INPUT}" =~ ^[0-9]+$ ]] && [ "${_DL_VCPU_INPUT}" -gt 0 ]; then
            DL_VCPUS="${_DL_VCPU_INPUT}"
        else
            whiptail_msgbox "STEP 10 - DL vCPU" "Invalid vCPU value.\nUsing current default (${DL_VCPUS})." 10 70
        fi
    fi

    # 3) Disk size
    local _DL_DISK_INPUT
    _DL_DISK_INPUT="$(whiptail_inputbox "STEP 10 - DL disk" "Enter disk size (GB) for DL-master VM.\n\nCurrent default: ${DL_DISK_GB} GB" "${DL_DISK_GB}" 12 70)"

    if [ $? -eq 0 ] && [ -n "${_DL_DISK_INPUT}" ]; then
        if [[ "${_DL_DISK_INPUT}" =~ ^[0-9]+$ ]] && [ "${_DL_DISK_INPUT}" -gt 0 ]; then
            DL_DISK_GB="${_DL_DISK_INPUT}"
        else
            whiptail_msgbox "STEP 10 - DL disk" "Invalid disk size value.\nUsing current default (${DL_DISK_GB} GB)." 10 70
        fi
    fi

    # Save to config file if needed (reflect in configuration)

    # Convert memory to MB
    local DL_MEMORY_MB=$(( DL_MEMORY_GB * 1024 ))

    # Build command to run virt_deploy_uvp_centos.sh
    local CMD
  local -a deploy_args=(
    "--hostname=${DL_HOSTNAME}"
    "--cluster-size=${DL_CLUSTERSIZE}"
    "--release=${_DP_VERSION}"
    "--local-ip=${HOST_MGT_IP}"
    "--node-role=DL-master"
    "--bridge=${DL_BRIDGE}"
    "--CPUS=${DL_VCPUS}"
    "--MEM=${DL_MEMORY_MB}"
    "--DISKSIZE=${DL_DISK_GB}"
    "--nodownload=${DL_NODOWNLOAD}"
    "--installdir=${DL_INSTALL_DIR}"
    "--OTP=${_DL_OTP}"
    "--ip=${DL_IP}"
    "--netmask=${DL_NETMASK}"
    "--gw=${DL_GW}"
    "--dns=${DL_DNS}"
  )
  CMD="Deploy ${DL_HOSTNAME} (${_DP_VERSION}) from ${DL_IMAGE_DIR}; credentials omitted"

  dp_deploy_preflight "DL" "${DL_HOSTNAME}" "${QCOW2_PATH}" "${DP_SCRIPT_PATH}" "${DL_INSTALL_DIR}" "${DL_DISK_GB}" || return 1
    # Final confirmation
    local SUMMARY
    SUMMARY="Deploy DL-master VM with:

  Hostname      : ${DL_HOSTNAME}
  Cluster size  : ${DL_CLUSTERSIZE}
  DP version    : ${_DP_VERSION}
  Host MGT IP   : ${HOST_MGT_IP}
  Bridge        : ${DL_BRIDGE}
  vCPU          : ${DL_VCPUS}
  Memory        : ${DL_MEMORY_GB} GB (${DL_MEMORY_MB} MB)
  Disk size     : ${DL_DISK_GB} GB
  installdir    : ${DL_INSTALL_DIR}
  VM IP         : ${DL_IP}
  Netmask       : ${DL_NETMASK}
  Gateway       : ${DL_GW}
  DNS           : ${DL_DNS}
  nodownload    : ${DL_NODOWNLOAD}
  Script path   : ${DP_SCRIPT_PATH}

Run virt_deploy_uvp_centos.sh with these settings?"

    # Calculate dialog size dynamically and center message
    # Temporarily disable set -e to handle cancel gracefully
    set +e
    whiptail_yesno "STEP 10 - DL deploy" "${SUMMARY}"
    local confirm_rc=$?
    set -e

    if [[ ${confirm_rc} -ne 0 ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] User canceled DL-master deploy."
        return 2  # Return 2 to indicate cancellation
    fi

    echo
  local -a cluster_vms=()
  local domain_list vm
  domain_list=$(virsh list --all --name) || return 1
  while IFS= read -r vm; do
    [[ "$vm" == dl-* ]] && cluster_vms+=("$vm")
  done <<< "$domain_list"
  if ((${#cluster_vms[@]})); then
    confirm_destroy_vm_batch "STEP 10 - DL deployment" "$(printf '%s\n' "${cluster_vms[@]}")" "DL" || return 2
  fi
  if [[ "${_DRY_RUN}" == 0 ]]; then
    dp_deploy_preflight "DL" "${DL_HOSTNAME}" "${QCOW2_PATH}" "${DP_SCRIPT_PATH}" "${DL_INSTALL_DIR}" "${DL_DISK_GB}" || return 1
    [[ "$(virsh list --all --name)" == "$domain_list" ]] || return 1
    for vm in "${cluster_vms[@]}"; do cleanup_dl_da_vm_and_images "$vm" "$DL_INSTALL_DIR" "$DA_INSTALL_DIR" 0 || return 1; done
    [[ ! -e "${DL_IMAGE_DIR}/${DL_HOSTNAME}" ]] || { log '[ERROR] Unassociated VM directory exists; refusing implicit overwrite.'; return 1; }
    save_config || return 1
  fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] Running DL-master deploy command:"
    echo "  ${CMD}"
    echo

    if [ "${_DRY_RUN}" -eq 1 ]; then
        echo "[DRY_RUN] Command not executed (DRY_RUN=1)."
        whiptail_msgbox "STEP 10 - DL deploy (DRY RUN)" "DRY_RUN mode.\n\nCommand printed but not executed:\n\n${CMD}" 20 80
        # Call mark_step_done function if it exists
        if type mark_step_done >/dev/null 2>&1; then
            mark_step_done "${STEP_ID}"
        fi
        return 0
    fi

    # Actual execution
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] Would execute: ${CMD}"
        log "[DRY-RUN] DL-master VM deployment skipped in DRY_RUN mode"
    else
        (cd "${DL_IMAGE_DIR}" && sudo bash "${DP_SCRIPT_PATH}" -- "${deploy_args[@]}")
        local RC=$?

        if [ ${RC} -ne 0 ]; then
            whiptail_msgbox "STEP 10 - DL deploy" "virt_deploy_uvp_centos.sh exited with code ${RC}.\nCheck status via virsh list / virsh console ${DL_HOSTNAME}." 14 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL-master deploy failed with RC=${RC}."
            return ${RC}
        fi
    fi

    # Simple validation: VM definition existence / status
    if virsh dominfo "${DL_HOSTNAME}" >/dev/null 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] DL-master VM '${DL_HOSTNAME}' successfully created/updated."
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 10] WARNING: virt_deploy script finished, but virsh dominfo ${DL_HOSTNAME} failed."
    fi

    dp_wait_running "${DL_HOSTNAME}" || return 1

    local step10_summary
    step10_summary=$(cat <<EOF
═══════════════════════════════════════════════════════════
  STEP 10: DL-master VM Deployment - Complete
═══════════════════════════════════════════════════════════

✅ DEPLOYMENT STATUS:
  • DL-master VM (${DL_HOSTNAME}) deployment completed
  • VM configuration: UEFI boot, NAT network (virbr0)
  • Initial boot may take time due to Cloud-Init operations

📊 VERIFICATION COMMANDS:
  • Check VM status:     virsh list --all
  • View VM console:     virsh console ${DL_HOSTNAME}
  • Check VM info:       virsh dominfo ${DL_HOSTNAME}
  • View VM XML:         virsh dumpxml ${DL_HOSTNAME}

⚠️  IMPORTANT NOTES:
  • VM may take several minutes to complete initial boot
  • Cloud-Init will configure network and system settings
  • Monitor console output for any errors during boot
  • If VM fails to start, check logs: ${LOG_FILE}

🔧 TROUBLESHOOTING:
  • If VM doesn't start:
    1. Check: virsh list --all
    2. Check: virsh dominfo ${DL_HOSTNAME}
    3. Review logs: ${LOG_FILE}
    4. Verify disk space: df -h /stellar/dl
  • If network issues:
    1. Verify libvirt hooks: /etc/libvirt/hooks/qemu
    2. Check iptables rules: iptables -t nat -L
    3. Verify virbr0: virsh net-info default

📝 NEXT STEPS:
  • Wait for VM to complete initial boot
  • Verify VM is accessible via console
  • Proceed to STEP 11 (DA-master VM Deployment)
EOF
)
    whiptail_msgbox "STEP 10 - DL deploy complete" "${step10_summary}"

    if type mark_step_done >/dev/null 2>&1; then
        mark_step_done "${STEP_ID}"
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 10. DL-master VM deployment ====="
    echo
}


###############################################################################
# STEP 11 - DA-master VM deployment (using virt_deploy_uvp_centos.sh)
###############################################################################
step_11_da_master_deploy() {
    local STEP_ID="11_da_master_deploy"

    echo
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 11. DA-master VM deployment ====="

    # Load configuration
    if type load_config >/dev/null 2>&1; then
        load_config
    fi

    # DP_VERSION gate:
    #   - <= 6.2.0      : keep existing legacy DP-Installer logic unchanged
    #   - 6.2.1 ~ 6.4.x: use compatibility Step 11 path
    #   - >= 6.5.0      : same versioned path, with official Ubuntu 24.04 deploy artifacts
    local ver="${DP_VERSION:-}"
    if [[ -n "${ver}" ]] && version_ge "${ver}" "6.2.1"; then
      step_11_da_master_deploy_v621
      return
    fi

    # DRY_RUN default value guard
    local _DRY_RUN="${DRY_RUN:-0}"

    # Default configuration values (can be overridden from config)
    local DA_HOSTNAME="${DA_HOSTNAME:-da-master}"
    local DA_VCPUS="${DA_VCPUS:-46}"
    local DA_MEMORY_GB="${DA_MEMORY_GB:-0}"
    local DL_MEMORY_GB="${DL_MEMORY_GB:-0}" DL_VCPUS="${DL_VCPUS:-0}"
    local DP_RAM_POLICY_REV="${DP_RAM_POLICY_REV:-0}"
    local DA_DISK_GB="${DA_DISK_GB:-500}"          # in GB

    local DA_INSTALL_DIR="${DA_INSTALL_DIR:-/stellar/da}"
    local DA_BRIDGE="${DA_BRIDGE:-virbr0}"
    local DA_IMAGE_DIR="${DA_INSTALL_DIR}/images"
    local DL_INSTALL_DIR="${DL_INSTALL_DIR:-/stellar/dl}"


    ############################################################
    # Safety: do not remove every directory under the DA image path.
    # cleanup_dl_da_vm_and_images() removes only VMs whose exact names
    # were entered and confirmed by the user. Unassociated stale
    # directories are preserved for explicit review.
    ############################################################

    local DA_IP="${DA_IP:-192.168.122.3}"
    local DA_NETMASK="${DA_NETMASK:-255.255.255.0}"
    local DA_GW="${DA_GW:-192.168.122.1}"
    local DA_DNS="${DA_DNS:-8.8.8.8}"

    # Host MGT IP (required by virt_deploy_uvp_centos.sh)
    local MGT_NIC_NAME="${MGT_NIC:-mgt}"
    local HOST_MGT_IP
    HOST_MGT_IP="$(ip -o -4 addr show "${MGT_NIC_NAME}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"

    if [[ -z "${HOST_MGT_IP}" ]]; then
        # NAT environment: reuse DA VM IP as local-ip
        HOST_MGT_IP="${DA_IP}"
        log "[STEP 11] HOST_MGT_IP empty; using DA_IP (${DA_IP}) for local-ip"
    fi

    # DP_VERSION is managed in config
    local _DP_VERSION="${DP_VERSION:-}"
    if [ -z "${_DP_VERSION}" ]; then
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] DP_VERSION not set, but continuing in DRY_RUN mode"
            _DP_VERSION="dry-run-version"  # Use placeholder for dry run
        else
            whiptail_msgbox "STEP 11 - DA Deployment" "DP_VERSION is not set.\nPlease set the DP version in the configuration menu first, then re-run.\nSkipping this step." 12 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DP_VERSION not set. Skipping DA-master deploy."
            return 1
        fi
    fi


    # cm_fqdn (DL cluster IP, CM address)
    # If not set separately, use DL_IP or 192.168.122.2 as default
    : "${DL_IP:=192.168.122.2}"
    local CM_FQDN="${CM_FQDN:-${DL_IP}}"

    # Locate virt_deploy_uvp_centos.sh
    local DP_SCRIPT_PATH_CANDIDATES=()

    # 1) If path is saved in config file, use it first
    [ -n "${DP_SCRIPT_PATH:-}" ] && DP_SCRIPT_PATH_CANDIDATES+=("${DP_SCRIPT_PATH}")

    # 2) Actual file location: /stellar/da/images
    DP_SCRIPT_PATH_CANDIDATES+=("${DA_IMAGE_DIR}/virt_deploy_uvp_centos.sh")

    # 3) Might be directly under /stellar/da
    DP_SCRIPT_PATH_CANDIDATES+=("${DA_INSTALL_DIR}/virt_deploy_uvp_centos.sh")

    # 4) Current directory / root as fallback
    DP_SCRIPT_PATH_CANDIDATES+=("./virt_deploy_uvp_centos.sh")
    DP_SCRIPT_PATH_CANDIDATES+=("/root/virt_deploy_uvp_centos.sh")


    local DP_SCRIPT_PATH=""
    local c
    for c in "${DP_SCRIPT_PATH_CANDIDATES[@]}"; do
        if [ -f "${c}" ]; then
            DP_SCRIPT_PATH=$(dp_resolve_deploy_script "${c}") || return 1
            break
        fi
    done

    if [ -z "${DP_SCRIPT_PATH}" ]; then
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] virt_deploy_uvp_centos.sh not found, but continuing in DRY_RUN mode"
            DP_SCRIPT_PATH="./virt_deploy_uvp_centos.sh"  # Use placeholder for dry run
        else
            whiptail_msgbox "STEP 11 - DA Deployment" "virt_deploy_uvp_centos.sh file not found.\n\nPlease complete STEP 09 (DP script/image download) first, then run again.\nSkipping this step." 14 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] virt_deploy_uvp_centos.sh not found. Skipping."
            return 1
        fi
    fi

    # Check DA image presence
    # Step 11 always uses --nodownload=true since Step 09 already downloaded the image
    local QCOW2_PATH="${DA_IMAGE_DIR}/aella-dataprocessor-${_DP_VERSION}.qcow2"
    local DA_NODOWNLOAD="true"

    if [ ! -f "${QCOW2_PATH}" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] WARNING: DA qcow2 image not found at ${QCOW2_PATH}. Will run with --nodownload=true (Step 09 should have downloaded it)."
    fi

    # Check if DA LV is mounted at /stellar/da
    if ! mount | grep -q "on ${DA_INSTALL_DIR} "; then
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] ${DA_INSTALL_DIR} is not mounted, but continuing in DRY_RUN mode"
        else
            whiptail_msgbox "STEP 11 - DA Deployment" "${DA_INSTALL_DIR} is not currently mounted.\n\nPlease complete STEP 07 (LVM configuration) and /etc/fstab setup first,\nthen run again.\nSkipping this step." 14 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] ${DA_INSTALL_DIR} not mounted. Skipping."
            return 1
        fi
    fi

    ############################################################
    # Prompt for DA VM configuration (memory, vCPU, disk)
    ############################################################
    # 1) Memory
    dp_prompt_deploy_memory "DA" || return $?

    # 2) vCPU
    local _DA_VCPU_INPUT
    _DA_VCPU_INPUT="$(whiptail_inputbox "STEP 11 - DA vCPU Configuration" "Please enter the number of vCPUs for the DA-master VM.\n\nCurrent default: ${DA_VCPUS}" "${DA_VCPUS}" 12 70)"

    if [ $? -eq 0 ] && [ -n "${_DA_VCPU_INPUT}" ]; then
        if [[ "${_DA_VCPU_INPUT}" =~ ^[0-9]+$ ]] && [ "${_DA_VCPU_INPUT}" -gt 0 ]; then
            DA_VCPUS="${_DA_VCPU_INPUT}"
        else
            whiptail_msgbox "STEP 11 - DA vCPU Configuration" "The entered vCPU value is invalid.\nUsing the existing default (${DA_VCPUS})." 10 70
        fi
    fi

    # 3) Disk size
    local _DA_DISK_INPUT
    _DA_DISK_INPUT="$(whiptail_inputbox "STEP 11 - DA Disk Configuration" "Please enter the disk size (GB) for the DA-master VM.\n\nCurrent default: ${DA_DISK_GB} GB" "${DA_DISK_GB}" 12 70)"

    if [ $? -eq 0 ] && [ -n "${_DA_DISK_INPUT}" ]; then
        if [[ "${_DA_DISK_INPUT}" =~ ^[0-9]+$ ]] && [ "${_DA_DISK_INPUT}" -gt 0 ]; then
            DA_DISK_GB="${_DA_DISK_INPUT}"
        else
            whiptail_msgbox "STEP 11 - DA Disk Configuration" "The entered disk size value is invalid.\nUsing the existing default (${DA_DISK_GB} GB)." 10 70
        fi
    fi


    # Convert memory to MB
    local DA_MEMORY_MB=$(( DA_MEMORY_GB * 1024 ))


    # node_role = resource (DA node)
    local DA_NODE_ROLE="resource"

    # Build command to execute virt_deploy_uvp_centos.sh
    local CMD
  local -a deploy_args=(
    "--hostname=${DA_HOSTNAME}"
    "--release=${_DP_VERSION}"
    "--cm_fqdn=${CM_FQDN}"
    "--local-ip=${HOST_MGT_IP}"
    "--node-role=${DA_NODE_ROLE}"
    "--bridge=${DA_BRIDGE}"
    "--CPUS=${DA_VCPUS}"
    "--MEM=${DA_MEMORY_MB}"
    "--DISKSIZE=${DA_DISK_GB}"
    "--nodownload=${DA_NODOWNLOAD}"
    "--installdir=${DA_INSTALL_DIR}"
    "--ip=${DA_IP}"
    "--netmask=${DA_NETMASK}"
    "--gw=${DA_GW}"
    "--dns=${DA_DNS}"
  )
  CMD="Deploy ${DA_HOSTNAME} (${_DP_VERSION}) from ${DA_IMAGE_DIR}; credentials omitted"

  dp_deploy_preflight "DA" "${DA_HOSTNAME}" "${QCOW2_PATH}" "${DP_SCRIPT_PATH}" "${DA_INSTALL_DIR}" "${DA_DISK_GB}" || return 1
    # Final confirmation dialog
    local SUMMARY
    SUMMARY="Deploy DA-master VM with the following settings:

  Hostname        : ${DA_HOSTNAME}
  DP Version      : ${_DP_VERSION}
  CM FQDN(DL IP)  : ${CM_FQDN}
  Host MGT IP     : ${HOST_MGT_IP}
  Bridge          : ${DA_BRIDGE}
  node_role       : ${DA_NODE_ROLE}
  vCPU            : ${DA_VCPUS}
  Memory          : ${DA_MEMORY_GB} GB (${DA_MEMORY_MB} MB)
  Disk Size       : ${DA_DISK_GB} GB
  installdir      : ${DA_INSTALL_DIR}
  VM IP           : ${DA_IP}
  Netmask         : ${DA_NETMASK}
  Gateway         : ${DA_GW}
  DNS             : ${DA_DNS}
  nodownload      : ${DA_NODOWNLOAD}
  Script Path     : ${DP_SCRIPT_PATH}

Execute virt_deploy_uvp_centos.sh with the above settings?"

    # Calculate dialog size dynamically and center message
    # Temporarily disable set -e to handle cancel gracefully
    set +e
    whiptail_yesno "STEP 11 - DA Deployment" "${SUMMARY}"
    local confirm_rc=$?
    set -e

    if [[ ${confirm_rc} -ne 0 ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] User canceled DA-master deploy."
        return 2  # Return 2 to indicate cancellation
    fi

    echo
  local -a cluster_vms=()
  local domain_list vm
  domain_list=$(virsh list --all --name) || return 1
  while IFS= read -r vm; do
    [[ "$vm" == da-* ]] && cluster_vms+=("$vm")
  done <<< "$domain_list"
  if ((${#cluster_vms[@]})); then
    confirm_destroy_vm_batch "STEP 11 - DA deployment" "$(printf '%s\n' "${cluster_vms[@]}")" "DA" || return 2
  fi
  if [[ "${_DRY_RUN}" == 0 ]]; then
    dp_deploy_preflight "DA" "${DA_HOSTNAME}" "${QCOW2_PATH}" "${DP_SCRIPT_PATH}" "${DA_INSTALL_DIR}" "${DA_DISK_GB}" || return 1
    [[ "$(virsh list --all --name)" == "$domain_list" ]] || return 1
    for vm in "${cluster_vms[@]}"; do cleanup_dl_da_vm_and_images "$vm" "$DL_INSTALL_DIR" "$DA_INSTALL_DIR" 0 || return 1; done
    [[ ! -e "${DA_IMAGE_DIR}/${DA_HOSTNAME}" ]] || { log '[ERROR] Unassociated VM directory exists; refusing implicit overwrite.'; return 1; }
    save_config || return 1
  fi
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] Running DA-master deploy command:"
    echo "  ${CMD}"
    echo

    if [ "${_DRY_RUN}" -eq 1 ]; then
        echo "[DRY_RUN] Not executing the above command."
        whiptail_msgbox "STEP 11 - DA Deployment (DRY RUN)" "DRY_RUN mode.\n\nOnly printed the command below without executing it.\n\n${CMD}" 20 80
        if type mark_step_done >/dev/null 2>&1; then
            mark_step_done "${STEP_ID}"
        fi
        return 0
    fi

    # Actual execution
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] Would execute: ${CMD}"
        log "[DRY-RUN] DA-master VM deployment skipped in DRY_RUN mode"
    else
        (cd "${DA_IMAGE_DIR}" && sudo bash "${DP_SCRIPT_PATH}" -- "${deploy_args[@]}")
        local RC=$?

        if [ ${RC} -ne 0 ]; then
            whiptail_msgbox "STEP 11 - DA Deployment" "virt_deploy_uvp_centos.sh exited with error code ${RC}.\n\nPlease check the status using virsh list, virsh console ${DA_HOSTNAME}, etc." 14 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DA-master deploy failed with RC=${RC}."
            return ${RC}
        fi
    fi

    # Simple validation: VM definition existence / status
    if virsh dominfo "${DA_HOSTNAME}" >/dev/null 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] DA-master VM '${DA_HOSTNAME}' successfully created/updated."
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 11] WARNING: virt_deploy script finished, but virsh dominfo ${DA_HOSTNAME} failed."
    fi

    dp_wait_running "${DA_HOSTNAME}" || return 1

    local step11_summary
    step11_summary=$(cat <<EOF
═══════════════════════════════════════════════════════════
  STEP 11: DA-master VM Deployment - Complete
═══════════════════════════════════════════════════════════

✅ DEPLOYMENT STATUS:
  • DA-master VM (${DA_HOSTNAME}) deployment completed
  • VM configuration: UEFI boot, NAT network (virbr0)
  • Initial boot may take time due to Cloud-Init operations

📊 VERIFICATION COMMANDS:
  • Check VM status:     virsh list --all
  • View VM console:     virsh console ${DA_HOSTNAME}
  • Check VM info:       virsh dominfo ${DA_HOSTNAME}
  • View VM XML:         virsh dumpxml ${DA_HOSTNAME}

⚠️  IMPORTANT NOTES:
  • VM may take several minutes to complete initial boot
  • Cloud-Init will configure network and system settings
  • Monitor console output for any errors during boot
  • If VM fails to start, check logs: ${LOG_FILE}

🔧 TROUBLESHOOTING:
  • If VM doesn't start:
    1. Check: virsh list --all
    2. Check: virsh dominfo ${DA_HOSTNAME}
    3. Review logs: ${LOG_FILE}
    4. Verify disk space: df -h /stellar/da
  • If network issues:
    1. Verify libvirt hooks: /etc/libvirt/hooks/qemu
    2. Check iptables rules: iptables -t nat -L
    3. Verify virbr0: virsh net-info default

📝 NEXT STEPS:
  • Wait for VM to complete initial boot
  • Verify VM is accessible via console
  • Proceed to STEP 12 (SR-IOV / CPU Affinity Configuration)
EOF
)
    whiptail_msgbox "STEP 11 - DA Deployment Complete" "${step11_summary}"

    if type mark_step_done >/dev/null 2>&1; then
        mark_step_done "${STEP_ID}"
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 11. DA-master VM deployment ====="
    echo
}


###############################################################################
# STEP 12 – SR-IOV VF Passthrough + CPU Affinity + CD-ROM removal + DL data LV
###############################################################################
#######################################
# STEP 12 - Bridge Mode Attach
#######################################
step_12_bridge_attach_legacy() {
    local STEP_ID="12_bridge_attach"

    echo
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 12. Bridge Attach + CPU Affinity + CD-ROM removal + DL data LV ====="

    # Load config
    if type load_config >/dev/null 2>&1; then
        load_config
    fi

    local _DRY="${DRY_RUN:-0}"

    # Auto-detect VM names: if DL_HOSTNAME/DL_VM_NAME not set, look in virsh list
    local DL_VM="${DL_HOSTNAME:-${DL_VM_NAME:-}}"
    local DA_VM="${DA_HOSTNAME:-${DA_VM_NAME:-}}"

    # Auto-detect DL_VM
    if [[ -z "${DL_VM}" ]]; then
        log "[STEP 12 Bridge] DL_HOSTNAME/DL_VM_NAME not set, auto-detecting DL VM from virsh list"
        DL_VM=$(virsh list --all --name 2>/dev/null | grep -E "^dl-" | head -n1 || echo "")
        if [[ -n "${DL_VM}" ]]; then
            log "[STEP 12 Bridge] Auto-detected DL VM: ${DL_VM}"
        else
            DL_VM="dl-master"
            log "[STEP 12 Bridge] No DL VM found, using default: ${DL_VM}"
        fi
    fi
    
    # Auto-detect DA_VM
    if [[ -z "${DA_VM}" ]]; then
        log "[STEP 12 Bridge] DA_HOSTNAME/DA_VM_NAME not set, auto-detecting DA VM from virsh list"
        DA_VM=$(virsh list --all --name 2>/dev/null | grep -E "^da-" | head -n1 || echo "")
        if [[ -n "${DA_VM}" ]]; then
            log "[STEP 12 Bridge] Auto-detected DA VM: ${DA_VM}"
        else
            DA_VM="da-master"
            log "[STEP 12 Bridge] No DA VM found, using default: ${DA_VM}"
        fi
    fi
    
    local bridge_name="${CLUSTER_BRIDGE_NAME:-br-cluster}"
    local cluster_nic
  cluster_nic="$(resolve_ifname_by_identity "${CLTR0_NIC_PCI:-}" "${CLTR0_NIC_MAC:-}")" || return 1
  cluster_nic="${cluster_nic:-${CLTR0_NIC_EFFECTIVE:-cltr0}}"

  dp_step12_preflight "$DL_VM" "$DA_VM" BRIDGE || return 1
  local cpu_plan
  cpu_plan=$(dp_step12_cpu_plan "$DL_VM" "$DA_VM") || { log '[ERROR] VM CPU topology is invalid.'; return 1; }
  if [[ "${_DRY}" == 0 ]]; then
    [[ -b /dev/mapper/vg_dl-lv_dl ]] || { log '[ERROR] DL data LV is missing.'; return 1; }
    virsh dominfo "$DL_VM" >/dev/null 2>&1 || return 1
    virsh dominfo "$DA_VM" >/dev/null 2>&1 || return 1
  fi
    # Execution start confirmation
    local start_msg
    if [[ "${_DRY}" -eq 1 ]]; then
        start_msg="STEP 12: Bridge Attach + CPU Affinity Configuration (DRY RUN)

This will simulate the following operations:
  • Bridge interface (${bridge_name}) attach to ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration (CPU pinning)
  • NUMA memory interleave configuration
  • DL data disk attach (if applicable)
  • CD-ROM removal

⚠️  DRY RUN MODE: No actual changes will be made.

Do you want to continue?"
    else
        start_msg="STEP 12: Bridge Attach + CPU Affinity Configuration

This will perform the following operations:
  • Attach bridge interface (${bridge_name}) to ${DL_VM} and ${DA_VM}
  • Configure CPU pinning (CPU Affinity)
  • Apply NUMA memory interleave configuration
  • Attach DL data disk (if applicable)
  • Remove CD-ROM devices

⚠️  IMPORTANT: VMs will be shut down during this process.

Do you want to continue?"
    fi

    # Calculate dialog size dynamically
    local dialog_dims
    dialog_dims=$(calc_dialog_size 18 85)
    local dialog_height dialog_width
    read -r dialog_height dialog_width <<< "${dialog_dims}"
    local centered_msg
    centered_msg=$(center_message "${start_msg}")

    if ! whiptail --title "STEP 12 Execution Confirmation" \
                  --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
    then
        log "User canceled STEP 12 execution."
    return 2
    fi

    ###########################################################################
    # 1. DL/DA VM shutdown (wait until completely shut down)
    ###########################################################################
    log "[STEP 12 Bridge] Requesting DL/DA VM shutdown"

    for vm in "${DL_VM}" "${DA_VM}"; do
        if virsh dominfo "${vm}" >/dev/null 2>&1; then
            local state
            state="$(virsh dominfo "${vm}" | awk -F': +' '/State/ {print $2}')"
            if [[ "${state}" != "shut off" ]]; then
                log "[STEP 12 Bridge] Requesting ${vm} shutdown"
                (( _DRY )) || virsh shutdown "${vm}" || return 1
            else
                log "[STEP 12 Bridge] ${vm} is already in shut off state"
            fi
        else
            log "[STEP 12 Bridge] ${vm} VM not found → skipping shutdown"
        fi
    done

    local timeout=180
    local interval=5
    local elapsed=0

    while (( _DRY == 0 && elapsed < timeout )); do
        local all_off=1
        for vm in "${DL_VM}" "${DA_VM}"; do
            if virsh dominfo "${vm}" >/dev/null 2>&1; then
                local st
                st="$(virsh dominfo "${vm}" | awk -F': +' '/State/ {print $2}')"
                if [[ "${st}" != "shut off" ]]; then
                    all_off=0
                fi
            fi
        done

        if (( all_off )); then
            log "[STEP 12 Bridge] All DL/DA VMs are now in shut off state."
            break
        fi

        if (( elapsed == 60 || elapsed == 120 )); then
          for vm in "${DL_VM}" "${DA_VM}"; do
            [[ "$(LC_ALL=C virsh domstate "$vm")" == 'shut off' ]] || virsh shutdown "$vm" || return 1
          done
        fi
        sleep "${interval}"
        (( elapsed += interval ))
    done

    if (( elapsed >= timeout )); then
        log "[ERROR] VM shutdown timeout; no further configuration applied."
        return 1
    fi

    ###########################################################################
    # 2. CD-ROM removal (detach all CD-ROM devices, except seed ISO)
    ###########################################################################
    _list_non_seed_cdrom_targets() {
        local vm="$1"
        # Extract cdrom disk sections, exclude seed ISO (required for Cloud-Init)
        # Process each CD-ROM section: if it contains seed ISO, skip it
        virsh dumpxml "${vm}" --inactive 2>/dev/null \
          | grep -B 5 -A 10 -E "device=['\"]cdrom['\"]" \
          | awk '
            BEGIN { in_cdrom=0; is_seed=0; target_dev="" }
            /device=['\''"]cdrom['\''"]/ { in_cdrom=1; is_seed=0; target_dev="" }
            /<source.*-seed\.iso/ { is_seed=1 }
            /<target/ {
              if (match($0, /dev=['\''"]([^'\''"]*)['\''"]/, arr)) {
                target_dev=arr[1]
              }
            }
            /<\/disk>/ {
              if (in_cdrom && !is_seed && target_dev != "") {
                print target_dev
              }
              in_cdrom=0
              is_seed=0
              target_dev=""
            }
          ' | sort -u
    }

    _detach_all_cdroms_config() {
        local vm="$1"
        [[ -n "${vm}" ]] || return 0
        virsh dominfo "${vm}" >/dev/null 2>&1 || return 0

        # Get only non-seed CD-ROM devices (seed ISO is required for Cloud-Init)
        local devs
        devs="$(_list_non_seed_cdrom_targets "${vm}" || true)"
        [[ -n "${devs}" ]] || return 0

        local dev
        while IFS= read -r dev; do
            [[ -n "${dev}" ]] || continue
            if [[ "${_DRY}" -eq 1 ]]; then
                log "[DRY-RUN] virsh detach-disk ${vm} ${dev} --config"
            else
                virsh detach-disk "${vm}" "${dev}" --config >/dev/null 2>&1 || true
                log "[STEP 12 Bridge] ${vm}: CD-ROM(${dev}) detach attempt completed (seed ISO preserved)"
            fi
        done <<< "${devs}"
    }

    _detach_all_cdroms_config "${DL_VM}"
    _detach_all_cdroms_config "${DA_VM}"

    ###########################################################################
    # 2.2. Detach all hostdev devices (SR-IOV remnants)
    ###########################################################################
    _detach_all_hostdevs_config() {
        local vm="$1"
        [[ -n "${vm}" ]] || return 0
        virsh dominfo "${vm}" >/dev/null 2>&1 || return 0

        local xml tmpdir files
        xml="$(virsh dumpxml "${vm}" --inactive 2>/dev/null || true)"
        [[ -n "${xml}" ]] || return 0

        tmpdir="$(mktemp -d)"
        echo "${xml}" | awk -v dir="${tmpdir}" '
          /<hostdev / { in_block=1; c++; file=dir "/hostdev_" c ".xml" }
          in_block { print > file }
          /<\/hostdev>/ { in_block=0 }
        '

        files="$(ls -1 "${tmpdir}"/hostdev_*.xml 2>/dev/null || true)"
        if [[ -z "${files}" ]]; then
            rm -rf "${tmpdir}"
            return 0
        fi

        local f
        for f in ${files}; do
            if [[ "${_DRY}" -eq 1 ]]; then
                log "[DRY-RUN] virsh detach-device ${vm} ${f} --config"
            else
                if virsh detach-device "${vm}" "${f}" --config >/dev/null 2>&1; then
                    log "[STEP 12 Bridge] ${vm}: hostdev detach (--config) completed"
                else
                    log "[ERROR] ${vm}: hostdev detach failed (config)"
          rm -rf -- "${tmpdir}"
          return 1
                fi
            fi
        done

        rm -rf "${tmpdir}"
    }

    _detach_all_hostdevs_config "${DL_VM}" || return 1
    _detach_all_hostdevs_config "${DA_VM}" || return 1

    ###########################################################################
    # 2.5. Bridge runtime creation/UP guarantee (NO-CARRIER allowed)
    # Ensure bridge is created/up at runtime right before VM attach
    ###########################################################################
    log "[STEP 12 Bridge] Ensuring bridge ${bridge_name} is ready for VM attach (NO-CARRIER allowed)"

    if ! ensure_bridge_up_no_carrier_ok "${bridge_name}" "${cluster_nic}"; then
        log "[ERROR] Failed to ensure bridge ${bridge_name} is ready for VM attach"
        whiptail_msgbox "STEP 12 - Bridge Mode Error" \
          "Failed to ensure bridge ${bridge_name} is ready for VM attach.\n\nPlease check bridge configuration and permissions." \
          12 80
        return 1
    fi

    ###########################################################################
    # 3. Bridge attach (virsh attach-interface --type bridge)
    ###########################################################################
    _attach_bridge_to_vm() {
        local vm="$1"
        local bridge="$2"

        if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
            return 0
        fi

        # Check if bridge interface is already attached
        if virsh dumpxml "${vm}" 2>/dev/null | grep -q "source bridge='${bridge}'"; then
            log "[STEP 12 Bridge] ${vm}: Bridge ${bridge} is already attached → skipping"
            return 0
        fi

        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] virsh attach-interface ${vm} --type bridge --source ${bridge} --model virtio --config"
        else
            local out
            if ! out="$(virsh attach-interface "${vm}" --type bridge --source "${bridge}" --model virtio --config 2>&1)"; then
                log "[ERROR] ${vm}: virsh attach-interface failed (bridge=${bridge})"
                log "[ERROR] virsh message:"
                while IFS= read -r line; do
                    log "  ${line}"
                done <<< "${out}"
                return 1
            else
                log "[STEP 12 Bridge] ${vm}: Bridge ${bridge} attach (--config) completed"
            fi
        fi
    }

    _attach_bridge_to_vm "${DL_VM}" "${bridge_name}" || return 1
    _attach_bridge_to_vm "${DA_VM}" "${bridge_name}" || return 1

    ###########################################################################
    # 4. CPU Affinity (virsh vcpupin --config)
    ###########################################################################
    # Check NUMA node count - skip CPU Affinity if only 1 NUMA node exists
    local numa_node_count
    numa_node_count=2 # NUMA 0 and 1 verified by dp_step12_cpu_plan
    
    if [[ -z "${numa_node_count}" ]] || [[ "${numa_node_count}" == "0" ]]; then
        # Fallback: try numactl if available
        if command -v numactl >/dev/null 2>&1; then
            numa_node_count=$(numactl --hardware 2>/dev/null | grep "available:" | awk '{print $2}' || echo "1")
        else
            numa_node_count="1"
        fi
    fi
    
    if [[ "${numa_node_count}" == "1" ]]; then
        log "[STEP 12 Bridge] System has only 1 NUMA node → skipping CPU Affinity configuration"
    else
        local DL_CPUS_LIST=""
        local DA_CPUS_LIST=""

        local c
        DL_CPUS_LIST="$(dp_plan_value "$cpu_plan" DL_CPU_IDS | tr ',' ' ')"
        DA_CPUS_LIST="$(dp_plan_value "$cpu_plan" DA_CPU_IDS | tr ',' ' ')"

        _apply_cpu_affinity_vm() {
            local vm="$1"
            local cpus_list="$2"

            if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
                return 0
            fi
            [[ -n "${cpus_list}" ]] || return 0

            # Maximum vCPU count (designed as DL=42, DA=46, but check based on actual XML)
            local max_vcpus
            max_vcpus="$(virsh vcpucount "${vm}" --maximum --config 2>/dev/null || echo 0)"

            if [[ "${max_vcpus}" -eq 0 ]]; then
                log "[WARN] ${vm}: Unable to determine vCPU count → skipping CPU Affinity"
                return 0
            fi

            # Convert cpus_list to array
            local arr=()
            for c in ${cpus_list}; do
                arr+=("${c}")
            done

            if [[ "${#arr[@]}" -lt "${max_vcpus}" ]]; then
                log "[WARN] ${vm}: Specified CPU list count(${#arr[@]}) is less than maximum vCPU(${max_vcpus})."
                max_vcpus="${#arr[@]}"
            fi

            local i
            for (( i=0; i<max_vcpus; i++ )); do
                local pcpu="${arr[$i]}"
                if [[ "${_DRY}" -eq 1 ]]; then
                    log "[DRY-RUN] virsh vcpupin ${vm} ${i} ${pcpu} --config"
                else
                    if virsh vcpupin "${vm}" "${i}" "${pcpu}" --config >/dev/null 2>&1; then
                        log "[STEP 12 Bridge] ${vm}: vCPU ${i} -> pCPU ${pcpu} pin (--config) completed"
                    else
                        log "[ERROR] vCPU pin failed: ${vm}"
                        return 1
                    fi
                fi
            done
        }

        _apply_cpu_affinity_vm "${DL_VM}" "${DL_CPUS_LIST}" || return 1
        _apply_cpu_affinity_vm "${DA_VM}" "${DA_CPUS_LIST}" || return 1
    fi

    ###########################################################################
    # 5. NUMA memory interleave (virsh numatune --config)
    ###########################################################################
    _apply_numatune_vm() {
        local vm="$1"
        if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
            return 0
        fi

        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] virsh numatune ${vm} --mode interleave --nodeset 0-1 --config"
        else
            if virsh numatune "${vm}" --mode interleave --nodeset 0-1 --config >/dev/null 2>&1; then
                log "[STEP 12 Bridge] ${vm}: numatune mode=interleave nodeset=0-1 (--config) applied"
            else
                log "[ERROR] NUMA configuration failed: ${vm}"
                return 1
            fi
        fi
    }

    _apply_numatune_vm "${DL_VM}" || return 1
    _apply_numatune_vm "${DA_VM}" || return 1

    ###########################################################################
    # 6. DL data disk (LV) attach (vg_dl/lv_dl → vdb, --config)
    ###########################################################################
    local DATA_LV="/dev/mapper/vg_dl-lv_dl"

    # Helper: extract the full <disk>...</disk> XML block that contains target dev='vdb'
    # NOTE: In libvirt XML, <source ...> often appears BEFORE <target ...>,
    # so parsing with `grep -A ... "target dev='vdb'"` is unreliable.
    # Args:
    #   $1: vm name
    #   $2: 0=live XML, 1=inactive XML
    get_vdb_disk_block() {
        local vm_name="$1"
        local inactive="${2:-0}"
        if [[ -z "${vm_name}" ]]; then
            return 1
        fi

        local dump_cmd=(virsh dumpxml "${vm_name}")
        if [[ "${inactive}" -eq 1 ]]; then
            dump_cmd+=(--inactive)
        fi

        "${dump_cmd[@]}" 2>/dev/null | awk '
            BEGIN { in_disk=0; buf="" }
            /<disk[ >]/ { in_disk=1; buf=$0 ORS; next }
            in_disk {
                buf = buf $0 ORS
                if ($0 ~ /<\/disk>/) {
                    if (buf ~ /<target[[:space:]]+dev=.vdb./) { print buf; exit }
                    in_disk=0; buf=""
                }
            }
        '
    }

    if [[ -e "${DATA_LV}" ]]; then
        if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
            if [[ "${_DRY}" -eq 1 ]]; then
                log "[DRY-RUN] virsh attach-disk ${DL_VM} ${DATA_LV} vdb --config"
            else
                if [[ -n "$(get_vdb_disk_block "${DL_VM}" 0 || true)" ]]; then
                    log "[STEP 12 Bridge] ${DL_VM} vdb already exists → skipping data disk attach"
                else
                    if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                        log "[STEP 12 Bridge] ${DL_VM} data disk(${DATA_LV}) attached as vdb (--config) completed"
                    else
                        log "[ERROR] DL data disk attach failed"
                        return 1
                    fi
                fi
            fi
        else
            log "[STEP 12 Bridge] ${DL_VM} VM not found → skipping DL data disk attach"
        fi
    else
        log "[STEP 12 Bridge] ${DATA_LV} does not exist; skipping DL data disk attach."
    fi

    ###########################################################################
    # 7. DL/DA VM restart
    ###########################################################################
    ensure_vm_bridges_ready() {
        local vm_name="$1"
        local bridges
        if ! virsh dominfo "${vm_name}" >/dev/null 2>&1; then
            return 0
        fi
        bridges="$(virsh dumpxml "${vm_name}" --inactive 2>/dev/null | grep -o "bridge='[^']*'" | cut -d"'" -f2 | sort -u || true)"
        if [[ -z "${bridges}" ]]; then
            return 0
        fi
        local br
        for br in ${bridges}; do
            if ! ip link show dev "${br}" >/dev/null 2>&1; then
                log "[STEP 12 Bridge] Bridge ${br} required by ${vm_name} but missing; creating it"
                ensure_bridge_up_no_carrier_ok "${br}" "" || return 1
            fi
        done
        return 0
    }

    ensure_vm_bridges_ready "${DL_VM}" || return 1
    ensure_vm_bridges_ready "${DA_VM}" || return 1

    for vm in "${DL_VM}" "${DA_VM}"; do
        if virsh dominfo "${vm}" >/dev/null 2>&1; then
            log "[STEP 12 Bridge] ${vm} start request"
            (( _DRY )) || virsh start "${vm}" || return 1
        fi
    done

    # Wait 5 seconds after VM start
    if [[ "${_DRY}" -eq 0 ]]; then
        log "[STEP 12 Bridge] Waiting 5 seconds after DL/DA VM start (vCPU state stabilization)"
        sleep 5
    fi

    ###########################################################################
  dp_verify_step12 "$DL_VM" "$DA_VM" BRIDGE "${CLUSTER_BRIDGE_NAME:-br-cluster}" || return 1

    # 8. Basic verification results
    ###########################################################################
    local result_file="/tmp/step12_bridge_result.txt"
    rm -f "${result_file}"

    if [[ "${_DRY}" -eq 1 ]]; then
        {
            echo "===== DRY-RUN MODE: Simulation Results ====="
            echo
            echo "📊 SIMULATED OPERATIONS:"
            echo "  • Bridge interface attach to ${DL_VM} and ${DA_VM}"
            echo "  • CPU Affinity configuration"
            echo "  • NUMA memory interleave configuration"
            echo "  • DL data disk attach (if applicable)"
            echo
            echo "ℹ️  In real execution mode, the following would occur:"
            echo "  1. Bridge ${bridge_name} would be attached to ${DL_VM} and ${DA_VM}"
            echo "  2. CPU pinning would be applied"
            echo "  3. NUMA configuration would be applied"
            echo "  4. Data disk would be attached to ${DL_VM} (if available)"
            echo
            echo "📋 EXPECTED CONFIGURATION:"
            echo "  • Bridge: ${bridge_name}"
            echo "  • DL VM: ${DL_VM}"
            echo "  • DA VM: ${DA_VM}"
        } > "${result_file}"
    else
        {
            echo "===== DL vcpuinfo (${DL_VM}) ====="
            if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
                virsh vcpuinfo "${DL_VM}" 2>&1
            else
                echo "VM ${DL_VM} not found"
            fi
            echo
            echo "===== DA vcpuinfo (${DA_VM}) ====="
            if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
                virsh vcpuinfo "${DA_VM}" 2>&1
            else
                echo "VM ${DA_VM} not found"
            fi
            echo
            echo "===== DL bridge interface (${DL_VM}) ====="
            if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
                virsh dumpxml "${DL_VM}" | grep -A 5 "source bridge='${bridge_name}'" || echo "Bridge ${bridge_name} not found in XML"
            else
                echo "VM ${DL_VM} not found"
            fi
            echo
            echo "===== DA bridge interface (${DA_VM}) ====="
            if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
                virsh dumpxml "${DA_VM}" | grep -A 5 "source bridge='${bridge_name}'" || echo "Bridge ${bridge_name} not found in XML"
            else
                echo "VM ${DA_VM} not found"
            fi
        } > "${result_file}"
    fi

    # Execution completion message box
    local completion_msg
    if [[ "${_DRY}" -eq 1 ]]; then
        completion_msg="STEP 12: Bridge Attach + CPU Affinity Configuration (DRY RUN) Completed

✅ Simulation Summary:
  • Bridge interface (${bridge_name}) attach simulation for ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration simulation
  • NUMA memory interleave configuration simulation
  • DL data disk attach simulation (if applicable)
  • CD-ROM removal simulation

⚠️  DRY RUN MODE: No actual changes were made.

📋 What Would Have Been Applied:
  • Bridge interface (${bridge_name}) would be attached to VMs
  • CPU pinning would be configured
  • NUMA memory interleave would be applied
  • Data disk would be attached to ${DL_VM} (if available)
  • CD-ROM devices would be removed

💡 Next Steps:
  Set DRY_RUN=0 and rerun STEP 12 to apply actual configurations.
  Detailed simulation results are available in the log."
    else
        completion_msg="STEP 12: Bridge Attach + CPU Affinity Configuration Completed

✅ Configuration Summary:
  • Bridge interface (${bridge_name}) attached to ${DL_VM} and ${DA_VM}
  • CPU Affinity (CPU pinning) configured
  • NUMA memory interleave applied
  • DL data disk attached (if applicable)
  • CD-ROM devices removed

✅ VMs Status:
  • ${DL_VM} and ${DA_VM} have been restarted with new configurations
  • All bridge and CPU affinity settings are now active

📋 Verification:
  • Check VM CPU pinning: virsh vcpuinfo ${DL_VM}
  • Check bridge interface: virsh dumpxml ${DL_VM} | grep '${bridge_name}'
  • Check NUMA configuration: virsh numatune ${DL_VM}
  • Verify data disk: virsh dumpxml ${DL_VM} | awk '/<disk[ >]/{d=1;b=$0 ORS;next} d{b=b $0 ORS; if($0~/<\\\/disk>/){ if(b~/<target[[:space:]]+dev=.vdb./){print b; exit} d=0;b=\"\"}}'

💡 Note:
  VMs are ready for use with bridge interface and CPU affinity enabled."
    fi

    # Calculate dialog size dynamically
    local dialog_dims
    dialog_dims=$(calc_dialog_size 22 90)
    local dialog_height dialog_width
    read -r dialog_height dialog_width <<< "${dialog_dims}"

    whiptail_msgbox "STEP 12 - Configuration Complete" "${completion_msg}" "${dialog_height}" "${dialog_width}"

    if [[ "${_DRY}" -eq 1 ]]; then
        # Read result file content and display in message box
        local dry_run_content
        if [[ -f "${result_file}" ]]; then
            dry_run_content=$(cat "${result_file}")
            # Calculate dialog size dynamically
            local dry_dialog_dims
            dry_dialog_dims=$(calc_dialog_size 20 90)
            local dry_dialog_height dry_dialog_width
            read -r dry_dialog_height dry_dialog_width <<< "${dry_dialog_dims}"
            whiptail_msgbox "STEP 12 – Bridge Attach / CPU Affinity / DL data LV (DRY-RUN)" "${dry_run_content}" "${dry_dialog_height}" "${dry_dialog_width}"
        fi
    else
        show_textbox "STEP 12 – Bridge Attach / CPU Affinity / DL data LV verification results" "${result_file}" || true
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 12. Bridge Attach + CPU Affinity + CD-ROM removal + DL data LV ====="
    echo
}

step_12_sriov_cpu_affinity() {
    local STEP_ID="12_sriov_cpu_affinity"

    echo
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 12. SR-IOV + CPU Affinity + CD-ROM removal + DL data LV ====="

    # Load config
    if type load_config >/dev/null 2>&1; then
        load_config
    fi

    # DP_VERSION gate:
    #   - <= 6.2.0      : keep existing legacy DP-Installer logic unchanged
    #   - 6.2.1 ~ 6.4.x: use compatibility Step 12 path
    #   - >= 6.5.0      : use the same Step 12 tuning path without legacy UEFI regeneration
   local ver="${DP_VERSION:-}"
    # Sanitize DP_VERSION: remove quotes and whitespace
    ver="$(echo "$ver" | tr -d '\"' | xargs)"

    # Validate DP_VERSION: if empty or invalid, abort to prevent legacy step execution
    if [[ -z "${ver}" ]]; then
      log "[ERROR] DP_VERSION is empty or invalid: '${DP_VERSION}' -> cannot select correct Step 12 logic"
      whiptail_msgbox "STEP 12 - Configuration Error" "DP_VERSION is not set.\nSet it in Settings and rerun." 12 70
      return 1
    fi

    # Compare version (after sanitization)
    if version_ge "${ver}" "6.2.1"; then
      step_12_sriov_cpu_affinity_v621
      local v621_rc=$?
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 12. SR-IOV + CPU Affinity + CD-ROM removal + DL data LV ====="
      echo
      return ${v621_rc}
    fi

    # Safety check: if version comparison failed but we're here, log warning
    # This should not happen if DP_VERSION is properly set, but provides safety net
    if ! version_ge "${ver}" "6.2.0" 2>/dev/null; then
      log "[WARN] DP_VERSION '${ver}' may be invalid or < 6.2.0, but continuing with legacy Step 12"
    fi

    local _DRY="${DRY_RUN:-0}"

    # Auto-detect VM names: if DL_HOSTNAME/DL_VM_NAME not set, look in virsh list
    local DL_VM="${DL_HOSTNAME:-${DL_VM_NAME:-}}"
    local DA_VM="${DA_HOSTNAME:-${DA_VM_NAME:-}}"

    # Auto-detect DL_VM
    if [[ -z "${DL_VM}" ]]; then
        log "[STEP 12] DL_HOSTNAME/DL_VM_NAME not set, auto-detecting DL VM from virsh list"
        DL_VM=$(virsh list --all --name 2>/dev/null | grep -E "^dl-" | head -n1 || echo "")
        if [[ -n "${DL_VM}" ]]; then
            log "[STEP 12] Auto-detected DL VM: ${DL_VM}"
        else
            DL_VM="dl-master"
            log "[STEP 12] No DL VM found, using default: ${DL_VM}"
        fi
    fi

    # Auto-detect DA_VM
    if [[ -z "${DA_VM}" ]]; then
        log "[STEP 12] DA_HOSTNAME/DA_VM_NAME not set, auto-detecting DA VM from virsh list"
        DA_VM=$(virsh list --all --name 2>/dev/null | grep -E "^da-" | head -n1 || echo "")
        if [[ -n "${DA_VM}" ]]; then
            log "[STEP 12] Auto-detected DA VM: ${DA_VM}"
        else
            DA_VM="da-master"
            log "[STEP 12] No DA VM found, using default: ${DA_VM}"
        fi
    fi
  dp_step12_preflight "$DL_VM" "$DA_VM" "${CLUSTER_NIC_TYPE:-BRIDGE}" /sys allow-empty || return 1
  local cpu_plan
  cpu_plan=$(dp_step12_cpu_plan "$DL_VM" "$DA_VM") || { log '[ERROR] VM CPU topology is invalid.'; return 1; }
  if [[ "${_DRY}" == 0 ]]; then
    [[ -b /dev/mapper/vg_dl-lv_dl ]] || { log '[ERROR] DL data LV is missing.'; return 1; }
    virsh dominfo "$DL_VM" >/dev/null 2>&1 || return 1
    virsh dominfo "$DA_VM" >/dev/null 2>&1 || return 1
  fi

    ###########################################################################
    # Cluster Interface Type branching
    ###########################################################################
    local cluster_nic_type="${CLUSTER_NIC_TYPE:-BRIDGE}"

    if [[ "${cluster_nic_type}" == "BRIDGE" ]]; then
      log "[STEP 12] Cluster Interface Type: BRIDGE - Executing bridge attach only"
      step_12_bridge_attach_legacy
      local legacy_bridge_rc=$?
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 12. SR-IOV + CPU Affinity + CD-ROM removal + DL data LV ====="
      echo
      return ${legacy_bridge_rc}
    elif [[ "${cluster_nic_type}" == "SRIOV" ]]; then
      log "[STEP 12] Cluster Interface Type: SRIOV - Executing SR-IOV VF passthrough"
      # Execution start confirmation
      local start_msg
      if [[ "${_DRY}" -eq 1 ]]; then
        start_msg="STEP 12: SR-IOV + CPU Affinity Configuration (DRY RUN)

This will simulate the following operations:
  • SR-IOV VF PCI passthrough to ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration (CPU pinning)
  • NUMA memory interleave configuration
  • DL data disk attach (if applicable)
  • CD-ROM removal

⚠️  DRY RUN MODE: No actual changes will be made.

Do you want to continue?"
      else
        start_msg="STEP 12: SR-IOV + CPU Affinity Configuration

This will perform the following operations:
  • Attach SR-IOV VF PCI devices to ${DL_VM} and ${DA_VM}
  • Configure CPU pinning (CPU Affinity)
  • Apply NUMA memory interleave configuration
  • Attach DL data disk (if applicable)
  • Remove CD-ROM devices

⚠️  IMPORTANT: VMs will be shut down during this process.

Do you want to continue?"
      fi

      # Calculate dialog size dynamically
      local dialog_dims
      dialog_dims=$(calc_dialog_size 18 85)
      local dialog_height dialog_width
      read -r dialog_height dialog_width <<< "${dialog_dims}"
      local centered_msg
      centered_msg=$(center_message "${start_msg}")

      if ! whiptail --title "STEP 12 Execution Confirmation" \
                    --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
      then
        log "User canceled STEP 12 execution."
    return 2
      fi
      if [[ "${_DRY}" == 0 ]]; then
        dp_cluster_prepare_vfs || { whiptail_msgbox "STEP 12 - SR-IOV" "VF initialization failed. Check the cluster PF state and kernel log." 12 75; return 1; }
        dp_step12_preflight "$DL_VM" "$DA_VM" SRIOV || return 1
        dp_cluster_persist_vfs || return 1
        dp_cluster_clean_early_vf_rules || return 1
      fi
      # Continue with existing SR-IOV logic below
    else
      log "[ERROR] Unknown CLUSTER_NIC_TYPE: ${cluster_nic_type}"
    return 1
      # Execution start confirmation
      local start_msg
      if [[ "${_DRY}" -eq 1 ]]; then
        start_msg="STEP 12: SR-IOV + CPU Affinity Configuration (DRY RUN)

This will simulate the following operations:
  • SR-IOV VF PCI passthrough to ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration (CPU pinning)
  • NUMA memory interleave configuration
  • DL data disk attach (if applicable)
  • CD-ROM removal

⚠️  DRY RUN MODE: No actual changes will be made.

Do you want to continue?"
      else
        start_msg="STEP 12: SR-IOV + CPU Affinity Configuration

This will perform the following operations:
  • Attach SR-IOV VF PCI devices to ${DL_VM} and ${DA_VM}
  • Configure CPU pinning (CPU Affinity)
  • Apply NUMA memory interleave configuration
  • Attach DL data disk (if applicable)
  • Remove CD-ROM devices

⚠️  IMPORTANT: VMs will be shut down during this process.

Do you want to continue?"
      fi

      # Calculate dialog size dynamically
      local dialog_dims
      dialog_dims=$(calc_dialog_size 18 85)
      local dialog_height dialog_width
      read -r dialog_height dialog_width <<< "${dialog_dims}"
      local centered_msg
      centered_msg=$(center_message "${start_msg}")

      if ! whiptail --title "STEP 12 Execution Confirmation" \
                    --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
      then
        log "User canceled STEP 12 execution."
    return 2
      fi
      # Continue with existing SR-IOV logic below
    fi

    ###########################################################################
    # PRE-CHECK: cloud-init seed ISO existence (dl-master-seed.iso / da-master-seed.iso)
    #
    # Root cause:
    #   - VM XML references a seed ISO as a cdrom, but the ISO was not created
    #   - or CD-ROM detach logic targets the wrong device name (e.g. hda vs sda)
    #
    # Strategy:
    #   1) Detach *all* cdrom disks in persistent XML (hda/sda/etc.) to prevent start failure.
    #   2) If XML still references a "*-seed.iso" and the file is missing, generate it via cloud-localds.
    ###########################################################################

    _ensure_cloud_localds() {
        if command -v cloud-localds >/dev/null 2>&1; then
            return 0
        fi
        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] cloud-localds not found -> would install: cloud-image-utils"
            return 0
        fi
        log "[STEP 12] cloud-localds not found. Installing cloud-image-utils..."
        apt-get update -y >/dev/null 2>&1 || { log "[ERROR] apt-get update failed"; return 1; }
        apt-get install -y cloud-image-utils >/dev/null 2>&1 || { log "[ERROR] apt-get install cloud-image-utils failed"; return 1; }
        command -v cloud-localds >/dev/null 2>&1 || { log "[ERROR] cloud-localds still not found after install"; return 1; }
        return 0
    }

    _list_non_seed_cdrom_targets() {
        local vm="$1"
        # Extract cdrom disk sections, exclude seed ISO (required for Cloud-Init)
        # Process each CD-ROM section: if it contains seed ISO, skip it
        virsh dumpxml "${vm}" --inactive 2>/dev/null \
          | grep -B 5 -A 10 -E "device=['\"]cdrom['\"]" \
          | awk '
            BEGIN { in_cdrom=0; is_seed=0; target_dev="" }
            /device=['\''"]cdrom['\''"]/ { in_cdrom=1; is_seed=0; target_dev="" }
            /<source.*-seed\.iso/ { is_seed=1 }
            /<target/ {
              if (match($0, /dev=['\''"]([^'\''"]*)['\''"]/, arr)) {
                target_dev=arr[1]
              }
            }
            /<\/disk>/ {
              if (in_cdrom && !is_seed && target_dev != "") {
                print target_dev
              }
              in_cdrom=0
              is_seed=0
              target_dev=""
            }
          ' | sort -u
    }

    _detach_all_cdroms_config() {
        local vm="$1"
        [[ -n "${vm}" ]] || return 0
        virsh dominfo "${vm}" >/dev/null 2>&1 || return 0

        # Get only non-seed CD-ROM devices (seed ISO is required for Cloud-Init)
        local devs
        devs="$(_list_non_seed_cdrom_targets "${vm}" || true)"
        [[ -n "${devs}" ]] || return 0

        local dev
        while IFS= read -r dev; do
            [[ -n "${dev}" ]] || continue
            if [[ "${_DRY}" -eq 1 ]]; then
                log "[DRY-RUN] virsh detach-disk ${vm} ${dev} --config"
            else
                virsh detach-disk "${vm}" "${dev}" --config >/dev/null 2>&1 || true
                log "[STEP 12] ${vm}: CD-ROM(${dev}) detach attempt completed (seed ISO preserved)"
            fi
        done <<< "${devs}"
    }

    _seed_iso_paths_from_xml_inactive() {
        local vm="$1"
        # Extract cdrom disk sections using grep, then find source file (filter for seed.iso)
        virsh dumpxml "${vm}" --inactive 2>/dev/null \
          | grep -A 10 -E "device=['\"]cdrom['\"]" \
          | grep "<source" \
          | sed -n "s/.*file=['\"]\([^'\"]*\)['\"].*/\1/p" \
          | grep -E -- '-seed\.iso$' \
          | sort -u
    }

    _ensure_seed_iso_if_referenced() {
        local vm="$1"
        [[ -n "${vm}" ]] || return 0
        virsh dominfo "${vm}" >/dev/null 2>&1 || return 0

        local seed_list
        seed_list="$(_seed_iso_paths_from_xml_inactive "${vm}" || true)"
        [[ -n "${seed_list}" ]] || return 0

        local seed
        while IFS= read -r seed; do
            [[ -n "${seed}" ]] || continue
            [[ -f "${seed}" ]] && continue

            if [[ "${_DRY}" -eq 1 ]]; then
                log "[DRY-RUN] ${vm}: seed ISO missing (${seed}) -> would generate with cloud-localds"
                continue
            fi

            _ensure_cloud_localds || return 1

            local user_data="/tmp/user-data-${vm}"
            local meta_data="/tmp/meta-data-${vm}"

            echo "instance-id: ${vm}" > "${meta_data}"
            echo "local-hostname: ${vm}" >> "${meta_data}"

            cat > "${user_data}" <<'CLOUD'
#cloud-config
bootcmd:
  - [ growpart, /dev/vda, 1 ]
  - [ resize2fs, /dev/vda1 ]
CLOUD

            log "[STEP 12] ${vm}: generating seed ISO via cloud-localds: ${seed}"
            cloud-localds "${seed}" "${user_data}" "${meta_data}" >/dev/null 2>&1 || { log "[ERROR] ${vm}: cloud-localds failed (${seed})"; return 1; }
            [[ -f "${seed}" ]] || { log "[ERROR] ${vm}: seed ISO still missing after generation (${seed})"; return 1; }
        done <<< "${seed_list}"

        return 0
    }

    ###########################################################################
    # CPU PINNING RULES (NUMA separation)
    # - DL: NUMA node0 (even cores) even numbers between 4~86 → 42 cores (4,6,...,86)
    # - DA: NUMA node1 (odd cores) odd numbers between 5~95 → 46 cores (5,7,...,95)
    #   * Assume NUMA0 cores 0,2 are reserved for host, NUMA1 cores 1,3 are reserved for host
    ###########################################################################
    local DL_CPUS_LIST=""
    local DA_CPUS_LIST=""

    local c
    DL_CPUS_LIST="$(dp_plan_value "$cpu_plan" DL_CPU_IDS | tr ',' ' ')"
    DA_CPUS_LIST="$(dp_plan_value "$cpu_plan" DA_CPU_IDS | tr ',' ' ')"

    log "[STEP 12] DL CPU LIST: ${DL_CPUS_LIST}"
    log "[STEP 12] DA CPU LIST: ${DA_CPUS_LIST}"


    ###########################################################################
    # 1. SR-IOV VF PCI auto-detection
    ###########################################################################
    log "[STEP 12] Auto-detecting SR-IOV VF PCI devices"

    local vf_list
    vf_list="$(dp_cluster_vfs)" || vf_list=""

    if [[ -z "${vf_list}" ]]; then
        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] No SR-IOV VF found, but continuing in DRY_RUN mode"
            vf_list=$'0000:00:00.0\n0000:00:00.1'  # Use placeholder VFs for dry run
        else
            whiptail_msgbox "STEP 12 - SR-IOV" "Failed to detect SR-IOV VF PCI devices.\nPlease check STEP 03 or BIOS settings." 12 70
            log "[STEP 12] No SR-IOV VF found → aborting STEP"
            return 1
        fi
    fi

    log "[STEP 12] Detected VF list:\n${vf_list}"

    local DL_VF DA_VF
    DL_VF="$(echo "${vf_list}" | sed -n '1p')"
    DA_VF="$(echo "${vf_list}" | sed -n '2p')"

    if [[ -z "${DA_VF}" ]]; then
        log "[ERROR] Two VFs on the selected PF are required."
      return 1
    fi

    ###########################################################################
    # 2. DL/DA VM shutdown (wait until completely shut down)
    ###########################################################################
    log "[STEP 12] Requesting DL/DA VM shutdown"

    for vm in "${DL_VM}" "${DA_VM}"; do
        if virsh dominfo "${vm}" >/dev/null 2>&1; then
            local state
            state="$(virsh dominfo "${vm}" | awk -F': +' '/State/ {print $2}')"
            if [[ "${state}" != "shut off" ]]; then
                log "[STEP 12] Requesting ${vm} shutdown"
                (( _DRY )) || virsh shutdown "${vm}" || return 1
            else
                log "[STEP 12] ${vm} is already in shut off state"
            fi
        else
            log "[STEP 12] ${vm} VM not found → skipping shutdown"
        fi
    done

    local timeout=180
    local interval=5
    local elapsed=0

    while (( _DRY == 0 && elapsed < timeout )); do
        local all_off=1
        for vm in "${DL_VM}" "${DA_VM}"; do
            if virsh dominfo "${vm}" >/dev/null 2>&1; then
                local st
                st="$(virsh dominfo "${vm}" | awk -F': +' '/State/ {print $2}')"
                if [[ "${st}" != "shut off" ]]; then
                    all_off=0
                fi
            fi
        done

        if (( all_off )); then
            log "[STEP 12] All DL/DA VMs are now in shut off state."
            break
        fi

        if (( elapsed == 60 || elapsed == 120 )); then
          for vm in "${DL_VM}" "${DA_VM}"; do
            [[ "$(LC_ALL=C virsh domstate "$vm")" == 'shut off' ]] || virsh shutdown "$vm" || return 1
          done
        fi
        sleep "${interval}"
        (( elapsed += interval ))
    done

    if (( elapsed >= timeout )); then
        log "[ERROR] VM shutdown timeout; no further configuration applied."
        return 1
    fi

    ###########################################################################
    # 3. CD-ROM removal (robust: detach all cdrom targets found in persistent XML)
    ###########################################################################
    _detach_all_cdroms_config "${DL_VM}"
    _detach_all_cdroms_config "${DA_VM}"

    # If a seed ISO is still referenced (or detach failed), ensure it exists before start.
    _ensure_seed_iso_if_referenced "${DL_VM}" || return 1
    _ensure_seed_iso_if_referenced "${DA_VM}" || return 1

    ###########################################################################
    # 4. VF PCI hostdev attach (virsh attach-device --config)
    ###########################################################################
    _attach_vf_to_vm() {
        local vm="$1"
        local pci="$2"

        if [[ -z "${pci}" ]]; then
            return 0
        fi
        if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
            return 0
        fi

        local domain bus slot func

        # PCI format: DDDD:BB:SS.F  (e.g., 0000:8b:11.0)
        if [[ "${pci}" =~ ^([0-9a-fA-F]{4}):([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\.([0-7])$ ]]; then
            domain="${BASH_REMATCH[1]}"
            bus="${BASH_REMATCH[2]}"
            slot="${BASH_REMATCH[3]}"
            func="${BASH_REMATCH[4]}"
        # Also handle BB:SS.F format (e.g., 8b:11.0)
        elif [[ "${pci}" =~ ^([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\.([0-7])$ ]]; then
            domain="0000"
            bus="${BASH_REMATCH[1]}"
            slot="${BASH_REMATCH[2]}"
            func="${BASH_REMATCH[3]}"
        else
            log "[ERROR] ${vm}: Unsupported PCI address format: ${pci}"
            return 1
        fi

        local d="0x${domain}"
        local b="0x${bus}"
        local s="0x${slot}"
        local f="0x${func}"

        local tmp_xml="/tmp/${vm}_vf.xml"
        cat > "${tmp_xml}" <<EOF
<hostdev mode='subsystem' type='pci' managed='yes'>
  <driver name='vfio'/>
  <source>
    <address domain='${d}' bus='${b}' slot='${s}' function='${f}'/>
  </source>
</hostdev>
EOF

        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] virsh attach-device ${vm} ${tmp_xml} --config"
        else
            local out
            if ! out="$(virsh attach-device "${vm}" "${tmp_xml}" --config 2>&1)"; then
                if echo "${out}" | grep -q "already in the domain configuration"; then
                    log "[STEP 12] ${vm}: VF PCI(${pci}) already attached → skipping"
                else
                    log "[ERROR] ${vm}: virsh attach-device failed (PCI=${pci})"
                    log "[ERROR] virsh message:"
                    while IFS= read -r line; do
                        log "  ${line}"
                    done <<< "${out}"
                fi
            else
                log "[STEP 12] ${vm}: VF PCI(${pci}) hostdev attach (--config) completed"
            fi
        fi
    }


    _attach_vf_to_vm "${DL_VM}" "${DL_VF}" || return 1
    _attach_vf_to_vm "${DA_VM}" "${DA_VF}" || return 1

    ###########################################################################
    # 5. CPU Affinity (virsh vcpupin --config)
    ###########################################################################
    # Check NUMA node count - skip CPU Affinity if only 1 NUMA node exists
    local numa_node_count
    numa_node_count=2 # NUMA 0 and 1 verified by dp_step12_cpu_plan

    if [[ -z "${numa_node_count}" ]] || [[ "${numa_node_count}" == "0" ]]; then
        # Fallback: try numactl if available
        if command -v numactl >/dev/null 2>&1; then
            numa_node_count=$(numactl --hardware 2>/dev/null | grep "available:" | awk '{print $2}' || echo "1")
        else
            numa_node_count="1"
        fi
    fi

    if [[ "${numa_node_count}" == "1" ]]; then
        log "[STEP 12] System has only 1 NUMA node → skipping CPU Affinity configuration"
    else
        _apply_cpu_affinity_vm() {
            local vm="$1"
            local cpus_list="$2"

            if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
                return 0
            fi
            [[ -n "${cpus_list}" ]] || return 0

            # Maximum vCPU count (designed as DL=42, DA=46, but check based on actual XML)
            local max_vcpus
            max_vcpus="$(virsh vcpucount "${vm}" --maximum --config 2>/dev/null || echo 0)"

            if [[ "${max_vcpus}" -eq 0 ]]; then
                log "[WARN] ${vm}: Unable to determine vCPU count → skipping CPU Affinity"
                return 0
            fi

            # Convert cpus_list to array
            local arr=()
            local c
            for c in ${cpus_list}; do
                arr+=("${c}")
            done

            if [[ "${#arr[@]}" -lt "${max_vcpus}" ]]; then
                log "[WARN] ${vm}: Specified CPU list count(${#arr[@]}) is less than maximum vCPU(${max_vcpus})."
                max_vcpus="${#arr[@]}"
            fi

            local i
            for (( i=0; i<max_vcpus; i++ )); do
                local pcpu="${arr[$i]}"
                if [[ "${_DRY}" -eq 1 ]]; then
                    log "[DRY-RUN] virsh vcpupin ${vm} ${i} ${pcpu} --config"
                else
                    if virsh vcpupin "${vm}" "${i}" "${pcpu}" --config >/dev/null 2>&1; then
                        log "[STEP 12] ${vm}: vCPU ${i} -> pCPU ${pcpu} pin (--config) completed"
                    else
                        log "[ERROR] vCPU pin failed: ${vm}"
                        return 1
                    fi
                fi
            done
        }

        _apply_cpu_affinity_vm "${DL_VM}" "${DL_CPUS_LIST}" || return 1
        _apply_cpu_affinity_vm "${DA_VM}" "${DA_CPUS_LIST}" || return 1
    fi

    ###########################################################################
    # 6. NUMA memory interleave (virsh numatune --config)
    ###########################################################################
    _apply_numatune_vm() {
        local vm="$1"
        if ! virsh dominfo "${vm}" >/dev/null 2>&1; then
            return 0
        fi

        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] virsh numatune ${vm} --mode interleave --nodeset 0-1 --config"
        else
            if virsh numatune "${vm}" --mode interleave --nodeset 0-1 --config >/dev/null 2>&1; then
                log "[STEP 12] ${vm}: numatune mode=interleave nodeset=0-1 (--config) applied"
            else
                log "[ERROR] NUMA configuration failed: ${vm}"
                return 1
            fi
        fi
    }

    _apply_numatune_vm "${DL_VM}" || return 1
    _apply_numatune_vm "${DA_VM}" || return 1

    ###########################################################################
    # 7. DL data disk (LV) attach (vg_dl/lv_dl → vdb, --config)
    ###########################################################################
    local DATA_LV="/dev/mapper/vg_dl-lv_dl"

    # Helper: extract the full <disk>...</disk> XML block that contains target dev='vdb'
    # NOTE: In libvirt XML, <source ...> often appears BEFORE <target ...>,
    # so parsing with `grep -A ... "target dev='vdb'"` is unreliable.
    # Args:
    #   $1: vm name
    #   $2: 0=live XML, 1=inactive XML
    get_vdb_disk_block() {
        local vm_name="$1"
        local inactive="${2:-0}"
        if [[ -z "${vm_name}" ]]; then
            return 1
        fi

        local dump_cmd=(virsh dumpxml "${vm_name}")
        if [[ "${inactive}" -eq 1 ]]; then
            dump_cmd+=(--inactive)
        fi

        "${dump_cmd[@]}" 2>/dev/null | awk '
            BEGIN { in_disk=0; buf="" }
            /<disk[ >]/ { in_disk=1; buf=$0 ORS; next }
            in_disk {
                buf = buf $0 ORS
                if ($0 ~ /<\/disk>/) {
                    if (buf ~ /<target[[:space:]]+dev=.vdb./) { print buf; exit }
                    in_disk=0; buf=""
                }
            }
        '
    }

    # Helper: pretty-print live_ok for logs.
    # For shutoff VMs, live verification is not applicable.
    fmt_live_ok() {
        local is_running="${1:-0}"
        local val="${2:-0}"
        if [[ "${is_running}" -eq 1 ]]; then
            echo "${val}"
        else
            echo "N/A"
        fi
    }

    # Helper function to extract and normalize vdb source from VM XML
    get_vdb_source() {
        local vm_name="$1"
        local vdb_xml
        vdb_xml="$(get_vdb_disk_block "${vm_name}" 0 || true)"

        if [[ -z "${vdb_xml}" ]]; then
            echo ""
            return
        fi

        # Try multiple methods to extract source device
        local source_dev=""

        # Method 1: Extract from source dev='...' pattern
        source_dev=$(echo "${vdb_xml}" | grep -E "source dev=" | sed -E "s/.*source dev=['\"]([^'\"]+)['\"].*/\1/" | head -1 || echo "")

        # Method 2: Extract from source file='...' pattern
        if [[ -z "${source_dev}" ]]; then
            source_dev=$(echo "${vdb_xml}" | grep -E "source file=" | sed -E "s/.*source file=['\"]([^'\"]+)['\"].*/\1/" | head -1 || echo "")
        fi

        # Method 3: Extract from any source= pattern (more flexible)
        if [[ -z "${source_dev}" ]]; then
            source_dev=$(echo "${vdb_xml}" | grep -E "source.*=" | sed -E "s/.*source[^=]*=['\"]([^'\"]+)['\"].*/\1/" | head -1 || echo "")
        fi

        # Method 4: Try with different quote styles
        if [[ -z "${source_dev}" ]]; then
            source_dev=$(echo "${vdb_xml}" | grep -E "source" | sed -E "s/.*source[^>]*>([^<]+)<.*/\1/" | head -1 || echo "")
        fi

        echo "${source_dev}"
    }

    # Helper function to normalize device paths for comparison
    normalize_device_path() {
        local path="$1"
        if [[ -z "${path}" ]]; then
            echo ""
            return
        fi

        # If path exists, resolve symlinks with readlink -f
        if [[ -e "${path}" ]]; then
            readlink -f "${path}" 2>/dev/null || echo "${path}"
        else
            echo "${path}"
        fi
    }

    # Helper function to get device major:minor numbers
    get_device_majmin() {
        local path="$1"
        if [[ -z "${path}" ]] || [[ ! -e "${path}" ]]; then
            echo ""
            return
        fi

        # Use stat to get major:minor (format: hex:hex or dec:dec)
        stat -Lc '%t:%T' "${path}" 2>/dev/null || echo ""
    }

    # Helper function to compare two device paths (handles /dev/mapper/... vs /dev/dm-*)
    compare_device_paths() {
        local path1="$1"
        local path2="$2"

        if [[ -z "${path1}" ]] || [[ -z "${path2}" ]]; then
            return 1
        fi

        # Try readlink -f canonicalization first
        local canonical1 canonical2
        canonical1=$(readlink -f "${path1}" 2>/dev/null || echo "")
        canonical2=$(readlink -f "${path2}" 2>/dev/null || echo "")

        # If both canonicalizations succeeded, compare them
        if [[ -n "${canonical1}" ]] && [[ -n "${canonical2}" ]]; then
            if [[ "${canonical1}" == "${canonical2}" ]]; then
                return 0
            fi
        fi

        # Fallback: compare major:minor numbers
        local majmin1 majmin2
        majmin1=$(get_device_majmin "${path1}")
        majmin2=$(get_device_majmin "${path2}")

        if [[ -n "${majmin1}" ]] && [[ -n "${majmin2}" ]] && [[ "${majmin1}" == "${majmin2}" ]]; then
            return 0
        fi

        # Last resort: string comparison (for non-existent paths or files)
        if [[ "${path1}" == "${path2}" ]]; then
            return 0
        fi

        return 1
    }

    # Helper function to check VM state (running or shutoff)
    get_vm_state() {
        local vm_name="$1"
        local state
        state=$(virsh domstate "${vm_name}" 2>/dev/null | head -1 || echo "")
        echo "${state}"
    }

    # Helper function to check if vdb is correctly attached (config/persistent check)
    check_vdb_attached_config() {
        local vm_name="$1"
        local expected_lv="$2"
        local current_source

        # Use --inactive to check persistent config
        local vdb_xml
        vdb_xml="$(get_vdb_disk_block "${vm_name}" 1 || true)"

        if [[ -z "${vdb_xml}" ]]; then
            return 1  # vdb not found in config
        fi

        # Extract source from config XML
        local source_dev=""
        source_dev=$(echo "${vdb_xml}" | grep -E "source dev=" | sed -E "s/.*source dev=['\"]([^'\"]+)['\"].*/\1/" | head -1 || echo "")
        if [[ -z "${source_dev}" ]]; then
            source_dev=$(echo "${vdb_xml}" | grep -E "source file=" | sed -E "s/.*source file=['\"]([^'\"]+)['\"].*/\1/" | head -1 || echo "")
        fi

        if [[ -z "${source_dev}" ]]; then
            return 1
        fi

        # Use compare_device_paths to handle /dev/mapper/... vs /dev/dm-* cases
        if compare_device_paths "${source_dev}" "${expected_lv}"; then
            return 0  # Config matches
        else
            return 1  # Config does not match
        fi
    }

    # Helper function to check if vdb is correctly attached (live check)
    check_vdb_attached_live() {
        local vm_name="$1"
        local expected_lv="$2"

        # Use domblklist to check live state
        local blklist_output
        blklist_output=$(virsh domblklist "${vm_name}" --details 2>/dev/null || virsh domblklist "${vm_name}" 2>/dev/null || echo "")

        if [[ -z "${blklist_output}" ]]; then
            return 1  # Cannot get live block list
        fi

        # Check if vdb exists and points to expected LV
        local vdb_line
        vdb_line=$(echo "${blklist_output}" | grep -E "vdb\s+" || echo "")

        if [[ -z "${vdb_line}" ]]; then
            return 1  # vdb not found in live state
        fi

        # Extract source from domblklist output
        local source_dev
        source_dev=$(echo "${vdb_line}" | awk '{print $NF}' || echo "")

        if [[ -z "${source_dev}" ]]; then
            return 1
        fi

        # Use compare_device_paths to handle /dev/mapper/... vs /dev/dm-* cases
        if compare_device_paths "${source_dev}" "${expected_lv}"; then
            return 0  # Live matches
        else
            return 1  # Live does not match
        fi
    }

    if [[ -e "${DATA_LV}" ]]; then
        if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
            if [[ "${_DRY}" -eq 1 ]]; then
                log "[DRY-RUN] Check VM state and attach ${DATA_LV} as vdb to ${DL_VM} (live+config or config-only)"
            else
                # Get VM state
                local vm_state
                vm_state=$(get_vm_state "${DL_VM}")
                local dl_running=0
                if [[ "${vm_state}" == *"running"* ]]; then
                    dl_running=1
                fi

                log "[STEP 12] ${DL_VM} state: ${vm_state}"

                # Check if vdb is already correctly attached (both config and live if running)
                local config_ok=0 live_ok=0
                if check_vdb_attached_config "${DL_VM}" "${DATA_LV}"; then
                    config_ok=1
                fi

                if [[ ${dl_running} -eq 1 ]]; then
                    if check_vdb_attached_live "${DL_VM}" "${DATA_LV}"; then
                        live_ok=1
                    fi
                else
                    # Shutoff state: live check not applicable
                    live_ok=1
                fi

                log "[STEP 12] Verification before attach: config_ok=${config_ok}, live_ok=$(fmt_live_ok ${dl_running} ${live_ok})"

                # Determine if attachment is needed
                local needs_attach=1
                if [[ ${dl_running} -eq 1 ]]; then
                    # Running: both config and live must be OK
                    if [[ ${config_ok} -eq 1 ]] && [[ ${live_ok} -eq 1 ]]; then
                        needs_attach=0
                    fi
                else
                    # Shutoff: only config needs to be OK
                    if [[ ${config_ok} -eq 1 ]]; then
                        needs_attach=0
                    fi
                fi

                if [[ ${needs_attach} -eq 0 ]]; then
                    log "[STEP 12] ${DL_VM} already has correct data disk(${DATA_LV}) as vdb → skipping"
                else
                    # Check if vdb exists but with different device
                    local current_vdb_source
                    current_vdb_source=$(get_vdb_source "${DL_VM}")
                    if [[ -n "${current_vdb_source}" ]]; then
                        log "[STEP 12] ${DL_VM} has vdb but it's not ${DATA_LV} (current: ${current_vdb_source})"
                        log "[STEP 12] Will detach current vdb and attach ${DATA_LV} as vdb"

                        # Detach existing vdb based on VM state
                        if [[ ${dl_running} -eq 1 ]]; then
                            log "[STEP 12] Detaching vdb (live+config) from ${DL_VM}..."
                            virsh detach-disk "${DL_VM}" vdb --live >/dev/null 2>&1 || true
                            virsh detach-disk "${DL_VM}" vdb --config >/dev/null 2>&1 || true
                        else
                            log "[STEP 12] Detaching vdb (config-only) from ${DL_VM}..."
                            virsh detach-disk "${DL_VM}" vdb --config >/dev/null 2>&1 || true
                        fi
                        sleep 1
                    fi

                    # Attempt to attach the data disk
                    local attach_mode=""
                    local is_block_device=0
                    local is_file=0

                    # Detect device type
                    if [[ -b "${DATA_LV}" ]]; then
                        is_block_device=1
                        log "[STEP 12] ${DATA_LV} is a block device, will use raw driver (no qcow2 subdriver)"
                    elif [[ -f "${DATA_LV}" ]]; then
                        is_file=1
                        log "[STEP 12] ${DATA_LV} is a file"
                    fi

                    if [[ ${dl_running} -eq 1 ]]; then
                        attach_mode="live+config"
                        log "[STEP 12] Attaching ${DATA_LV} as vdb to ${DL_VM} (attach mode: ${attach_mode})..."

                        # Try --persistent first (if supported)
                        local attach_success=0
                        local config_attach_success=0
                        local attach_cmd=""

                        # Build attach command based on device type
                        if [[ ${is_block_device} -eq 1 ]]; then
                            # Block device: use --subdriver raw (or omit subdriver, let libvirt auto-detect)
                            attach_cmd="virsh attach-disk \"${DL_VM}\" \"${DATA_LV}\" vdb --persistent"
                        else
                            # File: use default (libvirt will detect format)
                            attach_cmd="virsh attach-disk \"${DL_VM}\" \"${DATA_LV}\" vdb --persistent"
                        fi

                        if eval "${attach_cmd}" >/dev/null 2>&1; then
                            attach_success=1
                            config_attach_success=1  # --persistent includes config
                            log "[STEP 12] Attach with --persistent succeeded"
                        else
                            # Fallback: attach live first, then config
                            log "[STEP 12] --persistent not available or failed, using live+config two-step"

                            if [[ ${is_block_device} -eq 1 ]]; then
                                # Block device: no subdriver specified (raw is default for block devices)
                                if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --live >/dev/null 2>&1; then
                                    log "[STEP 12] Live attach succeeded"
                                    if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                                        attach_success=1
                                        config_attach_success=1
                                        log "[STEP 12] Config attach succeeded"
                                    else
                                        log "[WARN] Live attach succeeded but config attach failed"
                                    fi
                                else
                                    log "[WARN] Live attach failed, trying config-only as fallback"
                                    if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                                        attach_success=1
                                        config_attach_success=1
                                        log "[STEP 12] Config attach succeeded (live failed)"
                                    fi
                                fi
                            else
                                # File: default behavior
                                if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --live >/dev/null 2>&1; then
                                    log "[STEP 12] Live attach succeeded"
                                    if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                                        attach_success=1
                                        config_attach_success=1
                                        log "[STEP 12] Config attach succeeded"
                                    else
                                        log "[WARN] Live attach succeeded but config attach failed"
                                    fi
                                else
                                    log "[WARN] Live attach failed, trying config-only as fallback"
                                    if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                                        attach_success=1
                                        config_attach_success=1
                                        log "[STEP 12] Config attach succeeded (live failed)"
                                    fi
                                fi
                            fi
                        fi

                        if [[ ${attach_success} -eq 0 ]]; then
                            log "[WARN] ${DL_VM} data disk attach command failed, will verify actual status"
                        fi
                    else
                        attach_mode="config-only"
                        log "[STEP 12] Attaching ${DATA_LV} as vdb to ${DL_VM} (attach mode: ${attach_mode})..."

                        # For block devices, libvirt will auto-detect raw, no need to specify
                        local config_attach_success=0
                        if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                            config_attach_success=1
                        else
                            log "[WARN] ${DL_VM} data disk attach command failed, will verify actual status"
                        fi
                    fi

                    # Verification with retry
                    sleep 1
                    local verification_passed=0
                    local verify_count=0
                    local max_verify_attempts=3
                    local final_config_ok=0 final_live_ok=0

                    while [[ ${verify_count} -lt ${max_verify_attempts} ]]; do
                        verify_count=$((verify_count + 1))

                        # Check config
                        if check_vdb_attached_config "${DL_VM}" "${DATA_LV}"; then
                            final_config_ok=1
                        else
                            final_config_ok=0
                        fi

                        # Check live (only if running)
                        if [[ ${dl_running} -eq 1 ]]; then
                            if check_vdb_attached_live "${DL_VM}" "${DATA_LV}"; then
                                final_live_ok=1
                            else
                                final_live_ok=0
                            fi
                        else
                            final_live_ok=1  # Not applicable for shutoff
                        fi

                        log "[STEP 12] Verification attempt ${verify_count}/${max_verify_attempts}: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${dl_running} ${final_live_ok})"

                        # Determine success based on VM state
                        if [[ ${dl_running} -eq 1 ]]; then
                            # For running VM: live_ok==1 is required
                            if [[ ${final_live_ok} -eq 1 ]]; then
                                # If live is OK, check config with retry window (up to 5 seconds)
                                if [[ ${final_config_ok} -eq 1 ]]; then
                                    verification_passed=1
                                    break
                                elif [[ ${verify_count} -lt ${max_verify_attempts} ]]; then
                                    # Continue retrying for config
                                    sleep 1
                                    continue
                                else
                                    # After max attempts, if live is OK and config attach command succeeded,
                                    # treat as success (will be marked as "persistence pending" in final reporting)
                                    if [[ ${config_attach_success} -eq 1 ]]; then
                                        verification_passed=1
                                        break
                                    fi
                                fi
                            fi
                        else
                            # For shutoff: only config needs to be OK
                            if [[ ${final_config_ok} -eq 1 ]]; then
                                verification_passed=1
                                break
                            fi
                        fi

                        if [[ ${verify_count} -lt ${max_verify_attempts} ]]; then
                            sleep 1
                        fi
                    done

                    # Extended retry for config_ok (up to 5 seconds total)
                    if [[ ${dl_running} -eq 1 ]] && [[ ${final_live_ok} -eq 1 ]] && [[ ${final_config_ok} -eq 0 ]] && [[ ${verification_passed} -eq 0 ]]; then
                        local config_retry_count=0
                        local max_config_retries=5
                        while [[ ${config_retry_count} -lt ${max_config_retries} ]]; do
                            config_retry_count=$((config_retry_count + 1))
                            sleep 1
                            if check_vdb_attached_config "${DL_VM}" "${DATA_LV}"; then
                                final_config_ok=1
                                verification_passed=1
                                log "[STEP 12] Config verification succeeded after extended retry (${config_retry_count}s)"
                                break
                            fi
                        done
                    fi

                    # Final recovery attempt if verification failed
                    if [[ ${verification_passed} -eq 0 ]]; then
                        log "[WARN] Verification failed after ${max_verify_attempts} attempts, performing final recovery..."

                        # One more detach/attach cycle
                        if [[ ${dl_running} -eq 1 ]]; then
                            virsh detach-disk "${DL_VM}" vdb --live >/dev/null 2>&1 || true
                            virsh detach-disk "${DL_VM}" vdb --config >/dev/null 2>&1 || true
                            sleep 1
                            # Block device: no subdriver specified (raw is default)
                            if virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --persistent >/dev/null 2>&1; then
                                log "[STEP 12] Final recovery: --persistent attach succeeded"
                            else
                                virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --live >/dev/null 2>&1 || true
                                virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1 || true
                            fi
                        else
                            virsh detach-disk "${DL_VM}" vdb --config >/dev/null 2>&1 || true
                            sleep 1
                            virsh attach-disk "${DL_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1 || true
                        fi

                        sleep 2

                        # Final verification after recovery
                        final_config_ok=0
                        final_live_ok=0
                        if check_vdb_attached_config "${DL_VM}" "${DATA_LV}"; then
                            final_config_ok=1
                        fi
                        if [[ ${dl_running} -eq 1 ]]; then
                            if check_vdb_attached_live "${DL_VM}" "${DATA_LV}"; then
                                final_live_ok=1
                            fi
                        else
                            final_live_ok=1
                        fi

                        if [[ ${dl_running} -eq 1 ]]; then
                            # For running VM: live_ok==1 is sufficient
                            if [[ ${final_live_ok} -eq 1 ]]; then
                                verification_passed=1
                            fi
                        else
                            if [[ ${final_config_ok} -eq 1 ]]; then
                                verification_passed=1
                            fi
                        fi
                    fi

                    # Final status reporting
                    if [[ ${verification_passed} -eq 1 ]]; then
                        # Check if we have a partial success case (live OK but config not OK for running VM)
                        if [[ ${dl_running} -eq 1 ]] && [[ ${final_live_ok} -eq 1 ]] && [[ ${final_config_ok} -eq 0 ]]; then
                            log "[STEP 12] ${DL_VM} data disk(${DATA_LV}) attached as vdb (live) - persistence pending"
                            log "[STEP 12] Status: Attached (live), persistence pending"
                            log "[STEP 12] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${dl_running} ${final_live_ok})"
                            log "[WARN] Config verification failed but live attachment is working. Persistence may not be saved."
                            log "[WARN] Please manually verify with: virsh dumpxml ${DL_VM} --inactive | awk '/<disk[ >]/{d=1;b=$0 ORS;next} d{b=b $0 ORS; if($0~/<\\\/disk>/){ if(b~/<target[[:space:]]+dev=.vdb./){print b; exit} d=0;b=\"\"}}'"
                        else
                            log "[STEP 12] ${DL_VM} data disk(${DATA_LV}) attached as vdb (${attach_mode}) completed and verified"
                            log "[STEP 12] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${dl_running} ${final_live_ok})"
                        fi
                    else
                        # Only report as failed if live is also not OK (for running VM)
                        if [[ ${dl_running} -eq 1 ]] && [[ ${final_live_ok} -eq 0 ]]; then
                            log "[ERROR] ${DL_VM} data disk(${DATA_LV}) attach failed after all attempts"
                            log "[ERROR] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${dl_running} ${final_live_ok})"
                            log "[DEBUG] VM XML vdb section (config):"
                            get_vdb_disk_block "${DL_VM}" 1 2>/dev/null | while read -r line; do
                                log "[DEBUG]   ${line}"
                            done
                            log "[DEBUG] Live block list:"
                            virsh domblklist "${DL_VM}" --details 2>/dev/null | while read -r line; do
                                log "[DEBUG]   ${line}"
                            done
                        elif [[ ${dl_running} -eq 1 ]] && [[ ${final_live_ok} -eq 1 ]] && [[ ${final_config_ok} -eq 0 ]]; then
                            # This should not happen due to verification_passed logic, but handle it anyway
                            log "[STEP 12] ${DL_VM} data disk(${DATA_LV}) attached as vdb (live) - persistence pending"
                            log "[STEP 12] Status: Attached (live), persistence pending"
                            log "[STEP 12] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${dl_running} ${final_live_ok})"
                            log "[WARN] Config verification failed but live attachment is working. Persistence may not be saved."
                            log "[WARN] Please manually verify with: virsh dumpxml ${DL_VM} --inactive | awk '/<disk[ >]/{d=1;b=$0 ORS;next} d{b=b $0 ORS; if($0~/<\\\/disk>/){ if(b~/<target[[:space:]]+dev=.vdb./){print b; exit} d=0;b=\"\"}}'"
                        else
                            log "[ERROR] ${DL_VM} data disk(${DATA_LV}) attach failed after all attempts"
                            log "[ERROR] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${dl_running} ${final_live_ok})"
                            log "[DEBUG] VM XML vdb section (config):"
                            get_vdb_disk_block "${DL_VM}" 1 2>/dev/null | while read -r line; do
                                log "[DEBUG]   ${line}"
                            done
                        fi
                    fi
                fi
            fi
        else
            log "[STEP 12] ${DL_VM} VM not found → skipping DL data disk attach"
        fi
    else
        log "[STEP 12] ${DATA_LV} does not exist, skipping DL data disk attach"
    fi

    ###########################################################################
    # 8. DL/DA VM restart (fail-fast)
    ###########################################################################
    ensure_vm_bridge_if_needed() {
        local vm_name="$1"
        local bridge_name="$2"
        if [[ -z "${vm_name}" || -z "${bridge_name}" ]]; then
            return 0
        fi
        if ! virsh dominfo "${vm_name}" >/dev/null 2>&1; then
            return 0
        fi
        if virsh dumpxml "${vm_name}" --inactive 2>/dev/null | grep -q "<source bridge='${bridge_name}'"; then
            if ! ip link show dev "${bridge_name}" >/dev/null 2>&1; then
                log "[STEP 12] Bridge ${bridge_name} required by ${vm_name} but missing; creating it"
                ensure_bridge_up_no_carrier_ok "${bridge_name}" "" || return 1
            fi
        fi
        return 0
    }

    local dl_bridge="${DL_BRIDGE:-virbr0}"
    local da_bridge="${DA_BRIDGE:-virbr0}"
    ensure_vm_bridge_if_needed "${DL_VM}" "${dl_bridge}" || return 1
    ensure_vm_bridge_if_needed "${DA_VM}" "${da_bridge}" || return 1

    for vm in "${DL_VM}" "${DA_VM}"; do
        if virsh dominfo "${vm}" >/dev/null 2>&1; then
            log "[STEP 12] Requesting ${vm} start"
            if [[ "${_DRY}" -eq 1 ]]; then
                log "[DRY-RUN] virsh start ${vm}"
            else
                local start_out
                if ! start_out="$(virsh start "${vm}" 2>&1)"; then
                    log "[ERROR] ${vm} start failed"
                    while IFS= read -r line; do
                        log "  ${line}"
                    done <<< "${start_out}"
                    return 1
                fi
            fi
        fi
    done

    # ★ Added here: Wait 5 seconds after VM start
    if [[ "${_DRY}" -eq 0 ]]; then
        log "[STEP 12] Waiting 5 seconds after DL/DA VM start (waiting for vCPU state stabilization)"
        sleep 5
    fi

    ###########################################################################
  dp_verify_step12 "$DL_VM" "$DA_VM" SRIOV "${CLUSTER_BRIDGE_NAME:-br-cluster}" || return 1

    # 9. Display basic validation results using show_paged
    ###########################################################################
    local result_file="/tmp/step12_result.txt"
    rm -f "${result_file}"

    if [[ "${_DRY}" -eq 1 ]]; then
        {
            echo "===== DRY-RUN MODE: Simulation Results ====="
            echo
            echo "📊 SIMULATED OPERATIONS:"
            echo "  • SR-IOV VF PCI passthrough to ${DL_VM} and ${DA_VM}"
            echo "  • CPU Affinity configuration"
            echo "  • NUMA memory interleave configuration"
            echo "  • DL data disk attach (if applicable)"
            echo
            echo "ℹ️  In real execution mode, the following would occur:"
            echo "  1. SR-IOV VF PCI devices would be attached to ${DL_VM} and ${DA_VM}"
            echo "  2. CPU pinning would be applied"
            echo "  3. NUMA configuration would be applied"
            echo "  4. Data disk would be attached to ${DL_VM} (if available)"
            echo
            echo "📋 EXPECTED CONFIGURATION:"
            echo "  • DL VM: ${DL_VM}"
            echo "  • DA VM: ${DA_VM}"
            if [[ -n "${DL_VF:-}" ]]; then
                echo "  • DL VF PCI: ${DL_VF}"
            fi
            if [[ -n "${DA_VF:-}" ]]; then
                echo "  • DA VF PCI: ${DA_VF}"
            fi
        } > "${result_file}"
    else
        {
            echo "===== DL vcpuinfo (${DL_VM}) ====="
            if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
                virsh vcpuinfo "${DL_VM}" 2>&1
            else
                echo "VM ${DL_VM} not found"
            fi
            echo

            echo "===== DA vcpuinfo (${DA_VM}) ====="
            if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
                virsh vcpuinfo "${DA_VM}" 2>&1
            else
                echo "VM ${DA_VM} not found"
            fi
            echo

            echo "===== DL XML (cputune / numatune / hostdev / vdb) ====="
            if virsh dominfo "${DL_VM}" >/dev/null 2>&1; then
                virsh dumpxml "${DL_VM}" 2>/dev/null | \
                    egrep 'cputune|numatune|hostdev|target dev='\''vdb'\''' || true
            else
                echo "VM ${DL_VM} not found"
            fi
            echo

            echo "===== DA XML (cputune / numatune / hostdev) ====="
            if virsh dominfo "${DA_VM}" >/dev/null 2>&1; then
                virsh dumpxml "${DA_VM}" 2>/dev/null | \
                    egrep 'cputune|numatune|hostdev' || true
            else
                echo "VM ${DA_VM} not found"
            fi
            echo
        } > "${result_file}"
    fi

    # Execution completion message box
    local completion_msg
    if [[ "${_DRY}" -eq 1 ]]; then
        completion_msg="STEP 12: SR-IOV + CPU Affinity Configuration (DRY RUN) Completed

✅ Simulation Summary:
  • SR-IOV VF PCI passthrough simulation for ${DL_VM} and ${DA_VM}
  • CPU Affinity configuration simulation
  • NUMA memory interleave configuration simulation
  • DL data disk attach simulation (if applicable)
  • CD-ROM removal simulation

⚠️  DRY RUN MODE: No actual changes were made.

📋 What Would Have Been Applied:
  • SR-IOV VF PCI devices would be attached to VMs
  • CPU pinning would be configured
  • NUMA memory interleave would be applied
  • Data disk would be attached to ${DL_VM} (if available)
  • CD-ROM devices would be removed

💡 Next Steps:
  Set DRY_RUN=0 and rerun STEP 12 to apply actual configurations.
  Detailed simulation results are available in the log."
    else
        completion_msg="STEP 12: SR-IOV + CPU Affinity Configuration Completed

✅ Configuration Summary:
  • SR-IOV VF PCI passthrough applied to ${DL_VM} and ${DA_VM}
  • CPU Affinity (CPU pinning) configured
  • NUMA memory interleave applied
  • DL data disk attached (if applicable)
  • CD-ROM devices removed

✅ VMs Status:
  • ${DL_VM} and ${DA_VM} have been restarted with new configurations
  • All SR-IOV and CPU affinity settings are now active

📋 Verification:
  • Check VM CPU pinning: virsh vcpuinfo ${DL_VM}
  • Check SR-IOV devices: virsh dumpxml ${DL_VM} | grep hostdev
  • Check NUMA configuration: virsh numatune ${DL_VM}
  • Verify data disk: virsh dumpxml ${DL_VM} | awk '/<disk[ >]/{d=1;b=$0 ORS;next} d{b=b $0 ORS; if($0~/<\\\/disk>/){ if(b~/<target[[:space:]]+dev=.vdb./){print b; exit} d=0;b=\"\"}}'

💡 Note:
  Detailed verification results are shown below.
  VMs are ready for use with SR-IOV and CPU affinity enabled."
    fi

    # Calculate dialog size dynamically
    local dialog_dims
    dialog_dims=$(calc_dialog_size 22 90)
    local dialog_height dialog_width
    read -r dialog_height dialog_width <<< "${dialog_dims}"

    whiptail_msgbox "STEP 12 - Configuration Complete" "${completion_msg}" "${dialog_height}" "${dialog_width}"

    if [[ "${_DRY}" -eq 1 ]]; then
        # Read result file content and display in message box
        local dry_run_content
        if [[ -f "${result_file}" ]]; then
            dry_run_content=$(cat "${result_file}")
            # Calculate dialog size dynamically
            local dry_dialog_dims
            dry_dialog_dims=$(calc_dialog_size 20 90)
            local dry_dialog_height dry_dialog_width
            read -r dry_dialog_height dry_dialog_width <<< "${dry_dialog_dims}"
            whiptail_msgbox "STEP 12 – SR-IOV / CPU Affinity / DL data LV (DRY-RUN)" "${dry_run_content}" "${dry_dialog_height}" "${dry_dialog_width}"
        fi
    else
        show_textbox "STEP 12 – SR-IOV / CPU Affinity / DL data LV validation results" "${result_file}" || true
    fi

    ###########################################################################
    # 10. Mark STEP as done and exit log
    ###########################################################################
    if type mark_step_done >/dev/null 2>&1; then
        mark_step_done "${STEP_ID}"
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 12. SR-IOV + CPU Affinity + CD-ROM removal + DL data LV ====="
    echo
}


###############################################################################
# STEP 13 – Install DP Appliance CLI package (use local files, no internet download)
###############################################################################
step_13_install_dp_cli() {
    local STEP_ID="13_install_dp_cli"
    local STEP_NAME="13. Install DP Appliance CLI package"
    local _DRY="${DRY_RUN:-0}"
    _DRY="${_DRY//\"/}"

    local VENV_DIR="/opt/dp_cli_venv"
    local ERRLOG="/var/log/aella/dp_cli_step13_error.log"

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Installing/Applying DP Appliance CLI package"

    if type load_config >/dev/null 2>&1; then
        load_config || true
    fi

    # Calculate dialog size dynamically and center message
    local dialog_dims
    dialog_dims=$(calc_dialog_size 15 85)
    local dialog_height dialog_width
    read -r dialog_height dialog_width <<< "${dialog_dims}"
    local centered_msg
    centered_msg=$(center_message "Install DP Appliance CLI package (dp_cli) on the host\nand apply it to the stellar user.\n\n(Will download latest version from GitHub: https://github.com/isoc-labs/Stellar-appliance-cli)\n\nDo you want to continue?")

    if ! whiptail --title "STEP 13 Execution Confirmation" \
                  --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
    then
        log "User canceled STEP 13 execution."
        return 2
    fi

    # 0) Prepare error log file
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Preparing error log file: ${ERRLOG}"
    else
        mkdir -p /var/log/aella || true
        : > "${ERRLOG}" || true
        chmod 644 "${ERRLOG}" || true
    fi

    # 0-1) Install required packages first (before download/extraction)
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Checking required packages for dp_cli + ACL persistence..."
    local required_pkgs
    local pkgs_to_install=()
    required_pkgs=(python3-pip python3-venv wget curl unzip iptables netfilter-persistent iptables-persistent ipset-persistent)

    for pkg in "${required_pkgs[@]}"; do
        if dpkg -s "${pkg}" >/dev/null 2>&1; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Package already installed: ${pkg}"
        else
            pkgs_to_install+=("${pkg}")
        fi
    done

    local remove_ufw=0
    if dpkg -s ufw >/dev/null 2>&1; then
        remove_ufw=1
    fi

    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] apt-get update -y (if needed)"
        if [[ "${remove_ufw}" -eq 1 ]]; then
            log "[DRY-RUN] apt-get purge -y ufw"
        fi
        if [[ "${#pkgs_to_install[@]}" -gt 0 ]]; then
            log "[DRY-RUN] apt-get install -y ${pkgs_to_install[*]}"
        else
            log "[DRY-RUN] Required packages already installed"
        fi
    else
        if [[ "${remove_ufw}" -eq 1 || "${#pkgs_to_install[@]}" -gt 0 ]]; then
            if ! apt-get update -y >>"${ERRLOG}" 2>&1; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: apt-get update failed" | tee -a "${ERRLOG}"
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check ${ERRLOG} for details." | tee -a "${ERRLOG}"
                return 1
            fi
        fi

        if [[ "${remove_ufw}" -eq 1 ]]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Removing ufw may take some time. Please wait."
            if ! apt-get purge -y ufw >>"${ERRLOG}" 2>&1; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: Failed to remove ufw" | tee -a "${ERRLOG}"
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check ${ERRLOG} for details." | tee -a "${ERRLOG}"
                return 1
            fi
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ufw removed (to avoid conflicts)"
        fi

        if [[ "${#pkgs_to_install[@]}" -gt 0 ]]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Package installation may take some time. Please wait."
            # Preseed debconf to avoid interactive prompts (iptables/ipset persistent)
            echo "iptables-persistent iptables-persistent/autosave_v4 boolean true" | debconf-set-selections
            echo "iptables-persistent iptables-persistent/autosave_v6 boolean true" | debconf-set-selections
            echo "ipset-persistent ipset-persistent/autosave boolean true" | debconf-set-selections
            if ! DEBIAN_FRONTEND=noninteractive apt-get install -y \
                -o Dpkg::Options::=--force-confdef \
                -o Dpkg::Options::=--force-confold \
                "${pkgs_to_install[@]}" >>"${ERRLOG}" 2>&1; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: Failed to install required packages" | tee -a "${ERRLOG}"
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check ${ERRLOG} for details." | tee -a "${ERRLOG}"
                return 1
            fi
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Required packages installed successfully"
        else
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] All required packages already installed"
        fi
    fi

    # Package autosave can capture live libvirt chains. Keep only persistent policy.
    dp_saved_firewall apply || return 1

    # 1) Download dp_cli from GitHub
    local GITHUB_REPO="https://github.com/isoc-labs/Stellar-appliance-cli"
    local DOWNLOAD_URL="${GITHUB_REPO}/archive/refs/heads/main.zip"
    local TEMP_DIR="/tmp/dp_cli_download"
    local ZIP_FILE="${TEMP_DIR}/Stellar-appliance-cli-main.zip"
    local EXTRACT_DIR="${TEMP_DIR}/Stellar-appliance-cli-main"
    local pkg=""

    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Will download dp_cli from: ${DOWNLOAD_URL}"
        log "[DRY-RUN] Will extract to: ${EXTRACT_DIR}"
        pkg="${EXTRACT_DIR}"
    else
        # Clean up any existing download
        rm -rf "${TEMP_DIR}" || true
        mkdir -p "${TEMP_DIR}" || {
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: Failed to create temp directory: ${TEMP_DIR}" | tee -a "${ERRLOG}"
            return 1
        }

        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Downloading dp_cli from GitHub: ${GITHUB_REPO}"
        echo "=== Downloading from GitHub (this may take a moment) ==="

        # Download using wget or curl
        if command -v wget >/dev/null 2>&1; then
            if ! wget --progress=bar:force -O "${ZIP_FILE}" "${DOWNLOAD_URL}" >>"${ERRLOG}" 2>&1; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: Failed to download from GitHub" | tee -a "${ERRLOG}"
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check network connection and ${ERRLOG} for details." | tee -a "${ERRLOG}"
                rm -rf "${TEMP_DIR}" || true
                return 1
            fi
        elif command -v curl >/dev/null 2>&1; then
            if ! curl -L -o "${ZIP_FILE}" "${DOWNLOAD_URL}" >>"${ERRLOG}" 2>&1; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: Failed to download from GitHub" | tee -a "${ERRLOG}"
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check network connection and ${ERRLOG} for details." | tee -a "${ERRLOG}"
                rm -rf "${TEMP_DIR}" || true
                return 1
            fi
        else
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: Neither wget nor curl is available. Please install one of them." | tee -a "${ERRLOG}"
            rm -rf "${TEMP_DIR}" || true
            return 1
        fi

        echo "=== Extracting downloaded file ==="
        # Extract zip file (unzip should already be installed)
        if ! unzip -q "${ZIP_FILE}" -d "${TEMP_DIR}" >>"${ERRLOG}" 2>&1; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: Failed to extract zip file" | tee -a "${ERRLOG}"
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check ${ERRLOG} for details." | tee -a "${ERRLOG}"
            rm -rf "${TEMP_DIR}" || true
            return 1
        fi

        # Check if setup.py exists in extracted directory
        if [[ ! -f "${EXTRACT_DIR}/setup.py" ]]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: setup.py not found in downloaded package" | tee -a "${ERRLOG}"
            rm -rf "${TEMP_DIR}" || true
            return 1
        fi

        pkg="${EXTRACT_DIR}"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Successfully downloaded and extracted dp_cli from GitHub"
    fi

    # 2) Create/initialize venv then install dp-cli
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Creating venv: ${VENV_DIR}"
        log "[DRY-RUN] Installing dp-cli in venv: ${pkg}"
        log "[DRY-RUN] Runtime verification performed based on import"
    else
        rm -rf "${VENV_DIR}" || true
        python3 -m venv "${VENV_DIR}" || {
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: venv creation failed: ${VENV_DIR}" | tee -a "${ERRLOG}"
            return 1
        }

        "${VENV_DIR}/bin/python" -m ensurepip --upgrade >/dev/null 2>&1 || true

        # Install setuptools<81 and wheel (pip will skip if already satisfied)
        "${VENV_DIR}/bin/python" -m pip install --quiet "setuptools<81" wheel >>"${ERRLOG}" 2>&1 || {
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: venv setuptools installation failed" | tee -a "${ERRLOG}"
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check ${ERRLOG}." | tee -a "${ERRLOG}"
            return 1
        }

        # Install from downloaded directory (pip will skip if already installed)
        (cd "${pkg}" && "${VENV_DIR}/bin/python" -m pip install --quiet .) >>"${ERRLOG}" 2>&1 || {
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: dp-cli installation failed (venv)" | tee -a "${ERRLOG}"
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check ${ERRLOG}." | tee -a "${ERRLOG}"
            rm -rf "${TEMP_DIR}" || true
            return 1
        }

        (cd /tmp && "${VENV_DIR}/bin/python" -c "import appliance_cli; print('appliance_cli import OK')") >>"${ERRLOG}" 2>&1 || {
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: appliance_cli import failed (venv)" | tee -a "${ERRLOG}"
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check ${ERRLOG}." | tee -a "${ERRLOG}"
            return 1
        }

        if [[ ! -x "${VENV_DIR}/bin/aella_cli" ]]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: ${VENV_DIR}/bin/aella_cli does not exist." | tee -a "${ERRLOG}"
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: dp-cli package must include console_scripts (aella_cli) entry point." | tee -a "${ERRLOG}"
            return 1
        fi

        # Runtime verification performed only based on import (removed aella_cli execution smoke test)
        (cd /tmp && "${VENV_DIR}/bin/python" -c "import appliance_cli; print('runtime import OK')") >>"${ERRLOG}" 2>&1 || {
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: dp-cli runtime import verification failed (venv)" | tee -a "${ERRLOG}"
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] HINT: Please check ${ERRLOG}." | tee -a "${ERRLOG}"
            return 1
        }
    fi

    # 4) /usr/local/bin/aella_cli wrapper
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Creating/overwriting /usr/local/bin/aella_cli as venv wrapper"
    else
        cat > /usr/local/bin/aella_cli <<EOF
#!/bin/bash
exec "${VENV_DIR}/bin/aella_cli" "\$@"
EOF
        chmod +x /usr/local/bin/aella_cli

        if [[ -x "${VENV_DIR}/bin/aella_cli_disk_encrypt" ]]; then
            cat > /usr/local/bin/aella_cli_disk_encrypt <<EOF
#!/bin/bash
exec "${VENV_DIR}/bin/aella_cli_disk_encrypt" "\$@"
EOF
            chmod +x /usr/local/bin/aella_cli_disk_encrypt
        fi
    fi

    # 5) /usr/bin/aella_cli (for login shell)
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Creating /usr/bin/aella_cli wrapper script."
    else
        cat > /usr/bin/aella_cli <<'EOF'
#!/bin/bash
[ $# -ge 1 ] && exit 1
cd /tmp || exit 1
exec sudo /usr/local/bin/aella_cli
EOF
        chmod +x /usr/bin/aella_cli
    fi

    # 6) Register in /etc/shells
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Adding /usr/bin/aella_cli to /etc/shells (if not present)."
    else
        if ! grep -qx "/usr/bin/aella_cli" /etc/shells 2>/dev/null; then
            echo "/usr/bin/aella_cli" >> /etc/shells
        fi
    fi

    # 7) stellar sudo NOPASSWD
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Creating /etc/sudoers.d/stellar: 'stellar ALL=(ALL) NOPASSWD: ALL'"
    else
        echo "stellar ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/stellar
        chmod 440 /etc/sudoers.d/stellar
        visudo -cf /etc/sudoers.d/stellar >/dev/null 2>&1 || {
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] ERROR: sudoers syntax invalid: /etc/sudoers.d/stellar" | tee -a "${ERRLOG}"
            return 1
        }
    fi

    # 8) syslog group
    if id stellar >/dev/null 2>&1; then
        run_cmd "usermod -a -G syslog stellar" || return 1
    else
        log "[WARN] User 'stellar' does not exist, skipping syslog group addition."
    fi

    # 9) Change login shell
    if id stellar >/dev/null 2>&1; then
        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] Changing stellar login shell to /usr/bin/aella_cli."
        else
            chsh -s /usr/bin/aella_cli stellar || true
        fi
    fi

    # 10) Change /var/log/aella ownership
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Creating /var/log/aella directory/changing ownership (stellar)"
    else
        mkdir -p /var/log/aella
        if id stellar >/dev/null 2>&1; then
            chown -R stellar:stellar /var/log/aella || true
        fi
    fi

    # 11) Verification
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Skipping installation verification step."
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] verify: /usr/local/bin/aella_cli*"
        ls -l /usr/local/bin/aella_cli* 2>/dev/null || true

        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] verify: venv appliance_cli import"
        (cd /tmp && "${VENV_DIR}/bin/python" -c "import appliance_cli; print('appliance_cli import OK')") >>"${ERRLOG}" 2>&1 || true

        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] verify: runtime import check"
        (cd /tmp && "${VENV_DIR}/bin/python" -c "import appliance_cli; print('runtime import OK')") >>"${ERRLOG}" 2>&1 || true

        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] verify: error log path => ${ERRLOG}"
        tail -n 40 "${ERRLOG}" 2>/dev/null || true
    fi

    # Clean up temporary download directory
    if [[ "${_DRY}" -eq 0 && -n "${TEMP_DIR:-}" && -d "${TEMP_DIR}" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 13] Cleaning up temporary download directory: ${TEMP_DIR}"
        rm -rf "${TEMP_DIR}" || true
    fi

    if type mark_step_done >/dev/null 2>&1; then
        mark_step_done "${STEP_ID}"
    fi

    # Completion message box
    local completion_msg
    completion_msg="STEP 13: DP Appliance CLI Installation Completed

✅ Installation Summary:
  • DP Appliance CLI package has been successfully installed
  • Virtual environment created at: /opt/dp_cli_venv
  • CLI commands available at: /usr/local/bin/aella_cli
  • Login shell configured for stellar user

📋 How to Use Appliance CLI:

1. Test/Execute Appliance CLI:
   Simply run: aella_cli

   This will launch the appliance CLI interface.

2. Automatic CLI on New Login:
   When you connect to this KVM host as the 'stellar' user,
   the appliance CLI will automatically appear.

   The login shell has been configured to use aella_cli,
   so you don't need to run any commands manually.

3. Manual Execution:
   If you need to run it manually from another user:
   /usr/local/bin/aella_cli

💡 Note:
   The appliance CLI is now ready to use for managing
   your DP (Data Processor) appliances."

    # Calculate dialog size dynamically
    local dialog_dims
    dialog_dims=$(calc_dialog_size 20 90)
    local dialog_height dialog_width
    read -r dialog_height dialog_width <<< "${dialog_dims}"

    whiptail_msgbox "STEP 13 - Installation Complete" "${completion_msg}" "${dialog_height}" "${dialog_width}"

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 13. Install DP Appliance CLI package ====="
    echo
}


# --- STEP 14: MinIO S3 backup storage ---
dp_minio_settings_valid() {
  python3 - "$@" <<'PY_MINIO_SETTINGS'
import ipaddress,re,sys
try:
    ip,scheme,bucket,region=sys.argv[1:]
    ip=ipaddress.IPv4Address(ip)
    # The address must be a usable assigned management IPv4. RFC1918
    # numbering is not a prerequisite for a customer management network.
    if ip.is_unspecified or ip.is_loopback or ip.is_multicast or ip.is_link_local or ip.is_reserved or ip in ipaddress.IPv4Network("0.0.0.0/8"): raise ValueError()
    if scheme != "http": raise ValueError()
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]",bucket): raise ValueError()
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,62}",region): raise ValueError()
except ValueError: sys.exit(1)
PY_MINIO_SETTINGS
}

dp_minio_policy() {
  python3 - "$1" <<'PY_MINIO_POLICY'
import json,re,sys
b=sys.argv[1]
if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]",b): sys.exit(1)
arn="arn:aws:s3:::"+b
print(json.dumps({"Version":"2012-10-17","Statement":[
    {"Effect":"Allow","Action":["s3:ListBucket"],"Resource":[arn]},
    {"Effect":"Allow","Action":["s3:GetObject","s3:PutObject","s3:DeleteObject"],"Resource":[arn+"/*"]}
]}))
PY_MINIO_POLICY
}

dp_minio_artifacts_valid() {
  python3 - "$1" <<'PY_MINIO_ARTIFACT'
import hashlib,pathlib,re,stat,sys
p=pathlib.Path(sys.argv[1])
try:
    if not p.is_absolute() or p.resolve(strict=True)!=p or not p.is_dir(): raise ValueError("unsafe artifact path")
    for parent in (p,*p.parents):
        st=parent.stat()
        if st.st_uid!=0 or st.st_mode & 0o022: raise ValueError("artifact path must be root controlled")
    def regular(name):
        f=p/name; st=f.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid!=0 or st.st_mode & 0o022 or st.st_nlink!=1:
            raise ValueError("unsafe artifact: "+name)
        return f
    checks={}
    for line in regular("SHA256SUMS").read_text().splitlines():
        m=re.fullmatch(r"([0-9a-fA-F]{64}) [ *](minio|mc)",line)
        if not m or m[2] in checks: raise ValueError("invalid SHA256SUMS")
        checks[m[2]]=m[1].lower()
    if set(checks)!={"minio","mc"}: raise ValueError("both checksums required")
    for name,digest in checks.items():
        h=hashlib.sha256()
        with regular(name).open("rb") as f:
            for block in iter(lambda:f.read(1048576),b""): h.update(block)
        if h.hexdigest()!=digest: raise ValueError("checksum mismatch: "+name)
except (OSError,ValueError) as e:
    print(str(e),file=sys.stderr); sys.exit(1)
PY_MINIO_ARTIFACT
}

# Download only immutable, independently verified upstream release assets.
dp_minio_download() {
  local stage="$1"
  [[ "${DRY_RUN:-1}" == 0 ]] || return 1
  [[ "$(uname -m)" == x86_64 ]] || { log '[ERROR] MinIO automatic download requires an x86-64 host.'; return 1; }
  local -a curl_args=(--proto '=https' --proto-redir '=https' --fail --location --silent --show-error --retry 2 --connect-timeout 15 --max-time 180)
  log '[INFO] Downloading MinIO and mc.'
  curl "${curl_args[@]}" 'https://github.com/minio/minio/releases/download/RELEASE.2025-09-07T16-13-09Z/minio.linux-amd64.RELEASE.2025-09-07T16-13-09Z' -o "$stage/minio" || { log '[ERROR] MinIO download failed.'; return 1; }
  curl "${curl_args[@]}" 'https://github.com/minio/mc/releases/download/RELEASE.2025-08-13T08-35-41Z/mc.linux-amd64.RELEASE.2025-08-13T08-35-41Z' -o "$stage/mc" || { log '[ERROR] mc download failed.'; return 1; }
  printf '%s  minio\n%s  mc\n' \
    7c5bd8512c6e966455b1d198209358b2d191c77a83ab377c4073281065fb855f \
    01f866e9c5f9b87c2b09116fa5d7c06695b106242d829a8bb32990c00312e891 > "$stage/SHA256SUMS" || return 1
  (cd "$stage" && sha256sum -c SHA256SUMS) || { log '[ERROR] MinIO artifact checksum verification failed.'; return 1; }
  dp_minio_artifacts_valid "$stage" || return 1
  log '[SUCCESS] MinIO and mc download checksums verified.'
}

dp_minio_private_file() {
  [[ -f "$1" && ! -L "$1" && "$(stat -c '%u:%a:%h' -- "$1")" == 0:600:1 ]]
}

dp_minio_ready() {
  curl -fsS --connect-timeout 3 --max-time 5 "$1/minio/health/ready" >/dev/null 2>&1
}

dp_minio_validation() {
  local cfg=/etc/xdr-minio ip scheme bucket region extra
  if [[ ! -e "$cfg" && ! -L "$cfg" && ! -e /etc/systemd/system/xdr-minio.service ]]; then
    installer_validation_item INFO MINIO 'Optional MinIO S3 backup is not configured.'
    return 0
  fi
  if [[ -L "$cfg" || "$(stat -c '%u:%a' "$cfg" 2>/dev/null)" != 0:700 ]] ||
     ! dp_minio_private_file "$cfg/settings" || ! dp_minio_private_file "$cfg/server.env" ||
     ! dp_minio_private_file "$cfg/connection.txt" || ! dp_minio_private_file "$cfg/setup-complete"; then
    installer_validation_item FAIL MINIO 'MinIO setup is incomplete or credentials are not private.'
    return 0
  fi
  if ! IFS='|' read -r ip scheme bucket region extra < "$cfg/settings" ||
     [[ -n "$extra" ]] || ! dp_minio_settings_valid "$ip" "$scheme" "$bucket" "$region" ||
     [[ "$(cat "$cfg/setup-complete")" != "$ip|$scheme|$bucket|$region" ]]; then
    installer_validation_item FAIL MINIO 'Invalid MinIO HTTP configuration or completion record.'
    return 0
  fi
  if systemctl is-active --quiet xdr-minio.service && dp_minio_ready "$scheme://$ip:9000" &&
     [[ -x /opt/xdr-minio/bin/minio && -x /opt/xdr-minio/bin/mc && ! -L /stellar-backup &&
        "$(stat -c '%U:%G %a' /stellar-backup 2>/dev/null)" == 'xdr-minio:xdr-minio 750' ]]; then
    installer_validation_item OK MINIO 'Service readiness verified; initial S3 CRUD test recorded. DP backup not verified here.'
  else
    installer_validation_item FAIL MINIO 'MinIO service, storage or readiness failed.'
  fi
}


dp_minio_install() (
  [[ $# -eq 3 ]] || return 1
  umask 077
  local ip="$1" scheme=http bucket="$2" region="$3" stage=""
  local cfg=/etc/xdr-minio bin=/opt/xdr-minio/bin data=/stellar-backup unit=/etc/systemd/system/xdr-minio.service
  local endpoint="$scheme://$ip:9000" settings="$ip|$scheme|$bucket|$region"
  local admin admin_secret access secret name free listeners tmp=""
  [[ "${DRY_RUN:-1}" == 0 && "$EUID" == 0 ]] || return 1
  dp_minio_settings_valid "$ip" "$scheme" "$bucket" "$region" || return 1
  ip -o -4 addr show | awk -v wanted="$ip" '{split($4,a,"/");if(a[1]==wanted)found=1}END{exit !found}' || return 1
  for name in curl openssl python3 systemctl install ss getent useradd sha256sum uname; do command -v "$name" >/dev/null || return 1; done
  # Fresh server only; refuse to adopt existing accounts, service or data.
  for name in "$cfg" /opt/xdr-minio "$unit"; do
    [[ ! -e "$name" && ! -L "$name" ]] || { log '[ERROR] Existing MinIO installation; fresh installation refused.'; return 1; }
  done
  [[ ! -L "$data" ]] || return 1
  if [[ -e "$data" ]]; then
    [[ -d "$data" && "$(stat -c '%u' "$data")" == 0 ]] || return 1
    local entries
    entries=$(find "$data" -mindepth 1 -maxdepth 1 -print -quit) || return 1
    [[ -z "$entries" ]] || return 1
  fi
  if getent passwd xdr-minio >/dev/null || getent group xdr-minio >/dev/null ||
     systemctl cat xdr-minio.service >/dev/null 2>&1; then return 1; fi
  listeners=$(ss -H -ltn) || return 1
  if awk '{print $4}' <<< "$listeners" | grep -E ':(9000|9001)$' >/dev/null; then
    log '[ERROR] Port 9000 or 9001 already in use.'; return 1
  fi
  free=$(df -Pk "$([[ -d "$data" ]] && printf '%s' "$data" || printf /)" | awk 'NR==2 {print $4}') || return 1
  [[ "$free" =~ ^[0-9]+$ ]] && ((free >= 10485760)) || { log '[ERROR] At least 10 GiB free storage required.'; return 1; }
  # Prepare binaries before creating the service, account, storage or configuration.
  stage=$(mktemp -d /root/.xdr-minio-download.XXXXXX) || return 1
  trap '[[ -z "$tmp" ]] || rm -rf -- "$tmp"; [[ -z "$stage" ]] || rm -rf -- "$stage"' EXIT
  dp_minio_download "$stage" || return 1
  admin="xdradmin$(openssl rand -hex 8)" || return 1
  admin_secret=$(openssl rand -hex 24) || return 1
  access="xdrdp$(openssl rand -hex 8)" || return 1
  secret=$(openssl rand -hex 24) || return 1
  [[ "$admin" =~ ^xdradmin[0-9a-f]{16}$ && "$access" =~ ^xdrdp[0-9a-f]{16}$ &&
     "$admin_secret" =~ ^[0-9a-f]{48}$ && "$secret" =~ ^[0-9a-f]{48}$ ]] || return 1
  install -d -m 0700 "$cfg" || return 1
  install -d -m 0755 "$bin" || return 1
  install -m 0755 "$stage/minio" "$bin/minio" && install -m 0755 "$stage/mc" "$bin/mc" || return 1
  "$bin/minio" --version >/dev/null 2>&1 && "$bin/mc" --version >/dev/null 2>&1 || return 1
  printf '%s\n' "$settings" > "$cfg/settings" || return 1
  printf 'MINIO_ROOT_USER=%s\nMINIO_ROOT_PASSWORD=%s\nMINIO_SITE_REGION=%s\nMINIO_BIND=%s:9000\nMINIO_BROWSER=off\n' \
    "$admin" "$admin_secret" "$region" "$ip" > "$cfg/server.env" || return 1
  printf 'Name: stellar-backup\nMode: Backup/Restore\nType: general_s3\nEndpoint URL: %s\nBucket: %s\nAccess Token: %s\nSecret Token: %s\nRegion: %s\n' \
    "$endpoint" "$bucket" "$access" "$secret" "$region" > "$cfg/connection.txt" || return 1
  useradd --system --user-group --home-dir "$data" --no-create-home --shell /usr/sbin/nologin xdr-minio || return 1
  install -d -o xdr-minio -g xdr-minio -m 0750 "$data" || return 1
  # Keep an explicit empty, root-controlled certificate directory to force HTTP.
  install -d -o root -g xdr-minio -m 0750 /opt/xdr-minio/certs || return 1
  tmp=$(mktemp -d "$cfg/.setup.XXXXXX") || return 1
  cat > "$tmp/unit" <<'MINIO_UNIT'
[Unit]
Description=XDR Installer MinIO S3 backup storage
Wants=network-online.target
After=network-online.target
RequiresMountsFor=/stellar-backup

[Service]
User=xdr-minio
Group=xdr-minio
EnvironmentFile=/etc/xdr-minio/server.env
ExecStart=/opt/xdr-minio/bin/minio server --address ${MINIO_BIND} --console-address 127.0.0.1:9001 --certs-dir /opt/xdr-minio/certs /stellar-backup
Restart=on-failure
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/stellar-backup
UMask=0077

[Install]
WantedBy=multi-user.target
MINIO_UNIT
  install -m 0644 "$tmp/unit" "$unit" || return 1
  systemctl daemon-reload && systemctl enable --now xdr-minio.service >/dev/null 2>&1 || return 1
  local ready=0 attempt
  for attempt in {1..30}; do
    if dp_minio_ready "$endpoint"; then ready=1; break; fi
    sleep 2
  done
  ((ready)) || { log '[ERROR] MinIO HTTP readiness failed; check service and endpoint.'; return 1; }
  local mc="$bin/mc" admin_url dp_url probe readback='' probe_ok=0
  admin_url="$scheme://$admin:$admin_secret@$ip:9000"
  dp_url="$scheme://$access:$secret@$ip:9000"
  export MC_CONFIG_DIR="$tmp/mc"
  dp_minio_policy "$bucket" > "$tmp/policy.json" || return 1
  MC_HOST_xdradmin="$admin_url" "$mc" mb --region "$region" "xdradmin/$bucket" >/dev/null 2>&1 || return 1
  MC_HOST_xdradmin="$admin_url" "$mc" anonymous set none "xdradmin/$bucket" >/dev/null 2>&1 || return 1
  MC_HOST_xdradmin="$admin_url" "$mc" admin policy create xdradmin stellar-backup-only "$tmp/policy.json" >/dev/null 2>&1 || return 1
  MC_HOST_xdradmin="$admin_url" "$mc" admin user add xdradmin "$access" "$secret" >/dev/null 2>&1 || return 1
  MC_HOST_xdradmin="$admin_url" "$mc" admin policy attach xdradmin stellar-backup-only --user "$access" >/dev/null 2>&1 || return 1
  probe="xdr-installer-probe-$(openssl rand -hex 16)" || return 1
  printf '%s\n' "$probe" > "$tmp/probe" || return 1
  MC_HOST_xdrdp="$dp_url" "$mc" ls "xdrdp/$bucket" >/dev/null 2>&1 || return 1
  MC_HOST_xdrdp="$dp_url" "$mc" cp "$tmp/probe" "xdrdp/$bucket/$probe" >/dev/null 2>&1 || return 1
  if readback=$(MC_HOST_xdrdp="$dp_url" "$mc" cat "xdrdp/$bucket/$probe" 2>/dev/null) && [[ "$readback" == "$probe" ]]; then probe_ok=1; fi
  MC_HOST_xdrdp="$dp_url" "$mc" rm "xdrdp/$bucket/$probe" >/dev/null 2>&1 || {
    log "[ERROR] Probe cleanup failed: $bucket/$probe"; return 1;
  }
  ((probe_ok)) || return 1
  printf '%s\n' "$settings" > "$cfg/setup-complete" || return 1
  log '[SUCCESS] MinIO readiness and dedicated DP account LIST/PUT/GET/DELETE verified.'
)

# Read only complete installer-owned HTTP settings; never source credential files.
dp_minio_existing_settings() {
  local cfg="${1:-/etc/xdr-minio}" ip scheme bucket region extra f
  [[ ! -L "$cfg" && -d "$cfg" && "$(stat -c '%u:%a' "$cfg")" == 0:700 ]] || return 1
  for f in settings setup-complete server.env connection.txt; do
    dp_minio_private_file "$cfg/$f" || return 1
  done
  IFS='|' read -r ip scheme bucket region extra < "$cfg/settings" || return 1
  [[ -z "$extra" ]] && dp_minio_settings_valid "$ip" "$scheme" "$bucket" "$region" || return 1
  [[ "$(cat "$cfg/settings")" == "$ip|$scheme|$bucket|$region" &&
     "$(cat "$cfg/setup-complete")" == "$ip|$scheme|$bucket|$region" ]] || return 1
  [[ "$(grep '^MINIO_BIND=' "$cfg/server.env")" == "MINIO_BIND=$ip:9000" &&
     "$(grep '^Endpoint URL: ' "$cfg/connection.txt")" == "Endpoint URL: http://$ip:9000" &&
     "$(grep '^Bucket: ' "$cfg/connection.txt")" == "Bucket: $bucket" &&
     "$(grep '^Region: ' "$cfg/connection.txt")" == "Region: $region" ]] || return 1
  printf '%s|%s|%s|%s\n' "$ip" "$scheme" "$bucket" "$region"
}

# Stage all four replacement files and retain a private recovery copy.
# The data directory, service definition, users, bucket and credentials are untouched.
dp_minio_rebind() (
  umask 077
  local new="$1" cfg=/etc/xdr-minio bin=/opt/xdr-minio/bin
  local old scheme bucket region extra settings backup f access secret ready=0 i
  [[ "${DRY_RUN:-1}" == 0 && "$EUID" == 0 ]] || return 1
  settings=$(dp_minio_existing_settings "$cfg") || return 1
  IFS='|' read -r old scheme bucket region extra <<< "$settings"
  dp_minio_settings_valid "$new" http "$bucket" "$region" || return 1
  ip -o -4 addr show | awk -v wanted="$new" '{split($4,a,"/");if(a[1]==wanted)found=1}END{exit !found}' || { log '[ERROR] New IP is not configured on the host.'; return 1; }
  [[ -x "$bin/mc" && -x "$bin/minio" && ! -L /stellar-backup &&
     "$(stat -c '%U:%G %a' /stellar-backup)" == 'xdr-minio:xdr-minio 750' ]] || return 1
  systemctl cat xdr-minio.service >/dev/null 2>&1 || return 1
  access=$(sed -n 's/^Access Token: //p' "$cfg/connection.txt")
  secret=$(sed -n 's/^Secret Token: //p' "$cfg/connection.txt")
  [[ "$access" =~ ^xdrdp[0-9a-f]{16}$ && "$secret" =~ ^[0-9a-f]{48}$ ]] || return 1
  # Existing address may already be gone; never require the old endpoint to be healthy.
  local listeners
  listeners=$(ss -Htn state established '( sport = :9000 )') || return 1
  [[ -z "$listeners" ]] || { log '[ERROR] Active S3 connections. Stop backups/downloads and retry.'; return 1; }
  backup=$(mktemp -d "$cfg/rebind-backup.XXXXXX") || return 1
  mkdir -m 0700 "$backup/new" || return 1
  for f in settings setup-complete server.env connection.txt; do
    cp -p -- "$cfg/$f" "$backup/$f" || return 1
  done
  printf '%s|http|%s|%s\n' "$new" "$bucket" "$region" > "$backup/new/settings" || return 1
  cp -p "$backup/new/settings" "$backup/new/setup-complete" || return 1
  sed "s/^MINIO_BIND=.*/MINIO_BIND=$new:9000/" "$backup/server.env" > "$backup/new/server.env" || return 1
  sed "s|^Endpoint URL: .*|Endpoint URL: http://$new:9000|" "$backup/connection.txt" > "$backup/new/connection.txt" || return 1
  # Restore the prior settings on any normal error or interrupt. Keep the
  # backup path for recovery even if the previous address no longer exists.
  local changed=0
  rollback() {
    local rc=$? restored=1 name
    trap - EXIT HUP INT TERM
    if (( rc != 0 && changed )); then
      log "[ERROR] IP change failed. Restoring configuration from $backup"
      for name in settings setup-complete server.env connection.txt; do
        install -m 0600 "$backup/$name" "$backup/new/$name" &&
          mv -T -- "$backup/new/$name" "$cfg/$name" || restored=0
      done
      if ((restored)) && systemctl restart xdr-minio.service && dp_minio_ready "http://$old:9000"; then
        log '[INFO] Previous settings and service restored.'
      else
        log "[ERROR] Previous endpoint may be unavailable after host IP change. Recovery files: $backup. Retry STEP 14 after checking the host IP."
      fi
    fi
    exit "$rc"
  }
  trap rollback EXIT
  trap 'exit 1' HUP INT TERM
  changed=1
  for f in settings setup-complete server.env connection.txt; do
    mv -T -- "$backup/new/$f" "$cfg/$f" || return 1
  done
  systemctl restart xdr-minio.service || return 1
  for i in {1..15}; do
    if dp_minio_ready "http://$new:9000"; then ready=1; break; fi
    sleep 2
  done
  ((ready)) || return 1
  # Confirm the existing DP account can still list the existing bucket.
  export MC_CONFIG_DIR="$backup/mc"
  MC_HOST_xdrdp="http://$access:$secret@$new:9000" "$bin/mc" ls "xdrdp/$bucket" >/dev/null 2>&1 || return 1
  dp_minio_existing_settings "$cfg" >/dev/null || return 1
  log "[SUCCESS] MinIO endpoint updated to http://$new:9000. Previous settings: $backup"
  trap - EXIT HUP INT TERM
  return 0
)

dp_minio_rebind_menu() {
  local settings old scheme bucket region new default_ip
  settings=$(dp_minio_existing_settings) || { whiptail_msgbox 'STEP 14 - Existing MinIO' 'Existing configuration is incomplete or inconsistent. Review /etc/xdr-minio and the installer log. No changes applied.'; return 1; }
  IFS='|' read -r old scheme bucket region <<< "$settings"
  default_ip=$(ip -o -4 addr show dev "${MGT_NIC_NAME:-mgt}" 2>/dev/null | awk 'NR==1 {split($4,a,"/");print a[1]}') || default_ip=''
  new=$(whiptail_inputbox 'STEP 14 - Change MinIO IP' "Current endpoint: http://$old:9000. Enter the new KVM host Management IPv4 address already configured on the host." "${default_ip:-$old}") || return 2
  dp_minio_settings_valid "$new" http "$bucket" "$region" || { whiptail_msgbox 'STEP 14 - Invalid IP' 'Enter a valid management IPv4 address.'; return 1; }
  if ! whiptail_yesno 'STEP 14 - Confirm IP change' "Old endpoint: http://$old:9000\nNew endpoint: http://$new:9000\nBucket and credentials are preserved. Finish/stop all backup and download jobs first. MinIO will restart. Continue?"; then return 2; fi
  if [[ "${DRY_RUN:-1}" == 1 ]]; then
    whiptail_msgbox 'STEP 14 - DRY RUN' 'Would update the MinIO endpoint and restart the service. No changes applied.'
    return 0
  fi
  if ! dp_minio_rebind "$new"; then
    whiptail_msgbox 'STEP 14 - IP change failed' 'Check the new host IP, active S3 connections, installer log and journalctl -u xdr-minio. Existing backup data and credentials are unchanged.'
    return 1
  fi
  whiptail_msgbox 'STEP 14 - MinIO IP updated' "Endpoint: http://$new:9000\nExisting Bucket, Access/Secret Tokens and backups preserved.\ncat /etc/xdr-minio/connection.txt\nUpdate the Endpoint URL in DP backup storage settings and verify backup access." 17 85
  return 0
}

step_14_configure_minio_backup() {
  local ip scheme=http bucket=stellar-backup region=us-east-1
  if [[ -e /etc/xdr-minio || -L /etc/xdr-minio || -e /etc/systemd/system/xdr-minio.service ]]; then
    dp_minio_rebind_menu
    return $?
  fi
  # The common STEP confirmation is sufficient for a fresh installation.
  # Use the existing management address and requested fixed defaults.
  ip=$(ip -o -4 addr show dev "${MGT_NIC_NAME:-mgt}" scope global 2>/dev/null | awk '{split($4,a,"/");print a[1]}') || ip=''
  if [[ "${DRY_RUN:-1}" == 1 && -z "$ip" ]]; then ip="${MGT_IP_ADDR:-}"; fi
  if ! dp_minio_settings_valid "$ip" "$scheme" "$bucket" "$region"; then
    whiptail_msgbox 'STEP 14 - Invalid management IP' 'Configure a single usable Management IPv4 in STEP 03 before installing MinIO.'
    return 1
  fi
  if [[ "${DRY_RUN:-1}" == 1 ]]; then
    whiptail_msgbox 'STEP 14 - DRY RUN' 'Would download and verify MinIO and mc, install the service, create private bucket/account and test S3 operations. No changes applied.'
    return 0
  fi
  if ! dp_minio_install "$ip" "$bucket" "$region"; then
    log '[ERROR] STEP 14 incomplete. DP backup registration not performed.'
    whiptail_msgbox 'STEP 14 - MinIO setup failed' 'Check Internet access to GitHub, installer log and journalctl -u xdr-minio. Partial installation requires administrator review; existing data will not be overwritten.'
    return 1
  fi
  whiptail_msgbox 'STEP 14 - MinIO ready' "S3 LIST/PUT/GET/DELETE passed.\nDP: System > Data Management > Snapshot Storage Configuration > Add External Storage.\nMode: Backup/Restore; Type: general_s3.\nEndpoint: $scheme://$ip:9000\nBucket: $bucket\nRegion: $region\nView all DP connection details (including Access/Secret Tokens) as root:\n  cat /etc/xdr-minio/connection.txt\nKeep the credentials private. Register and verify actual DP backup/restore separately.\nFor laptop export after backup completes, see the mc mirror instructions in README." 23 90
  return 0
}



menu_config() {
  while true; do
    # Load latest configuration
    load_config

    # Determine ACPS Password display text
    local acps_password_display
    if [[ -n "${ACPS_PASSWORD:-}" ]]; then
      acps_password_display="(Configured)"
    else
      acps_password_display="(Not Set)"
    fi

    local msg
    msg="Current Configuration\n\n"
    msg+="DRY_RUN      : ${DRY_RUN}\n"
    msg+="DP_VERSION   : ${DP_VERSION}\n"
    msg+="ACPS_USER    : ${ACPS_USERNAME:-<Not Set>}\n"
    msg+="ACPS_PASSWORD: ${acps_password_display}\n"
    msg+="ACPS_URL     : ${ACPS_BASE_URL:-<Not Set>}\n"
    msg+="MGT mode     : ${MGT_REDUNDANCY_MODE:-single}\n"
    msg+="MGT_NIC      : ${MGT_NIC:-<Not Set>}\n"
    if [[ "${MGT_REDUNDANCY_MODE:-single}" == "active-passive" ]]; then
      msg+="MGT active   : ${MGT_ACTIVE_NIC:-<Not Set>} (PCI ${MGT_ACTIVE_NIC_PCI:-?})\n"
      msg+="MGT passive  : ${MGT_PASSIVE_NIC:-<Not Set>} (PCI ${MGT_PASSIVE_NIC_PCI:-?})\n"
    fi
    msg+="CLTR0_NIC    : ${CLTR0_NIC:-<Not Set>}\n"
    msg+="DATA_SSD_LIST: ${DATA_SSD_LIST:-<Not Set>}\n"
    msg+="CLUSTER_NIC_TYPE: ${CLUSTER_NIC_TYPE:-BRIDGE}\n"

    # Calculate menu size dynamically (7 menu items)
    local menu_dims
    menu_dims=$(calc_menu_size 7 80 8)
    local menu_height menu_width menu_list_height
    read -r menu_height menu_width menu_list_height <<< "${menu_dims}"

    # Center-align the menu message based on terminal height
    local centered_msg
    centered_msg=$(center_menu_message "${msg}\n" "${menu_height}")

    local choice
    # Temporarily disable set -e to handle cancel gracefully
    set +e
    choice=$(whiptail --title "XDR Installer - Configuration" \
      --menu "${centered_msg}" \
      "${menu_height}" "${menu_width}" "${menu_list_height}" \
      "1" "Toggle DRY_RUN (0/1)" \
      "2" "Set DP_VERSION" \
      "3" "Set ACPS Account/Password" \
      "4" "Set ACPS URL" \
      "5" "Set Cluster Interface Type (${CLUSTER_NIC_TYPE:-BRIDGE})" \
      "6" "Set MGT redundancy (${MGT_REDUNDANCY_MODE:-single})" \
      "7" "Go Back" \
      3>&1 1>&2 2>&3)
    local menu_rc=$?
    set -e

    if [[ ${menu_rc} -ne 0 ]]; then
      # ESC or Cancel pressed - go back to main menu
      break
    fi

    # Additional check: if choice is empty, also break
    if [[ -z "${choice}" ]]; then
      break
    fi

    case "${choice}" in
      "1")
        # Toggle DRY_RUN
        if [[ "${DRY_RUN}" -eq 1 ]]; then
          # Calculate dialog size dynamically and center message
          local dialog_dims
          dialog_dims=$(calc_dialog_size 12 70)
          local dialog_height dialog_width
          read -r dialog_height dialog_width <<< "${dialog_dims}"
          local centered_msg
          centered_msg=$(center_message "Current DRY_RUN=1 (simulation mode).\n\nChange to DRY_RUN=0 to execute actual commands?")

          # Temporarily disable set -e to handle cancel gracefully
          set +e
          whiptail --title "DRY_RUN Configuration" \
                   --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
          local dry_toggle_rc=$?
          set -e

          if [[ ${dry_toggle_rc} -eq 0 ]]; then
            DRY_RUN=0
          fi
        else
          # Calculate dialog size dynamically and center message
          local dialog_dims
          dialog_dims=$(calc_dialog_size 12 70)
          local dialog_height dialog_width
          read -r dialog_height dialog_width <<< "${dialog_dims}"
          local centered_msg
          centered_msg=$(center_message "Current DRY_RUN=0 (actual execution mode).\n\nSafely change to DRY_RUN=1 (simulation mode)?")

          # Temporarily disable set -e to handle cancel gracefully
          set +e
          whiptail --title "DRY_RUN Configuration" \
                   --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
          local dry_toggle_rc=$?
          set -e

          if [[ ${dry_toggle_rc} -eq 0 ]]; then
            DRY_RUN=1
          fi
        fi
        save_config
        ;;

      "2")
        # Set DP_VERSION
        local new_ver
        # Temporarily disable set -e to handle cancel gracefully
        set +e
        new_ver=$(whiptail_inputbox "DP_VERSION Configuration" "Enter DP version (e.g., 6.5.0)." "${DP_VERSION}" 10 60)
        local ver_rc=$?
        set -e

        if [[ ${ver_rc} -ne 0 ]] || [[ -z "${new_ver}" ]]; then
          continue
        fi
        if [[ -n "${new_ver}" ]]; then
          DP_VERSION="${new_ver}"
          save_config
          whiptail_msgbox "DP_VERSION Configuration" "DP_VERSION has been set to ${DP_VERSION}." 8 60
        fi
        ;;

      "3")
        # ACPS account / password
        local user pass
        # Temporarily disable set -e to handle cancel gracefully
        set +e
        user=$(whiptail_inputbox "ACPS Account Configuration" "Enter ACPS account (ID)." "${ACPS_USERNAME}" 10 60)
        local user_rc=$?
        set -e
        if [[ ${user_rc} -ne 0 ]] || [[ -z "${user}" ]]; then
          continue
        fi

        # For password, use whiptail directly with passwordbox (we'll add dynamic sizing)
        local dialog_dims
        dialog_dims=$(calc_dialog_size 10 60)
        local dialog_height dialog_width
        read -r dialog_height dialog_width <<< "${dialog_dims}"
        local centered_pass_msg
        centered_pass_msg=$(center_message "Enter ACPS password.\n(This value will be saved to the config file and automatically used in STEP 09)")

        # Temporarily disable set -e to handle cancel gracefully
        set +e
        pass=$(whiptail --title "ACPS Password Configuration" \
                        --passwordbox "${centered_pass_msg}" "${dialog_height}" "${dialog_width}" "${ACPS_PASSWORD}" \
                        3>&1 1>&2 2>&3)
        local pass_rc=$?
        set -e
        if [[ ${pass_rc} -ne 0 ]] || [[ -z "${pass}" ]]; then
          continue
        fi

        ACPS_USERNAME="${user}"
        ACPS_PASSWORD="${pass}"
        save_config
        whiptail_msgbox "ACPS Account Configuration" "ACPS_USERNAME has been set to '${ACPS_USERNAME}'." 8 70
        ;;

      "4")
        # ACPS URL
        local new_url
        # Temporarily disable set -e to handle cancel gracefully
        set +e
        new_url=$(whiptail_inputbox "ACPS URL Configuration" "Enter ACPS BASE URL." "${ACPS_BASE_URL}" 10 70)
        local url_rc=$?
        set -e

        if [[ ${url_rc} -ne 0 ]] || [[ -z "${new_url}" ]]; then
          continue
        fi
        if [[ -n "${new_url}" ]]; then
          ACPS_BASE_URL="${new_url}"
          save_config
          whiptail_msgbox "ACPS URL Configuration" "ACPS_BASE_URL has been set to '${ACPS_BASE_URL}'." 8 70
        fi
        ;;

      "5")
        # Cluster Interface Type
        local current_type="${CLUSTER_NIC_TYPE:-BRIDGE}"
        local type_choice
        local new_type=""

        # Temporarily disable set -e to handle cancel gracefully
        set +e
        type_choice=$(whiptail --title "Cluster Interface Type Configuration" \
          --default-item "$(if [[ "$current_type" == SRIOV ]]; then echo 1; else echo 2; fi)" \
          --menu "Select Cluster Interface Type:\n\nCurrent: ${current_type}\n\n⚠️  Changing mode requires STEP 03 re-execution" \
          12 70 2 \
          "1" "SR-IOV (Virtual Function Passthrough)" \
          "2" "Bridge (Linux Bridge)" \
          3>&1 1>&2 2>&3)
        local type_rc=$?
        set -e

        if [[ ${type_rc} -ne 0 ]] || [[ -z "${type_choice}" ]]; then
          continue
        fi

        case "${type_choice}" in
          "1")
            new_type="SRIOV"
            ;;
          "2")
            new_type="BRIDGE"
            ;;
          *)
            continue
            ;;
        esac

        # Confirm mode change
        if [[ "${new_type}" != "${current_type}" ]]; then
          local switch_msg=""
          if [[ "${current_type}" == "SRIOV" ]] && [[ "${new_type}" == "BRIDGE" ]]; then
            switch_msg="Switching from SR-IOV to Bridge mode:\n\n• SR-IOV VFs will be removed\n• Bridge will be created\n• STEP 03 must be re-executed"
          elif [[ "${current_type}" == "BRIDGE" ]] && [[ "${new_type}" == "SRIOV" ]]; then
            switch_msg="Switching from Bridge to SR-IOV mode:\n\n• Existing bridge will be removed\n• SR-IOV VFs will be created\n• STEP 03 must be re-executed"
          fi

          if [[ -n "${switch_msg}" ]]; then
            set +e
            whiptail --title "Cluster Interface Type Change" \
              --yesno "${switch_msg}\n\nProceed with mode change?" \
              15 70
            local confirm_rc=$?
            set -e

            if [[ ${confirm_rc} -ne 0 ]]; then
              continue
            fi
          fi
        fi

        CLUSTER_NIC_TYPE="${new_type}"
        save_config

        local info_msg="CLUSTER_NIC_TYPE has been set to '${CLUSTER_NIC_TYPE}'."
        if [[ "${new_type}" != "${current_type}" ]]; then
          info_msg="${info_msg}\n\n⚠️  IMPORTANT: Re-run STEP 03 to apply the mode change."
        fi

        whiptail_msgbox "Cluster Interface Type Configuration" "${info_msg}" 10 70
        ;;

      "6")
        # Management NIC redundancy (mgt only)
        local mgt_mode_cur="${MGT_REDUNDANCY_MODE:-single}"
        local mgt_mode_new=""
        set +e
        mgt_mode_new=$(whiptail --title "Management NIC redundancy" \
          --menu "Select management interface mode.\n\nCurrent: ${mgt_mode_cur}\n\n• single: one physical NIC renamed to mgt\n• active-passive: Linux bonding (active-backup), logical mgt bond + mgtpri/mgtbak\n\nRe-run STEP 01 after changing this." \
          14 78 2 \
          "1" "single (one physical mgt NIC)" \
          "2" "active-passive (bond: mgt + mgtpri + mgtbak)" \
          3>&1 1>&2 2>&3)
        local mgtm_rc=$?
        set -e
        if [[ ${mgtm_rc} -ne 0 ]] || [[ -z "${mgt_mode_new}" ]]; then
          continue
        fi
        case "${mgt_mode_new}" in
          "1") MGT_REDUNDANCY_MODE="single" ;;
          "2") MGT_REDUNDANCY_MODE="active-passive" ;;
          *) continue ;;
        esac
        save_config
        whiptail_msgbox "Management NIC redundancy" "MGT_REDUNDANCY_MODE is now '${MGT_REDUNDANCY_MODE}'.\n\nRe-run STEP 01 to select NICs for this mode, then STEP 03 to apply." 12 78
        ;;

      "7")
        break
        ;;

      *)
        ;;
    esac
  done
}


#######################################
# Menu UI
#######################################

show_log() {
  if [[ ! -f "${LOG_FILE}" ]]; then
    echo "Log file does not exist yet." > /tmp/xdr_log.txt
  else
    tail -n 200 "${LOG_FILE}" > /tmp/xdr_log.txt
  fi

  show_textbox "Installation Log (Last 200 lines)" /tmp/xdr_log.txt
}

# Build validation summary and return as English message




dp_validate_cdrom_sources() {
  local vm="$1" role="$2" ver="$3" xml
  xml=$(virsh dumpxml "$vm" --inactive 2>/dev/null) || return 1
  printf '%s\n' "$xml" | python3 -c '
import pathlib, re, sys, xml.etree.ElementTree as ET
role, version = sys.argv[1:]
if role not in ("dl", "da"):
    raise SystemExit(1)
root = ET.parse(sys.stdin).getroot()
warnings = []
for disk in root.findall("devices/disk"):
    if disk.get("device") != "cdrom":
        continue
    src = disk.find("source")
    if src is None:
        continue
    if src.get("file") is None:
        warnings.append("Non-file CD-ROM source requires review")
        continue
    p = pathlib.Path(src.get("file"))
    if not p.is_absolute():
        warnings.append("Non-absolute CD-ROM path requires review")
        continue
    valid_name = re.fullmatch(role + r"-(?:master|worker[0-9]+)", p.stem.removesuffix("-seed").removesuffix("-cidata"))
    standard = (valid_name and p.name.endswith("-seed.iso") and
                p.parent == pathlib.Path("/var/lib/libvirt/images"))
    kt = (version == "6.2.1" and valid_name and p.name.endswith("-cidata.iso") and
          p.parent.name == p.stem.removesuffix("-cidata") and
          p.parent.parent == pathlib.Path("/stellar") / role / "images")
    if not (standard or kt):
        warnings.append("Unexpected CD-ROM source: " + str(p))
    elif not p.is_file():
        warnings.append("Required Cloud-init seed is missing: " + str(p))
if warnings:
    print("\n".join(warnings))
    raise SystemExit(2)
print("Only expected Cloud-init media, or no attached CD-ROM source")
' "$role" "$ver"
}




#######################################
# Script usage guide (using show_paged)
#######################################
show_usage_help() {

  local msg
  msg=$'═══════════════════════════════════════════════════════════════
        ⭐ Stellar Cyber Open XDR Platform – KVM DP Installer Usage Guide ⭐
═══════════════════════════════════════════════════════════════


📌 **Prerequisites and Getting Started**
────────────────────────────────────────────────────────────
• This installer requires *root privileges*.
  Setup steps:
    1) Switch to root: sudo -i
    2) Create directory: mkdir -p /root/xdr-installer
    3) Save this script to that directory
    4) Make executable: chmod +x installer.sh
    5) Execute: ./installer.sh

• Navigation in this guide:
  - Press **SPACEBAR** or **↓** to scroll to next page
  - Press **↑** to scroll to previous page
  - Press **q** to exit


═══════════════════════════════════════════════════════════════
📋 **Main Menu Options Overview**
═══════════════════════════════════════════════════════════════

┌─────────────────────────────────────────────────────────────┐
│ 1. Auto Execute All Steps                                    │
│    → Automatically runs all steps from the next incomplete   │
│    → Resumes from last completed step after reboot          │
│    → Best for: Initial installation or continuing after      │
│      reboot                                                  │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 2. Select and Run Specific Step Only                        │
│    → Run individual steps independently                      │
│    → Best for: VM redeployment, image updates, or           │
│      reconfiguring specific components                       │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 3. Configuration                                             │
│    → Configure installation parameters:                      │
│      • DRY_RUN: Simulation mode (default: 1)                │
│      • DP_VERSION: Data Processor version                    │
│      • ACPS credentials (username, password, URL)             │
│      • Hardware selections (NIC, disks)                     │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 4. Full Configuration Validation                            │
│    → Comprehensive system validation                         │
│    → Checks: KVM, VMs, network, SR-IOV, storage, MinIO S3 backup  │
│    → Displays errors and warnings with detailed logs         │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 5. Script Usage Guide                                        │
│    → Displays this help guide                                │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 6. Exit                                                      │
│    → Exit the installer                                      │
└─────────────────────────────────────────────────────────────┘


═══════════════════════════════════════════════════════════════
🔰 **Scenario 1: Fresh Installation (Ubuntu 24.04)**
═══════════════════════════════════════════════════════════════

Step-by-Step Process:
────────────────────────────────────────────────────────────
1. Initial Setup:
   • Configure menu 3: Set DRY_RUN=0, DP_VERSION, ACPS credentials
   • Select menu 1 to start automatic installation

2. Installation Flow:
   STEP 01 → Hardware/NIC/Disk detection and selection
   STEP 02 → HWE kernel installation
   STEP 03 → NIC renaming, network configuration (ifupdown)
            ⚠️  System will automatically reboot after STEP 03

3. After First Reboot:
   • Run script again
   • Select menu 1 → Automatically continues from STEP 04

4. Continue Installation:
   STEP 04 → KVM/Libvirt installation
   STEP 05 → Kernel parameter tuning (IOMMU, KSM, Swap)
            ⚠️  System will automatically reboot after STEP 05

5. After Second Reboot:
   • Run script again
   • Select menu 1 → Automatically continues from STEP 06

6. Final Steps:
   STEP 06 → SR-IOV drivers + NTPsec
   STEP 07 → LVM storage setup
   STEP 08 → Libvirt hooks + OOM recovery
   STEP 09 → DP image download
   STEP 10 → DL-master VM deployment
   STEP 11 → DA-master VM deployment
   STEP 12 → SR-IOV VF passthrough + CPU affinity
   STEP 13 → DP Appliance CLI installation
   STEP 14 → MinIO S3 backup storage

7. Verification:
   • Select menu 4 to validate complete installation


═══════════════════════════════════════════════════════════════
**STEP 14: Configure MinIO S3 Backup Storage**

Automatically downloads MinIO and mc from official GitHub release assets and verifies pinned SHA-256 digests.
Internet access to GitHub is required.
The HTTP-only S3 API binds to a private host IP on TCP 9000; console is local-only.
Use only an isolated trusted network; no TLS certificates are needed.
Creates a private bucket and dedicated DP account with bucket-scoped permissions.
View the connection details and credentials as root: cat /etc/xdr-minio/connection.txt
Register general_s3 in DP Snapshot Storage Configuration and verify backup/restore.
Data directory: /stellar-backup. Size and monitor the filesystem.
Fresh installation only; partial installations require administrator review.

🔧 **Scenario 2: Partial Installation or Reconfiguration**
═══════════════════════════════════════════════════════════════

When to Use:
────────────────────────────────────────────────────────────
• Some steps already completed
• Need to update specific components
• Changing configuration (NIC, disk, version)

Process:
────────────────────────────────────────────────────────────
1. Review current state:
   • Main menu shows last completed step
   • Check menu 4 (validation) for current status

2. Configure if needed:
   • Menu 3: Update DRY_RUN, DP_VERSION, or credentials

3. Continue or re-run:
   • Menu 1: Auto-continue from next incomplete step
   • Menu 2: Run specific steps that need updating


═══════════════════════════════════════════════════════════════
🧩 **Scenario 3: Specific Operations**
═══════════════════════════════════════════════════════════════

Common Use Cases:

Rename Existing VM (main menu 7):
  Select the configured DL or DA VM; enter a same-role master/workerN name.
  The operation preserves disk paths, UUID, and guest application role.
  It warns of downtime, requires typed confirmation, and preserves original power/autostart state.
  DRY_RUN previews only; backups and recovery records are private under the installer state directory.
  Resolve any pending rename before running another installation step.

────────────────────────────────────────────────────────────
• DL/DA VM Redeployment:
  → Menu 2 → STEP 10 (DL-master) or STEP 11 (DA-master)
  → Configure vCPU, memory, disk size as needed

• Update DP Version:
  → Menu 2 → STEP 09 (Download DP image)
  → Old version files are automatically cleaned up

• Network Configuration Change:
  → Menu 2 → STEP 01 (Hardware selection) → STEP 03 (Network)
  → STEP 12 (SR-IOV) if cluster NIC changed

• Reconfigure Storage:
  → Menu 2 → STEP 07 (LVM storage)
  → Note: Existing data may be affected

• MinIO S3 backup storage:
  → Menu 2 → STEP 14
  → Configure the private endpoint, bucket and S3 credentials


═══════════════════════════════════════════════════════════════
🔍 **Scenario 4: Validation and Troubleshooting**
═══════════════════════════════════════════════════════════════

Full System Validation:
────────────────────────────────────────────────────────────
• Select menu 4 (Full Configuration Validation)

Validation Checks:
────────────────────────────────────────────────────────────
✓ KVM/Libvirt installation and service status
✓ DL/DA VM deployment and running status
✓ Network configuration (NIC naming, IPs, routing)
✓ SR-IOV configuration (PF/VF status, passthrough)
✓ Storage configuration (LVM volumes, mount points)
✓ Service status (libvirtd, ntpsec)
✓ MinIO S3 backup (STEP 14): service, readiness and private configuration

Understanding Results:
────────────────────────────────────────────────────────────
• ✅ Green checkmarks: Configuration is correct
• ⚠️  Yellow warnings: Review recommended, may need attention
• ❌ Red errors: Must be fixed before proceeding

Fixing Issues:
────────────────────────────────────────────────────────────
• Review detailed log (option available after validation)
• Identify which step needs to be re-run
• Menu 2 → Select the specific step to fix
• Re-run validation after fixes


═══════════════════════════════════════════════════════════════
📦 **Hardware and Software Requirements**
═══════════════════════════════════════════════════════════════

Operating System:
────────────────────────────────────────────────────────────
• Ubuntu Server 24.04 LTS
• Installation: Keep default options (add SSH only)
• OS disk: Separate SSD, 1.7GB+ recommended
• Network: Default management network (MGT) via netplan
           (Will be converted to ifupdown during installation)

Server Hardware (Dell R650 or higher recommended):
────────────────────────────────────────────────────────────
• CPU:
  - 2 × Intel Xeon Gold 6542Y
  - Hyper-threading enabled → Total 96 vCPUs

• Memory:
  - 256GB or more

• Disk Configuration:
  - Ubuntu OS + DL/DA VMs: 1.92TB SSD (SATA)
  - Elastic Data Lake: Total 23TB (3.84TB SSD × 6, SATA)

• Network Interfaces:
  - Management/Data: 1Gb or 10Gb
  - Cluster: Intel X710 or E810 Dual-Port 10/25GbE SFP28

BIOS Settings (Required):
────────────────────────────────────────────────────────────
• Intel Virtualization Technology → Enabled
• SR-IOV Global Enable → Enabled


═══════════════════════════════════════════════════════════════
⚠️  **Important Notes and Troubleshooting**
═══════════════════════════════════════════════════════════════

Reboot Requirements:
────────────────────────────────────────────────────────────
• STEP 03 and STEP 05 require system reboot
• After reboot, script automatically resumes from next step
• Do not skip reboots - kernel and network changes require it

DRY_RUN Mode:
────────────────────────────────────────────────────────────
• Default: DRY_RUN=1 (simulation mode)
• Commands are logged but not executed
• Set DRY_RUN=0 in menu 3 for actual installation
• Always test with DRY_RUN=1 first

Disk Space Management:
────────────────────────────────────────────────────────────
• STEP 09: Old version files are automatically deleted
• STEP 10/11: Existing VM directories are cleaned up
• Monitor disk space: df -h /stellar
• If space issues occur, manually clean /stellar/dl/images/

Network Configuration Changes:
────────────────────────────────────────────────────────────
• Changing cluster NIC requires: STEP 01 → STEP 03 → STEP 12
• Network changes take effect after STEP 03 reboot
• Verify with: ip addr show, virsh net-list

Log Files:
────────────────────────────────────────────────────────────
• Main log: /var/log/xdr-installer.log
• Step logs: Displayed during each step execution
• Validation logs: Available in menu 4 detailed view


═══════════════════════════════════════════════════════════════
💡 **Tips for Success**
═══════════════════════════════════════════════════════════════

• Always start with DRY_RUN=1 to preview changes
• Review validation results (menu 4) before final deployment
• Keep installation guide document handy for reference
• Check hardware compatibility before starting
• Ensure BIOS settings are correct (virtualization, SR-IOV)
• Monitor disk space throughout installation
• Save configuration after menu 3 changes

═══════════════════════════════════════════════════════════════'

  # Save content to temporary file and display with show_textbox
  local tmp_help_file="/tmp/xdr_dp_usage_help_$(date '+%Y%m%d-%H%M%S').txt"
  echo "${msg}" > "${tmp_help_file}"
  show_textbox "XDR Platform Installer Usage Guide" "${tmp_help_file}"
  rm -f "${tmp_help_file}"
}


menu_select_step_and_run() {
  while true; do
    load_state
    load_config

    local menu_items=()
    local i
    for ((i=0; i<NUM_STEPS; i++)); do
      local step_id="${STEP_IDS[$i]}"
      local step_name="${STEP_NAMES[$i]}"
      local status="[wait]"
      local step_num=$(printf "%02d" $((i+1)))

      # STEP 06 always includes SR-IOV driver installation + NTPsec
      if [[ "${step_id}" == "06_ntpsec" ]]; then
        step_name="Configure SR-IOV drivers (iavf/i40evf) + NTPsec"
      fi

      if [[ "${LAST_COMPLETED_STEP}" == "${step_id}" ]]; then
        status="[✓]"
      elif [[ -n "${LAST_COMPLETED_STEP}" ]]; then
        local last_idx
        last_idx=$(get_step_index_by_id "${LAST_COMPLETED_STEP}") || last_idx=-1
        if [[ ${last_idx} -ge 0 && ${i} -le ${last_idx} ]]; then
          status="[✓]"
        fi
      fi

      # Use step number as tag (instead of step_id) for cleaner display
      menu_items+=("${step_num}" "${step_name} ${status}")
    done

    # Calculate menu size dynamically
    local menu_item_count=${NUM_STEPS}
    local menu_dims
    menu_dims=$(calc_menu_size "${menu_item_count}" 100 10)
    local menu_height menu_width menu_list_height
    read -r menu_height menu_width menu_list_height <<< "${menu_dims}"

    # Center-align the menu message
    local centered_msg
    centered_msg=$(center_menu_message "Select step to execute:" "${menu_height}")

    local choice
    choice=$(whiptail --title "XDR Installer - Step Selection" \
                      --menu "${centered_msg}" \
                      "${menu_height}" "${menu_width}" "${menu_list_height}" \
                      "${menu_items[@]}" \
                      3>&1 1>&2 2>&3) || {
      # ESC or Cancel pressed - return to main menu
      break
    }

    # Convert step number (e.g., "01") to step index (0-based)
    local step_index=$((10#${choice} - 1))
    if [[ ${step_index} -ge 0 && ${step_index} -lt ${NUM_STEPS} ]]; then
      run_step "${step_index}"
    else
      log "ERROR: Invalid step number '${choice}'"
      continue
    fi
  done
}

menu_auto_continue_from_state() {
  load_config
  local next_idx
  next_idx=$(get_next_step_index)

  if (( next_idx >= NUM_STEPS )); then
    # Calculate dialog size dynamically
    local dialog_dims
    dialog_dims=$(calc_dialog_size 10 70)
    local dialog_height dialog_width
    read -r dialog_height dialog_width <<< "${dialog_dims}"
    
    whiptail --title "XDR Installer" \
             --msgbox "All steps are already completed.\n\nSTATE_FILE: ${STATE_FILE}" \
             "${dialog_height}" "${dialog_width}"
    return 0
  fi

  local next_step_name="${STEP_NAMES[$next_idx]}"
  # STEP 06 always includes SR-IOV driver installation + NTPsec
  local next_step_id="${STEP_IDS[$next_idx]}"
  if [[ "${next_step_id}" == "06_ntpsec" ]]; then
    next_step_name="Configure SR-IOV drivers (iavf/i40evf) + NTPsec"
  fi

  # Calculate dialog size dynamically for yesno
  local dialog_dims
  dialog_dims=$(calc_dialog_size 15 70)
  local dialog_height dialog_width
  read -r dialog_height dialog_width <<< "${dialog_dims}"

  if ! whiptail --title "XDR Installer - Auto Continue" \
                --yesno "From current state, the next step is:\n\n${next_step_name}\n\nExecute from this step sequentially?" \
                "${dialog_height}" "${dialog_width}"
  then
    # No / Cancel → cancel auto continue, return to main menu (not an error)
    log "User canceled auto continue."
    return 0
  fi

  local i
  for ((i=next_idx; i<NUM_STEPS; i++)); do
    run_step "$i"
    if [[ "${RUN_STEP_STATUS}" == "CANCELED" ]]; then
      return 0
    elif [[ "${RUN_STEP_STATUS}" == "FAILED" ]]; then
      # Calculate dialog size dynamically
      local dialog_dims
      dialog_dims=$(calc_dialog_size 10 70)
      local dialog_height dialog_width
      read -r dialog_height dialog_width <<< "${dialog_dims}"
      
      whiptail --title "XDR Installer" \
               --msgbox "STEP execution stopped.\n\nPlease check the log (${LOG_FILE}) for details." \
               "${dialog_height}" "${dialog_width}"
      return 0
    fi
  done
}


# Rename only the configured DL/DA domain. No disk moves or guest role changes.
dp_rename_existing_vm() {
  local role="$1" old="$2" new="$3" mode="$4"
  python3 - "$role" "$old" "$new" "$mode" "$CONFIG_FILE" "$STATE_DIR" <<'RENAME_PY'
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET

role, old, new, mode, config_path, state_path = sys.argv[1:]
config, state = Path(config_path), Path(state_path)
hook = Path("/etc/libvirt/hooks/qemu")
pending = state / "rename-vm.pending"
key = role.upper() + "_HOSTNAME"
uri = "qemu:///system"

def require(ok, msg):
    if not ok:
        raise RuntimeError(msg)

def run(*args, timeout=30):
    p = subprocess.run(args, text=True, capture_output=True, timeout=timeout,
                       env={**os.environ, "LC_ALL": "C"})
    if p.returncode:
        raise RuntimeError("Command failed: " + " ".join(args[:4]) + ": " + p.stderr.strip()[:500])
    return p.stdout.strip()

def vir(*args, timeout=30):
    return run("virsh", "-c", uri, *args, timeout=timeout)

def regular(path):
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_uid == 0 and st.st_nlink == 1,
            "Expected a root-owned regular file: " + str(path))
    return st

def atomic(path, data, metadata):
    fd, name = tempfile.mkstemp(prefix="." + path.name + ".", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            os.fchmod(f.fileno(), stat.S_IMODE(metadata.st_mode))
            os.fchown(f.fileno(), metadata.st_uid, metadata.st_gid)
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(name, path)
        sync_dir(path.parent)
    finally:
        if os.path.exists(name):
            os.unlink(name)

def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)

def hook_text(data, before, after):
    text = data.decode("utf-8")
    # Exact condition only, supporting current and legacy managed hooks.
    pattern = re.compile(r'(?m)^([ \t]*if \[ "\$\{1\}" = ")' +
                         re.escape(before) + r'(" \]; then[ \t]*)$')
    require(len(pattern.findall(text)) == 1,
            "Expected exactly one managed QEMU hook condition for " + before)
    require(not re.search(r'(?m)^[ \t]*if \[ "\$\{1\}" = "' +
                          re.escape(after) + r'" \]; then[ \t]*$', text),
            "Target hook condition already exists")
    text = pattern.sub(lambda m: m[1] + after + m[2], text)
    # R6 managed hooks also gate entry through an exact-name case allowlist.
    gate = re.compile(r'(?m)^(case "\$\{1:-\}" in )([^\n]+?)(\) ;; \*\) exit 0 ;; esac)$')
    matches = list(gate.finditer(text))
    require(len(matches) <= 1, "Ambiguous QEMU hook allowlist")
    if matches:
        g = matches[0]
        names = g[2].split("|")
        require(names.count(before) == 1 and after not in names,
                "Hook allowlist identity mismatch")
        require(all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]*", n) for n in names),
                "Unsupported hook allowlist")
        names = [after if n == before else n for n in names]
        text = text[:g.start()] + g[1] + "|".join(names) + g[3] + text[g.end():]
    text = re.sub(r'(?m)^(# (?:>>> |<<< )?)' + re.escape(before) +
                  r'(?= (?:BEGIN\b|END\b|NAT / forwarding\b))',
                  lambda m: m[1] + after, text)
    result = text.encode("utf-8")
    require(subprocess.run(["bash", "-n"], input=result, capture_output=True).returncode == 0,
            "Updated hook would have invalid shell syntax")
    return result

def config_text(data):
    text = data.decode("utf-8")
    # Old deployments may omit the default hostname entirely. Never guess a
    # non-default identity; preflight also verifies the sole role VM and hook.
    assignments = re.findall(r'(?m)^[ \t]*(?:export[ \t]+)?' + key + r'[ \t]*=', text)
    pattern = re.compile(r'(?m)^' + key + r'=(?:"' + re.escape(old) +
                         r'"|' + re.escape(old) + r')[ \t]*$')
    if not assignments:
        require(old == role + "-master",
                "Missing explicit configured identity for non-default VM")
        return (text + ("" if not text or text.endswith("\n") else "\n") +
                key + '="' + new + '"\n').encode("utf-8")
    require(len(pattern.findall(text)) == 1 and len(assignments) == 1,
            "Configured domain identity does not match the selected VM")
    return pattern.sub(lambda _: key + '="' + new + '"', text).encode("utf-8")

def current_names():
    return set(vir("list", "--all", "--name").splitlines())

def dom_state(uuid):
    return vir("domstate", uuid)

def wait_state(uuid, wanted, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if dom_state(uuid) == wanted:
            return
        time.sleep(2)
    require(dom_state(uuid) == wanted, "Timed out waiting for " + wanted)

def stop(uuid):
    # A just-booted guest may not yet handle its first ACPI power-button event.
    # Retry only while running, never destroy or reset a domain.
    deadline = time.monotonic() + 300
    next_request = 0
    while True:
        status = dom_state(uuid)
        if status == "shut off":
            return
        require(status in ("running", "in shutdown"),
                "Unsupported domain power state: " + status)
        now = time.monotonic()
        require(now < deadline, "Timed out waiting for graceful shutdown")
        if status == "running" and now >= next_request:
            try:
                vir("shutdown", uuid)
            except RuntimeError:
                # The domain may have stopped between query and request.
                if dom_state(uuid) == "shut off":
                    return
                raise
            next_request = time.monotonic() + 45
        time.sleep(min(2, max(0, deadline - time.monotonic())))

def start(uuid):
    status = dom_state(uuid)
    if status == "shut off":
        # Large-memory SR-IOV domains can take over 30 seconds to start.
        # A client timeout is not proof that libvirt canceled the start.
        try:
            vir("start", uuid, timeout=300)
        except subprocess.TimeoutExpired:
            if dom_state(uuid) not in ("running", "paused"):
                raise
    elif status not in ("running", "paused"):
        raise RuntimeError("Unexpected start state: " + status)
    wait_state(uuid, "running", 180)

def auto(uuid):
    info = vir("dominfo", uuid)
    match = re.search(r"(?m)^Autostart:\s*(enable|disable)\s*$", info)
    require(match is not None, "Unable to determine autostart policy")
    return match[1] == "enable"

def set_auto(uuid, enabled):
    if auto(uuid) != enabled:
        vir("autostart", uuid, *([] if enabled else ["--disable"]))

def xml(uuid):
    return ET.fromstring(vir("dumpxml", uuid, "--inactive"))

def signature(root):
    # Preserve identity, resource allocation, storage and device definitions.
    # Libvirt may change a generated NVRAM pathname when renaming.
    fields = ("uuid", "memory", "currentMemory", "vcpu", "vcpus", "cputune",
              "numatune", "cpu", "os/type", "os/loader")
    def fragment(node):
        return ET.tostring(node, encoding="unicode") if node is not None else None
    devices = root.find("devices")
    require(devices is not None, "No domain devices")
    return ([fragment(root.find(f)) for f in fields],
            [fragment(x) for x in devices if x.tag in
             {"disk", "interface", "hostdev", "controller", "video", "emulator"}])

def nvram(root):
    node = root.find("os/nvram")
    if node is None:
        return None
    require(node.text and Path(node.text).is_file(), "NVRAM file not found")
    return hashlib.sha256(Path(node.text).read_bytes()).hexdigest()

def preflight():
    require(os.geteuid() == 0, "Root privileges required")
    require(role in ("dl", "da") and
            all(re.fullmatch(role + r"-(master|worker[1-9][0-9]{0,5})", n)
                for n in (old, new)) and old != new, "Invalid same-role domain name")
    require(not pending.exists(), "Unresolved rename transaction: " + str(pending))
    names = current_names()
    require(old in names and new not in names, "Source missing or target already exists")
    require({n for n in names if n.startswith(role + "-")} == {old},
            "Ambiguous role: more than one VM of this role")
    uuid = vir("domuuid", old)
    require(dom_state(uuid) in ("running", "shut off"), "Unsupported power state")
    info = vir("dominfo", uuid)
    require(re.search(r"(?m)^Persistent:\s*yes\s*$", info), "Domain must be persistent")
    require(not vir("snapshot-list", uuid, "--name"), "Snapshots require manual migration")
    require(not vir("checkpoint-list", uuid, "--name"), "Checkpoints require manual migration")
    require(not re.search(r"(?m)^Managed save:\s*yes\s*$", info), "Managed save is present")
    lkg = Path("/run/libvirt/qemu") / (old + ".lkg")
    if lkg.is_file():
        pid = lkg.read_text().strip()
        require(re.fullmatch(r"[1-9][0-9]*", pid), "Invalid OOM recovery PID record")
        require(not re.search(r"(?:Out of memory: (?:Kill|Killed) process )" + re.escape(pid) + r"(?![0-9])", run("dmesg")),
                "Historic OOM recovery PID matches; resolve before rename")
    cs, hs = regular(config), regular(hook)
    cb, hb = config.read_bytes(), hook.read_bytes()
    return uuid, cs, hs, cb, hb, config_text(cb), hook_text(hb, old, new)


def lkg_archive_absent(name, backup, runtime=Path("/run/libvirt/qemu")):
    require(re.fullmatch(r"(dl|da)-(master|worker[1-9][0-9]{0,5})", name),
            "Unsafe recovery-record name")
    require(name not in current_names(), "Recovery-record owner still defined")
    require(not any((runtime / (name + ext)).exists() or
                    (runtime / (name + ext)).is_symlink() for ext in (".pid", ".xml")),
            "Runtime domain files still present")
    path = runtime / (name + ".lkg")
    if not path.exists() and not path.is_symlink():
        return
    meta = regular(path)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as f:
        opened = os.fstat(f.fileno())
        require((opened.st_dev, opened.st_ino) == (meta.st_dev, meta.st_ino),
                "Recovery record changed during open")
        data = f.read(128)
        require(re.fullmatch(rb"[1-9][0-9]*\s*", data), "Invalid legacy recovery record")
        require(not f.read(1), "Oversized recovery record")
    target = backup / ("obsolete-" + name + ".lkg")
    if target.exists():
        target = backup / ("obsolete-" + name + "-rollback.lkg")
    with target.open("xb") as f:
        os.fchmod(f.fileno(), 0o600)
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    sync_dir(backup)
    current = path.lstat()
    require((current.st_dev, current.st_ino, current.st_mtime_ns, current.st_size) ==
            (meta.st_dev, meta.st_ino, meta.st_mtime_ns, meta.st_size) and
            name not in current_names() and
            not any((runtime / (name + ext)).exists() or
                    (runtime / (name + ext)).is_symlink() for ext in (".pid", ".xml")),
            "Recovery record or domain changed concurrently")
    path.unlink()
    sync_dir(runtime)

def reconcile_lkg(active, obsolete, uuid, backup, runtime=Path("/run/libvirt/qemu")):
    # Maintenance warnings must not undo a verified rename.
    try:
        lkg_archive_absent(obsolete, backup, runtime)
    except Exception as exc:
        print("WARNING: Obsolete recovery record retained: " + str(exc), file=sys.stderr)
    if dom_state(uuid) != "running":
        return
    try:
        pidfile = runtime / (active + ".pid")
        pid = pidfile.read_text().strip()
        require(re.fullmatch(r"[1-9][0-9]*", pid), "Invalid active QEMU PID")
        cmd = (Path("/proc") / pid / "cmdline").read_bytes().split(b"\0")
        require(b"-uuid" in cmd and cmd[cmd.index(b"-uuid")+1] == uuid.encode() and
                vir("domname", uuid) == active and dom_state(uuid) == "running" and
                pidfile.read_text().strip() == pid, "QEMU identity changed")
        target = runtime / (active + ".lkg")
        # Retain numeric format for the installed legacy watchdog; do not
        # copy the old PID or broaden its existing recovery policy.
        if target.exists() or target.is_symlink():
            meta = regular(target)
        else:
            meta = (backup / "config.before").stat()
        atomic(target, (pid + "\n").encode(), meta)
        print("Current recovery PID recorded for " + active)
    except Exception as exc:
        print("WARNING: Could not refresh recovery PID: " + str(exc), file=sys.stderr)


def interrupted(signum, frame):
    raise RuntimeError("Interrupted by signal " + str(signum))

def main():
    # Preview performs only read-only libvirt/file operations.
    if mode == "preview":
        uuid, *_ = preflight()
        print("Rename plan: " + old + " -> " + new + " (UUID " + uuid + ")")
        print("No disk, guest hostname, IP, or application-role change.")
        return
    require(mode == "apply", "Unknown execution mode")
    # This serializes rename transactions. Other installer versions must be closed.
    lockpath = state / "rename-vm.lock"
    fd = os.open(lockpath, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        uuid, cs, hs, cb, hb, cn, hn = preflight()
        was_running = dom_state(uuid) == "running"
        was_auto = auto(uuid)
        backup = Path(tempfile.mkdtemp(prefix="rename-vm-", dir=state))
        original = xml(uuid)
        for name, data in (("config.before", cb), ("hook.before", hb),
                           ("domain.before.xml", ET.tostring(original))):
            p = backup / name
            with p.open("xb") as f:
                os.fchmod(f.fileno(), 0o600)
                f.write(data)
                f.flush()
                os.fsync(f.fileno())
        record = {"uuid": uuid, "old": old, "new": new,
                  "running": was_running, "autostart": was_auto,
                  "backup": str(backup), "phase": "prepared"}
        def journal(phase):
            record["phase"] = phase
            atomic(pending, (json.dumps(record, indent=2) + "\n").encode(),
                   (backup / "config.before").stat())
        def finish(phase):
            journal(phase)
            shutil.copyfile(pending, backup / "transaction.json")
            pending.unlink()
            sync_dir(state)
        # Persist recovery details before any VM or live configuration mutation.
        sync_dir(backup)
        journal("prepared")
        signal.signal(signal.SIGINT, interrupted)
        signal.signal(signal.SIGTERM, interrupted)
        try:
            set_auto(uuid, False)
            stop(uuid)
            journal("stopped")
            require(vir("domname", uuid) == old and new not in current_names(),
                    "Domain identity changed during shutdown")
            require(config.read_bytes() == cb and hook.read_bytes() == hb,
                    "Configuration changed concurrently")
            before = xml(uuid)
            sig, nv = signature(before), nvram(before)
            node = before.find("os/nvram")
            if node is not None:
                with (backup / "nvram.before").open("xb") as f:
                    os.fchmod(f.fileno(), 0o600)
                    f.write(Path(node.text).read_bytes())
                    f.flush()
                    os.fsync(f.fileno())
                sync_dir(backup)
            lkg_archive_absent(new, backup)
            vir("domrename", uuid, new)
            journal("domain-renamed")
            require(vir("domname", uuid) == new and vir("domuuid", new) == uuid,
                    "Renamed domain identity mismatch")
            require(signature(xml(uuid)) == sig and nvram(xml(uuid)) == nv,
                    "Rename changed a protected VM definition or NVRAM")
            require(config.read_bytes() == cb and hook.read_bytes() == hb,
                    "Configuration changed concurrently")
            atomic(hook, hn, hs)
            atomic(config, cn, cs)
            journal("configuration-updated")
            require(config.read_bytes() == cn and hook.read_bytes() == hn,
                    "Configuration read-back mismatch")
            set_auto(uuid, was_auto)
            if was_running:
                start(uuid)
            require(dom_state(uuid) == ("running" if was_running else "shut off")
                    and auto(uuid) == was_auto, "Final VM state mismatch")
            require(vir("domname", uuid) == new and old not in current_names(),
                    "Final domain name mismatch")
            require(signature(xml(uuid)) == sig, "Final protected XML mismatch")
            finish("complete")
            try:
                reconcile_lkg(new, old, uuid, backup)
            except Exception as exc:
                print("WARNING: Recovery-record reconciliation incomplete: " + str(exc), file=sys.stderr)
            print("Renamed " + old + " to " + new + "; backup: " + str(backup))
        except BaseException as exc:
            print("Rename failed: " + str(exc), file=sys.stderr)
            # Recover by UUID rather than guessing whether domrename succeeded.
            # Never force power-off or overwrite concurrently changed files.
            try:
                name = vir("domname", uuid)
                require(name in (old, new), "Unexpected domain name; manual recovery required")
                require(config.read_bytes() in (cb, cn) and hook.read_bytes() in (hb, hn),
                        "Concurrent configuration change; manual recovery required")
                if name == new:
                    set_auto(uuid, False)
                    stop(uuid)
                    require(old not in current_names(), "Original domain name is occupied")
                    vir("domrename", uuid, old)
                require(vir("domname", uuid) == old, "Rollback name mismatch")
                if hook.read_bytes() != hb:
                    atomic(hook, hb, hs)
                if config.read_bytes() != cb:
                    atomic(config, cb, cs)
                set_auto(uuid, was_auto)
                if was_running:
                    start(uuid)
                require(auto(uuid) == was_auto and
                        dom_state(uuid) == ("running" if was_running else "shut off"),
                        "Rollback state mismatch")
                finish("rolled-back")
                try:
                    reconcile_lkg(old, new, uuid, backup)
                except Exception as exc:
                    print("WARNING: Recovery-record reconciliation incomplete: " + str(exc), file=sys.stderr)
                print("Original name, files and power policy restored.", file=sys.stderr)
            except BaseException as rollback:
                print("Rollback incomplete: " + str(rollback) +
                      ". Recovery record: " + str(pending), file=sys.stderr)
            raise

try:
    main()
except BaseException as exc:
    print("Rename not completed: " + str(exc), file=sys.stderr)
    sys.exit(1)
RENAME_PY
}

menu_rename_existing_vm() {
  local role old new selected confirm output rc
  # Read only current configured identities; do not save installer STEP state.
  load_config || return 1
  selected=$(whiptail --title "Rename Existing VM" --menu \
    "Select a configured VM. This changes the KVM domain name only." 16 80 2 \
    DL "${DL_HOSTNAME:-dl-master}" DA "${DA_HOSTNAME:-da-master}" 3>&1 1>&2 2>&3) || return 0
  case "$selected" in
    DL) role=dl; old="${DL_HOSTNAME:-dl-master}" ;;
    DA) role=da; old="${DA_HOSTNAME:-da-master}" ;;
    *) return 0 ;;
  esac
  new=$(whiptail_inputbox "Rename Existing VM - New name" \
    "Current: $old. Enter $role-master or $role-workerN (e.g. $role-worker10)." "$old" 12 80) || return 0
  [[ "$new" != "$old" ]] || return 0
  if ! output=$(dp_rename_existing_vm "$role" "$old" "$new" preview 2>&1); then
    whiptail_msgbox "Rename Existing VM - Preflight failed" "$output" 16 85
    return 0
  fi
  if [[ "${DRY_RUN:-1}" == 1 ]]; then
    whiptail_msgbox "Rename Existing VM - DRY RUN" "$output\n\nNo changes made." 16 85
    return 0
  fi
  whiptail_yesno "Rename Existing VM - Downtime warning" \
    "$output\n\nA running VM will be gracefully shut down and restarted. Existing disks, UUID, CPU/RAM and PCI configuration are preserved. Do not run another installer or modify the VM during the rename.\n\nProceed?" 18 85 || return 0
  confirm=$(whiptail_inputbox "Rename Existing VM - Confirm" \
    "Type the exact new name ($new) to confirm the operation." "" 12 80) || return 0
  [[ "$confirm" == "$new" ]] || return 0
  if output=$(dp_rename_existing_vm "$role" "$old" "$new" apply 2>&1); then
    load_config
    whiptail_msgbox "Rename Existing VM - Complete" "$output" 16 85
  else
    whiptail_msgbox "Rename Existing VM - Failed" "$output" 20 90
  fi
  return 0
}


main_menu() {
  while true; do
    load_config
    load_state

    local status_msg
    if [[ -z "${LAST_COMPLETED_STEP}" ]]; then
      status_msg="No steps completed yet."
    else
      status_msg="Last completed step: ${LAST_COMPLETED_STEP}\nLast execution time: ${LAST_RUN_TIME}"
    fi

    local choice

    # Calculate menu size dynamically (7 menu items)
    local menu_dims
    menu_dims=$(calc_menu_size 7 90 8)
    local menu_height menu_width menu_list_height
    read -r menu_height menu_width menu_list_height <<< "${menu_dims}"

    # Create message content
    local msg_content="${status_msg}\n\nDRY_RUN=${DRY_RUN}, DP_VERSION=${DP_VERSION}, ACPS_BASE_URL=${ACPS_BASE_URL}\nSTATE_FILE=${STATE_FILE}\n"
    
    # Center-align the menu message based on terminal height
    local centered_msg
    centered_msg=$(center_menu_message "${msg_content}" "${menu_height}")

        # Run whiptail and capture both output and exit code
        # Important: Don't use command substitution in a way that loses exit code
        # Temporarily disable set -e to handle cancel gracefully
        set +e
        choice=$(whiptail --title "XDR Installer Main Menu" \
          --menu "${centered_msg}" \
          "${menu_height}" "${menu_width}" "${menu_list_height}" \
          "1" "Auto execute all steps (continue from next step based on current state)" \
          "2" "Select and run specific step only" \
          "3" "Configuration (DRY_RUN, DP_VERSION, etc.)" \
          "4" "Full configuration validation" \
          "5" "Script usage guide" \
          "7" "Rename Existing VM" \
          "6" "Exit" \
		  3>&1 1>&2 2>&3)
        local menu_rc=$?
        set -e
        
        if [[ ${menu_rc} -ne 0 ]]; then
          # ESC or Cancel pressed - exit code is non-zero
          # Continue loop instead of exiting
          continue
        fi
        
        # Additional check: if choice is empty, also continue
        if [[ -z "${choice}" ]]; then
          continue
        fi
          


        # Block additional configuration changes while a rename needs recovery.
        if [[ -e "${STATE_DIR}/rename-vm.pending" && "${choice}" =~ ^[1237]$ ]]; then
          whiptail_msgbox "Rename recovery required" "An unfinished VM rename exists. Review ${STATE_DIR}/rename-vm.pending and its private backup before making any further configuration changes." 15 85
          continue
        fi
        case "${choice}" in
          "1")
            menu_auto_continue_from_state
            ;;
          "2")
            menu_select_step_and_run
            ;;
          "3")
            menu_config
            ;;
          "4")
            menu_full_validation || true
            continue
            ;;
          "5")
            show_usage_help
            ;;
          "7")
            menu_rename_existing_vm || true
            ;;
          "6")
            exit 0
            ;;
          *)
            # Unknown choice - continue loop
            continue
            ;;
        esac


  done
}


#######################################
# Entry point
#######################################

main_menu