import collections
from pathlib import Path
import re,subprocess,sys,xml.etree.ElementTree as E
import tempfile
root=Path(__file__).resolve().parents[1]
s=(root/"DP-Installer.sh").read_text()
body=s.split("<<'RENAME_PY'\n",1)[1].split("\nRENAME_PY\n",1)[0]
compile(body,"rename","exec")
defs=body.rsplit("\ntry:\n    main()",1)[0]
sys.argv=["rename","dl","dl-master","dl-worker90","preview","/nonexistent/config","/nonexistent/state"]
ns={}
exec(compile(defs.replace("st.st_uid == 0","st.st_uid == os.getuid()"),"rename","exec"),ns)
h=(s.split("qemu_hook_content=$(cat <<\x27EOF\x27\n",1)[1].split("\nEOF\n)",1)[0]+"\n").encode()
change=ns["hook_text"]
new=change(h,"dl-master","dl-worker90")
assert b'dl-worker90|da-master|datasensor' in new
assert b'if [ "${1}" = "dl-worker90" ]; then' in new
assert change(new,"dl-worker90","dl-master")==h
new=change(new,"da-master","da-worker90")
assert b'dl-worker90|da-worker90|datasensor' in new
assert change(change(new,"da-worker90","da-master"),"dl-worker90","dl-master")==h
print("PASS hook allowlist/role exact roundtrip")
for bad in (h.replace(b'dl-master|da-master|datasensor',b'dl-master|dl-master|da-master|datasensor'),h.replace(b'if [ "${1}" = "dl-master" ]; then',b'if [ "${1}" = "not-dl" ]; then')):
    try: change(bad,"dl-master","dl-worker90")
    except RuntimeError: pass
    else: raise AssertionError("invalid hook accepted")
print("PASS malformed hooks rejected")
config=b'DL_HOSTNAME="dl-master"\nDA_HOSTNAME="da-master"\nOTHER="dl-master"\n'
out=ns["config_text"](config)
assert out==config.replace(b'DL_HOSTNAME="dl-master"',b'DL_HOSTNAME="dl-worker90"')
for bad in (b'DL_HOSTNAME="wrong"\n',config+config):
    try: ns["config_text"](bad)
    except RuntimeError:pass
    else:raise AssertionError("bad config accepted")
# Older config files may omit one or both defaults. Preview must remain
# read-only; transaction's atomic config update materializes only the role.
for role in ("dl","da"):
 ns.update(role=role,key=role.upper()+"_HOSTNAME",old=role+"-master",new=role+"-worker10")
 for original in (b"",b"OTHER=1",b'OTHER="keep"\n'):
  expect=original+(b"\n" if original and not original.endswith(b"\n") else b"")+f'{role.upper()}_HOSTNAME="{role}-worker10"\n'.encode()
  assert ns["config_text"](original)==expect
 ns.update(old=role+"-worker1")
 try:ns["config_text"](b"OTHER=1\n")
 except RuntimeError:pass
 else:raise AssertionError("missing nondefault accepted")
 ns.update(old=role+"-master")
 for bad in (f'export {role.upper()}_HOSTNAME="{role}-master"\n'.encode(),f'  {role.upper()}_HOSTNAME="other"\n'.encode()):
  try:ns["config_text"](bad)
  except RuntimeError:pass
  else:raise AssertionError("ambiguous assignment accepted")
ns.update(role="dl",key="DL_HOSTNAME",old="dl-master",new="dl-worker90")
print("PASS implicit default migration, both roles and fail-closed nondefault")
print("PASS config scoped replacement and mismatch rejection")
renderer=s.split("qemu_hook_content=$(printf '%s\\n' \"$qemu_hook_content\" | python3 -c '\n",1)[1].split("\n' \"$hook_dl_name\" \"$hook_da_name\")",1)[0]
template=s.split("qemu_hook_content=$(cat <<'EOF'\n",1)[1].split("\nEOF\n)",1)[0]+"\n"
p=subprocess.run(["python3","-c",renderer,"dl-worker90","da-worker90"],input=template,text=True,capture_output=True,check=True)
assert 'dl-worker90|da-worker90|datasensor' in p.stdout
assert 'if [ "${1}" = "dl-worker90" ]; then' in p.stdout
assert 'if [ "${1}" = "da-worker90" ]; then' in p.stdout
assert subprocess.run(["bash","-n"],input=p.stdout,text=True).returncode==0
print("PASS STEP08 renderer worker names and syntax")
# Stubbed transaction paths; all files and effects confined to a scratch directory.
def fixture(fail):
  with tempfile.TemporaryDirectory(prefix="rename-fixture-") as t:
    p=Path(t)
    c=p/"config"; q=p/"hook"; c.write_bytes(config);q.write_bytes(h)
    name=["dl-master"];running=["running"];auto=[True];u="mock-uuid"
    journal=p/"rename-vm.pending"
    xml=lambda _:E.fromstring('<domain><name>'+name[0]+'</name><uuid>'+u+'</uuid><memory>1</memory><vcpu>1</vcpu><devices/></domain>')
    def vir(*a):
      if a[0]=="domname":return name[0]
      if a[0]=="domuuid":return u
      if a[0]=="domrename":name[0]=a[2];return ""
      raise AssertionError(a)
    cn=ns["config_text"](config); hn=change(h,"dl-master","dl-worker90")
    def preflight():return u,c.stat(),q.stat(),config,h,cn,hn
    orig_atomic=ns["atomic"]
    fired=[False]
    def atomic(path,data,meta):
      if fail and path==c and data==cn and not fired[0]:
        fired[0]=True
        raise RuntimeError("Injected config commit error")
      orig_atomic(path,data,meta)
    ns.update(config=c,hook=q,state=p,pending=journal,mode="apply",preflight=preflight,lkg_archive_absent=lambda *a:None,reconcile_lkg=lambda *a:None,
      dom_state=lambda _:running[0],auto=lambda _:auto[0],
      set_auto=lambda _,v:auto.__setitem__(0,v),
      stop=lambda _:running.__setitem__(0,"shut off"),
      start=lambda _:running.__setitem__(0,"running"),
      xml=xml,vir=vir,current_names=lambda:{name[0]},atomic=atomic)
    try:ns["main"]()
    except RuntimeError:
      assert fail and fired[0]
    else:assert not fail
    finally:ns["atomic"]=orig_atomic
    assert running[0]=="running" and auto[0] and not journal.exists()
    assert name[0]==("dl-master" if fail else "dl-worker90")
    assert c.read_bytes()==(config if fail else cn)
    assert q.read_bytes()==(h if fail else hn)
    print("PASS "+("injected commit failure rollback" if fail else "mock commit"))
fixture(False)
fixture(True)
