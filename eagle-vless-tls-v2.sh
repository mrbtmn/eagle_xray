#!/bin/bash
# ==============================================================================
# Copyright (c) 2026 Arash. All rights reserved.
# Licensed under the MIT License for educational, experimental, and development use.
# Forks, modifications, and development derivatives are permitted with attribution.
# Eagle VLESS + TLS Installer & Manager
# ==============================================================================
set -uo pipefail
umask 022

NGINX_VER=nginx-1.30.9
NGINX_SHA=ac9d2bdee6da1f98e12eedf25775048dab2ca2253a4979f54f0402eaaf414039
OPENSSL_VER=openssl-3.5.10
OPENSSL_SHA=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
ACME_VER=3.1.8
ACME_SHA=86aaff8ad8b4fd1c93a3fd376d2f7a90640d904fd84ccb28fdb60bdd72a1a3a7
XRAY_INSTALL_REF=9d3ad49a3294d4c1d042f1fb6a16360b4d1befd1
XRAY_INSTALL_SHA=91fd40e9b6f222b5819f3ba91f0bfb4bb8c4d425a7c0ffe9d8b155d25ed79609

NGINX_PREFIX=${NGINX_PREFIX:-/usr/local/nginx}
NGINX_SERVICE=/etc/systemd/system/nginx.service
XRAY_CONFIG=${XRAY_CONFIG:-/usr/local/etc/xray/config.json}
XRAY_BIN=${XRAY_BIN:-/usr/local/bin/xray}
STATE_DIR=${STATE_DIR:-/usr/local/etc/eagle-vless}
STATE_FILE=$STATE_DIR/state.env
ACME=${ACME:-/root/.acme.sh/acme.sh}
WEB_USER=eagleweb
PORTS=(2053 2096 8443 2087)
HEROES=(Batman Superman WonderWoman Flash Aquaman Cyborg GreenLantern GreenArrow Batgirl Supergirl Nightwing Robin Shazam Zatanna Hawkman Hawkgirl IronMan Thor Hulk BlackWidow Hawkeye CaptainAmerica SpiderMan BlackPanther DoctorStrange AntMan Wasp Vision ScarletWitch Falcon Wolverine Storm Cyclops Phoenix Gambit Rogue Nightcrawler Colossus Daredevil LukeCage IronFist MoonKnight SheHulk CaptainMarvel StarLord Gamora Groot Rocket SilverSurfer Blade)
PANEL_PORT=2083
FPS=(chrome firefox safari null)

UUID="" FINGERPRINT=chrome SUB_TOKEN="" WS_PATH="" ALT_ADDR="" COUNTRY="" NAME_SEED=""
DOMAINS=()

# ---------- terminal helpers ----------
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  B=$'\e[1m' D=$'\e[2m' A=$'\e[38;5;214m' G=$'\e[32m' R=$'\e[31m' N=$'\e[0m'
else B="" D="" A="" G="" R="" N=""; fi
say()  { printf '%s›%s %s\n' "$A" "$N" "$*"; }
ok()   { printf '%s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s!%s %s\n' "$A" "$N" "$*"; }
err()  { printf '%s✗%s %s\n' "$R" "$N" "$*" >&2; }
confirm() { local a; read -rp "$1 [y/N] " a; [[ ${a,,} == y ]]; }
head_() { printf '\n%s%s%s\n' "$B" "$1" "$N"; }

# ---------- validation and state ----------
valid_domain() { [[ $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }
valid_addr() { valid_domain "$1" || [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || $1 =~ ^\[[0-9A-Fa-f:]+\]$ ]]; }
has_ipv6() { [[ -s /proc/net/if_inet6 ]]; }

# The state file is parsed, never executed.
state_get() { sed -n "s/^$1=\"\([^\"]*\)\"\$/\1/p" "$STATE_FILE" 2>/dev/null | head -n1; }

load_state() {
  local d list
  UUID=$(state_get UUID); FINGERPRINT=$(state_get FINGERPRINT); SUB_TOKEN=$(state_get SUB_TOKEN)
  WS_PATH=$(state_get WS_PATH); ALT_ADDR=$(state_get ALT_ADDR)
  COUNTRY=$(state_get COUNTRY); NAME_SEED=$(state_get NAME_SEED)
  [[ $COUNTRY =~ ^[A-Z]{2}$ ]] || COUNTRY=""
  [[ $NAME_SEED =~ ^[0-9a-f]{16}$ ]] || NAME_SEED=$(openssl rand -hex 8)
  DOMAINS=()
  IFS=, read -r -a list <<< "$(state_get DOMAINS_CSV)"
  for d in ${list[@]+"${list[@]}"}; do valid_domain "$d" && DOMAINS+=("$d"); done
  [[ $UUID =~ ^[0-9a-fA-F-]{36}$ ]] || UUID=$(cat /proc/sys/kernel/random/uuid)
  [[ $FINGERPRINT =~ ^(chrome|firefox|safari|null)$ ]] || FINGERPRINT=chrome
  # Older installs reused the subscription token as the WebSocket path: rotate both.
  [[ $WS_PATH =~ ^[0-9a-f]{16,64}$ ]] || { WS_PATH=$(openssl rand -hex 12); SUB_TOKEN=""; }
  [[ $SUB_TOKEN =~ ^[0-9a-f]{32}$ ]] || SUB_TOKEN=$(openssl rand -hex 16)
  [[ -z $ALT_ADDR ]] || valid_addr "$ALT_ADDR" || ALT_ADDR=""
}

save_state() {
  mkdir -p "$STATE_DIR"
  local IFS=,
  ( umask 077; cat > "$STATE_FILE" <<EOF
UUID="$UUID"
FINGERPRINT="$FINGERPRINT"
SUB_TOKEN="$SUB_TOKEN"
WS_PATH="$WS_PATH"
ALT_ADDR="$ALT_ADDR"
COUNTRY="$COUNTRY"
NAME_SEED="$NAME_SEED"
DOMAINS_CSV="${DOMAINS[*]-}"
EOF
  )
}

require_domains() { (( ${#DOMAINS[@]} )) || { err "Nothing is set up yet. Choose 1 (install) first."; return 1; }; }

prompt_domains() {
  local line d good
  while :; do
    read -rp "Domains pointing to this server (space or comma separated): " line || return 1
    good=()
    for d in ${line//,/ }; do
      d=${d#*://}; d=${d%%/*}; d=${d,,}
      if valid_domain "$d"; then good+=("$d"); else warn "Skipped invalid name: $d"; fi
    done
    (( ${#good[@]} )) && { DOMAINS=("${good[@]}"); return 0; }
    err "Enter at least one valid domain, such as vpn.example.com."
  done
}

# ---------- packages and verified downloads ----------
fetch() { # url sha256 destination
  curl -fsSL --retry 2 --max-time 300 "$1" -o "$3" || { err "Download failed: $1"; return 1; }
  echo "$2  $3" | sha256sum -c --status || { err "Checksum mismatch: $1"; rm -f "$3"; return 1; }
}

ensure_deps() {
  say "Installing system packages"
  if command -v apt-get >/dev/null; then
    apt-get update -qq || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl tar gzip gcc g++ make perl libpcre2-dev zlib1g-dev iproute2 cron openssl qrencode unzip
  elif command -v dnf >/dev/null; then
    dnf install -y ca-certificates curl tar gzip gcc gcc-c++ make perl pcre2-devel zlib-devel iproute cronie openssl unzip || return 1
    dnf install -y qrencode || warn "qrencode unavailable; the panel will work without QR codes."
  else err "apt or dnf is required."; return 1; fi
}

ensure_web_user() {
  id "$WEB_USER" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$WEB_USER"
}
xray_group() { # ask systemd which user the service really runs as
  local u; u=$(systemctl show -p User --value xray 2>/dev/null)
  id -gn "${u:-xray}" 2>/dev/null || id -gn nobody
}

build_nginx() {
  local work rc=0
  work=$(mktemp -d /var/tmp/eagle.XXXXXX) || return 1
  (
    cd "$work" || exit 1
    fetch "https://github.com/openssl/openssl/releases/download/$OPENSSL_VER/$OPENSSL_VER.tar.gz" "$OPENSSL_SHA" o.tgz &&
    fetch "https://github.com/nginx/nginx/releases/download/release-${NGINX_VER#nginx-}/$NGINX_VER.tar.gz" "$NGINX_SHA" n.tgz &&
    tar -xzf o.tgz && tar -xzf n.tgz && cd "$NGINX_VER" &&
    ./configure --prefix="$NGINX_PREFIX" --user="$WEB_USER" --group="$WEB_USER" \
      --with-http_ssl_module --with-http_v2_module --with-openssl="../$OPENSSL_VER" --with-openssl-opt=no-tests || exit 1
    jobs=$(nproc); (( $(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo) < 1500 )) && jobs=1
    make -j"$jobs" && make install
  ) || rc=1
  rm -rf "$work"
  (( rc == 0 )) || { err "Nginx build failed. On small servers, add swap and retry."; return 1; }
  cat > "$NGINX_SERVICE" <<EOF
[Unit]
Description=Nginx (Eagle)
After=network-online.target
Wants=network-online.target
[Service]
Type=forking
ExecStartPre=$NGINX_PREFIX/sbin/nginx -t
ExecStart=$NGINX_PREFIX/sbin/nginx
ExecReload=$NGINX_PREFIX/sbin/nginx -s reload
ExecStop=$NGINX_PREFIX/sbin/nginx -s stop
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload && systemctl enable nginx >/dev/null 2>&1
  ok "Built $NGINX_VER"
}

install_geodata() {
  local dir=/usr/local/share/xray f tmp sum base=https://raw.githubusercontent.com/Chocolate4U/Iran-v2ray-rules/release
  mkdir -p "$dir"
  for f in geoip.dat geosite.dat; do
    tmp=$(mktemp)
    # Same-source checksum: catches corruption, not a compromised repository.
    sum=$(curl -fsSL --max-time 30 "$base/$f.sha256sum" | awk '{print $1}')
    if [[ -n $sum ]] && fetch "$base/$f" "$sum" "$tmp"; then install -m 644 "$tmp" "$dir/$f"
    else warn "Kept the existing $f."; fi
    rm -f "$tmp"
  done
}

install_xray() {
  local tmp rc; tmp=$(mktemp)
  say "Installing Xray-core"
  fetch "https://raw.githubusercontent.com/XTLS/Xray-install/$XRAY_INSTALL_REF/install-release.sh" "$XRAY_INSTALL_SHA" "$tmp" &&
    bash "$tmp" install --without-logfiles
  rc=$?; rm -f "$tmp"
  (( rc == 0 )) || { err "Xray installation failed."; return 1; }
  systemctl enable xray >/dev/null 2>&1
  install_geodata
}

enable_bbr() {
  modprobe tcp_bbr 2>/dev/null
  grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || return 0
  printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' > /etc/sysctl.d/99-eagle-bbr.conf
  sysctl -q -p /etc/sysctl.d/99-eagle-bbr.conf
}

# ---------- certificates ----------
cert() { echo "$NGINX_PREFIX/certs/$1.cer"; }
key()  { echo "$NGINX_PREFIX/certs/$1.key"; }

fix_cert_perms() { # root writes; only the Xray group may read keys
  local g; g=$(xray_group)
  chgrp -R "$g" "$NGINX_PREFIX/certs" && chmod 750 "$NGINX_PREFIX/certs" &&
  find "$NGINX_PREFIX/certs" -name '*.key' -exec chmod 640 {} + &&
  find "$NGINX_PREFIX/certs" -name '*.cer' -exec chmod 644 {} +
}

placeholder_certs() {
  mkdir -p "$NGINX_PREFIX/certs"
  local d
  for d in "${DOMAINS[@]}"; do
    [[ -s $(cert "$d") && -s $(key "$d") ]] && continue
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 30 -nodes -subj "/CN=$d" \
      -addext "subjectAltName=DNS:$d" -keyout "$(key "$d")" -out "$(cert "$d")" 2>/dev/null || return 1
  done
  fix_cert_perms
}

trusted_cert() { # issued by someone else and valid for 30+ more days
  local c; c=$(cert "$1")
  [[ -s $c ]] && openssl x509 -in "$c" -noout -checkend 2592000 >/dev/null &&
  [[ $(openssl x509 -in "$c" -noout -subject_hash) != $(openssl x509 -in "$c" -noout -issuer_hash) ]]
}

cert_days() {
  local end; end=$(openssl x509 -in "$(cert "$1")" -noout -enddate 2>/dev/null) || { echo "?"; return; }
  echo $(( ($(date -d "${end#*=}" +%s) - $(date +%s)) / 86400 ))
}

ensure_acme() {
  [[ -x $ACME ]] && return 0
  local work rc; work=$(mktemp -d)
  fetch "https://github.com/acmesh-official/acme.sh/archive/refs/tags/v$ACME_VER.tar.gz" "$ACME_SHA" "$work/a.tgz" &&
    tar -xzf "$work/a.tgz" -C "$work" && (cd "$work/acme.sh-$ACME_VER" && ./acme.sh --install)
  rc=$?; rm -rf "$work"; return $rc
}

write_cert_hook() {
  mkdir -p "$STATE_DIR"
  cat > "$STATE_DIR/cert-hook.sh" <<EOF
#!/bin/sh
chgrp -R $(xray_group) $NGINX_PREFIX/certs
chmod 640 $NGINX_PREFIX/certs/*.key
chmod 644 $NGINX_PREFIX/certs/*.cer
systemctl reload nginx
systemctl restart xray
EOF
  chmod 700 "$STATE_DIR/cert-hook.sh"
}

# Webroot validation: nginx stays up, so cron renewal works.
issue_certs() { # pass "force" to renew even valid certificates
  ensure_acme || { err "acme.sh is not available."; return 1; }
  write_cert_hook
  systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1
  local d ca done_ failed=0
  for d in "${DOMAINS[@]}"; do
    if [[ ${1:-} != force ]] && trusted_cert "$d" && grep -qs "$NGINX_PREFIX/acme" "/root/.acme.sh/${d}_ecc/$d.conf"; then
      ok "$d already has a valid certificate"; continue
    fi
    done_=0
    for ca in letsencrypt zerossl; do
      say "Requesting a certificate for $d from $ca"
      "$ACME" --issue -d "$d" -w "$NGINX_PREFIX/acme" -k ec-256 --server "$ca" --force && { done_=1; break; }
    done
    if (( done_ )) && "$ACME" --install-cert -d "$d" --ecc --key-file "$(key "$d")" \
         --fullchain-file "$(cert "$d")" --reloadcmd "$STATE_DIR/cert-hook.sh"; then
      ok "Certificate installed for $d"
    else
      err "No certificate for $d. Check its DNS record (no CDN proxy) and that port 80 is open."; failed=1
    fi
  done
  fix_cert_perms
  return $failed
}

# ---------- server configuration ----------
listen_() { # port options
  echo "    listen $1 ${2:-};"
  has_ipv6 && echo "    listen [::]:$1 ${2:-};"
}

write_nginx() {
  local conf=$NGINX_PREFIX/conf/nginx.conf d first=1 def
  mkdir -p "$NGINX_PREFIX"/{conf,html,acme,logs}
  if [[ -f $STATE_DIR/decoy.html ]]; then install -m 644 "$STATE_DIR/decoy.html" "$NGINX_PREFIX/html/index.html"
  else printf '<!doctype html><meta charset=utf-8><title>Welcome</title><p>This site is being set up.</p>\n' > "$NGINX_PREFIX/html/index.html"; fi
  {
    cat <<EOF
user $WEB_USER;
worker_processes auto;
events { worker_connections 1024; }
http {
  include mime.types;
  server_tokens off;
  server_names_hash_bucket_size 128;
  ssl_protocols TLSv1.2 TLSv1.3;
  server {
$(listen_ 80 default_server)
    root $NGINX_PREFIX/html;
    location /.well-known/acme-challenge/ { root $NGINX_PREFIX/acme; }
  }
EOF
    for d in "${DOMAINS[@]}"; do
      def=""; (( first )) && def=default_server; first=0
      cat <<EOF
  server {
$(listen_ 443 "ssl $def")
    server_name $d;
    ssl_certificate $(cert "$d");
    ssl_certificate_key $(key "$d");
    root $NGINX_PREFIX/html;
  }
  server {
$(listen_ $PANEL_PORT "ssl $def")
    server_name $d;
    ssl_certificate $(cert "$d");
    ssl_certificate_key $(key "$d");
    root $NGINX_PREFIX/html;
    location = /$SUB_TOKEN/sub {
      alias $NGINX_PREFIX/panel/sub.txt;
      default_type text/plain;
      add_header Cache-Control no-store;
      access_log off;
    }
    location = /$SUB_TOKEN/ {
      root $NGINX_PREFIX/panel;
      try_files /panel.html =404;
      charset utf-8;
      add_header Cache-Control no-store;
      add_header Referrer-Policy no-referrer;
      add_header X-Robots-Tag noindex;
      access_log off;
    }
  }
EOF
    done
    echo "}"
  } > "$conf"
  chmod 600 "$conf"
  "$NGINX_PREFIX/sbin/nginx" -t
}

write_xray() {
  local certs="" inbounds="" d p tmp
  for d in "${DOMAINS[@]}"; do
    certs+="${certs:+,}{\"certificateFile\":\"$(cert "$d")\",\"keyFile\":\"$(key "$d")\"}"
  done
  for p in "${PORTS[@]}"; do
    inbounds+="${inbounds:+,}
    {\"tag\":\"vless-$p\",\"listen\":\"0.0.0.0\",\"port\":$p,\"protocol\":\"vless\",
     \"settings\":{\"clients\":[{\"id\":\"$UUID\"}],\"decryption\":\"none\"},
     \"streamSettings\":{\"network\":\"ws\",\"security\":\"tls\",
       \"tlsSettings\":{\"alpn\":[\"http/1.1\"],\"minVersion\":\"1.2\",\"certificates\":[$certs]},
       \"wsSettings\":{\"path\":\"/$WS_PATH?ed=2560\"}}}"
  done
  mkdir -p "$(dirname "$XRAY_CONFIG")"
  tmp=$(mktemp --suffix=.json) || return 1
  cat > "$tmp" <<EOF
{"log":{"loglevel":"warning"},
 "inbounds":[$inbounds],
 "outbounds":[{"tag":"direct","protocol":"freedom"},{"tag":"block","protocol":"blackhole"}],
 "routing":{"domainStrategy":"IPIfNonMatch","rules":[{"type":"field","ip":["geoip:private"],"outboundTag":"block"}]}}
EOF
  chgrp "$(xray_group)" "$(dirname "$XRAY_CONFIG")" && chmod 750 "$(dirname "$XRAY_CONFIG")" || return 1
  if "$XRAY_BIN" run -test -config "$tmp" >/dev/null; then
    install -m 640 -g "$(xray_group)" "$tmp" "$XRAY_CONFIG"; rm -f "$tmp"
  else rm -f "$tmp"; err "Xray rejected the new config; the old one is unchanged."; return 1; fi
}

# ---------- links, subscription, panel ----------
link() { # address domain port fingerprint name
  local fp=""; [[ $4 != null ]] && fp="&fp=$4"
  echo "vless://$UUID@$1:$3?type=ws&security=tls&encryption=none&sni=$2&host=$2&alpn=http%2F1.1&path=%2F$WS_PATH%3Fed%3D2560$fp#$5"
}

detect_country() { # looked up once, then kept in the state file
  [[ -n $COUNTRY ]] && return 0
  local c
  c=$(curl -fsS --max-time 6 https://ipinfo.io/country 2>/dev/null || curl -fsS --max-time 6 https://ifconfig.co/country-iso 2>/dev/null)
  if [[ $c =~ ^[A-Z]{2}$ ]]; then COUNTRY=$c; else warn "Could not detect the server country; using a white flag for now."; fi
  return 0
}

flag() { # two-letter code to flag emoji, as raw UTF-8 so any locale works
  [[ $COUNTRY =~ ^[A-Z]{2}$ ]] || { printf '\xf0\x9f\x8f\xb3'; return; }
  local i n
  for i in 0 1; do
    printf -v n '%d' "'${COUNTRY:i:1}"
    printf -v n '%02x' $(( 0xa6 + n - 65 ))
    printf '\xf0\x9f\x87'; printf "\x$n"
  done
}

each_link() { # calls: $1 domain port alt(0|1) address name
  local d p alt i=0 f heroes name
  f=$(flag)
  # Same seed, same order: names survive restarts and subscription updates.
  mapfile -t heroes < <(printf '%s\n' "${HEROES[@]}" | shuf --random-source=<(openssl enc -aes-256-ctr -pass "pass:$NAME_SEED" -nosalt -pbkdf2 </dev/zero 2>/dev/null))
  for d in "${DOMAINS[@]}"; do
    for p in "${PORTS[@]}"; do
      for alt in 0 1; do
        (( alt )) && [[ -z $ALT_ADDR ]] && continue
        name=${heroes[i % ${#heroes[@]}]}
        (( i >= ${#heroes[@]} )) && name+=$(( i / ${#heroes[@]} + 1 ))
        i=$((i + 1))
        if (( alt )); then "$1" "$d" "$p" 1 "$ALT_ADDR" "Arash-$f-$name"
        else "$1" "$d" "$p" 0 "$d" "Arash-$f-$name"; fi
      done
    done
  done
}
sub_line() { link "$4" "$1" "$2" "$FINGERPRINT" "$5"; }
show_line() { printf '%s%s%s\n%s\n' "$B" "$5" "$N" "$(sub_line "$@")"; }

qr() { command -v qrencode >/dev/null && printf '%s' "$1" | qrencode -t PNG -s 5 -m 2 -o - | base64 -w0; }

js_item() {
  local fp u items=""
  for fp in "${FPS[@]}"; do
    u=$(link "$4" "$1" "$2" "$fp" "$5")
    items+="\"$fp\":[\"$u\",\"$(qr "$u")\"],"
  done
  echo "{n:\"$5\",d:\"$1\",p:$2,alt:$3,v:{${items%,}}},"
}

write_panel() {
  local dir=$NGINX_PREFIX/panel sub="https://${DOMAINS[0]}:$PANEL_PORT/$SUB_TOKEN/sub"
  rm -rf "$NGINX_PREFIX"/html/*/panel   # remove the old web-root copies
  mkdir -p "$dir"
  each_link sub_line | base64 -w0 > "$dir/sub.txt"
  {
    cat <<'EOF'
<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none';style-src 'unsafe-inline';script-src 'unsafe-inline';img-src data:">
<title>Eagle</title><style>
:root{color-scheme:dark;--ink:#e9edf5;--dim:#9aa8c0;--line:#2e4268;--blue:#1668dc;--field:#22252d}
*{box-sizing:border-box}[hidden]{display:none!important}
body{margin:0;min-height:100vh;color:var(--ink);font:15px/1.55 system-ui,"Segoe UI",sans-serif;background-color:#0f131d;
background-image:radial-gradient(ellipse 620px 520px at 50% 260px,#2c4f86cc,#1b2c4c66 55%,transparent),linear-gradient(#ffffff06 1px,transparent 1px),linear-gradient(90deg,#ffffff06 1px,transparent 1px);background-size:100% 100%,44px 44px,44px 44px}
main{max-width:640px;margin:auto;padding:36px 14px 60px}
.card,.ticket{background:linear-gradient(160deg,#1c2e50e6,#151e33e6);border:1px solid var(--line);border-radius:18px;box-shadow:0 18px 50px #05081299,0 0 60px #2f6bff1f;padding:26px}
h1{margin:0;text-align:center;font-size:26px;letter-spacing:.12em;color:#4f8dff}
h1::after{content:"";display:block;width:40px;height:3px;border-radius:3px;margin:6px auto 14px;background:linear-gradient(90deg,#69b1ff,#2f6bff)}
h2{font-size:14px;font-weight:500;margin:22px 0 8px}p{margin:0;text-align:center;color:var(--dim)}
h2.big{font-size:24px;font-weight:700;text-align:center;margin:30px 0 4px}
.row{display:flex;flex-wrap:wrap;gap:8px}
button{font:inherit;color:var(--ink);background:var(--field);border:1px solid #444956;border-radius:8px;padding:9px 14px;cursor:pointer}
button:hover{border-color:#4096ff}button:focus-visible{outline:3px solid #69b1ff;outline-offset:2px}
.row button{flex:1 1 90px}button[aria-pressed=true],[data-copy]{background:var(--blue);border-color:var(--blue);color:#fff;font-weight:600}
[data-copy]{width:100%;padding:11px}[data-copy]:hover{background:#3c89e8}
#ports{display:grid;grid-template-columns:repeat(4,1fr)}@media(max-width:560px){#ports{grid-template-columns:repeat(4,1fr)}}
#ports button{padding:9px 0;font-size:20px;font-weight:700}#alts{margin-top:14px}
.ticket{display:flex;flex-direction:column;align-items:center;margin-top:16px;text-align:center}
.ticket>div{width:100%}img{width:220px;max-width:100%;image-rendering:pixelated;background:#fff;border-radius:12px;padding:6px;margin-bottom:14px}
code{display:block;text-align:left;font-size:12px;overflow-wrap:anywhere;color:var(--dim);background:var(--field);border:1px solid #444956;border-radius:8px;padding:10px 12px;margin:10px 0}
</style></head><body><main>
<section class="card"><h1>EAGLE</h1><p>Pick a port and scan the code. If one port is blocked, try another.</p>
<h2>Domain</h2><div class="row" id="domains"></div>
<h2>Port</h2><div class="row" id="ports"></div>
<h2>Fingerprint</h2><div class="row" id="fps"></div>
<div class="row" id="alts"></div>
</section>
<div class="ticket"><img id="qr" alt="QR code for this connection"><div><b id="name"></b><code id="uri"></code><button data-copy="uri">Copy connection</button></div></div>
<h2 class="big">Subscription</h2><p>Adds every connection to your app and keeps them updated.</p>
<div class="ticket"><img id="subqr" alt="QR code for the subscription"><div><code id="sub"></code><button data-copy="sub">Copy subscription</button></div></div>
</main><script>
EOF
    echo "const subUrl=\"$sub\",subQr=\"$(qr "$sub")\",start=\"$FINGERPRINT\",items=["
    each_link js_item
    cat <<'EOF'
];
const $=id=>document.getElementById(id),uniq=k=>[...new Set(items.map(i=>i[k]))];
const s={d:items[0].d,p:items[0].p,alt:0,fp:start};
function group(id,key,values,label){$(id).replaceChildren(...values.map(v=>{const b=document.createElement("button");
b.textContent=label?label(v):v;b.setAttribute("aria-pressed",s[key]===v);b.onclick=()=>{s[key]=v;draw()};return b}))}
function img(el,data){el.hidden=!data;if(data)el.src="data:image/png;base64,"+data}
function draw(){group("domains","d",uniq("d"));group("ports","p",uniq("p"));group("fps","fp",["chrome","firefox","safari","null"]);
if(uniq("alt").length>1)group("alts","alt",[0,1],v=>v?"Custom address":"Domain address");
const i=items.find(i=>i.d===s.d&&i.p===s.p&&i.alt===s.alt),[uri,code]=i.v[s.fp];
$("uri").textContent=uri;$("name").textContent=i.n+" ("+s.d+", port "+s.p+")";img($("qr"),code)}
$("sub").textContent=subUrl;img($("subqr"),subQr);
document.querySelectorAll("[data-copy]").forEach(b=>b.onclick=async()=>{const t=b.textContent;
try{await navigator.clipboard.writeText($(b.dataset.copy).textContent);b.textContent="Copied"}catch{b.textContent="Select the text to copy"}
setTimeout(()=>b.textContent=t,1500)});
draw();
</script></body></html>
EOF
  } > "$dir/panel.html"
  chown -R root:"$WEB_USER" "$dir"; chmod 750 "$dir"; chmod 640 "$dir"/*
}

xray_ok() { # systemctl can report success even if Xray exits right after
  sleep 2
  systemctl is-active -q xray && return 0
  err "Xray is not running. Last log lines:"
  journalctl -u xray -n 15 --no-pager >&2
  return 1
}

dns_check() {
  local d ip mine; mine=" $(hostname -I 2>/dev/null) "
  for d in "${DOMAINS[@]}"; do
    ip=$(getent ahostsv4 "$d" | awk 'NR==1{print $1}')
    [[ -n $ip && $mine == *" $ip "* ]] || warn "$d resolves to ${ip:-nothing}, not an address on this server. Check for a CDN proxy (use DNS only)."
  done
}

# Single path for every change: write, validate, restart.
apply() {
  require_domains && detect_country && save_state && ensure_web_user && placeholder_certs &&
  write_cert_hook && write_xray && write_panel && write_nginx &&
  { systemctl reset-failed xray 2>/dev/null; systemctl restart nginx xray; } && xray_ok && ok "Settings applied"
}

full_install() {
  load_state; prompt_domains || return 1
  ensure_deps && ensure_web_user || return 1
  enable_bbr
  build_nginx && install_xray && apply || { err "Installation stopped."; return 1; }
  if issue_certs; then apply && show_access
  else warn "Installed with temporary certificates; clients will refuse them. Fix the problem, then choose 6."; return 1; fi
}

show_access() {
  require_domains || return 1
  head_ "Your access (keep private)"
  echo "Panel         https://${DOMAINS[0]}:$PANEL_PORT/$SUB_TOKEN/"
  echo "Subscription  https://${DOMAINS[0]}:$PANEL_PORT/$SUB_TOKEN/sub"
}

health() {
  require_domains || return 1
  local p d bad=0
  head_ "Health check"
  for p in 80 443 $PANEL_PORT "${PORTS[@]}"; do
    if ss -ltnH "sport = :$p" | grep -q .; then ok "port $p listening"; else err "port $p not listening"; bad=1; fi
  done
  for d in "${DOMAINS[@]}"; do
    if trusted_cert "$d"; then ok "$d certificate, $(cert_days "$d") days left"; else err "$d certificate is temporary or expiring"; bad=1; fi
  done
  dns_check
  systemctl is-active -q xray || { bad=1; xray_ok; }
  echo "${D}This checks the server only, not reachability through firewalls.${N}"
  return $bad
}

uninstall() {
  confirm "Remove Xray, Nginx and all Eagle settings?" || return 0
  local d tmp; tmp=$(mktemp)
  systemctl disable --now nginx >/dev/null 2>&1
  for d in ${DOMAINS[@]+"${DOMAINS[@]}"}; do "$ACME" --remove -d "$d" --ecc >/dev/null 2>&1; done
  fetch "https://raw.githubusercontent.com/XTLS/Xray-install/$XRAY_INSTALL_REF/install-release.sh" "$XRAY_INSTALL_SHA" "$tmp" && bash "$tmp" remove --purge
  rm -rf "$tmp" "$NGINX_PREFIX" "$NGINX_SERVICE" "$STATE_DIR" /etc/sysctl.d/99-eagle-bbr.conf
  userdel "$WEB_USER" 2>/dev/null
  systemctl daemon-reload; ok "Removed"
}

status_of() { if systemctl -q is-active "$1" 2>/dev/null; then echo "${G}● $1${N}"; else echo "${R}○ $1${N}"; fi; }

menu() {
  local d
  [[ -t 1 ]] && clear
  printf '%s\n  ▲  E A G L E%s   VLESS + TLS, by Arash\n' "$A$B" "$N"
  printf '  %s   %s\n' "$(status_of xray)" "$(status_of nginx)"
  if (( ${#DOMAINS[@]} )); then
    for d in "${DOMAINS[@]}"; do printf '  %s%s  certificate: %s days%s\n' "$D" "$d" "$(cert_days "$d")" "$N"; done
  else printf '  %sNot set up yet. Start with 1.%s\n' "$D" "$N"; fi
  head_ "  Set up";    echo "   1  Install or reinstall          2  Change domains"
  head_ "  Connect";   echo "   3  Panel and subscription links  4  All connection links"
                       printf '   5  %-28s  A  %s\n' "Fingerprint: $FINGERPRINT" "Custom address: ${ALT_ADDR:-none}"
  head_ "  Maintain";  echo "   6  Renew certificates            7  Health check"
                       echo "   8  Restart and re-apply          9  Update Xray and geo data"
                       echo "   N  Rebuild Nginx"
  head_ "  Security";  echo "   R  Reset UUID and secret links   X  Uninstall"
  echo; echo "   0  Exit"
}

main() {
  (( EUID == 0 )) || { err "Run this script as root."; exit 1; }
  [[ -d /run/systemd/system ]] || { err "This script needs systemd."; exit 1; }
  local c a
  while :; do
    load_state; menu
    read -rp "${A}›${N} " c || exit 0
    case ${c^^} in
      1) full_install ;;
      2) require_domains && prompt_domains && apply && issue_certs && apply ;;
      3) show_access ;;
      4) require_domains && each_link show_line ;;
      5) select a in "${FPS[@]}"; do [[ -n $a ]] && { FINGERPRINT=$a; apply; break; }; done ;;
      A) read -rp "Custom domain or IP (empty to remove, IPv6 in [brackets]): " a
         if [[ -z $a ]] || valid_addr "$a"; then ALT_ADDR=$a; apply; else err "That is not a valid address."; fi ;;
      6) require_domains && apply && issue_certs force && apply ;;
      7) health ;;
      8) apply ;;
      9) install_xray && apply ;;
      N) require_domains && ensure_deps && ensure_web_user && build_nginx && apply ;;
      R) require_domains && confirm "Every client must re-import. Continue?" &&
           { UUID=$(cat /proc/sys/kernel/random/uuid); SUB_TOKEN=$(openssl rand -hex 16); WS_PATH=$(openssl rand -hex 12); apply && show_access; } ;;
      X) uninstall ;;
      0) exit 0 ;;
      *) err "Choose an item from the menu." ;;
    esac
    read -rp "Press Enter to continue " a || exit 0
  done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
