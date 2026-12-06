import pathlib,subprocess,sys,tempfile,os,xml.etree.ElementTree as E,time
root=pathlib.Path(__file__).resolve().parents[1]
s=(root/"DP-Installer.sh").read_text()
body=s.split("<<'RENAME_PY'\n",1)[1].split("\nRENAME_PY\n",1)[0]
compile(body,"rename","exec")
sys.argv=["rename","dl","dl-master","dl-worker1","preview","/unused","/unused"]
ns={}
exec(compile(body.rsplit("\ntry:\n    main()",1)[0].replace("st.st_uid == 0","st.st_uid == os.getuid()"),"rename","exec"),ns)
def rejected(fn):
 try:fn()
 except (RuntimeError,OSError):return
 raise AssertionError("Unsafe fixture accepted")
with tempfile.TemporaryDirectory(prefix="xdr-r74-") as t:
 p=pathlib.Path(t);r=p/"runtime";r.mkdir();b=p/"backup";b.mkdir()
 ns["current_names"]=lambda:{"dl-worker1"}
 old=r/"dl-master.lkg";old.write_text("1234\n")
 unrelated=r/"da-master.lkg";unrelated.write_text("9999\n")
 ns["lkg_archive_absent"]("dl-master",b,r)
 assert not old.exists() and (b/"obsolete-dl-master.lkg").read_text()=="1234\n"
 assert unrelated.read_text()=="9999\n"
 print("PASS scoped obsolete record archive")
 active=r/"dl-worker1.lkg";active.write_text("3456\n")
 rejected(lambda:ns["lkg_archive_absent"]("dl-worker1",b,r));assert active.exists()
 old.write_text("1234\n");(r/"dl-master.pid").write_text("1234")
 rejected(lambda:ns["lkg_archive_absent"]("dl-master",b,r));assert old.exists()
 (r/"dl-master.pid").unlink();old.unlink();old.symlink_to(unrelated)
 rejected(lambda:ns["lkg_archive_absent"]("dl-master",b,r));assert unrelated.read_text()=="9999\n"
 old.unlink();old.write_text("not-a-pid")
 rejected(lambda:ns["lkg_archive_absent"]("dl-master",b,r));assert old.exists()
 print("PASS active VM, runtime PID, symlink, malformed LKG guards")
 old.write_text("1234\n");ns["lkg_archive_absent"]("dl-master",b,r)
 assert (b/"obsolete-dl-master-rollback.lkg").read_text()=="1234\n"
 print("PASS second archive retains first backup")
 # Test refresh refusal: a real current process not matching QEMU UUID.
 (r/"dl-worker1.pid").write_text(str(os.getpid()))
 ns["dom_state"]=lambda _:"running"
 ns["vir"]=lambda *a:"dl-worker1"
 ns["reconcile_lkg"]("dl-worker1","dl-master","fixture-uuid",b,r)
 assert active.read_text()=="3456\n"
 print("PASS wrong-QEMU identity does not overwrite PID")
 # Test actual launcher excerpt in isolated runtime directory. No installer
 # configuration, libvirt command or host mutation is invoked.
 launch=s[:s.index("\n#######################################",s.index("set -euo pipefail"))]
 launch=launch.replace("_xdr_lock_dir=/run/xdr-installer","_xdr_lock_dir="+str(p/"lock"))
 launch=launch.replace("EUID != 0","EUID != "+str(os.getuid())).replace("== 0:700","== "+str(os.getuid())+":700").replace("== 0:1","== "+str(os.getuid())+":1")
 f=p/"launch.sh";marker=p/"entered"
 f.write_text(launch+"\nprintf 'entered\\n' >> "+str(marker)+"\nsleep 2\n")
 first=subprocess.Popen(["bash",str(f)],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
 for _ in range(100):
  if marker.exists():break
  time.sleep(.02)
 assert marker.exists()
 second=subprocess.run(["bash",str(f)],capture_output=True)
 assert second.returncode==75 and marker.read_text()=="entered\n"
 assert first.wait(timeout=5)==0
 third=subprocess.run(["bash",str(f)],capture_output=True)
 assert third.returncode==0 and marker.read_text()=="entered\nentered\n"
 print("PASS actual isolated lock exclusion and release")
 # Test that a descendant cannot retain the lock after the session exits.
 f.write_text(launch+"\nsleep 4 >/dev/null 2>&1 &\n")
 assert subprocess.run(["bash",str(f)],capture_output=True).returncode==0
 assert subprocess.run(["bash",str(f)],capture_output=True).returncode==0
 print("PASS background child does not retain installer lock")
 # Extract actual classifier Python; patch only filesystem root/check in fixtures.
 c=s.split("dp_validate_cdrom_sources() {",1)[1].split("\n}\n",1)[0]
 code=c.split("| python3 -c '\n",1)[1].split("\n' \"$role\" \"$ver\"",1)[0]
 compile(code,"cdrom","exec")
 def media(path,ver="6.2.1",role="dl",exists=True):
  source="" if path is None else '<source file="'+path+'"/>'
  xml='<domain><devices><disk device="cdrom">'+source+'</disk></devices></domain>'
  code2=code.replace("elif not p.is_file():","elif "+str(not exists)+":")
  return subprocess.run([sys.executable,"-c",code2,role,ver],input=xml,text=True,capture_output=True)
 for path,ver,role,exists,expected in [
  ("/stellar/dl/images/dl-master/dl-master-cidata.iso","6.2.1","dl",True,0),
  ("/stellar/da/images/da-worker1/da-worker1-cidata.iso","6.2.1","da",True,0),
  ("/var/lib/libvirt/images/dl-master-seed.iso","6.6.0","dl",True,0),
  (None,"6.6.0","dl",True,0),
  ("/stellar/dl/images/dl-master/dl-master-cidata.iso","6.6.0","dl",True,2),
  ("/stellar/dl/images/dl-master/dl-master-cidata.iso","6.2.1","dl",False,2),
  ("/tmp/install.iso","6.2.1","dl",True,2),
  ("/stellar/da/images/da-master/da-master-cidata.iso","6.2.1","dl",True,2)]:
  result=media(path,ver,role,exists)
  assert result.returncode==expected,(path,result.returncode,result.stderr,result.stdout)
 print("PASS 8 CD-ROM classifier fixtures")
print("R7.4 isolated regression PASS")
