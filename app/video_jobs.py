"""Run one Blender and Kaggle video job at a time for this Relay Chat instance."""

import base64
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
from textwrap import indent
import threading
import time

ASSETS = Path(__file__).resolve().parent / "video"
JOB_ID = r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}"
KAGGLE_FILE = "2.5D-LTX-Video-Test.mp4"
TERMINAL = {"done", "failed"}


class VideoJobs:
    def __init__(self, root):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.cli = os.environ.get("RELAY_KAGGLE_CLI", "/opt/relay-chat/kaggle/bin/kaggle")
        self.owner = os.environ.get("RELAY_KAGGLE_USER", "")
        self.token_path = Path(os.environ.get("CREDENTIALS_DIRECTORY", "/nonexistent")) / "kaggle-token"
        self.lock = threading.Lock()
        self.active = None
        for path in self.root.glob("*/status.json"):
            job = self.get(path.parent.name)
            if job and job["state"] not in TERMINAL:
                self.update(job, "failed", "Relay Chat restarted during the render. Check the Kaggle notebook if it was submitted.")

    @classmethod
    def from_environment(cls):
        root = os.environ.get("RELAY_VIDEO_DIR")
        return cls(root) if root else None

    def options(self):
        missing = [tool for tool in ("blender", "ffmpeg", "ffprobe") if not shutil.which(tool)]
        kaggle_missing = []
        if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_-]{1,63}", self.owner):
            kaggle_missing.append("Kaggle username")
        if not os.access(self.cli, os.X_OK):
            kaggle_missing.append("Kaggle CLI")
        if not self.token_path.is_file() or not os.access(self.token_path, os.R_OK):
            kaggle_missing.append("Kaggle API token")
        options = {"demo": not missing, "kaggle": not (missing or kaggle_missing)}
        if missing:
            options["missing"] = missing
        if kaggle_missing:
            options["kaggleMissing"] = kaggle_missing
        return options

    def get(self, job_id):
        if not re.fullmatch(JOB_ID, job_id):
            return None
        path = self.root / job_id / "status.json"
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return None

    def update(self, job, state, message):
        job.update(state=state, message=message)
        path = self.root / job["id"] / "status.json"
        temp = path.with_suffix(".tmp")
        temp.write_text(json.dumps(job), encoding="utf-8")
        temp.replace(path)

    def start(self, payload):
        job_id = payload.get("id")
        mode = payload.get("mode")
        prompt = payload.get("prompt")
        if not isinstance(job_id, str) or not re.fullmatch(JOB_ID, job_id):
            raise ValueError("Invalid video request ID.")
        if mode not in ("demo", "kaggle"):
            raise ValueError("Choose the demo or a Kaggle render.")
        if not isinstance(prompt, str) or not prompt.strip() or len(prompt) > 1800:
            raise ValueError("Enter a motion prompt of up to 1,800 characters.")
        if not self.options()[mode]:
            raise ValueError("Video setup is incomplete on the VPS. Check the upgrade instructions.")

        with self.lock:
            existing = self.get(job_id)
            if existing:
                return existing
            if self.active:
                raise RuntimeError("A video is already rendering. Wait for it to finish.")
            folder = self.root / job_id
            folder.mkdir(exist_ok=True, mode=0o700)
            job = {"id": job_id, "mode": mode}
            self.update(job, "queued", "Queued for Blender.")
            self.active = job_id
            threading.Thread(target=self.run, args=(job, prompt.strip()), daemon=True).start()
            return self.get(job_id)

    def run(self, job, prompt):
        folder = self.root / job["id"]
        output = folder / "output"
        try:
            self.update(job, "blender", "Blender is rendering the opening and closing shots on your VPS.")
            with (folder / "render.log").open("w") as log:
                subprocess.run(
                    ["bash", ASSETS / "render.sh", output], stdout=log, stderr=subprocess.STDOUT,
                    timeout=900, check=True,
                )
            args = ["bash", ASSETS / "assemble.sh", output]
            if job["mode"] == "kaggle":
                args.append(self.generate(job, prompt, folder, output / "ltx-input.png"))
            self.update(job, "assembling", "FFmpeg is assembling the three shots.")
            with (folder / "assemble.log").open("w") as log:
                subprocess.run(args, stdout=log, stderr=subprocess.STDOUT, timeout=120, check=True)
            final = output / "short.mp4"
            shutil.move(final, folder / "short.mp4")
            shutil.rmtree(output / "frames", ignore_errors=True)
            with self.lock:
                self.active = None
                self.update(job, "done", "Your video is ready.")
        except Exception:
            stage = job["state"]
            with (folder / "worker.log").open("a") as log:
                # Tracebacks or service output can contain private data. Store only the stage.
                log.write(f"Failed at {stage}. See the render or assembly log or the private Kaggle notebook.\n")
            messages = {
                "blender": "Blender failed on the VPS. Check the render log under the video job directory.",
                "submitting": "Kaggle could not confirm the submission. Check your token, GPU access, and the private notebook.",
                "kaggle": "The Kaggle render failed or timed out. Check the private notebook for its status and logs.",
                "downloading": "Kaggle finished, but Relay Chat could not download a valid MP4. Check the notebook outputs.",
                "assembling": "FFmpeg could not assemble the shots. Check the assembly log under the video job directory.",
            }
            with self.lock:
                self.active = None
                self.update(job, "failed", messages.get(stage, "The video job failed."))

    def kaggle(self, *args):
        env = {**os.environ, "KAGGLE_API_TOKEN": self.token_path.read_text().strip()}
        result = subprocess.run(
            [self.cli, "kernels", *args], env=env, capture_output=True, encoding="utf-8",
            errors="replace", timeout=180,
        )
        if result.returncode:
            raise RuntimeError("Kaggle command failed.")
        return result.stdout

    def generate(self, job, prompt, folder, still):
        # A unique private notebook keeps results separate from prior jobs and the Qwen notebook.
        slug = "relay-video-" + job["id"]
        kernel = f"{self.owner}/{slug}"
        job["notebook"] = f"https://www.kaggle.com/code/{kernel}"
        self.update(job, "submitting", "Submitting the Blender still to a private Kaggle GPU notebook.")
        notebook_folder = folder / "kaggle"
        notebook_folder.mkdir()
        build_notebook(notebook_folder, kernel, still, prompt)
        self.kaggle("push", "-p", notebook_folder, "--accelerator", "NvidiaTeslaT4", "--timeout", "3600")
        self.update(job, "kaggle", "Kaggle is preparing the GPU job and generating the middle shot.")
        deadline = time.monotonic() + 4500
        while time.monotonic() < deadline:
            time.sleep(15)
            try:
                status = self.kaggle("status", kernel)
            except (RuntimeError, subprocess.TimeoutExpired):
                continue
            match = re.search(r'has status "?([\w.]+)', status, re.IGNORECASE)
            state = match[1].rsplit(".", 1)[-1].lower() if match else ""
            if state in ("error", "failed", "cancelled", "canceled"):
                raise RuntimeError("Kaggle execution failed.")
            if state == "complete":
                break
        else:
            raise TimeoutError("Kaggle did not finish in time.")
        self.update(job, "downloading", "Downloading the generated MP4 from Kaggle.")
        download = notebook_folder / "download"
        download.mkdir()
        self.kaggle("output", kernel, "-p", download, "--file-pattern", rf"^{re.escape(KAGGLE_FILE)}$")
        clip = download / KAGGLE_FILE
        check = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=codec_name",
             "-of", "csv=p=0", clip], capture_output=True, text=True, timeout=30, check=True,
        )
        if check.stdout.strip() != "h264":
            raise ValueError("Unexpected Kaggle output.")
        return clip


def build_notebook(folder, kernel, still, prompt):
    metadata = {
        "id": kernel, "title": kernel.split("/")[1], "code_file": "render.ipynb",
        "language": "python", "kernel_type": "notebook", "is_private": True,
        "enable_gpu": True, "enable_internet": True,
        "dataset_sources": [], "competition_sources": [], "kernel_sources": [], "model_sources": [],
    }
    (folder / "kernel-metadata.json").write_text(json.dumps(metadata), encoding="utf-8")
    reference = base64.b64encode(still.read_bytes()).decode("ascii")
    source = (
        "from pathlib import Path\nimport tempfile\n"
        f"REFERENCE_PNG = {reference!r}\n"
        f"MOTION_PROMPT = {prompt!r}\n"
        "with tempfile.TemporaryDirectory(prefix='relay-ltx-', dir='/kaggle/working') as scratch:\n"
        "    job = Path(scratch)\n"
        + indent((ASSETS / "kaggle_worker.py").read_text(encoding="utf-8"), "    ")
    )
    notebook = {
        "nbformat": 4, "nbformat_minor": 5,
        "metadata": {"kernelspec": {"display_name": "Python 3", "language": "python", "name": "python3"}},
        "cells": [{"id": "render", "cell_type": "code", "metadata": {}, "execution_count": None,
                   "outputs": [], "source": source.splitlines(keepends=True)}],
    }
    (folder / "render.ipynb").write_text(json.dumps(notebook), encoding="utf-8")
