#!/usr/bin/env bash
# Fortis Desktop setup (macOS / Linux)
# Usage:  bash setup.sh
set -euo pipefail

echo ""
echo "  Fortis - Cybersecurity Advisor : setup"
echo "  ----------------------------------------"

# 1. Python check
PY=""
for c in python3 python; do
    if command -v "$c" >/dev/null 2>&1; then
        v="$("$c" --version 2>&1 | grep -oE 'Python 3\.[0-9]+' || true)"
        if [ -n "$v" ]; then PY="$c"; break; fi
    fi
done
if [ -z "$PY" ]; then
    echo "  [X] Python 3 not found. Install python3 (https://www.python.org/downloads/)"
    echo "      or via brew: brew install python"
    exit 1
fi
echo "  [ok] $("$PY" --version)"

# 2. venv
cd "$(dirname "$0")"
if [ ! -x ".venv/bin/python" ]; then
    echo "  [..] Creating virtual environment (one-time)..."
    "$PY" -m venv .venv
fi
echo "  [ok] Virtual environment ready"
VPY=".venv/bin/python"

# 3. dependencies
if ! "$VPY" -c "import fastapi, chromadb, fitz, docx, pptx, openpyxl, reportlab, huggingface_hub, uvicorn, multipart, rank_bm25, matplotlib, webview, pytest" >/dev/null 2>&1; then
    echo "  [..] Installing dependencies (first run only, ~5 min)..."
    "$VPY" -m pip install --disable-pip-version-check -r requirements-dev.txt || {
        echo "  [X] Dependency install failed - check internet connection"
        exit 1
    }
    echo "  [ok] Dependencies installed"
else
    echo "  [ok] Dependencies present"
fi

# 4. llama-cpp-python
#    Prebuilt wheels only, from the llama.cpp wheel indexes (PyPI has no
#    wheels for this package - just the sdist). macOS on Apple Silicon and
#    Linux get wheels from the CPU index; NVIDIA machines try CUDA first.
MARKER="$(dirname "$0")/.llama-cuda-ok"
# Import alone is not enough: a wheel can import and then crash in
# llama_backend_init. Probe in a child process so that crash stays contained.
llama_backend_ok() {
    "$VPY" -c "import llama_cpp; llama_cpp.llama_backend_init()" >/dev/null 2>&1
}
llama_gpu_ok() {
    "$VPY" -c "import llama_cpp, sys; sys.exit(0 if llama_cpp.llama_supports_gpu_offload() else 1)" >/dev/null 2>&1
}
install_working_llama() {
    index_url="$1"
    for spec in llama-cpp-python llama-cpp-python==0.3.37 llama-cpp-python==0.3.36 \
        llama-cpp-python==0.3.35 llama-cpp-python==0.3.34 llama-cpp-python==0.3.33 \
        llama-cpp-python==0.3.32 llama-cpp-python==0.3.31 llama-cpp-python==0.3.30 \
        llama-cpp-python==0.3.29 llama-cpp-python==0.3.28 llama-cpp-python==0.3.27 \
        llama-cpp-python==0.3.26 llama-cpp-python==0.3.25 llama-cpp-python==0.3.24 \
        llama-cpp-python==0.3.23 llama-cpp-python==0.3.22 llama-cpp-python==0.3.21 \
        llama-cpp-python==0.3.20; do
        "$VPY" -m pip uninstall --disable-pip-version-check --yes llama_cpp_python >/dev/null 2>&1 || true
        if "$VPY" -m pip install --disable-pip-version-check --quiet --only-binary :all: \
            "$spec" --extra-index-url "$index_url" && llama_backend_ok; then
            return 0
        fi
        echo "       $spec did not start on this CPU - trying an older wheel..."
    done
    return 1
}
sync_cuda_marker() {
    if llama_backend_ok && llama_gpu_ok; then
        touch "$MARKER"
    else
        rm -f "$MARKER"
    fi
}
if ! llama_backend_ok; then
    echo "  [..] Installing the local AI engine (llama.cpp)..."
    OK=0
    "$VPY" -m pip uninstall --disable-pip-version-check --yes llama_cpp_python >/dev/null 2>&1 || true
    if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
        echo "       NVIDIA GPU detected - trying the CUDA wheel first..."
        if install_working_llama https://abetlen.github.io/llama-cpp-python/whl/cu124; then
            OK=1
        else
            echo "       CUDA wheel failed to install or start - cleaning up and trying the CPU wheel..."
            "$VPY" -m pip uninstall --disable-pip-version-check --yes llama_cpp_python >/dev/null 2>&1 || true
        fi
    fi
    if [ "$OK" = "0" ]; then
        echo "       Trying the prebuilt CPU wheel (llama.cpp CPU index)..."
        if install_working_llama https://abetlen.github.io/llama-cpp-python/whl/cpu; then
            OK=1
        else
            echo "       CPU wheel unavailable - cleaning up..."
            "$VPY" -m pip uninstall --disable-pip-version-check --yes llama_cpp_python >/dev/null 2>&1 || true
        fi
    fi
    if [ "$OK" = "1" ]; then
        sync_cuda_marker
    else
        echo "  [X] No prebuilt llama-cpp-python wheel for this system."
        echo "      Options:"
        echo "        1. Install Visual Studio Build Tools / build-essential + CMake and rerun (builds from source)."
        echo "        2. Check https://abetlen.github.io/llama-cpp-python/whl/ for available wheels."
        exit 1
    fi
else
    echo "  [ok] AI engine present"
    sync_cuda_marker
fi

# 5. offline self-test
echo "  [..] Running offline sanity tests..."
EMBEDDING_BACKEND=hash-stub "$VPY" -m pytest desktop/tests/ -q --no-header | tail -n 15 || {
    echo "  [X] Self-test failed - see output above"
    exit 1
}
echo "  [ok] Self-tests passed"

echo ""
echo "  Setup complete. Starting Fortis..."
echo "  (First chat message downloads the AI model - about 3.4 GB, one time.)"
echo ""
exec "$VPY" desktop/app.py
