import pathlib,subprocess,tempfile,hashlib,re
root=pathlib.Path(__file__).resolve().parents[1]
p=root/"DP-Installer.sh"
s=p.read_text()
assert not any(re.search(r"\bcurl\b.*\s(?:-k|--insecure)\b",l) for l in s.splitlines())
def extract(name,src=s):
 start=src.index("\n"+name+"() ")+1
 end=src.index("\n}\n",start)+3
 return src[start:end]
# The downloader is a subshell function, with a ')' terminator.
start=s.index("\ndp_download_atomic() (")+1
end=s.index("\n)\n",start)+3
helper=s[start:end]
with tempfile.TemporaryDirectory(prefix="xdr-r75-download-") as tmp:
 t=pathlib.Path(tmp)
 f=t/"test.sh"
 f.write_text(helper+r'''
set -euo pipefail
curl(){
  local out="" proto="" url="" fail=0
  while (($#)); do
    case "$1" in
      --fail) shift ;;
      --proto) proto="$2"; shift 2 ;;
      -u) [[ "$2" == "fixture:placeholder" ]] || return 9; shift 2 ;;
      --output) out="$2"; shift 2 ;;
      -k|--insecure) return 9 ;;
      https://*|http://*) url="$1"; shift ;;
      *) return 9 ;;
    esac
  done
  [[ "$proto" == "=https" && "$url" == https://* && -n "$out" ]] || return 1
  printf 'fixture bytes' > "$out"
  [[ "$url" != */failure.qcow2 ]]
}
dp_download_atomic https://example.invalid/good.qcow2 fixture:placeholder
[[ "$(cat good.qcow2)" == "fixture bytes" ]]
printf original > failure.qcow2
if dp_download_atomic https://example.invalid/failure.qcow2 fixture:placeholder; then exit 1; fi
[[ "$(cat failure.qcow2)" == original ]]
if dp_download_atomic http://example.invalid/plain.qcow2 fixture:placeholder; then exit 1; fi
[[ ! -e plain.qcow2 ]]
ln -s good.qcow2 link.qcow2
if dp_download_atomic https://example.invalid/link.qcow2 fixture:placeholder; then exit 1; fi
[[ -L link.qcow2 ]]
[[ -z "$(find . -maxdepth 1 -name '.*.partial.*' -print)" ]]
echo 'PASS TLS-only downloader invocation, atomic failure preservation, symlink rejection'
''')
 subprocess.run(["bash",str(f)],cwd=t,check=True)
# Actual curl rejects HTTP protocol before download; no remote access attempted.
 r=subprocess.run(["bash","-c",helper+"\ndp_download_atomic http://127.0.0.1:1/plain.qcow2 fixture:placeholder"],cwd=t,text=True,capture_output=True,timeout=10)
 assert r.returncode!=0 and "Protocol" in r.stderr and "disabled" in r.stderr
 assert not (t/"plain.qcow2").exists()
 print("PASS actual curl rejects cleartext protocol")
for message, code in [('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 10] DP_VERSION not set. Skipping DL-master deploy."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 10] HOST_MGT_IP not available. Skipping."', 'return 2'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 10] ${DP_DEPLOY_SCRIPT} not found. Skipping."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 10] ${DL_INSTALL_DIR} not mounted. Skipping."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 11] DP_VERSION not set. Skipping DA-master deploy."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 11] HOST_MGT_IP not available. Skipping."', 'return 2'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 11] ${DP_DEPLOY_SCRIPT} not found. Skipping."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 11] ${DA_INSTALL_DIR} not mounted. Skipping."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 10] DP_VERSION not set. Skipping DL-master deploy."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 10] virt_deploy_uvp_centos.sh not found. Skipping."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 10] ${DL_INSTALL_DIR} not mounted. Skipping."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 11] DP_VERSION not set. Skipping DA-master deploy."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 11] virt_deploy_uvp_centos.sh not found. Skipping."', 'return 1'), ('echo "[$(date \'+%Y-%m-%d %H:%M:%S\')] [STEP 11] ${DA_INSTALL_DIR} not mounted. Skipping."', 'return 1')]:
 assert re.search(re.escape(message)+r"\n[ \t]*"+re.escape(code)+r"\b",s)
print("PASS prerequisite/cancel return-code corrections")
assert s.count('sleep 10\n        if [[ "$(LC_ALL=C virsh domstate')==2
print("PASS both post-wait running-state rechecks")
ids=lambda x:re.findall(r'^  "([0-9]{2}_[a-z0-9_]+)"$',x.split("STEP_IDS=(\n",1)[1].split("\n)",1)[0],re.M)
assert len(ids(s))==14 and ids(s)[0]=="01_hw_detect" and ids(s)[-1]=="14_configure_minio_backup"
assert s.count("dp_rename_existing_vm() {")==1 and s.count('"7" "Rename Existing VM"')==1
print("PASS STEP count, replacement STEP 14 ID and complete Rename/menu implementation")
