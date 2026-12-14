#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -ne 1 && $# -ne 3 ]]; then
  printf 'Usage: sudo bash deploy/install.sh EXISTING_HTTPS_HOST [CERTIFICATE_PATH PRIVATE_KEY_PATH]\n' >&2
  exit 2
fi
if [[ $EUID -ne 0 ]]; then
  printf 'Run this installer with sudo or from a root SSH session.\n' >&2
  exit 1
fi

site_host="$1"
if [[ ! "$site_host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z][a-zA-Z0-9-]*$ ]]; then
  printf 'Pass the hostname of your existing HTTPS website, without a scheme, path, or port.\n' >&2
  exit 2
fi
source_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
site_url="https://$site_host:8443"
config_dir=/etc/relay-chat
app_dir=/opt/relay-chat
nginx_dir=/etc/nginx/conf.d
target="$nginx_dir/relay-chat.conf"
previous_acme="$nginx_dir/relay-chat-acme.conf"

if ! command -v python3 >/dev/null || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))'; then
  printf 'Python 3.10 or newer is required.\n' >&2
  exit 1
fi
if ! command -v nginx >/dev/null || ! systemctl is-active --quiet nginx || [[ ! -d "$nginx_dir" ]]; then
  printf 'This installer expects Nginx running under systemd with /etc/nginx/conf.d enabled.\n' >&2
  exit 1
fi

work="$(mktemp -d)"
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
for package in curl openssl apache2-utils; do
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
  safe_path "$1" && openssl verify -purpose sslserver -verify_hostname "$site_host" \
    -untrusted "$1" "$1" > /dev/null 2>&1
}
matching_key() {
  local cert_public key_public
  safe_path "$2" &&
    cert_public="$(openssl x509 -in "$1" -pubkey -noout 2>/dev/null)" &&
    key_public="$(openssl pkey -in "$2" -pubout -passin pass: 2>/dev/null)" &&
    [[ -n "$cert_public" && "$cert_public" == "$key_public" ]]
}

certificate=""
private_key=""
if [[ $# -eq 3 ]]; then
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
printf 'Reusing the existing certificate for %s.\n' "$site_host"

install -d -m 0755 "$config_dir" "$app_dir/app/web"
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

install -m 0644 "$source_dir/../app/relay_chat.py" "$app_dir/app/relay_chat.py"
install -m 0644 "$source_dir/../app/web/"* "$app_dir/app/web/"
install -m 0644 "$source_dir/systemd/relay-chat.service" /etc/systemd/system/relay-chat.service
systemctl daemon-reload
systemctl enable relay-chat.service
systemctl restart relay-chat.service
curl --noproxy '*' --fail --silent --show-error --retry 5 --retry-delay 1 \
  --retry-connrefused --max-time 4 http://127.0.0.1:17860/ > /dev/null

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
  systemctl reload nginx &&
  curl --noproxy '*' --silent --show-error --max-time 8 --retry 4 --retry-connrefused --retry-delay 1 \
    --connect-to "$site_host:8443:127.0.0.1:8443" -D "$work/http-headers" -o /dev/null "$site_url/" &&
  grep -Eiq '^HTTP/[^ ]+ 401\b' "$work/http-headers" &&
  grep -Fiq 'WWW-Authenticate: Basic realm="Relay Chat"' "$work/http-headers"; then
  printf 'HTTPS and the Relay Chat login are responding on port 8443.\n'
else
  cat -- "$work/nginx-check" >&2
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
if ! curl --noproxy '*' --fail --silent --max-time 5 http://127.0.0.1:11435/api/tags >/dev/null; then
  printf 'Relay Chat is running. Start the Kaggle reverse tunnel to bring the model online.\n'
fi
