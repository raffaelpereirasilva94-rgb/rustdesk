param([Parameter(Mandatory=$true)][string]$Suite)
$ErrorActionPreference = 'Stop'
Remove-Item Env:MRDESK_RELEASE_PROFILE -ErrorAction SilentlyContinue
switch ($Suite) {
    'technician-distribution' { $env:MRDESK_RELEASE_PROFILE = 'technician' }
    'client-distribution' { $env:MRDESK_RELEASE_PROFILE = 'client' }
    default { return }
}
if ($env:MRDESK_ID_SERVER -notmatch '^[A-Za-z0-9.-]+:21116$') { throw 'Invalid MRDESK_ID_SERVER.' }
if ($env:MRDESK_RELAY_SERVER -notmatch '^[A-Za-z0-9.-]+:21117$') { throw 'Invalid MRDESK_RELAY_SERVER.' }
try {
    if ([Convert]::FromBase64String($env:MRDESK_SERVER_KEY).Length -ne 32) { throw 'length' }
} catch { throw 'MRDESK_SERVER_KEY must be the approved 32-byte Ed25519 PUBLIC key (base64).' }
if ($env:MRDESK_SERVER_KEY -notmatch '^[A-Za-z0-9+/]{43}=$') { throw 'Invalid public key encoding.' }
Write-Host "MRDESK_RELEASE_INPUT_OK profile=$env:MRDESK_RELEASE_PROFILE"
