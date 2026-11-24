param(
    [string]$Bind,
    [int]$Port = 4545,
    [string]$AudioName,
    [switch]$ListAudio,
    [switch]$ConfigureOnly,
    [switch]$Stop
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$audio = Join-Path $PSScriptRoot 'audio/StationAudio.exe'
if ($ListAudio) {
    & $audio --list
    exit $LASTEXITCODE
}

$state = Join-Path $root '.mobile-gateway'
$configFile = Join-Path $state 'gateway.json'
$pairFile = Join-Path $state 'pairing.txt'
if ($Stop) {
    node.exe (Join-Path $root 'dist/mobile-gateway.js') $configFile --stop
    exit $LASTEXITCODE
}
$old = if (Test-Path -LiteralPath $configFile) {
    Get-Content -Raw -LiteralPath $configFile | ConvertFrom-Json -AsHashtable
}
if (!$Bind) { $Bind = $old.bind }
if (!$PSBoundParameters.ContainsKey('Port') -and $old) { $Port = $old.port }
$address = $null
if (!$Bind -or ![Net.IPAddress]::TryParse($Bind, [ref]$address) -or
    $address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
    $Bind -notmatch '^(127\.0\.0\.1$|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)' -or
    $Port -lt 1024 -or $Port -gt 65535) {
    throw 'Use -Bind with the private Wi-Fi IPv4 address of the laptop and a port between 1024 and 65535.'
}

$capture = $old.audio
if ($AudioName) {
    $devices = & $audio --list | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'Could not enumerate Windows audio inputs.' }
    $inputs = @($devices | Where-Object { $_.name -eq $AudioName })
    if ($inputs.Count -ne 1) { throw 'Choose one unambiguous Digirig audio input from -ListAudio.' }
    $capture = @{executable = $audio; deviceId = $inputs[0].id}
}

function ConvertTo-Url64([byte[]]$bytes) {
    [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

New-Item -ItemType Directory -Force -Path $state | Out-Null
$key = Join-Path $state 'station-key.pem'
$cert = Join-Path $state 'station-cert.pem'
$openssl = (Get-Command openssl.exe -ErrorAction Stop).Source
if (!(Test-Path -LiteralPath $key) -or !(Test-Path -LiteralPath $cert)) {
    $certificateArgs = @('req','-new','-x509','-newkey','ec','-pkeyopt','ec_paramgen_curve:prime256v1',
        '-nodes','-days','365','-subj','/CN=Satellite Station','-keyout',$key,'-out',$cert)
    & $openssl @certificateArgs
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the station TLS certificate.' }
}
$fingerprint = (& $openssl x509 -in $cert -noout -sha256 -fingerprint) -replace '^.*=', '' -replace ':', ''
if ($LASTEXITCODE -ne 0 -or $fingerprint -notmatch '^[0-9a-fA-F]{64}$') {
    throw 'Could not get the station certificate fingerprint.'
}
$token = if ($old.token -match '^[\w-]{43}$') { $old.token } else {
    ConvertTo-Url64 ([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
}
$config = @{bind=$Bind; port=$Port; token=$token; keyFile=$key; certFile=$cert}
if ($capture) { $config.audio = $capture }
[IO.File]::WriteAllText($configFile, ($config | ConvertTo-Json -Depth 5))
$pair = @{host=$Bind; port=$Port; token=$token; fingerprint=$fingerprint.ToLowerInvariant()} | ConvertTo-Json -Compress
[IO.File]::WriteAllText($pairFile, "ss1.$(ConvertTo-Url64 ([Text.Encoding]::UTF8.GetBytes($pair)))")
Write-Host "Private pairing code saved to $pairFile"

if (!$ConfigureOnly) {
    Set-Location -LiteralPath $root
    node.exe (Join-Path $root 'dist/mobile-gateway.js') $configFile
    exit $LASTEXITCODE
}
