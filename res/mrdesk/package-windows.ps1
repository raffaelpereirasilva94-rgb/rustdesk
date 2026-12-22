param(
    [Parameter(Mandatory=$true)][ValidateSet('technician','client')][string]$Role,
    [Parameter(Mandatory=$true)][string]$App,
    [Parameter(Mandatory=$true)][string]$Output,
    [ValidatePattern('^\d+\.\d+\.\d+$')][string]$MsiVersion = '0.2.0',
    [ValidatePattern('^[a-f0-9]{40}$')][string]$RepackSourceCommit,
    [ValidatePattern('^[a-f0-9]{40}$')][string]$ClientSourceCommit,
    [string]$HomologationWorker,
    [string]$ProductionWorker,
    [ValidatePattern('^[a-f0-9]{40}
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($CompiledSourceCommit -and -not $ProductionWorker) { throw 'CompiledSourceCommit is restricted to stable Worker packaging.' }
if ($HomologationWorker -and $ProductionWorker) { throw 'Choose only one Worker update channel.' }
$CooperativeWorker = $null
$BuildProfile = $null
if ($HomologationWorker -or $ProductionWorker) {
    if ($Role -ne 'technician' -or $RepackSourceCommit -or $ClientSourceCommit) {
        throw 'Worker is restricted to the fresh cooperative technician MSI.'
    }
    . (Join-Path $PSScriptRoot 'update-build-profile.ps1')
    $Channel = if ($ProductionWorker) { 'stable' } else { 'homologation' }
    $BuildProfile = Get-MRDeskUpdateBuildProfile -Channel $Channel
    if (-not $BuildProfile.Authorized) { throw 'Production packaging is not authorized.' }
    $CooperativeWorker = if ($ProductionWorker) { $ProductionWorker } else { $HomologationWorker }
}
function Assert-Exit([string]$Action) {
    if ($LASTEXITCODE -ne 0) { throw "$Action failed (exit $LASTEXITCODE)" }
}
function Assert-File([string]$Path) {
    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file.PSIsContainer -or $file.Length -le 0) { throw "Invalid file: $Path" }
}
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$App = (Resolve-Path -LiteralPath $App).Path
New-Item -ItemType Directory -Force $Output | Out-Null
$Output = (Resolve-Path -LiteralPath $Output).Path
$name = if ($Role -eq 'client') { 'MRDesk-Cliente' } else { 'MRDesk' }
$exe = Join-Path $App "$name.exe"
foreach ($file in @("$name.exe",'librustdesk.dll','flutter_windows.dll','dylib_virtual_display.dll','data\app.so','data\icudtl.dat','WindowInjection.dll','printer_driver_adapter.dll')) {
    Assert-File (Join-Path $App $file)
}
foreach ($directory in @('usbmmidd_v2','drivers\RustDeskPrinterDriver')) {
    if (-not (Test-Path -LiteralPath (Join-Path $App $directory) -PathType Container)) { throw "Missing distribution component: $directory" }
}
$meta = (Get-Item -LiteralPath $exe).VersionInfo
if ($meta.ProductName -cne 'MRDesk' -or $meta.OriginalFilename -cne "$name.exe" -or $meta.InternalName -cne $name) { throw 'Unexpected runner identity.' }
$report = & python -c "import subprocess,sys; r=subprocess.run([sys.argv[1],'--mrdesk-release-profile'],capture_output=True,text=True,timeout=30,check=True,cwd=sys.argv[2]); print(r.stdout.strip())" $exe $App
Assert-Exit 'Native release profile probe'
$expected = if ($Role -eq 'client') { 'MRDESK_PROFILE=client;APP=MRDesk-Cliente;INCOMING_ONLY=true;INSTALL_DISABLED=true;SERVER_FIXED=true' } else { 'MRDESK_PROFILE=technician;APP=MRDesk;INCOMING_ONLY=false;INSTALL_DISABLED=false;SERVER_FIXED=true' }
if (($report | Out-String).Trim() -cne $expected) { throw 'Native role probe failed. Refusing to package a preview or wrong profile.' }
Write-Host 'MRDESK_NATIVE_PROFILE_OK'
$revision = (& git -C $repo rev-parse HEAD | Out-String).Trim()
Assert-Exit 'Source revision'
$packagingRevision = $revision
if ($ProductionWorker) {
    if ($CompiledSourceCommit) {
        # Reusable pipeline compiles and packages from the same clean commit.
        if ($revision -cne $CompiledSourceCommit) { throw 'Compiled source must match packaging HEAD.' }
        $dirty = @(& git -C $repo status --porcelain --untracked-files=no)
        Assert-Exit 'Source worktree check'
        if ($dirty.Count -ne 0) { throw 'Tracked source changes are not allowed.' }
    } else {
        # Preserve the historical V042 packaging contract for legacy callers.
        $compiledRevision = '7f82d95a0b5beea4b1b56c111579fceb812a1d3a'
        $parentRevision = (& git -C $repo rev-parse HEAD^ | Out-String).Trim()
        Assert-Exit 'Compiled source revision'
        if ($parentRevision -cne $compiledRevision) { throw 'Unexpected stable candidate source revision.' }
        $revision = $compiledRevision
    }
}
if ($Role -eq 'technician' -and -not $RepackSourceCommit) {
    $MsiVersion = (Get-Content -LiteralPath (Join-Path $repo 'res\mrdesk\technician-version.txt') -Raw).Trim()
    if ($MsiVersion -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid MRDesk product version.' }
    $parts = $MsiVersion.Split('.')
    if ($meta.ProductMajorPart -ne [int]$parts[0] -or $meta.ProductMinorPart -ne [int]$parts[1] -or $meta.ProductBuildPart -ne [int]$parts[2]) {
        throw 'MSI product version differs from compiled runner.'
    }
}
# Opt-in variant only. Existing portable, preview and ordinary candidate
# packaging are unchanged. Never sign the worker after catalog generation.
$workerHash = $null
if ($CooperativeWorker) {
    $CooperativeWorker = (Resolve-Path -LiteralPath $CooperativeWorker).Path
    Assert-File $CooperativeWorker
    if ([IO.Path]::GetFileName($CooperativeWorker) -cne 'MRDesk-UpdateWorker.exe') {
        throw 'Unexpected Worker file name.'
    }
    $worker = Get-Item -LiteralPath $CooperativeWorker
    if ($worker.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Worker reparse object rejected.' }
    $workerHash = (Get-FileHash -LiteralPath $CooperativeWorker -Algorithm SHA256).Hash
    $sig = Get-AuthenticodeSignature -LiteralPath $CooperativeWorker
    if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate) {
        throw "Worker must already carry a trusted $($BuildProfile.Channel) signature."
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $pin = [BitConverter]::ToString($sha.ComputeHash($sig.SignerCertificate.RawData)).Replace('-','') }
    finally { $sha.Dispose() }
    if ($pin -cne $BuildProfile.SignerSha256) {
        throw "Worker signer does not match the approved $($BuildProfile.Channel) certificate."
    }
    $desktopProfile = (& python -c "import subprocess,sys; r=subprocess.run([sys.argv[1],'--mrdesk-updater-build-profile'],capture_output=True,text=True,timeout=30,check=True,cwd=sys.argv[2]); print(r.stdout.strip())" $exe $App | Out-String).Trim()
    Assert-Exit 'Desktop updater profile'
    if ($desktopProfile -cne "MRDESK_UPDATER_PROFILE=technician;VERSION=$MsiVersion;ARCH=x86_64;CHANNEL=$($BuildProfile.Channel);GATE=true") {
        throw "Desktop and updater $($BuildProfile.Channel) profile mismatch."
    }
    $workerProfile = (& python -c "import subprocess,sys; r=subprocess.run([sys.argv[1],'--mrdesk-worker-build-profile'],capture_output=True,text=True,timeout=30,check=True); print(r.stdout.strip())" $CooperativeWorker | Out-String).Trim()
    Assert-Exit 'Worker updater profile'
    if ($workerProfile -cne "MRDESK_WORKER_PROFILE=technician;VERSION=$MsiVersion;ARCH=x86_64;CHANNEL=$($BuildProfile.Channel);GATE=true" -or
        (Get-FileHash -LiteralPath $CooperativeWorker -Algorithm SHA256).Hash -cne $workerHash) {
        throw 'Worker profile or bytes mismatch.'
    }
    if (Test-Path -LiteralPath (Join-Path $App 'Updater')) {
        throw 'Unexpected existing Updater directory in application payload.'
    }
    Write-Host 'MRDESK_SIGNED_WORKER_PROFILE_OK'
}
if ($ClientSourceCommit) {
    if ($Role -ne 'client' -or $RepackSourceCommit -or $ClientSourceCommit -cne '1846dbe7533fcd30fd7fb259d9a9322bf84be169') { throw 'Unsupported Client recovery source.' }
    $revision = $ClientSourceCommit
}
if ($RepackSourceCommit) {
    if ($Role -ne 'technician' -or $MsiVersion -ne '0.2.1' -or $RepackSourceCommit -cne 'aba6bb2a1c9ed082a4745ed4db7d261c861e4928') { throw 'Unsupported repack source or role.' }
    $revision = $RepackSourceCommit
    Assert-File (Join-Path $App 'LICENCE')
    Assert-File (Join-Path $App 'MRDesk-SOURCE.txt')
    if ((Get-Content -LiteralPath (Join-Path $App 'MRDesk-SOURCE.txt') -Raw) -notlike "*$revision*") { throw 'Original source notice mismatch.' }
} else {
Copy-Item -LiteralPath (Join-Path $repo 'LICENCE') -Destination (Join-Path $App 'LICENCE') -Force
@('MRDesk is based on RustDesk, licensed under AGPL-3.0.','Original notices and third-party licenses remain applicable.',"Corresponding source: https://github.com/raffaelpereirasilva94-rgb/rustdesk/tree/$revision",'Candidate build; unsigned; manual homologation required.') | Set-Content -LiteralPath (Join-Path $App 'MRDesk-SOURCE.txt') -Encoding UTF8
}
$artifact = if ($Role -eq 'client') { Join-Path $Output 'MRDesk-Cliente.exe' } elseif ($RepackSourceCommit) { Join-Path $Output "MRDesk-Tecnico-V$MsiVersion.msi" } else { Join-Path $Output 'MRDesk-Tecnico.msi' }
if (Test-Path -LiteralPath $artifact) { throw 'Refusing to overwrite existing candidate.' }
$vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products '*' -version '[17.0,18.0)' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
Assert-Exit 'VS 2022 discovery'
if (-not $vs) { throw 'VS 2022 x64 required.' }
if ($Role -eq 'technician') {
    $temp = Join-Path $env:TEMP ("mrdesk-msi-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $temp | Out-Null
    try {
        Copy-Item -LiteralPath (Join-Path $repo 'res\msi') -Destination (Join-Path $temp 'msi') -Recurse
        Copy-Item -LiteralPath (Join-Path $repo 'flutter\windows\runner\resources\app_icon.ico') -Destination (Join-Path $temp 'icon.ico')
        $msi = Join-Path $temp 'msi'
        $packageApp = $App
        if ($CooperativeWorker) {
            # Work only on the disposable copy. The already built desktop
            # distribution is not changed by adding the Worker.
            $packageApp = Join-Path $temp 'app'
            Copy-Item -LiteralPath $App -Destination $packageApp -Recurse
            $workerDir = Join-Path $packageApp 'Updater'
            New-Item -ItemType Directory -Path $workerDir | Out-Null
            $workerTarget = Join-Path $workerDir 'MRDesk-UpdateWorker.exe'
            [IO.File]::Copy($CooperativeWorker, $workerTarget, $false)
            if ((Get-FileHash -LiteralPath $workerTarget -Algorithm SHA256).Hash -cne $workerHash) {
                throw 'Signed Worker copy changed.'
            }
        }
        $license = [IO.File]::ReadAllText((Join-Path $repo 'LICENCE'))
        $escaped = $license.Replace('\','\\').Replace('{','\{').Replace('}','\}').Replace([string][char]13,'').Replace([string][char]10,'\par ')
        [IO.File]::WriteAllText((Join-Path $msi 'Package\License.rtf'), ('{\rtf1\ansi ' + $escaped + '}'), [Text.Encoding]::ASCII)
        Push-Location $msi
        try {
            # PowerShell 5.1 may decode UTF-8 scripts without BOM as ANSI.
            $manufacturer = 'MR Automa' + [char]0x00E7 + [char]0x00E3 + 'o Comercial'
            $preprocessArgs = @('preprocess.py','--dist-dir',$packageApp,'--app-name','MRDesk','--manufacturer',$manufacturer,'--version',$MsiVersion,'--revision-version','0')
            if ($CooperativeWorker) { $preprocessArgs += '--mrdesk-cooperative-msi' }
            & python @preprocessArgs
            Assert-Exit 'WiX preprocessing'
            & nuget.exe restore msi.sln -NonInteractive
            Assert-Exit 'NuGet restore'
            & (Join-Path $vs 'MSBuild\Current\Bin\MSBuild.exe') msi.sln -restore '-p:Configuration=Release' '-p:Platform=x64' '/p:TargetVersion=Windows10'
            Assert-Exit 'WiX MSI build'
            $found = @(Get-ChildItem -Path 'Package\bin\*\Release\en-us\Package.msi' -File)
            if ($found.Count -ne 1) { throw 'Expected exactly one x64 MSI.' }
            if ($CooperativeWorker) {
                & python verify_mrdesk_payload.py $found[0].FullName $packageApp $MsiVersion
                Assert-Exit 'Cooperative MSI content validation'
            }
            Copy-Item -LiteralPath $found[0].FullName -Destination $artifact
        } finally { Pop-Location }
    } finally { Remove-Item -LiteralPath $temp -Recurse -Force }
} else {
    # Build only the portable crate, outside the RustDesk workspace.
    # The old crate-local Cargo.lock is for 0.1.0; seed from the reviewed
    # root lock, prune in isolation, and forbid new dependency versions.
    $toolchain = '1.85.1-x86_64-pc-windows-msvc'
    $root = Join-Path "$($env:SystemDrive)\" ('mrp-' + [guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item -ItemType Directory -Path $root | Out-Null
    $packer = Join-Path $root 'libs\portable'
    $resources = Join-Path $root 'flutter\windows\runner\resources'
    $res = Join-Path $root 'res'
    New-Item -ItemType Directory -Force $packer,$resources,$res | Out-Null
    foreach ($file in @('Cargo.toml','build.rs','generate.py','src')) {
        Copy-Item -LiteralPath (Join-Path $repo "libs\portable\$file") -Destination $packer -Recurse
    }
    Copy-Item -LiteralPath (Join-Path $repo 'flutter\windows\runner\resources\app_icon.ico') -Destination $resources
    Copy-Item -LiteralPath (Join-Path $repo 'res\manifest.xml') -Destination $res
    Copy-Item -LiteralPath (Join-Path $repo 'res\icon.ico') -Destination $res
    $rootLock = Join-Path $repo 'Cargo.lock'
    Copy-Item -LiteralPath $rootLock -Destination (Join-Path $packer 'Cargo.lock')
    $devEnvironment = & cmd.exe /d /c ('call "' + (Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat') + '" >nul && set')
    Assert-Exit 'MSVC environment'
    foreach ($line in $devEnvironment) {
        if ($line -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($Matches[1],$Matches[2],'Process') }
    }
    $env:CARGO_HOME = Join-Path $root 'c'
    $env:RUSTUP_HOME = Join-Path $root 'r'
    $env:CARGO_TARGET_DIR = Join-Path $root 't'
    $env:MRDESK_CLIENT_PACKAGER = '1'
    $env:RUSTUP_INIT_SKIP_PATH_CHECK = 'yes'
    $env:Path = "$env:CARGO_HOME\bin;$env:Path"
    $existingRustup = Get-Command rustup.exe -ErrorAction SilentlyContinue
    if (-not $existingRustup) {
        $installer = Join-Path $root 'rustup-init.exe'
        $url = 'https://static.rust-lang.org/rustup/dist/x86_64-pc-windows-msvc/rustup-init.exe'
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $installer
        Invoke-WebRequest -UseBasicParsing -Uri "$url.sha256" -OutFile "$installer.sha256"
        $checksum = Get-Content -LiteralPath "$installer.sha256" -Raw -Encoding ASCII
        if ($checksum -notmatch '^\s*([a-fA-F0-9]{64})(?:\s|$)') { throw 'Invalid Rustup checksum.' }
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ine $Matches[1]) { throw 'Rustup hash mismatch.' }
        & $installer -y --no-modify-path --profile minimal --default-host x86_64-pc-windows-msvc --default-toolchain none
        Assert-Exit 'Rustup install'
        $rustup = Join-Path $env:CARGO_HOME 'bin\rustup.exe'
    } else {
        $rustup = $existingRustup.Source
        # Existing rustup proxies must take precedence over non-rustup Cargo.
        $env:Path = "$(Split-Path -Parent $rustup);$env:Path"
    }
    & $rustup toolchain install $toolchain --profile minimal
    Assert-Exit 'Portable toolchain'
    $env:RUSTUP_TOOLCHAIN = $toolchain
    # Use the actual installed Cargo, independent of any Chocolatey shim.
    $cargo = (& $rustup which --toolchain $toolchain cargo | Out-String).Trim()
    Assert-Exit 'Resolve isolated Cargo'
    Assert-File $cargo
    $env:Path = "$(Split-Path -Parent $cargo);$env:Path"
    & python -m pip install --disable-pip-version-check 'brotli==1.1.0'
    Assert-Exit 'Portable compression dependency'
    Push-Location $packer
    try {
        # Metadata resolves only this crate and normalizes the copied root lock.
        & $cargo metadata --format-version 1 --filter-platform x86_64-pc-windows-msvc | Out-Null
        Assert-Exit 'Resolve standalone portable lock'
        $lockCheck = @'
import sys, tomllib
from pathlib import Path
def packages(path):
    with open(path, "rb") as f:
        return tomllib.load(f)["package"]
def identity(p):
    return (p["name"], p["version"], p.get("source"), p.get("checksum"))
original = {identity(p) for p in packages(sys.argv[1])}
selected = packages(sys.argv[2])
assert any(p["name"] == "rustdesk-portable-packer" and p["version"] == "1.5.3" for p in selected)
for p in selected:
    assert identity(p) in original, "Unexpected dependency: " + p["name"]
    assert p["name"] == "rustdesk-portable-packer" or (p.get("source", "").startswith("registry+") and p.get("checksum")), "Non-registry dependency: " + p["name"]
print("MRDESK_PORTABLE_LOCK_VERIFIED packages=" + str(len(selected)))
'@
        $lockScript = Join-Path $root 'verify-lock.py'
        $lockCheck | Set-Content -LiteralPath $lockScript -Encoding ASCII
        & python $lockScript $rootLock (Join-Path $packer 'Cargo.lock')
        Assert-Exit 'Verify standalone lock against source lock'
        & python generate.py -f $App -o . -e $exe -l 5
        Assert-Exit 'Portable packer build'
    } finally { Pop-Location }
    $packed = Join-Path $env:CARGO_TARGET_DIR 'release\rustdesk-portable-packer.exe'
    Assert-File $packed
    if ((Get-Item -LiteralPath $packed).VersionInfo.OriginalFilename -cne 'MRDesk-Cliente.exe') { throw 'Portable branding mismatch.' }
    Copy-Item -LiteralPath $packed -Destination $artifact
}
Assert-File $artifact
$hash = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash.ToLowerInvariant()
"$hash *$([IO.Path]::GetFileName($artifact))" | Set-Content -LiteralPath "$artifact.sha256" -Encoding ASCII
$provenance = @("source_commit=$revision","role=$Role","native_profile=$expected","artifact_sha256=$hash","status=unsigned candidate; not approved for production")
if ($Role -eq 'technician' -and -not $RepackSourceCommit) { $provenance += "msi_version=$MsiVersion" }
if ($CooperativeWorker) {
    $provenance += @("variant=$($BuildProfile.Variant)","worker_signed_sha256=$workerHash","worker_signer_sha256=$($BuildProfile.SignerSha256)",'payload_catalog=embedded in MSI; package still unsigned')
}
if ($ProductionWorker) {
    $provenance += "packaging_commit=$packagingRevision"
}
if ($RepackSourceCommit) {
    $provenance += @("packaging_commit=$packagingRevision","msi_version=$MsiVersion","source_pipeline=39","source_job=129","source_zip_sha256=577f8448d6d26fa8fcf8ea2d8c7bf43fc47e0f4a91820fdd3749caa640deebee","purpose=MSI upgrade test only; application binaries unchanged")
}
if ($ClientSourceCommit) {
    $provenance += @("packaging_commit=$packagingRevision","source_pipeline=42","source_job=137","recovered_files=95","independently_pinned_files=6","purpose=Client portable recovery; original application binaries unchanged")
}
$provenance | Set-Content -LiteralPath (Join-Path $Output 'distribution-provenance.txt') -Encoding ASCII
Write-Host "MRDESK_DISTRIBUTION_CANDIDATE_OK role=$Role"
)][string]$CompiledSourceCommit
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($HomologationWorker -and $ProductionWorker) { throw 'Choose only one Worker update channel.' }
$CooperativeWorker = $null
$BuildProfile = $null
if ($HomologationWorker -or $ProductionWorker) {
    if ($Role -ne 'technician' -or $RepackSourceCommit -or $ClientSourceCommit) {
        throw 'Worker is restricted to the fresh cooperative technician MSI.'
    }
    . (Join-Path $PSScriptRoot 'update-build-profile.ps1')
    $Channel = if ($ProductionWorker) { 'stable' } else { 'homologation' }
    $BuildProfile = Get-MRDeskUpdateBuildProfile -Channel $Channel
    if (-not $BuildProfile.Authorized) { throw 'Production packaging is not authorized.' }
    $CooperativeWorker = if ($ProductionWorker) { $ProductionWorker } else { $HomologationWorker }
}
function Assert-Exit([string]$Action) {
    if ($LASTEXITCODE -ne 0) { throw "$Action failed (exit $LASTEXITCODE)" }
}
function Assert-File([string]$Path) {
    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file.PSIsContainer -or $file.Length -le 0) { throw "Invalid file: $Path" }
}
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$App = (Resolve-Path -LiteralPath $App).Path
New-Item -ItemType Directory -Force $Output | Out-Null
$Output = (Resolve-Path -LiteralPath $Output).Path
$name = if ($Role -eq 'client') { 'MRDesk-Cliente' } else { 'MRDesk' }
$exe = Join-Path $App "$name.exe"
foreach ($file in @("$name.exe",'librustdesk.dll','flutter_windows.dll','dylib_virtual_display.dll','data\app.so','data\icudtl.dat','WindowInjection.dll','printer_driver_adapter.dll')) {
    Assert-File (Join-Path $App $file)
}
foreach ($directory in @('usbmmidd_v2','drivers\RustDeskPrinterDriver')) {
    if (-not (Test-Path -LiteralPath (Join-Path $App $directory) -PathType Container)) { throw "Missing distribution component: $directory" }
}
$meta = (Get-Item -LiteralPath $exe).VersionInfo
if ($meta.ProductName -cne 'MRDesk' -or $meta.OriginalFilename -cne "$name.exe" -or $meta.InternalName -cne $name) { throw 'Unexpected runner identity.' }
$report = & python -c "import subprocess,sys; r=subprocess.run([sys.argv[1],'--mrdesk-release-profile'],capture_output=True,text=True,timeout=30,check=True,cwd=sys.argv[2]); print(r.stdout.strip())" $exe $App
Assert-Exit 'Native release profile probe'
$expected = if ($Role -eq 'client') { 'MRDESK_PROFILE=client;APP=MRDesk-Cliente;INCOMING_ONLY=true;INSTALL_DISABLED=true;SERVER_FIXED=true' } else { 'MRDESK_PROFILE=technician;APP=MRDesk;INCOMING_ONLY=false;INSTALL_DISABLED=false;SERVER_FIXED=true' }
if (($report | Out-String).Trim() -cne $expected) { throw 'Native role probe failed. Refusing to package a preview or wrong profile.' }
Write-Host 'MRDESK_NATIVE_PROFILE_OK'
$revision = (& git -C $repo rev-parse HEAD | Out-String).Trim()
Assert-Exit 'Source revision'
$packagingRevision = $revision
if ($ProductionWorker) {
    # V0.4.2 binaries were built before this packaging provenance commit.
    $compiledRevision = '7f82d95a0b5beea4b1b56c111579fceb812a1d3a'
    $parentRevision = (& git -C $repo rev-parse HEAD^ | Out-String).Trim()
    Assert-Exit 'Compiled source revision'
    if ($parentRevision -cne $compiledRevision) { throw 'Unexpected stable candidate source revision.' }
    $revision = $compiledRevision
}
if ($Role -eq 'technician' -and -not $RepackSourceCommit) {
    $MsiVersion = (Get-Content -LiteralPath (Join-Path $repo 'res\mrdesk\technician-version.txt') -Raw).Trim()
    if ($MsiVersion -notmatch '^\d+\.\d+\.\d+$') { throw 'Invalid MRDesk product version.' }
    $parts = $MsiVersion.Split('.')
    if ($meta.ProductMajorPart -ne [int]$parts[0] -or $meta.ProductMinorPart -ne [int]$parts[1] -or $meta.ProductBuildPart -ne [int]$parts[2]) {
        throw 'MSI product version differs from compiled runner.'
    }
}
# Opt-in variant only. Existing portable, preview and ordinary candidate
# packaging are unchanged. Never sign the worker after catalog generation.
$workerHash = $null
if ($CooperativeWorker) {
    $CooperativeWorker = (Resolve-Path -LiteralPath $CooperativeWorker).Path
    Assert-File $CooperativeWorker
    if ([IO.Path]::GetFileName($CooperativeWorker) -cne 'MRDesk-UpdateWorker.exe') {
        throw 'Unexpected Worker file name.'
    }
    $worker = Get-Item -LiteralPath $CooperativeWorker
    if ($worker.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Worker reparse object rejected.' }
    $workerHash = (Get-FileHash -LiteralPath $CooperativeWorker -Algorithm SHA256).Hash
    $sig = Get-AuthenticodeSignature -LiteralPath $CooperativeWorker
    if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate) {
        throw "Worker must already carry a trusted $($BuildProfile.Channel) signature."
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $pin = [BitConverter]::ToString($sha.ComputeHash($sig.SignerCertificate.RawData)).Replace('-','') }
    finally { $sha.Dispose() }
    if ($pin -cne $BuildProfile.SignerSha256) {
        throw "Worker signer does not match the approved $($BuildProfile.Channel) certificate."
    }
    $desktopProfile = (& python -c "import subprocess,sys; r=subprocess.run([sys.argv[1],'--mrdesk-updater-build-profile'],capture_output=True,text=True,timeout=30,check=True,cwd=sys.argv[2]); print(r.stdout.strip())" $exe $App | Out-String).Trim()
    Assert-Exit 'Desktop updater profile'
    if ($desktopProfile -cne "MRDESK_UPDATER_PROFILE=technician;VERSION=$MsiVersion;ARCH=x86_64;CHANNEL=$($BuildProfile.Channel);GATE=true") {
        throw "Desktop and updater $($BuildProfile.Channel) profile mismatch."
    }
    $workerProfile = (& python -c "import subprocess,sys; r=subprocess.run([sys.argv[1],'--mrdesk-worker-build-profile'],capture_output=True,text=True,timeout=30,check=True); print(r.stdout.strip())" $CooperativeWorker | Out-String).Trim()
    Assert-Exit 'Worker updater profile'
    if ($workerProfile -cne "MRDESK_WORKER_PROFILE=technician;VERSION=$MsiVersion;ARCH=x86_64;CHANNEL=$($BuildProfile.Channel);GATE=true" -or
        (Get-FileHash -LiteralPath $CooperativeWorker -Algorithm SHA256).Hash -cne $workerHash) {
        throw 'Worker profile or bytes mismatch.'
    }
    if (Test-Path -LiteralPath (Join-Path $App 'Updater')) {
        throw 'Unexpected existing Updater directory in application payload.'
    }
    Write-Host 'MRDESK_SIGNED_WORKER_PROFILE_OK'
}
if ($ClientSourceCommit) {
    if ($Role -ne 'client' -or $RepackSourceCommit -or $ClientSourceCommit -cne '1846dbe7533fcd30fd7fb259d9a9322bf84be169') { throw 'Unsupported Client recovery source.' }
    $revision = $ClientSourceCommit
}
if ($RepackSourceCommit) {
    if ($Role -ne 'technician' -or $MsiVersion -ne '0.2.1' -or $RepackSourceCommit -cne 'aba6bb2a1c9ed082a4745ed4db7d261c861e4928') { throw 'Unsupported repack source or role.' }
    $revision = $RepackSourceCommit
    Assert-File (Join-Path $App 'LICENCE')
    Assert-File (Join-Path $App 'MRDesk-SOURCE.txt')
    if ((Get-Content -LiteralPath (Join-Path $App 'MRDesk-SOURCE.txt') -Raw) -notlike "*$revision*") { throw 'Original source notice mismatch.' }
} else {
Copy-Item -LiteralPath (Join-Path $repo 'LICENCE') -Destination (Join-Path $App 'LICENCE') -Force
@('MRDesk is based on RustDesk, licensed under AGPL-3.0.','Original notices and third-party licenses remain applicable.',"Corresponding source: https://github.com/raffaelpereirasilva94-rgb/rustdesk/tree/$revision",'Candidate build; unsigned; manual homologation required.') | Set-Content -LiteralPath (Join-Path $App 'MRDesk-SOURCE.txt') -Encoding UTF8
}
$artifact = if ($Role -eq 'client') { Join-Path $Output 'MRDesk-Cliente.exe' } elseif ($RepackSourceCommit) { Join-Path $Output "MRDesk-Tecnico-V$MsiVersion.msi" } else { Join-Path $Output 'MRDesk-Tecnico.msi' }
if (Test-Path -LiteralPath $artifact) { throw 'Refusing to overwrite existing candidate.' }
$vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products '*' -version '[17.0,18.0)' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
Assert-Exit 'VS 2022 discovery'
if (-not $vs) { throw 'VS 2022 x64 required.' }
if ($Role -eq 'technician') {
    $temp = Join-Path $env:TEMP ("mrdesk-msi-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $temp | Out-Null
    try {
        Copy-Item -LiteralPath (Join-Path $repo 'res\msi') -Destination (Join-Path $temp 'msi') -Recurse
        Copy-Item -LiteralPath (Join-Path $repo 'flutter\windows\runner\resources\app_icon.ico') -Destination (Join-Path $temp 'icon.ico')
        $msi = Join-Path $temp 'msi'
        $packageApp = $App
        if ($CooperativeWorker) {
            # Work only on the disposable copy. The already built desktop
            # distribution is not changed by adding the Worker.
            $packageApp = Join-Path $temp 'app'
            Copy-Item -LiteralPath $App -Destination $packageApp -Recurse
            $workerDir = Join-Path $packageApp 'Updater'
            New-Item -ItemType Directory -Path $workerDir | Out-Null
            $workerTarget = Join-Path $workerDir 'MRDesk-UpdateWorker.exe'
            [IO.File]::Copy($CooperativeWorker, $workerTarget, $false)
            if ((Get-FileHash -LiteralPath $workerTarget -Algorithm SHA256).Hash -cne $workerHash) {
                throw 'Signed Worker copy changed.'
            }
        }
        $license = [IO.File]::ReadAllText((Join-Path $repo 'LICENCE'))
        $escaped = $license.Replace('\','\\').Replace('{','\{').Replace('}','\}').Replace([string][char]13,'').Replace([string][char]10,'\par ')
        [IO.File]::WriteAllText((Join-Path $msi 'Package\License.rtf'), ('{\rtf1\ansi ' + $escaped + '}'), [Text.Encoding]::ASCII)
        Push-Location $msi
        try {
            # PowerShell 5.1 may decode UTF-8 scripts without BOM as ANSI.
            $manufacturer = 'MR Automa' + [char]0x00E7 + [char]0x00E3 + 'o Comercial'
            $preprocessArgs = @('preprocess.py','--dist-dir',$packageApp,'--app-name','MRDesk','--manufacturer',$manufacturer,'--version',$MsiVersion,'--revision-version','0')
            if ($CooperativeWorker) { $preprocessArgs += '--mrdesk-cooperative-msi' }
            & python @preprocessArgs
            Assert-Exit 'WiX preprocessing'
            & nuget.exe restore msi.sln -NonInteractive
            Assert-Exit 'NuGet restore'
            & (Join-Path $vs 'MSBuild\Current\Bin\MSBuild.exe') msi.sln -restore '-p:Configuration=Release' '-p:Platform=x64' '/p:TargetVersion=Windows10'
            Assert-Exit 'WiX MSI build'
            $found = @(Get-ChildItem -Path 'Package\bin\*\Release\en-us\Package.msi' -File)
            if ($found.Count -ne 1) { throw 'Expected exactly one x64 MSI.' }
            if ($CooperativeWorker) {
                & python verify_mrdesk_payload.py $found[0].FullName $packageApp $MsiVersion
                Assert-Exit 'Cooperative MSI content validation'
            }
            Copy-Item -LiteralPath $found[0].FullName -Destination $artifact
        } finally { Pop-Location }
    } finally { Remove-Item -LiteralPath $temp -Recurse -Force }
} else {
    # Build only the portable crate, outside the RustDesk workspace.
    # The old crate-local Cargo.lock is for 0.1.0; seed from the reviewed
    # root lock, prune in isolation, and forbid new dependency versions.
    $toolchain = '1.85.1-x86_64-pc-windows-msvc'
    $root = Join-Path "$($env:SystemDrive)\" ('mrp-' + [guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item -ItemType Directory -Path $root | Out-Null
    $packer = Join-Path $root 'libs\portable'
    $resources = Join-Path $root 'flutter\windows\runner\resources'
    $res = Join-Path $root 'res'
    New-Item -ItemType Directory -Force $packer,$resources,$res | Out-Null
    foreach ($file in @('Cargo.toml','build.rs','generate.py','src')) {
        Copy-Item -LiteralPath (Join-Path $repo "libs\portable\$file") -Destination $packer -Recurse
    }
    Copy-Item -LiteralPath (Join-Path $repo 'flutter\windows\runner\resources\app_icon.ico') -Destination $resources
    Copy-Item -LiteralPath (Join-Path $repo 'res\manifest.xml') -Destination $res
    Copy-Item -LiteralPath (Join-Path $repo 'res\icon.ico') -Destination $res
    $rootLock = Join-Path $repo 'Cargo.lock'
    Copy-Item -LiteralPath $rootLock -Destination (Join-Path $packer 'Cargo.lock')
    $devEnvironment = & cmd.exe /d /c ('call "' + (Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat') + '" >nul && set')
    Assert-Exit 'MSVC environment'
    foreach ($line in $devEnvironment) {
        if ($line -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($Matches[1],$Matches[2],'Process') }
    }
    $env:CARGO_HOME = Join-Path $root 'c'
    $env:RUSTUP_HOME = Join-Path $root 'r'
    $env:CARGO_TARGET_DIR = Join-Path $root 't'
    $env:MRDESK_CLIENT_PACKAGER = '1'
    $env:RUSTUP_INIT_SKIP_PATH_CHECK = 'yes'
    $env:Path = "$env:CARGO_HOME\bin;$env:Path"
    $existingRustup = Get-Command rustup.exe -ErrorAction SilentlyContinue
    if (-not $existingRustup) {
        $installer = Join-Path $root 'rustup-init.exe'
        $url = 'https://static.rust-lang.org/rustup/dist/x86_64-pc-windows-msvc/rustup-init.exe'
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $installer
        Invoke-WebRequest -UseBasicParsing -Uri "$url.sha256" -OutFile "$installer.sha256"
        $checksum = Get-Content -LiteralPath "$installer.sha256" -Raw -Encoding ASCII
        if ($checksum -notmatch '^\s*([a-fA-F0-9]{64})(?:\s|$)') { throw 'Invalid Rustup checksum.' }
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ine $Matches[1]) { throw 'Rustup hash mismatch.' }
        & $installer -y --no-modify-path --profile minimal --default-host x86_64-pc-windows-msvc --default-toolchain none
        Assert-Exit 'Rustup install'
        $rustup = Join-Path $env:CARGO_HOME 'bin\rustup.exe'
    } else {
        $rustup = $existingRustup.Source
        # Existing rustup proxies must take precedence over non-rustup Cargo.
        $env:Path = "$(Split-Path -Parent $rustup);$env:Path"
    }
    & $rustup toolchain install $toolchain --profile minimal
    Assert-Exit 'Portable toolchain'
    $env:RUSTUP_TOOLCHAIN = $toolchain
    # Use the actual installed Cargo, independent of any Chocolatey shim.
    $cargo = (& $rustup which --toolchain $toolchain cargo | Out-String).Trim()
    Assert-Exit 'Resolve isolated Cargo'
    Assert-File $cargo
    $env:Path = "$(Split-Path -Parent $cargo);$env:Path"
    & python -m pip install --disable-pip-version-check 'brotli==1.1.0'
    Assert-Exit 'Portable compression dependency'
    Push-Location $packer
    try {
        # Metadata resolves only this crate and normalizes the copied root lock.
        & $cargo metadata --format-version 1 --filter-platform x86_64-pc-windows-msvc | Out-Null
        Assert-Exit 'Resolve standalone portable lock'
        $lockCheck = @'
import sys, tomllib
from pathlib import Path
def packages(path):
    with open(path, "rb") as f:
        return tomllib.load(f)["package"]
def identity(p):
    return (p["name"], p["version"], p.get("source"), p.get("checksum"))
original = {identity(p) for p in packages(sys.argv[1])}
selected = packages(sys.argv[2])
assert any(p["name"] == "rustdesk-portable-packer" and p["version"] == "1.5.3" for p in selected)
for p in selected:
    assert identity(p) in original, "Unexpected dependency: " + p["name"]
    assert p["name"] == "rustdesk-portable-packer" or (p.get("source", "").startswith("registry+") and p.get("checksum")), "Non-registry dependency: " + p["name"]
print("MRDESK_PORTABLE_LOCK_VERIFIED packages=" + str(len(selected)))
'@
        $lockScript = Join-Path $root 'verify-lock.py'
        $lockCheck | Set-Content -LiteralPath $lockScript -Encoding ASCII
        & python $lockScript $rootLock (Join-Path $packer 'Cargo.lock')
        Assert-Exit 'Verify standalone lock against source lock'
        & python generate.py -f $App -o . -e $exe -l 5
        Assert-Exit 'Portable packer build'
    } finally { Pop-Location }
    $packed = Join-Path $env:CARGO_TARGET_DIR 'release\rustdesk-portable-packer.exe'
    Assert-File $packed
    if ((Get-Item -LiteralPath $packed).VersionInfo.OriginalFilename -cne 'MRDesk-Cliente.exe') { throw 'Portable branding mismatch.' }
    Copy-Item -LiteralPath $packed -Destination $artifact
}
Assert-File $artifact
$hash = (Get-FileHash -LiteralPath $artifact -Algorithm SHA256).Hash.ToLowerInvariant()
"$hash *$([IO.Path]::GetFileName($artifact))" | Set-Content -LiteralPath "$artifact.sha256" -Encoding ASCII
$provenance = @("source_commit=$revision","role=$Role","native_profile=$expected","artifact_sha256=$hash","status=unsigned candidate; not approved for production")
if ($Role -eq 'technician' -and -not $RepackSourceCommit) { $provenance += "msi_version=$MsiVersion" }
if ($CooperativeWorker) {
    $provenance += @("variant=$($BuildProfile.Variant)","worker_signed_sha256=$workerHash","worker_signer_sha256=$($BuildProfile.SignerSha256)",'payload_catalog=embedded in MSI; package still unsigned')
}
if ($ProductionWorker) {
    $provenance += "packaging_commit=$packagingRevision"
}
if ($RepackSourceCommit) {
    $provenance += @("packaging_commit=$packagingRevision","msi_version=$MsiVersion","source_pipeline=39","source_job=129","source_zip_sha256=577f8448d6d26fa8fcf8ea2d8c7bf43fc47e0f4a91820fdd3749caa640deebee","purpose=MSI upgrade test only; application binaries unchanged")
}
if ($ClientSourceCommit) {
    $provenance += @("packaging_commit=$packagingRevision","source_pipeline=42","source_job=137","recovered_files=95","independently_pinned_files=6","purpose=Client portable recovery; original application binaries unchanged")
}
$provenance | Set-Content -LiteralPath (Join-Path $Output 'distribution-provenance.txt') -Encoding ASCII
Write-Host "MRDESK_DISTRIBUTION_CANDIDATE_OK role=$Role"
