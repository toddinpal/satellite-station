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

$listenerId = Get-ListenerId
if (!$listenerId) { 'missing'; exit 0 }
$info = Get-CimInstance Win32_Process -Filter "ProcessId=$listenerId"
$exe = $info.ExecutablePath
if (!$exe -or $info.Name -ine $name -or (Split-Path $exe -Leaf) -ine $name) {
  throw "The listener on port $port could not be verified as $name."
}
$exePattern = [regex]::Escape($exe) + '|' + [regex]::Escape($name)
$command = [regex]::Match($info.CommandLine, '^\s*(?:"(?:' + $exePattern + ')"|(?:' +
  $exePattern + '))(?:\s+|$)(.*)$', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
if (!$command.Success) { throw "Could not recover the running $name command line." }
$arguments = $command.Groups[1].Value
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

$old = Get-Process -Id $listenerId
try {
  $null = $old.Handle
  $verified = Get-CimInstance Win32_Process -Filter "ProcessId=$listenerId"
  if ((Get-ListenerId) -ne $listenerId -or $verified.CreationDate -ne $info.CreationDate -or
      $verified.ExecutablePath -ine $exe -or $old.HasExited) {
    throw 'The Hamlib listener changed while checking it. Try Restart again.'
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
    if ($currentId -and $currentId -ne $listenerId) {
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
