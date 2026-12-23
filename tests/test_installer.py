"""Offline fixture tests. No VPS, real secrets, services or network are used."""
import os
import re
import subprocess
import tempfile
import tomllib
from pathlib import Path

root = Path(__file__).resolve().parents[1]
source = (root / "install-afrp-web.sh").read_text(encoding="utf-8")
script = root / "install-afrp-web.sh"
subprocess.run(["bash", "-n", str(script)], check=True)
blocks = re.findall(r"<<'PY'\n(.*?)\nPY\n", source, re.S)
for i, block in enumerate(blocks):
    compile(block, f"embedded-{i}", "exec")
patch = next(b for b in blocks if "expected=copy.deepcopy(before)" in b)

with tempfile.TemporaryDirectory() as d:
    p = Path(d) / "managed.toml"
    p.write_text('[access.users]\nalpha="00000000000000000000000000000001"\n[web]\nenabled=true\n[[web.vhosts]]\nhost="old.example.com"\npublic_addr="192.0.2.5:443"\n[[web.vhosts.profiles]]\nuser="alpha"\nsecret_mode="dd"\n')
    p.chmod(0o640)
    original = tomllib.loads(p.read_text())
    mode = p.stat().st_uid, p.stat().st_gid, p.stat().st_mode
    args = ["python3", "-", str(p), "old.example.com", "192.0.2.5:443", "new.example.com", "192.0.2.6"]
    subprocess.run(args, input=patch, text=True, check=True)
    original["web"]["vhosts"][0].update(host="new.example.com", public_addr="192.0.2.6:443")
    assert tomllib.loads(p.read_text()) == original
    assert mode == (p.stat().st_uid, p.stat().st_gid, p.stat().st_mode)
    previous = p.read_bytes()
    failed = subprocess.run(args, input=patch, text=True, capture_output=True)
    assert failed.returncode != 0 and previous == p.read_bytes()

# Only the definitions are imported, not the live script entrypoint.
# Replace production paths and root requirement explicitly in the isolated fixture.
prefix = source.split('case "${1:-}" in\n', 1)[0]
prefix = prefix.replace("D=/var/lib/telemt-afrp", 'D="$TESTROOT/afrp"')
prefix = prefix.replace("TELEMT_DIR=/opt/telemt-web", 'TELEMT_DIR="$TESTROOT/telemt-dir"')
prefix = prefix.replace("STATE=/var/lib/telemt-web", 'STATE="$TESTROOT"')
prefix = prefix.replace("exec 9>/run/lock/telemt-afrp-install.lock", 'exec 9>"$TESTROOT/lock"')
prefix = prefix.replace("/root/telemt-afrp-update-before.XXXXXX", '"$TESTROOT"/backup.XXXXXX')
prefix = prefix.replace('[[ $EUID = 0 && $(uname -m) = x86_64 ]]', '[[ $(uname -m) = x86_64 ]]')
assert "exec 9>/run/lock" not in prefix and "/root/telemt-afrp-update-before" not in prefix

mock = r'''
systemctl(){
  if [[ $1 = show ]]; then
    case "$2" in
      "$FRP") echo "path=$D/frpc ;";;
      "$CADDY") echo "path=$D/caddy ;";;
      "$TELEMT") echo "path=$TELEMT_DIR/telemt ;";;
      *) return 1;;
    esac
  elif [[ $1 = restart ]]; then
    printf '%s\n' "$2" >> "$TESTROOT/restarts"
  elif [[ $1 = is-active ]]; then
    [[ ${*: -1} != "$RENEW" ]]
  else
    return 1
  fi
}
curl(){
  if [[ ${FAIL_NEW:-0} = 1 && $("$D/frpc" -v) = "$FRP_VERSION" ]]; then
    printf 503
  else
    printf 200
  fi
}
sleep(){ :; }
dns_matches(){ return 0; }
api_check(){ return 0; }
download_component(){
  case "$1" in
    frpc)  printf '#!/bin/sh\nif [ "$1" = verify ]; then exit 0; fi\necho %s\n' "$FRP_VERSION" > frpc ;;
    telemt) printf '#!/bin/sh\necho telemt %s\n' "$TELEMT_VERSION" > telemt ;;
    caddy) printf '#!/bin/sh\nif [ "$1" = validate ]; then exit 0; fi\necho v%s\n' "$CADDY_VERSION" > caddy ;;
    *) return 1 ;;
  esac
  chmod 700 "$1"
}
update_existing
'''
def binary(p, version):
    p.write_text(f"#!/bin/sh\necho {version}\n", encoding="utf-8")
    p.chmod(0o700)

def scenario(fp, cp, tp, fail_new=False):
    with tempfile.TemporaryDirectory() as d:
        r = Path(d)
        a = r / "afrp"
        a.mkdir(mode=0o700)
        binary(a/"frpc", fp)
        binary(a/"caddy", "v"+cp)
        (r/"telemt-dir").mkdir()
        binary(r/"telemt-dir"/"telemt", "telemt "+tp)
        (a/"frpc.toml").write_text('serverAddr="usc.afrp.net"\nserverPort=7000\nauth.method="oidc"\nauth.oidc.clientID="fixture-id"\nauth.oidc.clientSecret="fixture-not-a-secret"\n[[proxies]]\ntype="https"\nsubdomain="web-test"\nlocalIP="127.0.0.1"\nlocalPort=28443\n')
        (a/"Caddyfile").write_text("fixture Caddy configuration")
        (r/"managed.toml").write_text('[[web.vhosts]]\nhost="web-test.usc.frps.uk"\n')
        (a/"certificate.pem").write_text("fixture cert")
        protected = [a/"frpc.toml", a/"Caddyfile", r/"managed.toml", a/"certificate.pem"]
        before = {p: p.read_bytes() for p in protected}
        harness = r/"harness.sh"
        harness.write_text(prefix+mock)
        env = dict(os.environ, TESTROOT=str(r), FAIL_NEW=str(int(fail_new)))
        run = subprocess.run(["bash", str(harness)], stdin=subprocess.DEVNULL, env=env, capture_output=True, text=True, timeout=30)
        assert before == {p:p.read_bytes() for p in protected}, "existing configuration changed"
        versions = (subprocess.check_output([str(a/"frpc"), "-v"], text=True).strip(),
                    subprocess.check_output([str(a/"caddy"), "version"], text=True).strip().lstrip("v"),
                    subprocess.check_output([str(r/"telemt-dir"/"telemt"), "--version"], text=True).strip().split()[-1])
        restarts = (r/"restarts").read_text().splitlines() if (r/"restarts").exists() else []
        assert not list(a.glob(".update.*")), "staging directory leaked"
        return run, versions, restarts

pins = tuple(re.search(rf"^{key}=(.+)$", source, re.M)[1] for key in ("FRP_VERSION","CADDY_VERSION","TELEMT_VERSION"))
old = ("0.1.0","1.0.0","1.0.0")
run,v,restarts = scenario(*pins)
assert run.returncode == 0 and v == pins and not restarts, run.stderr
run,v,restarts = scenario("99.0.0","99.0.0","99.0.0")
assert run.returncode == 0 and v == ("99.0.0","99.0.0","99.0.0") and not restarts, run.stderr
run,v,restarts = scenario(*old)
assert run.returncode == 0 and v == pins and len(restarts) == 3, (run.stdout,run.stderr)
run,v,restarts = scenario(*old, fail_new=True)
assert run.returncode != 0 and v == old and len(restarts) == 6, (run.stdout,run.stderr)
# Exercise the exact fresh configuration writer, with fictional addresses and credential.
with tempfile.TemporaryDirectory() as d:
    p=Path(d)/"fresh.toml"
    fixture=Path(d)/"fresh.sh"
    fixture.write_text(prefix+"\nwrite_fresh_config \"$1\" web-example.usc.frps.uk 192.0.2.10 00000000000000000000000000000001 \"$2\"\n")
    subprocess.run(["bash",str(fixture),str(p),d],check=True,env=dict(os.environ,TESTROOT=d))
    c=tomllib.loads(p.read_text())
    assert c["web"]["carrier"]=="https"
    assert c["web"]["carriers"]==["websocket","websocket-lanes","https-lanes"]
    assert c["web"]["allow_wildcard_hosts"] is False
    assert c["web"]["carrier_learning"] is True and c["web"]["conveyor"] is True
    assert c["web"]["carrier_method"]=="post" and c["web"]["carrier_negotiation_aggressiveness"]=="conservative"
    assert c["web"]["decoy_fasttrack_mode"]=="off" and c["web"]["http_connection_capacity_action"]=="drop"
    assert c["server"]["listeners"][0]["ip"]=="127.0.0.1" and c["server"]["api"]["enabled"] is False
    assert c["web"]["vhosts"][0]["profiles"][0]["secret_mode"]=="dd"
print("PASS: syntax, fresh WEB config, existing settings, no-op, no downgrade, 3-component update and rollback.")

# Adding a WEB user persists two coordinated records without changing any existing secret.
user_patch=next(b for b in blocks if 'secret=secrets.token_hex(16)' in b)
with tempfile.TemporaryDirectory() as d:
    r=Path(d); p=r/"managed.toml"; backup=r/"backup"; backup.mkdir(mode=0o700)
    original='[server.api]\nenabled=false\n[access.users]\nweb-user="00000000000000000000000000000001"\n[web]\ncarrier="https"\n[[web.vhosts]]\nhost="web-example.usc.frps.uk"\npublic_addr="192.0.2.10:443"\n[[web.vhosts.profiles]]\nuser="web-user"\nsecret_mode="dd"\n'
    p.write_text(original); p.chmod(0o640)
    (backup/"managed.toml").write_text(original)
    mode=(p.stat().st_uid,p.stat().st_gid,p.stat().st_mode)
    args=["python3","-",str(p),str(backup),"user001"]
    subprocess.run(args,input=user_patch,text=True,check=True)
    before=tomllib.loads(original); new=tomllib.loads(p.read_text())
    key=new["access"]["users"]["user001"]
    assert re.fullmatch(r"[a-f0-9]{32}", key) and key not in before["access"]["users"].values()
    before["access"]["users"]["user001"]=key
    before["web"]["vhosts"][0]["profiles"].append({"user":"user001","secret_mode":"dd"})
    assert new==before and (p.stat().st_uid,p.stat().st_gid,p.stat().st_mode)==mode
    assert (backup/"managed.after.toml").read_bytes()==p.read_bytes()
    after=p.read_bytes()
    dup=r/"dup"; dup.mkdir()
    (dup/"managed.toml").write_bytes(after)
    out=subprocess.run(["python3","-",str(p),str(dup),"user001"],input=user_patch,text=True,capture_output=True)
    assert out.returncode!=0 and p.read_bytes()==after
    p.write_text(original.replace("enabled=false","enabled=true"))
    api=r/"api"; api.mkdir()
    (api/"managed.toml").write_bytes(p.read_bytes())
    out=subprocess.run(["python3","-",str(p),str(api),"user002"],input=user_patch,text=True,capture_output=True)
    assert out.returncode!=0 and p.read_bytes()==(api/"managed.toml").read_bytes()
print("PASS: new unique access key and DD profile, duplicate name and enabled API refused, prior configuration retained.")

# Simulate the command entrypoint and guarded rollback when the new WEB fails.
user_prefix=prefix.replace('[[ $EUID = 0 && -f $P && ! -L $P ]]','[[ -f $P && ! -L $P ]]')
user_prefix=user_prefix.replace('/root/telemt-web-user-before.XXXXXX','"$TESTROOT"/user-backup.XXXXXX')
user_mock=r'''
health(){
  if [[ ${FAIL_NEW:-0} = 1 ]] && grep -q '^user001 = ' "$P"; then return 1; fi
  return 0
}
systemctl(){
  if [[ $1 = restart && $2 = "$TELEMT" ]]; then echo "$2" >> "$TESTROOT/restarts"; else return 1; fi
}
print_link(){ echo 'fixture link (not a credential)'; }
add_user_existing user001
'''
for fail in (False,True):
    with tempfile.TemporaryDirectory() as d:
        r=Path(d); p=r/"managed.toml"; p.write_text(original)
        before=p.read_bytes()
        harness=r/"add-user.sh"; harness.write_text(user_prefix+user_mock)
        run=subprocess.run(["bash",str(harness)],env=dict(os.environ,TESTROOT=d,FAIL_NEW=str(int(fail))),stdin=subprocess.DEVNULL,text=True,capture_output=True,timeout=10)
        restarts=(r/"restarts").read_text().splitlines()
        if fail:
            assert run.returncode!=0 and p.read_bytes()==before and len(restarts)==2, (run.stdout,run.stderr)
        else:
            assert run.returncode==0 and "user001" in tomllib.loads(p.read_text())["access"]["users"] and len(restarts)==1, (run.stdout,run.stderr)
print("PASS: add-user command and failed-health rollback with simulated services.")

# API is optional; when selected the config must be authenticated and loopback-only.
with tempfile.TemporaryDirectory() as d:
    p=Path(d)/"enabled.toml"; fixture=Path(d)/"api-config.sh"
    fixture.write_text(prefix+"\nwrite_fresh_config \"$1\" web-example.usc.frps.uk 192.0.2.10 00000000000000000000000000000001 \"$2\" true \"$3\"\n")
    token="a"*64
    subprocess.run(["bash",str(fixture),str(p),d,token],check=True,env=dict(os.environ,TESTROOT=d))
    config=tomllib.loads(p.read_text())
    assert config["server"]["api"]=={"enabled":True,"listen":"127.0.0.1:19091","whitelist":["127.0.0.1/32"],"auth_header":"Bearer "+token,"read_only":False}
    assert config["web"]["carrier"]=="https"
print("PASS: optional local authenticated API; default disabled and WEB parameters retained.")

# Simulate complete fresh installation and failure, using only private temporary paths.
# No systemctl, network, OS users, or installed files on the host are touched.
fresh_source=source
for real,fake in (
    ("/var/lib/telemt-afrp","$TESTROOT/afrp"),
    ("/opt/telemt-web","$TESTROOT/telemt"),
    ("/var/lib/telemt-web","$TESTROOT/state"),
    ("/srv/telemt-web","$TESTROOT/website"),
    ("/etc/systemd/system","$TESTROOT/units"),
    ("/root/telemt-afrp-install-before.XXXXXX","$TESTROOT/install-backup.XXXXXX"),
    ("/run/lock/telemt-afrp-install.lock","$TESTROOT/install.lock"),
):
    fresh_source=fresh_source.replace(real,fake)
fresh_source=fresh_source.replace("[[ $EUID = 0 ]]","true")
fresh_source=fresh_source.replace("[[ -t 0 ]]","true")
fresh_source=fresh_source.replace("|| die 'Поддерживается x86_64'","|| die 'Поддерживается x86_64'")
fresh_source=fresh_source.replace("[[ $EUID = 0 && -f $P ]]","[[ -f $P ]]")
assert "/etc/systemd/system" not in fresh_source and "/root/telemt-afrp-install-before" not in fresh_source
mock_install=r'''
getent(){
  if [[ $1 = ahostsv4 ]]; then echo "192.0.2.10 STREAM $2"; else return 2; fi
}
ss(){ return 0; }
useradd(){ touch "$TESTROOT/user-created"; }
userdel(){ rm -f "$TESTROOT/user-created"; }
chown(){ return 0; }
runuser(){ return 0; }
systemd-analyze(){ return 0; }
sleep(){ :; }
certbot(){ return 0; }
timeout(){ shift; "$@"; }
curl(){ printf 200; }
dns_matches(){ return 0; }
api_check(){ echo "API fixture check"; return 0; }
journalctl(){ printf '%s\n' 'start proxy success' 'start proxy success'; }
systemctl(){
  action=$1; shift
  case "$action" in
    daemon-reload|list-timers) return 0;;
    show)
      svc=$1
      if [[ $* == *LoadState* ]]; then
        if [[ -f $TESTROOT/units/$svc ]]; then echo loaded; else echo not-found; fi
      elif [[ $* == *InvocationID* ]]; then echo fixture
      elif [[ $* == *User* ]]; then echo telemt-web
      else return 1; fi ;;
    start|restart)
      svc=$1
      if [[ ${FAIL_STAGE:-} = caddy && $svc = "$CADDY" ]]; then return 1; fi
      touch "$TESTROOT/active/$svc" ;;
    enable)
      if [[ ${1:-} = --now ]]; then shift; now=1; else now=0; fi
      for svc in "$@"; do touch "$TESTROOT/enabled/$svc"; if [[ $now = 1 ]]; then touch "$TESTROOT/active/$svc"; fi; done ;;
    disable|stop)
      [[ ${1:-} != --now ]] || shift
      for svc in "$@"; do rm -f "$TESTROOT/active/$svc" "$TESTROOT/enabled/$svc"; done ;;
    is-active|is-enabled)
      if [[ ${1:-} = --quiet ]]; then shift; quiet=1; else quiet=0; fi
      if [[ $action = is-active ]]; then dir=active; label=active; else dir=enabled; label=enabled; fi
      [[ -f $TESTROOT/$dir/$1 ]] || { [[ $quiet = 1 ]] || echo inactive; return 1; }
      [[ $quiet = 1 ]] || echo "$label";;
    *) return 1;;
  esac
}
download_component(){
  case "$1" in
    frpc) printf '#!/bin/sh\necho %s\n' "$FRP_VERSION" > frpc ;;
    caddy) printf '#!/bin/sh\nif [ "$1" = validate ]; then exit 0; fi\necho v%s\n' "$CADDY_VERSION" > caddy ;;
    telemt) printf '#!/bin/sh\necho telemt %s\n' "$TELEMT_VERSION" > telemt ;;
    *) return 1 ;;
  esac
  chmod 700 "$1"
}
'''
mark='case "${1:-}" in\n  --help'
assert mark in fresh_source
fresh_source=fresh_source.replace(mark,mock_install+mark,1)
for enable_api,fail in ((False,False),(True,False),(True,True)):
    with tempfile.TemporaryDirectory() as d:
        r=Path(d)
        for folder in ("units","active","enabled","site/assets"): (r/folder).mkdir(parents=True,exist_ok=True)
        for f in ("index.html","assets/hero.webp","assets/treatment.webp"): (r/"site"/f).write_text("public fixture")
        harness=r/"install.sh"; harness.write_text(fresh_source)
        answers="1\nweb-example\nfixture-id\nfixture-secret\n"+("y" if enable_api else "n")+"\nYES\n"
        run=subprocess.run(["bash",str(harness)],input=answers,env=dict(os.environ,TESTROOT=d,FAIL_STAGE="caddy" if fail else ""),capture_output=True,text=True,timeout=30)
        if fail:
            assert run.returncode!=0 and not any((r/f).exists() for f in ("afrp","telemt","state","website","user-created")), (run.stdout,run.stderr)
            assert not list((r/"units").iterdir()), "fresh rollback left service files"
        else:
            assert run.returncode==0,(run.stdout,run.stderr)
            c=tomllib.loads((r/"state/managed.toml").read_text())
            assert c["server"]["api"]["enabled"]==enable_api and len(c["access"]["users"])==1
            assert c["web"]["carrier"]=="https"
            assert all((r/"website"/f).read_text()=="public fixture" for f in ("index.html","assets/hero.webp","assets/treatment.webp"))
            assert "tg://webproxy?" in run.stdout
            assert len(list((r/"enabled").iterdir()))==4
print("PASS: complete offline fresh-install paths with and without API, site copy, autostart, and rollback on failure.")
