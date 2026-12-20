# Helper for cross-compiling Horizon crates to HarmonyOS / OpenHarmony.
# Uses positional args ($args) instead of `param(...)` so flags like `-p` pass
# straight through to cargo without colliding with PowerShell common parameters.
# Usage:
#   .\scripts\cargo-ohos.ps1 aarch64 build --profile fast --no-default-features -p horizon-ohos
#   .\scripts\cargo-ohos.ps1 x86_64  check --no-default-features -p horizon-client
# Optional env: HORIZON_OHOS_SONAME (default: libhorizon_ohos.so)

$ErrorActionPreference = 'Stop'
if ($args.Count -lt 2) {
    Write-Error 'Usage: cargo-ohos.ps1 <aarch64|x86_64> <cargo args...>'
    exit 2
}

$arch = [string]$args[0]
$cargoArgs = if ($args.Count -gt 1) { $args[1..($args.Count - 1)] } else { @() }

$ndk = 'D:\horizon-ohos\ndk'
switch ($arch) {
    'aarch64' {
        $triple = 'aarch64-unknown-linux-ohos'
        $clangTarget = 'aarch64-linux-ohos'
        $env:CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER = "$ndk\llvm\bin\clang.exe"
        $env:CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_AR = "$ndk\llvm\bin\llvm-ar.exe"
        $env:CC_aarch64_unknown_linux_ohos = "$ndk\llvm\bin\clang.exe"
        $env:CXX_aarch64_unknown_linux_ohos = "$ndk\llvm\bin\clang++.exe"
        $env:AR_aarch64_unknown_linux_ohos = "$ndk\llvm\bin\llvm-ar.exe"
        $env:CFLAGS_aarch64_unknown_linux_ohos = "--target=$clangTarget --sysroot=$ndk\sysroot"
        $env:CXXFLAGS_aarch64_unknown_linux_ohos = "--target=$clangTarget --sysroot=$ndk\sysroot"
    }
    'x86_64' {
        $triple = 'x86_64-unknown-linux-ohos'
        $clangTarget = 'x86_64-linux-ohos'
        $env:CARGO_TARGET_X86_64_UNKNOWN_LINUX_OHOS_LINKER = "$ndk\llvm\bin\clang.exe"
        $env:CARGO_TARGET_X86_64_UNKNOWN_LINUX_OHOS_AR = "$ndk\llvm\bin\llvm-ar.exe"
        $env:CC_x86_64_unknown_linux_ohos = "$ndk\llvm\bin\clang.exe"
        $env:CXX_x86_64_unknown_linux_ohos = "$ndk\llvm\bin\clang++.exe"
        $env:AR_x86_64_unknown_linux_ohos = "$ndk\llvm\bin\llvm-ar.exe"
        $env:CFLAGS_x86_64_unknown_linux_ohos = "--target=$clangTarget --sysroot=$ndk\sysroot"
        $env:CXXFLAGS_x86_64_unknown_linux_ohos = "--target=$clangTarget --sysroot=$ndk\sysroot"
    }
    default {
        Write-Error "Unsupported arch '$arch'. Expected 'aarch64' or 'x86_64'."
        exit 2
    }
}

$rustflags = @(
    '-C', "link-arg=--target=$clangTarget",
    '-C', "link-arg=--sysroot=$ndk\sysroot",
    '-C', 'link-arg=-fuse-ld=lld'
)
$soname = if ($env:HORIZON_OHOS_SONAME) { $env:HORIZON_OHOS_SONAME } else { 'libhorizon_ohos.so' }
if ($soname -ne 'none') {
    $rustflags += @('-C', "link-arg=-Wl,-soname,$soname")
}

$sep = [char]0x1f
$env:CARGO_ENCODED_RUSTFLAGS = ($rustflags -join $sep)

Push-Location 'D:\horizon-ohos\upstream\horizon'
try {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & cargo @cargoArgs --target $triple
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    exit $code
} finally {
    Pop-Location
}
