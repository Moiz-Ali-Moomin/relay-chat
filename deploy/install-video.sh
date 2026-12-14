#!/usr/bin/env bash
set -euo pipefail

if (( EUID != 0 || $# > 1 )); then
    echo "Usage: sudo bash install-video.sh [KAGGLE_USERNAME]" >&2
    exit 2
fi

project="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
relay=/opt/relay-chat
service=relay-chat.service
dropin=/etc/systemd/system/$service.d/50-video.conf
credential=/etc/relay-chat/kaggle-token
username="${1:-}"

if [[ ! -f "$relay/app/relay_chat.py" ]] || ! systemctl is-active --quiet "$service"; then
    echo "Start the existing Relay Chat VPS service before installing the video upgrade." >&2
    exit 1
fi
for tool in blender ffmpeg ffprobe curl; do
    if ! command -v "$tool" >/dev/null; then
        echo "Install $tool on the VPS and rerun this script." >&2
        exit 1
    fi
done
if [[ -n "$username" && ! "$username" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]{1,63}$ ]]; then
    echo "Use the Kaggle username from your profile URL." >&2
    exit 2
fi

backup="$(mktemp -d /var/backups/relay-chat-video.XXXXXX)"
cp -a "$relay/app" "$backup/app"
if [[ -f "$dropin" ]]; then cp -a "$dropin" "$backup/50-video.conf"; fi

if [[ -n "$username" ]]; then
    if [[ ! -x "$relay/kaggle/bin/kaggle" ]]; then
        python3 -m venv "$relay/kaggle" || {
            echo "Install python3-venv, then rerun this script with your Kaggle username." >&2
            exit 1
        }
        "$relay/kaggle/bin/python" -m pip install 'kaggle~=2.2.5'
    fi
    if [[ ! -s "$credential" ]]; then
        printf 'Paste your Kaggle API token here (hidden), then press Enter.\n'
        read -rs video_token
        if [[ -z "$video_token" ]]; then
            echo "A Kaggle API token is required for new generations." >&2
            exit 2
        fi
        install -d -m 0755 /etc/relay-chat
        install -m 0600 /dev/null "$credential"
        printf '%s\n' "$video_token" > "$credential"
        unset video_token
    fi
fi

install -d -m 0755 "$relay/app/video" "$(dirname -- "$dropin")"
install -m 0644 "$project/app/relay_chat.py" "$project/app/video_jobs.py" "$relay/app/"
install -m 0644 "$project/app/web/"* "$relay/app/web/"
install -m 0644 "$project/app/video/"* "$relay/app/video/"
{
    printf '%s\n' '[Service]' 'StateDirectory=relay-chat' 'StateDirectoryMode=0700'
    printf '%s\n' 'Environment=HOME=/var/lib/relay-chat' 'Environment=RELAY_VIDEO_DIR=/var/lib/relay-chat/video'
    if [[ -n "$username" ]]; then
        printf 'Environment=RELAY_KAGGLE_USER=%s\nLoadCredential=kaggle-token:%s\n' "$username" "$credential"
    elif [[ -f "$backup/50-video.conf" ]]; then
        sed -n '/^Environment=RELAY_KAGGLE_USER=/p; /^LoadCredential=kaggle-token:/p' "$backup/50-video.conf"
    fi
} > "$dropin"

ready=false
if systemctl daemon-reload && systemctl restart "$service"; then
    for _ in {1..20}; do
        if check="$(curl -fsS --max-time 2 http://127.0.0.1:17860/api/video 2>/dev/null)" &&
            python3 -c 'import json,sys; data=json.loads(sys.argv[1]); assert data["demo"]; assert not sys.argv[2] or data["kaggle"]' "$check" "$username"; then
            ready=true
            break
        fi
        sleep 1
    done
fi

if [[ "$ready" != true ]]; then
    cp -a "$backup/app/." "$relay/app/"
    if [[ -f "$backup/50-video.conf" ]]; then
        cp -a "$backup/50-video.conf" "$dropin"
    else
        rm -f -- "$dropin"
    fi
    systemctl daemon-reload
    systemctl restart "$service"
    echo "Video health check failed. Relay Chat was restored. Backup: $backup" >&2
    exit 1
fi
printf 'Video controls are installed. Refresh your existing Relay Chat page. Backup: %s\n' "$backup"
