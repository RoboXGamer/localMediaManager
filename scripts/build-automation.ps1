$ErrorActionPreference = 'Stop'
Push-Location (Split-Path $PSScriptRoot -Parent)
try {
    $sdk = Join-Path (Get-Location) '.hutch/devkit/zig-sdk/electrobun.zig'
    if (!(Test-Path -LiteralPath $sdk)) {
        throw 'Run hutch electrobun prepare first to install the pinned SDK/toolchain.'
    }
    $compiler = Join-Path $env:USERPROFILE '.hutch/toolchains/zig/0.17.0/windows-x64/zig.exe'
    if (!(Test-Path -LiteralPath $compiler)) { $compiler = (Get-Command zig -ErrorAction Stop).Source }
    if ((& $compiler version) -ne '0.17.0') { throw 'Zig 0.17.0 is required.' }
    & $compiler build automation '-Dtarget=x86_64-windows-gnu' '-Dcpu=baseline' '-Doptimize=ReleaseSafe' "-Delectrobun-sdk=$sdk" --prefix build/automation
    if ($LASTEXITCODE -ne 0) { throw 'Automation binary build failed.' }
} finally {
    Pop-Location
}
