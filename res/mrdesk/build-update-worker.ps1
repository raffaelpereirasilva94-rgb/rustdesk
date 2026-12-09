# Internal worker compiler; called from the existing x64 MSVC environment.
# No publication, signing, installation or CI trigger. Preflight worker only.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Output,
    [switch]$Homologation
)
$ErrorActionPreference = 'Stop'
if (-not $env:VSCMD_VER -or $env:VSCMD_ARG_TGT_ARCH -ne 'x64') {
    throw 'Run within the existing x64 MSVC developer environment.'
}
$Compiler = (Get-Command cl.exe -CommandType Application -ErrorAction Stop).Source
$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Source = Join-Path $Repo 'src\mrdesk_update'
$Version = (Get-Content -LiteralPath (Join-Path $Repo 'res\mrdesk\technician-version.txt') -Raw).Trim()
if ($Version -notmatch '^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,4})$') {
    throw 'Invalid technician version.'
}
$Parts = $Version.Split('.')
if ([int]$Parts[0] -gt 255 -or [int]$Parts[1] -gt 255 -or
    [int]$Parts[2] -gt 65535 -or $Version -eq '0.0.0') {
    throw 'Invalid MSI version range.'
}
$Destination = [IO.Path]::GetFullPath($Output)
if ([IO.Path]::GetExtension($Destination) -ne '.exe') {
    throw 'Output must be an executable path.'
}
if (Test-Path -LiteralPath $Destination) {
    throw 'Refusing to overwrite existing worker.'
}
$Parent = Split-Path $Destination -Parent
if (-not (Test-Path -LiteralPath $Parent -PathType Container)) {
    throw 'Output directory must already exist.'
}
$Build = Join-Path $Parent ('worker-build-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Build | Out-Null
$Header = Join-Path $Build 'worker-version.h'
$Definitions = @('#pragma once', ('#define MRDESK_WORKER_VERSION L"' + $Version + '"'))
if ($Homologation) {
    $Definitions += '#define MRDESK_UPDATE_WORKER_HOMOLOGATION 1'
}
[IO.File]::WriteAllLines($Header, [string[]]$Definitions, [Text.Encoding]::ASCII)
$Files = @('update_worker.cc','elevation.cc','session_lock.cc','authenticode.cc','staging.cc') |
    ForEach-Object { Join-Path $Source $_ }
foreach ($File in $Files) {
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "Missing source: $File" }
}
Push-Location $Build
try {
    $CompilerArgs = @('/nologo','/EHsc','/W4','/O2','/MT','/std:c++17',"/FI$Header") +
        @($Files) + @('/Fe:MRDesk-UpdateWorker.exe','/link',
        '/DEPENDENTLOADFLAG:0x800','/DYNAMICBASE','/NXCOMPAT',
        'Advapi32.lib','Shell32.lib','Wintrust.lib','Crypt32.lib','Msi.lib')
    & $Compiler @CompilerArgs
    if ($LASTEXITCODE -ne 0) { throw 'Worker build failed.' }
    $Built = Join-Path $Build 'MRDesk-UpdateWorker.exe'
    if (-not (Test-Path -LiteralPath $Built -PathType Leaf)) { throw 'Worker missing.' }
    [IO.File]::Copy($Built, $Destination, $false)
} finally {
    Pop-Location
}
Write-Host "WORKER_VERSION=$Version"
Write-Host "HOMOLOGATION=$($Homologation.IsPresent)"
Write-Host 'WORKER_INSTALL_ENABLED=FALSE'
Write-Host "WORKER_PATH=$Destination"
Get-FileHash -LiteralPath $Destination -Algorithm SHA256 | Format-List
Write-Host 'MRDESK_UPDATE_WORKER_BUILD_OK'
