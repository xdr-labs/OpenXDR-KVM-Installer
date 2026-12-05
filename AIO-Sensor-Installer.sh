#!/usr/bin/env bash
#
# XDR AIO & Sensor Installer Framework (SSH + Whiptail based TUI)
# AIO and modular Sensor deployment on a shared KVM host
#

set -euo pipefail

#######################################
# Basic Configuration
#######################################

# Select appropriate directory based on execution environment
if [[ "${EUID}" -eq 0 ]]; then
  BASE_DIR="/root/xdr-installer"  # when running as root /root Use
else
  BASE_DIR="${HOME}/xdr-installer"  # use home directory when running as regular user
fi
STATE_DIR="${BASE_DIR}/state"
STEPS_DIR="${BASE_DIR}/steps"

STATE_FILE="${STATE_DIR}/xdr_install.state"
LOG_FILE="${STATE_DIR}/xdr_install.log"
CONFIG_FILE="${STATE_DIR}/xdr_install.conf" 

# Now, instead of hardcoding values directly in the script, read from CONFIG
DRY_RUN=1   # default value (load_config overridden in)

# Host Auto Reboot Configuration
ENABLE_AUTO_REBOOT=1                 # 1: Auto reboot after STEP completion, 0: Do not auto reboot
AUTO_REBOOT_AFTER_STEP_ID="03_nic_ifupdown 05_kernel_tuning"

# SPAN NIC Attachment Mode Configuration
: "${SPAN_ATTACH_MODE:=pci}"         # pci | bridge

# Check if whiptail is available
if ! command -v whiptail >/dev/null 2>&1; then
  echo "ERROR: whiptail command is required. Please install it first:"
  echo "  sudo apt update && sudo apt install -y whiptail"
  exit 1
fi

# Create directory
mkdir -p "${STATE_DIR}" "${STEPS_DIR}"

#######################################
# STEP Definition
#  - Managed by ID and NAME arrays
#######################################

# STEP ID (for internal use, state storage, etc.)
STEP_IDS=(
  "01_hw_detect"
  "02_hwe_kernel"
  "03_nic_ifupdown"
  "04_kvm_libvirt"
  "05_kernel_tuning"
  "06_libvirt_hooks"
  "07_lvm_storage"
  "08_dp_download"
  "09_aio_deploy"
  "10_sensor_lv_download"
  "11_sensor_deploy"
  "12_sensor_passthrough"
  "13_install_dp_cli"
)

# STEP Name (description displayed in UI)
STEP_NAMES=(
  "Select hardware and network interfaces"
  "Install the host kernel"
  "Configure host networking"
  "Install KVM and libvirt"
  "Configure kernel tuning"
  "Install libvirt hooks and configure time synchronization"
  "Configure AIO storage"
  "Prepare AIO deployment images"
  "Deploy the AIO VM"
  "Prepare Sensor storage and deployment images"
  "Deploy the Sensor VM"
  "Configure SPAN interfaces and CPU affinity"
  "Install the Appliance CLI"
)

NUM_STEPS=${#STEP_IDS[@]}

INSTALLER_PROFILE="aio-sensor"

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
  # A stored STEP01_LINK_SCAN_REAL=1 never overrides simulation mode.
  run_cmd "$@"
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
  keep_cpus=4
  (( cpus < 8 )) && keep_cpus=2
  (( cpus < 4 )) && keep_cpus=1
  keep_mem_gib=$(((mem_gib * 12 + 99) / 100))
  (( keep_mem_gib < 4 )) && keep_mem_gib=4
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
      if installer_validation_installed nfs-kernel-server; then
        installer_validation_service nfs-server NFS no
        local export_dir="${NFS_BACKUP_EXPORT_DIR:-/stellarcyber}" export_line=''
        if [[ ! -d "${export_dir}" || ! -r /etc/exports ]]; then
          installer_validation_item FAIL NFS-EXPORT 'NFS backup export path or exports file is missing.'
        else
          export_line=$(awk -v dir="${export_dir}" '$1==dir && $1 !~ /^#/ {print; exit}' /etc/exports)
          if [[ -z "${export_line}" ]]; then
            installer_validation_item FAIL NFS-EXPORT 'NFS export directory is not configured in /etc/exports.'
          else
            if command -v xdr_nfs_verify_managed_block >/dev/null; then
              local clients mode="${NFS_BACKUP_CLIENT_MODE:-single}"
              if [[ "$mode" == cidr ]]; then clients="${NFS_BACKUP_ALLOWED_CLIENT_CIDR:-}"; else clients="${NFS_BACKUP_ALLOWED_CLIENT:-}"; fi
              if clients=$(xdr_nfs_normalize_clients "$mode" "$clients") &&
                 xdr_nfs_verify_managed_block "$export_dir" "$clients" &&
                 xdr_nfs_post_apply_verify_ok "$export_dir" "$clients"; then
                installer_validation_item OK NFS-EXPORT 'Managed and effective NFS client allowlists match saved configuration.'
              else
                installer_validation_item WARN NFS-EXPORT 'NFS effective or managed client list differs from saved configuration.' 'Review access scope before re-running STEP 14.'
              fi
            else
              installer_validation_item OK NFS-EXPORT 'NFS export directory has an active /etc/exports declaration.'
            fi
          fi
          local permissions=''
          permissions=$(stat -c '%U:%G %a' "${export_dir}" 2>/dev/null) || permissions=''
          if [[ "${permissions}" == 'stellar:stellar 755' ]]; then
            installer_validation_item OK NFS-PERMISSIONS 'Backup export ownership and permissions match installation defaults.'
          else
            installer_validation_item WARN NFS-PERMISSIONS "Backup export permissions differ from expected stellar:stellar 755 (actual: ${permissions:-unknown})."
          fi
        fi
      else
        installer_validation_item INFO NFS 'Optional NFS backup service is not installed.'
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
  show_textbox 'Full Configuration Validation' "${summary_file}"
  if whiptail_yesno 'Full Configuration Validation - Details' 'View the full read-only validation report?'; then
    show_textbox 'Full Configuration Validation - Details' "${report_file}"
  fi
  rm -f -- "${report_file}" "${summary_file}"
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

# Common whiptail textbox helper (scrollable)

#######################################
# Version that displays long output with less (color + set -e / set -u safe)
# Usage:
#   1) When passing content directly   : show_paged "$big_message"
#   2) When passing title + file   : show_paged "Title" "/path/to/file"
#######################################
show_paged() {
  local title file tmpfile no_clear

  # ANSI Color Definition
  local RED="\033[1;31m"
  local GREEN="\033[1;32m"
  local BLUE="\033[1;34m"
  local CYAN="\033[1;36m"
  local YELLOW="\033[1;33m"
  local RESET="\033[0m"

  # --- Argument processing (safe for set -u environment) ---
  no_clear="0"
  if [[ $# -eq 1 ]]; then
    # ① Case when only one argument is provided: content string only
    title="XDR AIO & Sensor Installer Guide"
    tmpfile=$(mktemp)
    printf "%s\n" "$1" > "$tmpfile"
    file="$tmpfile"
  elif [[ $# -ge 2 ]]; then
    # ② Two or more arguments: 1 = title, 2 = file path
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
  echo -e "${GREEN}※ Spacebar/↓: Next page, ↑: Previous, q: Quit${RESET}"
  echo

  # --- From here, protect less: prevent exit from set -e ---
  set +e
  less -R "${file}"
  local rc=$?
  set -e
  # ----------------------------------------------------

  # In single argument mode, we created a tmpfile, so delete it if it exists
  [[ -n "${tmpfile:-}" ]] && rm -f "$tmpfile"

  # Always consider as "success" regardless of less return code
  return 0
}



#######################################
# Common Utility Functions
#######################################


# Execute command in DRY_RUN mode





# Download a file with HTTP error detection and atomic replacement.
# Arguments: URL destination username password label
download_acps_file_atomic() {
  local url="$1"
  local destination="$2"
  local username="$3"
  local password="$4"
  local label="${5:-file}"
  local tmp_file="${destination}.part.$$"

  rm -f "${tmp_file}" 2>/dev/null || true

  if ! curl \
      --fail \
      --show-error \
      --location \
      --retry 3 \
      --retry-delay 2 \
      --connect-timeout 20 \
      --user "${username}:${password}" \
      --output "${tmp_file}" \
      "${url}"; then
    log "[ERROR] Failed to download ${label}: ${url}"
    rm -f "${tmp_file}" 2>/dev/null || true
    return 1
  fi

  if [[ ! -s "${tmp_file}" ]]; then
    log "[ERROR] Downloaded ${label} is empty: ${url}"
    rm -f "${tmp_file}" 2>/dev/null || true
    return 1
  fi

  mv -f "${tmp_file}" "${destination}"
  return 0
}

# Validate that a downloaded deployment script is really a shell script,
# not an HTML error/login page returned with HTTP status 200/404.
validate_downloaded_shell_script() {
  local script_path="$1"

  [[ -s "${script_path}" ]] || return 1

  if head -c 4096 "${script_path}" 2>/dev/null \
      | LC_ALL=C grep -Eiq '<!doctype[[:space:]]+html|<html([[:space:]>])|<head([[:space:]>])|404[[:space:]]+not[[:space:]]+found|access[[:space:]]+denied|unauthorized|authentication[[:space:]]+required'; then
    return 1
  fi

  if ! head -n 1 "${script_path}" 2>/dev/null \
      | grep -Eq '^#![[:space:]]*/.*(bash|sh)([[:space:]]|$)'; then
    return 1
  fi

  bash -n "${script_path}" >/dev/null 2>&1
}

# Validate the downloaded qcow2 image using qemu-img when available.
validate_qcow2_image() {
  local image_path="$1"

  [[ -s "${image_path}" ]] || return 1

  # Reject obviously invalid tiny responses such as HTML/XML error pages.
  local image_size
  image_size=$(stat -c '%s' "${image_path}" 2>/dev/null || echo 0)
  [[ "${image_size}" =~ ^[0-9]+$ ]] || return 1
  (( image_size >= 1048576 )) || return 1

  if command -v qemu-img >/dev/null 2>&1; then
    qemu-img info "${image_path}" >/dev/null 2>&1 || return 1
  fi

  return 0
}

# Strict validation for a Sensor deployment image.
# The filename must exactly match the selected Sensor release so an AIO/DP image
# cannot be silently copied and renamed as a Sensor image.
validate_sensor_qcow2_candidate() {
  local image_path="$1"
  local sensor_version="$2"
  local expected_name="aella-modular-ds-${sensor_version}.qcow2"
  local actual_name
  local image_format

  actual_name="$(basename -- "${image_path}")"
  [[ "${actual_name}" == "${expected_name}" ]] || return 1
  validate_qcow2_image "${image_path}" || return 1

  command -v qemu-img >/dev/null 2>&1 || return 1
  image_format=$(LC_ALL=C qemu-img info "${image_path}" 2>/dev/null     | awk -F': ' '/^file format:/ {print $2; exit}')
  [[ "${image_format}" == "qcow2" ]] || return 1

  return 0
}

# Return the qcow2 virtual size in bytes. This is used before STEP 11 so the
# deployment script is never asked to shrink an image implicitly.
get_qcow2_virtual_size_bytes() {
  local image_path="$1"
  local info_json
  local virtual_bytes

  command -v qemu-img >/dev/null 2>&1 || return 1
  info_json=$(LC_ALL=C qemu-img info --output=json "${image_path}" 2>/dev/null) || return 1
  virtual_bytes=$(printf '%s' "${info_json}"     | tr -d '\n'     | sed -n 's/.*"virtual-size"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p')
  [[ "${virtual_bytes}" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "${virtual_bytes}"
}

# BEGIN NUMA HELPERS
# The installer is a standalone file: keep these helpers inline. Parse the
# machine-readable topology; the human '0-23,48-71' form is not an array.
numa_expand_cpu_list() {
  local spec="${1//[[:space:]]/}"
  [[ -n "${spec}" ]] || return 1
  awk -v spec="${spec}" 'BEGIN {
    n=split(spec, chunks, ",")
    for (i=1; i<=n; i++) {
      if (chunks[i] !~ /^[0-9]+(-[0-9]+)?$/) exit 1
      split(chunks[i], bounds, "-")
      first=bounds[1]+0
      last=(bounds[2]=="" ? first : bounds[2]+0)
      if (first>last || last>65535 || last-first>4096) exit 1
      for (j=first; j<=last; j++) print j
    }
  }' | LC_ALL=C sort -nu | paste -sd ',' -
}

# Return every online physical CPU ID belonging to one NUMA node, as CSV.
numa_node_cpu_list() {
  local node="${1:-}" topology="" csv="" cpu_file=""
  [[ "${node}" =~ ^[0-9]+$ ]] || return 1
  if command -v lscpu >/dev/null 2>&1; then
    if topology=$(LC_ALL=C lscpu -p=CPU,NODE,ONLINE 2>/dev/null); then
      csv=$(printf '%s\n' "${topology}" | awk -F, -v node="${node}" \
        '$1 ~ /^[0-9]+$/ && $2 == node && toupper($3) ~ /^(Y|YES|1)$/ {print $1}' \
        | LC_ALL=C sort -nu | paste -sd ',' -)
      [[ -n "${csv}" ]] || return 1
      printf '%s\n' "${csv}"
      return 0
    fi
  fi
  # Fallback only if lscpu itself is unavailable/failed. A successful empty
  # online-CPU list is not a reason to pin a powered-off CPU from sysfs.
  cpu_file="${NUMA_SYSFS_ROOT:-/sys/devices/system/node}/node${node}/cpulist"
  [[ -r "${cpu_file}" ]] || return 1
  numa_expand_cpu_list "$(cat "${cpu_file}")"
}

numa_node_count() {
  local topology="" count=""
  if command -v lscpu >/dev/null 2>&1; then
    if topology=$(LC_ALL=C lscpu -p=CPU,NODE,ONLINE 2>/dev/null); then
      count=$(printf '%s\n' "${topology}" | awk -F, \
        '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && toupper($3) ~ /^(Y|YES|1)$/ {seen[$2]=1}
         END {for (n in seen) c++; print c+0}')
      if [[ "${count}" =~ ^[0-9]+$ ]] && (( count > 0 )); then
        printf '%s\n' "${count}"
        return 0
      fi
    fi
  fi
  if [[ -d "${NUMA_SYSFS_ROOT:-/sys/devices/system/node}/node1" ]]; then
    printf '2\n'
  else
    printf '1\n'
  fi
}

numa_cpu_count() {
  local csv="${1:-}"
  [[ "${csv}" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 1
  awk -F, '{print NF}' <<< "${csv}"
}

# Calculate the initial interactive VM vCPU default from the current online
# NUMA node CPU list. The reserved CPUs belong to the host, not the guest.
numa_default_vm_vcpus() {
  local cpu_list="${1:-}" host_reserve="${2:-}" online_count=""
  [[ "${host_reserve}" =~ ^[0-9]+$ ]] || return 1
  online_count=$(numa_cpu_count "${cpu_list}") || return 1
  (( online_count > host_reserve )) || return 1
  printf '%s\n' "$((online_count - host_reserve))"
}
numa_take_cpus() {
  local csv="${1:-}" requested="${2:-}" i result=""
  [[ "${csv}" =~ ^[0-9]+(,[0-9]+)*$ && "${requested}" =~ ^[1-9][0-9]*$ ]] || return 1
  local -a cpus=()
  IFS=, read -r -a cpus <<< "${csv}"
  (( requested <= ${#cpus[@]} )) || return 1
  for ((i=0; i<requested; i++)); do
    [[ -z "${result}" ]] && result="${cpus[i]}" || result+=",${cpus[i]}"
  done
  printf '%s\n' "${result}"
}

# Permit up to 85% of a single node's RAM for its guest, reserving at least
# 15% for the host, hypervisor and NUMA-local kernel allocations.
numa_node_memory_limit_gib() {
  local node="${1:-}" total_kib="" limit=""
  [[ "${node}" =~ ^[0-9]+$ ]] || return 1
  local node_meminfo="${NUMA_SYSFS_ROOT:-/sys/devices/system/node}/node${node}/meminfo"
  [[ -r "${node_meminfo}" ]] || return 1
  total_kib=$(awk -v node="${node}" '$1=="Node" && $2==node && $3=="MemTotal:" && $4 ~ /^[0-9]+$/ {print $4; exit}' "${node_meminfo}")
  [[ "${total_kib}" =~ ^[0-9]+$ ]] || return 1
  limit=$(( total_kib * 85 / 100 / 1048576 ))
  (( limit >= 2 )) || return 1
  printf '%s\n' "${limit}"
}

numa_validate_guest_request() {
  local vm="${1:-}" node="${2:-}" vcpus="${3:-}" memory_gib="${4:-}"
  local cpus="" cpu_count="" memory_limit=""
  [[ "${vcpus}" =~ ^[1-9][0-9]*$ && "${memory_gib}" =~ ^[1-9][0-9]*$ ]] || {
    log "[NUMA] Invalid vCPU/memory request for ${vm}: cpu=${vcpus}, memory=${memory_gib}GiB"
    return 1
  }
  cpus=$(numa_node_cpu_list "${node}") || {
    log "[NUMA] Cannot detect online CPUs on node ${node}; ${vm} binding blocked."
    return 1
  }
  cpu_count=$(numa_cpu_count "${cpus}") || return 1
  if (( vcpus > cpu_count )); then
    log "[NUMA] ${vm}: requested ${vcpus} vCPUs exceeds ${cpu_count} online CPUs on node ${node}."
    return 1
  fi
  memory_limit=$(numa_node_memory_limit_gib "${node}") || {
    log "[NUMA] Cannot determine safe memory capacity on node ${node}; ${vm} binding blocked."
    return 1
  }
  if (( memory_gib > memory_limit )); then
    log "[NUMA] ${vm}: requested ${memory_gib}GiB exceeds NUMA${node} safe limit ${memory_limit}GiB (85% of local RAM)."
    return 1
  fi
  return 0
}

# Persistent VM CPU and memory placement; STEP 12 restarts both guests so
# --config applies to the next VM start. Fail rather than silently only pin
# some vCPUs or leave the VM without its requested memory-node policy.
numa_apply_vm_policy() {
  local vm="${1:-}" node="${2:-}" cpus="" max_vcpus="" used_mem_kib="" memory_gib="" i=""
  local -a pcpu=()
  cpus=$(numa_node_cpu_list "${node}") || {
    log "[NUMA] ${vm}: no online CPU list for node ${node}"
    return 1
  }
  max_vcpus=$(virsh vcpucount "${vm}" --maximum --config 2>/dev/null | awk 'NF {print $1; exit}')
  used_mem_kib=$(virsh dominfo "${vm}" 2>/dev/null | awk '$1=="Used" && $2=="memory:" && $3 ~ /^[0-9]+$/ {print $3; exit}')
  if [[ ! "${used_mem_kib}" =~ ^[0-9]+$ || "${used_mem_kib}" -eq 0 ]]; then
    log "[NUMA] ${vm}: cannot read configured guest memory; refusing incomplete binding."
    return 1
  fi
  memory_gib=$(( (used_mem_kib + 1048575) / 1048576 ))
  numa_validate_guest_request "${vm}" "${node}" "${max_vcpus}" "${memory_gib}" || return 1
  IFS=, read -r -a pcpu <<< "${cpus}"
  if [[ "${DRY_RUN:-1}" -eq 1 ]]; then
    log "[DRY-RUN] ${vm}: vcpupin 0..$((max_vcpus-1)) => NUMA${node} cpus ${cpus}; emulatorpin ${cpus}; numatune --mode strict --nodeset ${node} (--config)"
    return 0
  fi
  if ! virsh emulatorpin "${vm}" "${cpus}" --config >/dev/null 2>&1; then
    log "[ERROR] ${vm}: NUMA${node} emulatorpin failed"
    return 1
  fi
  for ((i=0; i<max_vcpus; i++)); do
    if ! virsh vcpupin "${vm}" "${i}" "${pcpu[i]}" --config >/dev/null 2>&1; then
      log "[ERROR] ${vm}: NUMA${node} pinning vCPU ${i} to pCPU ${pcpu[i]} failed"
      return 1
    fi
  done
  if ! virsh numatune "${vm}" --mode strict --nodeset "${node}" --config >/dev/null 2>&1; then
    log "[ERROR] ${vm}: NUMA${node} strict memory policy failed"
    return 1
  fi
  log "[NUMA] ${vm}: ${max_vcpus} vCPUs pinned to NUMA${node}, emulatorpin=${cpus}, memory mode=strict nodeset=${node} (--config)"
  return 0
}
# Confirm the persistent libvirt policy, rather than considering cputune alone a
# complete NUMA configuration. virsh reports 'numa_mode' and 'numa_nodeset'.
numa_check_vm_memory_policy() {
  local vm="${1:-}" node="${2:-}" status=""
  status=$(virsh numatune "${vm}" --config 2>/dev/null) || return 1
  printf '%s\n' "${status}" | awk -F: -v node="${node}" '
    /numa_mode/ {gsub(/[[:space:]]/, "", $2); mode=$2}
    /numa_nodeset/ {gsub(/[[:space:]]/, "", $2); nodes=$2}
    END {exit !(mode=="strict" && nodes==node)}
  '
}
# END NUMA HELPERS

# Keep the original 545GiB AIO root LV unchanged. When the existing Ubuntu VG
# cannot also fit the legacy 400GiB Sensor LV, use its real free capacity with
# 5GiB left unallocated. Never grow the Ubuntu root filesystem to make space.
sensor_recommended_lv_gb() {
  local vg_available_gb="${1:-}"
  [[ "${vg_available_gb}" =~ ^[0-9]+$ ]] || return 1
  local sensor_gb=$((vg_available_gb - 5))
  (( sensor_gb > 400 )) && sensor_gb=400
  # 80GiB minimum guest disk plus 30GiB host-filesystem headroom.
  (( sensor_gb >= 110 )) || return 1
  printf '%s\n' "${sensor_gb}"
}

sensor_recommended_disk_gb() {
  local sensor_lv_gb="${1:-}"
  [[ "${sensor_lv_gb}" =~ ^[0-9]+$ ]] || return 1
  local disk_gb=$((sensor_lv_gb - 30))
  (( disk_gb > 350 )) && disk_gb=350
  (( disk_gb >= 80 )) || return 1
  printf '%s\n' "${disk_gb}"
}

# LVM --nosuffix can still prefix rounded numbers with '<'. Parse these as
# numbers instead of interpreting valid VG free space as zero.
lvm_floor_units() {
  awk 'NF {gsub(/[^0-9.]/, "", $1); if ($1 != "") {printf "%d\n", $1; exit}}'
}

# Debian-style disks use sda1; Linux NVMe/MMC disks use nvme0n1p1.
disk_first_partition_path() {
  local disk="${1#/dev/}"
  [[ "${disk}" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  case "${disk}" in
    *[0-9]) printf '/dev/%sp1\n' "${disk}" ;;
    *)      printf '/dev/%s1\n' "${disk}" ;;
  esac
}

# Expand ubuntu-vg from unallocated OS disk space when free extents are insufficient.
# Args: step_label ubuntu_vg root_dev required_lv_mib [safety_buffer_mib]
ensure_ubuntu_vg_free_space() {
  local step_label="$1"
  local ubuntu_vg="$2"
  local root_dev="$3"
  local required_lv_mib="$4"
  local safety_buffer_mib="${5:-1024}"

  local vg_free_mib
  vg_free_mib=$(sudo vgs --noheadings --units m --nosuffix -o vg_free "${ubuntu_vg}" 2>/dev/null \
    | lvm_floor_units)
  [[ -z "${vg_free_mib}" ]] && vg_free_mib=0

  if [[ "${vg_free_mib}" -ge "${required_lv_mib}" ]]; then
    return 0
  fi

  log "[${step_label}] ${ubuntu_vg} free space is insufficient (${vg_free_mib}MiB < ${required_lv_mib}MiB). Expanding VG from OS disk free area."

  local root_pv os_disk_base os_disk
  root_pv=$(sudo lvs --noheadings -o devices "${root_dev}" 2>/dev/null \
    | awk -F'[(), ]+' 'NF {print $1; exit}')
  if [[ -z "${root_pv}" ]]; then
    root_pv=$(sudo pvs --noheadings -o pv_name --select "vg_name=${ubuntu_vg}" 2>/dev/null \
      | awk 'NF {print $1; exit}')
  fi
  if [[ -z "${root_pv}" ]]; then
    log "[ERROR] Failed to detect root PV for ${ubuntu_vg}. Cannot continue safely."
    return 1
  fi

  os_disk_base=$(lsblk -no PKNAME "${root_pv}" 2>/dev/null | awk 'NF {print $1; exit}')
  if [[ -z "${os_disk_base}" ]]; then
    os_disk_base=$(basename "${root_pv}")
  fi
  os_disk="/dev/${os_disk_base}"

  if [[ ! -b "${os_disk}" ]]; then
    log "[ERROR] Detected OS disk is invalid: ${os_disk}. Aborting."
    return 1
  fi

  local required_partition_mib free_segment_info free_mib free_start_mib free_end_mib
  required_partition_mib=$((required_lv_mib + safety_buffer_mib))

  free_segment_info=$(sudo parted -m "${os_disk}" unit MiB print free 2>/dev/null \
    | awk -F: '$1 ~ /^[0-9]+$/ && $NF ~ /free;$/ {
                 gsub("MiB","",$2); gsub("MiB","",$3); gsub("MiB","",$4);
                 size=int($4); start=int($2); end=int($3);
                 if (size > max) {max=size; max_start=start; max_end=end}
               }
               END {
                 if (max > 0) printf "%d %d %d\n", max, max_start, max_end;
               }')
  free_mib=$(awk '{print $1}' <<< "${free_segment_info}")
  free_start_mib=$(awk '{print $2}' <<< "${free_segment_info}")
  free_end_mib=$(awk '{print $3}' <<< "${free_segment_info}")

  if [[ -z "${free_mib}" || -z "${free_start_mib}" || -z "${free_end_mib}" ]]; then
    log "[ERROR] Could not determine free segment on ${os_disk}. Aborting."
    return 1
  fi
  if [[ "${free_mib}" -lt "${required_partition_mib}" ]]; then
    log "[ERROR] Insufficient unallocated space on ${os_disk}: required=${required_partition_mib}MiB, available=${free_mib}MiB."
    return 1
  fi

  local new_part_end_mib
  new_part_end_mib=$((free_start_mib + required_partition_mib - 1))
  if [[ "${new_part_end_mib}" -gt "${free_end_mib}" ]]; then
    log "[ERROR] Computed partition end exceeds free segment boundary on ${os_disk}. Aborting."
    return 1
  fi

  local before_parts after_parts new_os_pv_partition
  before_parts=$(lsblk -ln -o NAME "${os_disk}" 2>/dev/null | awk 'NR>1 {print "/dev/"$1}' | sort -u)

  run_cmd "sudo parted -s ${os_disk} -- mkpart primary ${free_start_mib}MiB ${new_part_end_mib}MiB" || return $?
  run_cmd "sudo partprobe ${os_disk}" || return $?
  run_cmd "sudo udevadm settle" || return $?

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    new_os_pv_partition="${os_disk}<new-partition>"
  else
    local _wait_try
    for _wait_try in {1..20}; do
      after_parts=$(lsblk -ln -o NAME "${os_disk}" 2>/dev/null | awk 'NR>1 {print "/dev/"$1}' | sort -u)
      new_os_pv_partition=$(comm -13 <(printf '%s\n' "${before_parts}") <(printf '%s\n' "${after_parts}") | awk 'NF {print $1; exit}')
      if [[ -n "${new_os_pv_partition}" && -b "${new_os_pv_partition}" ]]; then
        break
      fi
      sleep 0.3
    done
    if [[ -z "${new_os_pv_partition}" || ! -b "${new_os_pv_partition}" ]]; then
      log "[ERROR] Failed to detect newly created partition on ${os_disk}. Aborting."
      return 1
    fi
  fi

  log "[${step_label}] New OS-disk partition detected: ${new_os_pv_partition}"
  run_cmd "sudo pvcreate ${new_os_pv_partition}" || return $?
  run_cmd "sudo vgextend ${ubuntu_vg} ${new_os_pv_partition}" || return $?

  vg_free_mib=$(sudo vgs --noheadings --units m --nosuffix -o vg_free "${ubuntu_vg}" 2>/dev/null \
    | lvm_floor_units)
  [[ -z "${vg_free_mib}" ]] && vg_free_mib=0
  if [[ "${DRY_RUN:-1}" -eq 1 ]]; then
    log "[DRY-RUN] VG expansion simulated; no partition, PV, or VG was created."
    return 0
  fi
  if [[ "${vg_free_mib}" -lt "${required_lv_mib}" ]]; then
    log "[ERROR] ${ubuntu_vg} free space is still insufficient after vgextend (${vg_free_mib}MiB < ${required_lv_mib}MiB)."
    return 1
  fi

  log "[${step_label}] ${ubuntu_vg} successfully expanded (free=${vg_free_mib}MiB)."
  return 0
}

append_fstab_if_missing() {
  local line="$1"
  local mount_point="$2"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    if grep -qE "[[:space:]]${mount_point}[[:space:]]" /etc/fstab 2>/dev/null; then
      log "[DRY-RUN] remove existing /etc/fstab entries for: ${mount_point}"
    fi
    log "[DRY-RUN] /etc/fstab Add the following line to: ${line}"
  else
    if grep -qE "[[:space:]]${mount_point}[[:space:]]" /etc/fstab 2>/dev/null; then
      local esc_mount_point="${mount_point//\//\\/}"
      sed -i "/[[:space:]]${esc_mount_point}[[:space:]]/d" /etc/fstab
      log "Removed existing /etc/fstab entries for: ${mount_point}"
    fi
    echo "${line}" >> /etc/fstab
    log "/etc/fstab Add entry to: ${line}"
  fi
}

#######################################
# VM Safe Restart Helper (Shutdown -> Destroy -> Start)
#######################################
restart_vm_safely() {
  local vm_name="$1"
  local max_retries=30  # Shutdown wait time (seconds)

  log "[INFO] '${vm_name}' VM safe restart process started..."

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] ${vm_name} Restart after shutdown wait (Skip)"
    return 0
  fi

  # 1. Check if running and attempt shutdown
  if virsh list --name | grep -q "^${vm_name}$"; then
    log "   -> '${vm_name}' is running. Attempting normal shutdown..."
    virsh shutdown "${vm_name}" > /dev/null 2>&1

    # 2. Wait for shutdown (Loop)
    local count=0
    while virsh list --name | grep -q "^${vm_name}$"; do
      sleep 1
      ((count++))
      # To show progress only on screen without logging, use echo -ne (here unified with log)
      
      # 3. Force shutdown (Destroy) on timeout
      if [ "$count" -ge "$max_retries" ]; then
        log "   -> [Warning] Normal shutdown timeout. Performing force shutdown (Destroy)."
        virsh destroy "${vm_name}"
        sleep 2
        break
      fi
    done
    log "   -> '${vm_name}' shutdown confirmed."
  else
    log "   -> '${vm_name}' is already powered off."
  fi

  # 4. VM start
  log "   -> '${vm_name}' is restarting..."
  log "   -> '${vm_name}' startup may take a while. Please wait..."
  virsh start "${vm_name}"
  
  if [ $? -eq 0 ]; then
    log "[SUCCESS] '${vm_name}' restart completed."
  else
    log "[ERROR] '${vm_name}' start failed."
    return 1
  fi
}

#######################################
# Sensor Management NIC Guard Package Generator
#
# Generates one self-installing Ubuntu 22.04 script for manual execution
# inside the Sensor VM. The generated installer registers an early boot
# systemd service that identifies the management NIC by MAC address and
# guarantees that it is named eth0 before guest networking starts.
#
# This is a non-interactive helper artifact. Generation failure must not
# change the success/failure result of Sensor deployment or passthrough.
#######################################
get_sensor_management_mac() {
  local vm_name="${1:-mds}"
  local mgmt_bridge="${2:-virbr0}"
  local mac=""

  command -v virsh >/dev/null 2>&1 || return 1
  virsh dominfo "${vm_name}" >/dev/null 2>&1 || return 1

  # hostdev PCI NICs do not appear in domiflist. Prefer the virtio interface
  # connected to the management bridge, then fall back to the first interface
  # connected to that bridge.
  mac="$(virsh domiflist "${vm_name}" 2>/dev/null \
    | awk -v bridge="${mgmt_bridge}" '
        NR > 2 && $3 == bridge && tolower($4) == "virtio" {
          print tolower($5)
          exit
        }
      ')"

  if [[ -z "${mac}" ]]; then
    mac="$(virsh domiflist "${vm_name}" 2>/dev/null \
      | awk -v bridge="${mgmt_bridge}" '
          NR > 2 && $3 == bridge {
            print tolower($5)
            exit
          }
        ')"
  fi

  [[ "${mac}" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || return 1
  printf '%s\n' "${mac}"
}

generate_sensor_mgmt_nic_guard_installer() {
  local vm_name="${1:-mds}"
  local mgmt_bridge="${2:-virbr0}"
  # Publish directly in the KVM host stellar user's home so the Sensor VM can
  # retrieve the files with the stellar account without requiring root access.
  local output_dir="/home/stellar"
  local output_file="${output_dir}/sensor-mgmt-nic-guard-installer.sh"
  local checksum_file="${output_file}.sha256"
  local legacy_output_file="${BASE_DIR}/output/sensor-mgmt-nic-guard-installer.sh"
  local legacy_checksum_file="${legacy_output_file}.sha256"
  local publish_user="stellar"
  local publish_group="stellar"
  local mgmt_mac=""
  local tmp_file=""
  local checksum_tmp=""

  SENSOR_MGMT_GUARD_OUTPUT_PATH="${output_file}"

  if [[ "${DRY_RUN:-0}" -eq 1 ]]; then
    log "[DRY-RUN] Would automatically generate Sensor NIC guard: ${output_file}"
    return 0
  fi

  if ! mgmt_mac="$(get_sensor_management_mac "${vm_name}" "${mgmt_bridge}")"; then
    log "[WARN] Unable to determine ${vm_name} management MAC on ${mgmt_bridge}; Sensor NIC guard was not generated."
    return 1
  fi

  if ! id "${publish_user}" >/dev/null 2>&1; then
    log "[ERROR] Host user '${publish_user}' does not exist; cannot publish Sensor NIC guard to ${output_dir}."
    return 1
  fi

  if [[ -e "${output_dir}" && ! -d "${output_dir}" ]]; then
    log "[ERROR] Sensor NIC guard output path exists but is not a directory: ${output_dir}"
    return 1
  fi

  # Do not change the permissions of an existing home directory. Create it only
  # when missing, with ownership that allows the stellar account to access it.
  if [[ ! -d "${output_dir}" ]]; then
    if [[ "${EUID}" -eq 0 ]]; then
      if ! install -d -m 0750 -o "${publish_user}" -g "${publish_group}" "${output_dir}"; then
        log "[ERROR] Failed to create Sensor NIC guard output directory: ${output_dir}"
        return 1
      fi
    elif [[ "$(id -un 2>/dev/null || true)" == "${publish_user}" ]]; then
      if ! mkdir -p "${output_dir}" || ! chmod 0750 "${output_dir}"; then
        log "[ERROR] Failed to create Sensor NIC guard output directory: ${output_dir}"
        return 1
      fi
    else
      log "[ERROR] Run the installer as root or '${publish_user}' to publish into ${output_dir}."
      return 1
    fi
  fi

  if [[ ! -w "${output_dir}" ]]; then
    log "[ERROR] Sensor NIC guard output directory is not writable: ${output_dir}"
    return 1
  fi

  tmp_file="$(mktemp "${output_dir}/.sensor-mgmt-nic-guard.XXXXXX")"

  cat > "${tmp_file}" <<'SENSOR_GUARD_INSTALLER'
#!/usr/bin/env bash
#
# Sensor Management NIC Guard - Ubuntu 22.04 self-installer
#
# Copy this one file into the Sensor VM and run once as root:
#   bash sensor-mgmt-nic-guard-installer.sh
#
# It installs an early-boot systemd service. On every reboot the service finds
# the management NIC by the embedded MAC address and ensures it is named eth0
# before networking starts. SPAN interface names and order are not preserved.

set -Eeuo pipefail

EXPECTED_MGMT_MAC="__MANAGEMENT_MAC__"
TARGET_IF="eth0"
CONFIG_FILE="/etc/sensor-mgmt-nic-guard.conf"
GUARD_BIN="/usr/local/sbin/sensor-mgmt-nic-guard"
SERVICE_FILE="/etc/systemd/system/sensor-mgmt-nic-guard.service"
SERVICE_NAME="sensor-mgmt-nic-guard.service"
DROPIN_NAME="10-sensor-mgmt-nic-guard.conf"
NETWORK_UNITS=(networking.service systemd-networkd.service NetworkManager.service)

say() {
  printf '[sensor-mgmt-nic-guard-installer] %s\n' "$*"
}

fail() {
  printf '[sensor-mgmt-nic-guard-installer] ERROR: %s\n' "$*" >&2
  exit 1
}

normalize_mac() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]' | tr '-' ':'
}

find_if_by_mac() {
  local wanted="$1"
  local path name mac
  for path in /sys/class/net/*; do
    [[ -r "${path}/address" ]] || continue
    name="${path##*/}"
    [[ "${name}" == "lo" ]] && continue
    mac="$(normalize_mac "$(cat "${path}/address" 2>/dev/null || true)")"
    if [[ "${mac}" == "${wanted}" ]]; then
      printf '%s\n' "${name}"
      return 0
    fi
  done
  return 1
}

uninstall_guard() {
  local unit dropin_dir
  [[ "${EUID}" -eq 0 ]] || fail "Run --uninstall as root."
  systemctl disable --now "${SERVICE_NAME}" >/dev/null 2>&1 || true
  rm -f "${SERVICE_FILE}" "${GUARD_BIN}" "${CONFIG_FILE}"
  for unit in "${NETWORK_UNITS[@]}"; do
    dropin_dir="/etc/systemd/system/${unit}.d"
    rm -f "${dropin_dir}/${DROPIN_NAME}"
    rmdir "${dropin_dir}" >/dev/null 2>&1 || true
  done
  systemctl daemon-reload
  systemctl reset-failed "${SERVICE_NAME}" >/dev/null 2>&1 || true
  say "Uninstalled Sensor Management NIC Guard."
}

if [[ "${1:-}" == "--uninstall" ]]; then
  uninstall_guard
  exit 0
fi

[[ "${EUID}" -eq 0 ]] || fail "Run this installer as root."
command -v systemctl >/dev/null 2>&1 || fail "systemd/systemctl is required."
command -v ip >/dev/null 2>&1 || fail "The ip command is required."

[[ -r /etc/os-release ]] || fail "/etc/os-release is missing."
# shellcheck disable=SC1091
. /etc/os-release
if [[ "${ID:-}" != "ubuntu" || "${VERSION_ID:-}" != "22.04" ]]; then
  fail "This package is designed for Ubuntu 22.04; detected ${ID:-unknown} ${VERSION_ID:-unknown}."
fi

EXPECTED_MGMT_MAC="$(normalize_mac "${EXPECTED_MGMT_MAC}")"
[[ "${EXPECTED_MGMT_MAC}" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] \
  || fail "Embedded management MAC is invalid: ${EXPECTED_MGMT_MAC}"

say "Installing boot guard for ${EXPECTED_MGMT_MAC} -> ${TARGET_IF}"

install -d -m 0755 /usr/local/sbin /etc/systemd/system
cat > "${CONFIG_FILE}" <<EOF_CONFIG
# Managed by sensor-mgmt-nic-guard-installer.sh
MANAGEMENT_MAC="${EXPECTED_MGMT_MAC}"
TARGET_INTERFACE="${TARGET_IF}"
EOF_CONFIG
chmod 0600 "${CONFIG_FILE}"

cat > "${GUARD_BIN}" <<'EOF_GUARD'
#!/usr/bin/env bash
# Enforce the Sensor management NIC as eth0 before guest networking starts.

set -Eeuo pipefail

CONFIG_FILE="/etc/sensor-mgmt-nic-guard.conf"
LOG_TAG="sensor-mgmt-nic-guard"
LOCK_FILE="/run/sensor-mgmt-nic-guard.lock"

log_msg() {
  local msg="$*"
  printf '[%s] %s\n' "${LOG_TAG}" "${msg}"
  command -v logger >/dev/null 2>&1 && logger -t "${LOG_TAG}" -- "${msg}" || true
}

normalize_mac() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]' | tr '-' ':'
}

find_if_by_mac() {
  local wanted="$1"
  local path name mac
  for path in /sys/class/net/*; do
    [[ -r "${path}/address" ]] || continue
    name="${path##*/}"
    [[ "${name}" == "lo" ]] && continue
    mac="$(normalize_mac "$(cat "${path}/address" 2>/dev/null || true)")"
    if [[ "${mac}" == "${wanted}" ]]; then
      printf '%s\n' "${name}"
      return 0
    fi
  done
  return 1
}

choose_temp_name() {
  local n candidate
  for n in $(seq 0 99); do
    candidate="sgtmp${n}"
    if ! ip link show dev "${candidate}" >/dev/null 2>&1; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  return 1
}

[[ -r "${CONFIG_FILE}" ]] || {
  log_msg "ERROR: missing ${CONFIG_FILE}"
  exit 1
}

# shellcheck disable=SC1090
. "${CONFIG_FILE}"
MANAGEMENT_MAC="$(normalize_mac "${MANAGEMENT_MAC:-}")"
TARGET_INTERFACE="${TARGET_INTERFACE:-eth0}"

[[ "${MANAGEMENT_MAC}" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || {
  log_msg "ERROR: invalid management MAC: ${MANAGEMENT_MAC:-empty}"
  exit 1
}
[[ "${TARGET_INTERFACE}" == "eth0" ]] || {
  log_msg "ERROR: unsupported target interface: ${TARGET_INTERFACE}"
  exit 1
}

# Prevent concurrent manual/systemd executions.
exec 9>"${LOCK_FILE}"
if command -v flock >/dev/null 2>&1; then
  flock -n 9 || {
    log_msg "Another guard instance is already running; exiting"
    exit 0
  }
fi

# Wait until udev has processed current device events, then allow additional
# time for passthrough NIC drivers that appear late during a cold boot.
command -v udevadm >/dev/null 2>&1 && udevadm settle --timeout=60 >/dev/null 2>&1 || true

mgmt_if=""
for _attempt in $(seq 1 120); do
  mgmt_if="$(find_if_by_mac "${MANAGEMENT_MAC}" 2>/dev/null || true)"
  [[ -n "${mgmt_if}" ]] && break
  sleep 0.25
done

if [[ -z "${mgmt_if}" ]]; then
  log_msg "ERROR: management NIC ${MANAGEMENT_MAC} was not found; networking remains blocked"
  exit 1
fi

if [[ "${mgmt_if}" == "${TARGET_INTERFACE}" ]]; then
  log_msg "OK: management NIC ${MANAGEMENT_MAC} is already ${TARGET_INTERFACE}"
  exit 0
fi

old_mgmt_name="${mgmt_if}"
log_msg "FIX REQUIRED: management NIC ${MANAGEMENT_MAC} is ${old_mgmt_name}, not ${TARGET_INTERFACE}"

ip link set dev "${old_mgmt_name}" down >/dev/null 2>&1 || true

if ! ip link show dev "${TARGET_INTERFACE}" >/dev/null 2>&1; then
  if ! ip link set dev "${old_mgmt_name}" name "${TARGET_INTERFACE}"; then
    log_msg "ERROR: failed to rename ${old_mgmt_name} to ${TARGET_INTERFACE}"
    exit 1
  fi
else
  displaced_mac="$(normalize_mac "$(cat "/sys/class/net/${TARGET_INTERFACE}/address" 2>/dev/null || true)")"
  if [[ "${displaced_mac}" == "${MANAGEMENT_MAC}" ]]; then
    log_msg "OK: ${TARGET_INTERFACE} acquired the management MAC while waiting"
    exit 0
  fi

  temp_name="$(choose_temp_name || true)"
  [[ -n "${temp_name}" ]] || {
    log_msg "ERROR: no temporary interface name is available"
    exit 1
  }

  ip link set dev "${TARGET_INTERFACE}" down >/dev/null 2>&1 || true
  if ! ip link set dev "${TARGET_INTERFACE}" name "${temp_name}"; then
    log_msg "ERROR: failed to move displaced ${TARGET_INTERFACE} to ${temp_name}"
    exit 1
  fi

  if ! ip link set dev "${old_mgmt_name}" name "${TARGET_INTERFACE}"; then
    log_msg "ERROR: failed to rename ${old_mgmt_name} to ${TARGET_INTERFACE}; rolling back"
    ip link set dev "${temp_name}" name "${TARGET_INTERFACE}" >/dev/null 2>&1 || true
    exit 1
  fi

  # SPAN order is not relevant. Reuse the management NIC's previous name when
  # possible. If that cosmetic rename fails, retain the temporary non-eth0 name.
  if ! ip link set dev "${temp_name}" name "${old_mgmt_name}"; then
    log_msg "WARN: management mapping fixed; displaced SPAN remains ${temp_name}"
  fi
fi

final_mac="$(normalize_mac "$(cat "/sys/class/net/${TARGET_INTERFACE}/address" 2>/dev/null || true)")"
if [[ "${final_mac}" != "${MANAGEMENT_MAC}" ]]; then
  log_msg "ERROR: verification failed: ${TARGET_INTERFACE}=${final_mac:-unknown}, expected=${MANAGEMENT_MAC}"
  exit 1
fi

log_msg "FIXED: management NIC ${MANAGEMENT_MAC} is now ${TARGET_INTERFACE}"
exit 0
EOF_GUARD
chmod 0755 "${GUARD_BIN}"

cat > "${SERVICE_FILE}" <<EOF_SERVICE
[Unit]
Description=Ensure Sensor management NIC is eth0 before networking
DefaultDependencies=no
Wants=systemd-udev-settle.service
After=local-fs.target systemd-udev-settle.service
Before=sysinit.target network-pre.target network.target networking.service systemd-networkd.service NetworkManager.service
ConditionPathExists=${CONFIG_FILE}

[Service]
Type=oneshot
ExecStart=${GUARD_BIN}
TimeoutStartSec=120
RemainAfterExit=yes

[Install]
WantedBy=sysinit.target
EOF_SERVICE
chmod 0644 "${SERVICE_FILE}"

# Add explicit ordering to whichever network manager the Sensor image uses.
for unit in "${NETWORK_UNITS[@]}"; do
  dropin_dir="/etc/systemd/system/${unit}.d"
  install -d -m 0755 "${dropin_dir}"
  cat > "${dropin_dir}/${DROPIN_NAME}" <<EOF_DROPIN
[Unit]
Requires=${SERVICE_NAME}
After=${SERVICE_NAME}
EOF_DROPIN
  chmod 0644 "${dropin_dir}/${DROPIN_NAME}"
done

systemctl daemon-reload
if command -v systemd-analyze >/dev/null 2>&1; then
  systemd-analyze verify "${SERVICE_FILE}" >/dev/null 2>&1 \
    || fail "systemd unit verification failed."
fi
systemctl enable "${SERVICE_NAME}" >/dev/null
systemctl is-enabled "${SERVICE_NAME}" >/dev/null 2>&1 \
  || fail "Failed to enable ${SERVICE_NAME}."

current_if="$(find_if_by_mac "${EXPECTED_MGMT_MAC}" 2>/dev/null || true)"
say "Installation complete."
say "Ubuntu: ${PRETTY_NAME:-Ubuntu 22.04}"
say "Service: ${SERVICE_NAME} (enabled for every boot)"
say "Management MAC: ${EXPECTED_MGMT_MAC}"
say "Current interface: ${current_if:-not detected}"
if [[ "${current_if:-}" == "${TARGET_IF}" ]]; then
  say "The mapping is currently correct; every reboot will verify it again."
else
  say "The mapping is currently incorrect. Reboot the Sensor VM to correct it before networking starts."
fi
say "Status: systemctl status ${SERVICE_NAME} --no-pager"
say "Boot log: journalctl -u ${SERVICE_NAME} -b --no-pager"
say "Uninstall: bash $0 --uninstall"
SENSOR_GUARD_INSTALLER

  sed -i "s/__MANAGEMENT_MAC__/${mgmt_mac}/g" "${tmp_file}"
  chmod 0700 "${tmp_file}"

  if ! bash -n "${tmp_file}"; then
    rm -f "${tmp_file}"
    log "[ERROR] Generated Sensor NIC guard failed bash syntax validation."
    return 1
  fi

  # Atomic publication. The script is executable/readable by stellar and the
  # checksum is world-readable so it can be copied from the Sensor VM directly.
  if ! mv -f "${tmp_file}" "${output_file}"; then
    rm -f "${tmp_file}" 2>/dev/null || true
    log "[ERROR] Failed to publish Sensor NIC guard: ${output_file}"
    return 1
  fi
  if [[ "${EUID}" -eq 0 ]]; then
    if ! chown "${publish_user}:${publish_group}" "${output_file}"; then
      log "[ERROR] Failed to set ownership on ${output_file}"
      return 1
    fi
  elif [[ "$(id -un 2>/dev/null || true)" != "${publish_user}" ]]; then
    log "[ERROR] Cannot publish ${output_file}: current user is not ${publish_user}."
    return 1
  fi
  if ! chmod 0755 "${output_file}"; then
    log "[ERROR] Failed to set permissions on ${output_file}"
    return 1
  fi

  if command -v sha256sum >/dev/null 2>&1; then
    checksum_tmp="$(mktemp "${output_dir}/.sensor-mgmt-nic-guard-sha256.XXXXXX")"
    if ! (
      cd "${output_dir}"
      sha256sum "$(basename "${output_file}")" > "${checksum_tmp}"
    ); then
      rm -f "${checksum_tmp}" 2>/dev/null || true
      log "[ERROR] Failed to create Sensor NIC guard checksum."
      return 1
    fi
    if ! mv -f "${checksum_tmp}" "${checksum_file}"; then
      rm -f "${checksum_tmp}" 2>/dev/null || true
      log "[ERROR] Failed to publish Sensor NIC guard checksum: ${checksum_file}"
      return 1
    fi
    if [[ "${EUID}" -eq 0 ]]; then
      if ! chown "${publish_user}:${publish_group}" "${checksum_file}"; then
        log "[ERROR] Failed to set ownership on ${checksum_file}"
        return 1
      fi
    elif [[ "$(id -un 2>/dev/null || true)" != "${publish_user}" ]]; then
      log "[ERROR] Cannot publish ${checksum_file}: current user is not ${publish_user}."
      return 1
    fi
    if ! chmod 0644 "${checksum_file}"; then
      log "[ERROR] Failed to set permissions on ${checksum_file}"
      return 1
    fi
  fi

  # Remove legacy root-only publication after the new copy is safely available.
  if [[ "${legacy_output_file}" != "${output_file}" ]]; then
    rm -f "${legacy_output_file}" "${legacy_checksum_file}" 2>/dev/null || true
    rmdir "$(dirname "${legacy_output_file}")" >/dev/null 2>&1 || true
  fi

  log "[SUCCESS] Sensor NIC guard automatically generated: ${output_file}"
  log "[INFO] Published owner/mode: ${publish_user}:${publish_group} 0755 (checksum 0644)"
  log "[INFO] Legacy root-only artifact removed: ${legacy_output_file}"
  log "[INFO] Embedded management MAC: ${mgmt_mac}"
  return 0
}

# Queue generation as a detached background task. A lock prevents STEP 11,
# STEP 12, and installer startup from generating the same artifact concurrently.
schedule_sensor_mgmt_nic_guard_generation() {
  local vm_name="${1:-mds}"
  local mgmt_bridge="${2:-virbr0}"
  local reason="${3:-unspecified}"
  local bg_log="${STATE_DIR}/sensor-mgmt-nic-guard-generation.log"
  local lock_file="${STATE_DIR}/sensor-mgmt-nic-guard-generation.lock"
  local bg_pid=""

  SENSOR_MGMT_GUARD_OUTPUT_PATH="/home/stellar/sensor-mgmt-nic-guard-installer.sh"

  if [[ "${DRY_RUN:-0}" -eq 1 ]]; then
    log "[DRY-RUN] Would queue Sensor NIC guard generation (${reason}): ${SENSOR_MGMT_GUARD_OUTPUT_PATH}"
    return 0
  fi

  mkdir -p "${STATE_DIR}"
  (
    trap '' HUP
    if command -v flock >/dev/null 2>&1; then
      exec 9>"${lock_file}"
      if ! flock -n 9; then
        log "[INFO] Sensor NIC guard generation already running; duplicate request skipped (${reason})."
        exit 0
      fi
    fi

    log "[INFO] Background Sensor NIC guard generation started (${reason})."
    if generate_sensor_mgmt_nic_guard_installer "${vm_name}" "${mgmt_bridge}"; then
      log "[SUCCESS] Background Sensor NIC guard generation completed (${reason})."
      exit 0
    fi
    log "[WARN] Background Sensor NIC guard generation failed (${reason})."
    exit 1
  ) >>"${bg_log}" 2>&1 &
  bg_pid=$!
  disown "${bg_pid}" 2>/dev/null || true

  log "[INFO] Sensor NIC guard generation queued in background (pid=${bg_pid}, reason=${reason})."
  log "[INFO] Expected files: /home/stellar/sensor-mgmt-nic-guard-installer.sh and .sha256"
  return 0
}

#######################################
# VM Destroy Confirmation Helper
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

#######################################
# Configuration Management (CONFIG_FILE)
#######################################

# CONFIG_FILE is assumed to be already defined above
# Example: CONFIG_FILE="${STATE_DIR}/xdr-installer.conf"
load_config() {
  if [[ -f "${CONFIG_FILE}" ]]; then
    # shellcheck disable=SC1090
    . "${CONFIG_FILE}"
  fi

  # default value (Set only when not present)
  : "${DRY_RUN:=1}"  # Default is DRY_RUN=1 (safe mode)
  : "${DP_VERSION:=6.5.0}"  # Legacy alias (kept for backward compatibility)
  : "${AIO_VERSION:=}"      # AIO version for AIO deployment
  : "${SENSOR_VERSION:=6.5.0}"
  : "${ACPS_USERNAME:=}"
  : "${ACPS_BASE_URL:=https://acps.stellarcyber.ai}"
  : "${ACPS_PASSWORD:=}"

  # Normalize AIO/DP version values (keep in sync)
  if [[ -n "${AIO_VERSION}" ]]; then
    DP_VERSION="${AIO_VERSION}"
  elif [[ -n "${DP_VERSION}" ]]; then
    AIO_VERSION="${DP_VERSION}"
  fi

  # Link scan should run real admin up/down by default
  : "${STEP01_LINK_SCAN_REAL:=1}"

  # Default values related to auto reboot
  : "${ENABLE_AUTO_REBOOT:=1}"
  : "${AUTO_REBOOT_AFTER_STEP_ID:="03_nic_ifupdown 05_kernel_tuning"}"


  # Set default values so NIC / disk selection values are always defined
  : "${HOST_NIC:=}"
  : "${DATA_NIC:=}"
  : "${HOST_ACCESS_NIC:=}"
  : "${HOST_NIC_PCI:=}"
  : "${HOST_NIC_MAC:=}"
  : "${HOST_NIC_EFFECTIVE:=}"
  : "${HOST_ACCESS_NIC_PCI:=}"
  : "${HOST_ACCESS_NIC_MAC:=}"
  : "${HOST_ACCESS_NIC_EFFECTIVE:=}"
  : "${DATA_NIC_PCI:=}"
  : "${DATA_NIC_MAC:=}"
  : "${DATA_NIC_EFFECTIVE:=}"
  
  # Load renamed interface names if available
  : "${HOST_NIC_RENAMED:=}"

  : "${SPAN_NICS:=}"

  # ===== Storage Configuration =====
  : "${DATA_SSD_LIST:=}"

  # ===== AIO Configuration =====
  : "${AIO_VM_COUNT:=1}"
  : "${AIO_VCPUS:=${AIO_VCPUS_PER_VM:-${AIO_TOTAL_VCPUS:-}}}"
  : "${AIO_MEMORY_GB:=}"
  : "${AIO_MEMORY_MB:=}"
  : "${AIO_DISK_GB:=}"
  : "${AIO_CPUSET:=}"

  # ===== 1VM (mds only) =====
  : "${SENSOR_VM_COUNT:=1}"

  : "${SENSOR_TOTAL_VCPUS:=}"
  : "${SENSOR_VCPUS_PER_VM:=}"
  : "${SENSOR_CPUSET_MDS:=}"

  : "${SENSOR_TOTAL_MEMORY_MB:=}"
  : "${SENSOR_MEMORY_MB_PER_VM:=}"

  : "${SENSOR_TOTAL_LV_SIZE_GB:=}"
  : "${SENSOR_LV_SIZE_GB_PER_VM:=}"
  : "${SENSOR_DISK_SIZE_GB:=}"       # Sensor VM virtual disk size (separate from host LV)

  # ===== Legacy/Compatible (per-vm) =====
  : "${SENSOR_VCPUS:=}"
  : "${SENSOR_MEMORY_MB:=}"

  # ===== SPAN NIC (mds only) =====
  : "${SPAN_NICS_MDS:=}"

  # ===== SPAN PCI(PF) (mds only) =====
  : "${SENSOR_SPAN_VF_PCIS_MDS:=}"
  : "${SENSOR_SPAN_VF_PCIS:=}"     # Combined (Compatible)

  : "${SPAN_ATTACH_MODE:=sriov}"
  : "${SPAN_NIC_LIST:=}"
  : "${SPAN_BRIDGE_LIST:=}"
  : "${SENSOR_NET_MODE:=nat}"  # NAT mode only (bridge mode not supported)
  : "${LV_LOCATION:=}"
  : "${LV_SIZE_GB:=}"              # Legacy/Compatible (per-vm disk)

  # MGT network (STEP 03)
  : "${MGT_IP_ADDR:=}"
  : "${MGT_IP_PREFIX:=}"
  : "${MGT_GW:=}"
  : "${MGT_DNS:=}"
}


save_config() {
  # CONFIG_FILE Create directory containing
  mkdir -p "$(dirname "${CONFIG_FILE}")"

  # Replace " with \" in values (to prevent config file from breaking)
  local esc_aio_version esc_sensor_version esc_acps_user esc_acps_pass esc_acps_url
  esc_aio_version=${AIO_VERSION//\"/\\\"}
  esc_sensor_version=${SENSOR_VERSION//\"/\\\"}
  esc_acps_user=${ACPS_USERNAME//\"/\\\"}
  esc_acps_pass=${ACPS_PASSWORD//\"/\\\"}
  esc_acps_url=${ACPS_BASE_URL//\"/\\\"}

  # ★ Also escape NIC / sensor related values
  local esc_host_nic esc_data_nic esc_host_access_nic esc_span_nics
  local esc_sensor_vcpus esc_sensor_memory_mb
  local esc_span_attach_mode esc_span_nic_list esc_span_bridge_list esc_sensor_net_mode
  local esc_lv_location esc_lv_size_gb esc_data_ssd_list

  # ---- New escape ----
  local esc_sensor_vm_count
  local esc_sensor_total_vcpus esc_sensor_vcpus_per_vm esc_sensor_cpuset_mds
  local esc_sensor_total_mem_mb esc_sensor_mem_mb_per_vm
  local esc_sensor_total_lv_gb esc_sensor_lv_gb_per_vm esc_sensor_disk_gb
  local esc_aio_vcpus esc_aio_memory_gb esc_aio_memory_mb esc_aio_disk_gb esc_aio_cpuset

  local esc_span_nics_mds
  local esc_sensor_span_pcis_mds esc_sensor_span_pcis

  esc_host_nic=${HOST_NIC//\"/\\\"}
  esc_data_nic=${DATA_NIC//\"/\\\"}
  esc_host_access_nic=${HOST_ACCESS_NIC//\"/\\\"}
  esc_span_nics=${SPAN_NICS//\"/\\\"}

  esc_sensor_vm_count=${SENSOR_VM_COUNT//\"/\\\"}

  esc_sensor_total_vcpus=${SENSOR_TOTAL_VCPUS//\"/\\\"}
  esc_sensor_vcpus_per_vm=${SENSOR_VCPUS_PER_VM//\"/\\\"}
  esc_sensor_cpuset_mds=${SENSOR_CPUSET_MDS//\"/\\\"}

  esc_sensor_total_mem_mb=${SENSOR_TOTAL_MEMORY_MB//\"/\\\"}
  esc_sensor_mem_mb_per_vm=${SENSOR_MEMORY_MB_PER_VM//\"/\\\"}

  esc_sensor_total_lv_gb=${SENSOR_TOTAL_LV_SIZE_GB//\"/\\\"}
  esc_sensor_lv_gb_per_vm=${SENSOR_LV_SIZE_GB_PER_VM//\"/\\\"}
  esc_sensor_disk_gb=${SENSOR_DISK_SIZE_GB//\"/\\\"}

  esc_aio_vcpus=${AIO_VCPUS//\"/\\\"}
  esc_aio_memory_gb=${AIO_MEMORY_GB//\"/\\\"}
  esc_aio_memory_mb=${AIO_MEMORY_MB//\"/\\\"}
  esc_aio_disk_gb=${AIO_DISK_GB//\"/\\\"}
  esc_aio_cpuset=${AIO_CPUSET//\"/\\\"}

  esc_span_nics_mds=${SPAN_NICS_MDS//\"/\\\"}

  esc_sensor_span_pcis_mds=${SENSOR_SPAN_VF_PCIS_MDS//\"/\\\"}
  esc_sensor_span_pcis=${SENSOR_SPAN_VF_PCIS//\"/\\\"}

  # ---- Legacy (Compatible): Values redefined as per-vm ----
  esc_sensor_vcpus=${SENSOR_VCPUS//\"/\\\"}
  esc_sensor_memory_mb=${SENSOR_MEMORY_MB//\"/\\\"}

  esc_span_attach_mode=${SPAN_ATTACH_MODE//\"/\\\"}
  esc_span_nic_list=${SPAN_NIC_LIST//\"/\\\"}
  esc_span_bridge_list=${SPAN_BRIDGE_LIST//\"/\\\"}
  esc_sensor_net_mode=${SENSOR_NET_MODE//\"/\\\"}
  esc_lv_location=${LV_LOCATION//\"/\\\"}
  esc_lv_size_gb=${LV_SIZE_GB//\"/\\\"}
  esc_data_ssd_list=${DATA_SSD_LIST//\"/\\\"}
  : "${MGT_IP_ADDR:=}"
  : "${MGT_IP_PREFIX:=}"
  : "${MGT_GW:=}"
  : "${MGT_DNS:=}"

  cat > "${CONFIG_FILE}" <<EOF
# xdr-installer environment configuration (auto-generated)
DRY_RUN=${DRY_RUN}
DP_VERSION="${esc_aio_version}"
AIO_VERSION="${esc_aio_version}"
SENSOR_VERSION="${esc_sensor_version}"
ACPS_USERNAME="${esc_acps_user}"
ACPS_PASSWORD="${esc_acps_pass}"
ACPS_BASE_URL="${esc_acps_url}"
ENABLE_AUTO_REBOOT=${ENABLE_AUTO_REBOOT}
AUTO_REBOOT_AFTER_STEP_ID="${AUTO_REBOOT_AFTER_STEP_ID}"

# NIC / Sensor configuration selected in STEP 01
HOST_NIC="${esc_host_nic}"
DATA_NIC="${esc_data_nic}"
HOST_ACCESS_NIC="${esc_host_access_nic}"
HOST_NIC_PCI="${HOST_NIC_PCI//\"/\\\"}"
HOST_NIC_MAC="${HOST_NIC_MAC//\"/\\\"}"
HOST_NIC_EFFECTIVE="${HOST_NIC_EFFECTIVE//\"/\\\"}"
HOST_ACCESS_NIC_PCI="${HOST_ACCESS_NIC_PCI//\"/\\\"}"
HOST_ACCESS_NIC_MAC="${HOST_ACCESS_NIC_MAC//\"/\\\"}"
HOST_ACCESS_NIC_EFFECTIVE="${HOST_ACCESS_NIC_EFFECTIVE//\"/\\\"}"
DATA_NIC_PCI="${DATA_NIC_PCI//\"/\\\"}"
DATA_NIC_MAC="${DATA_NIC_MAC//\"/\\\"}"
DATA_NIC_EFFECTIVE="${DATA_NIC_EFFECTIVE//\"/\\\"}"
SPAN_NICS="${esc_span_nics}"

# ---- AIO Configuration ----
AIO_VM_COUNT="1"
AIO_VCPUS="${esc_aio_vcpus}"
AIO_TOTAL_VCPUS="${esc_aio_vcpus}"
AIO_VCPUS_PER_VM="${esc_aio_vcpus}"
AIO_CPUSET="${esc_aio_cpuset}"
AIO_MEMORY_GB="${esc_aio_memory_gb}"
AIO_MEMORY_MB="${esc_aio_memory_mb}"
AIO_DISK_GB="${esc_aio_disk_gb}"

# ---- 1VM (mds only) ----
SENSOR_VM_COUNT="${esc_sensor_vm_count}"

SENSOR_TOTAL_VCPUS="${esc_sensor_total_vcpus}"
SENSOR_VCPUS_PER_VM="${esc_sensor_vcpus_per_vm}"
SENSOR_CPUSET_MDS="${esc_sensor_cpuset_mds}"

SENSOR_TOTAL_MEMORY_MB="${esc_sensor_total_mem_mb}"
SENSOR_MEMORY_MB_PER_VM="${esc_sensor_mem_mb_per_vm}"

SENSOR_TOTAL_LV_SIZE_GB="${esc_sensor_total_lv_gb}"
SENSOR_LV_SIZE_GB_PER_VM="${esc_sensor_lv_gb_per_vm}"
SENSOR_DISK_SIZE_GB="${esc_sensor_disk_gb}"

# ---- Legacy/Compatible (per-vm) ----
SENSOR_VCPUS="${esc_sensor_vcpus}"
SENSOR_MEMORY_MB="${esc_sensor_memory_mb}"

# ---- SPAN (mds only) ----
SPAN_NICS_MDS="${esc_span_nics_mds}"

SENSOR_SPAN_VF_PCIS_MDS="${esc_sensor_span_pcis_mds}"
SENSOR_SPAN_VF_PCIS="${esc_sensor_span_pcis}"

SPAN_ATTACH_MODE="${esc_span_attach_mode}"
SPAN_NIC_LIST="${esc_span_nic_list}"
SPAN_BRIDGE_LIST="${esc_span_bridge_list}"
SENSOR_NET_MODE="${esc_sensor_net_mode}"
LV_LOCATION="${esc_lv_location}"
LV_SIZE_GB="${esc_lv_size_gb}"
DATA_SSD_LIST="${esc_data_ssd_list}"

# MGT network (STEP 03)
MGT_IP_ADDR="${MGT_IP_ADDR//\"/\\\"}"
MGT_IP_PREFIX="${MGT_IP_PREFIX//\"/\\\"}"
MGT_GW="${MGT_GW//\"/\\\"}"
MGT_DNS="${MGT_DNS//\"/\\\"}"
EOF

}


# Since existing code may call save_config_var
# Maintain compatibility by only updating variables internally and calling save_config() again
save_config_var() {
  local key="$1"
  local value="$2"

  case "${key}" in
    DRY_RUN)        DRY_RUN="${value}" ;;
    DP_VERSION)      DP_VERSION="${value}"; AIO_VERSION="${value}" ;;
    AIO_VERSION)     AIO_VERSION="${value}"; DP_VERSION="${value}" ;;
    SENSOR_VERSION)  SENSOR_VERSION="${value}" ;;
    ACPS_USERNAME)  ACPS_USERNAME="${value}" ;;
    ACPS_PASSWORD)  ACPS_PASSWORD="${value}" ;;
    ACPS_BASE_URL)  ACPS_BASE_URL="${value}" ;;
    ENABLE_AUTO_REBOOT)        ENABLE_AUTO_REBOOT="${value}" ;;
    AUTO_REBOOT_AFTER_STEP_ID) AUTO_REBOOT_AFTER_STEP_ID="${value}" ;;

    # ★ Add here
    HOST_NIC)       HOST_NIC="${value}" ;;
    DATA_NIC)       DATA_NIC="${value}" ;;
    HOST_ACCESS_NIC) HOST_ACCESS_NIC="${value}" ;;
    HOST_NIC_PCI)   HOST_NIC_PCI="${value}" ;;
    HOST_NIC_MAC)   HOST_NIC_MAC="${value}" ;;
    HOST_NIC_EFFECTIVE) HOST_NIC_EFFECTIVE="${value}" ;;
    HOST_ACCESS_NIC_PCI) HOST_ACCESS_NIC_PCI="${value}" ;;
    HOST_ACCESS_NIC_MAC) HOST_ACCESS_NIC_MAC="${value}" ;;
    HOST_ACCESS_NIC_EFFECTIVE) HOST_ACCESS_NIC_EFFECTIVE="${value}" ;;
    DATA_NIC_PCI)   DATA_NIC_PCI="${value}" ;;
    DATA_NIC_MAC)   DATA_NIC_MAC="${value}" ;;
    DATA_NIC_EFFECTIVE) DATA_NIC_EFFECTIVE="${value}" ;;
    SPAN_NICS)      SPAN_NICS="${value}" ;;
    HOST_NIC_RENAMED) HOST_NIC_RENAMED="${value}" ;;

    # ---- AIO Configuration ----
    AIO_VM_COUNT) AIO_VM_COUNT="${value}" ;;
    AIO_TOTAL_VCPUS) AIO_TOTAL_VCPUS="${value}" ;;
    AIO_VCPUS_PER_VM) AIO_VCPUS_PER_VM="${value}" ;;
    AIO_CPUSET) AIO_CPUSET="${value}" ;;
    AIO_VCPUS) AIO_VCPUS="${value}" ;;
    AIO_MEMORY_GB) AIO_MEMORY_GB="${value}" ;;
    AIO_MEMORY_MB) AIO_MEMORY_MB="${value}" ;;
    AIO_DISK_GB) AIO_DISK_GB="${value}" ;;

    # ---- 1VM (mds only) ----
    SENSOR_VM_COUNT) SENSOR_VM_COUNT="${value}" ;;

    SENSOR_TOTAL_VCPUS) SENSOR_TOTAL_VCPUS="${value}" ;;
    SENSOR_VCPUS_PER_VM) SENSOR_VCPUS_PER_VM="${value}" ;;
    SENSOR_CPUSET_MDS) SENSOR_CPUSET_MDS="${value}" ;;

    SENSOR_TOTAL_MEMORY_MB) SENSOR_TOTAL_MEMORY_MB="${value}" ;;
    SENSOR_MEMORY_MB_PER_VM) SENSOR_MEMORY_MB_PER_VM="${value}" ;;
    SENSOR_LV_MDS)  SENSOR_LV_MDS="${value}" ;;
    SENSOR_TOTAL_LV_SIZE_GB) SENSOR_TOTAL_LV_SIZE_GB="${value}" ;;
    SENSOR_LV_SIZE_GB_PER_VM) SENSOR_LV_SIZE_GB_PER_VM="${value}" ;;
    SENSOR_DISK_SIZE_GB) SENSOR_DISK_SIZE_GB="${value}" ;;

    # ---- Legacy/Compatible (per-vm) ----
    SENSOR_VCPUS)   SENSOR_VCPUS="${value}" ;;
    SENSOR_MEMORY_MB) SENSOR_MEMORY_MB="${value}" ;;

    # ---- SPAN (mds only) ----
    SPAN_NICS_MDS) SPAN_NICS_MDS="${value}" ;;

    SENSOR_SPAN_VF_PCIS_MDS) SENSOR_SPAN_VF_PCIS_MDS="${value}" ;;
    SENSOR_SPAN_VF_PCIS) SENSOR_SPAN_VF_PCIS="${value}" ;;

    SPAN_ATTACH_MODE) SPAN_ATTACH_MODE="${value}" ;;
    SPAN_NIC_LIST) SPAN_NIC_LIST="${value}" ;;
    SPAN_BRIDGE_LIST) SPAN_BRIDGE_LIST="${value}" ;;
    SENSOR_NET_MODE) SENSOR_NET_MODE="${value}" ;;
    LV_LOCATION) LV_LOCATION="${value}" ;;
    LV_SIZE_GB) LV_SIZE_GB="${value}" ;;
    DATA_SSD_LIST) DATA_SSD_LIST="${value}" ;;
    MGT_IP_ADDR) MGT_IP_ADDR="${value}" ;;
    MGT_IP_PREFIX) MGT_IP_PREFIX="${value}" ;;
    MGT_GW) MGT_GW="${value}" ;;
    MGT_DNS) MGT_DNS="${value}" ;;

    *)
      # Unknown keys are ignored for now (can be extended here if needed)
      ;;
  esac

  save_config
}


#######################################
# State Management
#######################################

# State file format (simple text):
# LAST_COMPLETED_STEP=01_hw_detect
# LAST_RUN_TIME=2025-11-28 20:00:00

load_state() {
  if [[ -f "${STATE_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${STATE_FILE}"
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
HOST_NIC="${HOST_NIC}"
DATA_NIC="${DATA_NIC}"
HOST_ACCESS_NIC="${HOST_ACCESS_NIC}"
HOST_NIC_PCI="${HOST_NIC_PCI}"
HOST_NIC_MAC="${HOST_NIC_MAC}"
HOST_NIC_EFFECTIVE="${HOST_NIC_EFFECTIVE}"
HOST_ACCESS_NIC_PCI="${HOST_ACCESS_NIC_PCI}"
HOST_ACCESS_NIC_MAC="${HOST_ACCESS_NIC_MAC}"
HOST_ACCESS_NIC_EFFECTIVE="${HOST_ACCESS_NIC_EFFECTIVE}"
DATA_NIC_PCI="${DATA_NIC_PCI}"
DATA_NIC_MAC="${DATA_NIC_MAC}"
DATA_NIC_EFFECTIVE="${DATA_NIC_EFFECTIVE}"
EOF
}


get_next_step_index() {
  load_state
  if [[ -z "${LAST_COMPLETED_STEP}" ]]; then
    # If nothing has been done yet, it's the 0th
    echo "0"
    return
  fi
  local idx
  idx=$(get_step_index_by_id "${LAST_COMPLETED_STEP}")
  if (( idx < 0 )); then
    # If unknown state, start from 0 again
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
# STEP Execution (Skeleton)
#######################################

run_step() {
  local idx="$1"
  local step_id="${STEP_IDS[$idx]}"
  local step_name="${STEP_NAMES[$idx]}"
  RUN_STEP_STATUS="UNKNOWN"

  # Check if STEP should be executed
  # Generate step-specific description
  local step_description=""
  case "${step_id}" in
    "01_hw_detect")
      step_description="This step will detect hardware, configure NICs, and storage settings."
      ;;
    "02_hwe_kernel")
      step_description="This step will install Hardware Enablement (HWE) kernel for better hardware support."
      ;;
    "03_nic_ifupdown")
      step_description="This step will configure network interfaces using ifupdown (NAT mode)."
      ;;
    "04_kvm_libvirt")
      step_description="This step will install and configure KVM/libvirt for VM management."
      ;;
    "05_kernel_tuning")
      step_description="This step will configure kernel parameters, disable KSM, and optionally disable swap."
      ;;
    "06_libvirt_hooks")
      step_description="This step will install libvirt hooks for NAT/DNAT configuration and OOM monitoring."
      ;;
    "07_lvm_storage")
      step_description="This step will configure LVM storage for AIO and Sensor VMs."
      ;;
    "08_dp_download")
      step_description="This step will download AIO deployment script and image from ACPS."
      ;;
    "09_aio_deploy")
      step_description="This step will deploy the AIO VM."
      ;;
    "10_sensor_lv_download")
      step_description="This step will create sensor logical volume and download sensor image/script."
      ;;
    "11_sensor_deploy")
      step_description="This step will deploy the Sensor VM (mds)."
      ;;
    "12_sensor_passthrough")
      step_description="This step will configure PCI passthrough and CPU affinity for the AIO & Sensor VM."
      ;;
    "13_install_dp_cli")
      step_description="This step will install DP Appliance CLI package."
      ;;
    *)
      step_description="This step will perform the configured operations."
      ;;
  esac

  if ! whiptail_yesno "XDR AIO & Sensor Installer - ${step_id}" "${step_name}\n\n${step_description}\n\nDo you want to execute this step?"
  then
    # User cancellation is considered "normal flow" (not an error)
    log "[$(date '+%Y-%m-%d %H:%M:%S')] User canceled execution of STEP ${step_id} (${step_name})."
    RUN_STEP_STATUS="CANCELED"
    return 0   # Must end with 0 here so set -e doesn't trigger in main case.
  fi

  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${step_id} - ${step_name} ====="
  log "===== STEP START: ${step_id} - ${step_name} ====="

  local rc=0

  # Actual function call for each STEP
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
    "06_libvirt_hooks")
      step_06_libvirt_hooks || rc=$?
      ;;
    "07_lvm_storage")
      step_07_lvm_storage || rc=$?
      ;;
    "08_dp_download")
      step_08_dp_download || rc=$?
      ;;
    "09_aio_deploy")
      step_09_aio_deploy || rc=$?
      ;;
    "10_sensor_lv_download")
      step_10_sensor_lv_download || rc=$?
      ;;
    "11_sensor_deploy")
      step_11_sensor_deploy || rc=$?
      ;;
    "12_sensor_passthrough")
      step_12_sensor_passthrough || rc=$?
      ;;
    "13_install_dp_cli")
      step_13_install_dp_cli || rc=$?
      ;;	  
    *)
      log "ERROR: Undefined STEP ID: ${step_id}"
      rc=1
      ;;
  esac

  if [[ "${rc}" -eq 2 || "${rc}" -eq 20 ]]; then
    RUN_STEP_STATUS="CANCELED"
    log "===== STEP CANCELED: ${step_id} - ${step_name} ====="
    return 0
  fi

  if [[ "${rc}" -eq 0 ]]; then
    RUN_STEP_STATUS="DONE"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP DONE: ${step_id} - ${step_name} ====="
    log "===== STEP DONE: ${step_id} - ${step_name} ====="
    
    # State verification summary after STEP completion
    local verification_summary=""
    case "${step_id}" in
      "02_hwe_kernel")
        local hwe_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          # Check HWE package according to Ubuntu version (multiple methods)
          local ubuntu_version
          ubuntu_version=$(lsb_release -rs 2>/dev/null || echo "unknown")
          local expected_pkg=""
          
          case "${ubuntu_version}" in
            "20.04") expected_pkg="linux-generic-hwe-20.04" ;;
            "22.04") expected_pkg="linux-generic-hwe-22.04" ;;
            "24.04") expected_pkg="linux-generic-hwe-24.04" ;;
            *) expected_pkg="linux-generic" ;;
          esac
          
          if dpkg -l | grep -qE "^ii[[:space:]]+${expected_pkg}[[:space:]]"; then
            hwe_status="Installed (${expected_pkg})"
          elif dpkg -l | grep -qE "^ii[[:space:]]+linux-generic-hwe-"; then
            local hwe_pkg=$(dpkg -l | grep -E "^ii[[:space:]]+linux-generic-hwe-" | head -1 | awk '{print $2}')
            hwe_status="Installed (${hwe_pkg})"
          elif dpkg -l | grep -qE "^ii[[:space:]]+linux-image-generic-hwe-"; then
            local hwe_img=$(dpkg -l | grep -E "^ii[[:space:]]+linux-image-generic-hwe-" | head -1 | awk '{print $2}')
            hwe_status="Installed (${hwe_img})"
          elif dpkg -l | grep -qE "^ii[[:space:]]+linux-headers-generic-hwe-"; then
            local hwe_headers=$(dpkg -l | grep -E "^ii[[:space:]]+linux-headers-generic-hwe-" | head -1 | awk '{print $2}')
            hwe_status="Installed (${hwe_headers})"
          else
            hwe_status="Not detected"
          fi
        else
          hwe_status="DRY-RUN"
        fi
        verification_summary="HWE Kernel: ${hwe_status}"
        ;;
      "03_nic_ifupdown")
        local net_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if [[ -f /etc/network/interfaces ]] && grep -q "mgt" /etc/network/interfaces 2>/dev/null; then
            net_status="Configured (mgt interface found)"
          elif [[ -f /etc/udev/rules.d/99-custom-ifnames.rules ]]; then
            net_status="Configured (udev rules found)"
          else
            net_status="Configuration pending (reboot required)"
          fi
        else
          net_status="DRY-RUN"
        fi
        verification_summary="Network: ${net_status}"
        ;;
      "04_kvm_libvirt")
        local kvm_status="Unverified"
        local libvirt_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if command -v kvm-ok >/dev/null 2>&1 && kvm-ok 2>&1 | grep -q "KVM acceleration can be used"; then
            kvm_status="Available"
          else
            kvm_status="Not available"
          fi
          if systemctl is-active libvirtd >/dev/null 2>&1; then
            libvirt_status="Running"
          else
            libvirt_status="Stopped"
          fi
        else
          kvm_status="DRY-RUN"
          libvirt_status="DRY-RUN"
        fi
        verification_summary="KVM: ${kvm_status}, libvirtd: ${libvirt_status}"
        ;;
      "05_kernel_tuning")
        local tuning_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if grep -q "intel_iommu=on iommu=pt" /etc/default/grub 2>/dev/null && \
             grep -q "net.ipv4.ip_forward = 1" /etc/sysctl.conf 2>/dev/null; then
            tuning_status="Applied (reboot required)"
          elif grep -q "intel_iommu=on iommu=pt" /etc/default/grub 2>/dev/null || \
               grep -q "net.ipv4.ip_forward = 1" /etc/sysctl.conf 2>/dev/null; then
            tuning_status="Partially applied (reboot required)"
          else
            tuning_status="Pending (reboot required)"
          fi
        else
          tuning_status="DRY-RUN"
        fi
        verification_summary="Kernel tuning: ${tuning_status}"
        ;;
      "06_libvirt_hooks")
        local hooks_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if [[ -f /etc/libvirt/hooks/network ]] && [[ -f /etc/libvirt/hooks/qemu ]]; then
            hooks_status="Installed (network + qemu hooks)"
          elif [[ -f /etc/libvirt/hooks/network ]] || [[ -f /etc/libvirt/hooks/qemu ]]; then
            hooks_status="Partially installed"
          else
            hooks_status="Not installed"
          fi
        else
          hooks_status="DRY-RUN"
        fi
        verification_summary="Libvirt hooks: ${hooks_status}"
        ;;
      "07_lvm_storage")
        local lvm_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if vgs vg_aio >/dev/null 2>&1 && lvs ubuntu-vg/lv_aio_root >/dev/null 2>&1 && \
             mountpoint -q /stellar/aio 2>/dev/null; then
            lvm_status="Configured (VG/LV created, mounted)"
          elif vgs vg_aio >/dev/null 2>&1 || lvs ubuntu-vg/lv_aio_root >/dev/null 2>&1; then
            lvm_status="Partially configured"
          else
            lvm_status="Not configured"
          fi
        else
          lvm_status="DRY-RUN"
        fi
        verification_summary="LVM storage: ${lvm_status}"
        ;;
      "08_dp_download")
        local download_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          local verify_script="/stellar/aio/images/virt_deploy_uvp_centos.sh"
          local verify_image=""
          verify_image=$(compgen -G '/stellar/aio/images/aella-dataprocessor-*.qcow2' | head -n 1 || true)

          if validate_downloaded_shell_script "${verify_script}" && \
             [[ -n "${verify_image}" ]] && validate_qcow2_image "${verify_image}"; then
            download_status="Completed and validated (script + image)"
          elif [[ -s "${verify_script}" || -n "${verify_image}" ]]; then
            download_status="Partially downloaded or invalid"
          else
            download_status="Not downloaded"
          fi
        else
          download_status="DRY-RUN"
        fi
        verification_summary="AIO download: ${download_status}"
        ;;
      "09_aio_deploy")
        local aio_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if virsh dominfo aio >/dev/null 2>&1; then
            local aio_state=$(virsh domstate aio 2>/dev/null || echo "unknown")
            aio_status="VM created (${aio_state})"
          else
            aio_status="VM not found"
          fi
        else
          aio_status="DRY-RUN"
        fi
        verification_summary="AIO VM: ${aio_status}"
        ;;
      "10_sensor_lv_download")
        local sensor_lv_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          local verify_sensor_image="/var/lib/libvirt/images/mds/images/aella-modular-ds-${SENSOR_VERSION}.qcow2"
          if lvs ubuntu-vg/lv_sensor_root_mds >/dev/null 2>&1 && \
             mountpoint -q /var/lib/libvirt/images/mds 2>/dev/null && \
             validate_sensor_qcow2_candidate "${verify_sensor_image}" "${SENSOR_VERSION}"; then
            sensor_lv_status="Completed and validated (LV + mount + Sensor image)"
          elif lvs ubuntu-vg/lv_sensor_root_mds >/dev/null 2>&1 && \
               mountpoint -q /var/lib/libvirt/images/mds 2>/dev/null; then
            sensor_lv_status="LV created (image pending)"
          elif lvs ubuntu-vg/lv_sensor_root_mds >/dev/null 2>&1; then
            sensor_lv_status="LV created (mount pending)"
          else
            sensor_lv_status="Not configured"
          fi
        else
          sensor_lv_status="DRY-RUN"
        fi
        verification_summary="Sensor LV: ${sensor_lv_status}"
        ;;
      "11_sensor_deploy")
        local vm_verify="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if virsh dominfo mds >/dev/null 2>&1; then
            local state=$(virsh domstate mds 2>/dev/null || echo "unknown")
            vm_verify="VM created (${state})"
          else
            vm_verify="VM not found"
          fi
        else
          vm_verify="DRY-RUN"
        fi
        verification_summary="Sensor VM: ${vm_verify}"
        ;;
      "12_sensor_passthrough")
        local passthrough_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if virsh dominfo mds >/dev/null 2>&1; then
            local hostdev_count
            hostdev_count=$(virsh dumpxml mds 2>/dev/null | grep -c "<hostdev" 2>/dev/null || echo "0")
            # Remove all whitespace and convert to integer
            hostdev_count=$(echo "${hostdev_count}" | tr -d '[:space:]')
            # Ensure it's a valid integer, default to 0 if not
            if ! [[ "${hostdev_count}" =~ ^[0-9]+$ ]]; then
              hostdev_count="0"
            fi
            # Convert to integer for comparison
            hostdev_count=$((hostdev_count + 0))
            if [[ "${hostdev_count}" -gt 0 ]]; then
              passthrough_status="Configured (${hostdev_count} PCI device(s))"
            else
              passthrough_status="Not configured (no PCI devices)"
            fi
          else
            passthrough_status="VM not found"
          fi
        else
          passthrough_status="DRY-RUN"
        fi
        verification_summary="PCI passthrough: ${passthrough_status}"
        ;;
      "13_install_dp_cli")
        local cli_status="Unverified"
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          if [[ -x /usr/local/bin/aella_cli ]] && \
             [[ -d /opt/dp_cli_venv ]] && \
             /opt/dp_cli_venv/bin/python -c "import appliance_cli" >/dev/null 2>&1; then
            cli_status="Installed (venv + CLI)"
          elif [[ -x /usr/local/bin/aella_cli ]] || [[ -d /opt/dp_cli_venv ]]; then
            cli_status="Partially installed"
          else
            cli_status="Not installed"
          fi
        else
          cli_status="DRY-RUN"
        fi
        verification_summary="DP CLI: ${cli_status}"
        ;;
    esac
    
    if [[ -n "${verification_summary}" ]]; then
      log "Verification result: ${verification_summary}"
    fi
    
    save_state "${step_id}"

    ###############################################
    # Common Auto Reboot Processing
    ###############################################
	if [[ "${ENABLE_AUTO_REBOOT}" -eq 1 ]]; then
	      # AUTO_REBOOT_AFTER_STEP_ID Process to allow multiple STEP IDs separated by spaces
	      for reboot_step in ${AUTO_REBOOT_AFTER_STEP_ID}; do
	        if [[ "${step_id}" == "${reboot_step}" ]]; then
	          log "AUTO_REBOOT_AFTER_STEP_ID=${AUTO_REBOOT_AFTER_STEP_ID} (Current STEP=${step_id}) is included → performing auto reboot."

	          whiptail_msgbox "Auto Reboot" "STEP ${step_id} (${step_name}) has been completed successfully.\n\nThe system will automatically reboot." 12 70

	          if [[ "${DRY_RUN}" -eq 1 ]]; then
	            log "[DRY-RUN] Auto reboot will not be performed."
	            # If DRY_RUN, just exit here and let it go to return 0 below
	          else
	            log "[INFO] System reboot execution..."
	            reboot
	            # ★ In a session that called reboot, immediately exit the entire shell
	            exit 0
	          fi

	          # If reboot was processed in this STEP, no need to check other items anymore
	          break
	        fi
	      done
	    fi
  else
    RUN_STEP_STATUS="FAILED"
	    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP FAILED (rc=${rc}): ${step_id} - ${step_name} ====="
	    log "===== STEP FAILED (rc=${rc}): ${step_id} - ${step_name} ====="
    
    # On failure, guide to the log file location and suggest which step to re-run
    local log_info=""
    if [[ -f "${LOG_FILE}" ]]; then
      log_info="\n\nCheck the detailed log: tail -f ${LOG_FILE}"
    fi
    
    # Determine which step to re-run based on the failed step
    local rerun_step=""
    case "${step_id}" in
      "01_hw_detect")
        rerun_step="Please re-run STEP 01 to fix the configuration."
        ;;
      "02_hwe_kernel")
        rerun_step="Please re-run STEP 02 to complete kernel installation."
        ;;
      "03_nic_ifupdown")
        rerun_step="Please re-run STEP 03 to fix network configuration.\nIf network settings are missing, re-run STEP 01 first."
        ;;
      "04_kvm_libvirt")
        rerun_step="Please re-run STEP 04 to complete KVM/libvirt installation."
        ;;
      "05_kernel_tuning")
        rerun_step="Please re-run STEP 05 to complete kernel tuning."
        ;;
      "06_libvirt_hooks")
        rerun_step="Please re-run STEP 06 to complete libvirt hooks installation."
        ;;
      "07_lvm_storage")
        rerun_step="Please re-run STEP 01 to configure data disks (DATA_SSD_LIST),\nthen re-run STEP 07."
        ;;
      "08_dp_download")
        rerun_step="Please re-run STEP 08 to complete AIO image download.\nCheck ACPS credentials and network connectivity."
        ;;
      "09_aio_deploy")
        rerun_step="Please re-run STEP 09 to complete AIO VM deployment.\nEnsure STEP 07 and STEP 08 are completed first."
        ;;
      "10_sensor_lv_download")
        rerun_step="Please re-run STEP 10 to complete sensor LV creation and image download.\nEnsure STEP 01 is completed first."
        ;;
      "11_sensor_deploy")
        rerun_step="Please re-run STEP 11 to complete Sensor VM deployment.\nEnsure STEP 10 is completed first."
        ;;
      "12_sensor_passthrough")
        rerun_step="Please re-run STEP 12 to complete PCI passthrough configuration.\nEnsure STEP 01 (SPAN NIC selection) and STEP 11 are completed first."
        ;;
      "13_install_dp_cli")
        rerun_step="Please re-run STEP 13 to complete DP CLI installation."
        ;;
      *)
        rerun_step="Please check the log and re-run this STEP if necessary."
        ;;
    esac
    
    whiptail_msgbox "STEP Failed - ${step_id}" "An error occurred during execution of STEP ${step_id} (${step_name}).\n\n${rerun_step}\n\nThe installer can continue to run.${log_info}" 18 80
  fi

  # ★ run_step always exits with 0 so set -e doesn't trigger here
  return 0
  }


#######################################
# Hardware Detection Utility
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

# NIC identity helpers (PCI/MAC/resolve)


# Return the source PCI BDFs assigned to a libvirt VM as normalized
# domain:bus:slot.function values. Only <hostdev type='pci'><source> addresses
# are returned; guest-side PCI addresses are intentionally ignored.
list_vm_hostdev_pcis() {
  local vm_name="$1"
  [[ -n "${vm_name}" ]] || return 0
  command -v virsh >/dev/null 2>&1 || return 0
  virsh dominfo "${vm_name}" >/dev/null 2>&1 || return 0

  local in_hostdev=0
  local in_source=0
  local line domain bus slot function

  while IFS= read -r line; do
    if [[ "${line}" == *"<hostdev "* && "${line}" == *"type='pci'"* ]]; then
      in_hostdev=1
      in_source=0
    fi

    if [[ "${in_hostdev}" -eq 1 && "${line}" == *"<source"* ]]; then
      in_source=1
    fi

    if [[ "${in_hostdev}" -eq 1 && "${in_source}" -eq 1 && "${line}" == *"<address "* ]]; then
      domain=$(sed -n "s/.*domain=['\"]\\([^'\"]*\\)['\"].*/\\1/p" <<< "${line}")
      bus=$(sed -n "s/.*bus=['\"]\\([^'\"]*\\)['\"].*/\\1/p" <<< "${line}")
      slot=$(sed -n "s/.*slot=['\"]\\([^'\"]*\\)['\"].*/\\1/p" <<< "${line}")
      function=$(sed -n "s/.*function=['\"]\\([^'\"]*\\)['\"].*/\\1/p" <<< "${line}")

      domain="${domain#0x}"; domain="${domain#0X}"
      bus="${bus#0x}"; bus="${bus#0X}"
      slot="${slot#0x}"; slot="${slot#0X}"
      function="${function#0x}"; function="${function#0X}"

      if [[ "${domain}" =~ ^[0-9a-fA-F]+$ && "${bus}" =~ ^[0-9a-fA-F]+$ && \
            "${slot}" =~ ^[0-9a-fA-F]+$ && "${function}" =~ ^[0-9a-fA-F]+$ ]]; then
        printf '%04x:%02x:%02x.%x\n' \
          "$((16#${domain}))" "$((16#${bus}))" "$((16#${slot}))" "$((16#${function}))"
      fi
    fi

    if [[ "${line}" == *"</source>"* ]]; then
      in_source=0
    fi
    if [[ "${line}" == *"</hostdev>"* ]]; then
      in_hostdev=0
      in_source=0
    fi
  done < <(virsh dumpxml "${vm_name}" --inactive 2>/dev/null || true)
}

# Enumerate all Ethernet-class PCI functions that still exist on the KVM host,
# including functions currently bound to vfio-pci and therefore absent from
# /sys/class/net.
list_host_ethernet_pcis() {
  local dev_path class_value
  for dev_path in /sys/bus/pci/devices/*; do
    [[ -r "${dev_path}/class" ]] || continue
    class_value=$(cat "${dev_path}/class" 2>/dev/null || true)
    [[ "${class_value,,}" == 0x0200* ]] || continue
    basename "${dev_path}"
  done | sort -u
}

step01_get_pci_ifaces() {
  local pci
  pci=$(normalize_pci "$1")
  [[ -d "/sys/bus/pci/devices/${pci}/net" ]] || return 0
  find "/sys/bus/pci/devices/${pci}/net" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sort -u
}

step01_get_pci_driver() {
  local pci driver_path
  pci=$(normalize_pci "$1")
  driver_path=$(readlink -f "/sys/bus/pci/devices/${pci}/driver" 2>/dev/null || true)
  [[ -n "${driver_path}" ]] && basename "${driver_path}"
}

step01_get_pci_description() {
  local pci desc vendor device
  pci=$(normalize_pci "$1")
  if command -v lspci >/dev/null 2>&1; then
    desc=$(lspci -Dnn -s "${pci}" 2>/dev/null | head -n 1 | cut -d' ' -f2-)
  fi
  if [[ -z "${desc:-}" ]]; then
    vendor=$(cat "/sys/bus/pci/devices/${pci}/vendor" 2>/dev/null || echo "unknown")
    device=$(cat "/sys/bus/pci/devices/${pci}/device" 2>/dev/null || echo "unknown")
    desc="vendor=${vendor}, device=${device}"
  fi
  echo "${desc}"
}


# STEP 01 menu-only helpers. These keep long NIC/PCI descriptions inside the
# whiptail border without changing selected values or deployment logic.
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

step01_compact_candidate_state() {
  case "$1" in
    "attached-to-mds, stored") echo "mds+stored" ;;
    "attached-to-mds")         echo "mds" ;;
    "stored, not-visible")     echo "stored" ;;
    "host-pci, vfio-bound")   echo "host+vfio" ;;
    "host-visible")            echo "host" ;;
    "host-pci")                echo "host-pci" ;;
    *)                           echo "$1" ;;
  esac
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

normalize_mac() {
  local mac="$1"
  [[ -z "$mac" ]] && { echo ""; return 0; }
  echo "$mac" | tr '[:upper:]' '[:lower:]' | tr -d ' ' | sed 's/-/:/g'
}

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

find_if_by_pci() {
  local pci="$1"
  [[ -z "$pci" ]] && { echo ""; return 0; }
  pci="$(normalize_pci "$pci")"
  local iface name iface_pci
  for iface in /sys/class/net/*; do
    name="$(basename "$iface")"
    [[ "$name" =~ ^(lo|virbr|vnet|tap|docker|br-|ovs) ]] && continue
    iface_pci="$(get_if_pci "$name")"
    if [[ "$iface_pci" == "$pci" ]]; then
      echo "$name"
      return 0
    fi
  done
  echo ""
}

find_if_by_mac() {
  local mac="$1"
  [[ -z "$mac" ]] && { echo ""; return 0; }
  mac="$(normalize_mac "$mac")"
  local iface name iface_mac
  for iface in /sys/class/net/*; do
    name="$(basename "$iface")"
    [[ "$name" =~ ^(lo|virbr|vnet|tap|docker|br-|ovs) ]] && continue
    iface_mac="$(get_if_mac "$name")"
    if [[ "$iface_mac" == "$mac" ]]; then
      echo "$name"
      return 0
    fi
  done
  echo ""
}

resolve_ifname_by_identity() {
  local pci="$1"
  local mac="$2"
  if [[ -n "$pci" ]]; then pci="$(normalize_pci "$pci")"; fi
  if [[ -n "$mac" ]]; then mac="$(normalize_mac "$mac")"; fi
  if [[ -n "$pci" ]]; then
    local found_by_pci
    found_by_pci="$(find_if_by_pci "$pci")"
    if [[ -n "$found_by_pci" ]]; then
      echo "$found_by_pci"
      return 0
    fi
  fi
  if [[ -n "$mac" ]]; then
    local found_by_mac
    found_by_mac="$(find_if_by_mac "$mac")"
    if [[ -n "$found_by_mac" ]]; then
      echo "$found_by_mac"
      return 0
    fi
  fi
  echo ""
}

get_effective_nic() {
  local nic_type="$1"
  local effective_var="" pci_var="" mac_var="" fallback_var=""
  case "$nic_type" in
    HOST)
      effective_var="HOST_NIC_EFFECTIVE"
      pci_var="HOST_NIC_PCI"
      mac_var="HOST_NIC_MAC"
      fallback_var="HOST_NIC"
      ;;
    HOST_ACCESS)
      effective_var="HOST_ACCESS_NIC_EFFECTIVE"
      pci_var="HOST_ACCESS_NIC_PCI"
      mac_var="HOST_ACCESS_NIC_MAC"
      fallback_var="HOST_ACCESS_NIC"
      ;;
    *)
      echo ""
      return 1
      ;;
  esac
  local effective_name="${!effective_var:-}"
  if [[ -n "$effective_name" ]] && ip link show "$effective_name" >/dev/null 2>&1; then
    echo "$effective_name"
    return 0
  fi
  local pci_val="${!pci_var:-}"
  local mac_val="${!mac_var:-}"
  if [[ -n "$pci_val" || -n "$mac_val" ]]; then
    local resolved
    resolved="$(resolve_ifname_by_identity "$pci_val" "$mac_val")"
    if [[ -n "$resolved" ]]; then
      echo "$resolved"
      return 0
    fi
  fi
  local fallback_name="${!fallback_var:-}"
  if [[ -n "$fallback_name" ]] && ip link show "$fallback_name" >/dev/null 2>&1; then
    echo "$fallback_name"
    return 0
  fi
  echo ""
  return 1
}

#######################################
# Implementation for Each STEP
#######################################

step_01_hw_detect() {
  local STEP_ID="01_hw_detect"
  local STEP_NAME="01. Hardware / NIC / SPAN NIC Selection"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 01] Hardware / NIC / SPAN NIC Selection"
  log "[STEP 01] This step will configure hardware, NICs, and storage settings."

  # Load latest configuration (so script doesn't die even if not present)
  if type load_config >/dev/null 2>&1; then
    load_config
  fi

  # Set default values to prevent set -u (empty string if not defined)
  : "${HOST_NIC:=}"
  : "${DATA_NIC:=}"

  : "${SPAN_NICS:=}"                 # Total SPAN NIC (summary/compatible)
  : "${SPAN_NICS_MDS:=}"             # SPAN NIC for mds

  : "${SENSOR_VCPUS:=}"
  : "${SENSOR_MEMORY_MB:=}"

  : "${SENSOR_SPAN_VF_PCIS:=}"       # Legacy combined
  : "${SENSOR_SPAN_VF_PCIS_MDS:=}"   # PCI list for mds

  : "${SPAN_ATTACH_MODE:=pci}"  # Force PCI passthrough only (no bridge mode)  
  : "${SENSOR_NET_MODE:=nat}"  # Force NAT mode only
  
  # Determine network mode (force NAT)
  local net_mode="nat"
  SENSOR_NET_MODE="nat"
  log "[STEP 01] Sensor network mode: ${net_mode} (NAT only)"

  ########################
  # 0) Whether to reuse existing values (NAT mode only)
  ########################
  local can_reuse_config=0
  local reuse_message=""
  
  # Load storage configuration values
  : "${LV_LOCATION:=}"
  : "${LV_SIZE_GB:=}"
  : "${DATA_SSD_LIST:=}"
  
  # NAT mode only
  if [[ -n "${HOST_NIC}" && -n "${SPAN_NICS}" && -n "${SENSOR_SPAN_VF_PCIS}" && -n "${LV_LOCATION}" && -n "${DATA_SSD_LIST}" ]]; then
      can_reuse_config=1
      local span_mode_label="PF PCI (Passthrough)"
    reuse_message="The following values are already set:\n\n- Network mode: ${net_mode} (NAT only)\n- NAT uplink NIC: ${HOST_NIC}\n- SPAN NICs: ${SPAN_NICS}\n- SPAN attachment mode: ${SPAN_ATTACH_MODE}\n- SPAN ${span_mode_label}: ${SENSOR_SPAN_VF_PCIS}\n- LV location: ${LV_LOCATION}\n- Data disks: ${DATA_SSD_LIST}"
  fi
  
  if [[ "${can_reuse_config}" -eq 1 ]]; then
    if whiptail_yesno "STEP 01 - Reuse Existing Selection" "${reuse_message}\n\nDo you want to reuse these values as-is and skip STEP 01?\n\n(If you select No, you will select again.)" 20 80
    then
      log "User decided to reuse existing STEP 01 selection values. (STEP 01 skipped)"

      # Also ensure it's reflected in the config file when reusing
      save_config_var "HOST_NIC"      "${HOST_NIC}"
      save_config_var "DATA_NIC"       "${DATA_NIC}"
      save_config_var "SPAN_NICS"     "${SPAN_NICS}"
      save_config_var "SENSOR_SPAN_VF_PCIS" "${SENSOR_SPAN_VF_PCIS}"
      save_config_var "SPAN_ATTACH_MODE" "${SPAN_ATTACH_MODE}"
      save_config_var "LV_LOCATION" "${LV_LOCATION}"
      save_config_var "LV_SIZE_GB" "${LV_SIZE_GB}"

      # Reuse is 'success + nothing more to do in this step', so return 0 normally
      return 0
    fi
  fi

  ########################
  # 1) Sensor VM Count Configuration
  ########################
  SENSOR_VM_COUNT=1
  save_config_var "SENSOR_VM_COUNT" "${SENSOR_VM_COUNT}"

  ########################
  # 2) LV Location Configuration (Sensor only)
  ########################
  # LV location set to ubuntu-vg (OpenXDR method)
  local lv_location="ubuntu-vg"
  log "[STEP 01] LV location Auto configured: ${lv_location} (Existing ubuntu-vg Available space Use)"

  LV_LOCATION="${lv_location}"
  save_config_var "LV_LOCATION" "${LV_LOCATION}"

  ########################
  # 3) NIC Candidate Query and Selection
  ########################
  local nics nic_list nic name idx

  # STEP 01 link scan: temp admin UP + ethtool detection + cleanup
  step01_prepare_link_scan || log "[STEP 01] Link scan completed with warnings (continuing)"

  # list_nic_candidates defense so script doesn't die even if it fails due to set -e
  nics="$(list_nic_candidates || true)"

  if [[ -z "${nics}" ]]; then
    whiptail_msgbox "STEP 01 - NIC Detection Failed" "Could not find available NICs.\n\nPlease check ip link results and modify the script." 12 70
    log "No NIC candidates. Need to check ip link results."
    return 1
  fi

  nic_list=()
  idx=0
  while IFS= read -r name; do
    # IP information assigned to each NIC + ethtool Speed/Duplex Display
    local ipinfo speed duplex et_out link_state
    local nic_pci nic_driver nic_pci_desc

    # Keep the menu readable by showing IPv4 here. Stable PCI/driver/model
    # information is included in the same description.
    ipinfo=$(ip -o -4 addr show dev "${name}" 2>/dev/null | awk '{print $4}' | paste -sd "," -)
    [[ -z "${ipinfo}" ]] && ipinfo="(no IPv4)"

    # default value
    speed="Unknown"
    duplex="Unknown"
    link_state="${STEP01_LINK_STATE[${name}]:-unknown}"

    # ethtoolas  Speed / Duplex Get
    if command -v ethtool >/dev/null 2>&1; then
      # set -e protection: ethtool so script doesn't die even if it fails || true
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

    # Display-only enhancement for NAT-uplink and host-access menus.
    nic_list+=("${name}" "link=${link_state}, speed=${speed}, duplex=${duplex}, ip=${ipinfo}, pci=${nic_pci:-unknown}, driver=${nic_driver}, ${nic_pci_desc}")
    ((idx++))
  done <<< "${nics}"

  ########################
  # 4-1) Select NAT uplink NIC (mgt, NAT mode only)
  ########################
  if [[ "${net_mode}" == "nat" ]]; then
    log "[STEP 01] NAT Mode - NAT uplink NIC selection (select one)"
    
    local nat_nic
    local nat_menu_items=()
    local nat_description_width
    # STEP 01-only wide dialog; descriptions are clipped to its actual width.
    menu_dims=$(step01_calc_wide_menu_size $((${#nic_list[@]} / 2)) 110 10 160)
    read -r menu_height menu_width menu_list_height <<< "${menu_dims}"
    nat_description_width=$((menu_width - 28))
    (( nat_description_width < 12 )) && nat_description_width=12
    step01_copy_menu_with_clipped_descriptions nic_list nat_menu_items 2 "${nat_description_width}"
    
    # Center-align menu message
    menu_msg=$(center_menu_message "Select NAT network uplink NIC.\nThis NIC will be renamed to 'mgt' and used for external connections.\nDo NOT select the hostmgmt NIC here.\nSensor VM will be connected to virbr0 NAT bridge.\nCurrent setting: ${HOST_NIC:-<None>}" "${menu_height}")
    
    nat_nic=$(whiptail --title "STEP 01 - NAT uplink NIC Selection (NAT Mode)" \
                      --menu "${menu_msg}" \
                      "${menu_height}" "${menu_width}" "${menu_list_height}" \
                      "${nat_menu_items[@]}" \
                      3>&1 1>&2 2>&3) || {
      log "User canceled NAT uplink NIC selection."
      return 2
    }

    log "Selected NAT uplink NIC: ${nat_nic}"
    HOST_NIC="${nat_nic}"  # HOST_NIC stores NAT uplink NIC
    DATA_NIC=""  # DATA NIC is not used in NAT mode
    save_config_var "HOST_NIC" "${HOST_NIC}"
    save_config_var "DATA_NIC" "${DATA_NIC}"
    save_config_var "HOST_NIC_PCI" "$(get_if_pci "${nat_nic}")"
    save_config_var "HOST_NIC_MAC" "$(get_if_mac "${nat_nic}")"
    save_config_var "SENSOR_NET_MODE" "${net_mode}"
  else
    log "ERROR: Network mode must be NAT. Current: ${net_mode}"
    whiptail_msgbox "Configuration Error" "Network mode must be NAT.\n\nCurrent mode: ${net_mode}"
    return 1
  fi

  ########################
  # 4-2) Select HOST access NIC (direct KVM host access, 192.168.0.100/24)
  ########################
  log "[STEP 01] Host access NIC selection (for direct KVM host access)"
  
  # Get available NICs (exclude NAT uplink)
  # nic_list format: [NIC_name, description, NIC_name, description, ...]
  local available_nics=()
  local i
  for ((i=0; i<${#nic_list[@]}; i+=2)); do
    local nic_name="${nic_list[i]}"
    local nic_desc="${nic_list[i+1]}"
    if [[ "${nic_name}" != "${HOST_NIC}" ]]; then
      available_nics+=("${nic_name}" "${nic_desc}")
    fi
  done
  
  if [[ ${#available_nics[@]} -eq 0 ]]; then
    log "[STEP 01] No available NICs for host access (all NICs are already used). Skipping host access NIC selection."
    HOST_ACCESS_NIC=""
  else
    local host_access_menu_items=()
    local host_access_description_width
    # Use the same detailed, bounded display as the NAT-uplink menu.
    menu_dims=$(step01_calc_wide_menu_size $((${#available_nics[@]} / 2)) 110 10 160)
    read -r menu_height menu_width menu_list_height <<< "${menu_dims}"
    host_access_description_width=$((menu_width - 28))
    (( host_access_description_width < 12 )) && host_access_description_width=12
    step01_copy_menu_with_clipped_descriptions available_nics host_access_menu_items 2 "${host_access_description_width}"
    
    # Center-align menu message
    local msg_content="Select NIC for direct access (hostmgmt) to the KVM host only.\nThis is NOT the mgt NIC. It is used for host access (no VM NAT).\nIt will be configured as 192.168.0.100/24 without gateway.\n\nCurrent setting: ${HOST_ACCESS_NIC:-<none>}\n"
    local centered_msg
    centered_msg=$(center_menu_message "${msg_content}" "${menu_height}")
    
    local host_access_nic
    host_access_nic=$(whiptail --title "STEP 01 - Select Host Access NIC" \
                      --menu "${centered_msg}" \
                      "${menu_height}" "${menu_width}" "${menu_list_height}" \
                      "${host_access_menu_items[@]}" \
                      3>&1 1>&2 2>&3) || {
      log "User canceled HOST_ACCESS_NIC selection."
      HOST_ACCESS_NIC=""
    }
    
    if [[ -n "${host_access_nic}" ]]; then
      # Remove quotes from whiptail output
      host_access_nic=$(echo "${host_access_nic}" | tr -d '"')
      log "Selected HOST_ACCESS_NIC: ${host_access_nic}"
      HOST_ACCESS_NIC="${host_access_nic}"
      save_config_var "HOST_ACCESS_NIC" "${HOST_ACCESS_NIC}"
      save_config_var "HOST_ACCESS_NIC_PCI" "$(get_if_pci "${host_access_nic}")"
      save_config_var "HOST_ACCESS_NIC_MAC" "$(get_if_mac "${host_access_nic}")"
    else
      HOST_ACCESS_NIC=""
      save_config_var "HOST_ACCESS_NIC" "${HOST_ACCESS_NIC}"
    fi
  fi

  ########################
  # 4-3) SPAN NIC Selection (Multiple selection)
  #
  # Candidate sources are merged without changing the rest of STEP 01:
  #   1) NICs currently visible in /sys/class/net
  #   2) Previously saved SPAN NIC names/PCI BDFs
  #   3) PCI hostdevs currently assigned to the mds VM XML
  #   4) Host Ethernet PCI functions, including vfio-pci-bound devices
  ########################
  local span_nic_list=()
  local stored_span_names="${SPAN_NICS_MDS:-${SPAN_NICS:-}}"
  local stored_span_pcis="${SENSOR_SPAN_VF_PCIS_MDS:-${SENSOR_SPAN_VF_PCIS:-}}"
  local host_nic_pci="${HOST_NIC_PCI:-}"
  local host_access_pci="${HOST_ACCESS_NIC_PCI:-}"
  local attached_pci=""
  local stored_name="" stored_pci="" pci_addr="" pci_desc="" pci_driver="" pci_ifaces=""
  local candidate_tag="" candidate_state="" flag="OFF"
  local array_index=0

  [[ -z "${host_nic_pci}" ]] && host_nic_pci="$(get_if_pci "${HOST_NIC}")"
  [[ -z "${host_access_pci}" && -n "${HOST_ACCESS_NIC:-}" ]] && host_access_pci="$(get_if_pci "${HOST_ACCESS_NIC}")"
  [[ -n "${host_nic_pci}" ]] && host_nic_pci="$(normalize_pci "${host_nic_pci}")"
  [[ -n "${host_access_pci}" ]] && host_access_pci="$(normalize_pci "${host_access_pci}")"

  declare -A span_candidate_pci=()
  declare -A span_candidate_seen_tag=()
  declare -A span_candidate_seen_pci=()
  declare -A span_stored_name_set=()
  declare -A span_stored_pci_set=()
  declare -A span_stored_pci_name=()
  declare -A span_attached_pci_set=()

  local stored_name_array=()
  local stored_pci_array=()
  read -r -a stored_name_array <<< "${stored_span_names}"
  read -r -a stored_pci_array <<< "${stored_span_pcis}"

  for stored_name in "${stored_name_array[@]}"; do
    [[ -n "${stored_name}" ]] && span_stored_name_set["${stored_name}"]=1
  done

  for array_index in "${!stored_pci_array[@]}"; do
    stored_pci="$(normalize_pci "${stored_pci_array[${array_index}]}")"
    stored_pci="${stored_pci,,}"
    [[ "${stored_pci}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]$ ]] || continue
    span_stored_pci_set["${stored_pci}"]=1
    stored_name="${stored_name_array[${array_index}]:-}"
    [[ -n "${stored_name}" ]] && span_stored_pci_name["${stored_pci}"]="${stored_name}"
  done

  while IFS= read -r attached_pci; do
    [[ -n "${attached_pci}" ]] || continue
    attached_pci="$(normalize_pci "${attached_pci}")"
    attached_pci="${attached_pci,,}"
    [[ "${attached_pci}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]$ ]] || continue
    span_attached_pci_set["${attached_pci}"]=1
  done < <(list_vm_hostdev_pcis mds | sort -u)

  # First preserve the existing user experience for host-visible NICs, while
  # adding stable PCI/vendor/driver information to each description.
  while IFS= read -r name; do
    if [[ "${name}" == "${HOST_NIC}" || "${name}" == "${HOST_ACCESS_NIC}" ]]; then
      continue
    fi

    pci_addr="$(get_if_pci "${name}")"
    [[ -n "${pci_addr}" ]] && pci_addr="$(normalize_pci "${pci_addr}")"
    pci_addr="${pci_addr,,}"

    if [[ -n "${pci_addr}" && ( "${pci_addr}" == "${host_nic_pci,,}" || "${pci_addr}" == "${host_access_pci,,}" ) ]]; then
      continue
    fi

    local ipinfo speed duplex et_out link_state
    ipinfo=$(ip -o addr show dev "${name}" 2>/dev/null | awk '{print $4}' | paste -sd "," -)
    [[ -z "${ipinfo}" ]] && ipinfo="(no ip)"
    speed="Unknown"
    duplex="Unknown"
    link_state="${STEP01_LINK_STATE[${name}]:-unknown}"

    if command -v ethtool >/dev/null 2>&1; then
      et_out=$(ethtool "${name}" 2>/dev/null || true)
      tmp_speed=$(printf '%s\n' "${et_out}" | awk -F': ' '/Speed:/ {print $2; exit}')
      [[ -n "${tmp_speed}" ]] && speed="${tmp_speed}"
      tmp_duplex=$(printf '%s\n' "${et_out}" | awk -F': ' '/Duplex:/ {print $2; exit}')
      [[ -n "${tmp_duplex}" ]] && duplex="${tmp_duplex}"
    fi

    pci_desc="$(step01_get_compact_pci_description "${pci_addr}")"
    pci_driver="$(step01_get_pci_driver "${pci_addr}")"
    [[ -z "${pci_driver}" ]] && pci_driver="none"
    candidate_state="host-visible"
    [[ -n "${span_attached_pci_set[${pci_addr}]:-}" ]] && candidate_state="attached-to-mds"

    flag="OFF"
    if [[ -n "${span_stored_name_set[${name}]:-}" || -n "${span_stored_pci_set[${pci_addr}]:-}" || \
          -n "${span_attached_pci_set[${pci_addr}]:-}" ]]; then
      flag="ON"
    fi

    span_nic_list+=("${name}" "state=$(step01_compact_candidate_state "${candidate_state}"), pci=${pci_addr:-unknown}, driver=${pci_driver}, ${pci_desc}, link=${link_state}/${speed}/${duplex}, ip=${ipinfo}" "${flag}")
    span_candidate_pci["${name}"]="${pci_addr}"
    span_candidate_seen_tag["${name}"]=1
    [[ -n "${pci_addr}" ]] && span_candidate_seen_pci["${pci_addr}"]=1
  done <<< "${nics}"

  # Merge saved PCI BDFs, active mds hostdevs, and every Ethernet-class host
  # PCI function. This is what keeps passthrough NICs selectable even though
  # vfio-pci removes their netdev names from /sys/class/net.
  local merged_pci_candidates=""
  merged_pci_candidates=$(printf '%s\n%s\n%s\n' \
    "${stored_span_pcis}" \
    "$(list_vm_hostdev_pcis mds 2>/dev/null || true)" \
    "$(list_host_ethernet_pcis 2>/dev/null || true)" \
    | tr ' ' '\n' | sed '/^[[:space:]]*$/d' | while IFS= read -r pci_addr; do normalize_pci "${pci_addr}"; done | tr '[:upper:]' '[:lower:]' | sort -u)

  while IFS= read -r pci_addr; do
    [[ -n "${pci_addr}" ]] || continue
    [[ "${pci_addr}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]$ ]] || continue
    [[ "${pci_addr}" == "${host_nic_pci,,}" || "${pci_addr}" == "${host_access_pci,,}" ]] && continue
    [[ -n "${span_candidate_seen_pci[${pci_addr}]:-}" ]] && continue
    [[ -e "/sys/bus/pci/devices/${pci_addr}" ]] || {
      log "[STEP 01] Ignoring saved/VM PCI that no longer exists on host: ${pci_addr}"
      continue
    }

    stored_name="${span_stored_pci_name[${pci_addr}]:-}"
    pci_ifaces="$(step01_get_pci_ifaces "${pci_addr}" | paste -sd ',' -)"
    if [[ -n "${stored_name}" && -z "${span_candidate_seen_tag[${stored_name}]:-}" ]]; then
      candidate_tag="${stored_name}"
    elif [[ -n "${pci_ifaces}" ]]; then
      candidate_tag="${pci_ifaces%%,*}"
      if [[ -n "${span_candidate_seen_tag[${candidate_tag}]:-}" ]]; then
        candidate_tag="pci:${pci_addr}"
      fi
    else
      candidate_tag="pci:${pci_addr}"
    fi

    pci_desc="$(step01_get_compact_pci_description "${pci_addr}")"
    pci_driver="$(step01_get_pci_driver "${pci_addr}")"
    [[ -z "${pci_driver}" ]] && pci_driver="none"
    [[ -z "${pci_ifaces}" ]] && pci_ifaces="not-visible"

    candidate_state="host-pci"
    if [[ -n "${span_attached_pci_set[${pci_addr}]:-}" && -n "${span_stored_pci_set[${pci_addr}]:-}" ]]; then
      candidate_state="attached-to-mds, stored"
    elif [[ -n "${span_attached_pci_set[${pci_addr}]:-}" ]]; then
      candidate_state="attached-to-mds"
    elif [[ -n "${span_stored_pci_set[${pci_addr}]:-}" ]]; then
      candidate_state="stored, not-visible"
    elif [[ "${pci_driver}" == "vfio-pci" ]]; then
      candidate_state="host-pci, vfio-bound"
    fi

    flag="OFF"
    if [[ -n "${span_attached_pci_set[${pci_addr}]:-}" || -n "${span_stored_pci_set[${pci_addr}]:-}" ]]; then
      flag="ON"
    fi

    span_nic_list+=("${candidate_tag}" "state=$(step01_compact_candidate_state "${candidate_state}"), pci=${pci_addr}, if=${pci_ifaces}, driver=${pci_driver}, ${pci_desc}" "${flag}")
    span_candidate_pci["${candidate_tag}"]="${pci_addr}"
    span_candidate_seen_tag["${candidate_tag}"]=1
    span_candidate_seen_pci["${pci_addr}"]=1
    log "[STEP 01] Added SPAN candidate: tag=${candidate_tag}, pci=${pci_addr}, state=${candidate_state}"
  done <<< "${merged_pci_candidates}"

  if [[ ${#span_nic_list[@]} -eq 0 ]]; then
    whiptail_msgbox "STEP 01 - SPAN NIC Detection Failed" "No SPAN-capable Ethernet PCI candidates were found.\n\nCheck lspci, VM XML, and the saved installer configuration." 13 80
    log "[STEP 01] No SPAN NIC candidates after merging host NICs, saved configuration, and mds XML."
    return 1
  fi

  local selected_span_nics
  local span_menu_items=()
  local span_description_width
  menu_dims=$(step01_calc_wide_menu_size $((${#span_nic_list[@]} / 3)) 120 10 170)
  read -r menu_height menu_width menu_list_height <<< "${menu_dims}"
  # Reserve room for checkbox, tag, spacing, and borders. Long model strings
  # end with an ellipsis instead of being drawn outside the dialog border.
  span_description_width=$((menu_width - 34))
  (( span_description_width < 12 )) && span_description_width=12
  step01_copy_menu_with_clipped_descriptions span_nic_list span_menu_items 3 "${span_description_width}"
  menu_msg=$(center_menu_message "Select NICs for sensor SPAN traffic collection.\nCandidates include host-visible NICs, saved selections, mds passthrough devices, and host Ethernet PCI devices.\n(At least 1 selection required)\n\nCurrent selection: ${SPAN_NICS:-<None>}" "${menu_height}")

  selected_span_nics=$(whiptail --title "STEP 01 - SPAN NIC Selection" \
                                --checklist "${menu_msg}" \
                                "${menu_height}" "${menu_width}" "${menu_list_height}" \
                                "${span_menu_items[@]}" \
                                3>&1 1>&2 2>&3) || {
    log "User canceled SPAN NIC selection."
    return 2
  }

  selected_span_nics=$(echo "${selected_span_nics}" | tr -d '"')
  if [[ -z "${selected_span_nics}" ]]; then
    whiptail_msgbox "SPAN NIC Selection Required" "No SPAN NIC was selected.\n\nSelect at least one SPAN NIC or passthrough PCI device." 11 75
    log "SPAN NIC selection is required but none was selected."
    return 1
  fi

  log "Selected SPAN NICs(All): ${selected_span_nics}"
  SPAN_NICS="${selected_span_nics}"
  save_config_var "SPAN_NICS" "${SPAN_NICS}"

  SPAN_NICS_MDS="${SPAN_NICS}"
  save_config_var "SPAN_NICS_MDS" "${SPAN_NICS_MDS}"
  log "SPAN NIC(mds): ${SPAN_NICS_MDS}"

  ########################
  # 6) SPAN NIC PF PCI Address Collection (PCI passthrough specific)
  ########################
  log "[STEP 01] SR-IOV based VF creation is not used (PF PCI direct assignment mode)."
  log "[STEP 01] Collecting selected SPAN PF PCI addresses from the merged candidate map."

  local span_pci_list_mds=""
  declare -A selected_pci_seen=()

  if [[ "${SPAN_ATTACH_MODE}" == "pci" ]]; then
    for nic in ${SPAN_NICS_MDS}; do
      pci_addr="${span_candidate_pci[${nic}]:-}"
      [[ -z "${pci_addr}" ]] && pci_addr="$(get_if_pci "${nic}")"
      [[ -n "${pci_addr}" ]] && pci_addr="$(normalize_pci "${pci_addr}")"
      pci_addr="${pci_addr,,}"

      if [[ ! "${pci_addr}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]$ ]]; then
        log "WARNING: ${nic} PCI address could not be resolved from the merged SPAN candidate map."
        continue
      fi
      if [[ -n "${selected_pci_seen[${pci_addr}]:-}" ]]; then
        continue
      fi

      selected_pci_seen["${pci_addr}"]=1
      span_pci_list_mds="${span_pci_list_mds} ${pci_addr}"
      log "[STEP 01] ${nic} (mds SPAN NIC) -> Physical PCI: ${pci_addr}"
    done
  fi

  if [[ -z "${span_pci_list_mds# }" ]]; then
    whiptail_msgbox "STEP 01 - SPAN PCI Resolution Failed" "The selected SPAN entries could not be resolved to any physical PCI BDF.\n\nNo configuration was saved. Check the host PCI devices and mds VM XML." 14 85
    log "[STEP 01] ERROR: Selected SPAN entries resolved to an empty PCI list."
    return 1
  fi

  SPAN_ATTACH_MODE="pci"

  SENSOR_SPAN_VF_PCIS_MDS="${span_pci_list_mds# }"
  save_config_var "SENSOR_SPAN_VF_PCIS_MDS" "${SENSOR_SPAN_VF_PCIS_MDS}"
  log "mds SPAN NIC PCI List: ${SENSOR_SPAN_VF_PCIS_MDS}"

  SENSOR_SPAN_VF_PCIS="${SENSOR_SPAN_VF_PCIS_MDS}"
  save_config_var "SENSOR_SPAN_VF_PCIS" "${SENSOR_SPAN_VF_PCIS}"

  SPAN_NIC_LIST="${SPAN_NICS}"
  save_config_var "SPAN_NIC_LIST" "${SPAN_NIC_LIST}"
  save_config_var "SPAN_ATTACH_MODE" "${SPAN_ATTACH_MODE}"
  log "SPAN NIC list saved: ${SPAN_NIC_LIST}"
  log "SPAN attachment mode: ${SPAN_ATTACH_MODE}"

  ########################
  # 7) Select data disks for LVM (AIO storage)
  ########################
  log "[STEP 01] Select data disks for LVM storage (AIO)"

  # Initialize variables
  local root_info="OS Disk: detection failed (needs check)"
  local disk_list=()
  local all_disks

  # List all physical disks (exclude loop, ram; include only type disk)
  all_disks=$(lsblk -d -b -n -o NAME,SIZE,TYPE,RM,RO | awk '$3=="disk" && $4==0 && $5==0 && $2>0 {print $1}')

  if [[ -z "${all_disks}" ]]; then
    whiptail_msgbox "STEP 01 - Disk detection failed" "No physical disks found.\nCheck lsblk output." 12 70
    return 1
  fi

  # Iterate over disks
  local d_name d_size d_model
  while read -r d_name; do
    d_size=$(lsblk -dn -o SIZE "/dev/${d_name}" | awk 'NF {print $1; exit}')
    d_model=$(lsblk -dn -o MODEL "/dev/${d_name}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    # Check if any child of the disk is mounted at /, /boot, or /boot/efi
    # Using lsblk -r (raw) to inspect all children mountpoints
    if lsblk "/dev/${d_name}" -r -o MOUNTPOINT | grep -qE "^(/|/boot|/boot/efi)$"; then
      # OS disk found -> omit from list; keep for notice
      root_info="OS Disk: ${d_name} (${d_size}) ${d_model} -> Ubuntu Linux (excluded)"
    else
      # Data disk candidate -> add to checklist
      local flag="OFF"
      for selected in ${DATA_SSD_LIST:-}; do
        if [[ "${selected}" == "${d_name}" ]]; then
          flag="ON"
          break
        fi
      done
      disk_list+=("${d_name}" "${d_size}_${d_model}" "${flag}")
    fi
  done <<< "${all_disks}"

  # If no data disk candidates
  if [[ ${#disk_list[@]} -eq 0 ]]; then
    whiptail_msgbox "Warning" "No additional disks available for data.\n\nDetected OS disk:\n${root_info}" 12 70
    return 1
  fi

  # Build guidance message
  local msg_guide="Select disks for LVM/ES data storage (AIO).\n(Space: toggle, Enter: confirm)\n\n"
  msg_guide+="==================================================\n"
  msg_guide+=" [System protection] ${root_info}\n"
  msg_guide+="==================================================\n\n"
  msg_guide+="Select data disks from the list below:"

  # Calculate menu size dynamically for disk selection
  local disk_count=$(( ${#disk_list[@]} / 3 ))
  local menu_dims
  menu_dims=$(calc_menu_size "${disk_count}" 90 8)
  local menu_height menu_width menu_list_height
  read -r menu_height menu_width menu_list_height <<< "${menu_dims}"

  # Center-align the menu message
  local centered_msg
  centered_msg=$(center_menu_message "${msg_guide}\n" "${menu_height}")

  local selected_disks
  selected_disks=$(whiptail --title "STEP 01 - Select data disks" \
                             --checklist "${centered_msg}" \
                             "${menu_height}" "${menu_width}" "${menu_list_height}" \
                             "${disk_list[@]}" \
                             3>&1 1>&2 2>&3) || {
    log "User canceled disk selection."
    return 2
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
  save_config_var "DATA_SSD_LIST" "${DATA_SSD_LIST}"


  ########################
  # 8) Summary Display (Different messages per Network mode)
  ########################
  local summary
  local pci_label="SPAN NIC PCIs (PF Passthrough)"

  # NAT mode only
  if [[ "${net_mode}" == "nat" ]]; then
    summary=$(cat <<EOF
[STEP 01 Result Summary - NAT Mode]

- Sensor network mode : ${net_mode}
- LV location          : ${LV_LOCATION}
- NAT uplink NIC     : ${HOST_NIC}
- Data disks (LVM)  : ${DATA_SSD_LIST}
- SPAN NICs       : ${SPAN_NICS}
- SPAN attachment mode    : ${SPAN_ATTACH_MODE} (PCI passthrough only)
- ${pci_label}     : ${SENSOR_SPAN_VF_PCIS}

Configuration file: ${CONFIG_FILE}
EOF
)
  else
    summary="[STEP 01 Result Summary]

Unknown Network mode: ${net_mode}
"
  fi

  whiptail_msgbox "STEP 01 Completed" "${summary}" 18 80

  ### Change 5 (optional): Store once more just in case
  if type save_config >/dev/null 2>&1; then
    save_config
  fi

  # is STEPis successfully completed, so in the caller save_state state with Stored
}


step_02_hwe_kernel() {
  local STEP_ID="02_hwe_kernel"
  local STEP_NAME="02. HWE Kernel Installation"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 02] HWE Kernel Installation"
  log "[STEP 02] This step will install Hardware Enablement (HWE) kernel for better hardware support."
  load_config

  #######################################
  # 0) Ubuntu according to version HWE package determination
  #######################################
  local ubuntu_version pkg_name
  ubuntu_version=""
  if [[ -r /etc/os-release ]]; then
    ubuntu_version=$(awk -F= '$1 == "VERSION_ID" {gsub(/"/, "", $2); print $2; exit}' /etc/os-release 2>/dev/null || true)
  fi
  if [[ -z "${ubuntu_version}" ]] && command -v lsb_release >/dev/null 2>&1; then
    ubuntu_version=$(lsb_release -rs 2>/dev/null || true)
  fi
  [[ -z "${ubuntu_version}" ]] && ubuntu_version="unknown"

  case "${ubuntu_version}" in
    "20.04")
      pkg_name="linux-generic-hwe-20.04"
      ;;
    "22.04")
      pkg_name="linux-generic-hwe-22.04"
      ;;
    "24.04")
      pkg_name="linux-generic-hwe-24.04"
      ;;
    *)
      log "[WARN] Unsupported Ubuntu version: ${ubuntu_version}. Using default kernel is recommended."
      pkg_name="linux-generic"
      ;;
  esac

  log "[STEP 02] Ubuntu ${ubuntu_version} Detected, HWE package: ${pkg_name}"
  local tmp_status="/tmp/xdr_step02_status.txt"

  #######################################
  # 1) Current kernel / Check package status
  #######################################
  local cur_kernel hwe_installed hwe_status_detail
  local hwe_image_pkg active_kernel_pkg active_kernel_source
  cur_kernel=$(uname -r 2>/dev/null || echo "unknown")
  hwe_image_pkg=""
  if [[ "${pkg_name}" == linux-generic-hwe-* ]]; then
    hwe_image_pkg="linux-image-${pkg_name#linux-}"
  fi

  # Check the expected HWE meta package for the detected Ubuntu release.
  # Also recognize a currently booted HWE kernel if its meta package was later removed.
  hwe_installed="no"
  hwe_status_detail="not installed"
  active_kernel_pkg=$(dpkg-query -S "/boot/vmlinuz-${cur_kernel}" 2>/dev/null | head -n 1 | cut -d: -f1 || true)
  [[ -z "${active_kernel_pkg}" ]] && active_kernel_pkg="linux-image-${cur_kernel}"
  active_kernel_source=$(dpkg-query -W -f='${Source}\n' "${active_kernel_pkg}" 2>/dev/null || true)

  if [[ "${active_kernel_source}" == *hwe* ]]; then
    hwe_installed="yes"
    hwe_status_detail="HWE kernel installed and active (${cur_kernel}, source: ${active_kernel_source})"
  elif [[ "${pkg_name}" == linux-generic-hwe-* ]] && \
       dpkg-query -W -f='${Status}\n' "${pkg_name}" 2>/dev/null | grep -qx 'install ok installed'; then
    hwe_installed="yes"
    hwe_status_detail="HWE kernel installed (${pkg_name})"
  elif [[ -n "${hwe_image_pkg}" ]] && \
       dpkg-query -W -f='${Status}\n' "${hwe_image_pkg}" 2>/dev/null | grep -qx 'install ok installed'; then
    hwe_installed="yes"
    hwe_status_detail="HWE kernel installed (${hwe_image_pkg})"
  fi

  {
    echo "STEP 02 - HWE Kernel Installation Overview"
    echo "═══════════════════════════════════════════════════════════"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes will be made"
      echo
    fi
    echo "📊 CURRENT STATUS:"
    echo "  • HWE kernel status: ${hwe_installed}"
    if [[ "${hwe_installed}" == "yes" ]]; then
      echo "    ✅ ${hwe_status_detail}"
    else
      echo "    ⚠️  ${hwe_status_detail}"
      echo "    Expected package: ${pkg_name}"
    fi
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "📋 SIMULATED EXECUTION STEPS:"
      echo "  1) apt update (simulated)"
      echo "  2) apt full-upgrade -y (simulated)"
      echo "  3) ${pkg_name} Installation (simulated, skip if already installed)"
      echo
      echo "ℹ️  In real execution mode:"
      echo "  • HWE kernel package would be installed"
      echo "  • New kernel would be available but NOT yet active"
      echo "  • Kernel would become active after reboot"
    else
      echo "📋 EXECUTION STEPS:"
    echo "  1) apt update"
    echo "  2) apt full-upgrade -y"
      echo "  3) ${pkg_name} Installation (skip if already installed)"
    fi
    echo
    echo "📝 IMPORTANT NOTES:"
    echo "  • HWE kernel will be applied after next reboot"
    echo "    (uname -r output may not change until after reboot)"
    echo
    echo "  • After STEP 03 (NIC/Network configuration) completes,"
    echo "    the system will automatically reboot"
    echo "    The new HWE kernel will be applied during that reboot"
    echo
    echo "  • After STEP 05 (kernel tuning) completes,"
    echo "    the system will automatically reboot again"
    echo "    According to AUTO_REBOOT_AFTER_STEP_ID settings,"
    echo "    the host will automatically reboot only once per step"
  } > "${tmp_status}"


  # ... After calculating cur_kernel, hwe_installed, show Overview textbox ...

  if [[ "${hwe_installed}" == "yes" ]]; then
    local skip_msg="HWE kernel is already detected on this system.\n\n"
    skip_msg+="Status: ${hwe_status_detail}\n"
    skip_msg+="Current kernel: ${cur_kernel}\n\n"
    skip_msg+="Do you want to skip this STEP?\n\n"
    skip_msg+="(Yes: Skip / No: Continue with package update and verification)"
    if whiptail_yesno "STEP 02 - HWE Kernel Already Detected" "${skip_msg}" 18 80
    then
      log "User chose to skip STEP 02 entirely (HWE kernel already detected: ${hwe_status_detail})."
      save_state "02_hwe_kernel"
      return 0
    fi
  fi
  

  show_textbox "STEP 02 - HWE Kernel Installation Overview" "${tmp_status}"

  if ! whiptail_yesno "STEP 02 Execution Confirmation" "Do you want to proceed with the above tasks?\n\n(yes: Continue / no: Cancel)" 12 70
  then
    log "User canceled STEP 02 execution."
    return 2
  fi


  #######################################
  # 1) apt update / full-upgrade
  #######################################
  log "[STEP 02] execute apt update / full-upgrade"
  
  echo "=== Updating package list ==="
  log "Fetching latest package list from package repository..."
  run_cmd "sudo apt update" || return $?
  
  echo "=== Upgrading all system packages (This may take some time) ==="
  log "Upgrading all installed packages to latest version..."
  run_cmd "sudo DEBIAN_FRONTEND=noninteractive apt full-upgrade -y" || return $?
  echo "=== System upgrade completed ==="

  #######################################
  # 1-1) ifupdown / net-tools pre-install (STEP 03required in)
  #######################################
  echo "=== Installing network management tools ==="
  log "[STEP 02] ifupdown, net-tools pre-install"
  run_cmd "sudo DEBIAN_FRONTEND=noninteractive apt install -y ifupdown net-tools" || return $?

  #######################################
  # 2) HWE Kernel Package install
  #######################################
  if [[ "${hwe_installed}" == "yes" ]]; then
    log "[STEP 02] ${pkg_name} package is already installed → skip installation step"
  else
    echo "=== Installing HWE Kernel Package (This may take some time) ==="
    log "[STEP 02] Installing ${pkg_name} package..."
    log "Install HWE kernel to ensure latest hardware compatibility."
    run_cmd "sudo DEBIAN_FRONTEND=noninteractive apt install -y ${pkg_name}" || return $?
    echo "=== HWE Kernel Package Installation completed ==="
  fi

  #######################################
  # 3) Post-installation status summary
  #######################################
  local new_kernel hwe_now hwe_now_detail
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    # In DRY-RUN mode, installation is not actually performed, so use existing uname -r and installation status values
    new_kernel="${cur_kernel}"
    hwe_now="${hwe_installed}"
    hwe_now_detail="${hwe_status_detail}"
  else
    # In actual execution mode, check current kernel version and HWE package installation status again
    new_kernel=$(uname -r 2>/dev/null || echo "unknown")
    hwe_now="no"
    hwe_now_detail="not installed"
    active_kernel_pkg=$(dpkg-query -S "/boot/vmlinuz-${new_kernel}" 2>/dev/null | head -n 1 | cut -d: -f1 || true)
    [[ -z "${active_kernel_pkg}" ]] && active_kernel_pkg="linux-image-${new_kernel}"
    active_kernel_source=$(dpkg-query -W -f='${Source}\n' "${active_kernel_pkg}" 2>/dev/null || true)

    if [[ "${active_kernel_source}" == *hwe* ]]; then
      hwe_now="yes"
      hwe_now_detail="HWE kernel installed and active (${new_kernel}, source: ${active_kernel_source})"
    elif [[ "${pkg_name}" == linux-generic-hwe-* ]] && \
         dpkg-query -W -f='${Status}\n' "${pkg_name}" 2>/dev/null | grep -qx 'install ok installed'; then
      hwe_now="yes"
      hwe_now_detail="HWE kernel installed (${pkg_name})"
    elif [[ -n "${hwe_image_pkg}" ]] && \
         dpkg-query -W -f='${Status}\n' "${hwe_image_pkg}" 2>/dev/null | grep -qx 'install ok installed'; then
      hwe_now="yes"
      hwe_now_detail="HWE kernel installed (${hwe_image_pkg})"
    fi
  fi

  {
    echo "STEP 02 - HWE Kernel Installation Summary"
    echo "═══════════════════════════════════════════════════════════"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
      echo "📊 SIMULATED STATUS:"
      echo "  • Previous kernel (uname -r): ${cur_kernel}"
      echo "  • Current kernel (uname -r): ${new_kernel}"
      echo "  • HWE kernel status: ${hwe_now}"
      if [[ "${hwe_now}" == "yes" ]]; then
        echo "    ✅ ${hwe_now_detail}"
      else
        echo "    ⚠️  ${hwe_now_detail}"
        echo "    Expected package: ${pkg_name}"
      fi
      echo
      echo "ℹ️  In real execution mode, the following would occur:"
      echo "  1. Package update (apt update)"
      echo "  2. System upgrade (apt full-upgrade -y)"
      echo "  3. Network tools installation (ifupdown, net-tools)"
      echo "     - Required for STEP 03 (NIC configuration)"
      echo "  4. HWE kernel package installation (${pkg_name})"
      echo "     - Would be skipped if already installed"
    else
      echo "✅ EXECUTION COMPLETED"
      echo
      echo "📊 KERNEL STATUS:"
      echo "  • HWE kernel status: ${hwe_now}"
      if [[ "${hwe_now}" == "yes" ]]; then
        echo "    ✅ ${hwe_now_detail}"
      else
        echo "    ⚠️  ${hwe_now_detail}"
        echo "    Expected package: ${pkg_name}"
        echo "    Note: HWE kernel will be active after reboot"
      fi
    fi
    echo
    echo "📝 IMPORTANT NOTES:"
    echo "  • New HWE kernel will be applied after next host reboot"
    echo "    (uname -r output may not change until after reboot)"
    echo
    echo "  • After STEP 03 (NIC/Network configuration) completes,"
    echo "    the system will automatically reboot"
    echo "    The new HWE kernel will be applied during that reboot"
    echo
    echo "  • After STEP 05 (kernel tuning) completes,"
    echo "    the system will automatically reboot again"
    echo "    According to AUTO_REBOOT_AFTER_STEP_ID settings,"
    echo "    the host will automatically reboot only once per step"
    echo
    echo "💡 TIP: After reboot, verify the new kernel with:"
    echo "   uname -r"
    echo "   dpkg -l | grep ${pkg_name}"
  } > "${tmp_status}"


  show_textbox "STEP 02 Result Summary" "${tmp_status}"

  # reboot itself STEP 05 upon completion, common logic(AUTO_REBOOT_AFTER_STEP_ID)performed only once in
  log "[STEP 02] HWE Kernel Installation step has been completed. New HWE kernel will be applied on host reboot."
  
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 02] HWE kernel installation completed successfully. New kernel will be active after reboot."

  return 0
}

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

step03_cidr_to_netmask() {
  local pfx
  pfx="$(step03_normalize_prefix_input "$1")" || return 1
  local mask=$(( 0xffffffff << (32 - pfx) & 0xffffffff ))
  printf "%d.%d.%d.%d\n" \
    $(( (mask>>24) & 255 )) $(( (mask>>16) & 255 )) $(( (mask>>8) & 255 )) $(( mask & 255 ))
}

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
  esac
}


step_03_nic_ifupdown() {
  local STEP_ID="03_nic_ifupdown"
  local STEP_NAME="03. NIC Name/ifupdown Switch and Network Configuration"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 03] NIC Name/ifupdown Switch and Network Configuration"
  log "[STEP 03] This step will configure network interfaces using ifupdown (NAT mode only)."
  load_config

  # Force NAT mode only
  local net_mode="nat"
  SENSOR_NET_MODE="nat"
  log "[STEP 03] Sensor network mode: ${net_mode} (NAT only)"

  # Execute NAT mode only
    log "[STEP 03] NAT Mode - OpenXDR execute NAT configuration method"
    step_03_nat_mode 
    return $?
}

#######################################
# STEP 03 - NAT Mode (OpenXDR NAT configuration)
#######################################
step_03_nat_mode() {
  log "[STEP 03 NAT Mode] OpenXDR NAT-based network configuration (Declarative)"
  load_config

  if [[ -z "${HOST_NIC:-}" ]]; then
    whiptail_msgbox "STEP 03 - NAT NIC Not configured" "NAT uplink NIC (HOST_NIC) is not set.\n\nPlease select NAT uplink NIC in STEP 01 first." 12 70
    log "HOST_NIC (NAT uplink NIC) is empty, so STEP 03 NAT Mode cannot proceed."
    return 1
  fi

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

  local desired_host_if
  desired_host_if="$(resolve_ifname_by_identity "${HOST_NIC_PCI:-}" "${HOST_NIC_MAC:-}")"
  [[ -z "${desired_host_if}" ]] && desired_host_if="${HOST_NIC}"

  if [[ ! -d "/sys/class/net/${desired_host_if}" ]]; then
    whiptail_msgbox "STEP 03 - NIC Not Found" "NAT uplink NIC '${desired_host_if}' does not exist on this system.\n\nRe-run STEP 01 and select the correct NIC." 12 70
    log "ERROR: NAT uplink NIC '${desired_host_if}' not found in /sys/class/net"
    return 1
  fi

  local nat_pci
  nat_pci="${HOST_NIC_PCI:-}"
  if [[ -z "${nat_pci}" ]]; then
    nat_pci="$(readlink -f "/sys/class/net/${desired_host_if}/device" 2>/dev/null | awk -F'/' '{print $NF}' || true)"
  fi
    if [[ -z "${nat_pci}" ]]; then
    whiptail_msgbox "STEP 03 - PCI Information Error" "Could not retrieve PCI bus information for NAT uplink NIC.\n\nNIC: ${desired_host_if}\n\nPlease re-run STEP 01 to verify and select the correct NIC." 14 80
    log "ERROR: NAT uplink NIC PCI information not found for ${desired_host_if}"
      return 1
  fi

  local host_access_pci=""
      if [[ -n "${HOST_ACCESS_NIC:-}" ]]; then
    local desired_host_access_if
    desired_host_access_if="$(resolve_ifname_by_identity "${HOST_ACCESS_NIC_PCI:-}" "${HOST_ACCESS_NIC_MAC:-}")"
    [[ -z "${desired_host_access_if}" ]] && desired_host_access_if="${HOST_ACCESS_NIC}"
    if [[ ! -d "/sys/class/net/${desired_host_access_if}" ]]; then
      whiptail_msgbox "STEP 03 - NIC Not Found" "HOST_ACCESS_NIC '${desired_host_access_if}' does not exist on this system.\n\nRe-run STEP 01 and select the correct NIC." 12 70
      log "ERROR: HOST_ACCESS_NIC '${desired_host_access_if}' not found in /sys/class/net"
      return 1
    fi
    host_access_pci="${HOST_ACCESS_NIC_PCI:-}"
    if [[ -z "${host_access_pci}" ]]; then
      host_access_pci="$(readlink -f "/sys/class/net/${desired_host_access_if}/device" 2>/dev/null | awk -F'/' '{print $NF}' || true)"
    fi
    if [[ -z "${host_access_pci}" ]]; then
      whiptail_msgbox "STEP 03 - PCI Information Error" "Could not retrieve PCI bus information for HOST_ACCESS_NIC.\n\nNIC: ${desired_host_access_if}\n\nPlease re-run STEP 01 to verify and select the correct NIC." 14 80
      log "ERROR: HOST_ACCESS_NIC PCI information not found for ${desired_host_access_if}"
      return 1
    fi
  fi

  local parsed ip0 nm0 gw0 dns0
  parsed="$(parse_mgt_from_interfaces)"
  ip0="${parsed%%|*}"; parsed="${parsed#*|}"
  nm0="${parsed%%|*}"; parsed="${parsed#*|}"
  gw0="${parsed%%|*}"; parsed="${parsed#*|}"
  dns0="${parsed}"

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
  [[ -z "${def_dns}" ]] && def_dns="8.8.8.8 8.8.4.4"

  local new_ip new_prefix new_gw new_dns
  new_ip="$(whiptail_inputbox "STEP 03 - mgt NIC IP Configuration" "Enter NAT uplink NIC (mgt) IP address:" "${def_ip}" 8 60)" || return 1
  [[ -z "${new_ip}" ]] && return 1
  while true; do
    new_prefix="$(whiptail_inputbox "STEP 03 - mgt Prefix" "Enter subnet prefix length (/ value).\nExamples: 24, 27, /27" "${def_prefix}" 8 60)" || return 1
    [[ -z "${new_prefix}" ]] && return 1
    if new_prefix="$(step03_normalize_prefix_input "${new_prefix}")"; then
      break
    fi
    whiptail_msgbox "STEP 03 - Invalid prefix" "Invalid subnet prefix.\n\nEnter a number from 1 to 32.\nExamples: 24, 27, /27" 12 75
  done
  new_gw="$(whiptail_inputbox "STEP 03 - Gateway Configuration" "Enter gateway IP:" "${def_gw}" 8 60)" || return 1
  [[ -z "${new_gw}" ]] && return 1
  new_dns="$(whiptail_inputbox "STEP 03 - DNS configuration" "Please enter DNS server IPs (space-separated):" "${def_dns}" 8 70)" || return 1
  [[ -z "${new_dns}" ]] && return 1

  local netmask
  netmask="$(step03_cidr_to_netmask "${new_prefix}")" || {
    whiptail_msgbox "STEP 03 - Invalid prefix" "Could not convert prefix /${new_prefix} to netmask." 10 70
    return 1
  }

  save_config_var "MGT_IP_ADDR" "${new_ip}"
  save_config_var "MGT_IP_PREFIX" "${new_prefix}"
  save_config_var "MGT_GW" "${new_gw}"
  save_config_var "MGT_DNS" "${new_dns}"

  #######################################
  # 2) Create udev rule (NAT uplink NIC → mgt rename + SPAN NIC name fixed)
  #######################################
  log "[STEP 03 NAT Mode] Create udev rule (${HOST_NIC} → mgt + SPAN NIC name fixed)"
  
  # SPAN NICsAdditional udev rules for collecting PCI addresses and fixing names of
  local span_udev_rules=""
  if [[ -n "${SPAN_NIC_LIST:-}" ]]; then
    for span_nic in ${SPAN_NIC_LIST}; do
      local span_pci
      span_pci=$(readlink -f "/sys/class/net/${span_nic}/device" 2>/dev/null | awk -F'/' '{print $NF}')
      if [[ -n "${span_pci}" ]]; then
        span_udev_rules="${span_udev_rules}

# SPAN Interface ${span_nic} PCI-bus ${span_pci} (PF PCI passthrough specific, SR-IOV not used)
SUBSYSTEM==\"net\", ACTION==\"add\", KERNELS==\"${span_pci}\", NAME:=\"${span_nic}\""
      else
        log "WARNING: SPAN NIC ${span_nic} PCI address could not be found."
      fi
    done
  fi

  # Host access NIC (hostmgmt) udev rule
  local hostmgmt_udev_rule=""
  if [[ -n "${HOST_ACCESS_NIC:-}" ]]; then
    local host_access_pci
    local actual_host_access_nic=""
    actual_host_access_nic="$(get_effective_nic "HOST_ACCESS")" || true
    [[ -z "${actual_host_access_nic}" ]] && actual_host_access_nic="${HOST_ACCESS_NIC}"
    host_access_pci=$(readlink -f "/sys/class/net/${actual_host_access_nic}/device" 2>/dev/null | awk -F'/' '{print $NF}')
    if [[ -n "${host_access_pci}" ]]; then
      hostmgmt_udev_rule="

# Host direct management interface (no gateway) PCI-bus ${host_access_pci}
SUBSYSTEM==\"net\", ACTION==\"add\", KERNELS==\"${host_access_pci}\", NAME:=\"hostmgmt\""
      log "[STEP 03 NAT Mode] Host access NIC ${HOST_ACCESS_NIC} (PCI: ${host_access_pci}) will be renamed to hostmgmt"
    else
      log "WARNING: HOST_ACCESS_NIC ${HOST_ACCESS_NIC} PCI address could not be found. Skipping hostmgmt udev rule."
    fi
  fi

  local udev_file="/etc/udev/rules.d/99-custom-ifnames.rules"
  local udev_lib_file="/usr/lib/udev/rules.d/99-custom-ifnames.rules"
  local udev_content
  udev_content=$(cat <<EOF
# XDR NAT Mode - Custom interface names
SUBSYSTEM=="net", ACTION=="add", KERNELS=="${nat_pci}", NAME:="mgt"${hostmgmt_udev_rule}${span_udev_rules}
EOF
)

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] ${udev_file} will be created with the following content:\n${udev_content}"
    log "[DRY-RUN] ${udev_lib_file} will be created with the following content:\n${udev_content}"
    log "[DRY-RUN] Would run: sudo update-initramfs -u -k all"
  else
    printf "%s\n" "${udev_content}" > "${udev_file}"
    printf "%s\n" "${udev_content}" > "${udev_lib_file}"
    chmod 644 "${udev_file}" || true
    chmod 644 "${udev_lib_file}" || true
    log "udev rule file creation completed (mgt + hostmgmt + SPAN NIC name fixed)"
    log "[STEP 03 NAT Mode] Updating initramfs to apply udev rename on reboot"
    run_cmd "sudo update-initramfs -u -k all" || return $?
  fi

  #######################################
  # 2.5) Update state file with renamed interface name (NAT Mode)
  #######################################
  log "[STEP 03 NAT Mode] Updating state file with renamed interface name"

  if [[ "${DRY_RUN}" -ne 1 ]]; then
    save_config_var "HOST_NIC_EFFECTIVE" "mgt"
    save_config_var "HOST_NIC" "mgt"
    save_config_var "HOST_NIC_RENAMED" "mgt"
    if [[ -n "${HOST_ACCESS_NIC:-}" ]]; then
      save_config_var "HOST_ACCESS_NIC_EFFECTIVE" "hostmgmt"
      save_config_var "HOST_ACCESS_NIC" "hostmgmt"
      log "[STEP 03 NAT Mode] HOST_ACCESS_NIC will be renamed to hostmgmt after reboot"
    else
      log "[INFO] HOST_ACCESS_NIC not set; hostmgmt will not be configured"
    fi
  else
    log "[DRY-RUN] Would save HOST_NIC_EFFECTIVE/HOST_ACCESS_NIC_EFFECTIVE"
  fi

  #######################################
  # 3) /etc/network/interfaces configuration (Declarative)
  #######################################
  log "[STEP 03 NAT Mode] Configuring /etc/network/interfaces (declarative)"

  local iface_file="/etc/network/interfaces"
  local iface_dir="/etc/network/interfaces.d"
  local mgt_cfg="${iface_dir}/01-mgt.cfg"
  local host_cfg="${iface_dir}/02-hostmgmt.cfg"

  if [[ "${DRY_RUN}" -eq 0 ]]; then
    mkdir -p "${iface_dir}"
  fi

  local iface_content
  iface_content=$(cat <<EOF
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback
EOF
)

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] ${iface_file} will be created with the following content:\n${iface_content}"
  else
    printf "%s\n" "${iface_content}" > "${iface_file}"
  fi

  local mgt_content
  mgt_content=$(cat <<EOF
auto mgt
iface mgt inet static
    address ${new_ip}
    netmask ${netmask}
    gateway ${new_gw}
    dns-nameservers ${new_dns}
EOF
)
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will write to ${mgt_cfg}:\n${mgt_content}"
  else
    printf "%s\n" "${mgt_content}" > "${mgt_cfg}"
  fi

  if [[ -n "${HOST_ACCESS_NIC:-}" ]]; then
    local host_content
    host_content=$(cat <<EOF
auto hostmgmt
iface hostmgmt inet static
    address 192.168.0.100
    netmask 255.255.255.0
EOF
)
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Will write the following content to ${host_cfg}:\n${host_content}"
    else
      printf "%s\n" "${host_content}" > "${host_cfg}"
    fi
  else
    log "[STEP 03 NAT Mode] HOST_ACCESS_NIC not set, skipping hostmgmt interface configuration"
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      rm -f "${host_cfg}" 2>/dev/null || true
    fi
  fi

  #######################################
  # 3-1) File-based verification (no runtime checks)
  #######################################
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[STEP 03] DRY-RUN: Skipping file-based verification"
  else
    local verify_failed=0
    local verify_errors=""

    if [[ ! -f "${udev_file}" ]] || [[ ! -f "${udev_lib_file}" ]] || \
       ! grep -qE "KERNELS==\"${nat_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"mgt\"" "${udev_file}" 2>/dev/null || \
       ! grep -qE "KERNELS==\"${nat_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"mgt\"" "${udev_lib_file}" 2>/dev/null; then
      verify_failed=1
      verify_errors="${verify_errors}\n- udev rules missing or invalid: ${udev_file}"
      verify_errors="${verify_errors}\n- udev rules missing or invalid: ${udev_lib_file}"
    fi

    if [[ -n "${HOST_ACCESS_NIC:-}" ]]; then
      if [[ -z "${host_access_pci}" ]] || \
         ! grep -qE "KERNELS==\"${host_access_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"hostmgmt\"" "${udev_file}" 2>/dev/null || \
         ! grep -qE "KERNELS==\"${host_access_pci}\"[[:space:]]*,[[:space:]]*NAME:=\"hostmgmt\"" "${udev_lib_file}" 2>/dev/null; then
        verify_failed=1
        verify_errors="${verify_errors}\n- hostmgmt udev rule missing or invalid"
      fi
    fi

    if [[ ! -f "${iface_file}" ]] || \
       ! grep -qE '^[[:space:]]*source[[:space:]]+/etc/network/interfaces\.d/\*' "${iface_file}" 2>/dev/null || \
       ! grep -qE '^[[:space:]]*auto[[:space:]]+lo([[:space:]]|$)' "${iface_file}" 2>/dev/null || \
       ! grep -qE '^[[:space:]]*iface[[:space:]]+lo[[:space:]]+inet[[:space:]]+loopback([[:space:]]|$)' "${iface_file}" 2>/dev/null; then
      verify_failed=1
      verify_errors="${verify_errors}\n- /etc/network/interfaces is missing required base content"
    fi

    local mgt_addr mgt_netmask mgt_gw mgt_dns
    mgt_addr="$(step03_read_ifupdown_field "${mgt_cfg}" "address")"
    mgt_netmask="$(step03_read_ifupdown_field "${mgt_cfg}" "netmask")"
    mgt_gw="$(step03_read_ifupdown_field "${mgt_cfg}" "gateway")"
    mgt_dns="$(step03_read_ifupdown_field "${mgt_cfg}" "dns-nameservers")"
    mgt_addr="${mgt_addr//$'\r'/}"
    mgt_netmask="${mgt_netmask//$'\r'/}"
    mgt_gw="${mgt_gw//$'\r'/}"
    mgt_dns="${mgt_dns//$'\r'/}"
    if [[ ! -f "${mgt_cfg}" ]] || \
       ! grep -qE '^[[:space:]]*iface[[:space:]]+mgt[[:space:]]+inet[[:space:]]+static' "${mgt_cfg}" 2>/dev/null || \
       [[ "${mgt_addr}" != "${new_ip}" ]] || \
       [[ "${mgt_netmask}" != "${netmask}" ]] || \
       [[ "${mgt_gw}" != "${new_gw}" ]] || \
       [[ -z "${mgt_dns}" ]] || [[ "${mgt_dns}" != "${new_dns}" ]]; then
      verify_failed=1
      verify_errors="${verify_errors}\n- mgt config invalid: ${mgt_cfg}"
      verify_errors="${verify_errors}\n  expected: address=${new_ip} netmask=${netmask} gateway=${new_gw} dns=${new_dns}"
      verify_errors="${verify_errors}\n  actual  : address=${mgt_addr:-<empty>} netmask=${mgt_netmask:-<empty>} gateway=${mgt_gw:-<empty>} dns=${mgt_dns:-<empty>}"
    fi

    if [[ -n "${HOST_ACCESS_NIC:-}" ]]; then
      if [[ ! -f "${host_cfg}" ]] || \
         ! grep -qE '^[[:space:]]*iface[[:space:]]+hostmgmt[[:space:]]+inet[[:space:]]+static' "${host_cfg}" 2>/dev/null || \
         ! grep -qE '^[[:space:]]*address[[:space:]]+192\.168\.0\.100$' "${host_cfg}" 2>/dev/null || \
         ! grep -qE '^[[:space:]]*netmask[[:space:]]+255\.255\.255\.0$' "${host_cfg}" 2>/dev/null; then
        verify_failed=1
        verify_errors="${verify_errors}\n- hostmgmt config invalid: ${host_cfg}"
      fi
    fi

    if [[ "${verify_failed}" -eq 1 ]]; then
      whiptail_msgbox "STEP 03 - File Verification Failed" "Configuration file verification failed.\n\n${verify_errors}\n\nPlease check the files and re-run the step." 16 85
      log "[ERROR] STEP 03 file verification failed:${verify_errors}"
      return 1
    fi
  fi

  log "[STEP 03 NAT Mode] Install ifupdown and disable netplan (no restart)"
  local missing_pkgs=()
  dpkg -s ifupdown >/dev/null 2>&1 || missing_pkgs+=("ifupdown")
  dpkg -s net-tools >/dev/null 2>&1 || missing_pkgs+=("net-tools")
  if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
    run_cmd "sudo apt update" || return $?
    run_cmd "sudo apt install -y ${missing_pkgs[*]}" || return $?
  fi

  if compgen -G "/etc/netplan/*.yaml" > /dev/null; then
    run_cmd "sudo mkdir -p /etc/netplan/disabled" || return $?
    run_cmd "sudo mv /etc/netplan/*.yaml /etc/netplan/disabled/" || return $?
  fi

  run_cmd "sudo systemctl stop systemd-networkd || true"
  run_cmd "sudo systemctl disable systemd-networkd || true"
  run_cmd "sudo systemctl mask systemd-networkd || true"
  run_cmd "sudo systemctl mask systemd-networkd-wait-online || true"
  run_cmd "sudo systemctl mask netplan-* || true"
  run_cmd "sudo systemctl unmask networking || true"
  run_cmd "sudo systemctl enable networking || true"

  #######################################
  # 4) Process SPAN NICs
  #######################################
  if [[ -n "${SPAN_NIC_LIST:-}" ]]; then
    log "[STEP 03 NAT Mode] Maintain SPAN NICs default name (PF PCI passthrough specific)"
    for span_nic in ${SPAN_NIC_LIST}; do
      log "SPAN NIC: ${span_nic} (name not changed, PF PCI passthrough specific)"
    done
  fi

  #######################################
  # 5) Completed message
  #######################################
  # SPAN NIC PCI passthrough information Additional (NAT mode)
  local span_summary_nat=""
  if [[ -n "${SPAN_NIC_LIST:-}" ]]; then
    span_summary_nat="

※ SPAN NIC PCI passthrough (PF direct attach):"
    for span_nic in ${SPAN_NIC_LIST}; do
      local span_pci
      span_pci=$(readlink -f "/sys/class/net/${span_nic}/device" 2>/dev/null | awk -F'/' '{print $NF}')
      if [[ -n "${span_pci}" ]]; then
        span_summary_nat="${span_summary_nat}
- ${span_nic} -> PCI ${span_pci}"
      fi
    done
  fi

  local summary
  summary=$(cat <<EOF
[STEP 03 NAT Mode Completed]

NAT network configuration completed.

Network configuration:
- NAT uplink NIC  : ${HOST_NIC} → mgt (${new_ip}/${netmask})
- Gateway      : ${new_gw}
- DNS          : ${new_dns}
- AIO VM         : Connected to virbr0 NAT bridge (192.168.122.0/24)
- Sensor VM      : Connected to virbr0 NAT bridge (192.168.122.0/24)${HOST_ACCESS_NIC:+
- Host access NIC : ${HOST_ACCESS_NIC} → hostmgmt (192.168.0.100/24, no gateway)}
- SPAN NICs   : ${SPAN_NIC_LIST:-None} (PCI passthrough specific)${span_summary_nat}

udev rule     : /etc/udev/rules.d/99-custom-ifnames.rules + /usr/lib/udev/rules.d/99-custom-ifnames.rules
network configuration  : /etc/network/interfaces${HOST_ACCESS_NIC:+
hostmgmt configuration : /etc/network/interfaces.d/02-hostmgmt.cfg}

※ Reboot is required due to network configuration changes.
  According to AUTO_REBOOT_AFTER_STEP_ID settings, auto reboot will occur after STEP completion.
  NAT network (mgt NIC) will be applied after reboot.
EOF
)

  whiptail_msgbox "STEP 03 NAT Mode Completed" "${summary}" 20 80

  log "[STEP 03 NAT Mode] NAT network configuration completed. NAT configuration will be applied after reboot."
  
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 03] Network configuration completed successfully. Changes will be applied after reboot."

  return 0
}



step_04_kvm_libvirt() {
  local STEP_ID="04_kvm_libvirt"
  local STEP_NAME="04. KVM / Libvirt Installation and Basic Configuration"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 04] KVM / Libvirt Installation and Basic Configuration"
  log "[STEP 04] This step will install and configure KVM/libvirt for VM management."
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
  is_default_net_desired_state() {
    # Active check (with space tolerance and net-list fallback)
    local active_check=0
    if virsh net-info default 2>/dev/null | grep -qiE '^[[:space:]]*Active:[[:space:]]*yes'; then
      active_check=1
    else
      # Fallback: check net-list --all for active status
      if virsh net-list --all 2>/dev/null | awk 'NR>2 {print $1,$2}' | grep -qiE '^default[[:space:]]+active'; then
        active_check=1
      fi
    fi
    
    if [[ ${active_check} -eq 0 ]]; then
      return 1
    fi

    local xml
    xml="$(virsh net-dumpxml default 2>/dev/null)" || return 1

    # Required: IP address and netmask
    if ! echo "$xml" | grep -q "ip address='192.168.122.1'"; then
      return 1
    fi
    if ! echo "$xml" | grep -q "netmask='255.255.255.0'"; then
      return 1
    fi

    # Required: DHCP must NOT exist
    if echo "$xml" | grep -qi "<dhcp"; then
      return 1
    fi

    # Optional checks (warn only, not failure conditions)
    if ! echo "$xml" | grep -qi "<forward mode='nat'"; then
      log "[STEP 04] Warning: default network XML may not have forward mode='nat' (continuing anyway)"
    fi
    if ! echo "$xml" | grep -qi "<bridge name='virbr0'"; then
      log "[STEP 04] Warning: default network XML may not have bridge name='virbr0' (continuing anyway)"
    fi

    return 0
  }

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

  # Force NAT mode only
  local net_mode="nat"
  SENSOR_NET_MODE="nat"
  log "[STEP 04] Sensor network mode: ${net_mode} (NAT only)"

  local tmp_info="${STATE_DIR}/xdr_step04_info.txt"

  #######################################
  # 0) Simple check of current status
  #######################################
  local kvm_ok="no"
  local libvirtd_ok="no"

  if command -v kvm-ok >/dev/null 2>&1; then
    # If kvm-ok command exists, execute it and check for "KVM acceleration can be used" string
    if kvm-ok 2>&1 | grep -q "KVM acceleration can be used"; then
      kvm_ok="yes"
    fi
  fi

  if systemctl is-active --quiet libvirtd 2>/dev/null; then
    libvirtd_ok="yes"
  fi

  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 04: KVM and Libvirt Installation"
    echo "═══════════════════════════════════════════════════════════"
    echo
    echo "📋 CURRENT STATUS:"
    echo
    echo "1️⃣  KVM Acceleration:"
    if [[ "${kvm_ok}" == "yes" ]]; then
      echo "  ✅ KVM acceleration can be used (kvm-ok)"
    else
      echo "  ⚠️  KVM acceleration not confirmed"
    fi
    echo
    echo "2️⃣  libvirtd Service Status:"
    if [[ "${libvirtd_ok}" == "yes" ]]; then
      echo "  ✅ libvirtd service is active"
    else
      echo "  ⚠️  libvirtd service is inactive"
    fi
    echo
    echo "3️⃣  Network Mode:"
    echo "  • NAT only (virbr0 / 192.168.122.0/24)"
    echo
    echo "🔧 ACTIONS TO BE PERFORMED:"
    echo "  1. Install KVM/libvirt related packages"
    echo "  2. Add current user to libvirt group"
    echo "  3. Enable libvirtd / virtlogd services"
    echo "  4. Configure default libvirt network (virbr0 NAT)"
    echo "  5. Verify KVM acceleration and libvirt status"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes will be made"
    fi
  } > "${tmp_info}"

  show_textbox "STEP 04 - KVM/Libvirt install Overview" "${tmp_info}"

  if [[ "${kvm_ok}" == "yes" && "${libvirtd_ok}" == "yes" ]]; then
    if ! whiptail_yesno "STEP 04 - Already configured thing same" "KVM and libvirtd are already in active state.\n\nDo you want to skip this STEP?\n\n(If you select no, it will force re-execution.)" 12 70
    then
      log "User chose to force re-execute STEP 04."
    else
      log "User chose to skip STEP 04 entirely (already configured)."
      return 0
    fi
  fi

  if ! whiptail_yesno "STEP 04 Execution Confirmation" "Do you want to proceed with KVM / Libvirt installation?" 10 60
  then
    log "User canceled STEP 04 execution."
    return 2
  fi

  #######################################
  # 1) package install
  #######################################
  echo "=== Installing KVM/virtualization environment (This may take some time) ==="
  log "[STEP 04] KVM / Libvirt related package installation"
  log "Installing essential packages for building virtualization environment..."

  local packages=(
      "qemu-kvm"
      "libvirt-daemon-system"
      "libvirt-clients"
      "bridge-utils"
      "virt-manager"
      "cpu-checker"
      "qemu-utils"
      "virtinst"      # Additional (PDF guide requirement)
      "genisoimage"   # Additional (for Cloud-init ISO creation)
      "ipset"         # Required for libvirt hooks DNAT (UI port filtering)
    )

  local pkg_count=0
  local total_pkgs=${#packages[@]}
  
  for pkg in "${packages[@]}"; do
    ((pkg_count++))
    echo "=== Installing package $pkg_count/$total_pkgs: $pkg ==="
    log "Installing package: $pkg ($pkg_count/$total_pkgs)"
    run_cmd "sudo DEBIAN_FRONTEND=noninteractive apt install -y ${pkg}" || return $?
    echo "=== $pkg Installation completed ==="
  done
  
  echo "=== All KVM/virtualization package Installation completed ==="

  #######################################
  # 2) Add user to libvirt group
  #######################################
  local current_user
  current_user=$(whoami)
  log "[STEP 04] Add ${current_user} user to libvirt group"
  run_cmd "sudo usermod -aG libvirt ${current_user}" || return $?

  #######################################
  # 3) Enable services
  #######################################
  log "[STEP 04] Enable libvirtd / virtlogd services"
  run_cmd "sudo systemctl enable --now libvirtd" || return $?
  run_cmd "sudo systemctl enable --now virtlogd" || return $?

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

  #######################################
  # 4) default libvirt network configuration (NAT mode only)
  #######################################
  
  if [[ "${net_mode}" == "nat" ]]; then
    # NAT Mode: OpenXDR NAT network XML create
    log "[STEP 04] NAT Mode - OpenXDR NAT network XML create (virbr0/192.168.122.0/24)"
    
    # Remove existing default network
    run_cmd "sudo virsh net-destroy default || true"
    run_cmd "sudo virsh net-undefine default || true"
    
    # OpenXDR methodof  NAT network XML create
    local default_net_xml="${STATE_DIR}/default.xml"
    cat > "${default_net_xml}" <<'EOF'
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
  <firewall>
    <driver name='none'/>
  </firewall>
</network>
EOF
    
    log "NAT network XML file created: ${default_net_xml}"
    
    # Define and activate NAT network
    run_cmd "sudo virsh net-define \"${default_net_xml}\""
    run_cmd "sudo virsh net-autostart default" || return $?
    run_cmd "sudo virsh net-start default" || return $?
    
    # Wait for default network settings to apply (polling)
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      log "[STEP 04] Waiting for default network settings to apply (polling)..."
      if ! wait_for_default_net_desired_state 30 1; then
        log "[STEP 04] Prerequisite validation failed (default network not stabilized) -> rc=1"
        return 1
      fi
      log "[STEP 04] Default network settings applied successfully."
    else
      log "[DRY-RUN] Would wait for default network settings to apply (polling)"
    fi
    
    log "Sensor VM will use virbr0 NAT bridge (192.168.122.0/24)."
    
  else
    log "ERROR: Unknown network mode: ${net_mode}"
    return 1
  fi

  #######################################
  # 5) result verify
  #######################################
  local final_kvm_ok="unknown"
  local final_libvirtd_ok="unknown"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    final_kvm_ok="(DRY-RUN mode)"
    final_libvirtd_ok="(DRY-RUN mode)"
  else
    # Re-check KVM
    if command -v kvm-ok >/dev/null 2>&1; then
      if kvm-ok 2>&1 | grep -q "KVM acceleration can be used"; then
        final_kvm_ok="OK"
      else
        final_kvm_ok="FAIL"
      fi
    fi

    # Re-check libvirtd
    if systemctl is-active --quiet libvirtd; then
      final_libvirtd_ok="OK"
    else
      final_libvirtd_ok="FAIL"
    fi
  fi

  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 04: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
      echo "📊 SIMULATED STATUS:"
      echo "  • KVM availability: ${final_kvm_ok}"
      echo "  • libvirtd service: ${final_libvirtd_ok}"
      echo
      echo "🔧 ACTIONS (SIMULATED):"
      echo "  1. Install KVM/libvirt packages"
      echo "  2. Add current user to libvirt group"
      echo "  3. Enable libvirtd and virtlogd services"
      echo "  4. Configure default libvirt NAT network (virbr0)"
      echo
      echo "⚠️  IMPORTANT NOTES:"
      echo "  • User group changes require logout/login or reboot to take effect"
      echo "  • BIOS/UEFI must have virtualization (VT-x/VT-d) enabled"
      echo "  • KVM acceleration requires hardware virtualization support"
    else
      echo "✅ EXECUTION COMPLETED"
      echo
      echo "📊 INSTALLATION STATUS:"
      echo "  • KVM availability: ${final_kvm_ok}"
      echo "  • libvirtd service: ${final_libvirtd_ok}"
      echo
      echo "📦 PACKAGES INSTALLED:"
      echo "  • qemu-kvm, libvirt-daemon-system, libvirt-clients"
      echo "  • bridge-utils, virt-manager, cpu-checker"
      echo "  • qemu-utils, virtinst, genisoimage"
      echo "  • ipset (required for libvirt hooks DNAT)"
      echo
      echo "👤 USER CONFIGURATION:"
      echo "  • Current user added to libvirt group"
      echo "    (Group changes require logout/login or reboot)"
      echo
      echo "🔧 SERVICE STATUS:"
      echo "  • libvirtd: enabled and started"
      echo "  • virtlogd: enabled and started"
      echo
      echo "🌐 NETWORK CONFIGURATION (NAT Mode):"
      echo "  • OpenXDR NAT network: created and started"
      echo "  • Network: virbr0 (192.168.122.0/24)"
      echo "  • AIO VM will use virbr0 NAT bridge (192.168.122.2)"
      echo "  • Sensor VM will use virbr0 NAT bridge (192.168.122.3)"
      echo
      echo "⚠️  IMPORTANT NOTES:"
      echo "  • User group changes will be applied after next login/reboot"
      echo "  • BIOS/UEFI must have virtualization (VT-x/VT-d) enabled"
      echo "  • Verify KVM with: kvm-ok"
      echo "  • Verify libvirt with: virsh list --all"
      echo
      echo "📝 NEXT STEPS:"
      echo "  • Proceed to STEP 05 (Kernel Tuning)"
      echo "  • After STEP 05 completes, system will reboot automatically"
      echo "  • After reboot, proceed to STEP 06 (libvirt hooks + NTPsec)"
    fi
  } > "${tmp_info}"

  show_textbox "STEP 04 Result Summary" "${tmp_info}"

  log "[STEP 04] KVM / Libvirt install and configuration completed"
  
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 04] KVM/libvirt installation and configuration completed successfully."

  return 0
}


step_05_kernel_tuning() {
  local STEP_ID="05_kernel_tuning"
  local STEP_NAME="05. Kernel Parameters / KSM / Swap Tuning"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 05] Kernel Parameters / KSM / Swap Tuning"
  log "[STEP 05] This step will configure kernel parameters, disable KSM, and optionally disable swap."
  load_config

  local tmp_status="/tmp/xdr_step05_status.txt"

  #######################################
  # 0) Current status check
  #######################################
  local grub_has_iommu="no"
  local ksm_disabled="no"

  # Check IOMMU configuration in GRUB
  if grep -q "intel_iommu=on iommu=pt" /etc/default/grub 2>/dev/null; then
    grub_has_iommu="yes"
  fi

  # Check KSM disable status
  if grep -q "KSM_ENABLED=0" /etc/default/qemu-kvm 2>/dev/null; then
    ksm_disabled="yes"
  fi

  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 05: Kernel Tuning and System Configuration"
    echo "═══════════════════════════════════════════════════════════"
    echo
    echo "📋 CURRENT STATUS:"
    echo
    echo "1️⃣  GRUB IOMMU Configuration:"
    if [[ "${grub_has_iommu}" == "yes" ]]; then
      echo "  ✅ IOMMU parameters already configured"
    else
      echo "  ⚠️  IOMMU parameters not found in GRUB"
    fi
    echo
    echo "2️⃣  KSM (Kernel Same-page Merging) Status:"
    if [[ "${ksm_disabled}" == "yes" ]]; then
      echo "  ✅ KSM is currently disabled"
    else
      echo "  ⚠️  KSM is currently enabled"
    fi
    echo
    echo "3️⃣  Swap Status:"
    if swapon --show 2>/dev/null | grep -q .; then
      echo "  ⚠️  Swap is currently enabled"
    else
      echo "  ✅ Swap is currently disabled"
    fi
    echo
    echo "🔧 ACTIONS TO BE PERFORMED:"
    echo "  1. Add IOMMU parameters to GRUB (intel_iommu=on iommu=pt)"
    echo "  2. Kernel parameter tuning (/etc/sysctl.conf)"
    echo "     - ARP flux prevention configuration"
    echo "     - Memory management optimization"
    echo "  3. Disable KSM (Kernel Same-page Merging)"
    echo "  4. Optional swap disable and cleanup"
    echo
    echo "⚠️  IMPORTANT NOTES:"
    echo "  • System reboot is required to apply GRUB changes"
    echo "  • Auto reboot will occur after this step (if configured)"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes will be made"
    fi
  } > "${tmp_status}"

  show_textbox "STEP 05 - kernel tuning Overview" "${tmp_status}"

  if [[ "${grub_has_iommu}" == "yes" && "${ksm_disabled}" == "yes" ]]; then
    if ! whiptail_yesno "STEP 05 - Already configured thing same" "GRUB IOMMU and KSM configuration is already done.\n\nDo you want to skip this STEP?" 12 70
    then
      log "User chose to force re-execute STEP 05."
    else
      log "User chose to skip STEP 05 entirely (already configured)."
      return 0
    fi
  fi

  if ! whiptail_yesno "STEP 05 Execution Confirmation" "Do you want to proceed with kernel tuning?"
  then
    log "User canceled STEP 05 execution."
    return 2
  fi

  #######################################
  # 1) GRUB configuration
  #######################################
  log "[STEP 05] GRUB configuration - Add IOMMU parameters"

  if [[ "${grub_has_iommu}" == "no" ]]; then
    local grub_file="/etc/default/grub"
    local grub_bak="${grub_file}.$(date +%Y%m%d-%H%M%S).bak"

    if [[ "${DRY_RUN}" -eq 0 && -f "${grub_file}" ]]; then
      cp -a "${grub_file}" "${grub_bak}"
      log "GRUB configuration backup: ${grub_bak}"
    fi

    # Add iommu parameters to GRUB_CMDLINE_LINUX
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] GRUB_CMDLINE_LINUXto 'intel_iommu=on iommu=pt' Additional"
    else
      # Existing GRUB_CMDLINE_LINUX valueto Additional
      sed -i 's/GRUB_CMDLINE_LINUX="/&intel_iommu=on iommu=pt /' "${grub_file}"
    fi

    run_cmd "sudo update-grub" || return $?
  else
    log "[STEP 05] GRUB already has IOMMU configuration → skip GRUB configuration"
  fi

  #######################################
  # 2) Kernel parameter tuning
  #######################################
  log "[STEP 05] Kernel parameter tuning (/etc/sysctl.conf)"

  local sysctl_params="
  # XDR AIO & Sensor Installer kernel tuning (PDF guide compliance)
  # [cite_start]Enable IPv4 packet forwarding [cite: 53-57]
  net.ipv4.ip_forward = 1

  # Memory management optimization (OOM prevention - Maintain recommended)
  vm.min_free_kbytes = 1048576
  "

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Add kernel parameters to /etc/sysctl.conf:\n${sysctl_params}"
  else
    if ! grep -q "# XDR Installer kernel tuning" /etc/sysctl.conf 2>/dev/null; then
      echo "${sysctl_params}" >> /etc/sysctl.conf
      log "Added kernel parameters to /etc/sysctl.conf"
    else
      log "Kernel parameters already exist in /etc/sysctl.conf → skip"
    fi
  fi

  run_cmd "sudo sysctl -p" || return $?

  #######################################
  # 3) Disable KSM
  #######################################
  log "[STEP 05] Disable KSM (Kernel Same-page Merging)"

  if [[ "${ksm_disabled}" == "no" ]]; then
    local qemu_kvm_file="/etc/default/qemu-kvm"
    local qemu_kvm_bak="${qemu_kvm_file}.$(date +%Y%m%d-%H%M%S).bak"

    if [[ "${DRY_RUN}" -eq 0 && -f "${qemu_kvm_file}" ]]; then
      cp -a "${qemu_kvm_file}" "${qemu_kvm_bak}"
      log "qemu-kvm configuration backup: ${qemu_kvm_bak}"
    fi

    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] ${qemu_kvm_file}to KSM_ENABLED=0 configuration"
    else
      if [[ -f "${qemu_kvm_file}" ]]; then
        # If existing KSM_ENABLED line exists, change it, otherwise add
        if grep -q "^KSM_ENABLED=" "${qemu_kvm_file}"; then
          sed -i 's/^KSM_ENABLED=.*/KSM_ENABLED=0/' "${qemu_kvm_file}"
        else
          echo "KSM_ENABLED=0" >> "${qemu_kvm_file}"
        fi
      else
        # If file doesn't exist, create it
        echo "KSM_ENABLED=0" > "${qemu_kvm_file}"
      fi
      log "KSM_ENABLED=0 configuration completed"
    fi
  else
    log "[STEP 05] KSM is already done → skip KSM configuration"
  fi

  #######################################
  # 4) Disable swap and clean up swap files (optional)
  #######################################
  if whiptail_yesno "STEP 05 - Disable Swap" "Do you want to disable swap?\n\nRecommended for performance improvement, but\nmay cause issues if memory is insufficient.\n\nThe following tasks will be performed:\n- Disable all active swap\n- Comment out swap entries in /etc/fstab\n- Remove /swapfile, /swap.img files" 16 70
  then
    log "[STEP 05] Disable swap and clean up swap files"
    
    # 1) Disable all active swap
    run_cmd "sudo swapoff -a" || return $?
    
    # 2) Comment out all swap related lines in /etc/fstab
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Comment out swap lines in /etc/fstab"
    else
      # Comment out lines containing swap type or swap file path
      sed -i '/\sswap\s/ s/^/#/' /etc/fstab
      sed -i '/\/swap/ s/^[^#]/#&/' /etc/fstab
    fi

    # 3) Remove common swap files
    local swap_files=("/swapfile" "/swap.img" "/var/swap" "/swap")
    for swap_file in "${swap_files[@]}"; do
      if [[ -f "${swap_file}" ]]; then
        local size_info=""
        if [[ "${DRY_RUN}" -eq 0 ]]; then
          size_info=$(du -h "${swap_file}" 2>/dev/null | cut -f1 || echo "unknown")
        fi
        log "[STEP 05] Remove swap file: ${swap_file} (size: ${size_info})"
        run_cmd "sudo rm -f \"${swap_file}\""
      fi
    done
    
    # 4) Disable systemd-swap related services (if present)
    if systemctl is-enabled systemd-swap >/dev/null 2>&1; then
      log "[STEP 05] Disable systemd-swap service"
      run_cmd "sudo systemctl disable systemd-swap" || return $?
      run_cmd "sudo systemctl stop systemd-swap" || return $?
    fi
    
    # 5) Check and disable swap related systemctl services
    local swap_services=$(systemctl list-units --type=swap --all --no-legend 2>/dev/null | awk '{print $1}' || true)
    if [[ -n "${swap_services}" ]]; then
      for service in ${swap_services}; do
        if [[ "${service}" =~ \.swap$ ]]; then
          log "[STEP 05] Disable swap unit: ${service}"
          run_cmd "sudo systemctl mask \"${service}\""
        fi
      done
    fi
    
    log "Swap disable and cleanup completed"
  else
    log "User canceled swap disable"
  fi

  #######################################
  # 5) Result Summary
  #######################################
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 05: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
      echo "📊 SIMULATED CONFIGURATION:"
      echo "  • GRUB IOMMU Configuration: Would be applied"
      echo "  • Kernel parameter tuning: Would be applied"
      echo "  • KSM disable: Would be applied"
      echo
      echo "🔧 ACTIONS (SIMULATED):"
      echo "  1. Modify /etc/default/grub (intel_iommu=on iommu=pt)"
      echo "  2. Update /etc/sysctl.conf (ip_forward, min_free_kbytes)"
      echo "  3. Disable KSM (KSM_ENABLED=0)"
      echo "  4. Optional swap disable and cleanup"
      echo
      local swap_status=""
      if swapon --show 2>/dev/null | grep -q .; then
        swap_status="enabled"
      else
        swap_status="disabled"
      fi
      if [[ "${swap_status}" == "enabled" ]]; then
        echo "  • Swap: Would be disabled (swapoff -a, fstab update)"
      else
        echo "  • Swap: Already disabled (no action needed)"
      fi
      echo
      echo "⚠️  IMPORTANT NOTES:"
      echo "  • System reboot is required to apply all configuration changes"
      echo "  • GRUB changes will take effect after reboot"
      echo "  • System will automatically reboot after STEP completion (if configured)"
    else
      echo "✅ EXECUTION COMPLETED"
      echo
      echo "📊 CONFIGURATION APPLIED:"
      echo "  • GRUB IOMMU Configuration: Completed"
      echo "    - /etc/default/grub: IOMMU parameters added"
      echo "    - update-grub: executed"
      echo
      echo "  • Kernel Parameter Tuning: Completed"
      echo "    - /etc/sysctl.conf: updated"
      echo "    - net.ipv4.ip_forward = 1"
      echo "    - vm.min_free_kbytes = 1048576"
      echo "    - sysctl -p: executed"
      echo
      echo "  • KSM Disable: Completed"
      echo "    - /etc/default/qemu-kvm: KSM_ENABLED=0 configured"
      echo
      local swap_status=""
      if swapon --show 2>/dev/null | grep -q .; then
        swap_status="enabled"
      else
        swap_status="disabled"
      fi
      if [[ "${swap_status}" == "disabled" ]]; then
        echo "  • Swap Disable: Completed"
        echo "    - All swap disabled"
        echo "    - /etc/fstab swap entries commented out"
        echo "    - Swap files removed"
        echo "    - systemd-swap service disabled"
      else
        echo "  • Swap: User chose to keep swap enabled"
      fi
      echo
      echo "⚠️  IMPORTANT NOTES:"
      echo "  • System reboot is required to apply all configuration changes"
      echo "  • GRUB changes will take effect after reboot"
      echo "  • System will automatically reboot after STEP completion (if configured)"
      echo
      echo "💡 TIP: After reboot, verify IOMMU with:"
      echo "  dmesg | grep -i iommu"
      echo "  cat /proc/cmdline | grep iommu"
      echo
      echo "📝 NEXT STEPS:"
      echo "  • After reboot, proceed to STEP 06 (libvirt hooks + NTPsec)"
    fi
  } > "${tmp_status}"

  show_textbox "STEP 05 Result Summary" "${tmp_status}"

  log "[STEP 05] kernel tuning configuration completed. Reboot is required."
  
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 05] Kernel tuning configuration completed successfully. Reboot is required for changes to take effect."

  return 0
}


step_06_libvirt_hooks() {
  log "[STEP 06] libvirt Hooks Installation (/etc/libvirt/hooks/network, /etc/libvirt/hooks/qemu)"
  load_config

  # Force NAT mode only
  local net_mode="nat"
  SENSOR_NET_MODE="nat"
  log "[STEP 06] Sensor network mode: ${net_mode} (NAT only)"
  
  # Execute NAT mode only
    log "[STEP 06] NAT Mode - Installing OpenXDR NAT hooks"
    step_06_nat_hooks || return $?

  step_06_ntpsec_only
  return $?
}

step_06_ntpsec_only() {
  load_config

  log "[STEP 06] Configure NTPsec"
  
  local tmp_info="/tmp/xdr_step06_ntpsec_info.txt"
  : > "${tmp_info}"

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

  show_textbox "STEP 06 - NTP status" "${tmp_info}"

  # Temporarily disable set -e to handle cancel gracefully
  set +e
  whiptail_yesno "STEP 06 - confirmation" "Install and configure NTPsec on the host.\n\nProceed?"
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

  run_cmd "sudo apt-get update" || return $?
  run_cmd "sudo apt-get install -y ntpsec" || return $?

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
  # 5) Normalize the CLI-managed NTPsec block and add defaults when absent
  #######################################
  log "[STEP 06] Normalize XDR NTPsec managed block"

  local TAG_BEGIN="# === XDR_NTPSEC_CONFIG_BEGIN ==="
  local TAG_END="# === XDR_NTPSEC_CONFIG_END ==="
  local LEGACY_TAG_BEGIN="# XDR_NTPSEC_CONFIG_BEGIN"
  local LEGACY_TAG_END="# XDR_NTPSEC_CONFIG_END"

  if [[ -f "${NTP_CONF}" ]]; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Would normalize all supported XDR NTPsec marker blocks in ${NTP_CONF} to one canonical pair (${TAG_BEGIN} / ${TAG_END}); append the default block only when no managed block exists."
    else
      if ! sudo python3 - "${NTP_CONF}" <<'PY_NTPSEC_NORMALIZE'
from pathlib import Path
import os
import stat
import sys
import tempfile

path = Path(sys.argv[1])
canonical_begin = "# === XDR_NTPSEC_CONFIG_BEGIN ==="
canonical_end = "# === XDR_NTPSEC_CONFIG_END ==="
legacy_begin = "# XDR_NTPSEC_CONFIG_BEGIN"
legacy_end = "# XDR_NTPSEC_CONFIG_END"
marker_pairs = {
    canonical_begin: canonical_end,
    legacy_begin: legacy_end,
}
begin_tags = set(marker_pairs)
end_tags = set(marker_pairs.values())

def normalized(line):
    return line.replace("\r", "").strip()

original = path.read_text(encoding="utf-8")
lines = original.splitlines(keepends=True)
newline = "\r\n" if "\r\n" in original else "\n"

outside = []
blocks = []
first_insert_at = None
current_begin = None
current_lines = []

for line_number, line in enumerate(lines, 1):
    token = normalized(line)

    if token in begin_tags:
        if current_begin is not None:
            raise SystemExit(
                "Nested NTPsec managed block marker at line {}: {}".format(
                    line_number, token
                )
            )
        current_begin = token
        current_lines = []
        if first_insert_at is None:
            first_insert_at = len(outside)
        continue

    if token in end_tags:
        if current_begin is None:
            raise SystemExit(
                "Orphan NTPsec managed block end marker at line {}: {}".format(
                    line_number, token
                )
            )
        expected_end = marker_pairs[current_begin]
        if token != expected_end:
            raise SystemExit(
                "Mismatched NTPsec managed block markers at line {}: "
                "begin={!r}, end={!r}, expected={!r}".format(
                    line_number, current_begin, token, expected_end
                )
            )
        blocks.append(current_lines)
        current_begin = None
        current_lines = []
        continue

    if current_begin is None:
        outside.append(line)
    else:
        current_lines.append(line)

if current_begin is not None:
    raise SystemExit(
        "Unterminated NTPsec managed block: begin marker {!r}".format(
            current_begin
        )
    )

if not blocks:
    managed_lines = [
        canonical_begin + newline,
        "# Alternate NTP servers (per docs)" + newline,
        "server time1.google.com prefer" + newline,
        "server time2.google.com" + newline,
        "server time3.google.com" + newline,
        "server time4.google.com" + newline,
        "server 0.us.pool.ntp.org" + newline,
        "server 1.us.pool.ntp.org" + newline,
        newline,
        "# Allow large time offsets to be corrected" + newline,
        "tinker panic 0" + newline,
        newline,
        "# Update restrict rule" + newline,
        "restrict default nomodify nopeer noquery notrap" + newline,
        canonical_end + newline,
    ]

    updated = original
    if updated and not updated.endswith(("\n", "\r")):
        updated += newline
    if updated and not updated.endswith(newline + newline):
        updated += newline
    updated += "".join(managed_lines)
    action = "added canonical managed block"
else:
    merged = list(blocks[0])
    seen = {
        normalized(line)
        for line in merged
        if normalized(line)
    }
    additions = []

    for block in blocks[1:]:
        for line in block:
            token = normalized(line)
            if not token or token in seen:
                continue
            additions.append(token + newline)
            seen.add(token)

    if additions:
        if merged and normalized(merged[-1]):
            merged.append(newline)
        merged.extend(additions)

    managed_lines = [canonical_begin + newline]
    for line in merged:
        if line.endswith(("\n", "\r")):
            managed_lines.append(line)
        else:
            managed_lines.append(line + newline)
    managed_lines.append(canonical_end + newline)

    assert first_insert_at is not None
    rebuilt = outside[:first_insert_at] + managed_lines + outside[first_insert_at:]
    updated = "".join(rebuilt)
    action = "normalized {} managed block(s) to one canonical block".format(
        len(blocks)
    )

if updated == original:
    print("XDR NTPsec managed block already canonical; no file change required.")
    raise SystemExit(0)

st = path.stat()
fd, temp_name = tempfile.mkstemp(
    prefix=".{}.".format(path.name),
    dir=str(path.parent),
    text=True,
)
try:
    os.fchmod(fd, stat.S_IMODE(st.st_mode))
    try:
        os.fchown(fd, st.st_uid, st.st_gid)
    except PermissionError:
        current = os.fstat(fd)
        if (current.st_uid, current.st_gid) != (st.st_uid, st.st_gid):
            raise

    with os.fdopen(fd, "w", encoding="utf-8", newline="") as stream:
        fd = None
        stream.write(updated)
        stream.flush()
        os.fsync(stream.fileno())

    os.replace(temp_name, path)
    temp_name = None

    directory_fd = os.open(str(path.parent), os.O_RDONLY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)
finally:
    if fd is not None:
        os.close(fd)
    if temp_name is not None:
        try:
            os.unlink(temp_name)
        except FileNotFoundError:
            pass

print(action + ".")
PY_NTPSEC_NORMALIZE
      then
        log "[ERROR] Failed to normalize XDR NTPsec managed block markers in ${NTP_CONF}. The existing backup was preserved at ${NTP_CONF_BACKUP}."
        return 1
      fi
      log "[STEP 06] XDR NTPsec managed block normalized successfully in ${NTP_CONF}"
    fi
  else
    log "[STEP 06] ${NTP_CONF} missing; cannot configure NTP server settings."
  fi

  #######################################
  # 6) Restart and verify NTPsec
  #######################################
  log "[STEP 06] Restart NTPsec and check status"

  run_cmd "sudo systemctl restart ntpsec" || return $?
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
      echo "   • NTPsec package installation and configuration"
      echo "   • NTPsec service restart and status check"
    else
      echo "✅ STEP 06 Execution Status: SUCCESS"
      echo
      echo "📋 ACTIONS COMPLETED:"
      echo "   • NTPsec package installation and configuration"
      echo "   • NTPsec service restarted and verified"
      echo
      echo "📊 NTPsec CONFIGURATION STATUS:"
      echo "1️⃣  NTPsec Configuration File:"
      if [[ -f "${NTP_CONF}" ]]; then
        echo "     ✅ ${NTP_CONF} updated"
      else
        echo "     ⚠️  ${NTP_CONF} not found"
        echo "     (NTPsec may not be installed)"
      fi
      echo
      echo "2️⃣  NTPsec Service Status:"
      local ntpsec_status
      ntpsec_status=$(systemctl is-active ntpsec 2>/dev/null || echo "")
      if [[ -z "${ntpsec_status}" ]] || [[ "${ntpsec_status}" != "active" ]]; then
        echo "  ⚠️  ntpsec service is inactive"
      else
        echo "  ✅ ntpsec service is active"
      fi
      echo
      echo "3️⃣  NTP Synchronization Status:"
      if command -v ntpq >/dev/null 2>&1; then
        echo "  (ntpq -p output below)"
        ntpq -p 2>/dev/null || echo "  (NTPsec may not be running or not yet synchronized)"
      else
        echo "  (ntpq command not found)"
      fi
      echo
      echo "💡 IMPORTANT NOTES:"
      echo "  • NTPsec synchronization may take a few minutes"
      echo "  • Check /etc/ntpsec/ntp.conf for server settings"
      echo "  • If NTPsec is not synchronized, check network connectivity"
    fi
  } >> "${tmp_info}"

  show_textbox "STEP 06 - NTPsec summary" "${tmp_info}"
}

#######################################
# STEP 06 - NAT Mode (OpenXDR NAT hooks configuration)
#######################################
step_06_nat_hooks() {
  local STEP_ID="06_libvirt_hooks"
  local STEP_NAME="06. libvirt Hooks Installation"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 06 NAT Mode] OpenXDR NAT libvirt Hooks Installation"
  log "[STEP 06] This step will install libvirt hooks for NAT/DNAT configuration and OOM monitoring."

  local tmp_info="${STATE_DIR}/xdr_step06_nat_info.txt"
  : > "${tmp_info}"

  #######################################
  # 0) Current hooks status summary
  #######################################
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 06: NAT Mode libvirt Hooks Installation"
    echo "═══════════════════════════════════════════════════════════"
    echo
    echo "📋 CURRENT STATUS:"
    echo
    echo "1️⃣  Hooks to be installed:"
    echo "  • /etc/libvirt/hooks/network (NAT MASQUERADE)"
    echo "  • /etc/libvirt/hooks/qemu (AIO & Sensor DNAT + OOM monitoring)"
    echo
    echo "2️⃣  VM Network Configuration:"
    echo "  • AIO VM name: aio"
    echo "  • AIO internal IP: 192.168.122.2"
    echo "  • Sensor VM name: mds"
    echo "  • Sensor internal IP: 192.168.122.3"
    echo "  • NAT bridge: virbr0 (192.168.122.0/24)"
    echo "  • External interface: mgt"
    echo
    echo "3️⃣  DNAT Port Forwarding:"
    echo "  • AIO: SSH(2222), UI(80,443), TCP(6640-6648,8443,8888,8889), UDP(162)"
    echo "  • Sensor: SSH(2223), sensor forwarder ports"
    echo
    echo "🔧 ACTIONS TO BE PERFORMED:"
    echo "  1. Create/update libvirt hook scripts"
    echo "  2. Configure DNAT rules for AIO/Sensor"
    echo "  3. Enable OOM monitoring helper scripts"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes will be made"
    fi
  } > "${tmp_info}"

  show_textbox "STEP 06 NAT Mode - Installation Overview" "${tmp_info}"

  if ! whiptail_yesno "STEP 06 NAT Mode Execution Confirmation" "Apply NAT mode hooks and DNAT rules now?\n\n✅ /etc/libvirt/hooks/network + /etc/libvirt/hooks/qemu\n✅ AIO (aio) DNAT rules\n✅ Sensor (mds) DNAT rules\n✅ OOM monitoring scripts\n\nContinue?" 16 70
  then
    log "User canceled STEP 06 NAT Mode execution."
    return 2
  fi

  #######################################
  # 1) /etc/libvirt/hooks Create directory
  #######################################
  log "[STEP 06 NAT Mode] /etc/libvirt/hooks Create directory"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Create /etc/libvirt/hooks directory"
  else
    sudo mkdir -p /etc/libvirt/hooks
  fi

  #######################################
  # 2) /etc/libvirt/hooks/network create (OpenXDR method)
  #######################################
  local HOOK_NET="/etc/libvirt/hooks/network"
  local HOOK_NET_BAK="/etc/libvirt/hooks/network.backup.$(date +%Y%m%d-%H%M%S)"

  log "[STEP 06 NAT Mode] ${HOOK_NET} create (NAT MASQUERADE)"

  if [[ -f "${HOOK_NET}" ]]; then
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      sudo cp -a "${HOOK_NET}" "${HOOK_NET_BAK}"
      log "Backed up existing ${HOOK_NET} to ${HOOK_NET_BAK}."
    else
      log "[DRY-RUN] Would backup existing ${HOOK_NET} to ${HOOK_NET_BAK}"
    fi
  fi

  local net_hook_content
  net_hook_content=$(cat <<'EOF'
#!/bin/bash
# XDR Sensor NAT Mode - Network Hook
# Based on OpenXDR NAT configuration

if [ "$1" = "default" ]; then
    MGT_BR_NET='192.168.122.0/24'
    MGT_BR_IP='192.168.122.1'
    MGT_BR_DEV='virbr0'
    RT='rt_mgt'

    if [ "$2" = "stopped" ] || [ "$2" = "reconnect" ]; then
        ip route del $MGT_BR_NET via $MGT_BR_IP dev $MGT_BR_DEV table $RT 2>/dev/null || true
        ip rule del from $MGT_BR_NET table $RT 2>/dev/null || true
        # Remove MASQUERADE rule
        iptables -t nat -D POSTROUTING -s $MGT_BR_NET ! -d $MGT_BR_NET -j MASQUERADE 2>/dev/null || true
    fi

    if [ "$2" = "started" ] || [ "$2" = "reconnect" ]; then
        ip route add $MGT_BR_NET via $MGT_BR_IP dev $MGT_BR_DEV table $RT 2>/dev/null || true
        ip rule add from $MGT_BR_NET table $RT 2>/dev/null || true
        # MASQUERADE rule Additional
        iptables -t nat -I POSTROUTING -s $MGT_BR_NET ! -d $MGT_BR_NET -j MASQUERADE
    fi
fi
EOF
)

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would write NAT network hook content to ${HOOK_NET}"
  else
    printf "%s\n" "${net_hook_content}" | sudo tee "${HOOK_NET}" >/dev/null
    sudo chmod +x "${HOOK_NET}"
  fi

  #######################################
  # 3) Create /etc/libvirt/hooks/qemu (for Sensor VM + OOM monitoring)
  #######################################
  local HOOK_QEMU="/etc/libvirt/hooks/qemu"
  local HOOK_QEMU_BAK="/etc/libvirt/hooks/qemu.backup.$(date +%Y%m%d-%H%M%S)"

  log "[STEP 06 NAT Mode] Creating ${HOOK_QEMU} (AIO & Sensor DNAT + OOM monitoring)"

  if [[ -f "${HOOK_QEMU}" ]]; then
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      sudo cp -a "${HOOK_QEMU}" "${HOOK_QEMU_BAK}"
      log "Backed up existing ${HOOK_QEMU} to ${HOOK_QEMU_BAK}."
    else
      log "[DRY-RUN] Would backup existing ${HOOK_QEMU} to ${HOOK_QEMU_BAK}"
    fi
  fi

  local qemu_hook_content
  qemu_hook_content=$(cat <<'EOF'
#!/bin/bash
# Last Update: 2025-12-06 (AIO-Sensor unified)
# AIO + Sensor (mds) NAT / forwarding configuration

# UI exception list (internal management IP addresses of AIO, mds)
UI_EXC_LIST=(192.168.122.2 192.168.122.3)
IPSET_UI='ui'

# Create ipset ui if missing + add exception IPs
# Note: ipset package must be installed (STEP 04)
if command -v ipset >/dev/null 2>&1; then
  IPSET_CONFIG=$(echo -n $(ipset list $IPSET_UI 2>/dev/null))
  if ! [[ $IPSET_CONFIG =~ $IPSET_UI ]]; then
    if ipset create $IPSET_UI hash:ip 2>/dev/null; then
      for IP in ${UI_EXC_LIST[@]}; do
        ipset add $IPSET_UI $IP 2>/dev/null || true
      done
    else
      echo "ERROR: Failed to create ipset '$IPSET_UI'. UI port DNAT rules may not work correctly." >&2
      echo "Please check: sudo ipset list" >&2
    fi
  fi
else
  echo "WARNING: ipset command not found. UI port DNAT rules may not work correctly." >&2
  echo "Please install ipset package: sudo apt install -y ipset" >&2
  echo "Then re-run: sudo /etc/libvirt/hooks/qemu aio reconnect" >&2
fi

########################
# aio NAT / forwarding
########################
if [ "${1}" = "aio" ]; then
  GUEST_IP=192.168.122.2
  HOST_SSH_PORT=2222
  GUEST_SSH_PORT=22
  UI_PORTS=(80 443)
  TCP_PORTS=(6640 6641 6642 6643 6644 6645 6646 6647 6648 8443 8888 8889)
  UDP_PORTS=(162)
  BRIDGE='virbr0'
  MGT_INTF='mgt'

  if [ "${2}" = "stopped" ] || [ "${2}" = "reconnect" ]; then
    /sbin/iptables -D FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT
    /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT
    for PORT in ${TCP_PORTS[@]}; do
      /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
    done
    for PORT in ${UDP_PORTS[@]}; do
      /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
    done
    for PORT in ${UI_PORTS[@]}; do
      /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p tcp -m set ! --match-set $IPSET_UI src --dport $PORT -j DNAT --to $GUEST_IP:$PORT
    done
    # Remove additional DNAT for AIO Web UI via hostmgmt
    /sbin/iptables -t nat -D PREROUTING -i hostmgmt -p tcp --dport 443 -j DNAT --to $GUEST_IP:443 2>/dev/null || true
  fi

  if [ "${2}" = "start" ] || [ "${2}" = "reconnect" ]; then
    /sbin/iptables -I FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT
    /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT
    for PORT in ${TCP_PORTS[@]}; do
      /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
    done
    for PORT in ${UDP_PORTS[@]}; do
      /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
    done
    for PORT in ${UI_PORTS[@]}; do
      /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p tcp -m set ! --match-set $IPSET_UI src --dport $PORT -j DNAT --to $GUEST_IP:$PORT
    done
    # Additional DNAT for AIO Web UI via hostmgmt (HTTPS only)
    if ! /sbin/iptables -t nat -C PREROUTING -i hostmgmt -p tcp --dport 443 -j DNAT --to $GUEST_IP:443 2>/dev/null; then
      /sbin/iptables -t nat -I PREROUTING -i hostmgmt -p tcp --dport 443 -j DNAT --to $GUEST_IP:443
    fi
    # save last known good pid
    /usr/bin/last_known_good_pid ${1} > /dev/null 2>&1 &
  fi
fi

########################
# mds NAT / forwarding
########################
if [ "${1}" = "mds" ]; then
  GUEST_IP=192.168.122.3
  HOST_SSH_PORT=2223
  GUEST_SSH_PORT=22
  TCP_PORTS=(514 2055 5000:6000)
  VXLAN_PORTS=(4789 8472)
  UDP_PORTS=(514 2055 5000:6000)
  BRIDGE='virbr0'
  MGT_INTF='mgt'

  if [ "${2}" = "stopped" ] || [ "${2}" = "reconnect" ]; then
    /sbin/iptables -D FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT
    /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT
    for PORT in ${TCP_PORTS[@]}; do
      if [[ $PORT =~ ":" ]]; then
        DNAT_PORT=$(echo $PORT | tr -s ":" "-")
        /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$DNAT_PORT
      else
        /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
      fi
    done

    for PORT in ${UDP_PORTS[@]}; do
      if [[ $PORT =~ ":" ]]; then
        DNAT_PORT=$(echo $PORT | tr -s ":" "-")
        /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$DNAT_PORT
      else
        /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
      fi
    done
    for PORT in ${VXLAN_PORTS[@]}; do
      /sbin/iptables -t nat -D PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
    done
  fi

  if [ "${2}" = "start" ] || [ "${2}" = "reconnect" ]; then
    /sbin/iptables -I FORWARD -o $BRIDGE -d $GUEST_IP -j ACCEPT
    /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $HOST_SSH_PORT -j DNAT --to $GUEST_IP:$GUEST_SSH_PORT
    for PORT in ${TCP_PORTS[@]}; do
      if [[ $PORT =~ ":" ]]; then
        DNAT_PORT=$(echo $PORT | tr -s ":" "-")
        /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$DNAT_PORT
      else
        /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p tcp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
      fi
    done

    for PORT in ${UDP_PORTS[@]}; do
      if [[ $PORT =~ ":" ]]; then
        DNAT_PORT=$(echo $PORT | tr -s ":" "-")
        /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$DNAT_PORT
      else
        /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
      fi
    done
    for PORT in ${VXLAN_PORTS[@]}; do
      /sbin/iptables -t nat -I PREROUTING -i $MGT_INTF -p udp ! -s ${GUEST_IP} --dport $PORT -j DNAT --to $GUEST_IP:$PORT
    done
    # save last known good pid
    /usr/bin/last_known_good_pid ${1} > /dev/null 2>&1 &
  fi
fi
EOF
)

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Would write AIO & Sensor DNAT + OOM monitoring content to ${HOOK_QEMU}"
  else
    printf "%s\n" "${qemu_hook_content}" | sudo tee "${HOOK_QEMU}" >/dev/null
    sudo chmod +x "${HOOK_QEMU}"
  fi

  #######################################
  # 4) Install OOM recovery scripts (last_known_good_pid, check_vm_state)
  #######################################
  log "[STEP 06 NAT Mode] Installing OOM recovery scripts (last_known_good_pid, check_vm_state)"

  local _DRY="${DRY_RUN:-0}"

  # 1) Create /usr/bin/last_known_good_pid (per docs)
  log "[STEP 06 NAT Mode] Creating /usr/bin/last_known_good_pid script"
  if [[ "${_DRY}" -eq 1 ]]; then
    log "[DRY-RUN] Would create /usr/bin/last_known_good_pid script"
  else
    local last_known_good_pid_content
    last_known_good_pid_content=$(cat <<'EOF'
#!/bin/bash
VM_NAME=$1
RUN_DIR=/var/run/libvirt/qemu
RETRY=60 # timeout 5 minutes

for i in $(seq 1 $RETRY); do
    if [ -e ${RUN_DIR}/${VM_NAME}.pid ]; then
        cp ${RUN_DIR}/${VM_NAME}.pid ${RUN_DIR}/${VM_NAME}.lkg
        exit 0
    else
        sleep 5
    fi
done

exit 1
EOF
)
    printf "%s\n" "${last_known_good_pid_content}" | run_cmd "sudo tee /usr/bin/last_known_good_pid >/dev/null"
    run_cmd "sudo chmod +x /usr/bin/last_known_good_pid" || return $?
  fi

  # 2) Create /usr/bin/check_vm_state (per docs)
  log "[STEP 06 NAT Mode] Creating /usr/bin/check_vm_state script"
  if [[ "${_DRY}" -eq 1 ]]; then
    log "[DRY-RUN] Would create /usr/bin/check_vm_state script"
  else
    local check_vm_state_content
    check_vm_state_content=$(cat <<'EOF'
#!/bin/bash
VM_LIST=(aio mds)
RUN_DIR=/var/run/libvirt/qemu

for VM in ${VM_LIST[@]}; do
    # Detect if VM is down (.xml and .pid absent)
    if [ ! -e ${RUN_DIR}/${VM}.xml -a ! -e ${RUN_DIR}/${VM}.pid ]; then
        if [ -e ${RUN_DIR}/${VM}.lkg ]; then
            LKG_PID=$(cat ${RUN_DIR}/${VM}.lkg)

            # Check dmesg to see if OOM-killer killed that PID
            if dmesg | grep "Out of memory: Kill process $LKG_PID" > /dev/null 2>&1; then
                virsh start $VM
            fi
        fi
    fi
done

exit 0
EOF
)
    printf "%s\n" "${check_vm_state_content}" | run_cmd "sudo tee /usr/bin/check_vm_state >/dev/null"
    run_cmd "sudo chmod +x /usr/bin/check_vm_state" || return $?
  fi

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
    run_cmd "sudo crontab ${tmp_cron}" || return $?
    rm -f "${tmp_cron}"

    if [[ "${added_flag}" = "1" ]]; then
      log "[STEP 06 NAT Mode] Added/updated SHELL=/bin/bash and check_vm_state entries in root crontab."
    else
      log "[STEP 06 NAT Mode] root crontab already has SHELL=/bin/bash and check_vm_state entries."
    fi
  fi

  #######################################
  # 5) Completed message
  #######################################
  local summary
  summary=$(cat <<EOF
═══════════════════════════════════════════════════════════
  STEP 06: NAT Mode Hooks - Complete
═══════════════════════════════════════════════════════════

✅ INSTALLATION STATUS:
  • NAT libvirt hooks installed successfully
  • OOM monitoring scripts installed

📦 INSTALLED HOOKS:
  • /etc/libvirt/hooks/network (NAT MASQUERADE)
  • /etc/libvirt/hooks/qemu (AIO & Sensor DNAT + OOM monitoring)

🌐 VM NETWORK CONFIGURATION:
  • AIO VM: aio (192.168.122.2)
  • Sensor VM: mds (192.168.122.3)
  • NAT bridge: virbr0 (192.168.122.0/24)
  • External access: DNAT via mgt interface

🔐 DNAT PORTS:
  • AIO: SSH(2222), UI(80,443), TCP(6640-6648,8443,8888,8889), UDP(162)
  • Sensor: SSH(2223), sensor forwarder ports

📝 NEXT STEPS:
  • Restart libvirtd for hooks to take effect
  • Proceed to STEP 07 (LVM Storage Configuration)
EOF
)

  whiptail_msgbox "STEP 06 NAT Mode Completed" "${summary}" 18 80

  log "[STEP 06 NAT Mode] NAT libvirt hooks installation completed"
  
  # Display DNAT verification commands
  log "[STEP 06] DNAT verification commands:"
  log "  • Check iptables DNAT rules: sudo iptables -t nat -L PREROUTING -v -n | grep -E '(443|2222|80)'"
  log "  • Check FORWARD rules: sudo iptables -L FORWARD -v -n | grep virbr0"
  log "  • Check mgt interface: ip link show mgt"
  log "  • Check ipset: sudo ipset list ui"
  log "  • Check libvirt hooks: ls -la /etc/libvirt/hooks/"
  log "  • Manually trigger hook (if needed): sudo /etc/libvirt/hooks/qemu aio reconnect"
  
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 06] Libvirt hooks installation completed successfully. DNAT and OOM monitoring are configured."

  return 0
}


step_07_lvm_storage() {
  local STEP_ID="07_lvm_storage"
  local STEP_NAME="07. LVM Storage Configuration (AIO)"

  log "[STEP 07] Start LVM storage configuration (AIO)"

  load_config

  local _DRY_RUN="${DRY_RUN:-0}"
  local AIO_HOSTNAME="${AIO_HOSTNAME:-aio}"
  local AIO_INSTALL_DIR="${AIO_INSTALL_DIR:-/stellar/aio}"
  local AIO_IMAGE_DIR="${AIO_INSTALL_DIR}/images"

  # Auto-detect OS VG name
  local root_dev
  root_dev=$(findmnt -n -o SOURCE /)

  local UBUNTU_VG
  # Extract VG name containing root device via lvs (trim spaces)
  UBUNTU_VG=$(sudo lvs --noheadings -o vg_name "${root_dev}" 2>/dev/null | awk '{print $1}')

  # Fallback to default on detection failure
  if [[ -z "${UBUNTU_VG}" ]]; then
    log "[ERROR] Root filesystem is not on an identifiable LVM VG; refusing to guess a storage target."
    return 1
  else
    log "[STEP 07] Detected OS VG name: ${UBUNTU_VG}"
  fi

  local AIO_ROOT_LV="lv_aio_root"
  local ES_VG="vg_aio"
  local ES_LV="lv_aio"

  # Debug: Log DATA_SSD_LIST value after load_config
  log "[STEP 07] DATA_SSD_LIST value after load_config: '${DATA_SSD_LIST:-<empty>}'"
  
  # Check if DATA_SSD_LIST is empty or contains only whitespace
  # Also check if it's unset or empty string
  local data_ssd_list_trimmed
  data_ssd_list_trimmed="${DATA_SSD_LIST// /}"
  data_ssd_list_trimmed="${data_ssd_list_trimmed//	/}"  # Remove tabs too
  
  if [[ -z "${DATA_SSD_LIST:-}" ]] || [[ -z "${data_ssd_list_trimmed}" ]]; then
    log "[STEP 07] ERROR: DATA_SSD_LIST is empty or contains only whitespace"
    log "[STEP 07] Current CONFIG_FILE: ${CONFIG_FILE}"
    if [[ -f "${CONFIG_FILE}" ]]; then
      log "[STEP 07] CONFIG_FILE exists, checking contents..."
      local config_data_ssd
      config_data_ssd=$(grep "^DATA_SSD_LIST=" "${CONFIG_FILE}" | cut -d'=' -f2- | tr -d '"' || echo "")
      log "[STEP 07] DATA_SSD_LIST from CONFIG_FILE: '${config_data_ssd}'"
      if [[ -n "${config_data_ssd}" ]]; then
        log "[STEP 07] WARNING: DATA_SSD_LIST exists in CONFIG_FILE but was not loaded properly"
        log "[STEP 07] Attempting to reload from CONFIG_FILE..."
        # Try to reload the specific variable
        eval "$(grep "^DATA_SSD_LIST=" "${CONFIG_FILE}")"
        log "[STEP 07] DATA_SSD_LIST after manual reload: '${DATA_SSD_LIST:-<empty>}'"
        # Re-check after manual reload
        data_ssd_list_trimmed="${DATA_SSD_LIST// /}"
        data_ssd_list_trimmed="${data_ssd_list_trimmed//	/}"
        if [[ -z "${DATA_SSD_LIST:-}" ]] || [[ -z "${data_ssd_list_trimmed}" ]]; then
          log "[STEP 07] ERROR: DATA_SSD_LIST still empty after manual reload"
        else
          log "[STEP 07] SUCCESS: DATA_SSD_LIST loaded after manual reload: ${DATA_SSD_LIST}"
        fi
      else
        log "[STEP 07] DATA_SSD_LIST not found in CONFIG_FILE or is empty"
      fi
    else
      log "[STEP 07] CONFIG_FILE does not exist: ${CONFIG_FILE}"
    fi
    
    # Final check after potential manual reload
    data_ssd_list_trimmed="${DATA_SSD_LIST// /}"
    data_ssd_list_trimmed="${data_ssd_list_trimmed//	/}"
    if [[ -z "${DATA_SSD_LIST:-}" ]] || [[ -z "${data_ssd_list_trimmed}" ]]; then
      whiptail_msgbox "STEP 07 - data disks not set" "DATA_SSD_LIST is empty or not configured.\n\nPlease re-run STEP 01 to select data disks.\n\nCurrent value: '${DATA_SSD_LIST:-<empty>}'\n\nCONFIG_FILE: ${CONFIG_FILE}" 16 70
      log "DATA_SSD_LIST empty; cannot proceed with STEP 07."
      return 1
    fi
  fi
  
  log "[STEP 07] DATA_SSD_LIST is set: ${DATA_SSD_LIST}"

  # Reject mounted, removable, stale, or partially selected multi-PV VGs.
  if ! installer_verify_wipe_scope "${DATA_SSD_LIST}"; then
    whiptail_msgbox "STEP 07 - Unsafe disk selection" "Storage safety validation failed. Check mounts, PV/VG membership and disk selection before continuing." 15 85
    return 1
  fi

  # Validate saved data-disk selections before running any destructive commands.
  # This prevents a stale config from selecting the Ubuntu OS disk or virtual media.
  local selected_disk disk_fields disk_type disk_bytes disk_rm disk_ro
  for selected_disk in ${DATA_SSD_LIST}; do
    if [[ ! "${selected_disk}" =~ ^[a-zA-Z0-9_-]+$ ]] || [[ ! -b "/dev/${selected_disk}" ]]; then
      log "[ERROR] Invalid or missing data disk: ${selected_disk}"
      return 1
    fi
    disk_fields=$(lsblk -dn -b -o TYPE,SIZE,RM,RO "/dev/${selected_disk}" 2>/dev/null || true)
    read -r disk_type disk_bytes disk_rm disk_ro <<< "${disk_fields}"
    if [[ "${disk_type}" != "disk" || ! "${disk_bytes}" =~ ^[0-9]+$ || "${disk_bytes}" -eq 0 || "${disk_rm}" != "0" || "${disk_ro}" != "0" ]]; then
      log "[ERROR] Data disk is not a writable non-removable physical disk: /dev/${selected_disk}"
      return 1
    fi
    if lsblk -rn -o MOUNTPOINT "/dev/${selected_disk}" | grep -qE '^(/|/boot|/boot/efi)$'; then
      log "[ERROR] Selected disk /dev/${selected_disk} hosts the running OS. Aborting."
      return 1
    fi
  done

  #######################################
  # If LVM/mounts seem present, ask to skip
  #######################################
  local already_lvm=0

  # ES_VG, UBUNTU_VG, AIO_ROOT_LV are predefined above
  if vgs "${ES_VG}" >/dev/null 2>&1 && \
     lvs "${UBUNTU_VG}/${AIO_ROOT_LV}" >/dev/null 2>&1; then
    # Also check /stellar/aio mount
    if mount | grep -qE "on /stellar/aio "; then
      already_lvm=1
    fi
  fi

  if [[ "${already_lvm}" -eq 1 ]]; then
    if whiptail_yesno "STEP 07 - appears already configured" "vg_aio / lv_aio and ${UBUNTU_VG}/${AIO_ROOT_LV}\nplus /stellar/aio mount already exist.\n\nThis STEP recreates disk partitions and should not normally be rerun.\n\nSkip this STEP?"
    then
      log "User skipped STEP 07 because it appears already configured."
      return 0
    fi
    log "User chose to rerun STEP 07 anyway. (WARNING: existing data may be destroyed)"
  fi

  #######################################
  # Verify selected disks + destructive action warning
  #######################################
  local tmp_info="/tmp/xdr_step07_disks.txt"
  : > "${tmp_info}"
  echo "[Selected data disk list]" >> "${tmp_info}"
  for d in ${DATA_SSD_LIST}; do
    {
      echo
      echo "=== /dev/${d} ==="
      lsblk "/dev/${d}" -o NAME,SIZE,TYPE,MOUNTPOINT
    } >> "${tmp_info}" 2>&1
  done

  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 07: LVM Storage Configuration - Pre-Execution"
    echo "═══════════════════════════════════════════════════════════"
    echo
    echo "⚠️  DESTRUCTIVE OPERATION WARNING:"
    echo "  • All existing partitions and data on the following disks"
    echo "    will be PERMANENTLY DELETED:"
    for d in ${DATA_SSD_LIST}; do
      echo "    - /dev/${d}"
    done
    echo
    echo "🔧 ACTIONS TO BE PERFORMED:"
    echo "  1. Remove all existing LVM structures (PV/VG/LV)"
    echo "  2. Wipe all filesystem signatures"
    echo "  3. Create GPT partition table"
    echo "  4. Create single partition on each disk"
    echo "  5. Create Physical Volumes (PV)"
    echo "  6. Create Volume Groups (VG):"
    echo "     - vg_aio (for ES data storage)"
    echo "     - ${UBUNTU_VG} (for AIO root volume)"
    echo "     Note: Sensor root volume will be created in ${UBUNTU_VG} during STEP 10"
    echo "  7. Create Logical Volumes (LV) for AIO:"
    echo "     - lv_aio (ES data for AIO)"
    echo "     - ${AIO_ROOT_LV} (AIO root, 545GB)"
    echo "     Note: Sensor LV (lv_sensor_root_mds) will be created during STEP 10"
    echo "  8. Format volumes with ext4"
    echo "  9. Mount volume at /stellar/aio (AIO root)"
    echo "     Note: Sensor mount (/var/lib/libvirt/images/mds) will be configured during STEP 10"
    echo "  10. Add entry to /etc/fstab"
    echo "  11. Set ownership to stellar:stellar"
    echo
    echo "💡 IMPORTANT NOTES:"
    echo "  • This operation is IRREVERSIBLE"
    echo "  • All data on selected disks will be lost"
    echo "  • Ensure you have backups if needed"
    echo "  • OS disk is automatically excluded from selection"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes will be made"
    fi
  } > "${tmp_info}"

  show_textbox "STEP 07 - Pre-execution warning and actions" "${tmp_info}"

  if ! whiptail_yesno "STEP 07 - WARNING" "All existing partitions/data on /dev/${DATA_SSD_LIST}\nwill be deleted and used exclusively for LVM.\n\nThis operation is IRREVERSIBLE.\n\nContinue?"
  then
    log "User canceled STEP 07 disk initialization."
    return 2
  fi

  #######################################
  # If an existing AIO VM is present, require explicit typed confirmation before removal.
  if virsh dominfo "${AIO_HOSTNAME}" >/dev/null 2>&1; then
    if ! confirm_destroy_vm "${AIO_HOSTNAME}" "STEP 07 - LVM Storage"; then
      log "[STEP 07] Existing ${AIO_HOSTNAME} VM was kept; LVM reconfiguration canceled."
      return 2
    fi

    log "[STEP 07] Exact confirmation received. Destroying and undefining ${AIO_HOSTNAME} before LVM configuration."
    if [[ "${_DRY_RUN}" -eq 1 ]]; then
      echo "[DRY_RUN] virsh destroy ${AIO_HOSTNAME} || true"
      echo "[DRY_RUN] virsh undefine ${AIO_HOSTNAME} --nvram || virsh undefine ${AIO_HOSTNAME} || true"
      echo "[DRY_RUN] rm -rf '${AIO_IMAGE_DIR}/${AIO_HOSTNAME}' || true"
    else
      virsh destroy "${AIO_HOSTNAME}" >/dev/null 2>&1 || true
      virsh undefine "${AIO_HOSTNAME}" --nvram >/dev/null 2>&1 || virsh undefine "${AIO_HOSTNAME}" >/dev/null 2>&1 || true
      if [ -d "${AIO_IMAGE_DIR}/${AIO_HOSTNAME}" ]; then
        sudo rm -rf "${AIO_IMAGE_DIR:?}/${AIO_HOSTNAME}" 2>/dev/null || true
      fi
    fi
  fi

  # 0-5) Remove all existing LVM/VG/LV on selected disks
  #######################################
  log "[STEP 07] Removing existing LVM metadata (LV/VG/PV) from selected disks."

  local disk pv vg_name pv_list_for_disk part
  # LVM allows: a-z A-Z 0-9 . _ - +
  # Orphaned PVs may report invalid names like "[unknown]" when metadata is missing.
  local vg_name_re='^[A-Za-z0-9._+-]+$'

  for disk in ${DATA_SSD_LIST}; do
    log "[STEP 07] Cleaning existing LVM structures on /dev/${disk}"

    # List PVs on this disk (includes /dev/sdb, /dev/sdb1, etc.)
    pv_list_for_disk=$(sudo pvs --noheadings -o pv_name 2>/dev/null \
                         | awk "\$1 ~ /^\\/dev\\/${disk}(p?[0-9]+)?\$/ {print \$1}")

    for pv in ${pv_list_for_disk}; do
      vg_name=$(sudo pvs --noheadings -o vg_name "${pv}" 2>/dev/null | awk '{print $1}')

      if [[ -n "${vg_name}" && "${vg_name}" != "-" ]]; then
        if [[ "${vg_name}" =~ ${vg_name_re} ]]; then
          log "[STEP 07] PV ${pv} belongs to VG ${vg_name} → removing LV/VG"

          # Remove all LVs in VG (ignore errors if repeated)
          run_cmd "sudo lvremove -y ${vg_name} || true"

          # Remove VG (ignore if already removed)
          run_cmd "sudo vgremove -y ${vg_name} || true"
        else
          log "[STEP 07] PV ${pv} reports invalid/orphaned VG name '${vg_name}' → skip lv/vgremove, force-clear PV"
        fi
      fi

      # Remove PV metadata (force twice for orphaned PVs with missing VG metadata)
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        run_cmd "sudo pvremove -y ${pv}" || return $?
      elif ! sudo pvremove -y "${pv}" >/dev/null 2>&1; then
        log "[STEP 07] Normal pvremove failed on ${pv} → retry with --force --force"
        run_cmd "sudo pvremove --force --force -y ${pv} || true"
      else
        log "[STEP 07] Removed PV label on ${pv}"
      fi
    done

    # Wipe signatures on existing partitions first (LVM labels live on the partition,
    # typically near the 1MiB start; wiping only the whole-disk GPT is not enough)
    for part in "/dev/${disk}"[0-9]* "/dev/${disk}"p[0-9]*; do
      [[ -b "${part}" ]] || continue
      log "[STEP 07] Running wipefs on ${part}"
      run_cmd "sudo wipefs -a ${part} || true"
      # Clear residual LVM header area so a recreated partition at 1MiB does not reuse it
      run_cmd "sudo dd if=/dev/zero of=${part} bs=1M count=4 status=none conv=fsync || true"
    done

    # Wipe remaining filesystem/partition signatures on disk
    log "[STEP 07] Running wipefs on /dev/${disk}"
    run_cmd "sudo wipefs -a /dev/${disk} || true"
  done

  # Refresh LVM device cache after forced cleanup
  run_cmd "sudo vgscan --cache || true"
  run_cmd "sudo pvscan --cache || true"

  #######################################
  # 1) Create GPT label + single partition on each disk
  #######################################
  log "[STEP 07] Create GPT label and partition"

  local d
  for d in ${DATA_SSD_LIST}; do
    run_cmd "sudo parted -s /dev/${d} mklabel gpt" || return $?
    run_cmd "sudo parted -s /dev/${d} mkpart primary ext4 1MiB 100%" || return $?
  done

  # Ensure kernel/udev sees new partitions before pvcreate
  for d in ${DATA_SSD_LIST}; do
    run_cmd "sudo partprobe /dev/${d} || true"
  done
  run_cmd "sudo udevadm settle || true"

  # Wait for partition device nodes (sdb1 or nvme0n1p1) to appear.
  local first_partition
  for d in ${DATA_SSD_LIST}; do
    first_partition=$(disk_first_partition_path "${d}") || return 1
    if [[ "${DRY_RUN}" -eq 0 ]]; then
      for _ in {1..10}; do
        [[ -b "${first_partition}" ]] && break
        sleep 0.3
      done
      if [[ ! -b "${first_partition}" ]]; then
        log "[ERROR] Newly created partition did not appear: ${first_partition}"
        return 1
      fi
    fi
  done

  # New partitions may still expose stale LVM labels at the same 1MiB offset.
  # Clear signatures before pvcreate so orphaned metadata cannot block initialization.
  log "[STEP 07] Clear residual signatures on new partitions before pvcreate"
  for d in ${DATA_SSD_LIST}; do
    first_partition=$(disk_first_partition_path "${d}") || return 1
    if [[ "${DRY_RUN}" -eq 1 || -b "${first_partition}" ]]; then
      run_cmd "sudo wipefs -a ${first_partition} || true"
      run_cmd "sudo dd if=/dev/zero of=${first_partition} bs=1M count=4 status=none conv=fsync || true"
    fi
  done
  run_cmd "sudo vgscan --cache || true"
  run_cmd "sudo pvscan --cache || true"

  #######################################
  # 2) Create PV / VG / LV (for ES data)
  #######################################
  log "[STEP 07] Create ES-only VG/LV (vg_aio / lv_aio)"

  local pv_list=""
  local stripe_count=0
  for d in ${DATA_SSD_LIST}; do
    first_partition=$(disk_first_partition_path "${d}") || return 1
    pv_list+=" ${first_partition}"
    ((stripe_count++))
  done

  # pvcreate (-ff covers any remaining orphaned PV labels)
  if ! run_cmd "sudo pvcreate${pv_list}"; then
    log "[STEP 07] pvcreate failed → retry with --force --force"
    run_cmd "sudo pvcreate --force --force${pv_list}" || return $?
  fi

  # vgcreate vg_aio
  run_cmd "sudo vgcreate ${ES_VG}${pv_list}" || return $?

  # lvcreate --extents 100%FREE --stripes <N> --name lv_aio vg_aio
  run_cmd "sudo lvcreate --extents 100%FREE --stripes ${stripe_count} --name ${ES_LV} ${ES_VG}" || return $?

  #######################################
  # 3) Create AIO Root LV (ubuntu-vg)
  #######################################
  log "[STEP 07] Create AIO Root LV (${UBUNTU_VG}/${AIO_ROOT_LV})"

  local required_lv_mib=0
  if ! lvs "${UBUNTU_VG}/${AIO_ROOT_LV}" >/dev/null 2>&1; then
    required_lv_mib=$((545 * 1024))
  fi

  if [[ "${required_lv_mib}" -gt 0 ]]; then
    if ! ensure_ubuntu_vg_free_space "STEP 07" "${UBUNTU_VG}" "${root_dev}" "${required_lv_mib}" $((10 * 1024)); then
      return 1
    fi
  fi

  if lvs "${UBUNTU_VG}/${AIO_ROOT_LV}" >/dev/null 2>&1; then
    log "LV ${UBUNTU_VG}/${AIO_ROOT_LV} already exists → skip create"
  else
    run_cmd "sudo lvcreate -L 545G -n ${AIO_ROOT_LV} ${UBUNTU_VG}" || return $?
  fi

  #######################################
  # 4) mkfs.ext4 (AIO Root + ES Data)
  #######################################
  log "[STEP 07] Format LVs (mkfs.ext4)"

  local DEV_AIO_ROOT="/dev/${UBUNTU_VG}/${AIO_ROOT_LV}"
  local DEV_ES_DATA="/dev/${ES_VG}/${ES_LV}"

  if ! blkid "${DEV_AIO_ROOT}" >/dev/null 2>&1; then
    run_cmd "sudo mkfs.ext4 -F ${DEV_AIO_ROOT}" || return $?
  else
    log "Filesystem already exists: ${DEV_AIO_ROOT} → skip mkfs"
  fi

  if ! blkid "${DEV_ES_DATA}" >/dev/null 2>&1; then
    run_cmd "sudo mkfs.ext4 -F ${DEV_ES_DATA}" || return $?
  else
    log "Filesystem already exists: ${DEV_ES_DATA} → skip mkfs"
  fi

  #######################################
  # 5) Create mount points
  #######################################
  log "[STEP 07] Create /stellar/aio directory"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] sudo mkdir -p /stellar/aio"
  else
    sudo mkdir -p /stellar/aio
  fi

  #######################################
  # 6) Add entries to /etc/fstab (per docs)
  #######################################
  log "[STEP 07] Register /etc/fstab entry"

  local FSTAB_AIO_LINE="${DEV_AIO_ROOT} /stellar/aio ext4 defaults,noatime 0 2"
  append_fstab_if_missing "${FSTAB_AIO_LINE}" "/stellar/aio"

  #######################################
  # 7) Run mount -a and verify
  #######################################
  log "[STEP 07] Run mount -a and verify mount state"

  run_cmd "sudo systemctl daemon-reload" || return $?
  run_cmd "sudo mount -a" || return $?

  #######################################
  # 7.5) Change ownership of /stellar (after mount)
  #######################################
  log "[STEP 07] Set /stellar ownership to stellar:stellar (per docs)"

  if id stellar >/dev/null 2>&1; then
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] sudo chown -R stellar:stellar /stellar"
    else
      run_cmd "sudo chown -R stellar:stellar /stellar" || return $?
      log "[STEP 07] /stellar ownership update complete"
    fi
  else
    log "[WARN] 'stellar' user not found; skipping chown."
  fi

  local tmp_df="/tmp/xdr_step07_df.txt"
  {
    echo "═══════════════════════════════════════════════════════════"
    echo "  STEP 07: Execution Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
    fi
    echo "📊 STORAGE STATUS:"
    echo
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
      echo "📊 SIMULATED STATUS:"
      echo "  • LVM volumes: Would be created"
      echo "  • Mount points: Would be configured"
      echo "  • Filesystems: Would be formatted"
      echo
      echo "ℹ️  In real execution mode, the following would occur:"
      echo "  1. LVM Volume Creation:"
      echo "     - Physical Volumes (PV) would be created on selected disks"
      echo "     - Volume Group (vg_aio) would be created"
      echo "     - Logical Volume (lv_aio) would be created for ES data"
      echo "     - AIO Root LV (${AIO_ROOT_LV}, 545GB) would be created in ${UBUNTU_VG}"
      echo
      echo "  2. Filesystem Creation:"
      echo "     - ext4 filesystem would be created on lv_aio"
      echo "     - ext4 filesystem would be created on ${AIO_ROOT_LV}"
      echo
      echo "  3. Mount Configuration:"
      echo "     - /stellar/aio directory would be created"
      echo "     - ${AIO_ROOT_LV} would be mounted to /stellar/aio"
      echo "     - /etc/fstab entry would be added"
      echo
      echo "  4. Ownership Configuration:"
      echo "     - /stellar ownership would be set to stellar:stellar"
    else
      echo "✅ EXECUTION COMPLETED"
      echo
      echo "📊 INSTALLATION STATUS:"
      echo
      echo "1️⃣  Mount Points:"
      local mount_info
      mount_info=$(df -h | egrep '/stellar/aio' 2>/dev/null || echo "  ⚠️  No /stellar/aio mount info found")
      if [[ "${mount_info}" != *"No /stellar"* ]]; then
        echo "${mount_info}" | sed 's/^/  /'
      else
        echo "  ${mount_info}"
      fi
      echo
      echo "2️⃣  Logical Volumes:"
      echo "  📋 Current LVM structure:"
      lvs 2>/dev/null | sed 's/^/    /' || echo "    ⚠️  Unable to list logical volumes"
      echo
      echo "3️⃣  Disk Layout (lsblk):"
      echo "  📋 Complete disk/partition/volume view:"
      lsblk 2>/dev/null | sed 's/^/    /' || echo "    ⚠️  Unable to list block devices"
      echo
      echo "4️⃣  Directory Ownership:"
      if [[ -d /stellar ]]; then
        if id stellar >/dev/null 2>&1; then
          local stellar_owner
          stellar_owner=$(stat -c '%U:%G' /stellar 2>/dev/null || echo "unknown")
          if [[ "${stellar_owner}" == "stellar:stellar" ]]; then
            echo "  ✅ /stellar ownership: ${stellar_owner}"
          else
            echo "  ⚠️  /stellar ownership: ${stellar_owner} (expected: stellar:stellar)"
            echo "  💡 Ownership should have been set to stellar:stellar during STEP 07 execution"
            echo "  💡 If this persists, manually run: sudo chown -R stellar:stellar /stellar"
          fi
        else
          echo "  ⚠️  'stellar' user not found"
          echo "  💡 The 'stellar' user will be created during VM deployment (STEP 09)"
        fi
      else
        echo "  ℹ️  /stellar directory does not exist yet"
        echo "  💡 This should have been created during STEP 07 execution"
      fi
      echo
      echo "📦 STORAGE CONFIGURATION:"
      echo "  • Volume Group: vg_aio (ES data storage)"
      echo "  • Logical Volume: lv_aio (ES data)"
      echo "  • AIO Root LV: ${UBUNTU_VG}/${AIO_ROOT_LV} (545GB)"
      echo "  • Mount Point: /stellar/aio"
      echo "  • Filesystem: ext4"
      echo "  • Auto-mount: Configured in /etc/fstab"
    fi
    echo
    echo "💡 IMPORTANT NOTES:"
    echo "  • LVM volumes are created and mounted at /stellar/aio"
    echo "  • This mount point will be used for AIO VM storage"
    echo "  • Ensure all volumes are properly mounted before proceeding"
    echo
    echo "📝 NEXT STEPS:"
    echo "  • Proceed to STEP 08 (AIO Download)"
  } > "${tmp_df}" 2>&1

  #######################################
  # 8) Show summary
  #######################################
  show_textbox "STEP 07 summary" "${tmp_df}"

  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 07] LVM storage configuration completed successfully. AIO and Sensor storage are ready."

  # STEP success → save_state called in run_step()
}

step_08_dp_download() {
  local STEP_ID="08_dp_download"
  local STEP_NAME="08. AIO Download"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 08] Download AIO deploy script and image (virt_deploy_uvp_centos.sh + qcow2)"
  log "[STEP 08] This step will download AIO deployment script and qcow2 image from ACPS."
  load_config
  local tmp_info="/tmp/xdr_step08_info.txt"

  #######################################
  # 0) Check configuration values
  #######################################
  local ver="${AIO_VERSION:-6.5.0}"  # Default to 6.5.0 if not set
  local acps_user="${ACPS_USERNAME:-}"
  local acps_pass="${ACPS_PASSWORD:-}"
  local acps_url="${ACPS_BASE_URL:-https://acps.stellarcyber.ai}"

  # Check required values (AIO_VERSION now has default, so only check ACPS credentials)
  local missing=""
  [[ -z "${acps_user}" ]] && missing+="\n - ACPS_USERNAME"
  [[ -z "${acps_pass}" ]] && missing+="\n - ACPS_PASSWORD"

  if [[ -n "${missing}" ]]; then
    local msg="The following items are missing in config:${missing}\n\nSet them in Settings, then rerun."
    log "[STEP 08] Missing config values: ${missing}"
    whiptail_msgbox "STEP 08 - Missing config" "${msg}" 15 70
    log "[STEP 08] Skipping STEP 08 due to missing config."
    return 0
  fi

  # Normalize URL (trim trailing slash)
  acps_url="${acps_url%/}"

  #######################################
  # 1) Prepare download directory
  #######################################
  local aio_img_dir="/stellar/aio/images"
  log "[STEP 08] Download directory: ${aio_img_dir}"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] sudo mkdir -p ${aio_img_dir}"
  else
    sudo mkdir -p "${aio_img_dir}"
  fi

  #######################################
  # 2) Define download targets/URLs
  #######################################
  local dp_script="virt_deploy_uvp_centos.sh"
  local qcow2="aella-dataprocessor-${ver}.qcow2"
  local sha1="${qcow2}.sha1"

  # The AIO image follows AIO_VERSION, but the compatible deployment script is
  # published under the stable 6.2.0 release path for current 6.3+ deployments.
  # This can be overridden from the environment/config if ACPS changes the path.
  local script_ver="${AIO_DEPLOY_SCRIPT_VERSION:-6.2.0}"

  local url_script="${acps_url}/release/${script_ver}/dataprocessor/${dp_script}"
  local url_qcow2="${acps_url}/release/${ver}/dataprocessor/${qcow2}"
  local url_sha1="${acps_url}/release/${ver}/dataprocessor/${sha1}"

  log "[STEP 08] Configuration summary:"
  log "  - AIO_VERSION  = ${ver}"
  log "  - DEPLOY_SCRIPT_VERSION = ${script_ver}"
  log "  - ACPS_USERNAME= ${acps_user}"
  log "  - ACPS_BASE_URL= ${acps_url}"
  log "  - download path= ${aio_img_dir}"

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
    msg+="[Yes] Use this file (copy to AIO image dir; skip/replace download)\n"
    msg+="[No] Keep existing download process"

    # Calculate dialog size dynamically and center message
    if whiptail_yesno "STEP 08 - reuse local qcow2" "${msg}"; then
      use_local_qcow=1
      log "[STEP 08] User chose to use local qcow2 file (${local_qcow})."

      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] sudo cp \"${local_qcow}\" \"${aio_img_dir}/${qcow2}\""
      else
        sudo mkdir -p "${aio_img_dir}"
        sudo cp "${local_qcow}" "${aio_img_dir}/${qcow2}"
        log "[STEP 08] Copied local qcow2 to ${aio_img_dir}/${qcow2}"
      fi
    else
      log "[STEP 08] User kept normal flow; not using local qcow2."
    fi
  else
    log "[STEP 08] No qcow2 >=1GB in current directory → use default download/existing files."
  fi

  #######################################
  # 3-B) Clean up old version files (if different version exists)
  #######################################
  log "[STEP 08] Checking for old version files to remove..."
  log "[STEP 08] Current version: ${ver}, Current qcow2: ${qcow2}, Current sha1: ${sha1}"
  
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] Will check and remove old version files from ${aio_img_dir}"
  else
    # Find all qcow2 files and remove those that don't match current version
    log "[STEP 08] Scanning for old version qcow2 files in ${aio_img_dir}..."
    local file
    while IFS= read -r -d '' file; do
      local basename_file
      basename_file=$(basename "${file}")
      if [[ "${basename_file}" != "${qcow2}" ]]; then
        log "[STEP 08] Removing old qcow2: ${file}"
        sudo rm -f "${file}" || log "[WARN] Failed to remove ${file}"
      else
        log "[STEP 08] Keeping current version qcow2: ${basename_file}"
      fi
    done < <(find "${aio_img_dir}" -maxdepth 1 -type f -name "aella-dataprocessor-*.qcow2" -print0 2>/dev/null || true)
    
    # Find all sha1 files and remove those that don't match current version
    log "[STEP 08] Scanning for old version sha1 files in ${aio_img_dir}..."
    while IFS= read -r -d '' file; do
      local basename_file
      basename_file=$(basename "${file}")
      if [[ "${basename_file}" != "${sha1}" ]]; then
        log "[STEP 08] Removing old sha1: ${file}"
        sudo rm -f "${file}" || log "[WARN] Failed to remove ${file}"
      else
        log "[STEP 08] Keeping current version sha1: ${basename_file}"
      fi
    done < <(find "${aio_img_dir}" -maxdepth 1 -type f -name "aella-dataprocessor-*.qcow2.sha1" -print0 2>/dev/null || true)
    
    # Remove old virt_deploy_uvp_centos.sh if it exists (will be replaced with new version)
    if [[ -f "${aio_img_dir}/${dp_script}" ]]; then
      log "[STEP 08] Removing existing ${dp_script} (will be replaced with new version)"
      sudo rm -f "${aio_img_dir}/${dp_script}" || log "[WARN] Failed to remove ${aio_img_dir}/${dp_script}"
    fi
    
    log "[STEP 08] Old version files cleanup completed"
  fi

  #######################################
  # 3-C) Check existing files (download only missing)
  # Note: Only check script and sha1. qcow2 is handled by local file check above.
  #######################################
  local need_script=0
  local need_qcow2=0
  local need_sha1=0

  # Script: always check if exists in download directory
  if [[ -f "${aio_img_dir}/${dp_script}" ]]; then
    log "[STEP 08] ${aio_img_dir}/${dp_script} already exists → skip download"
  else
    log "[STEP 08] ${aio_img_dir}/${dp_script} missing → will download"
    need_script=1
  fi

  # qcow2: reuse an already downloaded current-version image only after validation.
  if [[ "${use_local_qcow}" -eq 1 ]]; then
    log "[STEP 08] Using local qcow2 file → skip qcow2 download"
    need_qcow2=0
  elif [[ -f "${aio_img_dir}/${qcow2}" ]] && validate_qcow2_image "${aio_img_dir}/${qcow2}"; then
    log "[STEP 08] Existing ${aio_img_dir}/${qcow2} passed image validation → skip download"
    need_qcow2=0
  else
    if [[ -e "${aio_img_dir}/${qcow2}" ]]; then
      log "[WARN] Existing ${aio_img_dir}/${qcow2} is invalid → removing and downloading again"
      [[ "${DRY_RUN}" -eq 1 ]] || rm -f "${aio_img_dir}/${qcow2}" 2>/dev/null || true
    else
      log "[STEP 08] ${qcow2} missing → will download"
    fi
    need_qcow2=1
  fi

  # sha1: always check if exists in download directory
  if [[ -f "${aio_img_dir}/${sha1}" ]]; then
    log "[STEP 08] ${aio_img_dir}/${sha1} already exists → skip download"
  else
    log "[STEP 08] ${aio_img_dir}/${sha1} missing → will download (used for sha1 verify if present)"
    need_sha1=1
  fi

  # If all files are present (script exists, qcow2 from local or exists, sha1 exists), skip download
  if [[ "${need_script}" -eq 0 && "${need_qcow2}" -eq 0 && "${need_sha1}" -eq 0 ]]; then
    log "[STEP 08] All required files already present; no download needed."
    if [[ "${use_local_qcow}" -eq 1 ]]; then
      log "[STEP 08] Using local qcow2 file and existing script/sha1 files."
    fi
  fi

  #######################################
  # 4) Download files (curl with auth)
  #######################################
  log "[STEP 08] Starting download from ACPS..."

  if [[ "${need_script}" -eq 1 ]]; then
    log "[STEP 08] Downloading ${dp_script}..."
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] curl -u '${acps_user}:***' -o '${aio_img_dir}/${dp_script}' '${url_script}'"
    else
      if ! download_acps_file_atomic \
          "${url_script}" \
          "${aio_img_dir}/${dp_script}" \
          "${acps_user}" \
          "${acps_pass}" \
          "${dp_script}"; then
        whiptail_msgbox "STEP 08 - Download Error" \
          "Failed to download ${dp_script}.\n\nURL: ${url_script}\n\nThe server may not contain the requested release path, or authentication/network access may have failed." \
          16 88
        return 1
      fi

      if ! validate_downloaded_shell_script "${aio_img_dir}/${dp_script}"; then
        log "[ERROR] Downloaded ${dp_script} is not a valid shell script. It may be an HTML error page."
        rm -f "${aio_img_dir}/${dp_script}" 2>/dev/null || true
        whiptail_msgbox "STEP 08 - Invalid Deployment Script" \
          "The downloaded ${dp_script} is not a valid Bash script.\n\nAn HTML error/login page may have been returned instead.\n\nURL: ${url_script}\n\nSTEP 08 has stopped without keeping the invalid file." \
          18 90
        return 1
      fi

      chmod 0755 "${aio_img_dir}/${dp_script}"
      log "[STEP 08] ${dp_script} download and syntax validation completed"
    fi
  fi

  if [[ "${need_qcow2}" -eq 1 && "${use_local_qcow}" -eq 0 ]]; then
    log "[STEP 08] Downloading ${qcow2} (this may take a while)..."
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] curl -u '${acps_user}:***' -o '${aio_img_dir}/${qcow2}' '${url_qcow2}'"
    else
      if ! download_acps_file_atomic \
          "${url_qcow2}" \
          "${aio_img_dir}/${qcow2}" \
          "${acps_user}" \
          "${acps_pass}" \
          "${qcow2}"; then
        whiptail_msgbox "STEP 08 - Download Error" \
          "Failed to download ${qcow2}.\n\nURL: ${url_qcow2}\n\nCheck the AIO version, ACPS credentials, and network connectivity." \
          16 88
        return 1
      fi

      if ! validate_qcow2_image "${aio_img_dir}/${qcow2}"; then
        log "[ERROR] Downloaded ${qcow2} is not a valid qcow2 image."
        rm -f "${aio_img_dir}/${qcow2}" 2>/dev/null || true
        whiptail_msgbox "STEP 08 - Invalid AIO Image" \
          "The downloaded ${qcow2} is empty, too small, or not a valid qcow2 image.\n\nURL: ${url_qcow2}\n\nThe invalid file has been removed." \
          16 88
        return 1
      fi

      log "[STEP 08] ${qcow2} download and image validation completed"
    fi
  fi

  if [[ "${need_sha1}" -eq 1 ]]; then
    log "[STEP 08] Downloading ${sha1}..."
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] curl -u '${acps_user}:***' -o '${aio_img_dir}/${sha1}' '${url_sha1}'"
    else
      if download_acps_file_atomic \
          "${url_sha1}" \
          "${aio_img_dir}/${sha1}" \
          "${acps_user}" \
          "${acps_pass}" \
          "${sha1}"; then
        log "[STEP 08] ${sha1} download completed"
      else
        rm -f "${aio_img_dir}/${sha1}" 2>/dev/null || true
        log "[WARN] ${sha1} download failed (non-critical)"
      fi
    fi
  fi

  #######################################
  # 5) Verify SHA1 (if available)
  #######################################
  if [[ -f "${aio_img_dir}/${sha1}" && -f "${aio_img_dir}/${qcow2}" ]]; then
    log "[STEP 08] Verifying SHA1 checksum..."
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] sha1sum -c ${aio_img_dir}/${sha1}"
    else
      (
        cd "${aio_img_dir}" || exit 2

        # Check if sha1 file has proper format (checksum + filename)
        local sha1_content
        sha1_content=$(cat "${sha1}" 2>/dev/null | tr -d '\r\n' | sed 's/[[:space:]]*$//')
        
        # If sha1 file contains only checksum (no filename), create proper format
        if [[ "${sha1_content}" =~ ^[0-9a-f]{40}$ ]]; then
          # Only checksum found, add filename
          log "[STEP 08] sha1 file contains only checksum, adding filename for proper format"
          echo "${sha1_content}  ${qcow2}" > "${sha1}.tmp"
          mv "${sha1}.tmp" "${sha1}"
        elif [[ "${sha1_content}" =~ ^[0-9a-f]{40}[[:space:]]+ ]]; then
          # Already has checksum + filename format, but may need filename update
          local existing_checksum
          existing_checksum=$(echo "${sha1_content}" | awk '{print $1}')
          if [[ -n "${existing_checksum}" ]]; then
            # Update filename if it doesn't match
            if ! echo "${sha1_content}" | grep -q "${qcow2}"; then
              log "[STEP 08] Updating sha1 file to include correct filename"
              echo "${existing_checksum}  ${qcow2}" > "${sha1}.tmp"
              mv "${sha1}.tmp" "${sha1}"
            fi
          fi
        fi

        # Now verify with sha1sum -c
        if ! sha1sum -c "${sha1}"; then
          log "[WARN] sha1sum verification failed."

          if whiptail_yesno "STEP 08 - SHA1 verification failed" "SHA1 checksum verification failed.\n\nThe downloaded file may be corrupted.\n\nProceed anyway?\n\n[Yes] continue\n[No] stop STEP 08" 14 80
          then
            log "[STEP 08] User chose to continue despite SHA1 failure."
            exit 0   # allowed → subshell succeeds
          else
            log "[STEP 08] User stopped STEP 08 due to SHA1 failure."
            exit 3   # user-abort code
          fi
        fi

        # sha1sum succeeded
        log "[STEP 08] SHA1 checksum verification passed"
        exit 0
      )

      local sha_rc=$?
      case "${sha_rc}" in
        0)
          # ok
          ;;
        2)
          log "[STEP 08] Failed to access directory during SHA1 check (cd ${aio_img_dir})"
          return 1
          ;;
        3)
          log "[STEP 08] User aborted STEP 08 due to SHA1 failure"
          return 1
          ;;
        *)
          log "[STEP 08] Unknown error during SHA1 verification (code=${sha_rc})"
          return 1
          ;;
      esac
    fi
  else
    if [[ -f "${aio_img_dir}/${sha1}" ]]; then
      log "[STEP 08] ${aio_img_dir}/${sha1} found but ${aio_img_dir}/${qcow2} missing; skipping SHA1 verification."
    elif [[ -f "${aio_img_dir}/${qcow2}" ]]; then
      log "[STEP 08] ${aio_img_dir}/${qcow2} found but ${aio_img_dir}/${sha1} missing; skipping SHA1 verification."
    fi
  fi

  #######################################
  # 5.5) Mandatory artifact validation
  #######################################
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    if ! validate_downloaded_shell_script "${aio_img_dir}/${dp_script}"; then
      log "[ERROR] Mandatory validation failed for ${aio_img_dir}/${dp_script}"
      rm -f "${aio_img_dir}/${dp_script}" 2>/dev/null || true
      whiptail_msgbox "STEP 08 - Validation Failed" \
        "A valid AIO deployment script is not available.\n\nExpected: ${aio_img_dir}/${dp_script}\n\nRe-run STEP 08 after checking the ACPS path and credentials." \
        16 88
      return 1
    fi

    if ! validate_qcow2_image "${aio_img_dir}/${qcow2}"; then
      log "[ERROR] Mandatory validation failed for ${aio_img_dir}/${qcow2}"
      whiptail_msgbox "STEP 08 - Validation Failed" \
        "A valid AIO qcow2 image is not available.\n\nExpected: ${aio_img_dir}/${qcow2}\n\nRe-run STEP 08 after checking the selected AIO version." \
        16 88
      return 1
    fi
  fi

  #######################################
  # 6) Set ownership
  #######################################
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] sudo chown -R stellar:stellar ${aio_img_dir}"
  else
    if id stellar >/dev/null 2>&1; then
      sudo chown -R stellar:stellar "${aio_img_dir}"
      log "[STEP 08] Set ownership to stellar:stellar"
    else
      log "[WARN] 'stellar' user not found; skipping chown."
    fi
  fi

  #######################################
  # 7) Summary
  #######################################
  {
    echo "STEP 08 - AIO Download Summary"
    echo "═══════════════════════════════════════════════════════════"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual downloads were made"
      echo
      echo "📊 SIMULATED STATUS:"
      echo "  • Download directory: ${aio_img_dir}"
      echo
      echo "ℹ️  In real execution mode, the following would occur:"
      echo "  1. Download deployment script: ${dp_script}"
      echo "  2. Download AIO image: ${qcow2}"
      echo "  3. Download SHA1 checksum: ${sha1} (optional)"
      echo "  4. Verify SHA1 checksum (if available)"
      echo "  5. Set ownership to stellar:stellar"
      echo
      echo "⚠️  IMPORTANT:"
      echo "  • Downloads require ACPS credentials (ACPS_USERNAME, ACPS_PASSWORD)"
      echo "  • Download may take significant time depending on file size"
      echo "  • Network connectivity to ACPS is required"
    else
      echo "✅ EXECUTION COMPLETED"
      echo
      echo "📊 DOWNLOAD STATUS:"
      echo "  • Download directory: ${aio_img_dir}"
      echo
      echo "📦 FILES DOWNLOADED:"
      if [[ -f "${aio_img_dir}/${dp_script}" ]]; then
        echo "  ✅ ${dp_script}: OK"
      else
        echo "  ❌ ${dp_script}: MISSING"
      fi
      if [[ -f "${aio_img_dir}/${qcow2}" ]]; then
        local qcow2_size
        qcow2_size=$(ls -lh "${aio_img_dir}/${qcow2}" 2>/dev/null | awk '{print $5}')
        echo "  ✅ ${qcow2}: OK (${qcow2_size})"
      else
        echo "  ❌ ${qcow2}: MISSING"
      fi
      if [[ -f "${aio_img_dir}/${sha1}" ]]; then
        echo "  ✅ ${sha1}: OK"
      else
        echo "  ⚠️  ${sha1}: MISSING (optional)"
      fi
      echo
      echo "👤 OWNERSHIP:"
      if id stellar >/dev/null 2>&1; then
        echo "  • ${aio_img_dir}: stellar:stellar"
      else
        echo "  • ⚠️  'stellar' user not found (ownership not set)"
      fi
      echo
      echo "⚠️  IMPORTANT:"
      echo "  • Files are ready for STEP 09 (AIO VM Deployment)"
      echo "  • Ensure all files are present before proceeding"
    fi
  } > "${tmp_info}"

  show_textbox "STEP 08 - AIO Download Summary" "${tmp_info}"

  log "[STEP 08] AIO download completed"
  
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 08] AIO deployment script and image download completed successfully."
  
  return 0
}

step_09_aio_deploy() {
    local STEP_ID="09_aio_deploy"

    echo
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 09. AIO VM deployment ====="

    # Load configuration
    if type load_config >/dev/null 2>&1; then
        load_config
    fi

    # DRY_RUN default value guard
    local _DRY_RUN="${DRY_RUN:-0}"

    # Default configuration values
    local AIO_HOSTNAME="${AIO_HOSTNAME:-aio}"
    local AIO_CLUSTERSIZE="1"  # Fixed to 1 for AIO

    # Note: AIO_VCPUS and AIO_MEMORY_GB will be calculated based on system resources below
    # Do not set hardcoded defaults here - they will be calculated from NUMA configuration
    local AIO_DISK_GB="${AIO_DISK_GB:-500}"           # in GB

    local AIO_INSTALL_DIR="${AIO_INSTALL_DIR:-/stellar/aio}"
    local AIO_BRIDGE="${AIO_BRIDGE:-virbr0}"

    local AIO_IP="${AIO_IP:-192.168.122.2}"
    local AIO_NETMASK="${AIO_NETMASK:-255.255.255.0}"
    local AIO_GW="${AIO_GW:-192.168.122.1}"
    local AIO_DNS="${AIO_DNS:-8.8.8.8}"

    # AIO_VERSION is managed in config (default to 6.5.0 if not set)
    local _AIO_VERSION="${AIO_VERSION:-6.5.0}"

    # AIO image directory (same as STEP 08)
    local AIO_IMAGE_DIR="${AIO_INSTALL_DIR}/images"

    ############################################################
    # Safety: do not remove VM directories before VM-name confirmation.
    # Only the selected AIO VM directory is removed later, after
    # confirm_destroy_vm() accepts the exact VM name.
    ############################################################

    # Locate virt_deploy_uvp_centos.sh
    local DP_SCRIPT_PATH_CANDIDATES=()
    [ -n "${DP_SCRIPT_PATH:-}" ] && DP_SCRIPT_PATH_CANDIDATES+=("${DP_SCRIPT_PATH}")

    # STEP 08 standard location
    DP_SCRIPT_PATH_CANDIDATES+=("${AIO_IMAGE_DIR}/virt_deploy_uvp_centos.sh")
    DP_SCRIPT_PATH_CANDIDATES+=("${AIO_INSTALL_DIR}/virt_deploy_uvp_centos.sh")
    DP_SCRIPT_PATH_CANDIDATES+=("./virt_deploy_uvp_centos.sh")

    local DP_SCRIPT_PATH=""
    local c
    for c in "${DP_SCRIPT_PATH_CANDIDATES[@]}"; do
        if [ -f "${c}" ]; then
            DP_SCRIPT_PATH="${c}"
            break
        fi
    done

    if [ -z "${DP_SCRIPT_PATH}" ]; then
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] virt_deploy_uvp_centos.sh not found, but continuing in DRY_RUN mode"
            DP_SCRIPT_PATH="./virt_deploy_uvp_centos.sh"  # Use placeholder for dry run
        else
            whiptail_msgbox "STEP 09 - AIO deploy" "Could not find virt_deploy_uvp_centos.sh.\nComplete STEP 08 (download script/image) first.\nSkipping this step." 14 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] virt_deploy_uvp_centos.sh not found. Skipping."
            return 0
        fi
    fi

    # Reject HTML/error pages or syntactically invalid deployment scripts before execution.
    if [[ "${_DRY_RUN}" -eq 0 ]]; then
        if ! validate_downloaded_shell_script "${DP_SCRIPT_PATH}"; then
            log "[ERROR] Invalid AIO deployment script detected: ${DP_SCRIPT_PATH}"
            rm -f "${DP_SCRIPT_PATH}" 2>/dev/null || true
            whiptail_msgbox "STEP 09 - Invalid Deployment Script" \
              "${DP_SCRIPT_PATH} is not a valid Bash deployment script.\n\nIt may contain an HTML 404/login response.\n\nThe invalid file was removed. Re-run STEP 08 before deploying AIO." \
              18 90
            return 1
        fi
    fi

    # Check AIO image presence → if missing set nodownload=false
    local QCOW2_PATH="${AIO_IMAGE_DIR}/aella-dataprocessor-${_AIO_VERSION}.qcow2"
    local AIO_NODOWNLOAD="true"

    if [ ! -f "${QCOW2_PATH}" ]; then
        AIO_NODOWNLOAD="false"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] AIO qcow2 image not found at ${QCOW2_PATH}. Will run with --nodownload=false."
    fi

    # Ensure AIO LV is mounted on /stellar/aio
    if ! mount | grep -q "on ${AIO_INSTALL_DIR} "; then
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            log "[DRY-RUN] ${AIO_INSTALL_DIR} is not mounted, but continuing in DRY_RUN mode"
        else
            whiptail_msgbox "STEP 09 - AIO deploy" "${AIO_INSTALL_DIR} is not mounted.\nComplete STEP 07 (LVM) and fstab setup, then rerun.\nSkipping this step." 14 80
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] ${AIO_INSTALL_DIR} not mounted. Skipping."
            return 0
        fi
    fi

    # AIO OTP: use from config or prompt/save once
    local _AIO_OTP="${AIO_OTP:-}"
    if [ -z "${_AIO_OTP}" ]; then
        # Always prompt for OTP (both dry run and actual mode)
        local otp_prompt_msg="Enter OTP for AIO (issued from Stellar Cyber)."
        if [[ "${_DRY_RUN}" -eq 1 ]]; then
            otp_prompt_msg="Enter OTP for AIO (issued from Stellar Cyber).\n\n(DRY-RUN mode: You can skip this, but OTP will be required for actual deployment.)"
        fi
        _AIO_OTP="$(whiptail_passwordbox "STEP 09 - AIO deploy" "${otp_prompt_msg}" "")"
        if [ $? -ne 0 ] || [ -z "${_AIO_OTP}" ]; then
            if [[ "${_DRY_RUN}" -eq 1 ]]; then
                log "[DRY-RUN] AIO_OTP not provided, but continuing in DRY_RUN mode with placeholder"
                _AIO_OTP="dry-run-otp"  # Use placeholder for dry run
            else
                whiptail_msgbox "STEP 09 - AIO deploy" "No OTP provided. Skipping AIO deploy." 10 70
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] AIO_OTP not provided. Skipping."
                return 0
            fi
        else
            # User provided OTP - save it
            AIO_OTP="${_AIO_OTP}"
            if [[ "${_DRY_RUN}" -eq 1 ]]; then
                log "[DRY-RUN] AIO_OTP provided by user (will be used in dry run command)"
            fi
            if type save_config >/dev/null 2>&1; then
                save_config
            fi
        fi
    fi

    ############################################################
    # Prompt for AIO VM configuration (memory, vCPU, disk)
    ############################################################
    # Calculate default values based on system resources
    # Memory allocation: 12% of total memory reserved for KVM host, remaining 70% for AIO, 30% for MDS
    local total_cpus total_mem_kb total_mem_gb host_reserve_gb available_mem_gb
    local host_reserve_cpus host_budget
    host_budget=$(installer_host_budget) || return 1
    read -r total_cpus total_mem_gb host_reserve_cpus host_reserve_gb <<< "${host_budget}"
    total_mem_kb=$((total_mem_gb * 1048576))
    available_mem_gb=$((total_mem_gb - host_reserve_gb))
    if (( available_mem_gb < 8 )); then log "[ERROR] Insufficient host memory after the required reserve."; return 1; fi
    
    # NUMA topology: count online logical CPU IDs, never comma-delimited ranges.
    local numa_nodes=1
    local node0_cpus="" node0_count=0
    numa_nodes=$(numa_node_count)
    if (( numa_nodes >= 2 )); then
      node0_cpus=$(numa_node_cpu_list 0) || {
        log "[ERROR] NUMA0 online CPU topology unavailable; AIO deployment blocked."
        return 1
      }
      node0_count=$(numa_cpu_count "${node0_cpus}") || return 1
      log "[STEP 09] NUMA0 online CPU count=${node0_count}; CPUs=${node0_cpus}"
    fi
    
    # Default memory: 70% of available memory (after 12% host reserve) for AIO
    local default_aio_mem_gb=$((available_mem_gb * 70 / 100))
    [[ ${default_aio_mem_gb} -lt 8 ]] && default_aio_mem_gb=8
    if (( numa_nodes >= 2 )); then
      local numa0_mem_limit_gb
      numa0_mem_limit_gb=$(numa_node_memory_limit_gib 0) || {
        log "[ERROR] NUMA0 RAM capacity unavailable; cannot safely bind AIO memory."
        return 1
      }
      if (( default_aio_mem_gb > numa0_mem_limit_gb )); then
        log "[STEP 09] AIO default memory capped from ${default_aio_mem_gb}GiB to NUMA0 safe limit ${numa0_mem_limit_gb}GiB."
        default_aio_mem_gb="${numa0_mem_limit_gb}"
      fi
    fi
    
    # Default vCPU: All NUMA0 CPUs (if NUMA0 detected)
    # This ensures AIO gets all CPUs from NUMA0
    local default_aio_vcpus
    if [[ "${numa_nodes}" -ge 2 && ${node0_count} -gt 0 ]]; then
      # Allocate all NUMA0 CPUs to AIO
      default_aio_vcpus=$(numa_default_vm_vcpus "${node0_cpus}" 0) || {
        log "[ERROR] Cannot calculate AIO NUMA0 vCPU default from online CPUs."
        return 1
      }
    else
      # NUMA detection failed: Use half of total CPUs as fallback
      default_aio_vcpus=$(((total_cpus - host_reserve_cpus) / 2))
      [[ ${default_aio_vcpus} -lt 2 ]] && default_aio_vcpus=2
    fi
    
    local default_aio_disk_gb=500
    
    # Use existing values if set, otherwise use calculated defaults
    : "${AIO_MEMORY_GB:=${default_aio_mem_gb}}"
    # Preserve saved config for compatibility, but never use stale AIO_VCPUS
    # as the default text prefilled in the vCPU input dialog.
    : "${AIO_VCPUS:=${default_aio_vcpus}}"
    : "${AIO_DISK_GB:=${default_aio_disk_gb}}"
    
    # 1) Memory
    # Always use calculated default value for input box (not saved value)
    local _AIO_MEM_INPUT
    _AIO_MEM_INPUT="$(whiptail_inputbox "STEP 09 - AIO memory" "Enter memory (GB) for AIO VM.\n\nTotal memory: ${total_mem_gb}GB\nHost reserve (12%, minimum 4 GiB): ${host_reserve_gb}GB\nAvailable: ${available_mem_gb}GB\nDefault value: ${default_aio_mem_gb}GB (70% baseline, capped by NUMA0 when applicable)\nNUMA0 safe limit: ${numa0_mem_limit_gb:-N/A}GB\nExample: Enter ${default_aio_mem_gb}" "${default_aio_mem_gb}" 14 80)"

    if [ $? -eq 0 ] && [ -n "${_AIO_MEM_INPUT}" ]; then
        if [[ "${_AIO_MEM_INPUT}" =~ ^[0-9]+$ ]] && [ "${_AIO_MEM_INPUT}" -gt 0 ]; then
            AIO_MEMORY_GB="${_AIO_MEM_INPUT}"
        else
            whiptail_msgbox "STEP 09 - AIO memory" "Invalid memory value.\nUsing current default (${default_aio_mem_gb} GB)." 10 70
            AIO_MEMORY_GB="${default_aio_mem_gb}"
        fi
    else
        # User canceled or empty input - use default
        AIO_MEMORY_GB="${default_aio_mem_gb}"
    fi

    # 2) vCPU
    local aio_vcpu_msg
    if [[ "${numa_nodes}" -ge 2 && ${node0_count} -gt 0 ]]; then
      aio_vcpu_msg="Enter number of vCPUs for AIO VM.\n\nTotal logical CPUs: ${total_cpus}\nNUMA0 CPUs: ${node0_count}\nDefault value: ${default_aio_vcpus} (all NUMA0 online logical CPUs)\nPress Enter for automatic value or enter a different vCPU count.\nExample: Enter ${default_aio_vcpus}"
    else
      aio_vcpu_msg="Enter number of vCPUs for AIO VM.\n\nTotal logical CPUs: ${total_cpus}\nDefault value: ${default_aio_vcpus} (single-NUMA fallback)\nPress Enter for automatic value or enter a different vCPU count.\nExample: Enter ${default_aio_vcpus}"
    fi
    local _AIO_VCPU_INPUT
    _AIO_VCPU_INPUT="$(whiptail_inputbox "STEP 09 - AIO vCPU" "${aio_vcpu_msg}" "${default_aio_vcpus}" 12 70)"

    if [ $? -eq 0 ] && [ -n "${_AIO_VCPU_INPUT}" ]; then
        if [[ "${_AIO_VCPU_INPUT}" =~ ^[0-9]+$ ]] && [ "${_AIO_VCPU_INPUT}" -gt 0 ]; then
            AIO_VCPUS="${_AIO_VCPU_INPUT}"
        else
            whiptail_msgbox "STEP 09 - AIO vCPU" "Invalid vCPU value.\nUsing automatic default (${default_aio_vcpus})." 10 70
            AIO_VCPUS="${default_aio_vcpus}"
        fi
    else
        # User canceled or empty input - use default
        AIO_VCPUS="${default_aio_vcpus}"
    fi

    # Validate before VM deployment: every requested vCPU and all guest RAM
    # must fit on NUMA0 if strict NUMA placement is requested.
    if (( numa_nodes >= 2 )); then
      if ! numa_validate_guest_request "aio" 0 "${AIO_VCPUS}" "${AIO_MEMORY_GB}"; then
        whiptail_msgbox "STEP 09 - NUMA0 capacity exceeded" "The selected AIO vCPU/memory does not fit NUMA0.\nReview the NUMA0 CPU count and memory limit above; no VM deployment has started." 15 80
        return 1
      fi
    fi

    # 3) Disk size
    local _AIO_DISK_INPUT
    _AIO_DISK_INPUT="$(whiptail_inputbox "STEP 09 - AIO disk" "Enter disk size (GB) for AIO VM.\n\nMinimum size: 100GB\nDefault value: ${default_aio_disk_gb}GB\nExample: Enter 500" "${AIO_DISK_GB}" 12 70)"

    if [ $? -eq 0 ] && [ -n "${_AIO_DISK_INPUT}" ]; then
        if [[ "${_AIO_DISK_INPUT}" =~ ^[0-9]+$ ]] && [ "${_AIO_DISK_INPUT}" -gt 0 ]; then
            if [[ "${_AIO_DISK_INPUT}" -lt 100 ]]; then
                whiptail_msgbox "STEP 09 - AIO disk" "Minimum disk size is 100GB.\nUsing current default (${AIO_DISK_GB} GB)." 10 70
            else
                AIO_DISK_GB="${_AIO_DISK_INPUT}"
            fi
        else
            whiptail_msgbox "STEP 09 - AIO disk" "Invalid disk size value.\nUsing current default (${AIO_DISK_GB} GB)." 10 70
        fi
    else
        # User canceled or empty input - use default
        AIO_DISK_GB="${default_aio_disk_gb}"
    fi

    if type save_config >/dev/null 2>&1; then
        save_config
    fi

    if ! installer_vm_budget_check "AIO + Sensor" "${AIO_VCPUS}" "${AIO_MEMORY_GB}" "${SENSOR_VCPUS:-0}" "$(( (${SENSOR_MEMORY_MB:-0} + 1023) / 1024 ))"; then
      whiptail_msgbox "STEP 09 - Insufficient host resources" "Requested AIO vCPU/RAM allocation exceeds available KVM host capacity." 14 80
      return 1
    fi

    # Convert memory to MB
    local AIO_MEMORY_MB=$(( AIO_MEMORY_GB * 1024 ))

    # Build command to run virt_deploy_uvp_centos.sh
    # Note: --local-ip is set to same as --ip (VM IP) for AIO deployment
    local CMD
    CMD="sudo bash '${DP_SCRIPT_PATH}' -- \
--hostname=${AIO_HOSTNAME} \
--cluster-size=${AIO_CLUSTERSIZE} \
--release=${_AIO_VERSION} \
--local-ip=${AIO_IP} \
--node-role=AIO \
--bridge=${AIO_BRIDGE} \
--CPUS=${AIO_VCPUS} \
--MEM=${AIO_MEMORY_MB} \
--DISKSIZE=${AIO_DISK_GB} \
--nodownload=${AIO_NODOWNLOAD} \
--installdir=${AIO_INSTALL_DIR} \
--OTP=${_AIO_OTP} \
--ip=${AIO_IP} \
--netmask=${AIO_NETMASK} \
--gw=${AIO_GW} \
--dns=${AIO_DNS}"

    # Final confirmation
    local SUMMARY
    SUMMARY="Deploy AIO VM with:

  Hostname      : ${AIO_HOSTNAME}
  Cluster size  : ${AIO_CLUSTERSIZE}
  AIO version   : ${_AIO_VERSION}
  Bridge        : ${AIO_BRIDGE}
  vCPU          : ${AIO_VCPUS}
  Memory        : ${AIO_MEMORY_GB} GB (${AIO_MEMORY_MB} MB)
  Disk size     : ${AIO_DISK_GB} GB
  installdir    : ${AIO_INSTALL_DIR}
  VM IP         : ${AIO_IP}
  Netmask       : ${AIO_NETMASK}
  Gateway       : ${AIO_GW}
  DNS           : ${AIO_DNS}
  nodownload    : ${AIO_NODOWNLOAD}
  Script path   : ${DP_SCRIPT_PATH}

Run virt_deploy_uvp_centos.sh with these settings?"

    if ! whiptail_yesno "STEP 09 - AIO deploy" "${SUMMARY}"; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] User canceled AIO deploy."
        return 2
    fi

    echo
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] Running AIO deploy command:"
    echo "  ${CMD}"
    echo

    if [ "${_DRY_RUN}" -eq 1 ]; then
        echo "[DRY_RUN] Command not executed (DRY_RUN=1)."
        whiptail_msgbox "STEP 09 - AIO deploy (DRY RUN)" "DRY_RUN mode.\n\nCommand printed but not executed:\n\n${CMD}" 20 80
        if type mark_step_done >/dev/null 2>&1; then
            mark_step_done "${STEP_ID}"
        fi
        return 0
    fi

    # Redeploy existing AIO only AFTER validating CPU/memory and showing the
    # final execution confirmation. Keep the existing typed deletion safeguard.
    if virsh dominfo "${AIO_HOSTNAME}" >/dev/null 2>&1; then
        if ! confirm_destroy_vm "${AIO_HOSTNAME}" "STEP 09 - AIO VM Deployment"; then
            log "[STEP 09] Existing ${AIO_HOSTNAME} VM was kept; redeployment canceled."
            return 2
        fi

        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] Exact confirmation received. Destroying and undefining ${AIO_HOSTNAME}..."

        local AIO_VM_DIR="${AIO_IMAGE_DIR}/${AIO_HOSTNAME}"

        if [ "${_DRY_RUN}" -eq 1 ]; then
            echo "[DRY_RUN] virsh destroy ${AIO_HOSTNAME} || true"
            echo "[DRY_RUN] virsh undefine ${AIO_HOSTNAME} --nvram || virsh undefine ${AIO_HOSTNAME} || true"
            echo "[DRY_RUN] rm -f '${AIO_VM_DIR}/${AIO_HOSTNAME}.raw' || true"
            echo "[DRY_RUN] rm -f '${AIO_VM_DIR}/${AIO_HOSTNAME}.log' || true"
        else
            virsh destroy "${AIO_HOSTNAME}" >/dev/null 2>&1 || true
            virsh undefine "${AIO_HOSTNAME}" --nvram >/dev/null 2>&1 || virsh undefine "${AIO_HOSTNAME}" >/dev/null 2>&1 || true

            if [ -d "${AIO_VM_DIR}" ]; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] Removing old AIO image files in ${AIO_VM_DIR}."
                sudo rm -rf "${AIO_VM_DIR}"/* 2>/dev/null || true
                sudo rmdir "${AIO_VM_DIR}" 2>/dev/null || true
                log "[STEP 09] Old AIO image directory ${AIO_VM_DIR} cleaned up"
            fi
        fi
    fi

    # Actual execution
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "[DRY-RUN] Would execute: ${CMD}"
        log "[DRY-RUN] AIO VM deployment skipped in DRY_RUN mode"
    else
        eval "${CMD}"
        local deploy_rc=$?

        if [ "${deploy_rc}" -eq 0 ]; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] AIO VM deployment completed successfully."
            
            # Apply persistent NUMA0 CPU + strict memory affinity immediately.
            # STEP 12 also reapplies after SPAN changes and restarts both VMs.
            if (( numa_nodes >= 2 )); then
                local numa0_cpus
                numa0_cpus=$(numa_node_cpu_list 0) || return 1
                if ! numa_apply_vm_policy "${AIO_HOSTNAME}" 0; then
                    log "[ERROR] STEP 09: NUMA0 policy application failed. Fix before STEP 12."
                    return 1
                fi
            fi
            
            # Create summary message
            local tmp_summary="/tmp/step09_summary.txt"
            {
                echo "STEP 09 - AIO VM Deployment Summary"
                echo "═══════════════════════════════════════════════════════════"
                echo "✅ EXECUTION COMPLETED"
                echo
                echo "📊 DEPLOYMENT STATUS:"
                local vm_state="unknown"
                if virsh dominfo "${AIO_HOSTNAME}" >/dev/null 2>&1; then
                    vm_state=$(virsh domstate "${AIO_HOSTNAME}" 2>/dev/null || echo "unknown")
                    echo "  • VM name: ${AIO_HOSTNAME}"
                    echo "  • VM status: ${vm_state}"
                    echo "    ✅ AIO VM created successfully"
                else
                    echo "  • VM name: ${AIO_HOSTNAME}"
                    echo "  • VM status: Not found"
                    echo "    ⚠️  VM creation may have failed"
                fi
                echo
                echo "🖥️  VM CONFIGURATION:"
                echo "  • Hostname: ${AIO_HOSTNAME}"
                echo "  • Node role: AIO"
                echo "  • Cluster size: ${AIO_CLUSTERSIZE}"
                echo "  • vCPU: ${AIO_VCPUS}"
                echo "  • Memory: ${AIO_MEMORY_GB}GB (${AIO_MEMORY_MB}MB)"
                echo "  • Disk: ${AIO_DISK_GB}GB"
                echo
                echo "🌐 NETWORK CONFIGURATION:"
                echo "  • Network mode: NAT"
                echo "  • Bridge: ${AIO_BRIDGE}"
                echo "  • IP address: ${AIO_IP}"
                echo "  • Netmask: ${AIO_NETMASK}"
                echo "  • Gateway: ${AIO_GW}"
                echo "  • DNS: ${AIO_DNS}"
                echo
                echo "📦 STORAGE CONFIGURATION:"
                echo "  • Install directory: ${AIO_INSTALL_DIR}"
                echo "  • Image directory: ${AIO_IMAGE_DIR}"
                echo
                if (( numa_nodes >= 2 )); then
                    echo "⚙️  CPU AFFINITY:"
                    echo "  • NUMA node: NUMA0"
                    if [[ -n "${numa0_cpus:-}" ]]; then
                        echo "  • CPU set: ${numa0_cpus}"
                        echo "    ✅ CPU affinity configured successfully"
                    fi
                    echo
                fi
                echo "⚠️  IMPORTANT:"
                echo "  • Initial boot may take time due to Cloud-Init operations"
                echo "  • Check VM status with: virsh list --all"
                echo "  • Access VM console with: virsh console ${AIO_HOSTNAME}"
                echo "  • Proceed to STEP 10 for Sensor VM deployment"
            } > "${tmp_summary}"
            
            show_textbox "STEP 09 - AIO VM Deployment Summary" "${tmp_summary}"
        else
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] [STEP 09] AIO VM deployment failed (rc=${deploy_rc})."
            whiptail_msgbox "STEP 09 - AIO deploy" "AIO VM deployment failed.\n\nCheck logs for details." 12 70
            return 1
        fi
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - 09. AIO VM deployment ====="
    log "[STEP 09] AIO VM deployment completed successfully."
    return 0
}

step_10_sensor_lv_download() {
  local STEP_ID="10_sensor_lv_download"
  local STEP_NAME="10. Sensor LV Creation + Image/Script Download"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 10] Sensor LV Creation + Image/Script Download"
  log "[STEP 10] This step will create sensor logical volume and download sensor image/script."
  load_config

  # LV location configuration
  : "${LV_LOCATION:=ubuntu-vg}"
  SENSOR_VM_COUNT=1  # Fixed to 1 for single mds deployment
  save_config_var "SENSOR_VM_COUNT" "${SENSOR_VM_COUNT}"

  local root_dev
  root_dev=$(findmnt -n -o SOURCE / 2>/dev/null || true)
  local UBUNTU_VG
  UBUNTU_VG=$(sudo lvs --noheadings -o vg_name "${root_dev}" 2>/dev/null | awk '{print $1}')
  if [[ -z "${UBUNTU_VG}" ]]; then
    log "[ERROR] Sensor LV target cannot be inferred from the root filesystem; no VG change was made."
    return 1
  else
    log "[STEP 10] Detected OS VG: ${UBUNTU_VG} (root=${root_dev})"
    LV_LOCATION="${UBUNTU_VG}"
  fi

  local LV_MDS="lv_sensor_root_mds"
  local lv_path_mds="${UBUNTU_VG}/${LV_MDS}"
  local lv_device="/dev/${lv_path_mds}"
  local mount_mds="/var/lib/libvirt/images/mds"

  #######################################
  # Prompt for Sensor LV size configuration
  #######################################
  # Check current VG free space. When an existing Sensor LV is recreated,
  # its extents are returned to the VG before the new LV is created.
  local ubuntu_vg_free_size available_gb existing_lv_size_gb effective_available_gb
  ubuntu_vg_free_size=$(vgs "${UBUNTU_VG}" --noheadings --units g --nosuffix -o vg_free 2>/dev/null | tr -d ' ' || echo "0")
  available_gb=$(printf '%s\n' "${ubuntu_vg_free_size}" | lvm_floor_units)
  [[ "${available_gb}" =~ ^[0-9]+$ ]] || available_gb=0
  [[ ${available_gb} -lt 0 ]] && available_gb=0

  existing_lv_size_gb=0
  if lvs "${lv_path_mds}" >/dev/null 2>&1; then
    existing_lv_size_gb=$(lvs --noheadings --units g --nosuffix -o lv_size "${lv_path_mds}" 2>/dev/null       | awk 'NF {gsub(/[^0-9.]/, "", $1); printf "%d", ($1 == int($1) ? $1 : int($1) + 1); exit}')
    [[ "${existing_lv_size_gb}" =~ ^[0-9]+$ ]] || existing_lv_size_gb=0
  fi
  effective_available_gb=$((available_gb + existing_lv_size_gb))
  
  # Keep the previous 400GiB default on hosts with sufficient space.
  # When AIO's fixed 545GiB LV leaves less, size ONLY the Sensor LV.
  local default_sensor_lv_gb=400
  local capacity_limited_sensor_lv=0
  local max_sensor_lv_gb=""
  if (( effective_available_gb < 405 )); then
    capacity_limited_sensor_lv=1
    max_sensor_lv_gb=$(sensor_recommended_lv_gb "${effective_available_gb}" || true)
    if [[ -z "${max_sensor_lv_gb}" ]]; then
      log "[ERROR] Not enough VG space for a Sensor LV with guest-disk headroom (free after existing Sensor LV release=${effective_available_gb}GiB)."
      whiptail_msgbox "STEP 10 - Insufficient VG Space" "The existing ubuntu-vg cannot fit both AIO and a viable Sensor LV.\nDo not expand the Ubuntu root filesystem.\nFree (including existing Sensor LV): ${effective_available_gb}GiB" 14 85
      return 1
    fi
    default_sensor_lv_gb="${max_sensor_lv_gb}"
    log "[STEP 10] Capacity-limited Sensor LV: ${default_sensor_lv_gb}GiB (AIO LV remains 545GiB, VG reserve 5GiB)."
  fi
  local input_sensor_lv_gb="${SENSOR_LV_SIZE_GB_PER_VM:-${default_sensor_lv_gb}}"
  if [[ ! "${input_sensor_lv_gb}" =~ ^[0-9]+$ ]] || \
     { (( capacity_limited_sensor_lv == 1 )) && (( input_sensor_lv_gb > max_sensor_lv_gb )); }; then
    input_sensor_lv_gb="${default_sensor_lv_gb}"
  fi

  # Prompt for LV size
  local lv_size_gb
  while true; do
    lv_size_gb=$(whiptail_inputbox "STEP 10 - Sensor (MDS) Storage Size Configuration" \
                         "Please enter the storage size (GB) for the sensor VM (mds).\n\n- LV location: ${UBUNTU_VG} (OpenXDR method)\n- Current VG free space: ${available_gb}GB\n- Existing Sensor LV size: ${existing_lv_size_gb}GB\n- Available after deleting existing Sensor LV: ${effective_available_gb}GB\n- Minimum size: 80GB\n- Default value: ${default_sensor_lv_gb}GB\n- Space-limited maximum (if applicable): ${max_sensor_lv_gb:-not limited}GB\n\nExample: Enter ${default_sensor_lv_gb}\n\nSize (GB):" \
                         "${input_sensor_lv_gb}" \
                         18 80) || {
      log "User canceled sensor storage size configuration."
      return 2
    }

    lv_size_gb=$(echo "${lv_size_gb}" | tr -d ' ')

    # Number validation
    if ! [[ "${lv_size_gb}" =~ ^[0-9]+$ ]]; then
      whiptail_msgbox "Input Error" "Please enter a valid number.\nInput value: ${lv_size_gb}"
      continue
    fi

    # Minimum size validation (80GB)
    if [[ "${lv_size_gb}" -lt 80 ]]; then
      whiptail_msgbox "Insufficient Size" "Minimum 80GB must be greater than or equal to.\nInput value: ${lv_size_gb}GB"
      continue
    fi
    if (( capacity_limited_sensor_lv == 1 )) && (( lv_size_gb > max_sensor_lv_gb )); then
      whiptail_msgbox "Insufficient VG Space" "AIO retains 545GiB. The Sensor LV can be at most ${max_sensor_lv_gb}GiB with a 5GiB Ubuntu VG reserve.\nInput: ${lv_size_gb}GiB\nEnter a smaller Sensor size." 15 85
      continue
    fi

    break
  done

  SENSOR_LV_SIZE_GB_PER_VM="${lv_size_gb}"
  SENSOR_TOTAL_LV_SIZE_GB="${lv_size_gb}"
  LV_SIZE_GB="${lv_size_gb}"

  log "[STEP 10] Configured LV location: ${LV_LOCATION}"
  log "[STEP 10] Configured LV size: ${SENSOR_LV_SIZE_GB_PER_VM}GB"

  save_config_var "SENSOR_TOTAL_LV_SIZE_GB" "${SENSOR_TOTAL_LV_SIZE_GB}"
  save_config_var "SENSOR_LV_SIZE_GB_PER_VM" "${SENSOR_LV_SIZE_GB_PER_VM}"
  save_config_var "LV_SIZE_GB" "${LV_SIZE_GB}"

  local tmp_status="/tmp/xdr_step09_status.txt"

  #######################################
  # 0) Current status check
  #######################################
  local lv_exists_mds="no"
  local mounted_mds="no"

  if lvs "${lv_path_mds}" >/dev/null 2>&1; then lv_exists_mds="yes"; fi

  if mountpoint -q /var/lib/libvirt/images/mds 2>/dev/null; then mounted_mds="yes"; fi

  {
    echo "Current Sensor LV status"
    echo "-------------------"
    echo "LV path(mds) : ${lv_path_mds}"
    echo "LV exists (mds) : ${lv_exists_mds}"
    echo "Existing LV size: ${existing_lv_size_gb}GB"
    echo "Mounted (mds)  : ${mounted_mds} (${mount_mds})"
    if [[ "${mounted_mds}" == "yes" ]]; then
      echo "Mount source   : $(findmnt -n -o SOURCE "${mount_mds}" 2>/dev/null || echo unknown)"
    fi
    echo
    echo "User configuration:"
    echo "  - LV location: ${LV_LOCATION}"
    echo "  - Disk size: ${SENSOR_LV_SIZE_GB_PER_VM}GB"
    echo
    echo "This STEP performs the following tasks:"
    echo "  1) Create/recreate the LV, or keep the existing LV when recreation is canceled"
    echo "     - ${lv_path_mds}"
    echo "  2) Create ext4 filesystem and mount"
    echo "     - /var/lib/libvirt/images/mds"
    echo "  3) Register auto mount in /etc/fstab"

    echo "  4) Download sensor image and deployment script"
    echo "     - virt_deploy_modular_ds.sh"
    echo "     - aella-modular-ds-${SENSOR_VERSION:-6.5.0}.qcow2"
    echo "  5) Configure stellar:stellar ownership"
  } > "${tmp_status}"

  show_textbox "STEP 10 - Sensor LV and Download Overview" "${tmp_status}"

  #######################################
  # Existing LV policy:
  # - Delete and Recreate: remove the existing LV and create a fresh one.
  # - Cancel Recreate: keep the existing LV unchanged and continue with
  #   Sensor image/script download.
  #######################################
  local lv_action="CREATE"
  local mounted_dev=""
  local expected_majmin=""
  local mounted_majmin=""

  get_block_majmin() {
    local device_path="$1"
    local resolved=""
    resolved=$(readlink -f "${device_path}" 2>/dev/null || true)
    [[ -n "${resolved}" && -b "${resolved}" ]] || return 1
    lsblk -dn -o MAJ:MIN "${resolved}" 2>/dev/null | awk 'NF {print $1; exit}'
  }

  # Never touch a mountpoint backed by a different device.
  if mountpoint -q "${mount_mds}" 2>/dev/null; then
    mounted_dev=$(findmnt -n -o SOURCE "${mount_mds}" 2>/dev/null || true)
    if lvs "${lv_path_mds}" >/dev/null 2>&1; then
      expected_majmin=$(get_block_majmin "${lv_device}" 2>/dev/null || true)
      mounted_majmin=$(get_block_majmin "${mounted_dev}" 2>/dev/null || true)
      if [[ -z "${expected_majmin}" || -z "${mounted_majmin}" || "${expected_majmin}" != "${mounted_majmin}" ]]; then
        log "[ERROR] ${mount_mds} is mounted by a different device: ${mounted_dev} (expected ${lv_device})"
        whiptail_msgbox "STEP 10 - Mount Conflict" \
          "${mount_mds} is mounted by a different block device.\n\nMounted source: ${mounted_dev}\nExpected Sensor LV: ${lv_device}\n\nThe installer will not unmount or delete an unrelated device." \
          16 90
        return 1
      fi
      log "[STEP 10] Mount source aliases resolve to the same device (${expected_majmin}): ${mounted_dev} == ${lv_device}"
    else
      log "[ERROR] ${mount_mds} is mounted by ${mounted_dev}, but ${lv_path_mds} does not exist."
      whiptail_msgbox "STEP 10 - Mount Conflict" \
        "${mount_mds} is already mounted by ${mounted_dev}, but the expected Sensor LV does not exist.\n\nThe installer will not modify this mount." \
        14 90
      return 1
    fi
  fi

  if lvs "${lv_path_mds}" >/dev/null 2>&1; then
    local existing_fs="unknown"
    existing_fs=$(blkid -s TYPE -o value "${lv_device}" 2>/dev/null || echo "unknown")
    local warning_message
    warning_message="An existing Sensor logical volume was found.\n\n"
    warning_message+="LV: ${lv_device}\n"
    warning_message+="Current size: ${existing_lv_size_gb}GB\n"
    warning_message+="Requested new size: ${SENSOR_LV_SIZE_GB_PER_VM}GB\n"
    warning_message+="Filesystem: ${existing_fs}\n"
    warning_message+="Mount point: ${mount_mds}\n"
    warning_message+="Mount source: ${mounted_dev:-not mounted}\n\n"
    warning_message+="Delete and Recreate will permanently remove:\n"
    warning_message+="  - The complete existing Sensor LV and filesystem\n"
    warning_message+="  - All Sensor images, logs, and files stored on this LV\n"
    warning_message+="  - The existing mds VM definition, if present\n\n"
    warning_message+="The LV will then be recreated as ${SENSOR_LV_SIZE_GB_PER_VM}GB and formatted as ext4.\n\n"
    warning_message+="Select 'Cancel Recreate' to keep the existing LV unchanged and continue with Sensor image/script download.\n\n"
    warning_message+="Delete and Recreate cannot be undone."

    local confirm_rc=0
    set +e
    whiptail --title "STEP 10 - Existing Sensor LV" \
      --defaultno \
      --yes-button "Delete and Recreate" \
      --no-button "Cancel Recreate" \
      --yesno "$(center_message "${warning_message}")" 29 96
    confirm_rc=$?
    set -e

    if [[ "${confirm_rc}" -ne 0 ]]; then
      lv_action="KEEP_EXISTING"
      log "[STEP 10] User canceled Sensor LV recreation. Existing LV will be kept and image/script download will continue."
    else
      lv_action="RECREATE"
    fi
  fi

  log "[STEP 10] Sensor LV action: ${lv_action}"

  #######################################
  # Delete existing LV when explicitly authorized
  #######################################
  if [[ "${lv_action}" == "RECREATE" ]]; then
    # Stop and undefine the Sensor VM before deleting its backing volume.
    if virsh dominfo mds >/dev/null 2>&1; then
      log "[STEP 10] Removing existing mds VM definition before Sensor LV recreation"
      if virsh list --name 2>/dev/null | grep -qx 'mds'; then
        run_cmd "virsh destroy mds || true"
      fi
      run_cmd "virsh managedsave-remove mds || true"
      if ! run_cmd "virsh undefine mds --nvram || virsh undefine mds"; then
        log "[ERROR] Failed to undefine existing mds VM. Sensor LV deletion stopped."
        return 1
      fi
    fi

    # Remove only fstab entries whose mountpoint is the Sensor mountpoint.
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      log "[DRY-RUN] Would remove /etc/fstab entries for ${mount_mds}"
    else
      local fstab_tmp
      fstab_tmp=$(mktemp)
      if ! awk -v mp="${mount_mds}" 'NF < 2 || $2 != mp {print}' /etc/fstab > "${fstab_tmp}"; then
        rm -f "${fstab_tmp}"
        log "[ERROR] Failed to prepare updated /etc/fstab. Sensor LV deletion stopped."
        return 1
      fi
      if ! cat "${fstab_tmp}" > /etc/fstab; then
        rm -f "${fstab_tmp}"
        log "[ERROR] Failed to update /etc/fstab. Sensor LV deletion stopped."
        return 1
      fi
      rm -f "${fstab_tmp}"
      log "[STEP 10] Removed existing /etc/fstab entries for ${mount_mds}"
    fi

    if mountpoint -q "${mount_mds}" 2>/dev/null; then
      if ! run_cmd "sudo umount ${mount_mds}"; then
        log "[ERROR] Failed to unmount ${mount_mds}. Sensor LV deletion stopped."
        return 1
      fi
    fi

    if [[ "${DRY_RUN}" -eq 0 ]] && mountpoint -q "${mount_mds}" 2>/dev/null; then
      log "[ERROR] ${mount_mds} remains mounted after umount. Sensor LV deletion stopped."
      return 1
    fi

    if ! run_cmd "sudo lvremove --force --yes ${lv_device}"; then
      log "[ERROR] Failed to remove existing Sensor LV: ${lv_device}"
      return 1
    fi

    if [[ "${DRY_RUN}" -eq 0 ]] && lvs "${lv_path_mds}" >/dev/null 2>&1; then
      log "[ERROR] Sensor LV still exists after lvremove: ${lv_path_mds}"
      return 1
    fi
  fi

  #######################################
  # Create a fresh LV and filesystem only for CREATE/RECREATE.
  # KEEP_EXISTING skips all destructive storage operations and continues
  # to the Sensor image/script download section below.
  #######################################
  if [[ "${lv_action}" != "KEEP_EXISTING" ]]; then
    log "[STEP 10] Creating new LV ${lv_path_mds} (${SENSOR_LV_SIZE_GB_PER_VM}GB)"

  local required_lv_mib
  required_lv_mib=$((SENSOR_LV_SIZE_GB_PER_VM * 1024))
  if ! ensure_ubuntu_vg_free_space "STEP 10" "${UBUNTU_VG}" "${root_dev}" "${required_lv_mib}" 1024; then
    return 1
  fi

  # --wipesignatures y + --yes is required on redeployment because lvremove
  # removes LVM metadata but old ext4 signatures can remain in reused extents.
  if ! run_cmd "sudo lvcreate --yes --wipesignatures y --zero y -L ${SENSOR_LV_SIZE_GB_PER_VM}G -n ${LV_MDS} ${UBUNTU_VG}"; then
    log "[ERROR] Failed to create Sensor LV: ${lv_path_mds}"
    return 1
  fi

  if [[ "${DRY_RUN}" -eq 0 ]]; then
    sudo udevadm settle >/dev/null 2>&1 || true
    local wait_try
    for wait_try in $(seq 1 30); do
      [[ -b "${lv_device}" ]] && break
      sleep 0.2
    done
    if [[ ! -b "${lv_device}" ]]; then
      log "[ERROR] Sensor LV block device does not exist after CREATE: ${lv_device}"
      return 1
    fi
  fi

  # Clear any signature not removed by LVM, then create the requested filesystem.
  if command -v wipefs >/dev/null 2>&1; then
    if ! run_cmd "sudo wipefs --all --force ${lv_device}"; then
      log "[ERROR] Failed to clear residual signatures on ${lv_device}"
      return 1
    fi
  fi

  if ! run_cmd "sudo mkfs.ext4 -F ${lv_device}"; then
    log "[ERROR] Failed to create ext4 filesystem on ${lv_device}"
    return 1
  fi

  if [[ "${DRY_RUN}" -eq 0 ]]; then
    local fs_type
    fs_type=$(blkid -s TYPE -o value "${lv_device}" 2>/dev/null || true)
    if [[ "${fs_type}" != "ext4" ]]; then
      log "[ERROR] Filesystem verification failed for ${lv_device}: ${fs_type:-unknown}"
      return 1
    fi
  fi

  #######################################
  # Mount and register the newly created LV
  #######################################
  if ! run_cmd "sudo mkdir -p ${mount_mds}"; then
    return 1
  fi
  if ! run_cmd "sudo mount ${lv_device} ${mount_mds}"; then
    log "[ERROR] Failed to mount ${lv_device} on ${mount_mds}"
    return 1
  fi

  if [[ "${DRY_RUN}" -eq 0 ]]; then
    mounted_dev=$(findmnt -n -o SOURCE "${mount_mds}" 2>/dev/null || true)
    expected_majmin=$(get_block_majmin "${lv_device}" 2>/dev/null || true)
    mounted_majmin=$(get_block_majmin "${mounted_dev}" 2>/dev/null || true)
    if [[ -z "${expected_majmin}" || "${expected_majmin}" != "${mounted_majmin}" ]]; then
      log "[ERROR] Mount verification failed: ${mount_mds}=${mounted_dev:-unknown}, expected=${lv_device}"
      return 1
    fi
  fi

  append_fstab_if_missing "${lv_device}  ${mount_mds}  ext4 defaults,noatime 0 2" "${mount_mds}"
  if ! run_cmd "sudo systemctl daemon-reload"; then
    return 1
  fi
    if ! run_cmd "sudo mount -a"; then
      log "[ERROR] mount -a failed after Sensor LV fstab registration"
      return 1
    fi
  else
    #######################################
    # Keep the existing LV and continue downloads
    #######################################
    log "[STEP 10] Keeping existing Sensor LV unchanged: ${lv_device}"

    local keep_fs_type=""
    keep_fs_type=$(blkid -s TYPE -o value "${lv_device}" 2>/dev/null || true)
    if [[ "${keep_fs_type}" != "ext4" ]]; then
      log "[ERROR] Existing Sensor LV filesystem is not ext4: ${keep_fs_type:-unknown}"
      whiptail_msgbox "STEP 10 - Unsupported Existing Filesystem" \
        "The existing Sensor LV cannot be used for image download because its filesystem is not ext4.\n\nLV: ${lv_device}\nDetected filesystem: ${keep_fs_type:-unknown}\n\nSelect Delete and Recreate to create a supported ext4 filesystem." \
        17 92
      return 1
    fi

    if ! run_cmd "sudo mkdir -p ${mount_mds}"; then
      return 1
    fi

    if ! mountpoint -q "${mount_mds}" 2>/dev/null; then
      if ! run_cmd "sudo mount ${lv_device} ${mount_mds}"; then
        log "[ERROR] Failed to mount existing Sensor LV ${lv_device} on ${mount_mds}"
        return 1
      fi
    else
      log "[STEP 10] Existing Sensor LV is already mounted on ${mount_mds}"
    fi

    if [[ "${DRY_RUN}" -eq 0 ]]; then
      mounted_dev=$(findmnt -n -o SOURCE "${mount_mds}" 2>/dev/null || true)
      expected_majmin=$(get_block_majmin "${lv_device}" 2>/dev/null || true)
      mounted_majmin=$(get_block_majmin "${mounted_dev}" 2>/dev/null || true)
      if [[ -z "${expected_majmin}" || -z "${mounted_majmin}" || "${expected_majmin}" != "${mounted_majmin}" ]]; then
        log "[ERROR] Existing Sensor LV mount verification failed: ${mount_mds}=${mounted_dev:-unknown}, expected=${lv_device}"
        return 1
      fi
    fi

    append_fstab_if_missing "${lv_device}  ${mount_mds}  ext4 defaults,noatime 0 2" "${mount_mds}"
    if ! run_cmd "sudo systemctl daemon-reload"; then
      return 1
    fi
    if ! run_cmd "sudo mount -a"; then
      log "[ERROR] mount -a failed while retaining the existing Sensor LV"
      return 1
    fi

    # The requested size applies only to recreation. When recreation is
    # canceled, align defaults used by STEP 11 with the actual existing LV.
    local actual_existing_lv_gb
    actual_existing_lv_gb=$(sudo lvs --noheadings --units g --nosuffix -o lv_size "${lv_path_mds}" 2>/dev/null \
      | awk 'NF {gsub(/[^0-9.]/, "", $1); printf "%d", ($1 == int($1) ? $1 : int($1) + 1); exit}')
    if [[ ! "${actual_existing_lv_gb}" =~ ^[0-9]+$ || "${actual_existing_lv_gb}" -lt 1 ]]; then
      log "[ERROR] Could not determine the existing Sensor LV size after keeping it."
      return 1
    fi

    SENSOR_LV_SIZE_GB_PER_VM="${actual_existing_lv_gb}"
    SENSOR_TOTAL_LV_SIZE_GB="${actual_existing_lv_gb}"
    LV_SIZE_GB="${actual_existing_lv_gb}"
    save_config_var "SENSOR_TOTAL_LV_SIZE_GB" "${SENSOR_TOTAL_LV_SIZE_GB}"
    save_config_var "SENSOR_LV_SIZE_GB_PER_VM" "${SENSOR_LV_SIZE_GB_PER_VM}"
    save_config_var "LV_SIZE_GB" "${LV_SIZE_GB}"
    log "[STEP 10] Existing Sensor LV retained (${actual_existing_lv_gb}GB); proceeding to image/script download."
  fi

  log "[STEP 10] Change mount point ownership to stellar:stellar"
  if id stellar >/dev/null 2>&1; then
    if ! run_cmd "sudo chown -R stellar:stellar ${mount_mds}"; then
      return 1
    fi
  else
    log "[WARN] 'stellar' user account not found, skipping chown."
  fi

  # Store for use in STEP 11/12.
  save_config_var "SENSOR_LV_MDS" "${lv_path_mds}"


  #######################################
  # 5) Configure image download directory
  #######################################
  local SENSOR_IMAGE_DIR="/var/lib/libvirt/images/mds/images"
  run_cmd "sudo mkdir -p ${SENSOR_IMAGE_DIR}" || return $?

  #######################################
  # 6-A) Use only the exact Sensor qcow2 for the selected release
  #######################################
  local qcow2_name="aella-modular-ds-${SENSOR_VERSION}.qcow2"
  local use_local_qcow=0
  local local_qcow=""
  local local_qcow_size_h=""
  local search_dir="."
  local expected_local_qcow="${search_dir}/${qcow2_name}"

  # Explicitly ignore every qcow2 whose basename is not the exact Sensor image
  # name. In particular, aella-dataprocessor-*.qcow2 must never be copied and
  # renamed as aella-modular-ds-*.qcow2.
  while IFS= read -r rejected_qcow; do
    [[ -n "${rejected_qcow}" ]] || continue
    if [[ "$(basename -- "${rejected_qcow}")" != "${qcow2_name}" ]]; then
      log "[STEP 10] Ignoring non-Sensor qcow2 candidate: ${rejected_qcow} (expected: ${qcow2_name})"
    fi
  done < <(find "${search_dir}" -maxdepth 1 -type f -name '*.qcow2' -print 2>/dev/null | sort)

  if [[ -f "${expected_local_qcow}" ]]; then
    if validate_sensor_qcow2_candidate "${expected_local_qcow}" "${SENSOR_VERSION}"; then
      local_qcow="${expected_local_qcow}"
      local_qcow_size_h="$(ls -lh "${local_qcow}" 2>/dev/null | awk '{print $5}')"

      local msg
      msg="Found the exact Sensor qcow2 for release ${SENSOR_VERSION}.\n\n"
      msg+="  File: ${local_qcow}\n"
      msg+="  Size: ${local_qcow_size_h}\n"
      msg+="  Required name: ${qcow2_name}\n\n"
      msg+="Do you want to use this validated Sensor image without downloading it?\n\n"
      msg+="[Yes] Validate, copy atomically, and skip image download\n"
      msg+="[No] Download the Sensor image from ACPS"

      if whiptail_yesno "STEP 10 - Use Local Sensor qcow2" "${msg}"; then
        use_local_qcow=1
        log "[STEP 10] User chose the validated local Sensor qcow2 (${local_qcow})."

        if [[ "${DRY_RUN}" -eq 1 ]]; then
          log "[DRY-RUN] Validate and atomically copy ${local_qcow} to ${SENSOR_IMAGE_DIR}/${qcow2_name}"
        else
          local local_copy_tmp="${SENSOR_IMAGE_DIR}/.${qcow2_name}.part.$$"
          rm -f "${local_copy_tmp}" 2>/dev/null || true
          if ! cp --reflink=auto --sparse=always -- "${local_qcow}" "${local_copy_tmp}"; then
            rm -f "${local_copy_tmp}" 2>/dev/null || true
            log "[ERROR] Failed to copy local Sensor qcow2: ${local_qcow}"
            return 1
          fi
          if ! validate_qcow2_image "${local_copy_tmp}" ||              [[ "$(LC_ALL=C qemu-img info "${local_copy_tmp}" 2>/dev/null | awk -F': ' '/^file format:/ {print $2; exit}')" != "qcow2" ]]; then
            rm -f "${local_copy_tmp}" 2>/dev/null || true
            log "[ERROR] Copied local Sensor qcow2 failed format/integrity validation."
            return 1
          fi
          mv -f -- "${local_copy_tmp}" "${SENSOR_IMAGE_DIR}/${qcow2_name}"
          log "[STEP 10] Validated local Sensor qcow2 copied atomically to ${SENSOR_IMAGE_DIR}/${qcow2_name}"
        fi
      else
        log "[STEP 10] User chose ACPS download instead of the local Sensor qcow2."
      fi
    else
      whiptail_msgbox "STEP 10 - Invalid Local Sensor Image"         "The expected local file exists but failed validation:\n\n${expected_local_qcow}\n\nRequired conditions:\n- Exact filename: ${qcow2_name}\n- Valid qcow2 format\n- Readable qemu-img metadata\n\nThe file will not be used. STEP 10 will download a fresh Sensor image from ACPS."         18 88
      log "[WARN] Local Sensor qcow2 exists but is invalid; forcing ACPS download: ${expected_local_qcow}"
    fi
  else
    log "[STEP 10] Exact local Sensor qcow2 not found (${qcow2_name}); ACPS download will be used."
  fi

  #######################################
  # 6-B) Determine download files (always download except 1GB+ qcow2 in current directory)
  #######################################
  local need_script=1  # Always download script
  local need_qcow2=0
  local script_name="virt_deploy_modular_ds.sh"
  
  log "[STEP 10] ${script_name} is always download target"
  
  # Always download unless local qcow2 was copied
  if [[ "${use_local_qcow}" -eq 0 ]]; then
    log "[STEP 10] ${qcow2_name} download target"
    need_qcow2=1
  else
    log "[STEP 10] Using local qcow2 file, skipping download"
  fi

  #######################################
  # 7) Download from ACPS (only necessary files)
  #######################################
  local script_url="${ACPS_BASE_URL}/release/${SENSOR_VERSION}/datasensor/${script_name}"
  local image_url="${ACPS_BASE_URL}/release/${SENSOR_VERSION}/datasensor/${qcow2_name}"
  
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "[DRY-RUN] cd ${SENSOR_IMAGE_DIR} && wget --user='${ACPS_USERNAME}' --password='***' '${script_url}'"
    
    if [[ "${need_qcow2}" -eq 1 ]]; then
      log "[DRY-RUN] cd ${SENSOR_IMAGE_DIR} && wget --user='${ACPS_USERNAME}' --password='***' '${image_url}'"
    else
      log "[DRY-RUN] ${qcow2_name} download omitted because local qcow2 is used"
    fi
  else
    # Perform actual download
    if [[ "${need_qcow2}" -eq 0 ]]; then
      log "[STEP 10] Download script only because local qcow2 is used."
    fi
    
    (
      cd "${SENSOR_IMAGE_DIR}" || exit 1
      
      # 1) Download deployment script atomically (always)
      local script_tmp=".${script_name}.part.$$"
      rm -f "${script_tmp}" 2>/dev/null || true
      log "[STEP 10] ${script_name} download started: ${script_url}"
      echo "=== Downloading deployment script ==="
      if wget --progress=bar:force           --user="${ACPS_USERNAME}"           --password="${ACPS_PASSWORD}"           --output-document="${script_tmp}"           "${script_url}" 2>&1 | tee -a "${LOG_FILE}"; then
        chmod +x "${script_tmp}"
        if ! validate_downloaded_shell_script "${script_tmp}"; then
          rm -f "${script_tmp}"
          log "[ERROR] Downloaded ${script_name} is not a valid shell deployment script."
          exit 1
        fi
        mv -f -- "${script_tmp}" "${script_name}"
        chmod +x "${script_name}"
        echo "=== Deployment script download completed ==="
        log "[STEP 10] ${script_name} download completed, validated, and installed atomically"
      else
        rm -f "${script_tmp}" 2>/dev/null || true
        log "[ERROR] ${script_name} download failed"
        exit 1
      fi
      
      # 2) Download the exact Sensor qcow2 atomically when a local image was not used.
      if [[ "${need_qcow2}" -eq 1 ]]; then
        local image_tmp=".${qcow2_name}.part.$$"
        rm -f "${image_tmp}" 2>/dev/null || true
        log "[STEP 10] ${qcow2_name} download started: ${image_url}"
        echo "=== ${qcow2_name} downloading (large capacity file, may take a long time) ==="
        echo "File size may be very large, please wait..."
        if wget --progress=bar:force             --user="${ACPS_USERNAME}"             --password="${ACPS_PASSWORD}"             --output-document="${image_tmp}"             "${image_url}" 2>&1 | tee -a "${LOG_FILE}"; then
          if ! validate_qcow2_image "${image_tmp}" ||              [[ "$(LC_ALL=C qemu-img info "${image_tmp}" 2>/dev/null | awk -F': ' '/^file format:/ {print $2; exit}')" != "qcow2" ]]; then
            rm -f "${image_tmp}"
            log "[ERROR] Downloaded ${qcow2_name} failed qcow2 format/integrity validation."
            exit 1
          fi
          mv -f -- "${image_tmp}" "${qcow2_name}"
          if ! validate_sensor_qcow2_candidate "${qcow2_name}" "${SENSOR_VERSION}"; then
            rm -f "${qcow2_name}"
            log "[ERROR] Installed ${qcow2_name} failed final Sensor image validation."
            exit 1
          fi
          echo "=== ${qcow2_name} download completed and validated ==="
          log "[STEP 10] ${qcow2_name} download completed, validated, and installed atomically"
        else
          rm -f "${image_tmp}" 2>/dev/null || true
          log "[ERROR] ${qcow2_name} download failed"
          exit 1
        fi
      fi
    ) || {
      log "[ERROR] Error occurred during ACPS download"
      return 1
    }
    
    log "[STEP 10] Sensor image and script download completed"
  fi

  #######################################
  # 8) Configure ownership
  #######################################
  log "[STEP 10] Configure mount point ownership (stellar:stellar)"
  if id stellar >/dev/null 2>&1; then
    run_cmd "sudo chown -R stellar:stellar /var/lib/libvirt/images/mds" || return $?
  else
    log "[WARN] 'stellar' user account not found, skipping chown."
  fi

  #######################################
  # 9) Verify result
  #######################################
  local final_lv_mds="unknown"
  local final_mount_mds="unknown"
  local final_image="unknown"
  local final_script="unknown"

  # LV path was resolved from the root filesystem VG at the beginning of STEP 10.

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    final_lv_mds="(DRY-RUN mode)"
    final_mount_mds="(DRY-RUN mode)"
    final_image="(DRY-RUN mode)"
    final_script="(DRY-RUN mode)"
  else
    # Re-check LV
    if lvs "${lv_path_mds}" >/dev/null 2>&1; then
      final_lv_mds="OK"
    else
      final_lv_mds="FAIL"
    fi

    # Re-check mount
    if mountpoint -q /var/lib/libvirt/images/mds; then
      final_mount_mds="OK"
    else
      final_mount_mds="FAIL"
    fi

    # Re-check the exact Sensor image and deployment script.
    if validate_sensor_qcow2_candidate "${SENSOR_IMAGE_DIR}/${qcow2_name}" "${SENSOR_VERSION}"; then
      final_image="OK"
    else
      final_image="FAIL"
    fi

    if validate_downloaded_shell_script "${SENSOR_IMAGE_DIR}/virt_deploy_modular_ds.sh"; then
      final_script="OK"
    else
      final_script="FAIL"
    fi
  fi

  {
    echo "STEP 10 - Sensor LV Creation + Image Download Summary"
    echo "═══════════════════════════════════════════════════════════"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual changes were made"
      echo
      echo "📊 SIMULATED STATUS:"
      echo "  • lv_sensor_root LV (mds): ${final_lv_mds}"
      echo "  • /var/lib/libvirt/images/mds mount: ${final_mount_mds}"
      echo "  • Sensor image status: ${final_image}"
      echo "  • Deployment script status: ${final_script}"
      echo
      echo "ℹ️  In real execution mode, the following would occur:"
      echo "  1. LVM Volume Creation:"
      echo "     - lv_sensor_root (${SENSOR_LV_SIZE_GB_PER_VM:-${SENSOR_LV_SIZE_GB:-200}}GB) would be created"
      echo "     - ext4 filesystem would be created"
      echo
      echo "  2. Mount Configuration:"
      echo "     - /var/lib/libvirt/images/mds directory would be created"
      echo "     - LV would be mounted to /var/lib/libvirt/images/mds"
      echo "     - /etc/fstab entry would be added"
      echo
      echo "  3. Image Download:"
      echo "     - Download location: ${SENSOR_IMAGE_DIR}"
      echo "     - Image file: ${qcow2_name}"
      echo "     - Deployment script: virt_deploy_modular_ds.sh"
      echo "     - Files would be downloaded from ACPS"
      echo
      echo "  4. Ownership Configuration:"
      echo "     - /var/lib/libvirt/images/mds ownership would be set to stellar:stellar"
      echo
      echo "⚠️  IMPORTANT:"
      echo "  • LV creation requires sufficient space in ubuntu-vg"
      echo "  • Image download requires ACPS credentials"
      echo "  • Download may take significant time depending on file size"
    else
      echo "✅ EXECUTION COMPLETED"
      echo
      echo "📊 INSTALLATION STATUS:"
      echo "  • lv_sensor_root LV (mds): ${final_lv_mds}"
      echo "  • /var/lib/libvirt/images/mds mount: ${final_mount_mds}"
      echo "  • Sensor image status: ${final_image}"
      echo "  • Deployment script status: ${final_script}"
      echo
      echo "📦 STORAGE CONFIGURATION:"
      echo "  • LV Path: ${lv_path_mds}"
      echo "  • LV Size: ${SENSOR_LV_SIZE_GB_PER_VM:-${SENSOR_LV_SIZE_GB:-200}}GB"
      echo "  • Mount Point: /var/lib/libvirt/images/mds"
      echo "  • Filesystem: ext4"
      echo "  • Auto-mount: Configured in /etc/fstab"
      echo
      echo "📥 DOWNLOAD INFORMATION:"
      echo "  • Download Location: ${SENSOR_IMAGE_DIR}"
      echo "  • Image file: ${qcow2_name}"
      echo "  • Deployment script: virt_deploy_modular_ds.sh"
      if [[ "${final_image}" == "OK" ]]; then
        local image_size=""
        if [[ -f "${SENSOR_IMAGE_DIR}/${qcow2_name}" ]]; then
          image_size=$(ls -lh "${SENSOR_IMAGE_DIR}/${qcow2_name}" 2>/dev/null | awk '{print $5}' || echo "unknown")
        fi
        echo "  • Image file size: ${image_size}"
      fi
      echo
      echo "👤 OWNERSHIP:"
      echo "  • /var/lib/libvirt/images/mds: stellar:stellar"
      echo
      echo "⚠️  IMPORTANT:"
      echo "  • LV and mount are configured and ready for VM deployment"
      echo "  • Image files are ready for STEP 11 (Sensor VM Deployment)"
    fi
  } > "${tmp_status}"

  show_textbox "STEP 10 Result Summary" "${tmp_status}"

  if [[ "${DRY_RUN}" -eq 0 ]] &&      [[ "${final_lv_mds}" != "OK" || "${final_mount_mds}" != "OK" ||         "${final_image}" != "OK" || "${final_script}" != "OK" ]]; then
    log "[ERROR] STEP 10 final validation failed: LV=${final_lv_mds}, mount=${final_mount_mds}, image=${final_image}, script=${final_script}"
    return 1
  fi

  log "[STEP 10] Sensor LV creation and image download completed"
  
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 10] Sensor LV creation and image download completed successfully."

  return 0
}


step_11_sensor_deploy() {
  local STEP_ID="11_sensor_deploy"
  local STEP_NAME="11. Sensor VM Deployment"
  
  echo
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 11] Sensor VM Deployment"
  log "[STEP 11] This step will deploy the Sensor VM (mds) using NAT network mode."
  load_config

  # Determine network mode (force NAT)
  local net_mode="nat"
  SENSOR_NET_MODE="nat"
  log "[STEP 11] Sensor network mode: ${net_mode} (NAT only)"

  #######################################
  # 0) Validate exact Sensor deployment artifacts before any destructive action
  #######################################
  local script_path="/var/lib/libvirt/images/mds/images/virt_deploy_modular_ds.sh"
  local sensor_image_path="/var/lib/libvirt/images/mds/images/aella-modular-ds-${SENSOR_VERSION}.qcow2"
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    if ! validate_downloaded_shell_script "${script_path}"; then
      whiptail_msgbox "STEP 11 - Invalid Deployment Script"         "The Sensor deployment script is missing or invalid:\n\n${script_path}\n\nRe-run STEP 10 and download the deployment script again."         14 88
      log "[ERROR] STEP 11 blocked before VM cleanup: invalid deployment script: ${script_path}"
      return 1
    fi

    if ! validate_sensor_qcow2_candidate "${sensor_image_path}" "${SENSOR_VERSION}"; then
      whiptail_msgbox "STEP 11 - Invalid Sensor Image"         "The exact Sensor image is missing or invalid:\n\n${sensor_image_path}\n\nAIO/Data Processor images are not accepted. Re-run STEP 10 with the exact file aella-modular-ds-${SENSOR_VERSION}.qcow2 or download it from ACPS."         16 92
      log "[ERROR] STEP 11 blocked before VM cleanup: invalid Sensor qcow2: ${sensor_image_path}"
      return 1
    fi
  fi

  if ! whiptail_yesno "STEP 11 Execution Confirmation" "Do you want to proceed with Sensor VM deployment for mds?"; then
    log "User canceled STEP 11 execution."
    return 2
  fi

  #######################################
  # 2) Prompt for Sensor VM configuration (memory, vCPU, disk)
  #######################################
  # Calculate default values based on system resources
  # Memory allocation: 12% of total memory reserved for KVM host, remaining 30% for Sensor
  local total_cpus total_mem_kb total_mem_gb host_reserve_gb available_mem_gb
  local host_reserve_cpus host_budget
  host_budget=$(installer_host_budget) || return 1
  read -r total_cpus total_mem_gb host_reserve_cpus host_reserve_gb <<< "${host_budget}"
  total_mem_kb=$((total_mem_gb * 1048576))
  available_mem_gb=$((total_mem_gb - host_reserve_gb))
  if (( available_mem_gb < 8 )); then log "[ERROR] Insufficient host memory after the required reserve."; return 1; fi
  
  # Sensor defaults to NUMA1 with 4 online host CPUs reserved on that node.
  local numa_nodes=1
  local node1_cpus="" node1_count=0
  numa_nodes=$(numa_node_count)
  if (( numa_nodes >= 2 )); then
    node1_cpus=$(numa_node_cpu_list 1) || {
      log "[ERROR] NUMA1 online CPU topology unavailable; Sensor deployment blocked."
      return 1
    }
    node1_count=$(numa_cpu_count "${node1_cpus}") || return 1
    log "[STEP 11] NUMA1 online CPU count=${node1_count}; CPUs=${node1_cpus}"
  fi
  
  # Default memory: 30% of available memory (after 12% host reserve) for Sensor
  local default_sensor_mem_gb=$((available_mem_gb * 30 / 100))
  [[ ${default_sensor_mem_gb} -lt 8 ]] && default_sensor_mem_gb=8
  if (( numa_nodes >= 2 )); then
    local numa1_mem_limit_gb
    numa1_mem_limit_gb=$(numa_node_memory_limit_gib 1) || {
      log "[ERROR] NUMA1 RAM capacity unavailable; cannot safely bind Sensor memory."
      return 1
    }
    if (( default_sensor_mem_gb > numa1_mem_limit_gb )); then
      log "[STEP 11] MDS default memory capped from ${default_sensor_mem_gb}GiB to NUMA1 safe limit ${numa1_mem_limit_gb}GiB."
      default_sensor_mem_gb="${numa1_mem_limit_gb}"
    fi
  fi
  
  # Default vCPU: NUMA1 CPUs minus 4 (4 CPUs reserved for host)
  # This ensures Sensor gets NUMA1 CPUs except 4 reserved for host
  local default_sensor_vcpus
  if [[ "${numa_nodes}" -ge 2 && ${node1_count} -gt 0 ]]; then
    # Allocate NUMA1 CPUs minus 4 (4 CPUs reserved for host)
    default_sensor_vcpus=$(numa_default_vm_vcpus "${node1_cpus}" 4) || {
      log "[ERROR] NUMA1 has ${node1_count} online CPU(s); cannot reserve 4 for the host and allocate MDS vCPUs."
      whiptail_msgbox "STEP 11 - NUMA1 CPU Capacity" "MDS requires at least 5 online NUMA1 CPUs to reserve 4 for the host.\nNUMA1 online CPUs: ${node1_count}" 12 80
      return 1
    }
  else
    # NUMA detection failed: Total CPUs minus 4 as fallback
    default_sensor_vcpus=$((total_cpus - host_reserve_cpus - ${AIO_VCPUS:-$(((total_cpus - host_reserve_cpus) / 2))}))
    [[ ${default_sensor_vcpus} -lt 2 ]] && default_sensor_vcpus=2
  fi
  
  # Leave the previous 350GiB Sensor VM default alone on a 400GiB LV.
  # Only a smaller Sensor host LV requires a smaller guest disk.
  local default_sensor_disk_gb=350
  local sensor_host_lv_gb=""
  local capacity_limited_sensor_disk=0
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    sensor_host_lv_gb=$(sudo lvs --noheadings --units g --nosuffix -o lv_size "${LV_LOCATION:-ubuntu-vg}/lv_sensor_root_mds" 2>/dev/null | lvm_floor_units || true)
  fi
  if [[ -z "${sensor_host_lv_gb}" && "${SENSOR_LV_SIZE_GB_PER_VM:-}" =~ ^[0-9]+$ ]]; then
    sensor_host_lv_gb="${SENSOR_LV_SIZE_GB_PER_VM}"
  fi
  if [[ "${sensor_host_lv_gb}" =~ ^[0-9]+$ ]] && (( sensor_host_lv_gb < 380 )); then
    capacity_limited_sensor_disk=1
    default_sensor_disk_gb=$(sensor_recommended_disk_gb "${sensor_host_lv_gb}" || true)
    if [[ -z "${default_sensor_disk_gb}" ]]; then
      log "[ERROR] Sensor LV (${sensor_host_lv_gb}GiB) is too small for an 80GiB guest disk plus 30GiB host filesystem headroom."
      return 1
    fi
    log "[STEP 11] Capacity-limited Sensor VM disk: ${default_sensor_disk_gb}GiB (host LV=${sensor_host_lv_gb}GiB)."
  fi
  local input_sensor_disk_gb="${SENSOR_DISK_SIZE_GB:-${default_sensor_disk_gb}}"
  if [[ ! "${input_sensor_disk_gb}" =~ ^[0-9]+$ ]] || \
     { (( capacity_limited_sensor_disk == 1 )) && (( input_sensor_disk_gb > default_sensor_disk_gb )); }; then
    input_sensor_disk_gb="${default_sensor_disk_gb}"
  fi

  # Use existing values if set, otherwise use calculated defaults
  : "${SENSOR_MEMORY_MB:=}"
  : "${SENSOR_VCPUS:=}"
  : "${SENSOR_LV_SIZE_GB_PER_VM:=}"
  : "${SENSOR_DISK_SIZE_GB:=}"
  
  # 1) Memory
  # Always use calculated default value for input box (not saved value)
  local sensor_mem_gb="${default_sensor_mem_gb}"
  local _SENSOR_MEM_INPUT
  local mem_input_rc
  _SENSOR_MEM_INPUT="$(whiptail_inputbox "STEP 11 - Sensor (MDS) memory" "Enter memory (GB) for Sensor VM (mds).\n\nTotal memory: ${total_mem_gb}GB\nHost reserve (12%, minimum 4 GiB): ${host_reserve_gb}GB\nAvailable: ${available_mem_gb}GB\nDefault value: ${default_sensor_mem_gb}GB (30% baseline, capped by NUMA1 when applicable)\nNUMA1 safe limit: ${numa1_mem_limit_gb:-N/A}GB\nExample: Enter ${default_sensor_mem_gb}" "${default_sensor_mem_gb}" 14 80)"
  mem_input_rc=$?

  if [ ${mem_input_rc} -ne 0 ]; then
    # User canceled
    log "[STEP 11] User canceled memory input. Exiting step."
    return 2
  fi

  if [ -n "${_SENSOR_MEM_INPUT}" ]; then
    if [[ "${_SENSOR_MEM_INPUT}" =~ ^[0-9]+$ ]] && [ "${_SENSOR_MEM_INPUT}" -gt 0 ]; then
      sensor_mem_gb="${_SENSOR_MEM_INPUT}"
    else
      whiptail_msgbox "STEP 11 - Sensor memory" "Invalid memory value.\nUsing current default (${default_sensor_mem_gb} GB)." 10 70
      sensor_mem_gb="${default_sensor_mem_gb}"
    fi
  else
    # Empty input - use default
    sensor_mem_gb="${default_sensor_mem_gb}"
  fi

  # 2) vCPU
  local vcpu_default_msg
  if [[ "${numa_nodes}" -ge 2 && ${node1_count} -gt 0 ]]; then
    vcpu_default_msg="Enter number of vCPUs for Sensor VM (mds).\n\nTotal logical CPUs: ${total_cpus}\nNUMA1 CPUs: ${node1_count}\nDefault value: ${default_sensor_vcpus} (NUMA1 online CPUs - 4 for host)\nPress Enter for automatic value or enter a different vCPU count.\nExample: Enter ${default_sensor_vcpus}"
  else
    vcpu_default_msg="Enter number of vCPUs for Sensor VM (mds).\n\nTotal logical CPUs: ${total_cpus}\nDefault value: ${default_sensor_vcpus} (single-NUMA fallback)\nPress Enter for automatic value or enter a different vCPU count.\nExample: Enter ${default_sensor_vcpus}"
  fi
  local _SENSOR_VCPU_INPUT
  local vcpu_input_rc
  _SENSOR_VCPU_INPUT="$(whiptail_inputbox "STEP 11 - Sensor (MDS) vCPU" "${vcpu_default_msg}" "${default_sensor_vcpus}" 12 70)"
  vcpu_input_rc=$?

  local sensor_vcpus
  if [ ${vcpu_input_rc} -ne 0 ]; then
    # User canceled
    log "[STEP 11] User canceled vCPU input. Exiting step."
    return 2
  fi

  if [ -n "${_SENSOR_VCPU_INPUT}" ]; then
    if [[ "${_SENSOR_VCPU_INPUT}" =~ ^[0-9]+$ ]] && [ "${_SENSOR_VCPU_INPUT}" -gt 0 ]; then
      sensor_vcpus="${_SENSOR_VCPU_INPUT}"
    else
      whiptail_msgbox "STEP 11 - Sensor vCPU" "Invalid vCPU value.\nUsing current default (${default_sensor_vcpus})." 10 70
      sensor_vcpus="${default_sensor_vcpus}"
    fi
  else
    # Empty input - use default
    sensor_vcpus="${default_sensor_vcpus}"
  fi

  # Reject over-allocation before touching any existing Sensor VM.
  if (( numa_nodes >= 2 )); then
    if ! numa_validate_guest_request "mds" 1 "${sensor_vcpus}" "${sensor_mem_gb}"; then
      whiptail_msgbox "STEP 11 - NUMA1 capacity exceeded" "The selected Sensor vCPU/memory does not fit NUMA1.\nReview the NUMA1 CPU count and memory limit above; no Sensor VM deployment has started." 15 80
      return 1
    fi
  fi

  # 3) Disk size
  local _SENSOR_DISK_INPUT
  local disk_input_rc
  _SENSOR_DISK_INPUT="$(whiptail_inputbox "STEP 11 - Sensor (MDS) disk" "Enter disk size (GB) for Sensor VM (mds).\n\nThis virtual disk is intentionally smaller than the host Sensor LV to preserve host filesystem headroom.\nMinimum size: 80GB\nDefault value: ${default_sensor_disk_gb}GB\nExample: Enter ${default_sensor_disk_gb}" "${input_sensor_disk_gb}" 14 80)"
  disk_input_rc=$?

  local sensor_disk_gb
  if [ ${disk_input_rc} -ne 0 ]; then
    # User canceled
    log "[STEP 11] User canceled disk size input. Exiting step."
    return 2
  fi

  if [ -n "${_SENSOR_DISK_INPUT}" ]; then
    if [[ "${_SENSOR_DISK_INPUT}" =~ ^[0-9]+$ ]] && [ "${_SENSOR_DISK_INPUT}" -gt 0 ]; then
      if [[ "${_SENSOR_DISK_INPUT}" -lt 80 ]]; then
        whiptail_msgbox "STEP 11 - Sensor disk" "Minimum disk size is 80GB.\nUsing current default (${default_sensor_disk_gb} GB)." 10 70
        sensor_disk_gb="${default_sensor_disk_gb}"
      else
        sensor_disk_gb="${_SENSOR_DISK_INPUT}"
      fi
    else
      whiptail_msgbox "STEP 11 - Sensor disk" "Invalid disk size value.\nUsing current default (${default_sensor_disk_gb} GB)." 10 70
      sensor_disk_gb="${default_sensor_disk_gb}"
    fi
  else
    # Empty input - use default
    sensor_disk_gb="${default_sensor_disk_gb}"
  fi

  if (( capacity_limited_sensor_disk == 1 )) && (( sensor_disk_gb > default_sensor_disk_gb )); then
    whiptail_msgbox "STEP 11 - Insufficient Sensor LV" "Sensor VM disk ${sensor_disk_gb}GiB would exceed the safe ${default_sensor_disk_gb}GiB capacity of the ${sensor_host_lv_gb}GiB Sensor LV.\nKeep at least 30GiB of host filesystem headroom." 15 85
    return 1
  fi

  if ! installer_vm_budget_check "AIO + Sensor" "${sensor_vcpus}" "${sensor_mem_gb}" "${AIO_VCPUS:-0}" "${AIO_MEMORY_GB:-0}"; then
    whiptail_msgbox "STEP 11 - Insufficient host resources" "Combined AIO and Sensor vCPU/RAM allocation exceeds host capacity. Adjust either VM before deployment." 14 80
    return 1
  fi

  # Convert memory to MB
  local mem_mds=$(( sensor_mem_gb * 1024 ))
  local cpus_mds="${sensor_vcpus}"
  local disksize="${sensor_disk_gb}"

  # Preflight: never ask qemu-img to shrink the base image, and never request a
  # VM disk larger than the Sensor LV that will contain the RAW disk.
  if [[ "${DRY_RUN}" -eq 0 ]]; then
    local image_virtual_bytes
    local image_virtual_gib
    local requested_disk_bytes=$((disksize * 1024 * 1024 * 1024))
    local sensor_lv_bytes
    local sensor_lv_gib

    image_virtual_bytes="$(get_qcow2_virtual_size_bytes "${sensor_image_path}" 2>/dev/null || true)"
    if [[ ! "${image_virtual_bytes}" =~ ^[0-9]+$ ]]; then
      whiptail_msgbox "STEP 11 - Image Metadata Error"         "Could not read the virtual size of the Sensor image:\n\n${sensor_image_path}\n\nDeployment has been stopped before qemu-img conversion."         14 88
      log "[ERROR] Could not read Sensor qcow2 virtual size: ${sensor_image_path}"
      return 1
    fi
    image_virtual_gib=$(( (image_virtual_bytes + 1024*1024*1024 - 1) / (1024*1024*1024) ))

    if (( requested_disk_bytes < image_virtual_bytes )); then
      whiptail_msgbox "STEP 11 - Disk Size Too Small"         "The requested Sensor disk size would shrink the qcow2 image and is not allowed.\n\nSensor image: ${sensor_image_path}\nImage virtual size: ${image_virtual_gib}GB\nRequested disk size: ${disksize}GB\n\nEnter at least ${image_virtual_gib}GB. The installer will not use qemu-img --shrink."         18 92
      log "[ERROR] STEP 11 blocked: requested disk ${disksize}GB < image virtual size ${image_virtual_gib}GB"
      return 1
    fi

    sensor_lv_bytes=$(sudo lvs --noheadings --units b --nosuffix -o lv_size ubuntu-vg/lv_sensor_root_mds 2>/dev/null       | awk 'NF {gsub(/[^0-9.]/, "", $1); printf "%.0f\n", $1; exit}')
    if [[ ! "${sensor_lv_bytes}" =~ ^[0-9]+$ ]]; then
      log "[ERROR] Could not determine Sensor LV size for STEP 11 preflight."
      return 1
    fi
    sensor_lv_gib=$((sensor_lv_bytes / 1024 / 1024 / 1024))
    if (( requested_disk_bytes > sensor_lv_bytes )); then
      whiptail_msgbox "STEP 11 - Disk Size Exceeds Sensor LV"         "The requested VM disk does not fit in the Sensor LV.\n\nSensor LV size: ${sensor_lv_gib}GB\nRequested disk size: ${disksize}GB\n\nEnter a value no larger than ${sensor_lv_gib}GB, or recreate the Sensor LV in STEP 10 with a larger size."         17 92
      log "[ERROR] STEP 11 blocked: requested disk ${disksize}GB > Sensor LV ${sensor_lv_gib}GB"
      return 1
    fi

    log "[STEP 11] Sensor image preflight passed: format=qcow2, virtual_size=${image_virtual_gib}GB, requested_disk=${disksize}GB, LV=${sensor_lv_gib}GB"
  fi

  # Store the exact online pCPU IDs reserved for Sensor on NUMA1; do not
  # truncate a Linux range string such as 24-47,72-95 by comma.
  local sensor_cpuset_mds
  if (( numa_nodes >= 2 )); then
    sensor_cpuset_mds=$(numa_take_cpus "${node1_cpus}" "${sensor_vcpus}") || {
      log "[ERROR] Requested MDS CPU count exceeds NUMA1 online CPU list."
      return 1
    }
    log "[STEP 11] MDS NUMA1 CPU selection: ${sensor_cpuset_mds}"
  else
    log "[STEP 11] Single NUMA node; retaining legacy sequential CPU allocation."
    sensor_cpuset_mds="0-$((sensor_vcpus-1))"
  fi

  # Save configuration
  SENSOR_MEMORY_MB="${mem_mds}"
  SENSOR_MEMORY_MB_PER_VM="${mem_mds}"
  SENSOR_TOTAL_MEMORY_MB="${mem_mds}"
  SENSOR_VCPUS="${cpus_mds}"
  SENSOR_VCPUS_PER_VM="${cpus_mds}"
  SENSOR_TOTAL_VCPUS="${cpus_mds}"
  SENSOR_CPUSET_MDS="${sensor_cpuset_mds}"
  SENSOR_DISK_SIZE_GB="${sensor_disk_gb}"

  log "Configured sensor vCPU: ${SENSOR_VCPUS} (mds cpuset=${SENSOR_CPUSET_MDS})"
  log "Configured Sensor storage: host LV=${SENSOR_LV_SIZE_GB_PER_VM:-unknown}GB, VM disk=${SENSOR_DISK_SIZE_GB}GB"

  if type save_config >/dev/null 2>&1; then
    save_config
  fi

  #######################################
  # 2.5) Remove an existing Sensor VM only after all image/disk preflights pass
  #######################################
  local SENSOR_VMS=("mds")
  local vm_exists="no"
  if virsh list --all | grep -Eq "\smds\s" 2>/dev/null; then
    vm_exists="yes"
  fi

  if [[ "${vm_exists}" == "yes" ]]; then
    for vm in "${SENSOR_VMS[@]}"; do
      if virsh dominfo "${vm}" >/dev/null 2>&1; then
        if ! confirm_destroy_vm "${vm}" "STEP 11 - Sensor VM Deployment"; then
          log "[STEP 11] Existing ${vm} VM was kept; redeployment canceled."
          return 2
        fi

        log "[STEP 11] Exact confirmation received. Deleting existing ${vm} VM."
        if virsh list --state-running | grep -q "\s${vm}\s" 2>/dev/null; then
          run_cmd "virsh destroy ${vm}" || return $?
        fi
        run_cmd "virsh undefine ${vm} --remove-all-storage" || return $?
      fi
    done
  fi


  #######################################
  # 3) Sensor VM deployment (mds single)
  #######################################
  log "[STEP 11] Starting sensor VM deployment for mds"

  local release="${SENSOR_VERSION}"
  local nodownload="1"

  # common environment variables
  export disksize="${disksize}"

  local hostname="mds"
  log "[STEP 11] -------- ${hostname} deployment started --------"
    
    local installdir="/var/lib/libvirt/images/${hostname}"
    local cpus="${cpus_mds}"
    local memory="${mem_mds}"

  # Configure environment variables (NAT mode only)
  export BRIDGE="virbr0"
  export SENSOR_BRIDGE="virbr0"
  export NETWORK_MODE="nat"
  
  # NAT IP assignment (mds uses 192.168.122.3)
  # NOTE: DHCP is disabled per Ubuntu 24.04 deployment guide, so virbr0.status file will NOT be created
  # Static IP (192.168.122.3) is used instead, so retrieve_ip_nat() will be skipped
  export IP="192.168.122.3"
  export LOCAL_IP="192.168.122.3"
  export NETMASK="255.255.255.0"
  export GATEWAY="192.168.122.1"
  export DNS="8.8.8.8"
  
  log "[STEP 11] ${hostname} (NAT) environment variables: IP=${LOCAL_IP}"
  
  # NAT Mode: Ensure default network is started
  if [[ "${DRY_RUN}" -ne 1 ]]; then
    log "[STEP 11] NAT Mode - Ensuring default network is ready..."
    if ! virsh net-list | grep -q "default.*active"; then
      log "[STEP 11] Starting default libvirt network..."
      virsh net-start default 2>/dev/null || true
      sleep 2
    fi
    
    # Verify network is active
    if virsh net-list | grep -q "default.*active"; then
      log "[STEP 11] Default network is active (DHCP disabled, using static IP ${LOCAL_IP})"
    else
      log "[WARNING] Default network could not be started"
    fi
  fi

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    # For NAT mode, add --ip to specify static IP and skip retrieve_ip_nat() wait
    local deploy_cmd="bash '${script_path}' -- --hostname='${hostname}' --release='${release}' --CPUS='${cpus}' --MEM='${memory}' --DISKSIZE='${disksize}' --installdir='${installdir}' --nodownload='${nodownload}' --bridge='${BRIDGE}' --ip='${LOCAL_IP}' --netmask='${NETMASK}' --gw='${GATEWAY}' --dns='${DNS}' --nointeract='true'"
    log "[DRY-RUN] ${hostname} deployment command:\n${deploy_cmd}"
  else
    cd "/var/lib/libvirt/images/mds/images" || return 1
    
    # Verify script exists and is executable
    if [[ ! -f "virt_deploy_modular_ds.sh" ]]; then
      log "ERROR: Deployment script not found: virt_deploy_modular_ds.sh"
      return 1
    fi
    
    if [[ ! -x "virt_deploy_modular_ds.sh" ]]; then
      log "[WARN] Deployment script is not executable. Adding execute permission..."
      chmod +x virt_deploy_modular_ds.sh
    fi
    
    set +e
      
    # NAT Mode: Add static IP parameters to skip retrieve_ip_nat() wait
    # Add --nointeract=true to prevent interactive prompts
    cmd_line="bash virt_deploy_modular_ds.sh -- \
      --hostname=\"${hostname}\" \
      --release=\"${release}\" \
      --CPUS=\"${cpus}\" \
      --MEM=\"${memory}\" \
      --DISKSIZE=\"${disksize}\" \
      --installdir=\"${installdir}\" \
      --nodownload=\"${nodownload}\" \
      --bridge=\"${BRIDGE}\" \
      --ip=\"${LOCAL_IP}\" \
      --netmask=\"${NETMASK}\" \
      --gw=\"${GATEWAY}\" \
      --dns=\"${DNS}\" \
      --nointeract=\"true\""

    log "[INFO] execution: ${cmd_line}"
    log "[INFO] Wait 2 minutes (120 seconds) then automatically proceed to next step."
    log "[INFO] NAT Mode: Using static IP ${LOCAL_IP} (skips DHCP IP assignment wait and virbr0.status file check)"

    # Configure timeout 120 seconds (2 minutes)
    set +e
    timeout 120s bash -c "${cmd_line}" 2>&1 | tee "${STATE_DIR}/deploy_${hostname}.log"
    local rc=${PIPESTATUS[0]}
    set -e

      # [Core] Exit code check and force success handling
      if [[ ${rc} -eq 0 ]]; then
         log "[SUCCESS] ${hostname} deployment script terminated normally."
      else
         # Check if VM is alive despite error
         if virsh list --state-running | grep -q "${hostname}"; then
            log "[WARN] Deployment script timeout (${rc}) but VM(${hostname}) is running. (treated as success)"
            rc=0
         else
            log "[ERROR] ${hostname} deployment failed (rc=${rc}). VM is not running."
            return 1
         fi
      fi
    fi

  log "[STEP 11] Sensor VM deployment completed"

  #######################################
  # 4) Generate the manual Sensor management NIC guard installer
  #######################################
  local sensor_guard_generation_status="Not queued"
  local sensor_guard_path="/home/stellar/sensor-mgmt-nic-guard-installer.sh"
  if schedule_sensor_mgmt_nic_guard_generation "mds" "virbr0" "STEP 11 deployment"; then
    sensor_guard_path="${SENSOR_MGMT_GUARD_OUTPUT_PATH:-${sensor_guard_path}}"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
      sensor_guard_generation_status="Would be queued (DRY-RUN)"
    else
      sensor_guard_generation_status="Queued in background"
    fi
  else
    sensor_guard_generation_status="Queue failed - check installer log"
    log "[WARN] STEP 11 completed, but Sensor management NIC guard generation could not be queued."
  fi
  
  # Create summary message
  local tmp_summary="/tmp/step11_summary.txt"
  {
    echo "STEP 11 - Sensor VM Deployment Summary"
    echo "═══════════════════════════════════════════════════════════"
  if [[ "${DRY_RUN}" -eq 1 ]]; then
      echo "🔍 DRY-RUN MODE: No actual deployment was made"
      echo
      echo "📊 SIMULATED STATUS:"
      echo "  • VM name: mds"
      echo "  • VM status: Would be created"
      echo
      echo "ℹ️  In real execution mode, the following would occur:"
      echo "  1. VM Deployment:"
      echo "     - Sensor VM (mds) would be created"
      echo "     - Hostname: mds"
      echo "     - Network: NAT mode (virbr0, 192.168.122.3)"
      echo "     - vCPU: ${cpus_mds}"
      echo "     - Memory: ${mem_mds}MB"
      echo "     - Disk: ${disksize}GB"
      echo
      echo "  2. Network Configuration:"
      echo "     - Bridge: virbr0 (NAT)"
      echo "     - IP: 192.168.122.3"
      echo "     - Gateway: 192.168.122.1"
      echo
      echo "🛡️  SENSOR MANAGEMENT NIC GUARD:"
      echo "  • Status: ${sensor_guard_generation_status}"
      echo "  • Output: ${sensor_guard_path}"
      echo "  • Copy the single generated file to the Sensor VM and run it once as root"
      echo
      echo "⚠️  IMPORTANT:"
      echo "  • VM deployment requires sensor image and script from STEP 10"
      echo "  • Initial boot may take time due to Cloud-Init operations"
    else
      echo "✅ EXECUTION COMPLETED"
      echo
      echo "📊 DEPLOYMENT STATUS:"
      local vm_state="unknown"
      if virsh dominfo mds >/dev/null 2>&1; then
        vm_state=$(virsh domstate mds 2>/dev/null || echo "unknown")
        echo "  • VM name: mds"
        echo "  • VM status: ${vm_state}"
        echo "    ✅ Sensor VM created successfully"
      else
        echo "  • VM name: mds"
        echo "  • VM status: Not found"
        echo "    ⚠️  VM creation may have failed"
      fi
      echo
      echo "🖥️  VM CONFIGURATION:"
      echo "  • Hostname: mds"
      echo "  • vCPU: ${cpus_mds}"
      echo "  • Memory: ${mem_mds}MB"
      echo "  • Disk: ${disksize}GB"
      echo
      echo "🌐 NETWORK CONFIGURATION:"
      echo "  • Network mode: NAT"
      echo "  • Bridge: virbr0"
      echo "  • IP address: 192.168.122.3"
      echo "  • Gateway: 192.168.122.1"
      echo "  • Netmask: 255.255.255.0"
      echo
      echo "🛡️  SENSOR MANAGEMENT NIC GUARD:"
      echo "  • Status: ${sensor_guard_generation_status}"
      echo "  • Output: ${sensor_guard_path}"
      echo "  • Manual Sensor command: bash sensor-mgmt-nic-guard-installer.sh"
      echo "  • The installed service checks the management MAC on every reboot and keeps it as eth0"
      echo
      echo "⚠️  IMPORTANT:"
      echo "  • Initial boot may take time due to Cloud-Init operations"
      echo "  • Check VM status with: virsh list --all"
      echo "  • Access VM console with: virsh console mds"
      echo "  • Proceed to STEP 12 for PCI passthrough and CPU affinity"
    fi
  } > "${tmp_summary}"
  
  show_textbox "STEP 11 - Sensor VM Deployment Summary" "${tmp_summary}"
  
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - ${STEP_NAME} ====="
  log "[STEP 11] Sensor VM deployment completed successfully."
  
  return 0
}


step_12_sensor_passthrough() {
    local STEP_ID="12_sensor_passthrough"

    echo
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP START: ${STEP_ID} - 12. Sensor PCI Passthrough / CPU Affinity configuration and verify ====="

    # config as de
    if type load_config >/dev/null 2>&1; then
        load_config
    fi

    local _DRY="${DRY_RUN:-0}"
    local SENSOR_VMS=("mds")

    ###########################################################################
    # Check NUMA count (use lscpu)
    ###########################################################################
    local numa_nodes=1
    numa_nodes=$(numa_node_count)
    log "[STEP 12] Online NUMA node count: ${numa_nodes}"

    ###########################################################################
    # common path
    ###########################################################################
    local SRC_BASE="/var/lib/libvirt/images"
    local IMAGES_BASE="/var/lib/libvirt/images"   # mds=/var/lib/libvirt/images/mds

    ###########################################################################
    # Process each Sensor VM in SENSOR_VMS array
    ###########################################################################
    # Store sensor results for combined display
    local sensor_result_files=()
    
    for SENSOR_VM in "${SENSOR_VMS[@]}"; do
        log "[STEP 12] ----- Sensor VM processing start: ${SENSOR_VM} -----"

        #######################################################################
        # 0. Determine mount point + check mount
        #######################################################################
        local DST_BASE="${IMAGES_BASE}/mds"

        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] (${SENSOR_VM}) (MOUNTCHK) mountpoint -q ${DST_BASE}"
        else
            if ! mountpoint -q "${DST_BASE}" 2>/dev/null; then
                whiptail_msgbox "STEP 12 - Mount Error" "${SENSOR_VM}: ${DST_BASE} is not mounted.\n\nPlease complete STEP 10 mount of ${DST_BASE} first." 12 70
                log "[STEP 12] ERROR: ${SENSOR_VM}: ${DST_BASE} not mounted → skip this VM"
                continue
            fi
        fi

        #######################################################################
        # 1. Check Sensor VM existence
        #######################################################################
        if ! virsh dominfo "${SENSOR_VM}" >/dev/null 2>&1; then
            log "[STEP 12] WARNING: Sensor VM(${SENSOR_VM}) not found. Skip this VM."
            continue
        fi

        #######################################################################
        # [MODIFIED] 1.5. Verify sensor image directory location (Per VM)
        #  - Since mountpoints are now /var/lib/libvirt/images/mds*, 
        #    VM images should already be in the correct location
        #  - No move operation needed, just verify paths
        #######################################################################
        local VM_IMAGE_DIR="${DST_BASE}/${SENSOR_VM}"   # /var/lib/libvirt/images/mds/mds
        local VM_IMAGE_DIR_ALT="${SRC_BASE}/${SENSOR_VM}"   # /var/lib/libvirt/images/mds (alternative check)

        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] (${SENSOR_VM}) verify image directory location at ${VM_IMAGE_DIR} or ${VM_IMAGE_DIR_ALT}"
        else
            # Safely stop if VM is running (for PCI passthrough configuration)
            if virsh list --name | grep -q "^${SENSOR_VM}$"; then
                log "[STEP 12] ${SENSOR_VM}: Running → shutdown"
                virsh shutdown "${SENSOR_VM}" >/dev/null 2>&1 || true

                local t=0
                while virsh list --name | grep -q "^${SENSOR_VM}$"; do
                    sleep 2
                    t=$((t+2))
                    if [[ $t -ge 120 ]]; then
                        log "[WARN] ${SENSOR_VM}: shutdown timeout → destroy"
                        virsh destroy "${SENSOR_VM}" >/dev/null 2>&1 || true
                        break
                    fi
                done
            fi

            # Ensure mount point directory exists
            sudo mkdir -p "${DST_BASE}"

            # Verify image directory location
            # Since mountpoints are now directly under /var/lib/libvirt/images/mds*,
            # the image directory should be at ${DST_BASE}/${SENSOR_VM} or ${SRC_BASE}/${SENSOR_VM}
            if [[ ! -d "${VM_IMAGE_DIR}" && ! -d "${VM_IMAGE_DIR_ALT}" ]]; then
                log "[STEP 12] ${SENSOR_VM}: WARN: Image directory not found at ${VM_IMAGE_DIR} or ${VM_IMAGE_DIR_ALT}"
                log "[STEP 12] ${SENSOR_VM}: This may be normal if STEP 11 has not been executed yet"
            else
                log "[STEP 12] ${SENSOR_VM}: Image directory verified"
            fi

            # Check if source files referenced by XML actually exist
            log "[STEP 12] ${SENSOR_VM}: Check XML source file existence"
            local missing=0
            while read -r f; do
                [[ -z "${f}" ]] && continue
                if [[ ! -e "${f}" ]]; then
                    log "[STEP 12] ${SENSOR_VM}: ERROR: missing file: ${f}"
                    missing=$((missing+1))
                fi
            done < <(virsh dumpxml "${SENSOR_VM}" | awk -F"'" '/<source file=/{print $2}')

            if [[ "${missing}" -gt 0 ]]; then
                whiptail_msgbox "STEP 12 - File Missing" "${SENSOR_VM}: ${missing} files referenced by VM XML are missing.\n\nPlease redeploy STEP 11 or check image file location." 12 70
                log "[STEP 12] ${SENSOR_VM}: ERROR: XML source file missing count=${missing} → may not be able to start"
            fi
        fi

        #######################################################################
        # 2. Connect PCI Passthrough device (Action) - mds only
        #######################################################################
        local VM_PCIS="${SENSOR_SPAN_VF_PCIS_MDS:-}"

        if [[ "${SPAN_ATTACH_MODE}" == "pci" && -n "${VM_PCIS}" ]]; then
            # Cleanup: remove stale hostdev PCI devices not in current config
            local vm_running=0
            if virsh list --state-running | grep -q "^${SENSOR_VM}$"; then
                vm_running=1
            fi

            # Normalize desired PCI list into a set
            declare -A desired_pci_set
            local p
            for p in ${VM_PCIS}; do
                local np
                np="$(normalize_pci "${p}")"
                np="$(echo "${np}" | tr '[:upper:]' '[:lower:]')"
                desired_pci_set["${np}"]=1
            done

            # Extract current hostdev source PCI addresses (persistent config)
            local current_pcis=()
            while IFS= read -r pci_addr; do
                [[ -z "${pci_addr}" ]] && continue
                current_pcis+=("${pci_addr}")
            done < <(list_vm_hostdev_pcis "${SENSOR_VM}" | tr '[:upper:]' '[:lower:]' | sort -u)

            if [[ ${#current_pcis[@]} -gt 0 ]]; then
                for p in "${current_pcis[@]}"; do
                    local np
                    np="$(normalize_pci "${p}")"
                    np="$(echo "${np}" | tr '[:upper:]' '[:lower:]')"
                    if [[ -z "${desired_pci_set[${np}]:-}" ]]; then
                        local detach_xml="${STATE_DIR}/pci_detach_${SENSOR_VM}_${np//[:.]/_}.xml"
                        cat > "${detach_xml}" <<EOF
<hostdev mode='subsystem' type='pci' managed='yes'>
  <source>
    <address domain='0x${np:0:4}' bus='0x${np:5:2}' slot='0x${np:8:2}' function='0x${np:11:1}'/>
  </source>
</hostdev>
EOF
                        log "[STEP 12] ${SENSOR_VM}: Detaching stale PCI device ${np}"
                        if [[ "${vm_running}" -eq 1 ]]; then
                            virsh detach-device "${SENSOR_VM}" "${detach_xml}" --live --config >/dev/null 2>&1 || true
                        else
                            virsh detach-device "${SENSOR_VM}" "${detach_xml}" --config >/dev/null 2>&1 || true
                        fi
                    fi
                done
            fi

            log "[STEP 12] ${SENSOR_VM}: Starting PCI passthrough device connection (pcis=${VM_PCIS})"

            for pci_full in ${VM_PCIS}; do
                if [[ "${pci_full}" =~ ^([0-9a-f]{4}):([0-9a-f]{2}):([0-9a-f]{2})\.([0-9a-f])$ ]]; then
                    local d="0x${BASH_REMATCH[1]}"
                    local b="0x${BASH_REMATCH[2]}"
                    local s="0x${BASH_REMATCH[3]}"
                    local f="0x${BASH_REMATCH[4]}"

                    local pci_xml="${STATE_DIR}/pci_${SENSOR_VM}_${pci_full//:/_}.xml"
                    cat > "${pci_xml}" <<EOF
<hostdev mode='subsystem' type='pci' managed='yes'>
  <source>
    <address domain='${d}' bus='${b}' slot='${s}' function='${f}'/>
  </source>
</hostdev>
EOF
                    if virsh dumpxml "${SENSOR_VM}" | grep -q "address.*bus='${b}'.*slot='${s}'.*function='${f}'"; then
                        log "[INFO] ${SENSOR_VM}: PCI device(${pci_full}) is already connected."
                    else
                        log "[ACTION] ${SENSOR_VM}: Connecting PCI device (${pci_full}) to VM..."
                        if [[ "${_DRY}" -eq 0 ]]; then
                            # Check if VM is running
                            local vm_running=0
                            if virsh list --state-running | grep -q "^${SENSOR_VM}$"; then
                                vm_running=1
                            fi
                            
                            # Use --live only if VM is running, otherwise use --config only
                            local attach_opts="--config"
                            if [[ "${vm_running}" -eq 1 ]]; then
                                attach_opts="--config --live"
                                log "[INFO] ${SENSOR_VM}: VM is running, using --live option"
                            else
                                log "[INFO] ${SENSOR_VM}: VM is not running, using --config only"
                            fi
                            
                            if virsh attach-device "${SENSOR_VM}" "${pci_xml}" ${attach_opts}; then
                                log "[SUCCESS] ${SENSOR_VM}: Device connection successful"
                            else
                                log "[ERROR] ${SENSOR_VM}: Device connection failed (already in use or check IOMMU configuration)"
                            fi
                        else
                            log "[DRY-RUN] virsh attach-device ${SENSOR_VM} ${pci_xml} --config --live"
                        fi
                    fi
                else
                    log "[WARN] ${SENSOR_VM}: PCI format is incorrect: ${pci_full}"
                fi
            done
        else
            log "[INFO] ${SENSOR_VM}: PCI passthrough mode is not configured or no target device. (pcis=${VM_PCIS:-<empty>})"
        fi

        #######################################################################
        # 3. Verify connection status (Verification)
        #######################################################################
        log "[STEP 12] ${SENSOR_VM}: Final PCI Passthrough status check"

        local hostdev_count=0
        if virsh dumpxml "${SENSOR_VM}" | grep -q "<hostdev.*type='pci'"; then
            hostdev_count=$(virsh dumpxml "${SENSOR_VM}" | grep -c "<hostdev.*type='pci'" || echo "0")
            log "[STEP 12] ${SENSOR_VM}: ${hostdev_count} PCI hostdev devices connected"
        else
            log "[WARN] ${SENSOR_VM}: No PCI hostdev devices found."
        fi

        #######################################################################
        # 4. Apply CPU and strict local memory policy to NUMA1.
        #######################################################################
        local cpuset_for_vm=""
        if (( numa_nodes >= 2 )); then
            cpuset_for_vm=$(numa_node_cpu_list 1) || {
                log "[ERROR] ${SENSOR_VM}: NUMA1 topology unavailable."
                return 1
            }
            if ! numa_apply_vm_policy "${SENSOR_VM}" 1; then
                log "[ERROR] ${SENSOR_VM}: NUMA1 CPU/memory policy failed."
                return 1
            fi
        fi

        #######################################################################
        # 4.5 Safe restart to apply configuration
        #######################################################################
        if ! restart_vm_safely "${SENSOR_VM}"; then
            log "[WARN] ${SENSOR_VM}: VM restart failed, but continuing..."
        fi

        #######################################################################
        # 4.6 Regenerate the manual Sensor management NIC guard installer
        #     using the current libvirt management MAC.
        #######################################################################
        local sensor_guard_generation_status="Not queued"
        local sensor_guard_path="/home/stellar/sensor-mgmt-nic-guard-installer.sh"
        if schedule_sensor_mgmt_nic_guard_generation "${SENSOR_VM}" "virbr0" "STEP 12 passthrough"; then
            sensor_guard_path="${SENSOR_MGMT_GUARD_OUTPUT_PATH:-${sensor_guard_path}}"
            if [[ "${_DRY}" -eq 1 ]]; then
                sensor_guard_generation_status="Would be queued (DRY-RUN)"
            else
                sensor_guard_generation_status="Queued in background"
            fi
        else
            sensor_guard_generation_status="Queue failed - check installer log"
            log "[WARN] ${SENSOR_VM}: Sensor management NIC guard generation could not be queued."
        fi

        #######################################################################
        # 5. Result report (Per VM)
        #######################################################################
        # Get actual CPU affinity setting for display
        local actual_cpuset=""
        if [[ "${numa_nodes}" -gt 1 ]]; then
            actual_cpuset="${cpuset_for_vm:-}"
            if [[ -z "${actual_cpuset}" ]]; then
                # Try to get from virsh if already configured
                actual_cpuset=$(virsh emulatorpin "${SENSOR_VM}" --config 2>/dev/null | grep "emulator: CPU Affinity" | sed 's/.*: //' || echo "")
            fi
        fi
        
        local result_file="/tmp/step12_result_${SENSOR_VM}.txt"
        {
            echo "STEP 12 - PCI Passthrough / CPU Affinity Verification (${SENSOR_VM})"
            echo "═══════════════════════════════════════════════════════════"
            if [[ "${_DRY}" -eq 1 ]]; then
                echo "🔍 DRY-RUN MODE: No actual changes were made"
                echo
                echo "📊 SIMULATED STATUS:"
                echo "  • VM status: Would be checked"
                echo "  • PCI passthrough: Would be configured"
                echo "  • CPU affinity: Would be applied"
                echo
                echo "ℹ️  In real execution mode, the following would occur:"
                echo "  1. PCI Passthrough Configuration:"
                if [[ "${SPAN_ATTACH_MODE}" == "pci" && -n "${VM_PCIS}" ]]; then
                    echo "     - SPAN NIC PCI devices would be attached to ${SENSOR_VM}"
                    echo "     - PCI devices: ${VM_PCIS}"
                    echo "     - VM XML would be modified to include hostdev entries"
                else
                    echo "     - No PCI passthrough configured (SPAN_ATTACH_MODE=${SPAN_ATTACH_MODE:-<not set>})"
                fi
                echo
                echo "  2. CPU Affinity Configuration:"
                if [[ "${numa_nodes}" -gt 1 ]]; then
                    echo "     - CPU pinning would be applied to NUMA1 CPUs"
                    if [[ -n "${actual_cpuset}" ]]; then
                        echo "     - CPU set: ${actual_cpuset}"
                    fi
                    echo "     - Emulator pinning would be configured"
                fi
                echo
                echo "  3. VM Restart:"
                echo "     - ${SENSOR_VM} would be safely restarted to apply changes"
            else
                echo "✅ EXECUTION COMPLETED"
                echo
                echo "📊 CONFIGURATION STATUS:"
                local vm_state
                vm_state=$(virsh domstate ${SENSOR_VM} 2>/dev/null || echo "unknown")
                echo "  • VM status: ${vm_state}"
                echo
                echo "🔌 PCI PASSTHROUGH:"
                if [[ "${SPAN_ATTACH_MODE}" == "pci" && -n "${VM_PCIS}" ]]; then
                    echo "  • Applied PCI list: ${VM_PCIS}"
                    echo "  • PCI device connection count: ${hostdev_count}"
            if [[ "${hostdev_count}" -gt 0 ]]; then
                        echo "    ✅ Success: PCI Passthrough is working normally"
                    else
                        echo "    ❌ Failure: PCI device not connected"
                        echo "    💡 Please check STEP 01 configuration (SPAN NIC selection)"
                    fi
                else
                    echo "  • PCI passthrough: Not configured"
                    echo "    - SPAN_ATTACH_MODE: ${SPAN_ATTACH_MODE:-<not set>}"
                    echo "    - PCI devices: ${VM_PCIS:-<empty>}"
                fi
                echo
                echo "⚙️  CPU AFFINITY:"
                if [[ "${numa_nodes}" -gt 1 ]]; then
                    if [[ -n "${actual_cpuset}" ]]; then
                        echo "  • CPU set: ${actual_cpuset}"
                        echo "  • NUMA node: NUMA1"
                        echo "    ✅ CPU affinity configured successfully"
                    else
                        echo "  • ⚠️  CPU affinity not configured (NUMA1 CPU detection failed)"
                    fi
                fi
            fi
            echo
            echo "⚠️  IMPORTANT:"
            echo "  • PCI passthrough requires IOMMU to be enabled (configured in STEP 05)"
            echo "  • VM must be stopped before PCI passthrough configuration"
            echo "  • Verify PCI passthrough with: virsh dumpxml ${SENSOR_VM} | grep hostdev"
            echo "  • Verify CPU affinity with: virsh vcpupin ${SENSOR_VM}"
            echo
            echo "🛡️  SENSOR MANAGEMENT NIC GUARD:"
            echo "  • Status: ${sensor_guard_generation_status}"
            echo "  • Output: ${sensor_guard_path}"
            echo "  • Copy this single file to the Sensor VM and run it once as root"
            echo "  • This workaround is manually installed and is not part of STEP 12 success criteria"
        } > "${result_file}"

        # Store result file for combined display (don't show individually)
        sensor_result_files+=("${result_file}")

        log "[STEP 12] ----- Sensor VM processing completed: ${SENSOR_VM} -----"
    done

    ###########################################################################
    # Process AIO CPU and strict local memory policy (NUMA0).
    ###########################################################################
    log "[STEP 12] ===== Starting AIO NUMA0 CPU/memory affinity processing ====="
    local AIO_VM="aio"
    local actual_cpuset_aio=""
    local cpuset_for_aio=""
    if (( numa_nodes >= 2 )); then
        if ! virsh dominfo "${AIO_VM}" >/dev/null 2>&1; then
            log "[WARN] AIO VM not defined; NUMA0 binding cannot be applied."
        else
            cpuset_for_aio=$(numa_node_cpu_list 0) || {
                log "[ERROR] AIO: NUMA0 topology unavailable."
                return 1
            }
            if ! numa_apply_vm_policy "${AIO_VM}" 0; then
                log "[ERROR] AIO: NUMA0 CPU/memory policy failed."
                return 1
            fi
            actual_cpuset_aio="${cpuset_for_aio}"
            AIO_CPUSET="${cpuset_for_aio}"
            if type save_config >/dev/null 2>&1; then save_config; fi
            if ! restart_vm_safely "${AIO_VM}"; then
                log "[ERROR] AIO: failed to restart with NUMA0 binding."
                return 1
            fi
        fi
    fi
    log "[STEP 12] ----- AIO NUMA0 CPU/memory policy completed -----"

    #######################################################################
    # AIO data disk (LV) attach (vg_aio/lv_aio → vdb, --config)
    # This is done regardless of NUMA configuration
    #######################################################################
    local AIO_VM="aio"
    local DATA_LV="/dev/mapper/vg_aio-lv_aio"
    local data_disk_attached=0
    local data_disk_status=""
    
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
    
    # Helper function to check if vdb is correctly attached (backward compatible)
    check_vdb_attached() {
        local vm_name="$1"
        local expected_lv="$2"
        local current_source
        
        current_source=$(get_vdb_source "${vm_name}")
        
        if [[ -z "${current_source}" ]]; then
            return 1  # vdb not found
        fi
        
        # Normalize both paths for comparison
        local normalized_current normalized_expected
        normalized_current=$(normalize_device_path "${current_source}")
        normalized_expected=$(normalize_device_path "${expected_lv}")
        
        local current_clean expected_clean
        current_clean=$(echo "${normalized_current}" | tr -d '[:space:]' || echo "${normalized_current}")
        expected_clean=$(echo "${normalized_expected}" | tr -d '[:space:]' || echo "${normalized_expected}")
        
        if [[ "${normalized_current}" == "${normalized_expected}" ]] || \
           [[ "${current_source}" == "${expected_lv}" ]] || \
           [[ "${current_clean}" == "${expected_clean}" ]]; then
            return 0  # Correctly attached
        else
            return 1  # Different device attached
        fi
    }
    
    if [[ -e "${DATA_LV}" ]]; then
        if virsh dominfo "${AIO_VM}" >/dev/null 2>&1; then
            if [[ "${_DRY}" -eq 1 ]]; then
                log "[DRY-RUN] Check VM state and attach ${DATA_LV} as vdb to ${AIO_VM} (live+config or config-only)"
                data_disk_status="Would be attached"
                data_disk_attached=1
            else
                # Get VM state
                local vm_state
                vm_state=$(get_vm_state "${AIO_VM}")
                local aio_running=0
                if [[ "${vm_state}" == *"running"* ]]; then
                    aio_running=1
                fi
                
                log "[STEP 12] ${AIO_VM} state: ${vm_state}"
                
                # Check if vdb is already correctly attached (both config and live if running)
                local config_ok=0 live_ok=0
                if check_vdb_attached_config "${AIO_VM}" "${DATA_LV}"; then
                    config_ok=1
                fi
                
                if [[ ${aio_running} -eq 1 ]]; then
                    if check_vdb_attached_live "${AIO_VM}" "${DATA_LV}"; then
                        live_ok=1
                    fi
                else
                    # Shutoff state: live check not applicable
                    live_ok=1
                fi
                
                log "[STEP 12] Verification before attach: config_ok=${config_ok}, live_ok=$(fmt_live_ok ${aio_running} ${live_ok})"
                
                # Determine if attachment is needed
                local needs_attach=1
                if [[ ${aio_running} -eq 1 ]]; then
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
                    log "[STEP 12] ${AIO_VM} already has correct data disk(${DATA_LV}) as vdb → skipping"
                    data_disk_attached=1
                    data_disk_status="Already attached"
                else
                    # Check if vdb exists but with different device
                    local current_vdb_source
                    current_vdb_source=$(get_vdb_source "${AIO_VM}")
                    if [[ -n "${current_vdb_source}" ]]; then
                        log "[STEP 12] ${AIO_VM} has vdb but it's not ${DATA_LV} (current: ${current_vdb_source})"
                        log "[STEP 12] Will detach current vdb and attach ${DATA_LV} as vdb"
                        
                        # Detach existing vdb based on VM state
                        if [[ ${aio_running} -eq 1 ]]; then
                            log "[STEP 12] Detaching vdb (live+config) from ${AIO_VM}..."
                            virsh detach-disk "${AIO_VM}" vdb --live >/dev/null 2>&1 || true
                            virsh detach-disk "${AIO_VM}" vdb --config >/dev/null 2>&1 || true
                        else
                            log "[STEP 12] Detaching vdb (config-only) from ${AIO_VM}..."
                            virsh detach-disk "${AIO_VM}" vdb --config >/dev/null 2>&1 || true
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
                    
                    if [[ ${aio_running} -eq 1 ]]; then
                        attach_mode="live+config"
                        log "[STEP 12] Attaching ${DATA_LV} as vdb to ${AIO_VM} (attach mode: ${attach_mode})..."
                        
                        # Try --persistent first (if supported)
                        local attach_success=0
                        local config_attach_success=0
                        local attach_cmd=""
                        
                        # Build attach command based on device type
                        if [[ ${is_block_device} -eq 1 ]]; then
                            # Block device: use --subdriver raw (or omit subdriver, let libvirt auto-detect)
                            attach_cmd="virsh attach-disk \"${AIO_VM}\" \"${DATA_LV}\" vdb --persistent"
                        else
                            # File: use default (libvirt will detect format)
                            attach_cmd="virsh attach-disk \"${AIO_VM}\" \"${DATA_LV}\" vdb --persistent"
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
                                if virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --live >/dev/null 2>&1; then
                                    log "[STEP 12] Live attach succeeded"
                                    if virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                                        attach_success=1
                                        config_attach_success=1
                                        log "[STEP 12] Config attach succeeded"
                                    else
                                        log "[WARN] Live attach succeeded but config attach failed"
                                    fi
                                else
                                    log "[WARN] Live attach failed, trying config-only as fallback"
                                    if virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                                        attach_success=1
                                        config_attach_success=1
                                        log "[STEP 12] Config attach succeeded (live failed)"
                                    fi
                                fi
                            else
                                # File: default behavior
                                if virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --live >/dev/null 2>&1; then
                                    log "[STEP 12] Live attach succeeded"
                                    if virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                                        attach_success=1
                                        config_attach_success=1
                                        log "[STEP 12] Config attach succeeded"
                                    else
                                        log "[WARN] Live attach succeeded but config attach failed"
                                    fi
                                else
                                    log "[WARN] Live attach failed, trying config-only as fallback"
                                    if virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                                        attach_success=1
                                        config_attach_success=1
                                        log "[STEP 12] Config attach succeeded (live failed)"
                                    fi
                                fi
                            fi
                        fi
                        
                        if [[ ${attach_success} -eq 0 ]]; then
                            log "[WARN] ${AIO_VM} data disk attach command failed, will verify actual status"
                        fi
                    else
                        attach_mode="config-only"
                        log "[STEP 12] Attaching ${DATA_LV} as vdb to ${AIO_VM} (attach mode: ${attach_mode})..."
                        
                        # For block devices, libvirt will auto-detect raw, no need to specify
                        local config_attach_success=0
                        if virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1; then
                            config_attach_success=1
                        else
                            log "[WARN] ${AIO_VM} data disk attach command failed, will verify actual status"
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
                        if check_vdb_attached_config "${AIO_VM}" "${DATA_LV}"; then
                            final_config_ok=1
                        else
                            final_config_ok=0
                        fi
                        
                        # Check live (only if running)
                        if [[ ${aio_running} -eq 1 ]]; then
                            if check_vdb_attached_live "${AIO_VM}" "${DATA_LV}"; then
                                final_live_ok=1
                            else
                                final_live_ok=0
                            fi
                        else
                            final_live_ok=1  # Not applicable for shutoff
                        fi
                        
                        log "[STEP 12] Verification attempt ${verify_count}/${max_verify_attempts}: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${aio_running} ${final_live_ok})"
                        
                        # Determine success based on VM state
                        if [[ ${aio_running} -eq 1 ]]; then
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
                    if [[ ${aio_running} -eq 1 ]] && [[ ${final_live_ok} -eq 1 ]] && [[ ${final_config_ok} -eq 0 ]] && [[ ${verification_passed} -eq 0 ]]; then
                        local config_retry_count=0
                        local max_config_retries=5
                        while [[ ${config_retry_count} -lt ${max_config_retries} ]]; do
                            config_retry_count=$((config_retry_count + 1))
                            sleep 1
                            if check_vdb_attached_config "${AIO_VM}" "${DATA_LV}"; then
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
                        if [[ ${aio_running} -eq 1 ]]; then
                            virsh detach-disk "${AIO_VM}" vdb --live >/dev/null 2>&1 || true
                            virsh detach-disk "${AIO_VM}" vdb --config >/dev/null 2>&1 || true
                            sleep 1
                            # Block device: no subdriver specified (raw is default)
                            if virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --persistent >/dev/null 2>&1; then
                                log "[STEP 12] Final recovery: --persistent attach succeeded"
                            else
                                virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --live >/dev/null 2>&1 || true
                                virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1 || true
                            fi
                        else
                            virsh detach-disk "${AIO_VM}" vdb --config >/dev/null 2>&1 || true
                            sleep 1
                            virsh attach-disk "${AIO_VM}" "${DATA_LV}" vdb --config >/dev/null 2>&1 || true
                        fi
                        
                        sleep 2
                        
                        # Final verification after recovery
                        final_config_ok=0
                        final_live_ok=0
                        if check_vdb_attached_config "${AIO_VM}" "${DATA_LV}"; then
                            final_config_ok=1
                        fi
                        if [[ ${aio_running} -eq 1 ]]; then
                            if check_vdb_attached_live "${AIO_VM}" "${DATA_LV}"; then
                                final_live_ok=1
                            fi
                        else
                            final_live_ok=1
                        fi
                        
                        if [[ ${aio_running} -eq 1 ]]; then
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
                        if [[ ${aio_running} -eq 1 ]] && [[ ${final_live_ok} -eq 1 ]] && [[ ${final_config_ok} -eq 0 ]]; then
                            log "[STEP 12] ${AIO_VM} data disk(${DATA_LV}) attached as vdb (live) - persistence pending"
                            log "[STEP 12] Status: Attached (live), persistence pending"
                            log "[STEP 12] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${aio_running} ${final_live_ok})"
                            log "[WARN] Config verification failed but live attachment is working. Persistence may not be saved."
                            log "[WARN] Please manually verify with: virsh dumpxml ${AIO_VM} --inactive | grep vdb"
                            data_disk_attached=1
                            data_disk_status="Attached (live), persistence pending"
                        else
                            log "[STEP 12] ${AIO_VM} data disk(${DATA_LV}) attached as vdb (${attach_mode}) completed and verified"
                            log "[STEP 12] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${aio_running} ${final_live_ok})"
                            data_disk_attached=1
                            data_disk_status="Attached successfully"
                        fi
                    else
                        # Only report as failed if live is also not OK (for running VM)
                        if [[ ${aio_running} -eq 1 ]] && [[ ${final_live_ok} -eq 0 ]]; then
                            log "[ERROR] ${AIO_VM} data disk(${DATA_LV}) attach failed after all attempts"
                            log "[ERROR] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${aio_running} ${final_live_ok})"
                            log "[DEBUG] VM XML vdb section (config):"
                            get_vdb_disk_block "${AIO_VM}" 1 2>/dev/null | while read -r line; do
                                log "[DEBUG]   ${line}"
                            done
                            log "[DEBUG] Live block list:"
                            virsh domblklist "${AIO_VM}" --details 2>/dev/null | while read -r line; do
                                log "[DEBUG]   ${line}"
                            done
                            data_disk_status="Attach failed"
                        elif [[ ${aio_running} -eq 1 ]] && [[ ${final_live_ok} -eq 1 ]] && [[ ${final_config_ok} -eq 0 ]]; then
                            # This should not happen due to verification_passed logic, but handle it anyway
                            log "[STEP 12] ${AIO_VM} data disk(${DATA_LV}) attached as vdb (live) - persistence pending"
                            log "[STEP 12] Status: Attached (live), persistence pending"
                            log "[STEP 12] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${aio_running} ${final_live_ok})"
                            log "[WARN] Config verification failed but live attachment is working. Persistence may not be saved."
                            log "[WARN] Please manually verify with: virsh dumpxml ${AIO_VM} --inactive | grep vdb"
                            data_disk_attached=1
                            data_disk_status="Attached (live), persistence pending"
                        else
                            log "[ERROR] ${AIO_VM} data disk(${DATA_LV}) attach failed after all attempts"
                            log "[ERROR] Final verification: config_ok=${final_config_ok}, live_ok=$(fmt_live_ok ${aio_running} ${final_live_ok})"
                            log "[DEBUG] VM XML vdb section (config):"
                            get_vdb_disk_block "${AIO_VM}" 1 2>/dev/null | while read -r line; do
                                log "[DEBUG]   ${line}"
                            done
                            data_disk_status="Attach failed"
                        fi
                    fi
                fi
            fi
        else
            log "[STEP 12] ${AIO_VM} VM not found → skipping AIO data disk attach"
            data_disk_status="VM not found"
        fi
    else
        log "[STEP 12] ${DATA_LV} does not exist, skipping AIO data disk attach"
        data_disk_status="LV does not exist"
    fi
    
    # Create summary for AIO VM (after data disk attachment)
    # Get actual CPU affinity setting for display (similar to Sensor VM)
    local actual_cpuset_aio_display=""
    if [[ "${numa_nodes}" -gt 1 ]]; then
        # First try to use AIO_CPUSET if available
        actual_cpuset_aio_display="${AIO_CPUSET:-}"
        if [[ -z "${actual_cpuset_aio_display}" ]]; then
            # Try to get from NUMA node0 CPU list
            if command -v lscpu >/dev/null 2>&1; then
                local node0_cpus
                node0_cpus=$(lscpu | grep "NUMA node0 CPU(s):" | sed 's/NUMA node0 CPU(s)://' | tr -d '[:space:]')
                if [[ -n "${node0_cpus}" ]]; then
                    actual_cpuset_aio_display="${node0_cpus}"
                fi
            fi
        fi
        if [[ -z "${actual_cpuset_aio_display}" ]]; then
            # Last resort: try to get from virsh if VM exists
            if virsh dominfo "${AIO_VM}" >/dev/null 2>&1; then
                # Try multiple parsing methods for virsh emulatorpin output
                local emulatorpin_output
                emulatorpin_output=$(virsh emulatorpin "${AIO_VM}" --config 2>/dev/null || echo "")
                if [[ -n "${emulatorpin_output}" ]]; then
                    # Method 1: grep for "emulator: CPU Affinity" and extract after colon
                    actual_cpuset_aio_display=$(echo "${emulatorpin_output}" | grep -i "emulator.*CPU.*Affinity" | sed -E 's/.*[Cc][Pp][Uu].*[Aa]ffinity[^:]*:\s*//' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || echo "")
                    # Method 2: if still empty, try to extract from any line with numbers
                    if [[ -z "${actual_cpuset_aio_display}" ]]; then
                        actual_cpuset_aio_display=$(echo "${emulatorpin_output}" | grep -oE '[0-9]+([,-][0-9]+)*' | head -1 || echo "")
                    fi
                fi
            fi
        fi
    fi
    
    local aio_result_file="/tmp/step12_result_aio.txt"
    {
        echo "STEP 12 - CPU Affinity & Data Disk Verification (${AIO_VM})"
        echo "═══════════════════════════════════════════════════════════"
        if [[ "${_DRY}" -eq 1 ]]; then
            echo "🔍 DRY-RUN MODE: No actual changes were made"
            echo
            echo "📊 SIMULATED STATUS:"
            echo "  • VM status: Would be checked"
            echo "  • CPU affinity: Would be applied to NUMA0"
            echo "  • Data disk: Would be attached as vdb"
        else
            echo "✅ EXECUTION COMPLETED"
            echo
            echo "📊 CONFIGURATION STATUS:"
            local aio_state
            aio_state=$(virsh dominfo "${AIO_VM}" 2>/dev/null | grep "^State:" | awk '{print $2}' || echo "unknown")
            echo "  • VM status: ${aio_state}"
            echo
            echo "⚙️  CPU AFFINITY:"
            if [[ "${numa_nodes}" -gt 1 ]]; then
                if [[ -n "${actual_cpuset_aio_display}" ]]; then
                    echo "  • CPU set: ${actual_cpuset_aio_display}"
                    echo "  • NUMA node: NUMA0"
                    echo "    ✅ CPU affinity configured successfully"
                else
                    echo "  • ⚠️  CPU affinity not configured (NUMA0 CPU detection failed)"
                fi
            fi
            echo
            echo "💾 DATA DISK:"
            if [[ -e "${DATA_LV}" ]]; then
                echo "  • Data disk: ${DATA_LV}"
                echo "  • Attached as: vdb"
                if [[ "${data_disk_attached}" -eq 1 ]]; then
                    if [[ "${data_disk_status}" == "Already attached" ]]; then
                        echo "    ✅ Data disk already attached (skipped)"
                    elif [[ "${data_disk_status}" == "Attached successfully" ]]; then
                        echo "    ✅ Data disk attached successfully"
                    elif [[ "${data_disk_status}" == "Would be attached" ]]; then
                        echo "    ✅ Data disk would be attached (DRY-RUN)"
                    else
                        echo "    ⚠️  Status: ${data_disk_status}"
                    fi
                else
                    echo "  • Status: ${data_disk_status}"
                    if [[ "${data_disk_status}" == "Attach failed" ]]; then
                        echo "    ❌ Data disk attachment failed"
                    elif [[ "${data_disk_status}" == "Attach verification failed" ]]; then
                        echo "    ⚠️  Data disk attach command succeeded but verification failed"
                        echo "    💡 Please verify manually: virsh dumpxml ${AIO_VM} | grep -A 5 'target dev=\"vdb\"'"
                    elif [[ "${data_disk_status}" == "VM not found" ]]; then
                        echo "    ⚠️  Data disk attachment skipped (VM not found)"
                    elif [[ "${data_disk_status}" == "LV does not exist" ]]; then
                        echo "    ⚠️  Data disk LV does not exist"
                    else
                        echo "    ⚠️  Data disk attachment skipped"
                    fi
                fi
            else
                echo "  • Data disk: ${DATA_LV}"
                echo "  • Status: ${data_disk_status}"
                echo "    ⚠️  Data disk LV does not exist"
            fi
        fi
        echo
        echo "⚠️  IMPORTANT:"
        echo "  • CPU affinity requires multiple NUMA nodes"
        echo "  • VM must be stopped before CPU affinity configuration"
        echo "  • Verify CPU affinity with: virsh vcpupin ${AIO_VM}"
        echo "  • Verify data disk with: virsh dumpxml ${AIO_VM} | grep -A 5 'target dev=\"vdb\"'"
    } > "${aio_result_file}"
    
    ###########################################################################
    # Combine all results (Sensor VMs + AIO VM) into a single message box
    ###########################################################################
    local combined_result_file="/tmp/step12_combined_result.txt"
    {
        echo "STEP 12 - PCI Passthrough / CPU Affinity Configuration Result"
        echo "════════════════════════════════════════════════════════════════════════"
        echo
        echo "This step automatically configured PCI passthrough and CPU affinity for"
        echo "all VMs (Sensor and AIO)."
        echo
        echo "════════════════════════════════════════════════════════════════════════"
        echo
        
        # Display Sensor VM results
        if [[ ${#sensor_result_files[@]} -gt 0 ]]; then
            echo "📡 SENSOR VM RESULTS:"
            echo "────────────────────────────────────────────────────────────────────"
            for result_file in "${sensor_result_files[@]}"; do
                if [[ -f "${result_file}" ]]; then
                    # Skip the header line (title) and separator line, show content from line 3
                    tail -n +3 "${result_file}"
                    echo
                fi
            done
        else
            echo "📡 SENSOR VM RESULTS:"
            echo "────────────────────────────────────────────────────────────────────"
            echo "  • No Sensor VMs processed"
            echo
        fi
        
        echo "════════════════════════════════════════════════════════════════════════"
        echo
        
        # Display AIO VM results
        echo "🖥️  AIO VM RESULTS:"
        echo "────────────────────────────────────────────────────────────────────"
        if [[ -f "${aio_result_file}" ]]; then
            # Skip the header line (title) and separator line, show content from line 3
            tail -n +3 "${aio_result_file}"
        else
            echo "  • AIO VM results not available"
        fi
        echo
        echo "════════════════════════════════════════════════════════════════════════"
        echo
        echo "✅ STEP 12 completed automatically for all VMs"
        echo
        echo "⚠️  IMPORTANT NOTES:"
        echo "  • PCI passthrough requires IOMMU to be enabled (configured in STEP 05)"
        echo "  • VM must be stopped before PCI passthrough configuration"
        echo "  • CPU affinity requires multiple NUMA nodes"
        echo "  • Verify PCI passthrough: virsh dumpxml <vm_name> | grep hostdev"
        echo "  • Verify CPU affinity: virsh vcpupin <vm_name>"
    } > "${combined_result_file}"
    
    # Display combined result in a single message box
    show_textbox "STEP 12 - PCI Passthrough / CPU Affinity Result (All VMs)" "${combined_result_file}"

    if type mark_step_done >/dev/null 2>&1; then
        mark_step_done "${STEP_ID}"
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END: ${STEP_ID} - 12. PCI Passthrough / CPU Affinity (Sensor + AIO) configuration and verify ====="
    log "[STEP 12] Sensor PCI passthrough and CPU affinity configuration completed successfully."
    log "[STEP 12] AIO VM CPU affinity configuration completed successfully."
}

###############################################################################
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

    if ! whiptail_yesno "STEP 13 Execution Confirmation" "Install DP Appliance CLI (dp_cli) on the host and apply to the stellar user.\n\n📦 Source: https://github.com/xdr-labs/Stellar-appliance-cli\n\nProceed with installation?" 15 85
    then
        log "User canceled STEP 13 execution."
        return 2
    fi

    # 0) Prepare error log file
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Prepare error log file: ${ERRLOG}"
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

    # 1) Download dp_cli from GitHub
    local GITHUB_REPO="https://github.com/xdr-labs/Stellar-appliance-cli"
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
        log "[DRY-RUN] Create/overwrite /usr/local/bin/aella_cli as venv wrapper"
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
        log "[DRY-RUN] Create /usr/bin/aella_cli wrapper script."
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
        log "[DRY-RUN] Adding /usr/bin/aella_cli to /etc/shells (if not exists)"
    else
        if ! grep -qx "/usr/bin/aella_cli" /etc/shells 2>/dev/null; then
            echo "/usr/bin/aella_cli" >> /etc/shells
        fi
    fi

    # 7) stellar sudo NOPASSWD
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] /etc/sudoers.d/stellar create: 'stellar ALL=(ALL) NOPASSWD: ALL'"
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
        run_cmd "usermod -a -G syslog stellar" || return $?
    else
        log "[WARN] User 'stellar' not found, skip adding to syslog group."
    fi

    # 9) Change login shell
    if id stellar >/dev/null 2>&1; then
        if [[ "${_DRY}" -eq 1 ]]; then
            log "[DRY-RUN] Change stellar login shell to /usr/bin/aella_cli."
        else
            chsh -s /usr/bin/aella_cli stellar || true
        fi
    fi

    # 10) Change /var/log/aella owner
    if [[ "${_DRY}" -eq 1 ]]; then
        log "[DRY-RUN] Create /var/log/aella directory / change owner (stellar)"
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
    completion_msg="═══════════════════════════════════════════════════════════
  STEP 13: DP Appliance CLI Installation - Complete
═══════════════════════════════════════════════════════════

✅ INSTALLATION SUMMARY:
  • DP Appliance CLI package installed successfully
  • Virtual environment created: /opt/dp_cli_venv
  • CLI binary available: /usr/local/bin/aella_cli
  • Login shell configured for the 'stellar' user

🧭 HOW TO USE:
  1. Run CLI (manual):
     aella_cli

  2. Automatic on login:
     Logging in as 'stellar' launches the CLI automatically

  3. Run from another user:
     /usr/local/bin/aella_cli

💡 NOTES:
  • The appliance CLI is ready for DP (Data Processor) operations
  • If login shell was changed, reconnect to apply"

    # Calculate dialog size dynamically
    local dialog_dims
    dialog_dims=$(calc_dialog_size 20 90)
    local dialog_height dialog_width
    read -r dialog_height dialog_width <<< "${dialog_dims}"

    whiptail_msgbox "STEP 13 - Installation Complete" "${completion_msg}" "${dialog_height}" "${dialog_width}"

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ===== STEP END:   ${STEP_ID} - 13. Install DP Appliance CLI package ====="
    echo
}


#######################################
# Configuration menu
#######################################

menu_config() {
  while true; do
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
    msg+="DRY_RUN        : ${DRY_RUN}\n"
    msg+="AIO_VERSION    : ${AIO_VERSION:-<Not Set>}\n"
    msg+="SENSOR_VERSION : ${SENSOR_VERSION:-<Not Set>}\n"
    msg+="ACPS_USER      : ${ACPS_USERNAME:-<Not Set>}\n"
    msg+="ACPS_PASSWORD  : ${acps_password_display}\n"
    msg+="ACPS_URL       : ${ACPS_BASE_URL:-<Not Set>}\n"
    msg+="AUTO_REBOOT    : ${ENABLE_AUTO_REBOOT}\n"
    msg+="SPAN_MODE      : ${SPAN_ATTACH_MODE}\n"

    # Calculate menu size dynamically (8 menu items)
    local menu_dims
    menu_dims=$(calc_menu_size 8 80 8)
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
                      "2" "Set AIO Version" \
                      "3" "Set Sensor Version" \
                      "4" "Set ACPS Account/Password" \
                      "5" "Set ACPS URL" \
                      "6" "Set Auto Reboot (${ENABLE_AUTO_REBOOT})" \
                      "7" "Set SPAN Attachment Mode (${SPAN_ATTACH_MODE})" \
                      "8" "Go Back" \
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
          local dialog_dims
          dialog_dims=$(calc_dialog_size 12 70)
          local dialog_height dialog_width
          read -r dialog_height dialog_width <<< "${dialog_dims}"
          local centered_msg
          centered_msg=$(center_message "Current DRY_RUN=1 (simulation mode).\n\nChange to DRY_RUN=0 to execute actual commands?")

          set +e
          whiptail --title "DRY_RUN Configuration" \
                   --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
          local dry_toggle_rc=$?
          set -e

          if [[ ${dry_toggle_rc} -eq 0 ]]; then
            DRY_RUN=0
          fi
        else
          local dialog_dims
          dialog_dims=$(calc_dialog_size 12 70)
          local dialog_height dialog_width
          read -r dialog_height dialog_width <<< "${dialog_dims}"
          local centered_msg
          centered_msg=$(center_message "Current DRY_RUN=0 (actual execution mode).\n\nSafely change to DRY_RUN=1 (simulation mode)?")

          set +e
          whiptail --title "DRY_RUN Configuration" \
                   --yesno "${centered_msg}" "${dialog_height}" "${dialog_width}"
          local dry_toggle_rc=$?
          set -e

          if [[ ${dry_toggle_rc} -eq 0 ]]; then
            DRY_RUN=1
          fi
        fi
        save_config_var "DRY_RUN" "${DRY_RUN}"
        ;;
      "2")
        local new_aio_version
        # Temporarily disable set -e to handle cancel gracefully
        set +e
        new_aio_version=$(whiptail_inputbox "AIO Version Configuration" "Enter AIO version (e.g., 6.5.0):" "${AIO_VERSION:-}")
        local ver_rc=$?
        set -e
        if [[ ${ver_rc} -ne 0 ]] || [[ -z "${new_aio_version}" ]]; then
          continue
        fi
        if [[ -n "${new_aio_version}" ]]; then
          save_config_var "AIO_VERSION" "${new_aio_version}"
          whiptail_msgbox "AIO Version Configuration" "AIO_VERSION has been set to ${new_aio_version}." 8 60
        fi
        ;;
      "3")
        local new_version
        # Temporarily disable set -e to handle cancel gracefully
        set +e
        new_version=$(whiptail_inputbox "Sensor Version Configuration" "Enter sensor version." "${SENSOR_VERSION}" 10 60)
        local ver_rc=$?
        set -e
        if [[ ${ver_rc} -ne 0 ]] || [[ -z "${new_version}" ]]; then
          continue
        fi
        if [[ -n "${new_version}" ]]; then
          save_config_var "SENSOR_VERSION" "${new_version}"
          whiptail_msgbox "Sensor Version Configuration" "Sensor version has been set to ${new_version}." 8 60
        fi
        ;;
      "4")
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

        local dialog_dims
        dialog_dims=$(calc_dialog_size 10 60)
        local dialog_height dialog_width
        read -r dialog_height dialog_width <<< "${dialog_dims}"
        local centered_pass_msg
        centered_pass_msg=$(center_message "Enter ACPS password.\n(This value will be saved to the config file and automatically used in STEP 09)")

        set +e
        pass=$(whiptail --title "ACPS Password Configuration" \
                        --passwordbox "${centered_pass_msg}" "${dialog_height}" "${dialog_width}" "${ACPS_PASSWORD}" \
                        3>&1 1>&2 2>&3)
        local pass_rc=$?
        set -e
        if [[ ${pass_rc} -ne 0 ]] || [[ -z "${pass}" ]]; then
          continue
        fi

        save_config_var "ACPS_USERNAME" "${user}"
        save_config_var "ACPS_PASSWORD" "${pass}"
        whiptail_msgbox "ACPS Account Configuration" "ACPS_USERNAME has been set to '${user}'." 8 70
        ;;
      "5")
        local new_url
        # Temporarily disable set -e to handle cancel gracefully
        set +e
        new_url=$(whiptail_inputbox "ACPS URL Configuration" "Enter ACPS BASE URL." "${ACPS_BASE_URL}" 10 70)
        local input_rc=$?
        set -e
        if [[ ${input_rc} -ne 0 ]] || [[ -z "${new_url}" ]]; then
          continue
        fi
        if [[ -n "${new_url}" ]]; then
          save_config_var "ACPS_BASE_URL" "${new_url}"
          whiptail_msgbox "ACPS URL Configuration" "ACPS_BASE_URL has been set to '${new_url}'." 8 70
        fi
        ;;
      "6")
        local new_auto_reboot
        if [[ "${ENABLE_AUTO_REBOOT}" -eq 1 ]]; then
          new_auto_reboot=0
        else
          new_auto_reboot=1
        fi
        save_config_var "ENABLE_AUTO_REBOOT" "${new_auto_reboot}"
        whiptail_msgbox "Auto Reboot Configuration" "Auto Reboot has been set to ${new_auto_reboot}."
        ;;
      "7")
        whiptail_msgbox "SPAN Attachment Mode Configuration" "SPAN attachment mode is fixed to 'pci' (PCI passthrough only).\nBridge mode is not supported in this installer." 10 70
        ;;
      "8")
        break
        ;;
    esac
  done
}


#######################################
# Step-by-step execution menu
#######################################

menu_select_step_and_run() {
  while true; do
    load_state

    local menu_items=()
    for ((i=0; i<NUM_STEPS; i++)); do
      local step_id="${STEP_IDS[$i]}"
      local step_name="${STEP_NAMES[$i]}"
      local status="[wait]"
      local step_num=$(printf "%02d" $((i+1)))

      if [[ "${LAST_COMPLETED_STEP}" == "${step_id}" ]]; then
        status="[✓]"
      elif [[ -n "${LAST_COMPLETED_STEP}" ]]; then
        local last_idx
        last_idx=$(get_step_index_by_id "${LAST_COMPLETED_STEP}")
        if [[ ${last_idx} -ge 0 && ${i} -le ${last_idx} ]]; then
          status="[✓]"
        fi
      fi

      # Extract step name without number prefix for cleaner display
      local display_name="${step_name#*. }"
      
      # Use step number as tag (instead of step_id) for cleaner display
      # Display without step number prefix
      menu_items+=("${step_num}" "${display_name} ${status}")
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
    choice=$(whiptail --title "XDR AIO & Sensor Installer - Step Selection" \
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


#######################################
# Automatic continue execution menu
#######################################

menu_auto_continue_from_state() {
  load_state

  local next_idx
  next_idx=$(get_next_step_index)

  if [[ ${next_idx} -ge ${NUM_STEPS} ]]; then
    whiptail_msgbox "XDR AIO & Sensor Installer - Automatic Execution" "All steps have been completed!" 8 60
    return
  fi

  local next_step_name="${STEP_NAMES[$next_idx]}"
  local auto_exec_msg="Do you want to automatically execute from next step?\n\nStart step: ${next_step_name}\n\nIf it fails in the middle, it will stop at that step."
  if ! whiptail_yesno "XDR AIO & Sensor Installer - Automatic Execution" "${auto_exec_msg}" 12 80
  then
    return
  fi

  for ((i=next_idx; i<NUM_STEPS; i++)); do
    run_step "${i}"
    if [[ "${RUN_STEP_STATUS}" == "CANCELED" ]]; then
      return
    elif [[ "${RUN_STEP_STATUS}" == "FAILED" ]]; then
      whiptail_msgbox "Automatic execution stopped" "An error occurred during STEP ${STEP_IDS[$i]} execution.\n\nAutomatic execution stopped." 10 70
      return
    fi
  done
}


#######################################
# Main menu
#######################################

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
    local msg_content="${status_msg}\n\nDRY_RUN=${DRY_RUN}, STATE_FILE=${STATE_FILE}\n"
    
    # Center-align the menu message based on terminal height
    local centered_msg
    centered_msg=$(center_menu_message "${msg_content}" "${menu_height}")

    # Run whiptail and capture both output and exit code
    choice=$(whiptail --title "XDR AIO & Sensor Installer Main Menu" \
                      --menu "${centered_msg}" \
                      "${menu_height}" "${menu_width}" "${menu_list_height}" \
                      "1" "Continue installation" \
                      "2" "Run a selected step" \
                      "3" "Configure installer settings" \
                      "4" "Full configuration validation (read-only)" \
                      "5" "View the installation guide" \
                      "6" "View the installation log" \
                      "7" "Exit the installer" \
                      3>&1 1>&2 2>&3) || {
      # ESC or Cancel pressed - exit code is non-zero
      # Continue loop instead of exiting
      continue
    }
    
    # Additional check: if choice is empty, also continue
    if [[ -z "${choice}" ]]; then
      continue
    fi

    case "${choice}" in
      1)
        menu_auto_continue_from_state
        ;;
      2)
        menu_select_step_and_run
        ;;
      3)
        menu_config
        ;;
      4)
        menu_full_validation
        ;;
      5)
        show_usage_help
        ;;
      6)
        if [[ -f "${LOG_FILE}" ]]; then
          show_textbox "XDR AIO & Sensor Installer Log" "${LOG_FILE}"
        else
          whiptail_msgbox "Installation log" "No installation log is available yet." 8 60
        fi
        ;;
      7)
        if whiptail_yesno "Exit installer" "Do you want to exit XDR AIO & Sensor Installer?" 8 60; then
          log "XDR AIO & Sensor Installer exit"
          exit 0
        fi
        ;;
    esac
  done
}

#######################################
# Full Configuration Verification
#######################################

# Build validation summary and return as English message



#######################################
# Script usage guide
#######################################

show_usage_help() {
  local msg
  msg=$'═══════════════════════════════════════════════════════════════
        ⭐ Stellar Cyber XDR AIO & Sensor – KVM Installer Usage Guide ⭐
═══════════════════════════════════════════════════════════════


📌 **Prerequisites and Getting Started**
────────────────────────────────────────────────────────────
  • This installer requires *root privileges*.
  Setup steps:
    1) Switch to root: sudo -i
    2) Create directory: mkdir -p /root/xdr-installer
    3) Save this script as xdr-installer.sh in that directory
    4) Make executable: chmod +x xdr-installer.sh
    5) Execute: ./xdr-installer.sh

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
│    → Resumes from last completed step after reboot            │
│    → Best for: Initial installation or continuing after      │
│      reboot                                                  │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 2. Select and Run Specific Step Only                         │
│    → Run individual steps independently                      │
│    → Best for: Sensor VM redeployment, network changes,     │
│      or image updates                                        │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 3. Configuration                                             │
│    → Configure installation parameters:                      │
│      • DRY_RUN: Simulation mode (default: 1)                 │
│      • AIO_VERSION: AIO version to install                   │
│      • SENSOR_VERSION: Sensor version to install             │
│      • ACPS credentials (username, password, URL)            │
│      • AUTO_REBOOT: Auto reboot after STEP 03/05 (default: 1) │
│      • SPAN_ATTACH_MODE: pci only (bridge mode not supported) │
│      • Network mode: fixed NAT only (not configurable)        │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 4. Full Configuration Validation                            │
│    → Comprehensive system validation                         │
│    → Checks: KVM, Sensor VM, network, SPAN, storage          │
│    → Displays errors and warnings with detailed logs         │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 5. Script Usage Guide                                        │
│    → Displays this help guide                                │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 6. View Log                                                   │
│    → View installation log file                              │
└─────────────────────────────────────────────────────────────┘

┌─────────────────────────────────────────────────────────────┐
│ 7. Exit                                                       │
│    → Exit the installer                                      │
└─────────────────────────────────────────────────────────────┘


═══════════════════════════════════════════════════════════════
🔰 **Scenario 1: Fresh Installation (Ubuntu 20.04/22.04/24.04)**
═══════════════════════════════════════════════════════════════

Step-by-Step Process:
────────────────────────────────────────────────────────────
1. Initial Setup:
  • Configure menu 3: Set DRY_RUN=0, AIO_VERSION, SENSOR_VERSION, ACPS credentials
     (AUTO_REBOOT optional; SPAN mode is fixed to pci)
   • Select menu 1 to start automatic installation

2. Installation Flow:
   STEP 01 → Hardware/NIC/CPU/Memory/SPAN NIC selection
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
   STEP 06 → Libvirt hooks installation
   STEP 07 → LVM Storage Configuration (AIO)
   STEP 08 → AIO Download
   STEP 09 → AIO VM Deployment
   STEP 10 → Sensor LV Creation + Image/Script Download
   STEP 11 → Sensor VM (mds) Deployment
   STEP 12 → PCI Passthrough + CPU Affinity (Sensor, SPAN NIC)
   STEP 13 → DP Appliance CLI Installation

7. Verification:
   • Select menu 4 to validate complete installation


═══════════════════════════════════════════════════════════════
🔧 **Scenario 2: Partial Installation or Reconfiguration**
═══════════════════════════════════════════════════════════════

When to Use:
────────────────────────────────────────────────────────────
• Some steps already completed
• Need to update specific components
• Changing configuration (NIC, SPAN NIC selection, storage)

Process:
────────────────────────────────────────────────────────────
1. Review current state:
   • Main menu shows last completed step
   • Check menu 4 (validation) for current status

2. Configure if needed:
   • Menu 3: Update DRY_RUN, AIO_VERSION, SENSOR_VERSION, ACPS credentials,
     AUTO_REBOOT (SPAN mode is fixed to pci)

3. Continue or re-run:
   • Menu 1: Auto-continue from next incomplete step
   • Menu 2: Run specific steps that need updating


═══════════════════════════════════════════════════════════════
🧩 **Scenario 3: Specific Operations**
═══════════════════════════════════════════════════════════════

Common Use Cases:
────────────────────────────────────────────────────────────
• AIO VM Redeployment:
  → Menu 2 → STEP 09 (AIO VM deployment)
  → VM resources (vCPU, memory) are automatically calculated

• Sensor VM Redeployment:
  → Menu 2 → STEP 11 (Sensor VM deployment)
  → VM resources (vCPU, memory) are automatically calculated

• Update AIO Image:
  → Menu 2 → STEP 08 (AIO Download)
  → New image will be downloaded and deployed

• Update Sensor Image:
  → Menu 2 → STEP 10 (Sensor LV + image download)
  → New image will be downloaded and deployed

• Network Configuration Change:
  → Menu 2 → STEP 01 (Hardware selection) → STEP 03 (Network)
  → Network mode changes require re-running from STEP 01

• SPAN NIC Reconfiguration:
  → Menu 2 → STEP 01 (SPAN NIC selection) → STEP 12 (PCI passthrough)
  → SPAN attachment mode is fixed to pci (bridge not supported)


═══════════════════════════════════════════════════════════════
🔍 **Scenario 4: Validation and Troubleshooting**
═══════════════════════════════════════════════════════════════

Full System Validation:
────────────────────────────────────────────────────────────
• Select menu 4 (Full Configuration Validation)

Validation Checks:
────────────────────────────────────────────────────────────
✓ KVM/Libvirt installation and service status
✓ AIO VM (aio) deployment and running status
✓ Sensor VM (mds) deployment and running status
✓ Network configuration (ifupdown conversion, NIC naming, NAT mode)
✓ SPAN PCI Passthrough connection status (mds only)
✓ LVM storage configuration (AIO: vg_aio, Sensor: ubuntu-vg)
✓ Service status (libvirtd)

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
• Ubuntu Server 20.04 / 22.04 / 24.04 LTS
• Installation: Keep default options (add SSH only)
• Network: Netplan will be disabled and switched to ifupdown
           during installation (STEP 03)

Server Specifications (Physical Server Recommended):
────────────────────────────────────────────────────────────
• CPU:
  - 12 vCPU or more
  - Automatically calculated based on total system cores

• Memory:
  - 16GB or more
  - Automatically calculated based on total system memory
  - Sensor VM resources are auto-calculated from available resources

• Disk:
  - Use ubuntu-vg volume group for OS and Sensor
  - Minimum free space: 100GB recommended (80GB minimum)
  - Sensor LV is created automatically in STEP 10

• Network Interfaces:
  - Management (Host/MGT): 1GbE or more (for SSH access)
  - SPAN (Data): For receiving mirroring traffic
    • PCI Passthrough mode recommended for best performance

BIOS Settings (Required):
────────────────────────────────────────────────────────────
• Intel VT-d / AMD-Vi (IOMMU) → Enabled (required for PCI passthrough)
• Virtualization Technology (VMX/SVM) → Enabled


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

Network Mode Selection:
────────────────────────────────────────────────────────────
• Network mode: NAT only (bridge mode not supported)
  - NAT: virbr0 NAT network based
• Changes require re-running STEP 01 and STEP 03

SPAN Attachment Mode:
────────────────────────────────────────────────────────────
• SPAN_ATTACH_MODE: pci only (bridge mode not supported)
  - PCI: Direct PCI passthrough (best performance)
• PCI mode requires IOMMU enabled in BIOS
• Changes require re-running STEP 01 and STEP 12

Disk Space Management:
────────────────────────────────────────────────────────────
• Monitor disk space: df -h, vgs, lvs
• Sensor LV is created in ubuntu-vg volume group
• Ensure sufficient space in ubuntu-vg before STEP 07

Network Configuration:
────────────────────────────────────────────────────────────
• Netplan is disabled and replaced with ifupdown in STEP 03
• Network changes take effect after STEP 03 reboot
• Verify with: ip addr show, virsh net-list

Log Files:
────────────────────────────────────────────────────────────
• Main log: /root/xdr-installer/state/xdr_install.log
• View logs: Menu 6 (View Log)
• Step logs: Displayed during each step execution
• Validation logs: Available in menu 4 detailed view


═══════════════════════════════════════════════════════════════
💡 **Tips for Success**
═══════════════════════════════════════════════════════════════

• Always start with DRY_RUN=1 to preview changes
• Review validation results (menu 4) before final deployment
• Network mode: NAT only (bridge mode not supported in this installer)
• PCI passthrough for SPAN provides best performance
• Ensure IOMMU is enabled in BIOS for PCI passthrough
• Monitor disk space in ubuntu-vg throughout installation
• Save configuration after menu 3 changes
• VM resources are auto-calculated - no manual configuration needed

═══════════════════════════════════════════════════════════════'

  # Store temporary file content and display with show_textbox
  local tmp_help_file="/tmp/xdr_sensor_usage_help_$(date '+%Y%m%d-%H%M%S').txt"
  echo "${msg}" > "${tmp_help_file}"
  show_textbox "XDR AIO & Sensor Installer Usage Guide" "${tmp_help_file}"
  rm -f "${tmp_help_file}"
}

# Main execution
# Silently refresh the helper artifact when an existing Sensor VM is detected.
# STEP 11 and STEP 12 also regenerate it, so a redeployment or a changed
# management MAC always replaces the previous file atomically.
load_config
if [[ "${DRY_RUN:-1}" -eq 0 ]] && command -v virsh >/dev/null 2>&1 \
   && virsh dominfo mds >/dev/null 2>&1; then
  schedule_sensor_mgmt_nic_guard_generation "mds" "virbr0" "installer startup refresh" >/dev/null 2>&1 || true
fi

main_menu
