#!/usr/bin/env bash
set -euo pipefail

if (( EUID != 0 || $# > 2 )); then
    echo "Usage: sudo bash install-video.sh [KAGGLE_USERNAME [TOKEN_FILE]]" >&2
    exit 2
fi

project="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
relay=/opt/relay-chat
service=relay-chat.service
dropin=/etc/systemd/system/$service.d/50-video.conf
credential=/etc/relay-chat/kaggle-token
username="${1:-}"
token_file="${2:-}"
credential_stage=

if [[ ! -f "$relay/app/relay_chat.py" ]] || ! systemctl is-active --quiet "$service"; then
    echo "Start the existing Relay Chat VPS service before installing the video upgrade." >&2
    exit 1
fi
# The systemd service starts with its own PATH and cannot see home directories.
service_path=/usr/bin:/usr/local/bin:/bin:/usr/sbin:/usr/local/sbin:/sbin
for tool in blender ffmpeg ffprobe; do
    tool_path="$(PATH="$service_path" type -P "$tool" || true)"
    resolved="$(readlink -f -- "$tool_path" 2>/dev/null || true)"
    if [[ -z "$resolved" || ! -x "$resolved" || "$resolved" =~ ^/(root|home|run/user)(/|$) ]]; then
        if [[ "$tool" == blender ]]; then
            echo "Relay Chat needs a system-wide Blender executable. On Debian, run: sudo apt-get install blender" >&2
        else
            echo "Relay Chat needs system-wide ffmpeg and ffprobe. On Debian, run: sudo apt-get install ffmpeg" >&2
        fi
        exit 1
    fi
done
if [[ -n "$username" && ! "$username" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]{1,63}$ ]]; then
    echo "Use the Kaggle username from your profile URL." >&2
    exit 2
fi

if (( $# == 2 )); then
    if [[ -z "$username" || ! -f "$token_file" || ! -r "$token_file" ]] ||
        ! grep -q '[^[:space:]]' -- "$token_file"; then
        echo "Provide a Kaggle username and a readable, non-empty token file." >&2
        exit 2
    fi
fi

cleanup_credential_stage() {
    if [[ -n "$credential_stage" ]]; then
        rm -f -- "$credential_stage/new" "$credential_stage/previous"
        rmdir -- "$credential_stage"
    fi
}
trap cleanup_credential_stage EXIT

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
    if [[ -n "$token_file" || ! -s "$credential" ]]; then
        credential_dir="$(dirname -- "$credential")"
        mkdir -p -- "$credential_dir"
        credential_stage="$(mktemp -d "$credential_dir/.relay-token.XXXXXX")"
        if [[ -s "$credential" ]]; then
            install -m 0600 -- "$credential" "$credential_stage/previous"
        fi
        if [[ -n "$token_file" ]]; then
            install -m 0600 -- "$token_file" "$credential_stage/new"
        else
            printf 'Paste your Kaggle API token here (hidden), then press Enter.\n'
            read -rs video_token
            if [[ -z "$video_token" ]]; then
                echo "A Kaggle API token is required for new generations." >&2
                exit 2
            fi
            (umask 077; printf '%s\n' "$video_token" > "$credential_stage/new")
            unset video_token
        fi
        mv -fT -- "$credential_stage/new" "$credential"
    fi
fi

install -d -m 0755 "$relay/app/video" "$(dirname -- "$dropin")"
install -m 0644 "$project/app/relay_chat.py" "$project/app/video_jobs.py" "$relay/app/"
install -m 0644 "$project/app/web/"* "$relay/app/web/"
install -m 0644 "$project/app/video/"*.py "$project/app/video/"*.sh "$project/app/video/"*.mp4 "$relay/app/video/"
{
    printf '%s\n' '[Service]' 'StateDirectory=relay-chat' 'StateDirectoryMode=0700'
    printf '%s\n' 'Environment=HOME=/var/lib/relay-chat' 'Environment=RELAY_VIDEO_DIR=/var/lib/relay-chat/video'
    printf 'Environment=PATH=%s\n' "$service_path"
    if [[ -n "$username" ]]; then
        printf 'Environment=RELAY_KAGGLE_USER=%s\nLoadCredential=kaggle-token:%s\n' "$username" "$credential"
    elif [[ -f "$backup/50-video.conf" ]]; then
        sed -n '/^Environment=RELAY_KAGGLE_USER=/p; /^LoadCredential=kaggle-token:/p' "$backup/50-video.conf"
    fi
} > "$dropin"

ready=false
if systemctl daemon-reload && systemctl restart "$service"; then
    for _ in {1..20}; do
        if check="$(curl -fsS --max-time 2 http://127.0.0.1:17860/api/video 2>/dev/null)"; then
            if python3 -c '
import json
import sys

data = json.loads(sys.argv[1])
if not data["demo"]:
    print("Video service is missing: " + ", ".join(data.get("missing", ["render tools"])), file=sys.stderr)
    sys.exit(1)
if sys.argv[2] and not data["kaggle"]:
    print("Video service is missing: " + ", ".join(data.get("kaggleMissing", ["Kaggle configuration"])), file=sys.stderr)
    sys.exit(1)
' "$check" "$username"; then
                ready=true
            fi
            break
        fi
        sleep 1
    done
fi

if [[ "$ready" != true ]]; then
    if [[ -n "$credential_stage" && -f "$credential_stage/previous" ]]; then
        mv -fT -- "$credential_stage/previous" "$credential"
    fi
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
