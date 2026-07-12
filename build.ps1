$ErrorActionPreference = "Stop"

$projectRoot = $PSScriptRoot
$sdkRoot = if ($env:ANDROID_SDK_ROOT) {
    $env:ANDROID_SDK_ROOT
} elseif ($env:ANDROID_HOME) {
    $env:ANDROID_HOME
} else {
    "C:\Environments\Android\SDK"
}

$ndkPath = if ($env:ANDROID_NDK_HOME) {
    $env:ANDROID_NDK_HOME
} elseif ($env:ANDROID_NDK_ROOT) {
    $env:ANDROID_NDK_ROOT
} else {
    $ndkRoot = Join-Path $sdkRoot "ndk"
    $latestNdk = Get-ChildItem -LiteralPath $ndkRoot -Directory |
        Sort-Object { [version]$_.Name } -Descending |
        Select-Object -First 1
    if (-not $latestNdk) {
        throw "Android NDK not found under $ndkRoot"
    }
    $latestNdk.FullName
}

$llvmBin = Join-Path $ndkPath "toolchains\llvm\prebuilt\windows-x86_64\bin"
if (-not (Test-Path -LiteralPath $llvmBin)) {
    throw "Android LLVM toolchain not found at $llvmBin"
}

$env:PATH = "$llvmBin;$env:PATH"
$env:LIBCLANG_PATH = $llvmBin

$targets = @(
    @{ target = "aarch64-linux-android"; abi = "arm64-v8a" },
    @{ target = "armv7-linux-androideabi"; abi = "armeabi-v7a" },
    @{ target = "x86_64-linux-android"; abi = "x86_64" }
)

Push-Location $projectRoot
try {
    foreach ($entry in $targets) {
        $abi = $entry.abi
        $target = $entry.target
        $ffmpegDir = Join-Path $projectRoot "ffmpeg-android-build\$abi"
        if (-not (Test-Path -LiteralPath $ffmpegDir)) {
            throw "FFmpeg Android build not found at $ffmpegDir"
        }
        $env:FFMPEG_DIR = $ffmpegDir

        Write-Host ">>> Building $abi ($target)..." -ForegroundColor Cyan
        cargo ndk -t $target --platform 29 build --release --package jni-bridge
        if ($LASTEXITCODE -ne 0) {
            throw "Rust Android build failed for $abi"
        }

        $source = Join-Path $projectRoot "target\$target\release\libjni_bridge.so"
        $destination = Join-Path $projectRoot "jniLibs\$abi"
        New-Item -ItemType Directory -Path $destination -Force | Out-Null
        Copy-Item -LiteralPath $source -Destination $destination -Force
        Write-Host "OK: copied $abi/libjni_bridge.so" -ForegroundColor Green
    }
} finally {
    Pop-Location
}
