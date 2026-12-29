# MRDesk stable release pipeline. Windows PowerShell 5.1.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-f0-9]{40}$')][string]$Commit,
    [ValidateSet('Plan','InstallerPreview','Preview','Prepare','Publish')][string]$Mode = 'Plan',
    [ValidatePattern('^[a-f0-9]{40}/InstallerPreview-[a-f0-9]{32}$')][string]$ResumeInstallerPreview
)
$ErrorActionPreference = 'Stop'
if ($ResumeInstallerPreview -and $Mode -cne 'InstallerPreview') { throw 'Resume e restrito a InstallerPreview.' }
$Root = 'D:\MRDesk-Build'
$Repo = Join-Path $Root 'rustdesk'
$Repository = 'raffaelpereirasilva94-rgb/rustdesk'
$Pin = 'BB59FB9E670DE2278A78E48A4C4C3E2CCC029F538200AAEDB83FCB3274D87EA4'
$Thumb = '55BDA193312831EC7B4D3A1F9E490DFA6E3B8A64'
$PublicKey = 'EsymPK3Z4nzyWRfBaD+mBND2caqAN8j0YswRVp8OaRc='
$Baseline = 'e63b5f294b494fd98e97b9946c79e76246c1c277'
$SeedAudit = Join-Path $Root 'Audit-V042-Signed-MSI-7f82d95'
$SeedRelease = Join-Path $Root 'Release-V042-Production-7f82d95'
$SeedMsiHash = '73C8C69BD6D473DF5412B9B8498A98B8039994E679868BB4D60B971E3D34A5BB'
$Tag = "v$Version"
$Job = Join-Path $Root "Pipeline\$Version-$Commit"
$WorkerCache = Join-Path $Root 'Worker-V036-Homologation-0d36942\worker-build-d73ec9f63ea34728a19440716f182699'
$Sdk = Join-Path $Root 'flutter-release'
$Flutter = Join-Path $Sdk 'bin\flutter.bat'
$Verifier = Join-Path $Repo 'res\msi\verify_mrdesk_payload.py'
$Packager = Join-Path $Repo 'res\mrdesk\package-windows.ps1'
$CertFile = 'D:\MRDesk-Security\Code-Signing\MRDesk-Producao.cer'
$BootstrapGateTool = Join-Path $Root 'Setup-V041-R3-Production-4127d37\GateTool-Signed\MRDesk-GateTool.exe'
$BootstrapGateHash = '8DC2D0B1C891BB2AB17808C37655795E2B2AE48FC4243173B476B4039217B3B6'
$BootstrapBase = '6ecc3f9411a54983b4c0a81dbe4f5c3c5f562311'
$BootstrapBaseMsiHash = '4DE91A5D6874CE8AA571D3B82AA05C4863278311E641CB317BB1596E97555D43'
$SignTool = 'C:\Program Files (x86)\Windows Kits\10\bin\10.0.26100.0\x64\signtool.exe'
$Security = 'D:\MRDesk-Security\Update-Signing-Production'
$RootPath = "Cert:\CurrentUser\Root\$Thumb"
$Names = @('MRDesk-Tecnico.msi','mrdesk-technician-update.json','mrdesk-technician-update.json.sig')
$Steps = @('Core','Flutter','Preview','PreviewApproval','Worker','SignedWorker','Package','SignedMSI','Audit','Release')
# V047 adds exactly one audited Discovery WebP to the 111-file Stable payload.
$ExpectedMsiFiles = if ($Version -ceq '0.4.7') { 112 } else { 111 }
function CheckExit($Task) { if ($LASTEXITCODE -ne 0) { throw "$Task (exit $LASTEXITCODE)" } }
function Hash($Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
function AssertHash($Path,$Expected) { if ((Hash $Path) -cne $Expected) { throw "Hash divergente: $Path" } }
function AssertSource {
    Set-Location $Repo
    $h = git rev-parse HEAD; CheckExit 'HEAD'
    if ($h -cne $Commit) { throw 'HEAD divergente. Selecione o commit aprovado.' }
    $dirty = @(git status --porcelain --untracked-files=no --ignore-submodules=none); CheckExit 'git status'
    if ($dirty.Count) { throw 'Worktree rastreado alterado.' }
    if ((Get-Content 'res\mrdesk\technician-version.txt' -Raw).Trim() -cne $Version) { throw 'Versao nao corresponde ao codigo-fonte.' }
    git merge-base --is-ancestor $Baseline $Commit; CheckExit 'Baseline Stable'
    if ((git remote get-url origin) -cne "https://github.com/$Repository.git") { throw 'Repositorio divergente.' }
    $p = Get-Content -LiteralPath $Packager -Raw
    if ($p -notmatch 'CompiledSourceCommit') { throw 'Empacotador reutilizavel ausente.' }
    foreach ($scriptPath in @($Packager,(Join-Path $Repo 'res\mrdesk\release-stable.ps1'))) {
        $parseTokens = $null
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($scriptPath,[ref]$parseTokens,[ref]$parseErrors) | Out-Null
        if (@($parseErrors).Count -ne 0) { throw "Sintaxe invalida: $scriptPath" }
    }
}
function Inventory($Dir) {
    $item = Get-Item -LiteralPath $Dir -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Diretorio invalido: $Dir" }
    $m = [ordered]@{}
    foreach ($f in (Get-ChildItem -LiteralPath $Dir -Recurse -Force | Sort-Object FullName)) {
        if ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Reparse point: $($f.FullName)" }
        if (-not $f.PSIsContainer) { $m[$f.FullName.Substring($Dir.Length+1)] = Hash $f.FullName }
    }
    return $m
}
function CompareInventory($Expected,$Dir) {
    $actual = Inventory $Dir
    if ($Expected.Count -ne $actual.Count) { throw "Inventario divergente: $Dir" }
    foreach ($n in $Expected.Keys) { if (-not $actual.Contains($n) -or $actual[$n] -cne $Expected[$n]) { throw "Artefato divergente: $n" } }
}
function CopyTree($From,$To) {
    $inv = Inventory $From
    New-Item -ItemType Directory -Path $To -Force | Out-Null
    foreach ($n in $inv.Keys) {
        $dst = Join-Path $To $n
        New-Item -ItemType Directory -Path (Split-Path $dst -Parent) -Force | Out-Null
        [IO.File]::Copy((Join-Path $From $n),$dst,$false)
    }
    CompareInventory $inv $To
}
function ReadStep($Name) {
    $receipt = Join-Path $Job "$Name.json"
    if (-not (Test-Path -LiteralPath $receipt)) { return $null }
    $r = Get-Content -LiteralPath $receipt -Raw | ConvertFrom-Json
    if ($r.commit -cne $Commit -or $r.version -cne $Version -or $r.step -cne $Name -or $r.attempt -notmatch '^[a-zA-Z0-9-]+$') { throw 'Checkpoint invalido.' }
    $index = [Array]::IndexOf($Steps,$Name)
    if ($index -lt 0) { throw 'Etapa desconhecida.' }
    $deps = @($r.dependencies.PSObject.Properties | ForEach-Object { $_.Name })
    if ($deps.Count -ne $index) { throw 'Dependencias do checkpoint divergentes.' }
    for ($i=0; $i -lt $index; $i++) {
        $prior=$Steps[$i]
        $prop=$r.dependencies.PSObject.Properties[$prior]
        if ($null -eq $prop) { throw "Dependencia ausente: $prior" }
        AssertHash (Join-Path $Job "$prior.json") $prop.Value
    }
    $dir = Join-Path $Job $r.attempt
    $m = [ordered]@{}
    foreach ($p in $r.files.PSObject.Properties) { $m[$p.Name] = $p.Value }
    CompareInventory $m $dir
    return $dir
}
function Step($Name,[scriptblock]$Action) {
    AssertSource
    $existing = ReadStep $Name
    if ($existing) { Write-Host "STEP=$Name REUSED=True"; return $existing }
    $deps=[ordered]@{}
    $index=[Array]::IndexOf($Steps,$Name)
    for ($i=0; $i -lt $index; $i++) {
        $prior=$Steps[$i]
        if (-not (ReadStep $prior)) { throw "Checkpoint anterior ausente: $prior" }
        $deps[$prior]=Hash (Join-Path $Job "$prior.json")
    }
    $attempt = "$Name-$([guid]::NewGuid().ToString('N'))"
    $dir = Join-Path $Job $attempt
    New-Item -ItemType Directory -Path $dir | Out-Null
    Write-Host "STEP=$Name START"
    & $Action $dir | Out-Host
    AssertSource
    $inv = Inventory $dir
    if ($inv.Count -eq 0) { throw 'Checkpoint vazio.' }
    foreach ($prior in $deps.Keys) { AssertHash (Join-Path $Job "$prior.json") $deps[$prior] }
    $r = [ordered]@{version=$Version;commit=$Commit;step=$Name;attempt=$attempt;dependencies=$deps;files=$inv}
    $tmp = Join-Path $Job "$Name-$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($tmp,($r | ConvertTo-Json -Depth 5),(New-Object Text.UTF8Encoding($false)))
    [IO.File]::Move($tmp,(Join-Path $Job "$Name.json"))
    Write-Host "STEP=$Name OK"
    return $dir
}
function AssertV047DiscoveryPayload($Dir) {
    if ($Version -cne '0.4.7') { return }
    if ((Inventory $Dir).Count -ne 96) { throw 'Inventario do runner V047 divergente.' }
    $hash = 'BDA7F6259764BFAC1D92DE0E9907D58583F540B27AC7B4D9A1319C2B052587A2'
    AssertHash (Join-Path $Repo 'flutter\assets\mrdesk_discovery_paint.webp') $hash
    AssertHash (Join-Path $Dir 'data\flutter_assets\assets\mrdesk_discovery_paint.webp') $hash
}
function AssertPreviewApproval {
    $preview=ReadStep 'Preview'
    $runner=ReadStep 'Flutter'
    $approvalDir=ReadStep 'PreviewApproval'
    if (-not $preview -or -not $runner -or -not $approvalDir) { throw 'Previa ou aprovacao ausente.' }
    CompareInventory (Inventory $runner) $preview
    AssertV047DiscoveryPayload $preview
    $approved=Get-Content -LiteralPath (Join-Path $approvalDir 'approval.json') -Raw | ConvertFrom-Json
    if ($approved.version -cne $Version -or $approved.commit -cne $Commit -or $approved.preview_receipt_sha256 -cne (Hash (Join-Path $Job 'Preview.json')) -or $approved.flutter_receipt_sha256 -cne (Hash (Join-Path $Job 'Flutter.json')) -or $approved.preview_exe_sha256 -cne (Hash (Join-Path $preview 'MRDesk.exe'))) { throw 'Aprovacao de previa divergente.' }
}
function WithTrust([scriptblock]$Action) {
    AssertHash $CertFile $Pin
    $cert = Get-Item "Cert:\CurrentUser\My\$Thumb"
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $actual = [BitConverter]::ToString($sha.ComputeHash($cert.RawData)).Replace('-','') } finally { $sha.Dispose() }
    $eku = @($cert.Extensions | Where-Object {$_.Oid.Value -eq '2.5.29.37'} | ForEach-Object {$_.EnhancedKeyUsages} | ForEach-Object {$_.Value})
    if ($actual -cne $Pin -or -not $cert.HasPrivateKey -or (Get-Date) -lt $cert.NotBefore -or (Get-Date) -gt $cert.NotAfter -or $eku -notcontains '1.3.6.1.5.5.7.3.3') { throw 'Certificado privado invalido.' }
    $was = Test-Path $RootPath
    try {
        if (-not $was) { Import-Certificate -FilePath $CertFile -CertStoreLocation 'Cert:\CurrentUser\Root' | Out-Null }
        $public = Get-Item $RootPath
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $actual = [BitConverter]::ToString($sha.ComputeHash($public.RawData)).Replace('-','') } finally { $sha.Dispose() }
        if ($actual -cne $Pin -or $public.HasPrivateKey) { throw 'Root divergente.' }
        & $Action
    } finally {
        if (-not $was -and (Test-Path $RootPath)) { Remove-Item $RootPath }
        if ((Test-Path $RootPath) -ne $was) { throw 'Root trust nao restaurada.' }
    }
}
function AssertSignature($Path) {
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate) { throw 'Authenticode invalido.' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $p = [BitConverter]::ToString($sha.ComputeHash($sig.SignerCertificate.RawData)).Replace('-','') } finally { $sha.Dispose() }
    if ($p -cne $Pin) { throw 'Signer divergente.' }
    & $SignTool verify /pa /v $Path | Out-Host; CheckExit 'SignTool verify'
}
function SignCopy($From,$To) {
    if ((Get-AuthenticodeSignature -LiteralPath $From).Status -ne 'NotSigned') { throw 'Esperado arquivo unsigned.' }
    [IO.File]::Copy($From,$To,$false)
    & $SignTool sign /fd SHA256 /s My /sha1 $Thumb $To | Out-Host; CheckExit 'SignTool sign'
    AssertSignature $To
}
function BuildEnvironment {
    $env:CARGO_HOME = Join-Path $Root 'cargo'
    $env:RUSTUP_HOME = Join-Path $Root 'rustup'
    $env:RUSTUP_TOOLCHAIN = '1.75.0-x86_64-pc-windows-msvc'
    $env:CARGO_BUILD_JOBS = '1'
    $env:VCPKG_ROOT = Join-Path $Root 'vcpkg'
    $env:VCPKG_DEFAULT_TRIPLET = 'x64-windows-static'
    $env:LIBCLANG_PATH = Join-Path $Root 'llvm\bin'
    $env:Path = "$env:CARGO_HOME\bin;$env:LIBCLANG_PATH;$Root\nuget;$env:Path"
    $env:MRDESK_RELEASE_PROFILE = 'technician'
    $env:MRDESK_UPDATE_HOMOLOGATION = '0'
    $env:MRDESK_UPDATE_SESSION_GATE = '1'
    $env:MRDESK_PREVIEW_BRANDING = '1'
    $env:MRDESK_CLIENT_RELEASE = '0'
    $env:MRDESK_ID_SERVER = '45.226.45.20:21116'
    $env:MRDESK_RELAY_SERVER = '45.226.45.20:21117'
    $env:MRDESK_SERVER_KEY = 'Jn9jAgxGBEq3dID4eh98eXNzo+WLCCh274GoxIyPn0Y='
    $env:MRDESK_UPDATE_PUBLIC_KEY = $PublicKey
    $rust = rustc --version; CheckExit 'Rust'
    if ($rust -notmatch '^rustc 1\.75\.0 ') { throw 'Rust divergente.' }
    if (-not (Test-Path "$env:VCPKG_ROOT\installed\x64-windows-static\include")) { throw 'VCPKG ausente.' }
}
function ValidateWorker($Path) {
    # Native profile probe is bounded, as in the approved packager.
    $p = & python -c "import subprocess,sys; r=subprocess.run([sys.argv[1],'--mrdesk-worker-build-profile'],capture_output=True,text=True,timeout=30,check=True); print(r.stdout.strip())" $Path
    CheckExit 'Worker profile'
    if ($p -cne "MRDESK_WORKER_PROFILE=technician;VERSION=$Version;ARCH=x86_64;CHANNEL=stable;GATE=true") { throw 'Worker profile divergente.' }
}
function Latest {
    $raw = & gh api --hostname github.com "repos/$Repository/releases/latest"; CheckExit 'Latest'
    return ($raw | Out-String | ConvertFrom-Json)
}
function ManifestTool($ModeName,$Dir,$MsiPath='-') {
    $code = @'
import base64, getpass, hashlib, json, pathlib, shutil, sys, warnings
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey, Ed25519PrivateKey
from cryptography.exceptions import InvalidSignature
mode, directory, msi, version, security = sys.argv[1:]
d = pathlib.Path(directory)
name = "MRDesk-Tecnico.msi"
manifest = "mrdesk-technician-update.json"
context = b"MRDesk technician update manifest v1\n"
public_text = "EsymPK3Z4nzyWRfBaD+mBND2caqAN8j0YswRVp8OaRc="
public_raw = base64.b64decode(public_text, validate=True)
public = Ed25519PublicKey.from_public_bytes(public_raw)
homolog = Ed25519PublicKey.from_public_bytes(base64.b64decode("NcRbruV6U2gDmb+aghJ2iT28gduJ6AQWbNw2uWU3h58=", validate=True))
def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest().upper()
def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)
def contract(p):
    return dict(schema_version=1, app="mrdesk", role="technician", channel="stable", platform="windows",
                arch="x86_64", format="msi", version=version, file_name=name,
                url="https://github.com/raffaelpereirasilva94-rgb/rustdesk/releases/download/v"+version+"/"+name,
                size=p.stat().st_size, sha256=digest(p))
def verify():
    require({p.name for p in d.iterdir()} == {name,manifest,manifest+".sig"}, "Release inventory")
    raw=(d/manifest).read_bytes()
    encoded=(d/(manifest+".sig")).read_bytes()
    sig=base64.b64decode(encoded,validate=True)
    require(len(sig)==64 and base64.b64encode(sig)==encoded,"Signature format")
    public.verify(sig,context+raw)
    data=json.loads(raw)
    data["sha256"]=data["sha256"].upper()
    require(data==contract(d/name),"Manifest contract")
    for key, alternative in [(public,context+raw+b" "),(homolog,context+raw)]:
        try: key.verify(sig,alternative)
        except InvalidSignature: pass
        else: raise RuntimeError("Negative signature check failed")
    print("STABLE_MANIFEST_VALID=True")
if mode=="sign":
    require(not any(d.iterdir()),"Release output not empty")
    keydir=pathlib.Path(security)
    require((keydir/"mrdesk-update-public.txt").read_text(encoding="utf-8-sig").strip()==public_text,"Public pin")
    source=pathlib.Path(msi)
    raw=(json.dumps(contract(source),ensure_ascii=True,indent=2)+"\n").encode()
    require(sys.stdin.isatty(),"Interactive console required")
    warnings.simplefilter("error",getpass.GetPassWarning)
    password=getpass.getpass("Senha local da chave Ed25519 PRODUCAO: ")
    try: key=serialization.load_pem_private_key((keydir/"mrdesk-update-private.pem").read_bytes(),password=password.encode())
    finally: del password
    require(isinstance(key,Ed25519PrivateKey) and key.public_key().public_bytes(serialization.Encoding.Raw,serialization.PublicFormat.Raw)==public_raw,"Signing key mismatch")
    sig=key.sign(context+raw)
    del key
    public.verify(sig,context+raw)
    with source.open("rb") as src,(d/name).open("xb") as dst: shutil.copyfileobj(src,dst)
    (d/manifest).write_bytes(raw)
    (d/(manifest+".sig")).write_bytes(base64.b64encode(sig))
    require(digest(source)==digest(d/name),"MSI copy mismatch")
elif mode!="verify":
    raise RuntimeError("Unknown operation")
verify()
'@
    $tmp=Join-Path ([IO.Path]::GetTempPath()) ("mrdesk-manifest-"+[guid]::NewGuid().ToString('N')+".py")
    try {
        [IO.File]::WriteAllText($tmp,$code,(New-Object Text.UTF8Encoding($false)))
        & python $tmp $ModeName $Dir $MsiPath $Version $Security | Out-Host
        CheckExit 'Manifesto'
    } finally { if (Test-Path $tmp) { Remove-Item $tmp } }
}

if ($env:COMPUTERNAME -ne 'DESKTOP-2TAO6GK') { throw 'Computador de compilacao incorreto.' }
AssertSource
. (Join-Path $Repo 'res\mrdesk\update-build-profile.ps1')
$stable = Get-MRDeskUpdateBuildProfile -Channel stable
if ($stable.Channel -cne 'stable' -or $stable.Authorized -ne $true -or $stable.SignerSha256 -cne $Pin -or $stable.PublicKey -cne $PublicKey) { throw 'Perfil Stable divergente.' }
Write-Host "VERSION=$Version COMMIT=$Commit MODE=$Mode"
if ($Mode -eq 'Plan') {
    git diff --stat $Baseline $Commit
    CheckExit 'Diff'
    Write-Host 'PREVIEW_GATE_CONFIGURED=True; PILOT_GATE_CONFIGURED=True'
    Write-Host 'STABLE_MSI_BOOTSTRAP_CONFIGURED=True; INSTALLER_PREVIEW_AVAILABLE=True'
    Write-Host 'PLAN_OK=True; NO_BUILD=True; NO_PUBLICATION=True'
    return
}
if ([version]$Version -le [version]'0.4.2') { throw 'Pipeline nao substitui releases ja aprovadas.' }
New-Item -ItemType Directory -Path $Job -Force | Out-Null
$mutex = New-Object Threading.Mutex($false,'Global\MRDeskStableReleasePipeline')
if (-not $mutex.WaitOne(0)) { $mutex.Dispose(); throw 'Outra execucao em andamento.' }
try {
    if ($Mode -eq 'InstallerPreview') {
        # Package-only lab mode of the existing pipeline, deliberately outside
        # the Release checkpoints. It cannot create a manifest or publish.
        if ($Version -cne '0.4.3' -or $Commit -ceq $BootstrapBase -or (Latest).tag_name -cne 'v0.4.3') { throw 'InstallerPreview exige a V043 publicada e commit de empacotamento distinto.' }
        if (-not $ResumeInstallerPreview) {
            # Packaging needs NuGet, not the Rust/Flutter build environment.
            $nugetDir = Join-Path $Root 'nuget'
            $nugetExe = Join-Path $nugetDir 'nuget.exe'
            if (-not (Test-Path -LiteralPath $nugetExe -PathType Leaf)) { throw "NuGet ausente no diretorio aprovado: $nugetExe" }
            $env:Path = "$nugetDir;$env:Path"
            $resolvedNuget = Get-Command nuget.exe -CommandType Application -ErrorAction Stop
            if ($resolvedNuget.Source -ine $nugetExe) { throw 'NuGet resolvido fora do diretorio aprovado.' }
            Write-Host "PACKAGING_NUGET=$nugetExe"
        }
        AssertHash $CertFile $Pin
        AssertHash $BootstrapGateTool $BootstrapGateHash
        $original = & {
            $Commit = $BootstrapBase
            $Job = Join-Path $Root "Pipeline\0.4.3-$BootstrapBase"
            foreach ($name in $Steps) { if (-not (ReadStep $name)) { throw "Checkpoint original ausente: $name" } }
            AssertPreviewApproval
            [PSCustomObject]@{
                Input = Join-Path (ReadStep 'Package') 'Input'
                SignedWorker = Join-Path (ReadStep 'SignedWorker') 'MRDesk-UpdateWorker.exe'
                Audit = ReadStep 'Audit'
                Msi = Join-Path (ReadStep 'Release') 'MRDesk-Tecnico.msi'
            }
        }
        AssertHash $original.Msi $BootstrapBaseMsiHash
        AssertHash $original.SignedWorker (Hash (Join-Path $original.Audit 'Updater\MRDesk-UpdateWorker.exe'))
        & python $Verifier $original.Msi $original.Audit '0.4.3'; CheckExit 'Auditoria do MSI Stable original'
        if ((Inventory $original.Audit).Count -ne 111) { throw 'Payload original divergente.' }
        $packagingCommit = $Commit
        if ($ResumeInstallerPreview) {
            $parts = $ResumeInstallerPreview.Split('/')
            $packagingCommit = $parts[0]
            git merge-base --is-ancestor $packagingCommit $Commit; CheckExit 'Ancestral da previa'
            $changes = @(git diff --name-only $packagingCommit $Commit); CheckExit 'Escopo da retomada'
            if (@($changes | Where-Object { $_ -cne 'res/mrdesk/release-stable.ps1' }).Count) { throw 'Empacotador ou fonte alterados desde a previa; nao retomar.' }
            $oldJob = Join-Path $Root "Pipeline\0.4.3-$packagingCommit"
            foreach ($dir in @($oldJob,(Join-Path $oldJob $parts[1]))) {
                $item = Get-Item -LiteralPath $dir -Force
                if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Diretorio de retomada invalido.' }
            }
            $attempt = Join-Path $oldJob $parts[1]
            $null = Inventory $attempt
            if (Test-Path -LiteralPath (Join-Path $attempt 'Signed')) { throw 'Ja existe uma tentativa de assinatura; preservar e investigar.' }
            $app = Join-Path $attempt 'Input'
            $out = Join-Path $attempt 'Unsigned'
            $stdout = Join-Path $attempt 'wix-stdout.log'
            $stderr = Join-Path $attempt 'wix-stderr.log'
            WithTrust {
                AssertSignature $original.Msi
                AssertSignature $original.SignedWorker
                AssertSignature $BootstrapGateTool
            }
            Write-Host 'INSTALLER_PREVIEW_RESUMED=True; NO_COMPILATION=True'
        } else {
            $attempt = Join-Path $Job "InstallerPreview-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path $attempt | Out-Null
            $app = Join-Path $attempt 'Input'
            CopyTree $original.Input $app
            $out = Join-Path $attempt 'Unsigned'
            $stdout = Join-Path $attempt 'wix-stdout.log'
            $stderr = Join-Path $attempt 'wix-stderr.log'
            WithTrust {
                AssertSignature $original.Msi
                AssertSignature $original.SignedWorker
                AssertSignature $BootstrapGateTool
                $argsList=@('-NoProfile','-ExecutionPolicy','RemoteSigned','-File',('"' + $Packager + '"'),'-Role','technician','-App',('"' + $app + '"'),'-Output',('"' + $out + '"'),'-ProductionWorker',('"' + $original.SignedWorker + '"'),'-CompiledSourceCommit',$BootstrapBase,'-ProductionBootstrapGateTool',('"' + $BootstrapGateTool + '"'))
                $p=Start-Process -FilePath "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $argsList -NoNewWindow -Wait -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
                if ($p.ExitCode -ne 0) { throw "Empacotamento falhou; logs: $attempt" }
            }
        }
        CompareInventory (Inventory $original.Input) $app
        $warnings=@(Get-Content $stdout,$stderr | ForEach-Object {$_.Trim()} | Where-Object {$_ -match '(?i)\bwarning\s+[A-Z]+\d+:'} | Sort-Object -Unique)
        $ids=@($warnings | ForEach-Object {if ($_ -match 'warning WIX1076: ICE60: The file (\S+) is not a Font') {$Matches[1]}} | Sort-Object -Unique)
        $known=@('fil2_2NF5rmNp0aPLiaxxX.hZTmkuw','filLA1vVrSmms4.tGdgqKCKMlXs6wc','filQfdH66C1nQuI5MklEmiYUYYEhuM','filVwxSnigzVBefvgM__hST_5dhuII','fila_InVdAcaQ3HnMit84egFYaI4XA','filgw5xutoUY5octjQaC8Mv7bE0b9E','filhJmjtF7_UiVQ3n2QypTb3TZAUkA','filjSWZwlYEz98.YXgaKwCoC.ceV2k','filua4853CVOKd6sEuHUNEphUs9RyU')
        if ($warnings.Count -ne 9 -or $ids.Count -ne 9 -or @(Compare-Object $known $ids -CaseSensitive).Count -ne 0) { throw "Avisos WiX divergentes; revisar logs: $attempt" }
        $candidate = Join-Path $out 'MRDesk-Tecnico.msi'
        $unsignedHash = Hash $candidate
        if ((Get-Content -LiteralPath "$candidate.sha256" -Raw).Trim() -ine "$unsignedHash *MRDesk-Tecnico.msi") { throw 'SHA256 do candidato divergente.' }
        $prov = Get-Content -LiteralPath (Join-Path $out 'distribution-provenance.txt')
        foreach ($line in @("source_commit=$BootstrapBase","packaging_commit=$packagingCommit","artifact_sha256=$($unsignedHash.ToLowerInvariant())",'msi_version=0.4.3',"worker_signed_sha256=$(Hash $original.SignedWorker)","worker_signer_sha256=$Pin","bootstrap_gate_sha256=$BootstrapGateHash")) {
            if ($prov -cnotcontains $line) { throw "Proveniencia do candidato divergente: $line" }
        }
        if ((Get-AuthenticodeSignature -LiteralPath $candidate).Status -ne 'NotSigned') { throw 'Esperado MSI unsigned.' }
        & python $Verifier $candidate $original.Audit '0.4.3' --bootstrap-cert $CertFile; CheckExit 'Auditoria do candidato unsigned'
        AssertHash $original.Msi $BootstrapBaseMsiHash
        AssertSource
        Write-Host 'CORE_REUSED=True; FLUTTER_REUSED=True; SIGNED_WORKER_REUSED=True; PAYLOAD_MATCH=True; NO_PUBLICATION=True'
        Write-Host "INSTALLER_PREVIEW_UNSIGNED=$candidate"
        if ((Read-Host 'Digite ASSINAR MSI PREVIA para assinar somente o candidato de laboratorio') -cne 'ASSINAR MSI PREVIA') { return }
        $signedDir = Join-Path $attempt 'Signed'
        New-Item -ItemType Directory -Path $signedDir | Out-Null
        $signedCandidate = Join-Path $signedDir 'MRDesk-Tecnico.msi'
        AssertHash $candidate $unsignedHash
        WithTrust { SignCopy $candidate $signedCandidate }
        AssertHash $candidate $unsignedHash
        & python $Verifier $signedCandidate $original.Audit '0.4.3' --bootstrap-cert $CertFile; CheckExit 'Auditoria do candidato assinado'
        AssertHash $original.Msi $BootstrapBaseMsiHash
        if ((Latest).tag_name -cne 'v0.4.3') { throw 'Latest mudou; candidato preservado somente para auditoria.' }
        $hash = Hash $signedCandidate
        "$hash *MRDesk-Tecnico.msi" | Set-Content -LiteralPath "$signedCandidate.sha256" -Encoding ASCII
        @("compiled_source_commit=$BootstrapBase","packaging_commit=$packagingCommit","signing_pipeline_commit=$Commit","unsigned_msi_sha256=$unsignedHash","original_msi_sha256=$BootstrapBaseMsiHash","candidate_msi_sha256=$hash",'purpose=clean VM installer preview only; same-version replacement prohibited; no manifest; no publication') | Set-Content -LiteralPath (Join-Path $signedDir 'bootstrap-provenance.txt') -Encoding ASCII
        Write-Host "INSTALLER_PREVIEW_OUTPUT=$signedDir"
        Write-Host "INSTALLER_PREVIEW_MSI_SHA256=$hash"
        Write-Host 'INSTALLER_PREVIEW_OK=True; CLEAN_VM_TEST_PENDING=True; NO_MANIFEST=True; NO_PUBLICATION=True'
        return
    }
    if ($Mode -in @('Preview','Prepare')) {
        $previous=Latest
        if ($previous.tag_name -notmatch '^v\d+\.\d+\.\d+$' -or [version]($previous.tag_name.Substring(1)) -ge [version]$Version) { throw 'Versao nao superior a Latest.' }
        # No prepare work may start without a verified preview of this exact commit.
        if ($Mode -eq 'Prepare') {
            foreach ($name in @('Core','Flutter','Preview')) {
                if (-not (ReadStep $name)) { throw 'Previa ausente: execute Preview primeiro.' }
            }
            $preview = ReadStep 'Preview'
            $runner = ReadStep 'Flutter'
            CompareInventory (Inventory $runner) $preview
            AssertV047DiscoveryPayload $preview
            if (-not (ReadStep 'PreviewApproval')) {
                $previewHash = Hash (Join-Path $preview 'MRDesk.exe')
                Write-Host "PREVIEW_VERSION=$Version COMMIT=$Commit PREVIEW_EXE_SHA256=$previewHash"
                Write-Host 'Confirme somente apos avaliar uma copia da previa na VM isolada.'
                if ((Read-Host "Digite APROVAR PREVIA $Version para autorizar este candidato") -cne "APROVAR PREVIA $Version") {
                    Write-Host 'PREVIEW_APPROVED=False; NO_PACKAGING=True; NO_PUBLICATION=True'
                    return
                }
                $approval = Step 'PreviewApproval' {
                    param($dir)
                    [ordered]@{
                        version=$Version
                        commit=$Commit
                        preview_receipt_sha256=(Hash (Join-Path $Job 'Preview.json'))
                        flutter_receipt_sha256=(Hash (Join-Path $Job 'Flutter.json'))
                        preview_exe_sha256=$previewHash
                        approved_utc=([DateTime]::UtcNow.ToString('o'))
                    } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dir 'approval.json') -Encoding UTF8
                }
            }
            AssertPreviewApproval
            Write-Host 'PREVIEW_APPROVED=True'
        }
        BuildEnvironment
        $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
        $vs = & $vswhere -latest -products '*' -version '[17.0,18.0)' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        CheckExit 'Visual Studio'; if (-not $vs) { throw 'MSVC ausente.' }
        $core = Step 'Core' {
            param($dir)
            Remove-Item Env:RUSTFLAGS,Env:CARGO_TARGET_DIR -ErrorAction SilentlyContinue
            $cmd = 'call "{0}" -arch=x64 -host_arch=x64 && set "VCPKG_ROOT={1}" && set "VCPKG_DEFAULT_TRIPLET=x64-windows-static" && cargo build --locked --features hwcodec,vram,flutter --lib --release --jobs 1' -f (Join-Path $vs 'Common7\Tools\VsDevCmd.bat'),$env:VCPKG_ROOT
            & cmd.exe /d /c $cmd; CheckExit 'Core'
            Copy-Item 'target\release\librustdesk.dll','target\release\deps\dylib_virtual_display.dll' -Destination $dir
        }
        $runner = Step 'Flutter' {
            param($dir)
            foreach ($n in @('librustdesk.dll','dylib_virtual_display.dll')) {
                $source = if ($n -eq 'librustdesk.dll') { "target\release\$n" } else { "target\release\deps\$n" }
                AssertHash $source (Hash (Join-Path $core $n))
            }
            $sdkFiles = @('packages\flutter_tools\lib\src\windows\visual_studio.dart','bin\cache\flutter_tools.snapshot','bin\cache\flutter_tools.stamp')
            $backup = Join-Path $Job "SDKBackup-$([guid]::NewGuid().ToString('N'))"; New-Item -ItemType Directory -Path $backup | Out-Null
            $sdkHash = @{}
            foreach ($n in $sdkFiles) { $src = Join-Path $Sdk $n; $dst = Join-Path $backup (Split-Path $n -Leaf); $sdkHash[$n] = Hash $src; Copy-Item $src $dst; AssertHash $dst $sdkHash[$n] }
            $visual = Join-Path $Sdk $sdkFiles[0]
            $orig = [IO.File]::ReadAllText($visual)
            $old = '_minimumSupportedVersion.toString(),'
            if ([regex]::Matches($orig,[regex]::Escape($old)).Count -ne 1) { throw 'SDK inesperado: restaure backup se necessario.' }
            try {
                [IO.File]::WriteAllText($visual,$orig.Replace($old,"'[17.0,18.0)',"),(New-Object Text.UTF8Encoding($false)))
                Remove-Item (Join-Path $Sdk $sdkFiles[1]),(Join-Path $Sdk $sdkFiles[2]) -Force
                Set-Location (Join-Path $Repo 'flutter')
                if ($Version -ceq '0.4.7') {
                    & $Flutter test --no-pub test/mr_technician_chrome_test.dart test/mr_news_test.dart test/mr_news_cache_test.dart test/mr_discovery_test.dart test/mrdesk_update_cache_test.dart
                    CheckExit 'Testes Flutter V047'
                } else {
                    & $Flutter test --no-pub test/mr_technician_chrome_test.dart --plain-name 'device identity always uses the formatted remote ID'; CheckExit 'Teste Flutter'
                }
                & $Flutter build windows --release --no-pub --dart-define=MR_TECHNICIAN_PREVIEW=true --build-name=$Version --build-number=0; CheckExit 'Flutter build'
            } finally {
                foreach ($n in $sdkFiles) { $src=Join-Path $backup (Split-Path $n -Leaf); AssertHash $src $sdkHash[$n]; Copy-Item $src (Join-Path $Sdk $n) -Force; AssertHash (Join-Path $Sdk $n) $sdkHash[$n] }
            }
            $built = Join-Path $Repo 'flutter\build\windows\x64\runner\Release'
            if ((Get-Item (Join-Path $built 'MRDesk.exe')).VersionInfo.ProductVersion -cne "$Version+0") { throw 'Runner version divergente.' }
            foreach ($n in @('librustdesk.dll','dylib_virtual_display.dll')) { AssertHash (Join-Path $built $n) (Hash (Join-Path $core $n)) }
            if (Test-Path (Join-Path $built 'Updater')) { throw 'Updater inesperado.' }
            AssertV047DiscoveryPayload $built
            CopyTree $built $dir
        }
        if ($Mode -eq 'Preview') {
            $preview = Step 'Preview' {
                param($dir)
                CopyTree $runner $dir
            }
            CompareInventory (Inventory $runner) $preview
            AssertV047DiscoveryPayload $preview
            Write-Host "PREVIEW_OUTPUT=$preview"
            Write-Host "PREVIEW_EXE_SHA256=$(Hash (Join-Path $preview 'MRDesk.exe'))"
            Write-Host 'Copie a pasta completa para VM de testes isolada, desconectada da rede, sem MRDesk instalado ou em execucao. Abra a copia de MRDesk.exe sem instalar. Nao execute o checkpoint original.'
            Write-Host 'PIPELINE_PREVIEW_OK=True; APPROVAL_PENDING=True; NO_SIGNING=True; NO_MSI=True; NO_PUBLICATION=True'
            return
        }
        $worker = Step 'Worker' {
            param($dir)
            $env:CARGO_TARGET_DIR=$WorkerCache; $env:RUSTFLAGS='-C target-feature=+crt-static'
            try {
                $cmd='call "{0}" && set "VCPKG_ROOT={1}" && set "VCPKG_DEFAULT_TRIPLET=x64-windows-static" && cargo build --locked --release --target x86_64-pc-windows-msvc --no-default-features --features mrdesk-update-worker --bin mrdesk-update-worker --jobs 1' -f (Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'),$env:VCPKG_ROOT
                & cmd.exe /d /c $cmd; CheckExit 'Worker'
                Copy-Item (Join-Path $WorkerCache 'x86_64-pc-windows-msvc\release\mrdesk-update-worker.exe') (Join-Path $dir 'MRDesk-UpdateWorker.exe')
                ValidateWorker (Join-Path $dir 'MRDesk-UpdateWorker.exe')
            } finally { Remove-Item Env:RUSTFLAGS,Env:CARGO_TARGET_DIR -ErrorAction SilentlyContinue }
        }
        if (-not (ReadStep 'SignedWorker')) {
            if ((Read-Host 'Digite ASSINAR para autorizar assinatura local Worker e MSI') -cne 'ASSINAR') { return }
        }
        $signed = Step 'SignedWorker' { param($dir)
            WithTrust { SignCopy (Join-Path $worker 'MRDesk-UpdateWorker.exe') (Join-Path $dir 'MRDesk-UpdateWorker.exe') }
        }
        $package = Step 'Package' { param($dir)
            # Driver complements are taken only from the audited V042 MSI.
            AssertHash (Join-Path $SeedRelease 'MRDesk-Tecnico.msi') $SeedMsiHash
            & python $Verifier (Join-Path $SeedRelease 'MRDesk-Tecnico.msi') $SeedAudit 0.4.2; CheckExit 'Baseline payload'
            $app = Join-Path $dir 'Input'; CopyTree $runner $app
            $extras = @('drivers\RustDeskPrinterDriver\rustdeskprinterdriver.cat','drivers\RustDeskPrinterDriver\RustDeskPrinterDriver.gpd','drivers\RustDeskPrinterDriver\RustDeskPrinterDriver.inf','drivers\RustDeskPrinterDriver\RustDeskPrinterDriver-manifest.ini','drivers\RustDeskPrinterDriver\RustDeskPrinterDriverRenderFilter.dll','drivers\RustDeskPrinterDriver\RustDeskPrinterDriverRenderFilter-PipelineConfig.xml','printer_driver_adapter.dll','usbmmidd_v2\idd_instructions.txt','usbmmidd_v2\License.txt','usbmmidd_v2\usbmmidd.cat','usbmmidd_v2\usbmmIdd.inf','usbmmidd_v2\x64\usbmmIdd.dll','WindowInjection.dll')
            foreach ($n in $extras) { $dst=Join-Path $app $n; New-Item -ItemType Directory -Path (Split-Path $dst -Parent) -Force | Out-Null; [IO.File]::Copy((Join-Path $SeedAudit $n),$dst,$false) }
            $stageInventory=Inventory $app
            if ($stageInventory.Count -ne ($ExpectedMsiFiles - 3)) { throw 'Stage mudou: revisar inventario.' }
            $out=Join-Path $dir 'MSI'; $stdout=Join-Path $dir 'wix-stdout.log'; $stderr=Join-Path $dir 'wix-stderr.log'
            WithTrust {
                $sw=Join-Path $signed 'MRDesk-UpdateWorker.exe'; AssertSignature $sw; ValidateWorker $sw
                AssertHash $BootstrapGateTool $BootstrapGateHash; AssertSignature $BootstrapGateTool
                $argsList=@('-NoProfile','-ExecutionPolicy','RemoteSigned','-File',('"' + $Packager + '"'),'-Role','technician','-App',('"' + $app + '"'),'-Output',('"' + $out + '"'),'-ProductionWorker',('"' + $sw + '"'),'-CompiledSourceCommit',$Commit,'-ProductionBootstrapGateTool',('"' + $BootstrapGateTool + '"'))
                $p=Start-Process -FilePath "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $argsList -NoNewWindow -Wait -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
                if ($p.ExitCode -ne 0) { throw "Empacotamento falhou; logs: $dir" }
            }
            $warnings=@(Get-Content $stdout,$stderr | ForEach-Object {$_.Trim()} | Where-Object {$_ -match '(?i)\bwarning\s+[A-Z]+\d+:'} | Sort-Object -Unique)
            $ids=@($warnings | ForEach-Object {if ($_ -match 'warning WIX1076: ICE60: The file (\S+) is not a Font') {$Matches[1]}} | Sort-Object -Unique)
            $known=@('fil2_2NF5rmNp0aPLiaxxX.hZTmkuw','filLA1vVrSmms4.tGdgqKCKMlXs6wc','filQfdH66C1nQuI5MklEmiYUYYEhuM','filVwxSnigzVBefvgM__hST_5dhuII','fila_InVdAcaQ3HnMit84egFYaI4XA','filgw5xutoUY5octjQaC8Mv7bE0b9E','filhJmjtF7_UiVQ3n2QypTb3TZAUkA','filjSWZwlYEz98.YXgaKwCoC.ceV2k','filua4853CVOKd6sEuHUNEphUs9RyU')
            if ($warnings.Count -ne 9 -or $ids.Count -ne 9 -or @(Compare-Object $known $ids -CaseSensitive).Count -ne 0) { throw 'Avisos WiX divergentes; revisar logs.' }
            $raw=Get-Content $stdout -Raw
            if ($raw -notmatch 'MRDESK_BOOTSTRAP_MSI_TABLE_OK' -or $raw -notmatch 'MRDESK_COOPERATIVE_UPGRADE_POLICY_OK' -or $raw -notmatch 'MRDESK_COOPERATIVE_UPGRADE_TABLE_OK' -or $raw -notmatch "MRDESK_COOPERATIVE_MSI_CONTENT_OK files=$ExpectedMsiFiles version=$([regex]::Escape($Version))" -or $raw -notmatch '(?im)^\s*9\s+(?:Aviso\(s\)|Warning\(s\))\s*$') { throw 'Marcadores MSI divergentes.' }
            $msi=Join-Path $out 'MRDesk-Tecnico.msi'; $hash=Hash $msi
            if ((Get-Content "$msi.sha256" -Raw).Trim() -ine "$hash *MRDesk-Tecnico.msi") { throw 'Sidecar divergente.' }
            $prov=Get-Content (Join-Path $out 'distribution-provenance.txt')
            foreach ($line in @("source_commit=$Commit","packaging_commit=$Commit","msi_version=$Version","artifact_sha256=$($hash.ToLowerInvariant())","worker_signed_sha256=$(Hash (Join-Path $signed 'MRDesk-UpdateWorker.exe'))","worker_signer_sha256=$Pin")) { if ($prov -cnotcontains $line) { throw "Proveniencia divergente: $line" } }
            $inputInventory=Inventory $app
            if ($inputInventory.Count -ne ($ExpectedMsiFiles - 1)) { throw 'PackageInput divergente.' }
            foreach ($n in $stageInventory.Keys) { if ($inputInventory[$n] -cne $stageInventory[$n]) { throw "Payload alterado: $n" } }
            foreach ($n in @('LICENCE','MRDesk-SOURCE.txt')) { if (-not $inputInventory.Contains($n)) { throw "Aviso ausente: $n" } }
        }
        $msiStep = Step 'SignedMSI' { param($dir)
            WithTrust { SignCopy (Join-Path $package 'MSI\MRDesk-Tecnico.msi') (Join-Path $dir 'MRDesk-Tecnico.msi') }
        }
        $audit = Step 'Audit' { param($dir)
            CopyTree (Join-Path $package 'Input') $dir
            New-Item -ItemType Directory -Path (Join-Path $dir 'Updater') | Out-Null
            Copy-Item (Join-Path $signed 'MRDesk-UpdateWorker.exe') (Join-Path $dir 'Updater')
            if ((Inventory $dir).Count -ne $ExpectedMsiFiles) { throw 'Payload divergente.' }
            & python $Verifier (Join-Path $msiStep 'MRDesk-Tecnico.msi') $dir $Version --bootstrap-cert $CertFile; CheckExit 'Auditoria MSI'
        }
        foreach ($n in @('Core','Flutter','Preview','PreviewApproval','Worker','SignedWorker','Package','SignedMSI','Audit')) { if (-not (ReadStep $n)) { throw 'Checkpoint ausente.' } }
        $release = Step 'Release' { param($dir)
            ManifestTool 'sign' $dir (Join-Path $msiStep 'MRDesk-Tecnico.msi')
        }
        ManifestTool 'verify' $release '-'
        AssertHash (Join-Path $release 'MRDesk-Tecnico.msi') (Hash (Join-Path $msiStep 'MRDesk-Tecnico.msi'))
        Write-Host "PIPELINE_PREPARE_OK=True; VERSION=$Version; PUBLISHED=False"
        Write-Host "RELEASE_OUTPUT=$release"
        Write-Host 'PILOT_VALIDATION_PENDING=True; PUBLICATION_BLOCKED_UNTIL_APPROVAL=True'
        Write-Host "CHECKPOINT_DIR=$Job"
    } else {
        foreach ($name in $Steps) { if (-not (ReadStep $name)) { throw "Checkpoint inexistente: $name" } }
        AssertPreviewApproval
        $release=ReadStep 'Release'; $msiStep=ReadStep 'SignedMSI'; $audit=ReadStep 'Audit'
        ManifestTool 'verify' $release '-'
        AssertHash (Join-Path $release 'MRDesk-Tecnico.msi') (Hash (Join-Path $msiStep 'MRDesk-Tecnico.msi'))
        & python $Verifier (Join-Path $release 'MRDesk-Tecnico.msi') $audit $Version --bootstrap-cert $CertFile; CheckExit 'Audit final'
        $previous=Latest
        if ($previous.draft -or $previous.prerelease -or $previous.tag_name -notmatch '^v\d+\.\d+\.\d+$' -or [version]($previous.tag_name.Substring(1)) -ge [version]$Version) { throw 'Latest incompativel.' }
        $oldTag=$previous.tag_name
        $branch=git branch --show-current; CheckExit 'Branch'
        if (-not $branch) { throw 'Branch local ausente.' }
        $remote=@(git ls-remote --heads origin "refs/heads/$branch"); CheckExit 'Branch remota'
        if ($remote.Count -ne 1 -or $remote[0] -cne "$Commit`trefs/heads/$branch") { throw 'Commit remoto divergente.' }
        $existing=@(git ls-remote --tags origin "refs/tags/$Tag" "refs/tags/$Tag^{}"); CheckExit 'Tag remota'
        if ($existing.Count -ne 0) { throw 'Tag ja existente. Nao repetir.' }
        # Existing draft may have no tag; query all pages before creating any new release.
        $pages = & gh api --hostname github.com --paginate --slurp "repos/$Repository/releases?per_page=100"
        CheckExit 'Releases remotas'
        $all = ($pages | Out-String | ConvertFrom-Json)
        foreach ($page in $all) { foreach ($entry in @($page)) { if ($entry.tag_name -ceq $Tag) { throw 'Release ja existente. Inspecione estado remoto.' } } }
        Write-Host "PILOT_TEST_VERSION=$Version COMMIT=$Commit MSI_SHA256=$(Hash (Join-Path $release 'MRDesk-Tecnico.msi'))"
        if ((Read-Host "Digite HOMOLOGADO $Version somente apos testar este MSI assinado na VM piloto") -cne "HOMOLOGADO $Version") {
            Write-Host 'PILOT_APPROVED=False; NO_PUBLICATION=True'
            return
        }
        if ((Read-Host "Digite PUBLICAR $Version para tornar Latest (todos os tecnicos Stable)") -cne "PUBLICAR $Version") { return }
        $assets=@($Names | ForEach-Object {Join-Path $release $_})
        & gh release create $Tag @assets --repo $Repository --target $Commit --draft --latest=false --title "MRDesk $Version Stable" --notes "MRDesk Tecnico $Version. Atualizacao Stable autorizada."
        CheckExit 'Upload draft; se falhou preserve o estado remoto'
        $verify=Join-Path $Job "VerifyDraft-$([guid]::NewGuid().ToString('N'))"; New-Item -ItemType Directory -Path $verify | Out-Null
        $raw=& gh release view $Tag --repo $Repository --json 'tagName,targetCommitish,isDraft,isPrerelease,assets'
        CheckExit 'Draft metadata'
        $draft=$raw | Out-String | ConvertFrom-Json
        if ($draft.tagName -cne $Tag -or $draft.targetCommitish -cne $Commit -or -not $draft.isDraft -or $draft.isPrerelease -or @($draft.assets).Count -ne 3) { throw 'Draft metadata divergente.' }
        & gh release download $Tag --repo $Repository --dir $verify; CheckExit 'Draft download'
        CompareInventory (Inventory $release) $verify
        ManifestTool 'verify' $verify '-'
        if ((Latest).tag_name -cne $oldTag) { throw 'Latest mudou durante processamento; draft preservado.' }
        AssertSource
        CompareInventory (Inventory $release) $verify
        & gh release edit $Tag --repo $Repository --draft=false --prerelease=false --latest; CheckExit 'Publicacao; nao repita em caso de incerteza'
        $now=Latest
        if ($now.tag_name -cne $Tag -or $now.draft -or $now.prerelease) { throw 'Latest remoto divergente.' }
        $remoteTag=@(git ls-remote --tags origin "refs/tags/$Tag" "refs/tags/$Tag^{}"); CheckExit 'Tag publicada'
        if (-not ($remoteTag -ccontains "$Commit`trefs/tags/$Tag") -and -not ($remoteTag -ccontains "$Commit`trefs/tags/$Tag^{}")) { throw 'Tag publicada divergente.' }
        $public=Join-Path $Job "VerifyPublic-$([guid]::NewGuid().ToString('N'))"; New-Item -ItemType Directory -Path $public | Out-Null
        foreach ($n in $Names) {
            $url=if ($n -ceq 'MRDesk-Tecnico.msi') {"https://github.com/$Repository/releases/download/$Tag/$n"} else {"https://github.com/$Repository/releases/latest/download/$n"}
            Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile (Join-Path $public $n) -MaximumRedirection 10
        }
        CompareInventory (Inventory $release) $public
        ManifestTool 'verify' $public '-'
        Write-Host "PIPELINE_PUBLICATION_OK=True; LATEST=$Tag; PILOT_TEST_PENDING=True"
    }
} finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
