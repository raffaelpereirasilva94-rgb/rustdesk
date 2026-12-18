# Build the actual Rust/C++ update worker in the existing prepared x64
# environment. No toolchain installation, signing, publication or CI trigger.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Output,
    [switch]$Homologation,
    [switch]$Production
)
$ErrorActionPreference = 'Stop'
if ($Homologation -and $Production) { throw 'Choose only one Worker update channel.' }
if (-not $Homologation -and -not $Production) { throw 'Production worker is not authorized.' }
. (Join-Path $PSScriptRoot 'update-build-profile.ps1')
$Channel = if ($Production) { 'stable' } else { 'homologation' }
$BuildProfile = Get-MRDeskUpdateBuildProfile -Channel $Channel
if (-not $BuildProfile.Authorized) { throw 'Production worker is not authorized.' }
if (-not $env:VSCMD_VER -or $env:VSCMD_ARG_TGT_ARCH -ne 'x64') {
    throw 'Run within the existing x64 MSVC developer environment.'
}
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Version = (Get-Content -LiteralPath (Join-Path $Repo 'res\mrdesk\technician-version.txt') -Raw).Trim()
if ($Version -notmatch '^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,4})$') {
    throw 'Invalid technician version.'
}
$Parts = $Version.Split('.')
if ([int]$Parts[0] -gt 255 -or [int]$Parts[1] -gt 255 -or
    [int]$Parts[2] -gt 65535 -or $Version -eq '0.0.0') { throw 'Invalid MSI version range.' }
$Destination = [IO.Path]::GetFullPath($Output)
if ([IO.Path]::GetFileName($Destination) -cne 'MRDesk-UpdateWorker.exe' -or
    (Test-Path -LiteralPath $Destination)) { throw 'Expected a new MRDesk-UpdateWorker.exe output.' }
$Parent = Split-Path $Destination -Parent
if (-not (Test-Path -LiteralPath $Parent -PathType Container)) { throw 'Output directory must exist.' }
$Cargo = (Get-Command cargo.exe -CommandType Application -ErrorAction Stop).Source
$Rust = & rustc.exe --version
if ($LASTEXITCODE -ne 0 -or $Rust -notmatch '^rustc 1\.75\.0 ') { throw 'Existing Rust 1.75.0 toolchain required.' }
if ($env:MRDESK_RELEASE_PROFILE -cne 'technician' -or
    $env:MRDESK_UPDATE_PUBLIC_KEY -cne $BuildProfile.PublicKey) {
    throw 'Load existing technician release inputs before building.'
}
if ($env:CARGO_ENCODED_RUSTFLAGS) { throw 'Unexpected encoded Rust flags; review the build environment.' }
$Source = Join-Path $Repo 'src\mrdesk_update'
foreach ($File in @('worker_main.rs','update_worker.cc','elevation.cc','session_lock.cc',
    'authenticode.cc','staging.cc','install_state.h','update_deployment.h','release_contract.rs','file_verify.rs',
    'authenticode.rs','payload_catalog.rs','recovery_record.rs')) {
    if (-not (Test-Path -LiteralPath (Join-Path $Source $File) -PathType Leaf)) { throw "Missing source: $File" }
}
$Build = Join-Path $Parent ('worker-build-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Build | Out-Null
$Saved = @{}
foreach ($Name in @('RUSTFLAGS','CARGO_TARGET_DIR','MRDESK_UPDATE_HOMOLOGATION','MRDESK_UPDATE_SESSION_GATE')) {
    $Saved[$Name] = [Environment]::GetEnvironmentVariable($Name,'Process')
}
Push-Location $Repo
try {
    $env:MRDESK_UPDATE_HOMOLOGATION = $BuildProfile.HomologationFlag
    $env:MRDESK_UPDATE_SESSION_GATE = '1'
    $env:CARGO_TARGET_DIR = $Build
    $env:RUSTFLAGS = (($Saved['RUSTFLAGS'] + ' -C target-feature=+crt-static').Trim())
    & $Cargo build --locked --release --target x86_64-pc-windows-msvc --no-default-features --features mrdesk-update-worker --bin mrdesk-update-worker
    if ($LASTEXITCODE -ne 0) { throw 'Rust/C++ Worker build failed. No candidate delivered.' }
    $Built = Join-Path $Build 'x86_64-pc-windows-msvc\release\mrdesk-update-worker.exe'
    if (-not (Test-Path -LiteralPath $Built -PathType Leaf)) { throw 'Worker missing.' }
    $Profile = (& python -c "import subprocess,sys; r=subprocess.run([sys.argv[1],'--mrdesk-worker-build-profile'],capture_output=True,text=True,timeout=30,check=True); print(r.stdout.strip())" $Built | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $Profile -cne "MRDESK_WORKER_PROFILE=technician;VERSION=$Version;ARCH=x86_64;CHANNEL=$($BuildProfile.Channel);GATE=true") {
        throw 'Worker compiled profile mismatch.'
    }
    [IO.File]::Copy($Built, $Destination, $false)
} finally {
    Pop-Location
    foreach ($Name in $Saved.Keys) { [Environment]::SetEnvironmentVariable($Name,$Saved[$Name],'Process') }
}
Write-Host "WORKER_VERSION=$Version"
Write-Host "HOMOLOGATION=$($Homologation.IsPresent)"
Write-Host 'WORKER_SIGNATURE_STATUS=unsigned_candidate'
Write-Host "WORKER_PATH=$Destination"
Get-FileHash -LiteralPath $Destination -Algorithm SHA256 | Format-List
Write-Host 'MRDESK_UPDATE_WORKER_BUILD_OK'
