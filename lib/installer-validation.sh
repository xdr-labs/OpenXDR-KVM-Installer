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
