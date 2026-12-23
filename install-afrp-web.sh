#!/usr/bin/env bash
# Install or update AFRP + Caddy on a VPS with an existing Telemt WEB service.
# Test in a disposable copy before production use. Only the AFRP frontend is managed.
set -Eeuo pipefail
umask 077
D=/var/lib/telemt-afrp
P=/var/lib/telemt-web/managed.toml
FRP=telemt-afrp-frpc.service
CADDY=telemt-afrp-caddy.service
RENEW=telemt-afrp-renew.service
TIMER=telemt-afrp-renew.timer
FRP_VERSION=0.72.0
CADDY_VERSION=2.11.9
die(){ printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
check(){
  for s in telemt-web.service "$FRP" "$CADDY" "$TIMER"; do
    printf '%s: %s / %s\n' "$s" "$(systemctl is-active "$s" 2>/dev/null || true)" "$(systemctl is-enabled "$s" 2>/dev/null || true)"
  done
  local h
  h=$(python3 - "$P" <<'PY'
import sys,tomllib
with open(sys.argv[1],'rb') as f: c=tomllib.load(f)
v=c['web']['vhosts']; assert len(v)==1
print(v[0]['host'])
PY
  )
  printf 'WEB домен: %s\n' "$h"
  getent ahostsv4 "$h" | awk '{print $1}' | sort -u
  local code
  code=$(curl -fsS --noproxy '*' --connect-timeout 5 --max-time 15 -o /dev/null -w '%{http_code}' "https://$h/")
  printf 'HTTPS=%s\n' "$code"
  [[ $code = 200 ]] || die "Неожиданный внешний HTTP-статус $code"
  systemctl list-timers "$TIMER" --no-pager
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
# Explicit update mode: no credential prompts, no config writes, no Telemt restart.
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
       [[ $(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' -H "Host: $h" http://127.0.0.1:18080/ 2>/dev/null || true) = 200 ]] &&
       [[ $(curl -sS --noproxy '*' --connect-timeout 4 --max-time 6 -o /dev/null -w '%{http_code}' "https://$h/" 2>/dev/null || true) = 200 ]]; then return 0; fi
    sleep 1
  done
  return 1
}
update_existing(){
  (
    [[ $EUID = 0 && $(uname -m) = x86_64 ]] || die 'Требуется root на Linux x86_64'
    for cmd in python3 systemctl curl tar sha256sum sort flock mktemp; do command -v "$cmd" >/dev/null || die "Отсутствует $cmd"; done
    [[ -d $D && ! -L $D && -f $P ]] || die 'Управляемая установка AFRP не найдена'
    for f in frpc caddy frpc.toml Caddyfile; do [[ -f $D/$f && ! -L $D/$f ]] || die "Отсутствует обычный файл $f"; done
    for svc in telemt-web.service "$FRP" "$CADDY" "$TIMER"; do systemctl is-active --quiet "$svc" || die "$svc не активна — сначала устраните ошибку"; done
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
    health "$h" 3 || die 'Исходная проверка не прошла; обновление отменено'
    vfrp=$("$D/frpc" -v | awk 'NR==1 {print $1}')
    vcaddy=$("$D/caddy" version | awk 'NR==1 {print $1}')
    a_frp=$(version_action "$vfrp" "$FRP_VERSION")
    a_caddy=$(version_action "$vcaddy" "$CADDY_VERSION")
    printf 'FRP: %s → %s (%s)\nCaddy: %s → %s (%s)\n' "$vfrp" "$FRP_VERSION" "$a_frp" "$vcaddy" "$CADDY_VERSION" "$a_caddy"
    if [[ $a_frp != upgrade && $a_caddy != upgrade ]]; then
      echo 'Более новых проверенных версий в этом выпуске установщика нет. Настройки не изменены.'
      exit 0
    fi
    stage=$(mktemp -d "$D/.update.XXXXXX")
    backup=$(mktemp -d /root/telemt-afrp-update-before.XXXXXX)
    changed_frp=0; changed_caddy=0; completed=0
    update_cleanup(){
      rc=$?; trap - EXIT; set +e
      if [[ $completed = 0 ]]; then
        echo 'Обновление не завершено. Возвращаем изменённые бинарники.'
        failed=0
        if [[ $changed_frp = 1 ]]; then cp -a "$backup/frpc" "$stage/restore-frpc" && mv -f "$stage/restore-frpc" "$D/frpc" && systemctl restart "$FRP" || failed=1; fi
        if [[ $changed_caddy = 1 ]]; then cp -a "$backup/caddy" "$stage/restore-caddy" && mv -f "$stage/restore-caddy" "$D/caddy" && systemctl restart "$CADDY" || failed=1; fi
        if [[ $changed_frp = 1 || $changed_caddy = 1 ]]; then health "$h" 15 || failed=1; fi
        if [[ $failed = 1 ]]; then echo "ВНИМАНИЕ: откат требует ручной проверки. Резерв: $backup" >&2; rc=1; fi
      fi
      [[ $stage = "$D"/.update.* ]] && rm -rf -- "$stage"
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
    [[ $(sha256sum "$D/frpc.toml" "$D/Caddyfile") = "$before" ]] || die 'Настройки изменились параллельно'
    systemctl is-active --quiet "$RENEW" && die 'Идёт продление сертификата, повторите позже'
    if [[ $a_frp = upgrade ]]; then changed_frp=1; mv -f "$stage/next-frpc" "$D/frpc"; systemctl restart "$FRP"; fi
    if [[ $a_caddy = upgrade ]]; then changed_caddy=1; mv -f "$stage/next-caddy" "$D/caddy"; systemctl restart "$CADDY"; fi
    health "$h" || die 'Внешняя проверка после обновления не прошла'
    [[ $(sha256sum "$D/frpc.toml" "$D/Caddyfile") = "$before" ]] || die 'Настройки изменились параллельно'
    completed=1
    echo 'Обновление успешно. Домен, Client Secret, сертификат и конфигурация не заменялись.'
  )
}
case "${1:-}" in
  --help|-h) echo 'sudo bash install-afrp-web.sh  |  sudo bash install-afrp-web.sh --check  |  sudo bash install-afrp-web.sh --update'; exit 0 ;;
  --check) check; exit ;;
  --update) update_existing; exit ;;
  '') ;;
  *) die 'Неизвестный параметр' ;;
esac
[[ $EUID = 0 ]] || die 'Запусти от root'
[[ -t 0 ]] || die 'Нужен интерактивный SSH-терминал'
[[ $(uname -m) = x86_64 ]] || die 'Поддерживается x86_64'
for cmd in python3 systemctl journalctl systemd-analyze curl openssl certbot tar sha256sum getent ss runuser flock; do command -v "$cmd" >/dev/null || die "Отсутствует $cmd"; done
[[ -x /opt/telemt-web/telemt && -f $P ]] || die 'Сначала установите и настройте Telemt WEB в указанных путях'
[[ ! -e $D ]] || die "$D уже существует. Не переустанавливайте работающий сервер; используйте --check или --update."
for s in "$FRP" "$CADDY" "$RENEW" "$TIMER"; do
  [[ ! -e /etc/systemd/system/$s ]] || die "Уже существует $s"
  [[ $(systemctl show "$s" -p LoadState --value 2>/dev/null || true) != loaded ]] || die "Уже загружен $s"
done
systemctl is-active --quiet telemt-web.service || die 'telemt-web.service не активна'
for p in 28080 28443; do
  [[ -z $(ss -Hltn "sport = :$p") ]] || die "Порт $p занят"
done
exec 9>/run/lock/telemt-afrp-install.lock
flock -n 9 || die 'Установщик уже работает'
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
echo "Будет установлен $HOST -> $IP:443. Старые WEB-ссылки сменят адрес, ключи сохранятся."
echo 'Другие службы не изменяются. В конце кратко перезапустится Telemt WEB.'
read -r -p 'Продолжить? Введи YES: ' answer
[[ $answer = YES ]] || exit 0
backup=$(mktemp -d /root/telemt-afrp-install-before.XXXXXX)
chmod 700 "$backup"
created=0; modified=0; success=0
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
systemctl enable --now "$TIMER"
check
success=1
echo "Готово. Резерв: $backup"
echo "WEB: https://$HOST/"
echo 'Проверьте фактическое подключение клиента Telegram через WEB.'
