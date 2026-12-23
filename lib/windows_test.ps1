# Starts a program, or installs, starts, and uninstalls it, and writes what happened to
# <Out>/result.json with a picture of the screen. Runs on Windows (.github/workflows/windows-test.yml).
#
# <Start> is the program or installer in <Folder>, <Run> the program to start after an installer.
# "problems" is empty when the program worked: it kept running for <Seconds> or ended with 0,
# and Windows saw no crash of it. Works with the PowerShell 5.1 that Windows includes.
param([string]$Folder, [string]$Start, [string]$Run = '', [int]$Seconds = 15, [string]$Out = 'report')
$ErrorActionPreference = 'Stop'
$Folder = (Resolve-Path -LiteralPath $Folder).Path
New-Item -ItemType Directory -Force $Out | Out-Null
$Out = (Resolve-Path -LiteralPath $Out).Path

$problems = [Collections.Generic.List[object]]::new()
$warnings = [Collections.Generic.List[string]]::new()
$os = Get-CimInstance Win32_OperatingSystem
$result = [ordered]@{
  windows = "$($os.Caption) $($os.Version)"; machine = "$([Runtime.InteropServices.RuntimeInformation]::OSArchitecture)"
  installer = $null; program = $null; problems = $problems; warnings = $warnings
}
function Add-Problem([string]$File, [string]$Message) { $problems.Add([ordered]@{ file = $File; message = $Message }) }

# Without this, a missing DLL opens a message box and the program looks alive behind it. The box
# after a crash is switched off separately: SEM_NOGPFAULTERRORBOX would also keep the crash out of
# the event log.
Add-Type -Namespace Win -Name Api -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetErrorMode(uint mode);'
[Win.Api]::SetErrorMode(1) | Out-Null # SEM_FAILCRITICALERRORS
$reporting = 'HKCU:\Software\Microsoft\Windows\Windows Error Reporting'
New-Item -Path $reporting -Force -ErrorAction SilentlyContinue | Out-Null
New-ItemProperty -Path $reporting -Name DontShowUI -Value 1 -PropertyType DWord -Force -ErrorAction SilentlyContinue | Out-Null

$meaning = @{
  '0xC0000135' = 'a DLL is missing'; '0xC0000139' = 'a DLL lacks a function that the program imports'
  '0xC000007B' = 'a DLL has the wrong architecture'; '0xC0000005' = 'access violation'
  '0xC0000142' = 'a DLL failed to initialize'; '0xC0000409' = 'the program aborted'
}
function Format-ExitCode([int]$Code) {
  $hex = '0x{0:X8}' -f $Code
  if ($meaning[$hex]) { "$Code = $hex ($($meaning[$hex]))" } else { "$Code = $hex" }
}

function Stop-Tree($Process) {
  # Through cmd: PowerShell 5.1 turns redirected error output into an error that ends this script.
  cmd /c "taskkill /T /F /PID $($Process.Id) >nul 2>&1"
  $Process.WaitForExit()
}

function Save-Screen([string]$Name) {
  Add-Type -AssemblyName System.Windows.Forms, System.Drawing
  $area = [Windows.Forms.SystemInformation]::VirtualScreen
  $image = [Drawing.Bitmap]::new($area.Width, $area.Height)
  $pen = [Drawing.Graphics]::FromImage($image)
  $pen.CopyFromScreen($area.Location, [Drawing.Point]::Empty, $area.Size)
  $image.Save("$Out/$Name.png")
  $pen.Dispose(); $image.Dispose()
}

# Is it linked as a program with windows (subsystem 2) and not for the console?
function Test-WindowProgram([string]$Exe) {
  $bytes = [IO.File]::ReadAllBytes($Exe)
  [BitConverter]::ToUInt16($bytes, [BitConverter]::ToInt32($bytes, 60) + 92) -eq 2
}

function Test-Program([string]$Exe) {
  $name = Split-Path $Exe -Leaf
  $begin = Get-Date
  $report = [ordered]@{ path = $Exe; running = $false; exitCode = $null; window = $null; seconds = 0 }
  $result.program = $report
  $output = "$Out/program"
  # -WorkingDirectory takes a pattern, and "App [x64]" is one.
  $folder = [WildcardPattern]::Escape((Split-Path $Exe))
  $p = Start-Process $Exe -WorkingDirectory $folder -PassThru -RedirectStandardOutput "$output.out.txt" -RedirectStandardError "$output.err.txt"
  $null = $p.Handle # keeps the exit code readable after the program has ended
  while (-not $p.HasExited -and ((Get-Date) - $begin).TotalSeconds -lt $Seconds) { Start-Sleep -Milliseconds 250 }
  $report.seconds = [math]::Round(((Get-Date) - $begin).TotalSeconds, 1)
  if ($p.HasExited) {
    $report.exitCode = $p.ExitCode
    if ($p.ExitCode -ne 0) {
      $said = @(Get-Content -LiteralPath "$output.err.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' | '
      if ($said) { $said = "; it wrote: $said" }
      Add-Problem $name "ended after $($report.seconds) s with exit code $(Format-ExitCode $p.ExitCode)$said"
    }
  } else {
    $report.running = $true
    $p.Refresh()
    if ($p.MainWindowHandle -ne 0) {
      $report.window = $p.MainWindowTitle
    } elseif (Test-WindowProgram $Exe) {
      $warnings.Add("${name}: showed no window within $Seconds s; look at the picture, and allow more time with --seconds if it only starts slowly")
    }
    Save-Screen 'screen'
    $ownFolder = (Split-Path $Exe).ToLowerInvariant()
    $loaded = @($p.Modules | ForEach-Object { $_.FileName })
    $loaded | Sort-Object | Set-Content "$Out/modules.txt"
    # Present on this machine because of its developer tools, absent on a clean PC.
    foreach ($dll in $loaded) {
      if ((Split-Path $dll -Leaf) -match '^(vcruntime|msvcp|concrt|vccorlib|mfc)\d' -and -not $dll.ToLowerInvariant().StartsWith($ownFolder)) {
        $warnings.Add("${name}: loaded $dll, which a clean PC may not have")
      }
    }
    if ($p.CloseMainWindow()) {
      if (-not $p.WaitForExit(5000)) {
        $warnings.Add("${name}: did not end within 5 s after its window was closed")
      } elseif ($p.ExitCode -lt 0) {
        # Windows ends a crashed program with a status like 0xC0000005, which is negative here.
        Add-Problem $name "crashed when its window was closed, with exit code $(Format-ExitCode $p.ExitCode)"
      }
    }
    if (-not $p.HasExited) { Stop-Tree $p }
  }
  Start-Sleep 2 # Windows writes the crash to its log after the program is gone
  $sources = 'Application Error', '.NET Runtime', 'SideBySide', 'Application Hang'
  Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $begin } -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -in $sources -and $_.LevelDisplayName -ne 'Information' -and $_.Message -like "*$([WildcardPattern]::Escape($name))*" } |
    ForEach-Object {
      # The texts are in the language of Windows, so take the cause from the event's own values.
      $cause = if ($_.ProviderName -eq 'Application Error' -and $_.Properties.Count -gt 6) {
        "crashed in $($_.Properties[3].Value) with exception code 0x$("$($_.Properties[6].Value)" -replace '^0x', '')"
      } else {
        # .NET names the exception somewhere in the text; type names are never translated.
        $lines = @($_.Message -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        (@($lines[0]) + @($lines | Select-Object -Skip 1 | Where-Object { $_ -match '\w+Exception\b' } | Select-Object -First 1)) -join '; '
      }
      Add-Problem $name "$($_.ProviderName): $cause"
    }
}

function Get-Uninstaller {
  $roots = 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node', 'HKCU:\SOFTWARE'
  $roots | ForEach-Object { Get-ItemProperty "$_\Microsoft\Windows\CurrentVersion\Uninstall\*" -ErrorAction SilentlyContinue } |
    Where-Object { $_.UninstallString }
}

# The program to start in the folder of an installed application.
function Find-Program([string]$Dir, [string]$Hint) {
  $all = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Filter *.exe)
  if ($Run) {
    $wanted = $Run.Replace('/', '\')
    $all = @($all | Where-Object { $_.FullName -like "*\$([WildcardPattern]::Escape($wanted))" })
    if ($all.Count -eq 0) { Add-Problem $Run "there is no such program in $Dir"; return $null }
  } else {
    if ($Hint -like '*.exe' -and (Test-Path -LiteralPath $Hint -PathType Leaf)) { return $Hint }
    $all = @($all | Where-Object { $_.Name -notmatch '^unins|^createdump\.exe$' })
    $top = @($all | Where-Object { $_.DirectoryName -eq $Dir })
    if ($top.Count) { $all = $top }
  }
  if ($all.Count -eq 1) { return $all[0].FullName }
  if ($all.Count -eq 0) { Add-Problem '-' "there is no program in $Dir"; return $null }
  Add-Problem '-' "cannot tell which program to start; choose one with --run: $(($all | ForEach-Object { $_.FullName.Substring($Dir.Length + 1) }) -join ', ')"
}

function Invoke-Setup([string]$Exe, [string[]]$Arguments, [string]$What) {
  $p = Start-Process $Exe -ArgumentList $Arguments -PassThru
  $null = $p.Handle
  if (-not $p.WaitForExit(300000)) {
    Save-Screen $What
    Stop-Tree $p
    Add-Problem (Split-Path $Exe -Leaf) "the $What did not finish within 5 minutes; it may be waiting for an answer (see $What.png)"
    return $false
  }
  if ($p.ExitCode -ne 0) {
    $hint = if ($What -eq 'installation') { "; this was $($result.machine) Windows, and --arch x64 or arm64 chooses the other" } else { '' }
    Add-Problem (Split-Path $Exe -Leaf) "the $What ended with exit code $($p.ExitCode)$hint"
    return $false
  }
  return $true
}

function Test-Installer([string]$Setup, [string]$Kind) {
  $report = [ordered]@{ kind = $Kind; name = $null; folder = $null; uninstalled = $false }
  $result.installer = $report
  $silent = if ($Kind -eq 'inno') { '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$Out\install.log`"" } else { , '/S' }
  $before = @(Get-Uninstaller | ForEach-Object PSPath)
  if (-not (Invoke-Setup $Setup $silent 'installation')) { return }
  $entry = @(Get-Uninstaller | Where-Object { $_.PSPath -notin $before })[0]
  if (-not $entry) { Add-Problem (Split-Path $Setup -Leaf) 'installed nothing that Windows lists under installed apps'; return }

  $uninstall = if ($entry.UninstallString -match '^\s*"([^"]+)"') { $Matches[1] } else { ($entry.UninstallString -replace '(?i)(\.exe).*$', '$1').Trim() }
  $report.name = $entry.DisplayName
  $report.folder = if ($entry.InstallLocation) { $entry.InstallLocation.Trim('"').TrimEnd('\') } else { Split-Path $uninstall }
  # Some installers start the program themselves.
  Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith("$($report.folder)\", 'OrdinalIgnoreCase') } | Stop-Process -Force
  $icon = if ($entry.DisplayIcon) { ($entry.DisplayIcon -replace ',-?\d+$', '').Trim('"') } else { '' }
  if ($icon -match '\\unins[^\\]*$') { $icon = '' }
  $exe = Find-Program $report.folder $icon
  if ($exe) { Test-Program $exe }

  $silent = if ($Kind -eq 'inno') { '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' } else { , '/S' }
  if (-not (Invoke-Setup $uninstall $silent 'uninstallation')) { return }
  # An uninstaller continues in a copy of itself, which removes the entry, the files, and at last
  # the uninstaller. Wait for that instead of the process.
  $left = @()
  for ($i = 0; $i -lt 60; $i++) {
    $listed = Test-Path -LiteralPath $entry.PSPath
    $left = @(Get-ChildItem -LiteralPath $report.folder -Recurse -File -ErrorAction SilentlyContinue)
    if (-not $listed -and ($left.Count -eq 0 -or $i -ge 20)) { break }
    Start-Sleep -Milliseconds 500
  }
  if ($listed) { Add-Problem (Split-Path $uninstall -Leaf) 'the program is still listed under installed apps after it was uninstalled'; return }
  $report.uninstalled = $true
  if ($left.Count) { $warnings.Add("left in $($report.folder) after uninstalling: $(($left | Select-Object -First 5 | ForEach-Object Name) -join ', ')") }
}

function Get-InstallerKind([string]$Exe) {
  $text = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($Exe))
  if ($text.Contains('Inno Setup Setup Data')) { return 'inno' }
  if ($text.Contains('NullsoftInst')) { return 'nsis' }
}

try {
  $exe = Join-Path $Folder $Start
  if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "there is no $Start in the upload" }
  $kind = Get-InstallerKind $exe
  if ($kind) { Test-Installer $exe $kind } else { Test-Program $exe }
} catch {
  Add-Problem '-' "$($_.Exception.Message) ($($_.InvocationInfo.PositionMessage -split "`n" | Select-Object -First 1))"
}
$json = $result | ConvertTo-Json -Depth 5
[IO.File]::WriteAllText("$Out/result.json", $json, [Text.UTF8Encoding]::new($false))
$json
