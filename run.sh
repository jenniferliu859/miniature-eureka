#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------
# Configuration
# ---------------------------------------------------------
TXT_URL="${TXT_URL:-$(buildkite-agent meta-data get txt-url)}"
WORK_DIR="$(pwd)/work"
DL_DIR="${WORK_DIR}/downloads"
EXTRACT_DIR="${WORK_DIR}/extracted"
TXT_FILE="${WORK_DIR}/links.txt"

export FILEMIRAGE_API_TOKEN="${FILEMIRAGE_API_TOKEN:-EQ2H-1YVE-YXJU-VEI3}"
export UPLOAD_DIR="$EXTRACT_DIR"

mkdir -p "$DL_DIR" "$EXTRACT_DIR"

echo "=== 1. Fetching links list from: $TXT_URL ==="
curl -fSL "$TXT_URL" -o "$TXT_FILE"

echo "=== 2. Downloading links ==="
while IFS= read -r url || [[ -n "$url" ]]; do
  url="$(echo "$url" | tr -d '\r' | xargs)"
  [[ -z "$url" || "$url" == \#* ]] && continue

  echo "--> Downloading: $url"
  (
    cd "$DL_DIR"
    curl -fSLJO --progress-bar "$url" || wget --content-disposition "$url"
  )
done < "$TXT_FILE"

echo "=== 3. Extracting archives ==="
shopt -s nullglob
for file in "$DL_DIR"/*; do
  [[ -f "$file" ]] || continue
  filename="$(basename "$file")"

  case "$file" in
    *.zip)
      echo "--> Unzipping: $filename"
      unzip -o "$file" -d "$EXTRACT_DIR"
      ;;
    *.tar.gz|*.tgz|*.tar.xz|*.tar.bz2|*.tar)
      echo "--> Extracting tar: $filename"
      tar -xf "$file" -C "$EXTRACT_DIR"
      ;;
    *.7z)
      echo "--> Extracting 7z: $filename"
      7z x -y "$file" -o"$EXTRACT_DIR"
      ;;
    *)
      echo "--> Non-archive file, moving directly: $filename"
      mv "$file" "$EXTRACT_DIR/"
      ;;
  esac
done
shopt -u nullglob

echo "📤 Running Parallel Multi-Threaded Uploads to Filemirage..."
/usr/bin/python3 -u - << 'EOF'
import os
import re
import time
import fcntl
import subprocess
from concurrent.futures import ThreadPoolExecutor
import requests
from natsort import natsorted

FILEMIRAGE_API_TOKEN = os.getenv("FILEMIRAGE_API_TOKEN", "EQ2H-1YVE-YXJU-VEI3")
FOLDER_PATH = os.getenv("UPLOAD_DIR", "work/extracted")
MAX_WORKERS = int(os.getenv("MAX_WORKERS", "4"))

try:
    srv_res = requests.get("https://filemirage.com/api/servers", timeout=10).json()
    SERVER = srv_res["data"]["server"]
except Exception as e:
    print(f"❌ Failed to fetch Filemirage server: {e}", flush=True)
    raise SystemExit(1)


def upload_single_file(file_path):
    filename = os.path.basename(file_path)
    clean_filename = re.sub(r"[,;]", "_", filename)
    if clean_filename != filename:
        new_file_path = os.path.join(os.path.dirname(file_path), clean_filename)
        os.rename(file_path, new_file_path)
        file_path = new_file_path
        filename = clean_filename

    file_size_mb = os.path.getsize(file_path) / (1024 * 1024)
    print(f"⬆️ [START] Uploading: {filename} ({file_size_mb:.2f} MB)", flush=True)

    curl_cmd = [
        "curl", "-X", "POST",
        f"{SERVER}/upload.php",
        "-H", f"Authorization: Bearer {FILEMIRAGE_API_TOKEN}",
        "-F", f"file=@{file_path}",
        "--max-time", "3600",
    ]

    proc = subprocess.Popen(curl_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    fd = proc.stderr.fileno()
    fl = fcntl.fcntl(fd, fcntl.F_GETFL)
    fcntl.fcntl(fd, fcntl.F_SETFL, fl | os.O_NONBLOCK)

    last_print_time = time.time()
    buffer = b""

    while proc.poll() is None:
        try:
            chunk = proc.stderr.read(1024)
            if chunk:
                buffer += chunk
                if b"\r" in buffer or b"\n" in buffer:
                    lines = buffer.replace(b"\r", b"\n").split(b"\n")
                    buffer = lines[-1]
                    valid_lines = [
                        line.decode("utf-8", errors="ignore").strip()
                        for line in lines[:-1]
                        if line.strip()
                    ]
                    if valid_lines and time.time() - last_print_time >= 30:
                        print(f"📤 Progress [{filename[:25]}]: {valid_lines[-1]}", flush=True)
                        last_print_time = time.time()
        except Exception:
            pass
        time.sleep(0.5)

    stdout, stderr = proc.communicate()
    if proc.returncode == 0:
        out_msg = stdout.decode("utf-8", errors="ignore").strip()
        print(f"✅ Finished uploading {filename}: {out_msg}", flush=True)
    else:
        err_msg = stderr.decode("utf-8", errors="ignore").strip() if stderr else "Unknown error"
        print(f"❌ Curl Error uploading {filename}: {err_msg}", flush=True)


if os.path.exists(FOLDER_PATH):
    upload_queue = []
    for root, dirs, files in os.walk(FOLDER_PATH):
        for filename in files:
            if any(ext in filename for ext in [".!qB", ".part", ".aria2"]):
                continue
            upload_queue.append(os.path.join(root, filename))

    upload_queue = natsorted(upload_queue)

    if upload_queue:
        print(f"🚀 Launching {MAX_WORKERS} parallel upload workers for {len(upload_queue)} files...", flush=True)
        with ThreadPoolExecutor(max_workers=MAX_WORKERS) as executor:
            executor.map(upload_single_file, upload_queue)
    else:
        print("ℹ️ No files available to upload.", flush=True)
EOF
