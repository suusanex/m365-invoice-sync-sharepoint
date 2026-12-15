param(
    [ValidateSet('Probe','Smoke','Sync')][string]$Mode = 'Probe',
    [string]$StartDate, [string]$EndDate,
    [string]$Accounts, [string]$DriveId,
    [bool]$LocalAdmin = $false
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$arm = 'https://management.azure.com'
$graph = 'https://graph.microsoft.com'
$root = "$arm/providers/Microsoft.Billing/billingAccounts"
$version = 'api-version=2024-04-01'
$expected = @($Accounts.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($LocalAdmin -and ($Mode -ne 'Probe' -or $env:IDENTITY_ENDPOINT)) { throw 'Local probe only' }
if ($Mode -ne 'Probe' -and $DriveId -notmatch '^[a-zA-Z0-9!_-]+$') { throw 'Invalid drive ID' }
if ($Mode -eq 'Sync' -and !$expected.Count) { throw 'Accounts required' }
if (!$StartDate -and !$EndDate) {
    $month = [datetime]::UtcNow.Date
    $month = $month.AddDays(1-$month.Day)
    $from = $month.AddMonths(-1)
    $to = $month.AddDays(-1)
} else {
    $from = [datetime]::ParseExact($StartDate,'yyyy-MM-dd',[cultureinfo]::InvariantCulture)
    $to = [datetime]::ParseExact($EndDate,'yyyy-MM-dd',[cultureinfo]::InvariantCulture)
    if ($from -gt $to) { throw 'Reversed period' }
}
$period = "periodStartDate=$($from.ToString('MM-dd-yyyy'))&periodEndDate=$($to.ToString('MM-dd-yyyy'))"

function Get-Bearer($resource) {
    if ($LocalAdmin) {
        $token = az account get-access-token --resource "$resource/" --query accessToken -o tsv
        if ($LASTEXITCODE) { throw 'Login failed' }
    } else {
        if (!$env:IDENTITY_ENDPOINT -or !$env:IDENTITY_HEADER) { throw 'Missing managed identity' }
        $headers = @{Metadata='true'; 'X-IDENTITY-HEADER'=$env:IDENTITY_HEADER}
        $token = (Invoke-RestMethod -Uri "$($env:IDENTITY_ENDPOINT)?resource=$resource/" -Headers $headers -MaximumRedirection 0 -TimeoutSec 30).access_token
    }
    if (!$token) { throw 'Missing token' }
    return "Bearer $token"
}

function Send-Request([uri]$Uri, $Resource='', $Method='GET', [byte[]]$Bytes) {
    if (!$Uri.IsAbsoluteUri -or $Uri.Scheme -ne 'https' -or !$Uri.IsDefaultPort -or $Uri.UserInfo) { throw 'Invalid URL' }
    $options = @{Uri=$Uri; Method=$Method; MaximumRedirection=0; SkipHttpErrorCheck=$true; TimeoutSec=90}
    if ($Resource) {
        if ($Uri.Authority -ne ([uri]$Resource).Authority) { throw 'Unexpected host' }
        $options.Headers = @{Authorization=Get-Bearer $Resource}
    }
    if ($Bytes) { $options.Body=$Bytes; $options.ContentType='application/pdf' }
    Invoke-WebRequest @options
}

function Read-Json($response) {
    if ($response.StatusCode -ne 200) { throw "HTTP $($response.StatusCode)" }
    $response.Content | ConvertFrom-Json -AsHashtable
}

function Get-Pages($url) {
    $seen = [Collections.Generic.HashSet[string]]::new()
    while ($url) {
        if (!$seen.Add($url)) { throw 'Paging loop' }
        $page = Read-Json (Send-Request $url $arm)
        if ($page.value -isnot [array]) { throw 'Invalid page' }
        $page.value
        $url = $page.nextLink
    }
}

function Get-Pdf($url) {
    $response = Send-Request $url $arm POST
    for ($i=0; $response.StatusCode -eq 202; $i++) {
        $delay = [int]@($response.Headers['Retry-After'])[0]
        if ($i -ge 10 -or $delay -gt 60) { throw 'Download pending' }
        Start-Sleep -Seconds ([math]::Max(1,$delay))
        $location = @($response.Headers['Location'])[0]
        if (!$location) { throw 'Missing location' }
        $response = Send-Request $location $arm
    }
    $link = (Read-Json $response).url
    if (!$link) { throw 'Missing download URL' }
    $file = Send-Request $link
    if ($file.StatusCode -ne 200) { throw "HTTP $($file.StatusCode)" }
    $data = $file.RawContentStream.ToArray()
    if ($data.Length -lt 5 -or [Text.Encoding]::ASCII.GetString($data,0,5) -cne '%PDF-') { throw 'Invalid PDF' }
    return ,$data
}

function Get-Reason($record) {
    # 生の例外には署名付きURLが含まれ得るため既知の理由だけを出力する。
    $reason = $record.Exception.Message
    if ($reason -cmatch '^(HTTP \d{3}|Paging loop|Invalid page|Invalid PDF|Missing location|Download pending|Missing download URL|Unexpected host|Invalid URL|Conflict|Invalid invoice|Invalid account|Missing managed identity|Missing token|Login failed)$') { return $reason }
    $record.Exception.GetType().Name
}
function Get-Hash([byte[]]$data) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($data))
}

function Save-Pdf($name,[byte[]]$data) {
    $path = "$graph/v1.0/drives/$DriveId/root:/$name"
    $existing = Send-Request $path $graph
    if ($existing.StatusCode -eq 200) {
        $download = (Read-Json $existing).'@microsoft.graph.downloadUrl'
        if (!$download) { throw 'Missing download URL' }
        $copy = Send-Request $download
        if ($copy.StatusCode -ne 200) { throw "HTTP $($copy.StatusCode)" }
        if ((Get-Hash $copy.RawContentStream.ToArray()) -ne (Get-Hash $data)) { throw 'Conflict' }
        return 'Unchanged'
    }
    if ($existing.StatusCode -ne 404) { throw "HTTP $($existing.StatusCode)" }
    $saved = Send-Request "${path}:/content?@microsoft.graph.conflictBehavior=fail" $graph PUT $data
    if ($saved.StatusCode -ne 201) { throw "HTTP $($saved.StatusCode)" }
    return 'Created'
}

function New-Sample {
    # 空白の1ページ。ASCIIのみなので文字位置とバイト位置が一致する。
    $pdf = "%PDF-1.4`n"
    $xref = "xref`n0 4`n0000000000 65535 f `n"
    $i = 0
    foreach ($obj in '/Type /Catalog /Pages 2 0 R','/Type /Pages /Kids [3 0 R] /Count 1','/Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Resources << >>') {
        $xref += "$($pdf.Length.ToString('D10')) 00000 n `n"
        $i++
        $pdf += "$i 0 obj`n<< $obj >>`nendobj`n"
    }
    return ,([Text.Encoding]::ASCII.GetBytes("$pdf${xref}trailer`n<< /Size 4 /Root 1 0 R >>`nstartxref`n$($pdf.Length)`n%%EOF`n"))
}

if ($Mode -eq 'Smoke') {
    try { Save-Pdf 'invoice-smoke.pdf' (New-Sample) }
    catch { throw "Smoke: $(Get-Reason $_)" }
    return
}

$url = "$root`?$version"
if ($LocalAdmin) { $url += '&includeAll=true' }
"Mode=$Mode $period coverage=visible-only"
try { $visible = @(Get-Pages $url) }
catch { throw "Accounts: $(Get-Reason $_)" }
$failed = 0
$done = 0
foreach ($id in $expected) {
    if ($id -notin $visible.name) { "Missing account=$id reason=not-visible"; $failed++ }
}
if (!$visible.Count) { throw 'No visible accounts' }
foreach ($account in $visible) {
    $id = $account.name
    $agreement = $account.properties.agreementType
    "Account=$id agreement=$agreement"
    if (!$id) { 'Invalid account'; $failed++; continue }
    if ($expected.Count -and $id -notin $expected) {
        "Unexpected account=$id skipped"; $failed++; continue
    }
    $supported = $agreement -in 'MicrosoftCustomerAgreement','MicrosoftPartnerAgreement','EnterpriseAgreement'
    if (!$supported) { "Unsupported agreement=$agreement account=$id"; $failed++ }
    $base = "$root/$([uri]::EscapeDataString($id))/invoices"
    try { $items = @(Get-Pages "$base`?$version&$period") }
    catch { "List account=$id reason=$(Get-Reason $_)"; $failed++; continue }
    "Account=$id listed=$($items.Count)"
    foreach ($item in $items) {
        $invoice = $item.name
        $context = "account=$id invoice=$invoice"
        if (!$supported) { "Skipped $context reason=unsupported"; continue }
        $stage = 'Download'
        try {
            if (!$invoice) { throw 'Invalid invoice' }
            $data = Get-Pdf "$base/$([uri]::EscapeDataString($invoice))/download?$version"
            $result = 'VerifiedHeader'
            if ($Mode -eq 'Sync') {
                $stage = 'Upload'
                $key = Get-Hash ([Text.Encoding]::UTF8.GetBytes("$id/$invoice"))
                $fileName = "invoice-$key.pdf"
                $result = "$(Save-Pdf $fileName $data) file=$fileName"
            }
            "$result $context"
            $done++
        } catch { "$stage $context reason=$(Get-Reason $_)"; $failed++ }
    }
}
"Processed=$done failures=$failed coverage=visible-only"
if ($failed) { throw 'Incomplete collection' }
