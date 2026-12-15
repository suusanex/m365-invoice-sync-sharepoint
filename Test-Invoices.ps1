$ErrorActionPreference='Stop'
$env:IDENTITY_ENDPOINT='http://localhost/identity'
$env:IDENTITY_HEADER='fixture'
function Invoke-RestMethod {
    [CmdletBinding()]
    param($Uri,$Headers,$MaximumRedirection,$TimeoutSec)
    Check ($Uri -in 'http://localhost/identity?resource=https://management.azure.com/','http://localhost/identity?resource=https://graph.microsoft.com/')
    Check ($Headers.Metadata -eq 'true' -and $Headers['X-IDENTITY-HEADER'] -eq 'fixture')
    Check ($MaximumRedirection -eq 0 -and $TimeoutSec -eq 30)
    @{access_token='fixture'}
}
$state=@{files=@{}; calls=@(); fault=''}
function Reply($body,$status=200) {
    @{StatusCode=$status; Content=($body | ConvertTo-Json -Depth 8 -Compress)}
}
function Invoke-WebRequest {
    [CmdletBinding()]
    param($Uri,$Headers,$Method,$Body,$ContentType,$MaximumRedirection,[switch]$SkipHttpErrorCheck,$TimeoutSec)
    Check ($MaximumRedirection -eq 0 -and $SkipHttpErrorCheck -and $TimeoutSec -eq 90)
    if ($Method -eq 'PUT') { Check ($ContentType -eq 'application/pdf' -and $Body -is [byte[]]) }
    $state.calls += "$Method $Uri"
    $path=$Uri.AbsolutePath
    if ($Uri.Host -eq 'files.example') {
        if ($Headers) { throw 'Token leak' }
        $bytes = if ($path -eq '/pdf') { [Text.Encoding]::ASCII.GetBytes('%PDF-synthetic') } else { $state.files[$path.Substring(1)] }
        return @{StatusCode=200;RawContentStream=[IO.MemoryStream]::new([byte[]]$bytes)}
    }
    if (!$Headers.Authorization) { throw 'Missing auth' }
    if ($Uri.Host -eq 'graph.microsoft.com') {
        $key=($path.Split('/')[-1])
        if ($Method -eq 'PUT') {
            if ($Uri.Query -notlike '*conflictBehavior=fail') { throw 'Overwrite' }
            $state.files[$path.Split('/')[-2].TrimEnd(':')]=$Body
            return Reply @{} 201
        }
        if (!$state.files.ContainsKey($key)) { return Reply @{} 404 }
        return Reply @{'@microsoft.graph.downloadUrl'="https://files.example/$key"}
    }
    switch -Regex ($path) {
        '/billingAccounts$' {
            $next = if ($state.fault -eq 'host') { 'https://evil.example/page' } else { 'https://management.azure.com/page' }
            return Reply @{value=@(@{name='1';properties=@{agreementType='MicrosoftCustomerAgreement'}});nextLink=$next}
        }
        '/page$' {
            $type = if ($state.fault -eq 'contract') { 'Unknown' } else { 'EnterpriseAgreement' }
            return Reply @{value=@(@{name='2';properties=@{agreementType=$type}})}
        }
        '/invoices$' {
            if ($state.fault -eq 'denied' -and $path -like '*/1/*') { return Reply @{} 403 }
            return Reply @{value=@(@{name='same'})}
        }
        '/download$' {
            if ($state.fault -eq 'pdf' -and $path -like '*/1/*') { return Reply @{} 404 }
            return @{StatusCode=202;Headers=@{Location='https://management.azure.com/result';'Retry-After'=1}}
        }
        '/result$' { return Reply @{url='https://files.example/pdf?secret'} }
        default { throw 'Unexpected request' }
    }
}
function Start-Sleep {}
function Check($ok) { if (!$ok) { throw "Check failed at $((Get-PSCallStack)[1].ScriptLineNumber)" } }
$run="$PSScriptRoot/Sync-Invoices.ps1"
$params=@{StartDate='2026-01-01';EndDate='2026-01-31';Accounts='1,2';DriveId='test'}
$log=& $run @params
Check ($log -match 'Processed=2')
Check (!($state.calls -match 'graph.microsoft.com'))
Check ($state.calls -match 'periodEndDate=01-31-2026')
Check ((& $run -Mode Smoke -DriveId test) -eq 'Created')
Check ((& $run -Mode Smoke -DriveId test) -eq 'Unchanged')
& $run @params -Mode Sync
Check ($state.files.Count -eq 3)
Check ((@(& $run @params -Mode Sync) -match 'Unchanged').Count -eq 2)
foreach ($case in 'denied','pdf','contract','missing','host','conflict') {
    $state.fault=$case
    if ($case -eq 'missing') { $params.Accounts='1,2,3' } else { $params.Accounts='1,2' }
    if ($case -eq 'conflict') { $state.files[@($state.files.Keys -match '^invoice-[A-F0-9]')[0]]=[byte[]](1,2) }
    $lines=[Collections.Generic.List[string]]::new()
    try { & $run @params -Mode Sync | ForEach-Object { $lines.Add($_) }; throw 'Expected failure' }
    catch { $lines.Add($_.Exception.Message) }
    $pattern=@{denied='HTTP 403';pdf='HTTP 404';contract='Unsupported';missing='Missing account=3';host='Unexpected host';conflict='Conflict'}[$case]
    Check ($lines -match $pattern)
    Check ($lines -match 'Incomplete collection|Accounts: Unexpected host')
    if ($case -in 'denied','pdf') { Check ($lines -match 'Unchanged.*account=2') }
    Check (!($lines -match 'secret'))
}
Check ((@($state.calls -match '^PUT')).Count -eq 3)
'PASS'
