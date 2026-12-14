# Relay Chat

Relay Chat is a browser interface for Ollama. It includes streaming replies, stop and retry, model selection, a Qwen thinking toggle, and chat history saved in the browser.

## Deploy on a VPS by public IPv4 address

On a Debian or Ubuntu VPS with Nginx and systemd, run the installer with the public IPv4 address. Substitute your VPS IP for `YOUR_VPS_IP` throughout these commands.

```bash
sudo bash deploy/install.sh YOUR_VPS_IP
```

The app uses HTTPS on port 8443. The installer generates a dedicated local CA and an IP certificate, and discards the CA signing key. It reuses your Relay Chat password if you already set one. Ports 80 and 443 are outside the app's listener. Allow TCP 8443 in your hosting firewall if needed.

Before opening the page on Windows, open a second PowerShell window and download the public CA certificate via your existing SSH account:

```powershell
scp root@YOUR_VPS_IP:/etc/relay-chat/ip-tls/YOUR_VPS_IP/ca.cer "$env:TEMP
elay-chat-ca.cer"
Get-FileHash "$env:TEMP
elay-chat-ca.cer" -Algorithm SHA256
```

Compare the hash with the SHA-256 fingerprint printed by the installer, ignoring colons and case. On your own PC, trust that CA certificate in your Windows user account:

```powershell
Import-Certificate -FilePath "$env:TEMP
elay-chat-ca.cer" -CertStoreLocation Cert:\CurrentUser\Root
```

Open `https://YOUR_VPS_IP:8443` and sign in as `relay`. Keep the Kaggle reverse tunnel connected to the VPS at `127.0.0.1:11435`. The generated server certificate lasts one year. If you rerun the installer after expiration, it generates a new CA certificate to verify and import.

If you already have a publicly trusted IP certificate, pass its full chain and private key paths as the second and third installer arguments. A certificate generated for a DNS hostname does not cover the IP.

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

## Render video from Relay Chat

The optional VPS upgrade adds two chat modes. **Video demo** renders two Blender shots, uses the bundled LTX clip for the middle shot, and returns a downloadable MP4. **Video on Kaggle** uses your motion prompt to generate a new middle shot in a private Kaggle notebook. The sample is a silent vertical short set in a miniature museum.

On the VPS, from this checkout, run:

```bash
sudo bash deploy/install-video.sh
```

Refresh the existing Relay Chat page and choose **Video demo**. The service must already be running, and Blender, FFmpeg, and FFprobe must be installed in a system-wide location visible to the service. On Debian, `sudo apt-get install blender ffmpeg` provides these tools.

To enable new Kaggle renders, run the installer with your Kaggle profile username:

```bash
sudo bash deploy/install-video.sh YOUR_KAGGLE_USERNAME
```

Enter your Kaggle API token at the hidden VPS terminal prompt. If the token is already in a file on the VPS, pass that file as the second argument:

```bash
sudo bash deploy/install-video.sh YOUR_KAGGLE_USERNAME "$HOME/.kaggle/access_token"
```

The installer copies the token into the root-only Relay Chat credential file. Pass the token file again after updating it to replace the service's saved token. Runs without a token file reuse the saved token.

If Debian is missing virtual environment support, install `python3-venv` first. Refresh Relay Chat, select **Video on Kaggle**, then send a motion prompt such as “Slowly push toward the globe and keep both subjects in frame.” The job status and **Download MP4** appear in the chat. New generations require Kaggle GPU access and internet enabled for notebook runs.

## Run on your PC

With the local SSH forward already listening on `127.0.0.1:11435`, run `python app/relay_chat.py` with Python 3.10 or newer. Open `http://127.0.0.1:7860` if your browser does not open automatically.
