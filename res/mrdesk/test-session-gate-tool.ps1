# Only run in a disposable, isolated Windows VM. No MRDesk installation
# or real service/session is needed. No file ACL changes or deletion.
param(
    [Parameter(Mandatory=$true)][string]$Tool,
    [Parameter(Mandatory=$true)][switch]$ConfirmIsolatedVM
)
$ErrorActionPreference = 'Stop'
if (!$ConfirmIsolatedVM) { throw 'Isolated VM confirmation required.' }
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run from elevated PowerShell in isolated VM.'
}
$Tool = (Resolve-Path -LiteralPath $Tool).Path
if ([IO.Path]::GetFileName($Tool) -ne 'MRDesk-GateTool.exe') { throw 'Unexpected tool name.' }
if (Get-Process -ErrorAction Stop | Where-Object {
    $_.ProcessName -match '^(MRDesk|RustDesk)' -and $_.ProcessName -ne 'MRDesk-GateTool'
}) { throw 'MRDesk/RustDesk running. Use a clean isolated VM.' }
if (Get-Process -Name 'MRDesk-GateTool' -ErrorAction SilentlyContinue) {
    throw 'Other GateTool process running.'
}
$work = Join-Path ([IO.Path]::GetTempPath()) ('MRDesk-GateTest-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
$children = New-Object 'System.Collections.Generic.List[System.Diagnostics.Process]'
$passed = 0
function Invoke-Expect([string]$Name, [string[]]$Arguments, [int]$Expected) {
    & $Tool @Arguments
    if ($LASTEXITCODE -ne $Expected) {
        throw "$Name failed. Expected $Expected, received $LASTEXITCODE"
    }
    $script:passed++
    Write-Host "[PASS] $Name"
}
function Start-TestChild([string]$Name, [string]$Argument) {
    $stdout = Join-Path $work "$Name.stdout.txt"
    $stderr = Join-Path $work "$Name.stderr.txt"
    $child = Start-Process -FilePath $Tool -ArgumentList $Argument -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr -WindowStyle Hidden
    $children.Add($child)
    $null = $child.Handle
    return $child
}
function Wait-Marker($Child, [string]$Name, [string]$Marker) {
    $deadline = [DateTime]::UtcNow.AddSeconds(4)
    $log = Join-Path $work "$Name.stdout.txt"
    do {
        $Child.Refresh()
        if ($Child.HasExited) { throw "$Name exited early: $($Child.ExitCode)" }
        if ((Test-Path -LiteralPath $log) -and
            ((Get-Content -LiteralPath $log -Raw) -like "*$Marker*")) { return }
        Start-Sleep -Milliseconds 40
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "$Name did not acquire expected lock."
}
function Stop-TestChild($Child) {
    $Child.Refresh()
    if (!$Child.HasExited) { $Child.Kill(); $Child.WaitForExit() }
}
try {
    Invoke-Expect 'Provision protected gate' @('--provision') 0
    Invoke-Expect 'Validate gate' @('--check') 0
    Invoke-Expect 'Repeat provisioning without replacement' @('--provision') 0
    $first = Start-TestChild 'shared-a' '--shared-test'
    Wait-Marker $first 'shared-a' 'MRDESK_GATE_SHARED_HELD_30_SECONDS'
    $second = Start-TestChild 'shared-b' '--shared-test'
    Wait-Marker $second 'shared-b' 'MRDESK_GATE_SHARED_HELD_30_SECONDS'
    Invoke-Expect 'Two simultaneous shared leases' @('--shared-try') 0
    Invoke-Expect 'Exclusive blocked by shared leases' @('--exclusive-try') 3
    Stop-TestChild $first
    Invoke-Expect 'Remaining shared lease still blocks' @('--exclusive-try') 3
    Stop-TestChild $second
    Invoke-Expect 'Exclusive released after process death' @('--exclusive-try') 0
    $exclusive = Start-TestChild 'exclusive' '--reserve-test'
    Wait-Marker $exclusive 'exclusive' 'MRDESK_GATE_RESERVATION_HELD_5_SECONDS'
    Invoke-Expect 'New shared session blocked by exclusive' @('--shared-try') 3
    Invoke-Expect 'Second exclusive blocked' @('--exclusive-try') 3
    $exclusive.WaitForExit()
    Write-Host "EXCLUSIVE_EXIT_CODE=$($exclusive.ExitCode)"
    if ($null -eq $exclusive.ExitCode -or $exclusive.ExitCode -ne 0) { throw 'Exclusive lease did not release normally.' }
    Invoke-Expect 'Shared allowed after normal release' @('--shared-try') 0
    $server = Start-TestChild 'participant' '--participant-serve'
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    $confirmed = $false
    do {
        $server.Refresh()
        if ($server.HasExited) { throw 'Participant server exited early.' }
        & $Tool --participant-query "$($server.Id)"
        if ($LASTEXITCODE -eq 0) { $confirmed = $true; break }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    if (!$confirmed) { throw 'Participant could not be confirmed.' }
    $passed++
    Write-Host '[PASS] PID-bound participant confirmation'
    $deadPid = $server.Id
    Stop-TestChild $server
    Invoke-Expect 'Nonresponsive participant rejected' @('--participant-query', "$deadPid") 1
    Write-Host "MRDESK_GATE_TESTS_OK=$passed"
} finally {
    foreach ($child in $children) { Stop-TestChild $child; $child.Dispose() }
    Write-Host "TEST_LOG_DIRECTORY=$work"
}
