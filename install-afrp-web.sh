#!/usr/bin/env bash
# Install or update Telemt WEB + AFRP + Caddy on Ubuntu/Debian x86_64.
# Preserves an existing managed installation. Test on a disposable VPS first.
set -Eeuo pipefail
umask 077
D=/var/lib/telemt-afrp
TELEMT_DIR=/opt/telemt-web
STATE=/var/lib/telemt-web
P=$STATE/managed.toml
SITE=/srv/telemt-web
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SITE_SOURCE=$SCRIPT_DIR/site
TELEMT=telemt-web.service
TELEMT_VERSION=3.5.17
FRP=telemt-afrp-frpc.service
CADDY=telemt-afrp-caddy.service
RENEW=telemt-afrp-renew.service
TIMER=telemt-afrp-renew.timer
FRP_VERSION=0.72.0
CADDY_VERSION=2.11.9
die(){ printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
port_free(){
  local result
  result=$(ss -Hltn "sport = :$1") || die "Не удалось проверить порт $1"
  [[ -z $result ]] || die "Порт $1 занят"
}
check(){
  local failed=0 active enabled svc h code local_code
  for svc in telemt-web.service "$FRP" "$CADDY" "$TIMER"; do
    active=$(systemctl is-active "$svc" 2>/dev/null || true)
    enabled=$(systemctl is-enabled "$svc" 2>/dev/null || true)
    printf '%s: %s / %s\n' "$svc" "$active" "$enabled"
    [[ $active = active && $enabled = enabled ]] || failed=1
  done
  h=$(python3 - "$P" <<'PY'
import sys,tomllib
with open(sys.argv[1],'rb') as f: c=tomllib.load(f)
v=c['web']['vhosts']; assert len(v)==1
print(v[0]['host'])
PY
  )
  printf 'WEB домен: %s\n' "$h"
  getent ahostsv4 "$h" | awk '{print $1}' | sort -u || true
  if dns_matches "$h"; then echo 'DNS соответствует public_addr'; else echo 'DNS не соответствует public_addr: требуется ручная проверка' >&2; failed=1; fi
  local_code=$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 5 -o /dev/null -w '%{http_code}' -H "Host: $h" http://127.0.0.1:18080/ 2>/dev/null || true)
  code=$(curl -sS --noproxy '*' --connect-timeout 5 --max-time 15 -o /dev/null -w '%{http_code}' "https://$h/" 2>/dev/null || true)
  printf 'Локальный HTTP=%s; HTTPS=%s\n' "$local_code" "$code"
  [[ $local_code = 200 && $code = 200 ]] || failed=1
  api_check || failed=1
  systemctl list-timers "$TIMER" --no-pager || failed=1
  [[ $failed = 0 ]] || die 'Одна или несколько проверок не пройдены'
}
# Fetch a pinned official release and validate the SHA256 published by GitHub.
fetch(){
  local repo=$1 tag=$2 asset=$3
  curl -fsSL --max-time 40 "https://api.github.com/repos/$repo/releases/tags/$tag" -o release.json
  local hash
  hash=$(python3 - "$asset" <<'PY'
import json,re,sys
x=next(x for x in json.load(open('release.json'))['assets'] if x['name']==sys.argv[1])
d=x['digest']; assert re.fullmatch('sha256:[0-9a-f]{64}',d)
print(d.split(':')[1])
PY
  )
  curl -fsSL --retry 2 --max-time 180 "https://github.com/$repo/releases/download/$tag/$asset" -o "$asset"
  printf '%s  %s\n' "$hash" "$asset" | sha256sum -c -
  rm release.json
}
download_component(){
  case "$1" in
    frpc)
      local asset="frp_${FRP_VERSION}_linux_amd64.tar.gz"
      fetch fatedier/frp "v$FRP_VERSION" "$asset"
      tar -xzf "$asset" --strip-components=1 "frp_${FRP_VERSION}_linux_amd64/frpc"
      rm -- "$asset"
      ;;
    telemt)
      local asset="telemt-x86_64-linux-musl.tar.gz"
      fetch telemt/telemt "$TELEMT_VERSION" "$asset"
      tar -xzf "$asset" telemt
      rm -- "$asset"
      ;;
    caddy)
      local asset="caddy_${CADDY_VERSION}_linux_amd64.tar.gz"
      fetch caddyserver/caddy "v$CADDY_VERSION" "$asset"
      tar -xzf "$asset" caddy
      rm -- "$asset"
      ;;
    *) die 'Неизвестный компонент';;
  esac
  chmod 700 "$1"
}
# The WEB parameters mirror the verified HTTPS/iOS-compatible setup; never copy live secrets.
write_fresh_config(){
  local target=$1 host=$2 ip=$3 key=$4 directory=$5 enable_api=${6:-false} api_key=${7:-} api_extra=""
  case "$enable_api" in
    true) [[ $api_key =~ ^[0-9a-f]{64}$ ]] || die 'Некорректный токен API'; printf -v api_extra 'listen = "127.0.0.1:19091"\nwhitelist = ["127.0.0.1/32"]\nauth_header = "Bearer %s"\nread_only = false' "$api_key" ;;
    false) ;;
    *) die 'Неизвестный режим API';;
  esac
  [[ $key =~ ^[0-9a-f]{32}$ && $host =~ ^[a-z0-9.-]+$ && $ip =~ ^[0-9.]+$ ]] || die 'Неверные параметры нового WEB'
  cat >"$target" <<EOF
[general.links]
show = []
[server]
port = 18080
[server.api]
enabled = $enable_api
$api_extra
[[server.listeners]]
ip = "127.0.0.1"
port = 18080
transport = "web"
proxy_protocol = false
web_client_ip_source = "x_forwarded_for"
web_trusted_proxy_cidrs = ["127.0.0.1/32"]
[access.users]
web-user = "$key"
[web]
allow_wildcard_hosts = false
enabled = true
carrier = "https"
carriers = ["websocket", "websocket-lanes", "https-lanes"]
carrier_learning = true
carrier_method = "post"
carrier_negotiation_aggressiveness = "conservative"
conveyor = true
decoy_fasttrack_mode = "off"
http_connection_capacity_action = "drop"
[[web.vhosts]]
host = "$host"
public_addr = "$ip:443"
[web.vhosts.decoy]
mode = "static_directory"
directory = "$directory"
index = "index.html"
[[web.vhosts.profiles]]
user = "web-user"
secret_mode = "dd"
EOF
}
print_link(){
  [[ $EUID = 0 && -f $P ]] || die 'Требуется root и существующий WEB-конфиг'
  python3 - "$P" "${1:-web-user}" <<'PY'
import re,sys,tomllib
from urllib.parse import urlencode
with open(sys.argv[1],"rb") as f: c=tomllib.load(f)
name=sys.argv[2]; v=c["web"]["vhosts"]
assert len(v)==1 and not v[0].get("base_path"), "Нужен один корневой WEB-vhost"
assert any(x["user"]==name and x["secret_mode"]=="dd" for x in v[0]["profiles"]), "WEB-профиль не найден"
secret=c["access"]["users"][name]
assert re.fullmatch(r"[0-9a-f]{32}",secret)
print("tg://webproxy?"+urlencode({"server":v[0]["host"],"secret":"dd"+secret}))
PY
}
api_check(){
  [[ $EUID = 0 && -f $P ]] || die 'Требуется root и существующий WEB-конфиг'
  python3 - "$P" <<'PY'
import ipaddress,sys,tomllib,urllib.request,urllib.error
from pathlib import Path
with Path(sys.argv[1]).open("rb") as f: api=tomllib.load(f).get("server",{}).get("api",{})
if not api.get("enabled",False):
    print("API: выключен")
    sys.exit(0)
try:
    host,port=api["listen"].rsplit(":",1)
    if host.startswith("[") and host.endswith("]"): host=host[1:-1]
    if not ipaddress.ip_address(host).is_loopback or not 1<=int(port)<=65535:
        raise ValueError("not loopback")
    auth=api["auth_header"]
    if not isinstance(auth,str) or not auth.strip(): raise ValueError("no auth")
    h=f"[{host}]" if ":" in host else host
    url=f"http://{h}:{port}/v1/users"
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self,request,fp,code,msg,headers,newurl): return None
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
    def status(headers):
        try:
            with opener.open(urllib.request.Request(url,headers=headers),timeout=4) as res: return res.status
        except urllib.error.HTTPError as e: return e.code
    anonymous=status({})
    authorized=status({"Authorization":auth})
    print(f"API: loopback {host}:{port}; без авторизации HTTP={anonymous}; с авторизацией HTTP={authorized}")
    if anonymous not in (401,403) or authorized!=200: sys.exit(1)
except (KeyError,ValueError,OSError) as exc:
    print("API: не удалось подтвердить безопасный локальный доступ",file=sys.stderr)
    sys.exit(1)
PY
}
fresh_telemt(){
  download_component telemt
  [[ $(./telemt --version | awk '{print $NF}') = "$TELEMT_VERSION" ]] || die 'Версия скачанного Telemt не совпала'
  useradd --system --user-group --no-create-home --home-dir "$STATE" --shell /usr/sbin/nologin telemt-web
  fresh_user_created=1
  mkdir -m 755 "$TELEMT_DIR"; fresh_bin_created=1
  mkdir -m 750 "$STATE"; fresh_state_created=1
  mkdir -m 755 "$SITE"; fresh_site_created=1
  chown telemt-web:telemt-web "$STATE"
  install -m 755 "$D/telemt" "$TELEMT_DIR/telemt"; rm -- "$D/telemt"
  local key token=""
  key=$(openssl rand -hex 16)
  if [[ $ENABLE_API = true ]]; then token=$(openssl rand -hex 32); fi
  write_fresh_config "$P" "$HOST" "$IP" "$key" "$SITE" "$ENABLE_API" "$token"
  unset key token
  chown telemt-web:telemt-web "$P"; chmod 600 "$P"
  # Copy only the reviewed public static assets from the installer bundle.
  install -d -m 755 "$SITE/assets"
  install -m 644 "$SITE_SOURCE/index.html" "$SITE/index.html"
  install -m 644 "$SITE_SOURCE/assets/hero.webp" "$SITE/assets/hero.webp"
  install -m 644 "$SITE_SOURCE/assets/treatment.webp" "$SITE/assets/treatment.webp"
  chmod 644 "$SITE/index.html"
  cat >"/etc/systemd/system/$TELEMT" <<EOF
[Unit]
Description=Telemt WEB proxy (private listener)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=telemt-web
Group=telemt-web
WorkingDirectory=$STATE
ExecStart=$TELEMT_DIR/telemt $P
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  fresh_unit_created=1
  systemd-analyze verify "/etc/systemd/system/$TELEMT"
  systemctl daemon-reload
  systemctl start "$TELEMT"
  local ready=0
  for i in $(seq 1 70); do
    if [[ $(curl -sS --noproxy '*' --max-time 2 -o /dev/null -w '%{http_code}' -H "Host: $HOST" http://127.0.0.1:18080/ 2>/dev/null || true) = 200 ]]; then ready=1; break; fi
    sleep 1
  done
  [[ $ready = 1 ]] || die 'Новый Telemt не прошёл локальную HTTP-проверку'
  if [[ $ENABLE_API = true ]]; then
    local api_ready=0
    for i in $(seq 1 10); do if api_check >/dev/null 2>&1; then api_ready=1; break; fi; sleep 1; done
    [[ $api_ready = 1 ]] || die 'Не удалось подтвердить безопасный локальный API'
    api_check
  fi
}
dns_matches(){
  python3 - "$P" "$1" <<'PY'
import socket,sys,tomllib
with open(sys.argv[1],"rb") as f: v=tomllib.load(f)["web"]["vhosts"]
assert len(v)==1 and v[0]["host"]==sys.argv[2] and v[0]["public_addr"].endswith(":443")
address=v[0]["public_addr"].rsplit(":",1)[0]
try: ips={a[4][0] for a in socket.getaddrinfo(sys.argv[2],443,socket.AF_INET)}
except OSError: sys.exit(1)
sys.exit(0 if ips=={address} else 1)
PY
}
# Explicit update mode: no credential prompts or config writes.
version_action(){
  local installed=${1#v} target=${2#v} first
  [[ $installed =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $target =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Не удалось однозначно определить версию'
  if [[ $installed = "$target" ]]; then echo same; return; fi
  first=$(printf '%s\n%s\n' "$installed" "$target" | sort -V | head -n 1)
  if [[ $first = "$installed" ]]; then echo upgrade; else echo newer; fi
}
health(){
  local h=$1 tries=${2:-45} code i
  for ((i=0;i<tries;i++)); do
    if systemctl is-active --quiet telemt-web.service && systemctl is-active --quiet "$FRP" &&
       systemctl is-active --quiet "$CADDY" && systemctl is-active --quiet "$TIMER" &&
       [[ $(curl -sS --noproxy '*' --max-time 3 -o /dev/null -w '%{http_code}' -H "Host: $h" http://127.0.0.1:18080/ 2>/dev/null || true) = 200 ]] &&
       [[ $(curl -sS --noproxy '*' --connect-timeout 4 --max-time 6 -o /dev/null -w '%{http_code}' "https://$h/" 2>/dev/null || true) = 200 ]]; then return 0; fi
    sleep 1
  done
  return 1
}
update_existing(){
  (
    [[ $EUID = 0 && $(uname -m) = x86_64 ]] || die 'Требуется root на Linux x86_64'
    for cmd in python3 systemctl curl tar sha256sum sort flock mktemp; do command -v "$cmd" >/dev/null || die "Отсутствует $cmd"; done
    [[ -d $D && ! -L $D && -f $P && -x $TELEMT_DIR/telemt && ! -L $TELEMT_DIR/telemt ]] || die 'Управляемая установка AFRP/Telemt не найдена'
    for f in frpc caddy frpc.toml Caddyfile; do [[ -f $D/$f && ! -L $D/$f ]] || die "Отсутствует обычный файл $f"; done
    for svc in telemt-web.service "$FRP" "$CADDY" "$TIMER"; do systemctl is-active --quiet "$svc" || die "$svc не активна — сначала устраните ошибку"; done
    [[ $(systemctl show "$TELEMT" -p ExecStart --value) == *"path=$TELEMT_DIR/telemt ;"* ]] || die "Неожиданный ExecStart $TELEMT"
    for pair in "$FRP:frpc" "$CADDY:caddy"; do
      svc=${pair%:*}; name=${pair#*:}
      [[ $(systemctl show "$svc" -p ExecStart --value) == *"path=$D/$name ;"* ]] || die "Неожиданный ExecStart $svc"
    done
    exec 9>/run/lock/telemt-afrp-install.lock
    flock -n 9 || die 'Уже выполняется установка или обновление'
    h=$(python3 - "$P" "$D/frpc.toml" <<'PY'
import re,sys,tomllib
from pathlib import Path
w=tomllib.loads(Path(sys.argv[1]).read_text())['web']['vhosts']
f=tomllib.loads(Path(sys.argv[2]).read_text())
assert len(w)==1
h=w[0]['host']
assert re.fullmatch(r'[a-z0-9.-]+', h) and h.endswith('.frps.uk')
assert f['auth']['method']=='oidc' and f['auth']['oidc']['clientID'] and f['auth']['oidc']['clientSecret']
assert f['serverPort']==7000 and f['serverAddr'].endswith('.afrp.net')
sub, zone=h.split('.',1)
assert f['serverAddr'].split('.',1)[0]+'.frps.uk'==zone
assert any(p.get('type')=='https' and p.get('subdomain')==sub and p.get('localIP')=='127.0.0.1' and p.get('localPort')==28443 for p in f['proxies'])
print(h)
PY
)
    dns_matches "$h" || die 'DNS изменился; обновление отменено до ручной проверки'
    api_check || die 'Исходная проверка API не прошла; обновление отменено'
    health "$h" 3 || die 'Исходная проверка не прошла; обновление отменено'
    vfrp=$("$D/frpc" -v | awk 'NR==1 {print $1}')
    vcaddy=$("$D/caddy" version | awk 'NR==1 {print $1}')
    vtelemt=$("$TELEMT_DIR/telemt" --version | awk 'NR==1 {print $NF}')
    a_telemt=$(version_action "$vtelemt" "$TELEMT_VERSION")
    a_frp=$(version_action "$vfrp" "$FRP_VERSION")
    a_caddy=$(version_action "$vcaddy" "$CADDY_VERSION")
    printf 'FRP: %s → %s (%s)\nCaddy: %s → %s (%s)\n' "$vfrp" "$FRP_VERSION" "$a_frp" "$vcaddy" "$CADDY_VERSION" "$a_caddy"
    printf 'Telemt: %s → %s (%s)\n' "$vtelemt" "$TELEMT_VERSION" "$a_telemt"
    if [[ $a_frp != upgrade && $a_caddy != upgrade && $a_telemt != upgrade ]]; then
      echo 'Более новых проверенных версий в этом выпуске установщика нет. Настройки не изменены.'
      exit 0
    fi
    stage=$(mktemp -d "$D/.update.XXXXXX")
    backup=$(mktemp -d /root/telemt-afrp-update-before.XXXXXX)
    changed_frp=0; changed_caddy=0; changed_telemt=0; completed=0
    update_cleanup(){
      rc=$?; trap - EXIT; set +e
      if [[ $completed = 0 ]]; then
        echo 'Обновление не завершено. Возвращаем изменённые бинарники.'
        failed=0
        if [[ $changed_frp = 1 ]]; then cp -a "$backup/frpc" "$stage/restore-frpc" && mv -f "$stage/restore-frpc" "$D/frpc" && systemctl restart "$FRP" || failed=1; fi
        if [[ $changed_caddy = 1 ]]; then cp -a "$backup/caddy" "$stage/restore-caddy" && mv -f "$stage/restore-caddy" "$D/caddy" && systemctl restart "$CADDY" || failed=1; fi
        if [[ $changed_telemt = 1 ]]; then cp -a "$backup/telemt" "$TELEMT_DIR/.afrp-restore-telemt-$" && mv -f "$TELEMT_DIR/.afrp-restore-telemt-$" "$TELEMT_DIR/telemt" && systemctl restart "$TELEMT" || failed=1; fi
        if [[ $changed_frp = 1 || $changed_caddy = 1 || $changed_telemt = 1 ]]; then health "$h" 15 || failed=1; api_check || failed=1; fi
        if [[ $failed = 1 ]]; then echo "ВНИМАНИЕ: откат требует ручной проверки. Резерв: $backup" >&2; rc=1; fi
      fi
      [[ $stage = "$D"/.update.* ]] && rm -rf -- "$stage"
      [[ ! -e "$TELEMT_DIR/.afrp-next-telemt-$" ]] || rm -f -- "$TELEMT_DIR/.afrp-next-telemt-$"
      echo "Резерв бинарников: $backup"
      exit "$rc"
    }
    trap update_cleanup EXIT
    cd "$stage"
    before=$(sha256sum "$D/frpc.toml" "$D/Caddyfile")
    if [[ $a_frp = upgrade ]]; then
      download_component frpc
      [[ $(version_action "$(./frpc -v | awk 'NR==1 {print $1}')" "$FRP_VERSION") = same ]] || die 'Версия скачанного FRP не совпала'
      ./frpc verify -c "$D/frpc.toml" >/dev/null 2>&1 || die 'Новый FRP не принял существующий конфиг'
      cp -a "$D/frpc" "$backup/frpc"
      cp -a "$D/frpc" "$stage/next-frpc"; cat "$stage/frpc" > "$stage/next-frpc"
    fi
    if [[ $a_caddy = upgrade ]]; then
      download_component caddy
      [[ $(version_action "$(./caddy version | awk 'NR==1 {print $1}')" "$CADDY_VERSION") = same ]] || die 'Версия скачанного Caddy не совпала'
      HOME="$D" XDG_DATA_HOME="$D/data" XDG_CONFIG_HOME="$D/config" ./caddy validate --config "$D/Caddyfile" --adapter caddyfile >/dev/null 2>&1 || die 'Новый Caddy не принял существующий конфиг'
      cp -a "$D/caddy" "$backup/caddy"
      cp -a "$D/caddy" "$stage/next-caddy"; cat "$stage/caddy" > "$stage/next-caddy"
    fi
    if [[ $a_telemt = upgrade ]]; then
      cp -a -- "$P" "$backup/managed.toml"
      download_component telemt
      [[ $(version_action "$(./telemt --version | awk 'NR==1 {print $NF}')" "$TELEMT_VERSION") = same ]] || die 'Версия скачанного Telemt не совпала'
      cp -a "$TELEMT_DIR/telemt" "$backup/telemt"
      [[ ! -e "$TELEMT_DIR/.afrp-next-telemt-$" ]] || die 'Временный файл уже существует'
      cp -a "$TELEMT_DIR/telemt" "$TELEMT_DIR/.afrp-next-telemt-$"; cat "$stage/telemt" > "$TELEMT_DIR/.afrp-next-telemt-$"
    fi
    [[ $(sha256sum "$D/frpc.toml" "$D/Caddyfile") = "$before" ]] || die 'Настройки изменились параллельно'
    systemctl is-active --quiet "$RENEW" && die 'Идёт продление сертификата, повторите позже'
    if [[ $a_frp = upgrade ]]; then changed_frp=1; mv -f "$stage/next-frpc" "$D/frpc"; systemctl restart "$FRP"; fi
    if [[ $a_caddy = upgrade ]]; then changed_caddy=1; mv -f "$stage/next-caddy" "$D/caddy"; systemctl restart "$CADDY"; fi
    if [[ $a_telemt = upgrade ]]; then changed_telemt=1; mv -f "$TELEMT_DIR/.afrp-next-telemt-$" "$TELEMT_DIR/telemt"; systemctl restart "$TELEMT"; fi
    health "$h" || die 'Внешняя проверка после обновления не прошла'
    api_check || die 'Проверка API после обновления не прошла'
    [[ $(sha256sum "$D/frpc.toml" "$D/Caddyfile") = "$before" ]] || die 'Настройки изменились параллельно'
    completed=1
    echo 'Обновление успешно. Домен, Client Secret, сертификат и конфигурация не заменялись.'
  )
}
list_users(){
  [[ $EUID = 0 && -f $P ]] || die 'Требуется root и существующий WEB-конфиг'
  python3 - "$P" <<'PY'
import sys,tomllib
with open(sys.argv[1],"rb") as f: c=tomllib.load(f)
v=c["web"]["vhosts"]
assert len(v)==1 and not v[0].get("base_path"), "Нужен один корневой WEB-vhost"
users=c["access"]["users"]
for p in v[0]["profiles"]:
    print(f'{p["user"]}\t{p["secret_mode"]}\t'+("ключ сохранён" if p["user"] in users else "ключ отсутствует"))
print("WEB-профилей:",len(v[0]["profiles"]))
PY
}
add_user_config(){
  python3 - "$1" "$2" "$3" <<'PY'
import copy,os,re,secrets,stat,sys,tempfile,tomllib
from pathlib import Path
p,backup=map(Path,sys.argv[1:3])
name=sys.argv[3]
assert re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,62}",name), "Недопустимое имя"
assert p.is_file() and not p.is_symlink(), "Нужен обычный файл конфигурации"
original=(backup/"managed.toml").read_bytes()
assert p.read_bytes()==original, "Конфигурация изменилась после создания резерва"
s=original.decode("utf-8")
before=tomllib.loads(s)
assert before.get("server",{}).get("api",{}).get("enabled") is False, "Управление через файл разрешено только при явно отключённом API"
v=before["web"]["vhosts"]
assert len(v)==1 and v[0].get("host") and not v[0].get("base_path"), "Поддерживается один корневой WEB-vhost"
users=before["access"]["users"]
assert isinstance(users,dict) and isinstance(v[0]["profiles"],list), "Неожиданная структура WEB"
assert name not in users and all(x["user"]!=name for x in v[0]["profiles"]), "Пользователь уже существует"
secret=secrets.token_hex(16)
while secret in users.values(): secret=secrets.token_hex(16)
matches=list(re.finditer(r"(?m)^[ \t]*\[access\.users\][ \t]*(?:#[^\r\n]*)?(\r?\n)",s))
assert len(matches)==1, "Не найдена единственная секция [access.users]"
m=matches[0]; nl=m.group(1)
new=s[:m.end()]+f'{name} = "{secret}"'+nl+s[m.end():]
new+=nl+nl.join(["[[web.vhosts.profiles]]",f'user = "{name}"','secret_mode = "dd"',""])
expected = copy.deepcopy(before)
expected["access"]["users"][name]=secret
expected["web"]["vhosts"][0]["profiles"].append({"user":name,"secret_mode":"dd"})
assert tomllib.loads(new)==expected, "Изменились неожиданные параметры"
updated=new.encode("utf-8")
# Store exact intended bytes privately, allowing guarded rollback.
after=backup/"managed.after.toml"
with after.open("xb") as f: f.write(updated)
after.chmod(0o600)
st=p.stat(); fd,tmp=tempfile.mkstemp(prefix=".afrp-user-",dir=p.parent)
try:
    with os.fdopen(fd,"wb") as f:
        f.write(updated); f.flush(); os.fsync(f.fileno())
        os.fchown(f.fileno(),st.st_uid,st.st_gid)
        os.fchmod(f.fileno(),stat.S_IMODE(st.st_mode))
    assert p.read_bytes()==original, "Параллельное изменение, запись отменена"
    os.replace(tmp,p)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
print("Профиль создан; существующие ключи и параметры WEB сохранены.")
PY
}
add_user_existing(){
  (
    [[ $EUID = 0 && -f $P && ! -L $P ]] || die 'Требуется root и существующий WEB-конфиг'
    local_name=${1:-}
    [[ $local_name =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,62}$ ]] || die 'Укажите уникальное имя: --add-user user001'
    exec 9>/run/lock/telemt-afrp-install.lock
    flock -n 9 || die 'Уже выполняется установка, обновление или изменение профиля'
    h=$(python3 - "$P" "$local_name" <<'PY'
import sys,tomllib
with open(sys.argv[1],"rb") as f: c=tomllib.load(f)
assert c.get("server",{}).get("api",{}).get("enabled") is False, "При включённом API используйте действующий способ управления через API"
v=c["web"]["vhosts"]
assert len(v)==1 and not v[0].get("base_path") and v[0].get("host")
assert sys.argv[2] not in c["access"]["users"] and all(p["user"]!=sys.argv[2] for p in v[0]["profiles"]), "Пользователь уже существует"
print(v[0]["host"])
PY
)
    health "$h" 3 || die 'Исходная проверка не прошла; ничего не изменено'
    backup=$(mktemp -d /root/telemt-web-user-before.XXXXXX)
    cp -a -- "$P" "$backup/managed.toml"
    complete=0
    user_cleanup(){
      rc=$?; trap - EXIT; set +e
      if [[ $complete = 0 && -f $backup/managed.after.toml ]] && ! cmp -s "$P" "$backup/managed.toml"; then
        if cmp -s "$P" "$backup/managed.after.toml"; then
          tmp=$(mktemp "$(dirname "$P")/.afrp-user-restore.XXXXXX")
          if cp -a -- "$backup/managed.toml" "$tmp" && mv -f -- "$tmp" "$P" && systemctl restart "$TELEMT" && health "$h" 15; then echo 'Исходная конфигурация восстановлена.'
          else echo "ВНИМАНИЕ: откат требует ручной проверки. Резерв: $backup" >&2; rc=1; fi
        else
          echo "ВНИМАНИЕ: конфигурация изменилась параллельно; автоматический откат не выполнен. Резерв: $backup" >&2; rc=1
        fi
      fi
      echo "Резерв: $backup"
      exit "$rc"
    }
    trap user_cleanup EXIT
    add_user_config "$P" "$backup" "$local_name"
    systemctl restart "$TELEMT"
    health "$h" || die 'Новый профиль не прошёл проверку'
    complete=1
    echo 'Персональная ссылка (не публикуйте):'
    print_link "$local_name"
  )
}
case "${1:-}" in
  --help|-h) echo 'sudo bash install-afrp-web.sh  |  sudo bash install-afrp-web.sh --check  |  sudo bash install-afrp-web.sh --update  |  sudo bash install-afrp-web.sh --link [username]  |  sudo bash install-afrp-web.sh --list-users  |  sudo bash install-afrp-web.sh --add-user USER  |  sudo bash install-afrp-web.sh --api-check'; exit 0 ;;
  --check) check; exit ;;
  --update) update_existing; exit ;;
  --link) print_link "${2:-web-user}"; exit ;;
  --list-users) list_users; exit ;;
  --api-check) api_check; exit ;;
  --add-user) add_user_existing "${2:-}"; exit ;;
  '') ;;
  *) die 'Неизвестный параметр' ;;
esac
[[ $EUID = 0 ]] || die 'Запусти от root'
[[ -t 0 ]] || die 'Нужен интерактивный SSH-терминал'
[[ $(uname -m) = x86_64 ]] || die 'Поддерживается x86_64'
[[ ! -e $D ]] || die "$D уже существует. Не переустанавливайте работающий сервер; используйте --check или --update."
missing=0
for cmd in python3 curl openssl certbot tar sha256sum getent ss runuser flock useradd; do command -v "$cmd" >/dev/null || missing=1; done
if [[ $missing = 1 ]]; then
  command -v apt-get >/dev/null || die 'Автоустановка зависимостей поддерживается на Ubuntu/Debian'
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y curl openssl certbot python3 ca-certificates iproute2 util-linux tar passwd
fi
python3 -c 'import tomllib' || die 'Требуется Python 3.11+'
for cmd in python3 systemctl journalctl systemd-analyze curl openssl certbot tar sha256sum getent ss runuser flock useradd; do command -v "$cmd" >/dev/null || die "Отсутствует $cmd"; done
for s in "$FRP" "$CADDY" "$RENEW" "$TIMER"; do
  [[ ! -e /etc/systemd/system/$s ]] || die "Уже существует $s"
  [[ $(systemctl show "$s" -p LoadState --value 2>/dev/null || true) != loaded ]] || die "Уже загружен $s"
done
fresh=0
if [[ -x $TELEMT_DIR/telemt && -f $P ]]; then
  systemctl is-active --quiet "$TELEMT" || die 'Существующий Telemt не активен'
elif [[ ! -e $TELEMT_DIR && ! -e $STATE && ! -e $SITE && ! -e /etc/systemd/system/$TELEMT ]] &&
  [[ $(systemctl show "$TELEMT" -p LoadState --value 2>/dev/null || true) != loaded ]] &&
  [[ $(systemctl show telemt.service -p LoadState --value 2>/dev/null || true) != loaded ]] &&
  ! getent passwd telemt-web >/dev/null && ! getent group telemt-web >/dev/null; then
  fresh=1
  [[ -d $SITE_SOURCE && ! -L $SITE_SOURCE && -d $SITE_SOURCE/assets && ! -L $SITE_SOURCE/assets ]] || die 'Перенесите каталог site рядом с установщиком'
  for file in index.html assets/hero.webp assets/treatment.webp; do
    [[ -s $SITE_SOURCE/$file && -f $SITE_SOURCE/$file && ! -L $SITE_SOURCE/$file ]] || die "Отсутствует обычный файл сайта: $file"
  done
  port_free 18080
else
  die 'Обнаружена неполная или другая установка Telemt; ничего не перезаписываем'
fi
for p in 28080 28443; do port_free "$p"; done
exec 9>/run/lock/telemt-afrp-install.lock
flock -n 9 || die 'Установщик уже работает'
OLD=; OLD_ADDR=
if [[ $fresh = 0 ]]; then
# Only one explicitly configured WEB vhost is supported.
readarray -t current < <(python3 - "$P" <<'PY'
import sys,tomllib
from pathlib import Path
p=Path(sys.argv[1])
c=tomllib.loads(p.read_text()); rows=c['web']['vhosts']
assert len(rows)==1 and rows[0].get('host') and not rows[0].get('base_path')
assert any(x.get('ip')=='127.0.0.1' and x.get('port')==18080 and x.get('transport')=='web' for x in c['server']['listeners'])
print(rows[0]['host']); print(rows[0]['public_addr'])
PY
)
[[ ${#current[@]} = 2 ]] || die 'Структура Telemt WEB отличается от ожидаемой'
OLD=${current[0]}; OLD_ADDR=${current[1]}
echo "Текущий WEB: $OLD ($OLD_ADDR)"
else
  echo "Будет установлена новая служба Telemt WEB с локальным сайтом"
fi
echo 'Узлы AFRP: 1=Лос-Анджелес usc, 2=Лос-Анджелес us, 3=Сан-Хосе uss, 4=Гонконг hk, 5=Гонконг hk1, 6=Гонконг hk3'
read -r -p 'Номер узла [1]: ' pick
case "${pick:-1}" in 1) node=usc;; 2) node=us;; 3) node=uss;; 4) node=hk;; 5) node=hk1;; 6) node=hk3;; *) die 'Неверный номер';; esac
SERVER="$node.afrp.net"; ZONE="$node.frps.uk"
default="web-$(date +%s)"
[[ $OLD != *."$ZONE" ]] || default=${OLD%."$ZONE"}
read -r -p "Префикс домена [$default]: " sub
sub=${sub:-$default}
[[ $sub =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die 'Префикс: строчные латинские буквы, цифры и дефис'
HOST="$sub.$ZONE"
mapfile -t ips < <(getent ahostsv4 "$HOST" | awk '{print $1}' | sort -u)
mapfile -t nodes < <(getent ahostsv4 "$SERVER" | awk '{print $1}' | sort -u)
[[ ${#ips[@]} = 1 && ${#nodes[@]} = 1 && ${ips[0]} = "${nodes[0]}" ]] || die 'DNS домена и узла не совпадают или имеют несколько IP'
IP=${ips[0]}
read -r -p 'AFRP Client ID (имя пользователя): ' USER_ID
read -r -s -p 'AFRP Client Secret (ввод скрыт): ' SECRET; echo
[[ $USER_ID =~ ^[A-Za-z0-9_.-]+$ && $SECRET =~ ^[A-Za-z0-9_-]+$ ]] || die 'Неверный формат учётных данных'
ENABLE_API=false
if [[ $fresh = 1 ]]; then
  read -r -p 'Включить API управления пользователями (localhost:19091)? [y/N]: ' api_answer
  case "${api_answer,,}" in
    y|yes|да|д) ENABLE_API=true;;
    n|no|нет|н|"") ;;
    *) die 'Ответьте y или n';;
  esac
  if [[ $ENABLE_API = true ]]; then
    port_free 19091
    echo 'API будет доступен только на 127.0.0.1:19091 с отдельной авторизацией.'
  else echo 'API выключен; доступны локальные команды управления.'; fi
fi
echo "Будет установлен $HOST -> $IP:443."
if [[ $fresh = 0 ]]; then echo "Старые WEB-ссылки сменят адрес, ключи сохранятся."; fi
echo 'Другие службы не изменяются. Telemt WEB будет запущен или кратко перезапущен.'
read -r -p 'Продолжить? Введи YES: ' answer
[[ $answer = YES ]] || exit 0
backup=$(mktemp -d /root/telemt-afrp-install-before.XXXXXX)
chmod 700 "$backup"
created=0; modified=0; success=0
fresh_user_created=0; fresh_bin_created=0; fresh_state_created=0; fresh_site_created=0; fresh_unit_created=0
restore_file(){
  local target=$1 original=$2 temp
  temp=$(mktemp "$(dirname "$target")/.afrp-restore.XXXXXX")
  cp -a -- "$original" "$temp" && mv -f -- "$temp" "$target"
}
cleanup(){
  local rc=$?
  trap - EXIT
  if [[ $success = 1 ]]; then return 0; fi
  set +e
  echo 'Установка не завершена. Выполняется откат.'
  if [[ $modified = 1 ]]; then
    restore_file "$P" "$backup/managed.toml"
    systemctl restart telemt-web.service
  fi
  if [[ $fresh_unit_created = 1 ]]; then systemctl disable --now "$TELEMT" 2>/dev/null; rm -f -- "/etc/systemd/system/$TELEMT"; fi
  if [[ $fresh_bin_created = 1 && $TELEMT_DIR = /opt/telemt-web ]]; then rm -rf -- "$TELEMT_DIR"; fi
  if [[ $fresh_state_created = 1 && $STATE = /var/lib/telemt-web ]]; then rm -rf -- "$STATE"; fi
  if [[ $fresh_site_created = 1 && $SITE = /srv/telemt-web ]]; then rm -rf -- "$SITE"; fi
  if [[ $fresh_user_created = 1 ]]; then userdel telemt-web; fi
  if [[ $created = 1 ]]; then
    systemctl disable --now "$TIMER" "$FRP" "$CADDY" 2>/dev/null
    systemctl stop "$RENEW" 2>/dev/null
    for s in "$FRP" "$CADDY" "$RENEW" "$TIMER"; do rm -f -- "/etc/systemd/system/$s"; done
    # D was absent before this run. Remove only the new private installer directory.
    [[ $D = /var/lib/telemt-afrp ]] && rm -rf -- "$D"
    systemctl daemon-reload
  fi
  echo "Резерв: $backup"
  exit "$rc"
}
trap cleanup EXIT
mkdir -m 700 "$D"; created=1
cd "$D"; mkdir -m 700 data config cert-work cert-logs
download_component frpc
download_component caddy
chmod 700 frpc caddy
cat >frpc.toml <<EOF
serverAddr = "$SERVER"
serverPort = 7000
user = "$USER_ID"
auth.method = "oidc"
auth.oidc.clientID = "$USER_ID"
auth.oidc.clientSecret = "$SECRET"
auth.oidc.tokenEndpointURL = "https://oidc.afrp.net/oidc/token.php"
auth.oidc.audience = "afrp.net"
auth.oidc.scope = "afrp"
[[proxies]]
name = "$sub-http"
type = "http"
localIP = "127.0.0.1"
localPort = 28080
subdomain = "$sub"
[[proxies]]
name = "$sub-https"
type = "https"
localIP = "127.0.0.1"
localPort = 28443
subdomain = "$sub"
EOF
unset SECRET
cat >/etc/systemd/system/"$FRP" <<EOF
[Unit]
Description=AFRP tunnel for Telegram WEB
Wants=network-online.target
After=network-online.target
[Service]
WorkingDirectory=$D
Environment=HOME=$D
ExecStart=$D/frpc -c $D/frpc.toml
Restart=always
RestartSec=5
UMask=0077
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl start "$FRP"
ready=0
for i in $(seq 1 45); do
  invocation=$(systemctl show "$FRP" -p InvocationID --value)
  if [[ -n $invocation ]] && [[ $(journalctl "_SYSTEMD_INVOCATION_ID=$invocation" -o cat --no-pager | grep -c 'start proxy success' || true) -ge 2 ]]; then ready=1; break; fi
  sleep 1
done
[[ $ready = 1 ]] || die 'AFRP не подтвердил оба маршрута (проверь journalctl)'
# First test HTTP-01 with the staging CA, then obtain the trusted certificate.
timeout 150 certbot certonly --standalone --staging -n --agree-tos --register-unsafely-without-email --preferred-challenges http-01 --http-01-address 127.0.0.1 --http-01-port 28080 --config-dir "$D/staging-config" --work-dir "$D/staging-work" --logs-dir "$D/staging-logs" -d "$HOST"
timeout 150 certbot certonly --standalone --server https://acme-v02.api.letsencrypt.org/directory -n --agree-tos --register-unsafely-without-email --preferred-challenges http-01 --http-01-address 127.0.0.1 --http-01-port 28080 --config-dir "$D/cert-config" --work-dir "$D/cert-work" --logs-dir "$D/cert-logs" -d "$HOST"
if [[ $fresh = 1 ]]; then fresh_telemt; fi
cat >Caddyfile <<EOF
{
 admin off
 auto_https disable_redirects
 servers {
  protocols h1 h2
 }
}
https://$HOST:28443 {
 bind 127.0.0.1
 tls $D/cert-config/live/$HOST/fullchain.pem $D/cert-config/live/$HOST/privkey.pem
 reverse_proxy 127.0.0.1:18080 {
  header_up X-Forwarded-For {remote_host}
  flush_interval -1
  stream_close_delay 5m
 }
}
EOF
cat >/etc/systemd/system/"$CADDY" <<EOF
[Unit]
Description=Separate TLS frontend for AFRP WEB
After=network-online.target
[Service]
WorkingDirectory=$D
Environment=HOME=$D XDG_DATA_HOME=$D/data XDG_CONFIG_HOME=$D/config
ExecStart=$D/caddy run --config $D/Caddyfile --adapter caddyfile
Restart=always
RestartSec=5
UMask=0077
[Install]
WantedBy=multi-user.target
EOF
HOME="$D" XDG_DATA_HOME="$D/data" XDG_CONFIG_HOME="$D/config" ./caddy validate --config Caddyfile --adapter caddyfile
systemctl daemon-reload
systemctl start "$CADDY"
ready=0
for i in $(seq 1 30); do
  if code=$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 5 -o /dev/null -w '%{http_code}' "https://$HOST/" 2>/dev/null) && [[ $code = 200 || $code = 404 ]]; then ready=1; break; fi
  sleep 1
done
[[ $ready = 1 ]] || die 'Внешний TLS не подтвердился'
if [[ $fresh = 0 ]]; then
# Preserve the existing WEB config and keys. No unrelated applications are modified.
cp -a -- "$P" "$backup/managed.toml"
modified=1
python3 - "$P" "$OLD" "$OLD_ADDR" "$HOST" "$IP" <<'PY'
import copy,os,re,shutil,stat,sys,tempfile,tomllib
from pathlib import Path
p=Path(sys.argv[1]); old,old_addr,host,ip=sys.argv[2:]
s=p.read_text(); before=tomllib.loads(s); expected=copy.deepcopy(before)
v=expected['web']['vhosts']; assert len(v)==1 and v[0]['host']==old and v[0]['public_addr']==old_addr
v[0]['host']=host; v[0]['public_addr']=ip+':443'
for key,oldval,newval in [('host',old,host),('public_addr',old_addr,ip+':443')]:
    pattern=rf'(?m)^([ \t]*{key}[ \t]*=[ \t]*["\']){re.escape(oldval)}(["\'])'
    s,n=re.subn(pattern,lambda m:m[1]+newval+m[2],s)
    assert n==1, key
assert tomllib.loads(s)==expected
st=p.stat(); fd,tmp=tempfile.mkstemp(prefix='.afrp-',dir=p.parent); os.close(fd)
try:
    shutil.copy2(p,tmp); Path(tmp).write_text(s); os.chown(tmp,st.st_uid,st.st_gid); os.chmod(tmp,stat.S_IMODE(st.st_mode))
    os.replace(tmp,p)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
print('Профили:',len(v[0]['profiles']),'Ключи:',len(expected['access']['users']),'сохранены')
PY
u=$(systemctl show telemt-web.service -p User --value)
[[ -z $u ]] || runuser -u "$u" -- test -r "$P"
systemctl restart telemt-web.service
fi
ready=0
for i in $(seq 1 50); do
  if [[ $(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' -H "Host: $HOST" http://127.0.0.1:18080/ 2>/dev/null || true) = 200 ]] && [[ $(curl -sS --noproxy '*' --max-time 5 -o /dev/null -w '%{http_code}' "https://$HOST/" 2>/dev/null || true) = 200 ]]; then ready=1; break; fi
  sleep 1
done
[[ $ready = 1 ]] || die 'Новый WEB не прошёл проверку'
# Verify renewal in the same dedicated production certbot configuration.
timeout 150 certbot renew --dry-run --cert-name "$HOST" --config-dir "$D/cert-config" --work-dir "$D/cert-work" --logs-dir "$D/cert-logs" --http-01-address 127.0.0.1 --http-01-port 28080 -n --agree-tos --register-unsafely-without-email
cat >/etc/systemd/system/"$RENEW" <<EOF
[Unit]
Description=Renew dedicated AFRP WEB TLS certificate
Requires=$FRP
After=network-online.target $FRP
[Service]
Type=oneshot
ExecStart=/usr/bin/certbot renew --quiet --non-interactive --cert-name $HOST --config-dir $D/cert-config --work-dir $D/cert-work --logs-dir $D/cert-logs --http-01-address 127.0.0.1 --http-01-port 28080 --deploy-hook "/bin/systemctl restart $CADDY"
UMask=0077
EOF
cat >/etc/systemd/system/"$TIMER" <<'EOF'
[Unit]
Description=Daily AFRP WEB certificate renewal check
[Timer]
OnCalendar=*-*-* 04:15:00
RandomizedDelaySec=15min
Persistent=true
[Install]
WantedBy=timers.target
EOF
systemd-analyze verify /etc/systemd/system/"$FRP" /etc/systemd/system/"$CADDY" /etc/systemd/system/"$RENEW" /etc/systemd/system/"$TIMER"
systemctl daemon-reload
systemctl enable "$FRP" "$CADDY"
if [[ $fresh = 1 ]]; then systemctl enable "$TELEMT"; fi
systemctl enable --now "$TIMER"
check
success=1
echo "Готово. Резерв: $backup"
echo "WEB: https://$HOST/"
echo 'Проверьте фактическое подключение клиента Telegram через WEB.'
if [[ $fresh = 1 ]]; then echo 'Персональная ссылка (не публикуйте):'; print_link web-user; fi
