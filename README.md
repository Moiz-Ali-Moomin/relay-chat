# Relay Chat

Relay Chat is a browser interface for Ollama. It includes streaming replies, stop and retry, model selection, a Qwen thinking toggle, and chat history saved in the browser.

## Deploy on a VPS

The installer targets an existing Nginx installation on a Debian or Ubuntu VPS with systemd. Have the Kaggle notebook's SSH reverse tunnel forward Ollama to the VPS at `127.0.0.1:11435`.

From the cloned repository, run this on the VPS as an administrator. Replace the example address with the VPS's public IPv4 address.

```bash
sudo bash deploy/install.sh 203.0.113.10
```

The installer uses your existing HTTP port 80 to request and renew a publicly trusted IPv4 certificate. Keep that port reachable for validation. Complete Certbot's registration prompts if asked, then set a password for the `relay` login. Use `https://YOUR_VPS_IP:8443` in your browser once the installer succeeds. If your hosting provider uses a separate firewall, allow TCP 8443 there.

Nginx exposes the authenticated interface on port 8443. The app listens on VPS loopback port 17860 and connects to Ollama via loopback port 11435. Certbot checks renewal twice daily through a systemd timer. A new Kaggle session needs the Ollama process and its reverse tunnel again.

Check deployment status with `systemctl status relay-chat.service relay-chat-ip-renew.timer`. If the page says Kaggle is disconnected, check `curl http://127.0.0.1:11435/api/tags` on the VPS.

## Run on your PC

With the local SSH forward already listening on `127.0.0.1:11435`, run `python app/relay_chat.py` with Python 3.10 or newer. Open `http://127.0.0.1:7860` if your browser does not open automatically.
