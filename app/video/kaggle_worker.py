# Blender still to LTX-Video 2B. Outputs one original, silent, vertical test clip.
import base64
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

from PIL import Image
import requests
import torch

assert torch.cuda.is_available(), "Enable a Kaggle GPU accelerator, then rerun this cell."
print("GPU:", torch.cuda.get_device_name(0), flush=True)
job.mkdir(parents=True, exist_ok=True)
source = job / "original-still.png"
source.write_bytes(base64.b64decode(REFERENCE_PNG))
assert Image.open(source).size == (288, 512)

comfy = job / "ComfyUI"
if not (comfy / "main.py").exists():
    print("Downloading official ComfyUI...", flush=True)
    subprocess.run(["git", "clone", "--depth", "1", "--branch", "v0.3.60",
                    "https://github.com/Comfy-Org/ComfyUI.git", str(comfy)], check=True)
if not (job / "packages-ready").exists():
    print("Installing the ComfyUI dependencies...", flush=True)
    subprocess.run([sys.executable, "-m", "pip", "install", "-q", "--disable-pip-version-check",
                    "-r", str(comfy / "requirements.txt")], check=True)
    (job / "packages-ready").touch()

from huggingface_hub import hf_hub_download

checkpoint = "ltxv-2b-0.9.8-distilled.safetensors"
encoder = "t5xxl_fp16.safetensors"
for repo, filename, folder in (
    ("Lightricks/LTX-Video", checkpoint, "checkpoints"),
    ("comfyanonymous/flux_text_encoders", encoder, "text_encoders"),
):
    model_dir = comfy / "models" / folder
    model_dir.mkdir(parents=True, exist_ok=True)
    print(f"Preparing {filename}...", flush=True)
    hf_hub_download(repo_id=repo, filename=filename, local_dir=model_dir)

input_dir = comfy / "input"
input_dir.mkdir(exist_ok=True)
shutil.copyfile(source, input_dir / "original-still.png")
output_dir = job / "comfy-output"
output_dir.mkdir(exist_ok=True)

api = "http://127.0.0.1:8188"
http = requests.Session()
http.trust_env = False
graph = {
    "1": {"class_type": "CheckpointLoaderSimple", "inputs": {"ckpt_name": checkpoint}},
    "2": {"class_type": "CLIPLoader", "inputs": {"clip_name": encoder, "type": "ltxv", "device": "cpu"}},
    "3": {"class_type": "LoadImage", "inputs": {"image": "original-still.png"}},
    "4": {"class_type": "CLIPTextEncode", "inputs": {"clip": ["2", 0], "text":
        MOTION_PROMPT}},
    "5": {"class_type": "CLIPTextEncode", "inputs": {"clip": ["2", 0], "text":
        "distorted face, duplicated subject, extra limbs, morphing, floating objects, sudden "
        "camera shake, flicker, frame tearing, new characters, text, watermark"}},
    "6": {"class_type": "LTXVImgToVideo", "inputs": {"positive": ["4", 0], "negative": ["5", 0],
        "vae": ["1", 2], "image": ["3", 0], "width": 288, "height": 512, "length": 49,
        "batch_size": 1, "strength": 1.0}},
    "7": {"class_type": "LTXVConditioning", "inputs": {"positive": ["6", 0], "negative": ["6", 1],
        "frame_rate": 24.0}},
    "8": {"class_type": "KSamplerSelect", "inputs": {"sampler_name": "euler"}},
    "9": {"class_type": "LTXVScheduler", "inputs": {"steps": 12, "max_shift": 2.05,
        "base_shift": 0.95, "stretch": True, "terminal": 0.1, "latent": ["6", 2]}},
    "10": {"class_type": "SamplerCustom", "inputs": {"model": ["1", 0], "add_noise": True,
        "noise_seed": 31028, "cfg": 1.0, "positive": ["7", 0], "negative": ["7", 1],
        "sampler": ["8", 0], "sigmas": ["9", 0], "latent_image": ["6", 2]}},
    "11": {"class_type": "VAEDecode", "inputs": {"samples": ["10", 0], "vae": ["1", 2]}},
    "12": {"class_type": "SaveImage", "inputs": {"images": ["11", 0], "filename_prefix": "ltx_frame"}},
}

log_path = job / "comfy.log"
print("Starting local-only inference...", flush=True)
with log_path.open("w") as log:
    server = subprocess.Popen([sys.executable, "-u", str(comfy / "main.py"),
        "--listen", "127.0.0.1", "--port", "8188", "--disable-auto-launch",
        "--disable-xformers", "--use-pytorch-cross-attention", "--force-fp16",
        "--fp32-vae", "--output-directory", str(output_dir)], cwd=comfy,
        stdout=log, stderr=subprocess.STDOUT, env={**os.environ, "CUDA_VISIBLE_DEVICES": "0"})
try:
    for _ in range(75):
        if server.poll() is not None:
            raise RuntimeError("ComfyUI exited during startup.")
        try:
            if http.get(f"{api}/system_stats", timeout=2).ok:
                break
        except requests.RequestException:
            pass
        time.sleep(1)
    else:
        raise TimeoutError("ComfyUI did not start.")
    submitted = http.post(f"{api}/prompt", json={"prompt": graph}, timeout=30)
    if not submitted.ok:
        raise RuntimeError(f"Graph validation failed: {submitted.text[:3000]}")
    prompt_id = submitted.json()["prompt_id"]
    print(f"Generating 49 frames ({prompt_id})...", flush=True)

    began = time.monotonic()
    while time.monotonic() - began < 650:
        result = http.get(f"{api}/history/{prompt_id}", timeout=10).json().get(prompt_id)
        if result is not None:
            completion = result["status"]
            if completion["status_str"] != "success":
                raise RuntimeError(f"Inference failed: {str(completion)[-2600:]}")
            frames = result["outputs"]["12"]["images"]
            break
        time.sleep(4)
    else:
        raise TimeoutError("Video generation did not complete.")
except Exception:
    print(log_path.read_text(errors="replace")[-4500:], flush=True)
    raise
finally:
    server.terminate()
    try:
        server.wait(timeout=10)
    except subprocess.TimeoutExpired:
        server.kill()
        server.wait()

assert len(frames) == 49, f"Expected 49 frames, got {len(frames)}"
sequence = job / "sequence"
sequence.mkdir(exist_ok=True)
for index, frame in enumerate(frames):
    shutil.copyfile(output_dir / frame.get("subfolder", "") / frame["filename"],
                    sequence / f"{index:04d}.png")
clip = Path("/kaggle/working/2.5D-LTX-Video-Test.mp4")
subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
    "-framerate", "24", "-i", str(sequence / "%04d.png"), "-frames:v", "49",
    "-c:v", "libx264", "-crf", "23", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
    str(clip)], check=True)
print(f"Done: {clip.name} · 288 × 512 · 49 frames · {clip.stat().st_size:,} bytes", flush=True)
