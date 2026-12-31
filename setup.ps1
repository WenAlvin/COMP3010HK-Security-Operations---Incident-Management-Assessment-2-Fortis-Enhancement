# Fortis Desktop setup script (Windows)
# Usage:  right-click -> Run with PowerShell, or:  powershell -ExecutionPolicy Bypass -File setup.ps1
$ErrorActionPreference = "Stop"

function Invoke-Native {
    param([scriptblock]$Command)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { & $Command } finally { $ErrorActionPreference = $prev }
}

Write-Host ""
Write-Host "  Fortis - Cybersecurity Advisor : setup" -ForegroundColor Cyan
Write-Host "  ----------------------------------------" -ForegroundColor DarkGray

# 1. Python check
$py = $null
foreach ($c in @("python", "py")) {
    try {
        $v = & $c --version 2>$null
        if ($v -match "Python 3\.(1[0-4]|[0-9])") { $py = $c; break }
    } catch {}
}
if (-not $py) {
    Write-Host ""
    Write-Host "  [X] Python 3.10+ not found." -ForegroundColor Red
    Write-Host "      Install it from https://www.python.org/downloads/" -ForegroundColor Yellow
    Write-Host "      IMPORTANT: tick 'Add python.exe to PATH' in the installer." -ForegroundColor Yellow
    Read-Host "  Press Enter to exit"
    exit 1
}
Write-Host "  [ok] $(& $py --version)"

# 2. venv
Set-Location $PSScriptRoot
if (-not (Test-Path ".venv\Scripts\python.exe")) {
    Write-Host "  [..] Creating virtual environment (one-time)..."
    & $py -m venv .venv
    if ($LASTEXITCODE -ne 0) { Write-Host "  [X] venv creation failed" -ForegroundColor Red; Read-Host "  Press Enter to exit"; exit 1 }
} else {
    Write-Host "  [ok] Virtual environment exists"
}
$venvPy = ".\.venv\Scripts\python.exe"

# 3. dependencies (skipped when already present)
$probe = Invoke-Native { & $venvPy -c "import fastapi, chromadb, fitz, docx, pptx, openpyxl, reportlab, huggingface_hub, uvicorn, multipart, rank_bm25, matplotlib, webview, pytest" 2>$null }
if ($LASTEXITCODE -ne 0) {
    Write-Host "  [..] Installing dependencies (first run only, ~5 min)..."
    & $venvPy -m pip install --disable-pip-version-check -r requirements-dev.txt
    if ($LASTEXITCODE -ne 0) { Write-Host "  [X] Dependency install failed - check internet connection" -ForegroundColor Red; Read-Host "  Press Enter to exit"; exit 1 }
    Write-Host "  [ok] Dependencies installed"
} else {
    Write-Host "  [ok] Dependencies present"
}

# 4. llama-cpp-python: prebuilt CUDA wheel if GPU, else prebuilt CPU wheel
#    (never builds from source - that needs MSVC/CMake which we can't assume)
$marker = Join-Path $PSScriptRoot ".llama-cuda-ok"

# Import alone is not enough: some wheels import and then crash in
# llama_backend_init with an illegal CPU instruction. Probe in a child
# process so that crash cannot take setup down with it.
function Test-LlamaBackend {
    Invoke-Native { & $venvPy -c "import llama_cpp; llama_cpp.llama_backend_init()" 2>$null } | Out-Null
    return ($LASTEXITCODE -eq 0)
}
function Test-LlamaGpu {
    Invoke-Native { & $venvPy -c "import llama_cpp, sys; sys.exit(0 if llama_cpp.llama_supports_gpu_offload() else 1)" 2>$null } | Out-Null
    return ($LASTEXITCODE -eq 0)
}
function Remove-BrokenLlama {
    # Best-effort cleanup. pip warns on stderr when the package is absent;
    # that must not abort setup under EAP=Stop on PS 5.1.
    Invoke-Native { & $venvPy -m pip uninstall --disable-pip-version-check --yes llama_cpp_python 2>$null } | Out-Null
}
function Install-WorkingLlama([string]$IndexUrl) {
    # Latest first, then older wheels. A newer build can import and still
    # die during backend init on CPUs that lack the instructions it was built for.
    $specs = @("llama-cpp-python")
    foreach ($patch in 37..20) { $specs += "llama-cpp-python==0.3.$patch" }
    foreach ($spec in $specs) {
        Remove-BrokenLlama
        & $venvPy -m pip install --disable-pip-version-check --quiet --only-binary :all: $spec --extra-index-url $IndexUrl
        if (Test-LlamaBackend) { return $true }
        Write-Host "       $spec did not start on this CPU - trying an older wheel..."
    }
    return $false
}
function Sync-CudaMarker {
    if ((Test-LlamaBackend) -and (Test-LlamaGpu)) {
        New-Item -ItemType File -Path $marker -Force | Out-Null
    } elseif (Test-Path $marker) {
        Remove-Item $marker -Force
    }
}

$haveLlama = Test-LlamaBackend
if (-not $haveLlama) {
    $hasNvidia = $false
    try {
        $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
        if ($smi) { & nvidia-smi -L | Out-Null; if ($LASTEXITCODE -eq 0) { $hasNvidia = $true } }
    } catch {}

    Write-Host "  [..] Installing the local AI engine (llama.cpp, ~200 MB)..."
    $ok = $false

    if (Test-Path "$venvPy") {
        Remove-BrokenLlama
    }

    if ($hasNvidia) {
        Write-Host "       NVIDIA GPU detected - trying the CUDA wheel first..."
        if (Install-WorkingLlama "https://abetlen.github.io/llama-cpp-python/whl/cu124") {
            $ok = $true
            if (Test-LlamaGpu) {
                Write-Host "  [ok] Engine installed (GPU-accelerated)"
            } else {
                Write-Host "  [ok] Engine installed (CUDA wheel started, GPU offload unavailable)"
            }
        } else {
            Write-Host "       CUDA wheel failed to install or start - cleaning up and trying the CPU wheel..."
            Remove-BrokenLlama
        }
    }
    if (-not $ok) {
        Write-Host "       Trying the prebuilt CPU wheel (llama.cpp CPU index)..."
        if (Install-WorkingLlama "https://abetlen.github.io/llama-cpp-python/whl/cpu") {
            $ok = $true
            Write-Host "  [ok] Engine installed (CPU)"
        } else {
            Write-Host "       CPU wheel unavailable - cleaning up and trying PyPI (may build from source)..."
            Remove-BrokenLlama
        }
    }
    if (-not $ok) {
        $hasMsvc = $false
        try {
            $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
            if (Test-Path $vswhere) {
                $vs = Invoke-Native { & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null }
                if ($vs) { $hasMsvc = $true }
            }
            if (-not $hasMsvc -and (Get-Command cl.exe -ErrorAction SilentlyContinue)) { $hasMsvc = $true }
        } catch {}
        if ($hasMsvc) {
            Write-Host "       No prebuilt wheel - compiling from source with the detected MSVC toolchain (needs CMake+nmake)..."
            & $venvPy -m pip install --disable-pip-version-check --quiet llama-cpp-python
            if (Test-LlamaBackend) { $ok = $true }
        }
        if ($ok) {
            Write-Host "  [ok] Engine installed (CPU, built from source)"
        } else {
            Write-Host "  [X] No prebuilt llama-cpp-python wheel for $(& $py --version) on this system." -ForegroundColor Red
            Write-Host "      Options:" -ForegroundColor Yellow
            Write-Host "        1. Install Python 3.13 (has prebuilt wheels) and rerun setup." -ForegroundColor Yellow
            Write-Host "        2. Install Visual Studio Build Tools (Desktop development with C++) and rerun." -ForegroundColor Yellow
            Write-Host "        3. Use the community Windows wheel collection (cp314) from: llama-cpp-wheels on Hugging Face." -ForegroundColor Yellow
            Read-Host "  Press Enter to exit"
            exit 1
        }
    }
    Sync-CudaMarker
} else {
    Write-Host "  [ok] AI engine present"
    Sync-CudaMarker
}

# 5. offline self-test (fast, no model download)
Write-Host "  [..] Running offline sanity tests..."
$env:EMBEDDING_BACKEND = "hash-stub"
Invoke-Native { & $venvPy -m pytest desktop\tests\ -q --no-header 2>&1 } | Select-Object -Last 15
if ($LASTEXITCODE -ne 0) {
    Write-Host "  [X] Self-test failed - see output above" -ForegroundColor Red
    Read-Host "  Press Enter to exit"
    exit 1
}
Remove-Item Env:EMBEDDING_BACKEND -ErrorAction SilentlyContinue
Write-Host "  [ok] Self-tests passed"

Write-Host ""
Write-Host "  Setup complete. Starting Fortis..." -ForegroundColor Green
Write-Host "  (First chat message downloads the AI model - about 3.4 GB, one time.)"
Write-Host ""
& $venvPy desktop\app.py
