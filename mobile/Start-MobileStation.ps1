param(
    [string]$Bind,
    [int]$Port = 4545,
    [string]$AudioName,
    [string]$TransmitAudioName,
    [switch]$ListAudio,
    [switch]$ListTransmitAudio,
    [switch]$DisableTransmitAudio,
    [switch]$ConfigureOnly,
    [switch]$Stop,
    [switch]$InstallAutoStart,
    [switch]$RemoveAutoStart
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$audio = Join-Path $PSScriptRoot 'audio/StationAudio.exe'
if ($ListAudio) {
    & $audio --list
    exit $LASTEXITCODE
}
if ($ListTransmitAudio) {
    & $audio --list-render
    exit $LASTEXITCODE
}

$state = Join-Path $root '.mobile-gateway'
$configFile = Join-Path $state 'gateway.json'
$pairFile = Join-Path $state 'pairing.txt'
$taskName = 'BirdDial Station Gateway'
if ($RemoveAutoStart) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    return
}
$node = Join-Path $root 'runtime/node.exe'
if (!(Test-Path -LiteralPath $node)) { $node = (Get-Command node.exe -ErrorAction Stop).Source }
if ($Stop) {
    & $node (Join-Path $root 'dist/mobile-gateway.js') $configFile --stop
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
$transmit = $old.transmitAudio
if ($DisableTransmitAudio -and $TransmitAudioName) {
    throw 'Choose either a radio transmit audio endpoint or DisableTransmitAudio.'
}
if ($DisableTransmitAudio) { $transmit = $null }
if ($TransmitAudioName) {
    $devices = & $audio --list-render | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'Could not enumerate Windows playback endpoints.' }
    $outputs = @($devices | Where-Object { $_.name -eq $TransmitAudioName })
    if ($outputs.Count -ne 1) { throw 'Choose one radio USB playback device from -ListTransmitAudio.' }
    if (!$InstallAutoStart -and !$old.desktopToken) { throw 'Use the shared station gateway for remote voice.' }
    $transmit = @{executable = $audio; deviceId = $outputs[0].id}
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
if ($InstallAutoStart -or $old.desktopToken) {
    $config.desktopToken = if ($old.desktopToken -match '^[\w-]{43}$' -and $old.desktopToken -ne $token) {
        $old.desktopToken
    } else {
        ConvertTo-Url64 ([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    }
}
if ($capture) { $config.audio = $capture }
if ($transmit) { $config.transmitAudio = $transmit }

if ($InstallAutoStart) {
    if (Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort 4534 -State Listen -ErrorAction SilentlyContinue) {
        throw 'Close Satellite Station and stop any running station gateway before installing auto-start.'
    }
    $engine = Join-Path $root 'dist/mobile-gateway.js'
    if (!(Test-Path -LiteralPath $engine)) { throw 'Build the Satellite Station gateway before installing auto-start.' }
    function Quote-ScheduledArgument([string]$value) {
        "'" + $value.Replace("'", "''") + "'"
    }
    $output = Quote-ScheduledArgument (Join-Path $state 'gateway.log')
    $errors = Quote-ScheduledArgument (Join-Path $state 'gateway-errors.log')
    $command = "& $(Quote-ScheduledArgument $node) $(Quote-ScheduledArgument $engine) $(Quote-ScheduledArgument $configFile) >> $output 2>> $errors; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $systemPowerShell = Join-Path $env:WINDIR 'System32/WindowsPowerShell/v1.0/powershell.exe'
    $account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute $systemPowerShell -WorkingDirectory $root `
        -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand $encoded"
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $account
    $principal = New-ScheduledTaskPrincipal -UserId $account -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Description 'Starts the Satellite Station gateway at Windows sign-in.' -Force | Out-Null
}

[IO.File]::WriteAllText($configFile, ($config | ConvertTo-Json -Depth 5))
$pair = @{host=$Bind; port=$Port; token=$token; fingerprint=$fingerprint.ToLowerInvariant()} | ConvertTo-Json -Compress
[IO.File]::WriteAllText($pairFile, "ss1.$(ConvertTo-Url64 ([Text.Encoding]::UTF8.GetBytes($pair)))")
Write-Host "Private pairing code saved to $pairFile"

if ($InstallAutoStart) {
    Start-ScheduledTask -TaskName $taskName
    Write-Host 'The Satellite Station gateway is configured to start at Windows sign-in.'
    return
}

if (!$ConfigureOnly) {
    Set-Location -LiteralPath $root
    & $node (Join-Path $root 'dist/mobile-gateway.js') $configFile
    exit $LASTEXITCODE
}
