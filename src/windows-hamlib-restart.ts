import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { type HamlibEndpoint } from "./hamlib.js";

const restart = String.raw`
$ErrorActionPreference = 'Stop'
$port = [int]$env:BIRDDIAL_RESTART_PORT
$address = $env:BIRDDIAL_RESTART_ADDRESS
$name = $env:BIRDDIAL_RESTART_DAEMON + '.exe'
$directory = $env:BIRDDIAL_RESTART_DIRECTORY
$addresses = switch ($address) {
  '127.0.0.1' { '127.0.0.1'; '0.0.0.0'; '::' }
  '::1' { '::1'; '::' }
  'localhost' { '127.0.0.1'; '::1'; '0.0.0.0'; '::' }
  default { throw 'Restart requires a loopback address.' }
}

function Get-ListenerId {
  $owners = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalAddress -in $addresses } |
    Select-Object -ExpandProperty OwningProcess -Unique)
  if ($owners.Count -gt 1) { throw "More than one process is listening on port $port." }
  if ($owners.Count -eq 1) { return [int]$owners[0] }
}

function Get-DaemonArguments($process) {
  $path = $process.ExecutablePath
  if (!$path -or !$process.CommandLine -or $process.Name -ine $name -or (Split-Path $path -Leaf) -ine $name) { return }
  $exePattern = [regex]::Escape($path) + '|' + [regex]::Escape($name)
  $command = [regex]::Match($process.CommandLine, '^\s*(?:"(?:' + $exePattern + ')"|(?:' +
    $exePattern + '))(?:\s+|$)(.*)$', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
  if ($command.Success) { return $command.Groups[1].Value }
}

function Get-RotatorOption($arguments, $flag) {
  $options = [regex]::Matches($arguments, '(?:^|\s)(?:' + $flag + ')("[^"]+"|[^\s"]+)(?=\s|$)')
  if ($options.Count -eq 1) { return $options[0].Groups[1].Value.Trim('"') }
}

function Get-StalledRotator {
  $serial = $env:BIRDDIAL_RESTART_ROTATOR_SERIAL -replace '^\\\\\.\\', ''
  $program = $env:BIRDDIAL_RESTART_ROTATOR_EXECUTABLE
  if ($name -ine 'rotctld.exe' -or $serial -notmatch '^COM[1-9]\d*$' -or !$program) { return }
  if ($program -match '[/\\]') {
    if (![IO.Path]::IsPathRooted($program)) { $program = Join-Path $directory $program }
    $path = [IO.Path]::GetFullPath($program)
  } else {
    $path = (Get-Command -Name $program -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Path
  }
  if (!$path) { return }
  $bindAddresses = if ($address -eq 'localhost') { 'localhost'; '127.0.0.1'; '::1' } else { $address }
  $matches = @(Get-CimInstance Win32_Process -Filter "Name='rotctld.exe'" | Where-Object {
    if ($_.ExecutablePath -ine $path) { return $false }
    $argsText = Get-DaemonArguments $_
    if (!$argsText) { return $false }
    $oldSerial = (Get-RotatorOption $argsText '-r\s+|--rot-file(?:=|\s+)') -replace '^\\\\\.\\', ''
    $oldPort = Get-RotatorOption $argsText '-t\s+|--port(?:=|\s+)'
    $oldBind = Get-RotatorOption $argsText '-T\s+|--listen-addr(?:=|\s+)'
    return $oldSerial -ieq $serial -and $oldPort -eq [string]$port -and $oldBind -in $bindAddresses
  })
  if ($matches.Count -gt 1) { throw "Multiple matching $name processes could hold $serial." }
  if ($matches.Count -eq 1) { return $matches[0] }
}

$listenerId = Get-ListenerId
$stalled = !$listenerId
if ($stalled) {
  $info = Get-StalledRotator
  if (!$info) { 'missing'; exit 0 }
} else {
  $info = Get-CimInstance Win32_Process -Filter "ProcessId=$listenerId"
}
$processId = [int]$info.ProcessId
$exe = $info.ExecutablePath
$arguments = Get-DaemonArguments $info
if ($null -eq $arguments) {
  throw "The listener on port $port could not be verified as $name with a usable command line."
}
if ($env:BIRDDIAL_RESTART_RX_ONLY -eq '1' -and $name -ieq 'rigctld.exe') {
  $modes = [regex]::Matches($arguments, '(?:^|\s)(?:-P\s*|--ptt-type(?:=|\s+))("[^"]+"|\S+)')
  if ($modes.Count -ne 1 -or $modes[0].Groups[1].Value.Trim('"') -ine 'NONE' -or
      $arguments -match '\bptt_type\s*=\s*(?!none\b)') {
    throw 'Restart this radio from Windows. Android requires a receive-only rigctld.'
  }
}

$supervised = $false
if ($name -ieq 'rigctld.exe' -and $port -eq 4536) {
  $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($info.ParentProcessId)"
  $watcher = Join-Path $directory 'Start-Ft991aCat.ps1'
  $supervised = $parent.Name -in 'powershell.exe','pwsh.exe' -and
    $parent.CommandLine -match ('(?:^|\s)-File\s+"' + [regex]::Escape($watcher) + '"(?=\s|$)')
}

$old = Get-Process -Id $processId
try {
  $null = $old.Handle
  $verified = Get-CimInstance Win32_Process -Filter "ProcessId=$processId"
  $currentListener = Get-ListenerId
  $ownerChanged = if ($stalled) { $currentListener -and $currentListener -ne $processId } else { $currentListener -ne $processId }
  if ($ownerChanged -or $verified.CreationDate -ne $info.CreationDate -or
      $verified.ExecutablePath -ine $exe -or $old.HasExited) {
    throw 'The Hamlib listener changed while checking it. Try Restart again.'
  }
  if ($stalled) {
    $otherListeners = @(Get-NetTCPConnection -OwningProcess $processId -State Listen -ErrorAction SilentlyContinue |
      Where-Object { $_.LocalPort -ne $port -or $_.LocalAddress -notin $addresses })
    if ($otherListeners.Count) { throw "$name is listening on another address. Its process was left running." }
  }
  $old.Kill()
  if (!$old.WaitForExit(4000)) { throw "$name did not exit." }
} finally {
  $old.Dispose()
}

$replacement = $null
$ready = $false
$log = Join-Path $directory ($env:BIRDDIAL_RESTART_DAEMON + '-startup.log')
try {
  if (!$supervised -and !(Get-ListenerId)) {
    $parameters = @{
      FilePath = $exe
      WorkingDirectory = $directory
      WindowStyle = 'Hidden'
      RedirectStandardError = $log
      RedirectStandardOutput = $log + '.out'
      PassThru = $true
    }
    if ($arguments) { $parameters.ArgumentList = $arguments }
    $replacement = Start-Process @parameters
  }
  $deadline = [DateTime]::UtcNow.AddSeconds(14)
  do {
    $currentId = Get-ListenerId
    if ($currentId -and $currentId -ne $processId) {
      $current = Get-CimInstance Win32_Process -Filter "ProcessId=$currentId"
      if ($current.ExecutablePath -ieq $exe -and $current.Name -ieq $name) {
        $ready = $true
        'restarted'
        exit 0
      }
      throw "Another process opened port $port during restart."
    }
    if ($replacement -and $replacement.HasExited) { throw "$name exited while reopening port $port. See $log." }
    Start-Sleep -Milliseconds 400
  } while ([DateTime]::UtcNow -lt $deadline)
  if ($supervised) { throw "The FT-991A watcher did not reopen port $port. Check the radio and USB connection." }
  throw "$name did not reopen port $port. See $log."
} finally {
  if ($replacement) {
    if (!$ready -and !$replacement.HasExited) { $replacement.Kill() }
    $replacement.Dispose()
  }
}
`;

export async function restartWindowsHamlib(
  daemon: "rigctld" | "rotctld", address: HamlibEndpoint, directory: string, receiveOnly: boolean,
  rotator?: { executable: string; serial: string },
): Promise<"missing" | "restarted"> {
  const command = Buffer.from(restart, "utf16le").toString("base64");
  try {
    const { stdout } = await promisify(execFile)("powershell.exe",
      ["-NoProfile", "-NonInteractive", "-EncodedCommand", command], {
        windowsHide: true, timeout: 30_000, env: { ...process.env,
          BIRDDIAL_RESTART_DAEMON: daemon,
          BIRDDIAL_RESTART_PORT: String(address.port),
          BIRDDIAL_RESTART_ADDRESS: address.host,
          BIRDDIAL_RESTART_DIRECTORY: directory,
          BIRDDIAL_RESTART_RX_ONLY: receiveOnly ? "1" : "0",
          BIRDDIAL_RESTART_ROTATOR_EXECUTABLE: rotator?.executable ?? "",
          BIRDDIAL_RESTART_ROTATOR_SERIAL: rotator?.serial ?? "",
        },
      });
    const status = stdout.trim();
    if (status === "missing" || status === "restarted") return status;
    throw new Error("The Windows restart helper returned an unexpected result.");
  } catch (error) {
    const stderr = (error as { stderr?: string }).stderr;
    // Windows PowerShell can wrap error output in CLIXML when invoked non-interactively.
    const message = stderr?.includes("<Objs") ? stderr.match(/<S S="Error">([^<]+)<\/S>/)?.[1]
      ?.replaceAll("_x000D_", "").replaceAll("_x000A_", " ").trim() : stderr?.trim();
    throw new Error(message || (error as Error).message);
  }
}
