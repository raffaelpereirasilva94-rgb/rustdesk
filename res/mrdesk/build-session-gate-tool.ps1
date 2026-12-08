# Build only the native diagnostic/provisioning utility, not MRDesk.
# Run from a VS x64 Native Tools Developer PowerShell.
param([Parameter(Mandatory=$true)][string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'src\mrdesk_update\session_lock.cc'
$compiler = Get-Command cl.exe -CommandType Application -ErrorAction Stop
if ($env:VSCMD_ARG_TGT_ARCH -ne 'x64') {
    throw 'Use a Visual Studio x64 Native Tools Developer PowerShell.'
}
if (Test-Path -LiteralPath $OutputDirectory) {
    throw 'Output directory must not exist; refusing to overwrite prior artifacts.'
}
$dir = New-Item -ItemType Directory -Path $OutputDirectory -ErrorAction Stop
Push-Location -LiteralPath $dir.FullName
try {
    & $compiler.Source /nologo /EHsc /W4 /MT /DMRDESK_GATE_TOOL $source /Fe:MRDesk-GateTool.exe /link shell32.lib advapi32.lib
    if ($LASTEXITCODE -ne 0) { throw "GateTool compilation failed: $LASTEXITCODE" }
    $auth = Join-Path (Split-Path -Parent $source) 'authenticode.cc'
    & $compiler.Source /nologo /EHsc /W4 /MT /c $auth /Fo:authenticode.obj
    if ($LASTEXITCODE -ne 0) { throw "Authenticode compilation failed: $LASTEXITCODE" }
    Get-FileHash -LiteralPath (Join-Path $dir.FullName 'MRDesk-GateTool.exe') -Algorithm SHA256
    Write-Host 'MRDESK_NATIVE_BUILD_OK'
} finally {
    Pop-Location
}
