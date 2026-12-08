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
