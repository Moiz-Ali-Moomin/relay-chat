"""Serve the local Relay Chat UI and forward its requests to Ollama over SSH."""

import argparse
import http.client
import json
import re
import shutil
import socket
import threading
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

from video_jobs import JOB_ID, VideoJobs

LOOPBACK = "127.0.0.1"
WEB = Path(__file__).resolve().parent / "web"
ASSETS = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/app.css": ("app.css", "text/css; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
}
MAX_BODY = 1024 * 1024
MAX_EVENT = 256 * 1024
REQUEST_ID = re.compile(r"[a-f0-9-]{36}")
CONNECT_ERROR = (
    "Could not reach Ollama on your PC. Start the SSH tunnel and check that "
    "the Kaggle session and its VPS tunnel are running."
)


class RelayServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, port, ollama_port):
        self.ollama_port = ollama_port
        self.generations = {}
        self.lock = threading.Lock()
        self.videos = VideoJobs.from_environment()
        super().__init__((LOOPBACK, port), RelayHandler)
        self.host = f"{LOOPBACK}:{self.server_port}"
        self.origin = f"http://{self.host}"

    def register(self, request_id, upstream_socket):
        with self.lock:
            if request_id in self.generations or len(self.generations) >= 4:
                return False
            self.generations[request_id] = upstream_socket
            return True

    def forget(self, request_id):
        with self.lock:
            self.generations.pop(request_id, None)

    def stop(self, request_id):
        with self.lock:
            upstream_socket = self.generations.get(request_id)
            if upstream_socket is not None:
                try:
                    upstream_socket.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass


class RelayHandler(BaseHTTPRequestHandler):
    def log_message(self, format_string, *args):
        # Avoid printing prompts or model output to the launcher window.
        pass

    def response_headers(self, status, content_type, length=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        if length is not None:
            self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'self'; style-src 'self'; "
            "connect-src 'self'; img-src 'self'; base-uri 'none'; "
            "form-action 'self'; frame-ancestors 'none'",
        )
        self.end_headers()

    def json_response(self, status, payload):
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.response_headers(status, "application/json; charset=utf-8", len(data))
        self.wfile.write(data)

    def trusted_request(self, write=False):
        if self.headers.get("Host") != self.server.host:
            self.json_response(403, {"error": "Open Relay Chat at its 127.0.0.1 address."})
            return False
        if write and self.headers.get("Origin") != self.server.origin:
            self.json_response(403, {"error": "Open the local Relay Chat page to send requests."})
            return False
        return True

    def do_GET(self):
        if not self.trusted_request():
            return
        path = urlsplit(self.path).path
        if path == "/api/models":
            self.get_models()
        elif path == "/api/video":
            options = self.server.videos.options() if self.server.videos else {
                "demo": False, "kaggle": False, "missing": ["Video job storage configuration"],
            }
            self.json_response(200, options)
        elif match := re.fullmatch(rf"/api/video/({JOB_ID})(/file)?", path):
            self.get_video(*match.groups())
        elif path in ASSETS:
            filename, content_type = ASSETS[path]
            data = (WEB / filename).read_bytes()
            self.response_headers(200, content_type, len(data))
            self.wfile.write(data)
        else:
            self.json_response(404, {"error": "Page not found."})

    def get_video(self, job_id, download):
        videos = self.server.videos
        job = videos.get(job_id) if videos else None
        if not job or (download and job["state"] != "done"):
            self.json_response(404, {"error": "Video is still rendering or could not be found."})
            return
        if not download:
            self.json_response(200, job)
            return
        path = videos.root / job_id / "short.mp4"
        try:
            handle = path.open("rb")
        except FileNotFoundError:
            self.json_response(404, {"error": "The video file is unavailable."})
            return
        with handle:
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(path.stat().st_size))
            self.send_header("Content-Disposition", 'attachment; filename="relay-short.mp4"')
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            try:
                shutil.copyfileobj(handle, self.wfile)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def read_request(self):
        if self.headers.get_content_type() != "application/json":
            raise ValueError("Send a JSON request.")
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 < length <= MAX_BODY:
            raise ValueError("The request is empty or this chat is too long. Start a new chat.")
        payload = json.loads(self.rfile.read(length))
        if not isinstance(payload, dict):
            raise ValueError("Invalid request.")
        return payload

    def do_POST(self):
        if not self.trusted_request(write=True):
            return
        try:
            payload = self.read_request()
            path = urlsplit(self.path).path
            if path == "/api/video":
                if not self.server.videos:
                    self.json_response(503, {"error": "Video setup is incomplete on the VPS."})
                    return
                try:
                    job = self.server.videos.start(payload)
                except RuntimeError as error:
                    self.json_response(409, {"error": str(error)})
                    return
                self.json_response(202, job)
                return
            request_id = payload.get("requestId")
            if not isinstance(request_id, str) or not REQUEST_ID.fullmatch(request_id):
                raise ValueError("Invalid request ID.")
            if path == "/api/stop":
                self.server.stop(request_id)
                self.json_response(200, {"ok": True})
                return
            if path != "/api/chat":
                self.json_response(404, {"error": "Page not found."})
                return
            chat = self.validate_chat(payload)
        except (ValueError, UnicodeError) as error:
            self.json_response(400, {"error": str(error)})
            return
        self.send_chat(request_id, chat)

    @staticmethod
    def validate_chat(payload):
        model = payload.get("model")
        messages = payload.get("messages")
        think = payload.get("think", False)
        if not isinstance(model, str) or not model or len(model) > 160:
            raise ValueError("Choose a model.")
        if not isinstance(messages, list) or not 1 <= len(messages) <= 400:
            raise ValueError("Add a message or start a new chat.")
        if type(think) is not bool:
            raise ValueError("Invalid thinking setting.")

        checked = []
        for message in messages:
            if not isinstance(message, dict) or message.get("role") not in ("user", "assistant"):
                raise ValueError("Invalid message role.")
            content = message.get("content")
            if not isinstance(content, str) or not content.strip():
                raise ValueError("Messages need text.")
            checked.append({"role": message["role"], "content": content})
        return {"model": model, "messages": checked, "stream": True, "think": think}

    def get_models(self):
        upstream = http.client.HTTPConnection(LOOPBACK, self.server.ollama_port, timeout=5)
        try:
            upstream.request("GET", "/api/tags")
            with upstream.getresponse() as response:
                if response.status != 200:
                    raise OSError(f"Ollama returned HTTP {response.status}.")
                payload = json.loads(response.read(MAX_BODY))
                names = list(dict.fromkeys(model["name"] for model in payload["models"]))
                if not all(isinstance(name, str) for name in names):
                    raise ValueError("Invalid model name.")
        except (OSError, http.client.HTTPException, ValueError, KeyError, TypeError):
            self.json_response(502, {"error": CONNECT_ERROR})
            return
        finally:
            upstream.close()
        self.json_response(200, {"models": names})

    def event(self, payload):
        line = json.dumps(payload, ensure_ascii=False).encode("utf-8") + b"\n"
        self.wfile.write(line)
        self.wfile.flush()

    def send_chat(self, request_id, chat):
        upstream = http.client.HTTPConnection(LOOPBACK, self.server.ollama_port, timeout=5)
        try:
            upstream.connect()
            upstream_socket = upstream.sock
            upstream_socket.settimeout(240)
        except OSError:
            upstream.close()
            self.json_response(502, {"error": CONNECT_ERROR})
            return
        if not self.server.register(request_id, upstream_socket):
            upstream.close()
            self.json_response(429, {"error": "Too many active replies. Wait for one to finish."})
            return

        try:
            self.response_headers(200, "application/x-ndjson; charset=utf-8")
            try:
                upstream.request(
                    "POST", "/api/chat", json.dumps(chat), {"Content-Type": "application/json"}
                )
                with upstream.getresponse() as response:
                    self.forward_reply(response)
            except (OSError, http.client.HTTPException, ValueError):
                self.event({"error": "The reply was interrupted. Check SSH and Kaggle, then retry."})
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            self.server.forget(request_id)
            upstream.close()

    def forward_reply(self, response):
        if response.status != 200:
            raw = response.read(MAX_EVENT)
            try:
                error = json.loads(raw).get("error")
            except (ValueError, AttributeError):
                error = None
            self.event({"error": error if isinstance(error, str) else f"Ollama returned HTTP {response.status}."})
            return

        while True:
            line = response.readline(MAX_EVENT + 1)
            if not line:
                self.event({"error": "Ollama disconnected before finishing the reply. Try again."})
                return
            if len(line) > MAX_EVENT:
                raise ValueError("Ollama sent an oversized event.")
            if not line.strip():
                continue
            chunk = json.loads(line)
            if not isinstance(chunk, dict):
                raise ValueError("Invalid Ollama response.")
            self.event(chunk)
            if chunk.get("done") or chunk.get("error"):
                return


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=7860)
    parser.add_argument("--ollama-port", type=int, default=11435)
    parser.add_argument("--no-browser", action="store_true")
    args = parser.parse_args()
    try:
        server = RelayServer(args.port, args.ollama_port)
    except OSError as error:
        parser.exit(1, f"Could not start Relay Chat on port {args.port}: {error}\n")
    with server:
        print(f"Relay Chat: {server.origin}\nKeep this window open. Press Ctrl+C to stop.", flush=True)
        if not args.no_browser:
            threading.Thread(target=webbrowser.open, args=(server.origin,), daemon=True).start()
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
