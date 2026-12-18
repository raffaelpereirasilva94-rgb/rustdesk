# Public identities only. Provisioning a stable profile is not build authorization.
function Get-MRDeskUpdateBuildProfile {
    param([Parameter(Mandatory)][ValidateSet('homologation','stable')][string]$Channel)
    if ($Channel -ceq 'homologation') {
        return [PSCustomObject]@{
            Channel = 'homologation'
            HomologationFlag = '1'
            PublicKey = 'NcRbruV6U2gDmb+aghJ2iT28gduJ6AQWbNw2uWU3h58='
            SignerSha256 = '9037A342AB6A325B61CE697E2508E2FF4933F7974BAC871A1D39E72A10D6393C'
            Variant = 'cooperative homologation only'
            Authorized = $true
        }
    }
    if ($Channel -ceq 'stable') {
        return [PSCustomObject]@{
            Channel = 'stable'
            HomologationFlag = '0'
            PublicKey = 'EsymPK3Z4nzyWRfBaD+mBND2caqAN8j0YswRVp8OaRc='
            SignerSha256 = 'BB59FB9E670DE2278A78E48A4C4C3E2CCC029F538200AAEDB83FCB3274D87EA4'
            Variant = 'cooperative stable candidate only'
            Authorized = $false
        }
    }
    throw 'Unknown MRDesk update channel.'
}
