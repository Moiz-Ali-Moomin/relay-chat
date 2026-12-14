# Relay Chat

Relay Chat is a browser interface for Ollama. It includes streaming replies, stop and retry, model selection, a Qwen thinking toggle, and chat history saved in the browser.

## Deploy on a VPS with an existing HTTPS site

The installer targets an existing Nginx installation on a Debian or Ubuntu VPS with systemd. The HTTPS hostname must already point to this VPS and have a trusted TLS certificate on the server. The Kaggle notebook's SSH reverse tunnel should forward Ollama to the VPS at `127.0.0.1:11435`.

From the cloned repository, run this on the VPS with the hostname of your existing HTTPS website:

```bash
sudo bash deploy/install.sh www.example.com
```

The installer finds the site's existing certificate and key in the loaded Nginx configuration. If the paths aren't found automatically, give them as the next two arguments:

```bash
sudo bash deploy/install.sh www.example.com /path/to/fullchain.pem /path/to/privkey.pem
```

Set the password for the `relay` login when prompted. Then open `https://www.example.com:8443`. If your hosting provider uses a separate firewall, allow inbound TCP 8443. The new Nginx listener uses the same certificate files and renewal workflow as the site. If an earlier IP-based install wrote its own ACME validation configuration, this installer removes that exact configuration.

The app listens on VPS loopback port 17860 and connects to Ollama through loopback port 11435. A new Kaggle session needs the Ollama process and reverse tunnel again. Check deployment status with `systemctl status relay-chat.service`. If the page says Kaggle is disconnected, check `curl http://127.0.0.1:11435/api/tags` on the VPS.

## Run on your PC

With the local SSH forward already listening on `127.0.0.1:11435`, run `python app/relay_chat.py` with Python 3.10 or newer. Open `http://127.0.0.1:7860` if your browser does not open automatically.
