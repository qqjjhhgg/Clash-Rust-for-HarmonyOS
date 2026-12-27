param([string]$Sdk = $env:DEVECO_SDK_HOME)
$ErrorActionPreference = 'Stop'
$native = (Resolve-Path "$Sdk/default/openharmony/native").Path
$bin = "$native/llvm/bin"
$env:CC_aarch64_unknown_linux_ohos = "$bin/clang.exe"
$env:AR_aarch64_unknown_linux_ohos = "$bin/llvm-ar.exe"
$env:CC_SHELL_ESCAPED_FLAGS = "1"
$unixNative = $native.Replace("\", "/")
$env:CFLAGS_aarch64_unknown_linux_ohos = "--target=aarch64-linux-ohos --sysroot=""$unixNative/sysroot"""
if (!$env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR = "$PSScriptRoot/core/target" }
Push-Location $PSScriptRoot
try {
    cargo build --locked --manifest-path core/Cargo.toml --release --target aarch64-unknown-linux-ohos
    if ($LASTEXITCODE) { throw 'Rust build failed' }
    $out = 'entry/libs/arm64-v8a'
    New-Item -ItemType Directory -Force $out | Out-Null
    & "$bin/clang.exe" --target=aarch64-linux-ohos "--sysroot=$native/sysroot" -fPIC -shared -O2  `
        entry/src/main/cpp/bridge.c "$env:CARGO_TARGET_DIR/aarch64-unknown-linux-ohos/release/libclashrust.a" `
        '-lace_napi.z' -ldl -lm -lunwind '-Wl,--exclude-libs,ALL' '-Wl,--gc-sections' '-Wl,-z,defs' `
        '-Wl,-z,max-page-size=16384' '-Wl,-soname,libclashrust.so' -s -o "$out/libclashrust.so"
    if ($LASTEXITCODE) { throw 'Native linking failed' }
} finally { Pop-Location }




