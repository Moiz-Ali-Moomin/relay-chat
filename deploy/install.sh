#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -ne 1 && $# -ne 3 ]]; then
  printf 'Usage: sudo bash deploy/install.sh VPS_IPV4_OR_HTTPS_HOST [CERTIFICATE_PATH PRIVATE_KEY_PATH]\n' >&2
  exit 2
fi
if [[ $EUID -ne 0 ]]; then
  printf 'Run this installer with sudo or from a root SSH session.\n' >&2
  exit 1
fi

if ! command -v python3 >/dev/null || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))'; then
  printf 'Python 3.10 or newer is required.\n' >&2
  exit 1
fi

site_host="$1"
ip_mode=false
verification_option=-verify_hostname
if [[ "$site_host" =~ ^[0-9.]+$ ]]; then
  if ! python3 - "$site_host" <<'PY'
import ipaddress
import sys

try:
    address = ipaddress.IPv4Address(sys.argv[1])
except ipaddress.AddressValueError:
    sys.exit(1)
sys.exit(not address.is_global)
PY
  then
    printf 'Pass a public IPv4 address for the VPS.\n' >&2
    exit 2
  fi
  ip_mode=true
  verification_option=-verify_ip
elif [[ ! "$site_host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z][a-zA-Z0-9-]*$ ]]; then
  printf 'Pass the VPS IPv4 address or existing HTTPS hostname without a scheme, path, or port.\n' >&2
  exit 2
fi
source_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
site_url="https://$site_host:8443"
config_dir=/etc/relay-chat
app_dir=/opt/relay-chat
nginx_dir=/etc/nginx/conf.d
target="$nginx_dir/relay-chat.conf"
previous_acme="$nginx_dir/relay-chat-acme.conf"

if ! command -v nginx >/dev/null || ! systemctl is-active --quiet nginx || [[ ! -d "$nginx_dir" ]]; then
  printf 'This installer expects Nginx running under systemd with /etc/nginx/conf.d enabled.\n' >&2
  exit 1
fi

work="$(mktemp -d /run/relay-chat-install.XXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT

# Undo the exact challenge-only configuration installed by the earlier IP-based setup.
if [[ -f "$previous_acme" && -f "$config_dir/public-ip" ]]; then
  previous_ip="$(cat -- "$config_dir/public-ip")"
  if [[ "$previous_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    sed "s/@VPS_IP@/$previous_ip/g" -- "$source_dir/nginx/legacy-acme.conf.example" > "$work/legacy"
    if cmp -s "$work/legacy" "$previous_acme"; then
      mv -- "$previous_acme" "$work/previous-acme"
      if ! nginx -t || ! systemctl reload nginx; then
        mv -- "$work/previous-acme" "$previous_acme"
        systemctl reload nginx || true
        printf 'Could not remove the earlier Relay Chat challenge configuration.\n' >&2
        exit 1
      fi
    fi
  fi
fi

packages=()
for package in curl openssl apache2-utils iproute2; do
  if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)" != installed ]]; then
    packages+=("$package")
  fi
done
if (("${#packages[@]}")); then
  apt-get update
  apt-get install -y "${packages[@]}"
fi

nginx -T > "$work/nginx-config"
nginx_paths() {
  awk -v directive="$1" '$1 == directive { value=$2; sub(/;$/, "", value); gsub(/"/, "", value); print value }' \
    "$work/nginx-config"
}
safe_path() {
  [[ "$1" =~ ^/[a-zA-Z0-9./_+@-]+$ && -r "$1" ]]
}
valid_certificate() {
  safe_path "$1" && openssl verify -purpose sslserver "$verification_option" "$site_host" \
    -untrusted "$1" "$1" > /dev/null 2>&1
}
matching_key() {
  local cert_public key_public
  safe_path "$2" &&
    cert_public="$(openssl x509 -in "$1" -pubkey -noout 2>/dev/null)" &&
    key_public="$(openssl pkey -in "$2" -pubout -passin pass: 2>/dev/null)" &&
    [[ -n "$cert_public" && "$cert_public" == "$key_public" ]]
}

create_ip_certificate() {
  local tls_dir="$1" ca_key="$work/ip-ca.key"
  umask 077
  openssl req -x509 -newkey rsa:3072 -noenc -sha256 -days 400 \
    -subj "/CN=Relay Chat IP CA $site_host" \
    -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -addext 'subjectKeyIdentifier=hash' \
    -addext "nameConstraints=critical,permitted;IP:$site_host/255.255.255.255" \
    -keyout "$ca_key" -out "$work/ca.pem" 2> "$work/openssl.log"
  openssl req -new -newkey rsa:2048 -noenc -sha256 \
    -subj "/CN=$site_host" -keyout "$work/server.key" -out "$work/server.csr" \
    2>> "$work/openssl.log"
  cat > "$work/server.ext" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:$site_host
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
EOF
  openssl x509 -req -sha256 -days 365 -in "$work/server.csr" \
    -CA "$work/ca.pem" -CAkey "$ca_key" -CAcreateserial -extfile "$work/server.ext" \
    -out "$work/server.pem" 2>> "$work/openssl.log"
  rm -f -- "$ca_key"
  openssl verify -CAfile "$work/ca.pem" -purpose sslserver -verify_ip "$site_host" \
    "$work/server.pem" > /dev/null
  openssl x509 -in "$work/ca.pem" -outform DER -out "$work/ca.cer"
  install -d -m 0700 "$config_dir/ip-tls" "$tls_dir"
  install -m 0644 "$work/ca.pem" "$work/ca.cer" "$work/server.pem" "$tls_dir/"
  install -m 0600 "$work/server.key" "$tls_dir/server.key"
  umask 022
}

certificate=""
private_key=""
client_ca=""
curl_tls=()
if "$ip_mode" && [[ $# -eq 1 ]]; then
  tls_dir="$config_dir/ip-tls/$site_host"
  certificate="$tls_dir/server.pem"
  private_key="$tls_dir/server.key"
  client_ca="$tls_dir/ca.cer"
  if [[ ! -s "$client_ca" ]] ||
    ! openssl verify -CAfile "$tls_dir/ca.pem" -purpose sslserver -verify_ip "$site_host" \
      "$certificate" > /dev/null 2>&1 ||
    ! matching_key "$certificate" "$private_key"; then
    create_ip_certificate "$tls_dir"
  fi
  curl_tls=(--cacert "$tls_dir/ca.pem")
elif [[ $# -eq 3 ]]; then
  if valid_certificate "$2" && matching_key "$2" "$3"; then
    certificate="$2"
    private_key="$3"
  fi
else
  mapfile -t cert_candidates < <(nginx_paths ssl_certificate)
  mapfile -t key_candidates < <(nginx_paths ssl_certificate_key)
  for cert_candidate in "${cert_candidates[@]}"; do
    if ! valid_certificate "$cert_candidate"; then
      continue
    fi
    for key_candidate in "${key_candidates[@]}"; do
      if matching_key "$cert_candidate" "$key_candidate"; then
        certificate="$cert_candidate"
        private_key="$key_candidate"
        break 2
      fi
    done
  done
fi

if [[ -z "$certificate" ]]; then
  printf 'No trusted Nginx certificate and matching key were found for %s.\n' "$site_host" >&2
  printf 'You can pass the existing full chain path and private-key path as the next two arguments.\n' >&2
  exit 1
fi
if [[ -z "$client_ca" ]]; then
  printf 'Using the existing certificate for %s.\n' "$site_host"
fi

install -d -m 0755 "$config_dir" "$app_dir/app/web" "$app_dir/app/video"
credential_file="$config_dir/htpasswd"
if [[ ! -s "$credential_file" ]]; then
  nginx_group="$(awk '{ sub(/#.*/, ""); sub(/;[[:space:]]*$/, ""); if ($1 == "user") { print (NF > 2 ? $3 : $2); exit } }' "$work/nginx-config")"
  nginx_group="${nginx_group:-www-data}"
  if ! getent group "$nginx_group" >/dev/null; then
    nginx_group="$(id -gn "$nginx_group")"
  fi
  printf 'Choose a password for the Relay Chat username relay.\n'
  credentials="$work/htpasswd"
  if ! htpasswd -c -B -C 10 "$credentials" relay; then
    exit 1
  fi
  install -g "$nginx_group" -m 0640 "$credentials" "$credential_file"
fi

install -m 0644 "$source_dir/../app/relay_chat.py" "$source_dir/../app/video_jobs.py" "$app_dir/app/"
install -m 0644 "$source_dir/../app/video/"* "$app_dir/app/video/"
install -m 0644 "$source_dir/../app/web/"* "$app_dir/app/web/"
install -m 0644 "$source_dir/systemd/relay-chat.service" /etc/systemd/system/relay-chat.service
systemctl daemon-reload
systemctl enable relay-chat.service
systemctl restart relay-chat.service
if ! curl --noproxy '*' --fail --silent --retry 5 --retry-delay 1 \
  --retry-connrefused --max-time 4 http://127.0.0.1:17860/ > /dev/null; then
  printf 'Relay Chat did not start on port 17860. Check systemctl status relay-chat.service.\n' >&2
  exit 1
fi

# `systemctl reload nginx` only signals the master and returns at once. The old
# workers keep accepting on the shared listening socket with the previous
# configuration until they process the shutdown request, so a check sent right
# after the reload can reach the old server block and its certificate. Wait until
# every pre-reload worker has released the 8443 listener and a new worker owns it.
nginx_master() {
  local master
  master="$(systemctl show --property MainPID --value nginx)"
  [[ "$master" =~ ^[1-9][0-9]*$ ]] && printf '%s\n' "$master"
}
reload_nginx() {
  local master old_workers pid attempt new stale
  master="$(nginx_master)" || return 1
  old_workers=" $(pgrep -P "$master" | tr '\n' ' ' || true) "
  systemctl reload nginx || return 1
  for ((attempt = 0; attempt < 100; attempt++)); do
    new=false
    stale=false
    while read -r pid; do
      [[ -z "$pid" || "$pid" == "$master" ]] && continue
      if [[ "$old_workers" == *" $pid "* ]]; then
        stale=true
      else
        new=true
      fi
    done < <(ss -Hltnp 'sport = :8443' | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u)
    if "$new" && ! "$stale"; then
      return 0
    fi
    sleep 0.1
  done
  printf 'Nginx did not finish reloading onto port 8443 within 10 seconds.\n' >&2
  return 1
}

# Compare the certificate Nginx actually presents with the one just configured.
# Clients that connect to an IP address send no SNI, so IP mode checks without it.
expected_fingerprint="$(openssl x509 -in "$certificate" -noout -fingerprint -sha256)"
served_certificate_matches() {
  local sni=(-servername "$site_host")
  if "$ip_mode"; then
    sni=(-noservername)
  fi
  rm -f -- "$work/served.pem"
  timeout 10 openssl s_client -connect 127.0.0.1:8443 "${sni[@]}" < /dev/null 2> /dev/null |
    openssl x509 -out "$work/served.pem" 2> /dev/null || return 1
  [[ "$(openssl x509 -in "$work/served.pem" -noout -fingerprint -sha256)" == "$expected_fingerprint" ]]
}

sed -e "s|@RELAY_HOST@|$site_host|g" \
  -e "s|@TLS_CERTIFICATE@|$certificate|g" \
  -e "s|@TLS_PRIVATE_KEY@|$private_key|g" \
  "$source_dir/nginx/relay-chat.conf" > "$work/relay-chat.conf"
if [[ -f "$target" ]]; then
  cp -p -- "$target" "$work/previous-chat"
fi
install -m 0644 "$work/relay-chat.conf" "$target"
if nginx -T > "$work/effective-config" 2> "$work/nginx-check" &&
  grep -Fxq "# configuration file $target:" "$work/effective-config" &&
  ! grep -Fq "conflicting server name \"$site_host\" on 0.0.0.0:8443" "$work/nginx-check" &&
  reload_nginx &&
  served_certificate_matches &&
  curl --noproxy '*' --silent --show-error --max-time 8 --retry 4 --retry-connrefused --retry-delay 1 \
    "${curl_tls[@]}" \
    --connect-to "$site_host:8443:127.0.0.1:8443" -D "$work/http-headers" -o /dev/null "$site_url/" &&
  grep -Eiq '^HTTP/[^ ]+ 401\b' "$work/http-headers" &&
  grep -Fiq 'WWW-Authenticate: Basic realm="Relay Chat"' "$work/http-headers"; then
  printf 'HTTPS and the Relay Chat login are responding on port 8443.\n'
else
  cat -- "$work/nginx-check" >&2
  if [[ -s "$work/served.pem" ]]; then
    printf 'Expected certificate: %s\n' "$expected_fingerprint" >&2
    printf 'Certificate served on port 8443:\n' >&2
    openssl x509 -in "$work/served.pem" -noout -fingerprint -sha256 -subject -ext subjectAltName >&2 || true
  fi
  if [[ -f "$work/previous-chat" ]]; then
    cp -p -- "$work/previous-chat" "$target"
  else
    rm -f -- "$target"
  fi
  systemctl reload nginx || true
  printf 'The new port did not pass the HTTPS login check. The prior Nginx configuration was restored.\n' >&2
  exit 1
fi

if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
  ufw allow 8443/tcp
fi
printf '\nOpen %s using the username relay.\n' "$site_url"
if [[ -n "$client_ca" ]]; then
  printf 'Download and trust this Relay Chat CA on your device first: %s\n' "$client_ca"
  openssl x509 -inform DER -in "$client_ca" -noout -fingerprint -sha256
fi
if ! curl --noproxy '*' --fail --silent --max-time 5 http://127.0.0.1:11435/api/tags >/dev/null; then
  printf 'Relay Chat is running. Start the Kaggle reverse tunnel to bring the model online.\n'
fi
