# Windows MSI real installed-version upgrade smoke.
# This validates the *installer* lifecycle, not the in-app MsiHandoff UI or
# Ed25519 feed authorization; both require a separate signed-feed E2E test.
# Keep the legacy installer pair and exercise current releases with -CheckEvents.
# Also verifies actual installed WinUI/backend cold launch after each MSI step.
[CmdletBinding()]
param(
  [string]$OldVersion = "0.13.1",
  [string]$NewVersion = "0.13.2",
  [string]$CandidateMsi = "",
  [switch]$CheckEvents
)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# Unlike the staging acceptance, this probe opens the EXE from Program Files
# after a real MSI transaction. An MSI registration alone does not prove the
# installed WinUI window can initialize its embedded Racket backend.
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

if ($OldVersion -eq $NewVersion) {
  throw "Upgrade test requires two different versions"
}

$root = Join-Path $env:RUNNER_TEMP ("fulcrum-msi-upgrade-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $root -Force | Out-Null
$uninstallPaths = @(
  "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
  "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
)
$msiexec = Join-Path $env:SystemRoot "System32\msiexec.exe"

function Get-FulcrumInstallation {
  @(
    foreach ($registryPath in $uninstallPaths) {
      Get-ItemProperty -Path $registryPath -ErrorAction SilentlyContinue |
        Where-Object { $_.PSObject.Properties["DisplayName"] -and
                       $_.DisplayName -eq "Fulcrum" }
    }
  )
}

function Require-InstalledVersion([string]$version) {
  $entries = @(Get-FulcrumInstallation)
  if ($entries.Count -ne 1) {
    throw "Expected one registered Fulcrum MSI, found $($entries.Count)"
  }
  if ([string]$entries[0].DisplayVersion -ne $version) {
    throw "Expected installed version $version; got $($entries[0].DisplayVersion)"
  }
  $exe = Join-Path $env:ProgramFiles "Fulcrum\RivetHost.exe"
  if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
    throw "Expected installed executable at $exe"
  }
  Write-Host "PASS: installed Fulcrum $version with one MSI registration and executable"
}

function Get-InstalledSQLite {
  $files = @(Get-ChildItem -LiteralPath (Join-Path $env:ProgramFiles 'Fulcrum') -Filter sqlite3.dll -File -Recurse)
  if ($files.Count -ne 1) { throw "Expected one installed SQLite library, got $($files.Count)" }
  $file = $files[0]
  $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
  Write-Host "Installed SQLite $($file.VersionInfo.FileVersion) SHA256 $hash"
  return $hash
}

function Assert-InstalledColdLaunch([string]$label) {
  $exe = Join-Path $env:ProgramFiles "Fulcrum\\RivetHost.exe"
  $dataDir = Join-Path $root "user-data"
  $fixture = $null
  if ($label -eq "clean-candidate") {
    $dataDir = Join-Path $root "clean-user-data"
  }
  New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
  $savedData = $env:FULCRUM_DATA_DIR
  $savedInstance = $env:FULCRUM_INSTANCE_ID
  $process = $null
  try {
    # Keep test user data and instance ownership isolated from any installed
    # Fulcrum for the runner account. The tested executable is still the
    # actual copy the MSI placed in Program Files.
    $env:FULCRUM_DATA_DIR = $dataDir
    $env:FULCRUM_INSTANCE_ID = "site.jrtx.fulcrum.installed-smoke.$PID"
    if ($label -eq "clean-candidate") {
      $folder = Join-Path $env:USERPROFILE ("source\repos\fc-msi-" + [guid]::NewGuid().ToString("N"))
      $fixture = New-Item -ItemType Directory -Path $folder -ErrorAction Stop
      $sample = Join-Path $fixture.FullName "main.c"
      Set-Content -LiteralPath $sample -Value 'int first;' -Encoding ascii
    }
    # The historical MSI pair is always behind the public channel.
    # Isolate its input/clipboard journey from the asynchronous offer
    # window. The signed-feed test and candidate installs use defaults.
    if ($CheckEvents -and !$CandidateMsi -and $label -eq "old-install") {
      $preferences = Join-Path $dataDir "settings.json"
      if (Test-Path -LiteralPath $preferences) { throw "Expected an empty legacy test profile" }
      Set-Content -LiteralPath $preferences -Encoding ascii -Value '{"update-auto-check":false}'
    }
    $stdout = Join-Path $root ("startup-" + $label + ".stdout.log")
    $stderr = Join-Path $root ("startup-" + $label + ".stderr.log")
    # Prime the clipboard before startup so the test does not publish
    # a clipboard event between the focus check and the first key.
    if ($CheckEvents -and $label -in @("upgraded-install", "direct-relaunch")) {
      Set-Clipboard -Value "pending-$label"
    }
    $process = Start-Process -FilePath $exe -PassThru `
      -RedirectStandardOutput $stdout `
      -RedirectStandardError $stderr
    $deadline = [DateTime]::UtcNow.AddSeconds(45)
    $ready = $false
    $requestedActivation = $false
    $activateAt = [DateTime]::UtcNow.AddSeconds(8)
    $observed = [ordered]@{
      ProcessId = $process.Id
      WindowCount = 0
      Controls = @()
      LastWindow = "<none>"
      QueryBoxFound = $false
      LastStatus = "<missing>"
    }
    $desktop = [System.Windows.Automation.AutomationElement]::RootElement
    $processCondition = [System.Windows.Automation.PropertyCondition]::new(
      [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
    $queryCondition = [System.Windows.Automation.PropertyCondition]::new(
      [System.Windows.Automation.AutomationElement]::AutomationIdProperty, "QueryBox")
    $statusCondition = [System.Windows.Automation.PropertyCondition]::new(
      [System.Windows.Automation.AutomationElement]::AutomationIdProperty, "StatusText")
    while ([DateTime]::UtcNow -lt $deadline) {
      $process.Refresh()
      if ($process.HasExited) {
        foreach ($log in @($stdout, $stderr)) {
          Get-Content -LiteralPath $log -Tail 30 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
        }
        throw "Installed Fulcrum ($label) exited before presenting its launcher (exit $($process.ExitCode))"
      }
      try {
        # A process can expose more than one top-level HWND during WinUI
        # initialization. The first unrelated window is not proof the
        # launcher is missing; inspect every live top-level candidate.
        $windows = $desktop.FindAll(
          [System.Windows.Automation.TreeScope]::Children, $processCondition)
        $observed.WindowCount = $windows.Count
        for ($i = 0; $i -lt $windows.Count; $i++) {
          $window = $windows[$i]
          $observed.LastWindow = $window.Current.Name
          $query = $window.FindFirst(
            [System.Windows.Automation.TreeScope]::Descendants, $queryCondition)
          $status = $window.FindFirst(
            [System.Windows.Automation.TreeScope]::Descendants, $statusCondition)
          if ($CheckEvents -and ($null -eq $query -or $null -eq $status)) {
            # Installed release builds may omit x:Name from their UIA peers.
            $nodes = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants,
              [System.Windows.Automation.Condition]::TrueCondition)
            $observed.Controls = @()
            foreach ($node in $nodes) {
              $current = $node.Current
              if ($observed.Controls.Count -lt 20) {
                $observed.Controls += "$($current.ControlType.ProgrammaticName)/$($current.AutomationId)"
              }
              if (!$query -and $current.ControlType -eq [System.Windows.Automation.ControlType]::Edit -and !$current.IsOffscreen) { $query = $node }
              if (!$status -and $current.Name -match '^(Ready|就绪|Update available:|发现新版本：)') { $status = $node }
            }
          }
          if ($null -ne $query) { $observed.QueryBoxFound = $true }
          if ($null -ne $status) { $observed.LastStatus = $status.Current.Name }
          # The production launcher may already have completed its
          # startup update check before the UIA probe sees StatusText.
          # "Update available" / "发现新版本" is a legitimate backend-ready
          # state, not a startup failure. Still require the real QueryBox
          # and an explicitly positive status; never treat an arbitrary
          # non-starting error as successful boot.
          if ($null -ne $query -and $null -ne $status -and
              $status.Current.Name -match '^(Ready|就绪|Update available:|发现新版本：)') {
            $ready = $true
            break
          }
        }
        if ($ready) { break }
      } catch [System.Windows.Automation.ElementNotAvailableException] {
        # The window may be re-parented during first native activation.
      }
      if ($CheckEvents -and !$requestedActivation -and [DateTime]::UtcNow -ge $activateAt) {
        $requestedActivation = $true
        Write-Host "Requesting foreground via the resident activation path for $label"
        $activation = Start-Process -FilePath $exe -ArgumentList '--toggle' -PassThru
        if (!$activation.WaitForExit(10000) -or $activation.ExitCode -ne 0) {
          throw "Installed launcher did not acknowledge secondary activation"
        }
      }
      Start-Sleep -Milliseconds 250
    }
    if (-not $ready) {
      $diagnostic = ConvertTo-Json -InputObject $observed -Compress
      Write-Host "Installed launch diagnostic: $diagnostic"
      foreach ($log in @($stdout, $stderr)) {
        if (Test-Path -LiteralPath $log -PathType Leaf) {
          Write-Host "Startup output from $log"
          Get-Content -LiteralPath $log -Tail 30 -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Host $_ }
        }
      }
      throw "Installed Fulcrum ($label) did not expose a ready WinUI QueryBox and StatusText in 45s; $diagnostic"
    }
    if ($CheckEvents -and $label -ne "old-install") {
      # Check the first post-upgrade process before any restart can hide
      # a broken backend event channel. Never type into another process.
      $query.SetFocus()
      $focusDeadline = [DateTime]::UtcNow.AddSeconds(5)
      $stable = 0
      do {
        $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
        if ($query.Current.HasKeyboardFocus -and $focused -and $focused.Current.ProcessId -eq $process.Id) {
          $stable++
        } else {
          $stable = 0
        }
        if ($stable -ge 3) { break }
        Start-Sleep -Milliseconds 100
      } while ([DateTime]::UtcNow -lt $focusDeadline)
      if ($stable -lt 3) { throw "Installed query never acquired stable focus on $label" }
      if ($label -eq "clean-candidate") {
        [System.Windows.Forms.SendKeys]::SendWait('find main.c')
        $match = [System.Windows.Automation.PropertyCondition]::new(
          [System.Windows.Automation.AutomationElement]::NameProperty, $sample)
        $deadline = [DateTime]::UtcNow.AddSeconds(20)
        do {
          $hit = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $match)
          if ($hit) { break }
          Start-Sleep -Milliseconds 100
        } while ([DateTime]::UtcNow -lt $deadline)
        if (-not $hit) { throw 'Installed launcher did not find the exact main.c path' }
        Write-Host "PASS: clean MSI found $sample without retyping"
        return
      }
      $expression = if ($label -eq "direct-relaunch") { "13*13" } else { "12*12" }
      $expected = if ($label -eq "direct-relaunch") { "169" } else { "144" }
      # Keep the original process. Each edit must reach this launcher's
      # query box before sending the next key, without a second attempt.
      $valuePattern = $query.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
      if ($valuePattern.Current.Value) { [System.Windows.Forms.SendKeys]::SendWait('^a') }
      $typed = ""
      foreach ($character in $expression.ToCharArray()) {
        # A legacy WinUI host can briefly move focus while painting results.
        # Wait for the same process and control; never replay a dropped key.
        $deadline = [DateTime]::UtcNow.AddSeconds(5)
        do {
          $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
          if ($focused -and $focused.Current.ProcessId -eq $process.Id -and $query.Current.HasKeyboardFocus) { break }
          Start-Sleep -Milliseconds 50
        } while ([DateTime]::UtcNow -lt $deadline)
        if (!$focused -or $focused.Current.ProcessId -ne $process.Id -or !$query.Current.HasKeyboardFocus) {
          throw "Query lost focus before edit $($typed.Length + 1) on $label"
        }
        $typed += $character
        [System.Windows.Forms.SendKeys]::SendWait([string]$character)
        $editDeadline = [DateTime]::UtcNow.AddSeconds(5)
        while ($valuePattern.Current.Value -ne $typed -and [DateTime]::UtcNow -lt $editDeadline) {
          Start-Sleep -Milliseconds 50
        }
        if ($valuePattern.Current.Value -ne $typed) { throw "Query did not receive edit $($typed.Length) on $label" }
      }
      $resultCondition = [System.Windows.Automation.Condition]::TrueCondition
      $deadline = [DateTime]::UtcNow.AddSeconds(20)
      do {
        $result = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $resultCondition) |
          Where-Object { $_.Current.Name -like "*$expected*" } | Select-Object -First 1
        if ($null -ne $result) { break }
        Start-Sleep -Milliseconds 150
      } while ([DateTime]::UtcNow -lt $deadline)
      if ($null -eq $result) { throw "Missing native result $expected after verified input on $label" }
      if (!$query.Current.HasKeyboardFocus) { throw "Query lost focus before Enter on $label" }
      [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
      $deadline = [DateTime]::UtcNow.AddSeconds(15)
      do {
        $copied = [string](Get-Clipboard -Raw -ErrorAction SilentlyContinue)
        if ($copied.TrimEnd() -eq $expected) { break }
        Start-Sleep -Milliseconds 200
      } while ([DateTime]::UtcNow -lt $deadline)
      if ($copied.TrimEnd() -ne $expected) { throw "Missing clipboard event on $label" }
      Write-Host "PASS: $label calculator and clipboard event"
      if ($label -eq "direct-relaunch") {
        if ($process.WaitForExit(65000)) { throw "Resident quit early with $($process.ExitCode)" }
        $summon = if ($observed.LastStatus -match 'Ctrl\+Alt\+Space') { '^% ' } else { '% ' }
        [System.Windows.Forms.SendKeys]::SendWait($summon)
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        do {
          $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
          if ($focused -and $focused.Current.ProcessId -eq $process.Id -and
              $focused.Current.ControlType -eq [System.Windows.Automation.ControlType]::Edit) { break }
          Start-Sleep -Milliseconds 150
        } while ([DateTime]::UtcNow -lt $deadline)
        if (!$focused -or $focused.Current.ProcessId -ne $process.Id -or
            $focused.Current.ControlType -ne [System.Windows.Automation.ControlType]::Edit) { throw "Resident failed to summon" }
        Write-Host "PASS: direct relaunch survived 65 seconds and regained keyboard focus"
      }
    }
    Write-Host "PASS: $label installed EXE launched real WinUI and initialized backend"
  } finally {
    $env:FULCRUM_DATA_DIR = $savedData
    $env:FULCRUM_INSTANCE_ID = $savedInstance
    if ($null -ne $process) {
      $process.Refresh()
      if (-not $process.HasExited) {
        # Teardown only. This test does not claim a graceful tray Quit; it
        # verifies cold launch separately from installer process handoff.
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        Wait-Process -Id $process.Id -Timeout 10 -ErrorAction SilentlyContinue
      }
      $process.Dispose()
    }
    if ($fixture) { Remove-Item -LiteralPath $fixture.FullName -Recurse -Force }
  }
}

function Get-OfficialMsi([string]$version) {
  $base = "https://github.com/turlamai-labs/fulcrum/releases/download/v$version"
  $filename = "fulcrum-$version-windows-x64.msi"
  $destination = Join-Path $root $filename
  $shaFile = "$destination.sha256"
  Invoke-WebRequest -Uri "$base/$filename" -OutFile $destination -MaximumRedirection 5
  # Recent releases publish SHA256SUMS instead of individual sidecars.
  $pinned = @{
    "0.21.1" = "f0a378190b5054fd924fe0130933ae1bc5d5716694b6442d3956e02c074f70eb"
    "0.21.0" = "29e9f3403e7172542c9aac8b2c8c2db909df28e9bceda06bb5237324a7a52721"
    "0.20.2" = "0c4f76889eeff648165a8fa33c0f9997378dbef7d0818a6525816a53410e03e3"
    "0.20.1" = "eed8c238888ee4c9f7916932ef83cc55c70870a39e675103f6e160061f20ce59"
    "0.19.3" = "6fb782916fc962224d6064fb7e51f975b2b2ae2294c9e0d6308271f7470493f5"
    "0.19.5" = "4f625adcd16a7b46243bd99e21289c8e3a9af3393177483d52ab278c2e1ea4e8"
  }
  if ($pinned.ContainsKey($version)) {
    $expected = $pinned[$version]
  } else {
  Invoke-WebRequest -Uri "$base/$filename.sha256" -OutFile $shaFile -MaximumRedirection 5
  $checksumText = (Get-Content -LiteralPath $shaFile -Raw).Trim()
  if ($checksumText -notmatch "(?i)^([0-9a-f]{64})\s+\*?\S+") {
    throw "Official checksum sidecar is missing SHA-256: $shaFile"
  }
  $expected = $Matches[1].ToLowerInvariant()
  }
  $actual = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actual -ne $expected) {
    throw "Published MSI hash mismatch for $version"
  }
  Write-Host "PASS: official release $version MSI SHA-256 is correct"
  return $destination
}

function Invoke-Msi([string]$verb, [string]$msiOrGuid, [string]$label) {
  $log = Join-Path $root "$label.log"
  $argLine = "/$verb `"$msiOrGuid`" /qn /norestart /L*v `"$log`""
  Write-Host "Running Windows Installer: $label"
  $process = Start-Process -FilePath $msiexec -ArgumentList $argLine -Wait -PassThru
  if ($process.ExitCode -notin @(0, 3010)) {
    if (Test-Path $log) {
      Get-Content $log -Tail 45 | ForEach-Object { Write-Host $_ }
    }
    throw "msiexec $label failed with exit code $($process.ExitCode)"
  }
  if ($process.ExitCode -eq 3010) {
    throw "msiexec $label requested a reboot; cannot assert a complete in-session upgrade"
  }
}

function Invoke-ExpectedMsiFailure([string]$msi, [string]$label) {
  $log = Join-Path $root "$label.log"
  $argLine = "/i `"$msi`" /qn /norestart /L*v `"$log`""
  Write-Host "Running deliberately invalid MSI: $label"
  $process = Start-Process -FilePath $msiexec -ArgumentList $argLine -Wait -PassThru
  if ($process.ExitCode -notin @(1619, 1620)) {
    if (Test-Path $log) {
      Get-Content $log -Tail 45 | ForEach-Object { Write-Host $_ }
    }
    throw "Invalid MSI failed for an unexpected reason (exit $($process.ExitCode)); expected 1619/1620"
  }
  Write-Host "PASS: invalid MSI package rejected with exit code $($process.ExitCode)"
}

$installed = $false
try {
  if (@(Get-FulcrumInstallation).Count -gt 0) {
    throw "Runner is not clean: a Fulcrum MSI is already installed"
  }

  $old = Get-OfficialMsi $OldVersion
  if ($CandidateMsi) {
    $new = (Get-Item -LiteralPath $CandidateMsi -ErrorAction Stop).FullName
    $before = (Get-FileHash -LiteralPath $new -Algorithm SHA256).Hash
    Write-Host "Testing candidate MSI SHA256 $before"
    Invoke-Msi "i" $new "clean-install"
    $installed = $true
    Require-InstalledVersion $NewVersion
    $cleanSQLite = Get-InstalledSQLite
    Assert-InstalledColdLaunch "clean-candidate"
    Invoke-Msi "x" $new "remove-clean-install"
    if (@(Get-FulcrumInstallation).Count) { throw "Clean install was not removed" }
  } else {
    $new = Get-OfficialMsi $NewVersion
  }

  Invoke-Msi "i" $old "install-old"
  $installed = $true
  Require-InstalledVersion $OldVersion
  if ($CandidateMsi) { $oldSQLite = Get-InstalledSQLite }
  Assert-InstalledColdLaunch "old-install"

  # Corrupt the MSI database header but keep the previously installed product
  # untouched. A subsequent valid retry must still upgrade successfully.
  $broken = Join-Path $root "deliberately-invalid.msi"
  Copy-Item -LiteralPath $new -Destination $broken
  $bytes = [System.IO.File]::ReadAllBytes($broken)
  $bytes[0] = 0
  [System.IO.File]::WriteAllBytes($broken, $bytes)
  Invoke-ExpectedMsiFailure $broken "invalid-upgrade"
  Require-InstalledVersion $OldVersion
  Write-Host "PASS: failed upgrade preserved the old installation; retrying the valid MSI"

  Invoke-Msi "i" $new "upgrade-new"
  Require-InstalledVersion $NewVersion
  if ($CandidateMsi -and (Get-InstalledSQLite) -ne $cleanSQLite) {
    throw "Upgraded SQLite payload differs from the clean install"
  }
  Assert-InstalledColdLaunch "upgraded-install"
  # The previous probe force-stopped its own process in finally.
  if ($CheckEvents) { Assert-InstalledColdLaunch "direct-relaunch" }
  Write-Host "PASS: major upgrade $OldVersion -> $NewVersion removed the previous registration"

  # The old MSI must refuse a downgrade, preserving the working new app.
  # This is an MSI downgrade-policy regression, not a crash recovery test.
  $downgradeLog = Join-Path $root "blocked-downgrade.log"
  $args = "/i `"$old`" /qn /norestart /L*v `"$downgradeLog`""
  $downgrade = Start-Process -FilePath $msiexec -ArgumentList $args -Wait -PassThru
  if ($downgrade.ExitCode -in @(0, 3010, 1641)) {
    throw "Older MSI unexpectedly accepted a downgrade (exit $($downgrade.ExitCode))"
  }
  Require-InstalledVersion $NewVersion
  if ($CandidateMsi -and (Get-FileHash -LiteralPath $new -Algorithm SHA256).Hash -ne $before) {
    throw "Candidate MSI changed during verification"
  }
  Write-Host "PASS: older MSI downgrade rejected without damaging the newer installation"
  if ($CandidateMsi) {
    Invoke-Msi "x" $new "remove-upgraded"
    Invoke-Msi "i" $old "restore-baseline"
    Require-InstalledVersion $OldVersion
    if ((Get-InstalledSQLite) -ne $oldSQLite) { throw "Rollback did not restore SQLite" }
    Assert-InstalledColdLaunch "old-install"
    Write-Host "PASS: restored and launched $OldVersion after uninstalling $NewVersion"
  }
} finally {
  if ($installed) {
    $entries = @(Get-FulcrumInstallation)
    foreach ($entry in $entries) {
      if ($entry.PSChildName -notmatch "^\{[0-9A-Fa-f-]{36}\}$") {
        Write-Warning "Cannot safely extract MSI ProductCode from $($entry.PSChildName)"
        continue
      }
      try {
        Invoke-Msi "x" $entry.PSChildName "uninstall"
        Write-Host "Cleanup: removed test Fulcrum installation"
      } catch {
        Write-Warning "Cleanup failed: $_"
      }
    }
  }
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
