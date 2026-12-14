#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: sudo bash deploy/install.sh VPS_PUBLIC_IPV4\n' >&2
  exit 2
fi
if [[ $EUID -ne 0 ]]; then
  printf 'Run this installer with sudo or from a root SSH session.\n' >&2
  exit 1
fi

vps_ip="$1"
source_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
site_url="https://$vps_ip:8443"
config_dir=/etc/relay-chat
app_dir=/opt/relay-chat
state_dir=/var/lib/relay-chat
acme_root="$state_dir/acme"
certbot="$app_dir/certbot/bin/certbot"
nginx_dir=/etc/nginx/conf.d
ip_file="$config_dir/public-ip"

if ! command -v python3 >/dev/null || ! python3 - "$vps_ip" <<'PY'
import ipaddress
import sys

try:
    address = ipaddress.IPv4Address(sys.argv[1])
except ipaddress.AddressValueError:
    sys.exit(1)
sys.exit(sys.version_info < (3, 10) or not address.is_global)
PY
then
  printf 'Provide a public IPv4 address. Python 3.10 or newer is required.\n' >&2
  exit 1
fi
if ! command -v nginx >/dev/null || ! systemctl is-active --quiet nginx; then
  printf 'This installer expects an already-running Nginx systemd service.\n' >&2
  exit 1
fi
if [[ ! -d "$nginx_dir" ]]; then
  printf 'Nginx must include /etc/nginx/conf.d/*.conf.\n' >&2
  exit 1
fi
if [[ -f "$ip_file" ]] && [[ "$(cat -- "$ip_file")" != "$vps_ip" ]]; then
  printf 'An earlier Relay Chat deployment uses a different IP.\n' >&2
  exit 1
fi

packages=()
for package in curl python3-venv apache2-utils; do
  if [[ "$(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true)" != installed ]]; then
    packages+=("$package")
  fi
done
if (("${#packages[@]}")); then
  apt-get update
  apt-get install -y "${packages[@]}"
fi

install -d -m 0755 "$config_dir" "$app_dir/app/web" "$acme_root/.well-known/acme-challenge"
install -d -m 0700 "$config_dir/acme" "$state_dir/certbot" /var/log/relay-chat
printf '%s\n' "$vps_ip" > "$ip_file"

replace_template() {
  sed "s/@VPS_IP@/$vps_ip/g" -- "$1" > "$2"
}

install_nginx_config() {
  local template="$1" target="$2" workspace
  workspace="$(mktemp -d)"
  if [[ -f "$target" ]]; then
    cp -p -- "$target" "$workspace/previous"
  fi
  replace_template "$template" "$workspace/current"
  install -m 0644 "$workspace/current" "$target"
  if nginx -t > "$workspace/check" 2>&1 &&
    ! grep -Fq "conflicting server name \"$vps_ip\"" "$workspace/check" &&
    systemctl reload nginx; then
    rm -rf -- "$workspace"
    return
  fi
  cat -- "$workspace/check" >&2
  if [[ -f "$workspace/previous" ]]; then
    cp -p -- "$workspace/previous" "$target"
  else
    rm -f -- "$target"
  fi
  systemctl reload nginx || true
  rm -rf -- "$workspace"
  printf 'Nginx rejected the Relay Chat configuration. The preceding configuration was restored.\n' >&2
  return 1
}

install_nginx_config "$source_dir/nginx/acme.conf" "$nginx_dir/relay-chat-acme.conf"
probe="$(mktemp "$acme_root/.well-known/acme-challenge/relay-chat-XXXXXXXX")"
trap 'rm -f -- "$probe"' EXIT
chmod 0644 "$probe"
printf 'relay-chat-validation\n' > "$probe"
if [[ "$(curl --noproxy '*' --fail --silent --show-error --max-time 8 \
    --connect-to "$vps_ip:80:127.0.0.1:80" \
    "http://$vps_ip/.well-known/acme-challenge/$(basename -- "$probe")")" != relay-chat-validation ]]; then
  printf 'Nginx is not serving the validation path on HTTP port 80 for this IP.\n' >&2
  exit 1
fi

if [[ ! -x "$certbot" ]]; then
  python3 -m venv "$app_dir/certbot"
  "$app_dir/certbot/bin/python" -m pip install 'certbot>=5.4,<7'
fi
"$certbot" certonly --keep-until-expiring --webroot --webroot-path "$acme_root" \
  --preferred-profile shortlived --ip-address "$vps_ip" --cert-name "$vps_ip" \
  --config-dir "$config_dir/acme" --work-dir "$state_dir/certbot" --logs-dir /var/log/relay-chat

credential_file="$config_dir/htpasswd"
if [[ ! -s "$credential_file" ]]; then
  nginx_worker="$(nginx -T 2>/dev/null | awk '$1 == "user" && !found { sub(/;$/, "", $2); print $2; found=1 }')"
  nginx_worker="${nginx_worker:-www-data}"
  nginx_group="$(id -gn "$nginx_worker")"
  printf 'Choose a password for the Relay Chat username relay.\n'
  umask 027
  credentials="$(mktemp "$config_dir/htpasswd.XXXXXXXX")"
  if ! htpasswd -B -C 10 "$credentials" relay; then
    rm -f -- "$credentials"
    exit 1
  fi
  chgrp "$nginx_group" "$credentials"
  chmod 0640 "$credentials"
  mv -f -- "$credentials" "$credential_file"
fi

install -m 0644 "$source_dir/../app/relay_chat.py" "$app_dir/app/relay_chat.py"
install -m 0644 "$source_dir/../app/web/"* "$app_dir/app/web/"
install -m 0644 "$source_dir/systemd/relay-chat.service" \
  "$source_dir/systemd/relay-chat-ip-renew.timer" /etc/systemd/system/
replace_template "$source_dir/systemd/relay-chat-ip-renew.service" \
  /etc/systemd/system/relay-chat-ip-renew.service
chmod 0644 /etc/systemd/system/relay-chat-ip-renew.service
systemctl daemon-reload
systemctl enable relay-chat.service relay-chat-ip-renew.timer
systemctl restart relay-chat.service
systemctl start relay-chat-ip-renew.timer
curl --noproxy '*' --fail --silent --show-error --retry 5 --retry-delay 1 \
  --retry-connrefused --max-time 4 http://127.0.0.1:17860/ > /dev/null

install_nginx_config "$source_dir/nginx/relay-chat.conf" "$nginx_dir/relay-chat.conf"
status="$(curl --noproxy '*' --silent --show-error --max-time 8 \
  --connect-to "$vps_ip:8443:127.0.0.1:8443" -o /dev/null -w '%{http_code}' "$site_url/")"
if [[ "$status" != 401 ]]; then
  printf 'Expected the HTTPS login challenge, received HTTP %s.\n' "$status" >&2
  exit 1
fi

if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
  ufw allow 8443/tcp
fi
printf '\nOpen %s using the username relay.\n' "$site_url"
if ! curl --noproxy '*' --fail --silent --max-time 5 http://127.0.0.1:11435/api/tags >/dev/null; then
  printf 'The interface is up. Start the Kaggle reverse tunnel to bring the model online.\n'
fi
