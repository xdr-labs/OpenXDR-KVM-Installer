#!/bin/bash
set -euo pipefail
s="$(cd "$(dirname "$0")/.." && pwd)/DP-Installer.sh"
source <(sed -n '/^dp_da_minimum_gib()/,/^# Re-read the opposite role/p' "$s" | sed '$d')
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
log(){ printf '%s\n' "$*" >&2; }
dp_memory_total_gib(){ echo "$TOTAL"; }
dp_installed_memory_gib(){ echo "$INSTALLED"; }
dp_resource_recommendations(){ dp_memory_plan "$TOTAL" "" "" "$INSTALLED"; }
dp_peer_resources(){ printf '%s\n' "$PEER"; }
whiptail_inputbox(){ printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$t/prompts"; local a; a=$(head -1 "$t/answers"); sed -i '1d' "$t/answers"; [[ "$a" != CANCEL ]] || return 1; printf '%s\n' "$a"; }
whiptail_msgbox(){ printf '%s\n' "$1" >> "$t/errors"; }
prepare(){ TOTAL=$1; INSTALLED=$2; DL_MEMORY_GB=$3; DA_MEMORY_GB=$4; DRY_RUN=0; DP_RAM_POLICY_REV=2; DL_VCPUS=42; DA_VCPUS=46; PEER=PEER_NAME=; : > "$t/prompts"; : > "$t/errors"; shift 4; printf '%s\n' "$@" > "$t/answers"; }
check(){ [[ "$DL_MEMORY_GB/$DA_MEMORY_GB" == "$1" ]]; [[ $(wc -l < "$t/prompts") == "$2" ]]; [[ $(wc -l < "$t/errors") == "$3" ]]; ! grep -q 'Reserve DA memory' "$t/prompts"; }
prepare 251 256 147 84 148 147; dp_prompt_deploy_memory DL; check 147/84 2 1; grep -q '1-147 GiB' "$t/prompts"; echo PASS_256_DL_CAP
prepare 376 384 178 178 273 272; dp_prompt_deploy_memory DL; check 272/178 2 1; echo PASS_384_DL_CAP
prepare 503 512 220 220 220; dp_prompt_deploy_memory DL; check 220/220 1 0; grep -q 'Recommended: 220 GiB' "$t/prompts"; echo PASS_512_DEFAULT
prepare 503 512 220 220 400 399; dp_prompt_deploy_memory DL; check 399/220 2 1; echo PASS_512_DL_CAP
prepare 503 512 220 220 264 263; PEER=$'PEER_NAME=da-master\nPEER_CPU=46\nPEER_RAM_GIB=220'; dp_prompt_deploy_memory DL; check 263/220 2 1; echo PASS_EXISTING_DA_PROTECTED
prepare 503 512 220 220 83 264 220; PEER=$'PEER_NAME=dl-master\nPEER_CPU=42\nPEER_RAM_GIB=220'; dp_prompt_deploy_memory DA; check 220/220 3 2; grep -q '84-263 GiB' "$t/prompts"; echo PASS_STEP11_ACTUAL_DL
prepare 251 256 147 84 0 abc 999999999 CANCEL; rc=0; dp_prompt_deploy_memory DL || rc=$?; [[ "$rc" == 2 ]]; check 147/84 4 3; echo PASS_INVALID_CANCEL
prepare 251 256 147 84 84; PEER=$'PEER_NAME=dl-master\nPEER_CPU=42\nPEER_RAM_GIB=148'; if dp_prompt_deploy_memory DA; then exit 1; fi; [[ ! -s "$t/prompts" ]]; echo PASS_INSUFFICIENT_DA_BUDGET
if dp_memory_plan 503 83 220 512 >/dev/null; then exit 1; fi
if dp_memory_plan 503 84 400 512 >/dev/null; then exit 1; fi
echo PASS_SHARED_PREFLIGHT
prepare 503 512 220 200 263; PEER=$'PEER_NAME=da-master\nPEER_CPU=44\nPEER_RAM_GIB=220'
dp_prompt_deploy_memory DL
check 263/200 1 0
[[ "$DA_VCPUS" == 46 ]]
prepare 503 512 230 200 263; PEER=$'PEER_NAME=dl-master\nPEER_CPU=40\nPEER_RAM_GIB=220'
dp_prompt_deploy_memory DA
check 230/263 1 0
[[ "$DL_VCPUS" == 42 ]]
echo PASS_PEER_CONFIG_UNCHANGED
echo ALL_MEMORY_TEST_GROUPS_PASS
