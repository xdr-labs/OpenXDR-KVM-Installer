from pathlib import Path
from types import SimpleNamespace
root=Path(__file__).resolve().parents[1]
s=(root/"DP-Installer.sh").read_text()
code="def stop(uuid):"+s.split("\ndef stop(uuid):",1)[1].split("\ndef start(uuid):",1)[0]
def require(ok,msg):
    if not ok:raise RuntimeError(msg)
def test(state_at,expected,fail=False,race=False):
    t=[0];calls=[];state=["running"]
    def status(_):return state_at(t[0],calls,state)
    def vir(cmd,uuid):
        assert cmd=="shutdown" and uuid=="test-uuid"
        calls.append(t[0])
        if race:
            state[0]="shut off"
            raise RuntimeError("Already stopped")
    ns=dict(time=SimpleNamespace(monotonic=lambda:t[0],sleep=lambda v:t.__setitem__(0,t[0]+v)),dom_state=status,vir=vir,require=require)
    exec(code,ns)
    try:ns["stop"]("test-uuid")
    except RuntimeError:
        assert fail
    else:assert not fail
    assert calls==expected,(calls,expected)
test(lambda t,c,s:"shut off" if t>=2 else "running",[0])
test(lambda t,c,s:"shut off" if len(c)>=2 and t>=48 else "running",[0,46])
test(lambda t,c,s:"shut off" if t>=100 else "in shutdown" if t>=2 else "running",[0])
test(lambda t,c,s:"running",[0,46,92,138,184,230,276],True)
test(lambda t,c,s:"paused",[],True)
test(lambda t,c,s:s[0],[0],race=True)
print("PASS 6 graceful-shutdown fixture cases; no forced shutdown")
