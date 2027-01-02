$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

# WM_APP+6 is accepted only with FULCRUM_ACCEPTANCE=1. It calls the same
# QuitApplication method as the tray menu, so we can assert a real clean exit
# without attempting to drive the system tray in an unattended CI session.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class FulcrumNative {
    [DllImport("user32.dll")]
    public static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")]
    public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")]
    public static extern bool MoveWindow(IntPtr hwnd, int x, int y, int width, int height, bool repaint);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern bool SetPropW(IntPtr hwnd, string name, IntPtr value);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern IntPtr RemovePropW(IntPtr hwnd, string name);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern IntPtr GetPropW(IntPtr hwnd, string name);
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern bool ShowWindowAsync(IntPtr hwnd, int command);
    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")]
    public static extern bool RegisterHotKey(IntPtr hwnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")]
    public static extern bool UnregisterHotKey(IntPtr hwnd, int id);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
    public delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int capacity);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetClassName(IntPtr hwnd, StringBuilder text, int capacity);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SendMessageTimeout(IntPtr hwnd, uint message, IntPtr wParam,
        IntPtr lParam, uint flags, uint timeoutMs, out UIntPtr result);
}
'@

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$output = Join-Path $repo '.rivet\acceptance\windows'
$data = Join-Path $output "data-$PID"
$executable = Get-ChildItem -LiteralPath (Join-Path $repo 'dist') `
    -Filter RivetHost.exe -File -Recurse | Select-Object -First 1
if (-not $executable) { throw 'packaged Fulcrum executable was not found' }
New-Item -ItemType Directory -Force -Path $output,$data | Out-Null

function Wait-Until {
    param([string]$Description, [scriptblock]$Probe, [int]$TimeoutSeconds = 60)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $value = & $Probe
        if ($null -ne $value -and $value -ne $false) { return $value }
        Start-Sleep -Milliseconds 100
    }
    throw "timed out waiting for $Description"
}

function Assert-FirstShow($Launcher, $Phase) {
    $hwnd = [IntPtr]::new([int64]$Launcher.Current.NativeWindowHandle)
    [void](Wait-Until "$Phase visible launcher" { [FulcrumNative]::IsWindowVisible($hwnd) })
    $state = [FulcrumNative]::GetPropW($hwnd, 'Fulcrum.Acceptance.FirstShow').ToInt64()
    if ($state -eq 2) { throw "$Phase launcher showed uninitialized scaffold" }
    if ($state -ne 1) { throw "$Phase missing native first-show evidence" }
    $footer = Wait-Until "$Phase accessible status footer" {
        Find-ById $Launcher 'StatusText'
    } -TimeoutSeconds 10
    if ($footer.Current.Name -match 'Starting embedded|正在启动') {
        throw "$Phase visible launcher still reports startup"
    }
    Write-Output $footer
}

function Find-ById {
    param($Root, [string]$AutomationId)
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty,
        $AutomationId)
    $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Save-TestWindow($bounds, $name) {
    if ($env:GITHUB_ACTIONS -eq 'true') {
        $image = [System.Drawing.Bitmap]::new([int]$bounds.Width, [int]$bounds.Height)
        $graphics = [System.Drawing.Graphics]::FromImage($image)
        try {
            $graphics.CopyFromScreen([int]$bounds.Left, [int]$bounds.Top, 0, 0, $image.Size)
            $image.Save((Join-Path $output $name), [System.Drawing.Imaging.ImageFormat]::Png)
        } finally {
            $graphics.Dispose()
            $image.Dispose()
        }
    }
}

function Assert-UpdateLayout($Window, $Attempt) {
    $handle = [IntPtr]::new([int64]$Window.Current.NativeWindowHandle)
    # UI Automation returns physical pixels. Read the work area in the same units.
    $previous = [FulcrumNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
    try {
        $work = [System.Windows.Forms.Screen]::FromHandle($handle).WorkingArea
        $bounds = $Window.Current.BoundingRectangle
        $scale = [FulcrumNative]::GetDpiForWindow($handle) / 96.0
        $dx = ($bounds.Left + $bounds.Right - $work.Left - $work.Right) / 2
        $dy = ($bounds.Top + $bounds.Bottom - $work.Top - $work.Bottom) / 2
        if ([Math]::Abs($dx) -gt 2 -or [Math]::Abs($dy) -gt 2 -or
            $bounds.Width -gt $work.Width -or $bounds.Height -gt $work.Height -or
            $bounds.Width -lt [Math]::Min(480 * $scale, $work.Width - 32 * $scale) -or
            $bounds.Height -lt [Math]::Min(272 * $scale, $work.Height - 32 * $scale)) {
            throw "Update window $bounds is not fitted and centered in $work at scale $scale"
        }
        $body = Find-ById $Window 'fulcrum-update-body'
        $close = Find-ById $Window 'fulcrum-update-close'
        $actions = @($close)
        if ($Attempt -eq 2) {
            $actions += Find-ById $Window 'fulcrum-update-retry'
            $scroll = $body.GetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern)
            if (-not $scroll.Current.VerticallyScrollable) { throw 'Long update error cannot scroll' }
            $scroll.SetScrollPercent(-1, 100)
            [void](Wait-Until 'scroll to the end of update error' {
                $scroll.Current.VerticalScrollPercent -gt 95
            } -TimeoutSeconds 5)
        }
        foreach ($action in $actions) {
            $rect = $action.Current.BoundingRectangle
            if (-not $action -or $action.Current.IsOffscreen -or $rect.IsEmpty -or
                $rect.Top -lt $body.Current.BoundingRectangle.Bottom -or
                -not $bounds.Contains($rect)) {
                throw "Update action $rect clipped or covered by text in $bounds"
            }
        }
        Save-TestWindow $bounds "update-$Attempt.png"
        if ($Attempt -eq 1) {
            # A hidden resident window retains its last frame. Disturb it before reopening.
            if (-not [FulcrumNative]::MoveWindow($handle, $work.Left, $work.Top, 360, 220, $true)) {
                throw 'Could not move the update window before closing'
            }
        }
    } finally {
        [void][FulcrumNative]::SetThreadDpiAwarenessContext($previous)
    }
}

function Find-ByName {
    param($Root, [string]$Name)
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::NameProperty, $Name)
    $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Find-ByNameFragment {
    param($Root, [string]$Fragment)
    $nodes = $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    for ($index = 0; $index -lt $nodes.Count; $index++) {
        if ($nodes[$index].Current.Name -like "*$Fragment*") { return $nodes[$index] }
    }
    return $null
}

# A matched TextBlock is not focusable. Walk to its owning selectable
# ListViewItem, then route Enter through the normal query keyboard handler.
function Select-FileResult {
    param($List, [string]$Name)
    $node = Find-ByNameFragment $List $Name
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    while ($node) {
        $pattern = $null
        if ($node.TryGetCurrentPattern(
            [System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
            ([System.Windows.Automation.SelectionItemPattern]$pattern).Select()
            return
        }
        if ([System.Windows.Automation.Automation]::Compare($node, $List)) { break }
        $node = $walker.GetParent($node)
    }
    throw "no selectable file result found for $Name"
}

function Save-AccessibilitySnapshot {
    param($Root, [string]$Path)
    $nodes = $Root.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    $snapshot = for ($index = 0; $index -lt [Math]::Min($nodes.Count, 500); $index++) {
        $node = $nodes[$index]
        [ordered]@{ name = $node.Current.Name; controlType = $node.Current.ControlType.ProgrammaticName; automationId = $node.Current.AutomationId }
    }
    ConvertTo-Json -InputObject @($snapshot) -Depth 4 |
        Set-Content -LiteralPath $Path -Encoding utf8
}

$process = $null
$savedData = $env:FULCRUM_DATA_DIR
$savedInstanceId = $env:FULCRUM_INSTANCE_ID
$savedAcceptance = $env:FULCRUM_ACCEPTANCE
$savedV3 = $env:FULCRUM_V3_EVIDENCE
try {
    # Fixtures must predate the process and every search, including misses.
    if (Test-Path -LiteralPath (Join-Path $data 'file-index.sqlite3')) { throw 'Expected an empty catalog' }
    $coldRoots = @()
    $coldParents = @('source\repos', 'Documents') | ForEach-Object { Join-Path $env:USERPROFILE $_ }
    if ($env:GITHUB_ACTIONS -eq 'true') {
        $coldDrive = [IO.DriveInfo]::GetDrives() | Where-Object {
            $_.DriveType -eq 'Fixed' -and $_.IsReady -and
            $_.Name -ne [IO.Path]::GetPathRoot($env:USERPROFILE)
        } | Select-Object -First 1
        if ($coldDrive) { $coldParents += $coldDrive.Name }
    }
    foreach ($parent in $coldParents) {
        $fixture = Join-Path $parent ('fc-first-' + [guid]::NewGuid().ToString('N').Substring(0,8))
        New-Item -ItemType Directory -Path $fixture -ErrorAction Stop | Out-Null
        $coldRoots += $fixture
        Set-Content -LiteralPath (Join-Path $fixture 'main.c') -Value 'int first;' -Encoding ascii
    }
    $codeVerified = $false
    if ($env:GITHUB_ACTIONS -eq 'true' -and $env:RUNNER_ENVIRONMENT -eq 'github-hosted') {
        # A separate profile and a random new extension leave .txt/.md and
        # the default Code profile untouched. Only this fixture owns the HWND.
        $codeRoot = $env:FULCRUM_CODE_FIXTURE
        $codeExe = Join-Path $codeRoot 'Code.exe'
        $profileDir = Join-Path $codeRoot 'profile'
        $prefs = Join-Path $profileDir 'User'
        New-Item -ItemType Directory -Path $prefs -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $prefs 'settings.json') -Encoding ascii -Value '{"telemetry.telemetryLevel":"off","update.mode":"none","workbench.startupEditor":"none","window.title":"${activeEditorShort} - Fulcrum test"}'
        $nonce = [guid]::NewGuid().ToString('N')
        $extension = ".fulcrum$nonce"
        $progId = "Fulcrum.Code.$nonce"
        $assoc = "HKCU:\Software\Classes\$extension"
        $handler = "HKCU:\Software\Classes\$progId"
        if ((Test-Path $assoc) -or (Test-Path $handler)) { throw 'Fixture class exists' }
        $ownClasses = $true
        $codeArgs = "--user-data-dir `"$profileDir`" --disable-extensions --skip-welcome --skip-release-notes --reuse-window"
        New-Item -Path "$handler\shell\open\command" -Force | Out-Null
        Set-Item -Path "$handler\shell\open\command" -Value ("`"$codeExe`" $codeArgs `"%1`"")
        New-Item -Path $assoc -Value $progId | Out-Null
        $seed = Join-Path $codeRoot 'initial.txt'
        Set-Content -LiteralPath $seed -Value 'window identity fixture'
        $codeName = "fulcrum-code-$PID 中文$extension"
        $downloads = Join-Path $env:USERPROFILE 'Downloads'
        New-Item -ItemType Directory -Path $downloads -Force | Out-Null
        $codeDoc = Join-Path $downloads $codeName
        Set-Content -LiteralPath $codeDoc -Value 'target document'
        $editor = Start-Process -FilePath $codeExe -ArgumentList "$codeArgs `"$seed`"" -PassThru
        $editorWindow = Wait-Until 'isolated VS Code window with initial document' {
            $editor.Refresh()
            if ($editor.HasExited) { throw 'VS Code fixture exited early' }
            if ($editor.MainWindowTitle.Contains('initial.txt')) { return $editor.MainWindowHandle }
        }
        [void][FulcrumNative]::ShowWindowAsync($editorWindow, 6)
        [void](Wait-Until 'VS Code is minimized' { [FulcrumNative]::IsIconic($editorWindow) })
    }
    $env:FULCRUM_DATA_DIR = $data
    $env:FULCRUM_INSTANCE_ID = "site.jrtx.fulcrum.acceptance.$PID"
    $env:FULCRUM_ACCEPTANCE = '1'
    $env:FULCRUM_V3_EVIDENCE = '1'
    # Isolated persisted binding. Its only target will be our disposable form.
    Set-Content -LiteralPath (Join-Path $data 'command-bindings.json') -Encoding ascii -Value '[{"id":"win.left","hotkey":"ctrl+alt+f8"}]'
    Set-Clipboard -Value ''
    $process = Start-Process -FilePath $executable.FullName -PassThru `
        -WorkingDirectory $repo `
        -RedirectStandardOutput (Join-Path $output 'application.stdout.log') `
        -RedirectStandardError (Join-Path $output 'application.stderr.log')
    $desktop = [System.Windows.Automation.AutomationElement]::RootElement
    $window = Wait-Until 'Fulcrum window' {
        $condition = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
        $desktop.FindFirst([System.Windows.Automation.TreeScope]::Children, $condition)
    }
    $query = Wait-Until 'Fulcrum query field' { Find-ById $window 'QueryBox' }
    [void](Assert-FirstShow $window 'initial')
    [void](Wait-Until 'embedded backend ready status' {
        $status = Find-ById $window 'StatusText'
        if ($status -and $status.Current.Name -match 'Ready') { return $true }
        return $false
    })
    # One real query. Observe each expected directory in the same UIA list.
    $query.SetFocus()
    $expectedPaths = @($coldRoots | ForEach-Object { Join-Path $_ 'main.c' })
    # Keep the human typing interval separate. Start the response clock
    # before sending the final character, never after observing a result.
    $coldHandle = [IntPtr]::new([int64]$window.Current.NativeWindowHandle)
    $coldTotal = [Diagnostics.Stopwatch]::StartNew()
    [System.Windows.Forms.SendKeys]::SendWait('find main.')
    $coldTyping = $coldTotal.ElapsedMilliseconds
    $coldClock = [Diagnostics.Stopwatch]::StartNew()
    [System.Windows.Forms.SendKeys]::SendWait('c')
    $coldFeedback = $null
    $coldFirst = $null
    do {
        $hint = Find-ById $window 'HintBar'
        if ($null -eq $coldFeedback -and $hint -and -not $hint.Current.IsOffscreen -and
            $hint.Current.Name -match 'Searching|Indexing|正在搜索|正在建立索引') {
            $coldFeedback = $coldClock.ElapsedMilliseconds
        }
        $list = Find-ById $window 'ResultsList'
        $count = 0
        $reply = [FulcrumNative]::GetPropW($coldHandle, 'Fulcrum.Acceptance.FileReply').ToInt64()
        if ($list -and $reply -and
            $query.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq 'find main.c') {
            foreach ($path in $expectedPaths) {
                if (Find-ByName $list $path) { $count++ }
            }
        }
        if ($count -gt 0 -and $null -eq $coldFirst) {
            $coldFirst = $coldClock.ElapsedMilliseconds
            if ($null -eq $coldFeedback) { $coldFeedback = $coldFirst }
        }
        if ($count -eq $coldRoots.Count) { break }
        Start-Sleep -Milliseconds 30
    } while ($coldClock.ElapsedMilliseconds -lt 10000)
    $coldAll = $coldClock.ElapsedMilliseconds
    $coldElapsed = $coldTotal.ElapsedMilliseconds
    Write-Output "e2e: cold find main.c total=$coldElapsed typing=$coldTyping feedback=$coldFeedback first=$coldFirst all=$coldAll ms fixtures=$count/$($coldRoots.Count)"
    if ($count -ne $coldRoots.Count -or $coldFeedback -gt 750 -or $coldFirst -gt 2000 -or $coldAll -gt 10000) {
        Save-AccessibilitySnapshot $window (Join-Path $output 'failure-accessibility.json')
        throw "Cold search incomplete or slow ($count/$($coldRoots.Count), $coldFeedback/$coldFirst/$coldAll ms)"
    }
    # Drive the query through the same keyboard path as a user. WinUI's
    # ValuePattern.SetValue can update the automation value without reliably
    # raising TextChanged when the packaged app has just finished startup.
    $query.SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait('^a')
    [System.Windows.Forms.SendKeys]::SendWait('12*12')
    [void](Wait-Until 'query field value 12*12' {
        $pattern = $query.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        if (([System.Windows.Automation.ValuePattern]$pattern).Current.Value -eq '12*12') { return $true }
        return $false
    })
    try {
        [void](Wait-Until 'calculator result 144 from embedded backend' {
            if (Find-ByNameFragment $window '144') { return $true }
            return $false
        })
    } catch {
        Save-AccessibilitySnapshot $window (Join-Path $output 'failure-accessibility.json')
        $status = Find-ById $window 'StatusText'
        $statusText = if ($status) { $status.Current.Name } else { '<missing>' }
        throw "$($_.Exception.Message); status=$statusText"
    }

    # Exercise real Ctrl+K actions without executing the window commands.
    function Set-FavoriteQuery([string]$value) {
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        if ($value) { [System.Windows.Forms.SendKeys]::SendWait($value) }
        else { [System.Windows.Forms.SendKeys]::SendWait('{BACKSPACE}') }
    }
    function Invoke-FavoriteAction([string]$label, [bool]$second) {
        [System.Windows.Forms.SendKeys]::SendWait('^k')
        [void](Wait-Until $label { Find-ByNameFragment (Find-ById $window 'ResultsList') $label })
        if ($second) { [System.Windows.Forms.SendKeys]::SendWait('{DOWN}') }
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        [void](Wait-Until 'closed home actions' { -not (Find-ById $window 'ActionsBack') })
    }
    function Wait-HomeOrder([string]$first, [string]$second) {
        [void](Wait-Until "home order $first before $second" {
            $list = Find-ById $window 'ResultsList'
            $a = Find-ByNameFragment $list $first
            $b = Find-ByNameFragment $list $second
            $a -and $b -and ($a.Current.BoundingRectangle.Top -lt $b.Current.BoundingRectangle.Top)
        })
    }
    foreach ($title in 'Left Half','Right Half') {
        Set-FavoriteQuery $title
        [void](Wait-Until $title { Find-ByNameFragment (Find-ById $window 'ResultsList') $title })
        Invoke-FavoriteAction 'Pin to home' $false
    }
    Set-FavoriteQuery ''
    Wait-HomeOrder 'Left Half' 'Right Half'
    Select-FileResult (Find-ById $window 'ResultsList') 'Left Half'
    $query.SetFocus()
    Invoke-FavoriteAction 'Move later' $true
    Wait-HomeOrder 'Right Half' 'Left Half'
    foreach ($title in 'Left Half','Right Half') {
        Select-FileResult (Find-ById $window 'ResultsList') $title
        $query.SetFocus()
        Invoke-FavoriteAction 'Unpin from home' $false
        [void](Wait-Until "removed $title" {
            # The ListView can briefly be empty while restoring search rows.
            # Establish a positive home marker before asserting absence.
            $list = Find-ById $window 'ResultsList'
            $remaining = if ($title -eq 'Left Half') { 'Right Half' } else { 'Settings' }
            (Find-ByNameFragment $list $remaining) -and
                -not (Find-ByNameFragment $list $title)
        })
    }
    Set-FavoriteQuery '12*12'
    [void](Wait-Until 'calculator after favorites' { Find-ByNameFragment $window '144' })

    # Enable production deactivation for this scenario only. Other probes
    # deliberately switch focus between automation tools and the launcher.
    $panel = [IntPtr]::new([int64]$window.Current.NativeWindowHandle)
    $blurFlag = 'Fulcrum.Acceptance.TestBlur'
    $summonKeys = if ((Find-ById $window 'StatusText').Current.Name -match 'Ctrl\+Alt\+Space') { '^% ' } else { '% ' }
    $other = [System.Windows.Forms.Form]::new()
    $other.Text = 'External keyboard focus probe'
    $other.KeyPreview = $true
    $other.Add_KeyDown({ param($sender,$e)
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { $sender.Tag = 'escaped' }
    })
    if (-not [FulcrumNative]::SetPropW($panel, $blurFlag, [IntPtr]::new(1))) {
        throw 'cannot enable native deactivation test'
    }
    try {
        $other.Show()
        $other.Activate()
        [void](Wait-Until 'focus transfer hides the resident panel' {
            [System.Windows.Forms.Application]::DoEvents()
            [FulcrumNative]::GetForegroundWindow() -eq $other.Handle -and
                -not [FulcrumNative]::IsWindowVisible($panel) -and -not $process.HasExited
        } -TimeoutSeconds 10)
        [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
        [void](Wait-Until 'external app receives Escape' {
            [System.Windows.Forms.Application]::DoEvents()
            $other.Tag -eq 'escaped'
        } -TimeoutSeconds 5)
        [System.Windows.Forms.SendKeys]::SendWait($summonKeys)
        [void](Wait-Until 'same HWND and query restored by global shortcut' {
            [System.Windows.Forms.Application]::DoEvents()
            if ([FulcrumNative]::GetForegroundWindow() -ne $panel) { return $false }
            $box = Find-ById $window 'QueryBox'
            $box -and $box.Current.HasKeyboardFocus -and
                $box.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq '12*12' -and
                (Find-ByNameFragment $window '144')
        } -TimeoutSeconds 10)
    } finally {
        [void][FulcrumNative]::RemovePropW($panel, $blurFlag)
        $other.Dispose()
    }
    [System.Windows.Forms.SendKeys]::SendWait('^k')
    [void](Wait-Until 'actions layer visible' { Find-ById $window 'ActionsBack' })
    [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
    [void](Wait-Until 'Escape returns to original calculator result' {
        -not (Find-ById $window 'ActionsBack') -and (Find-ByNameFragment $window '144') -and
            $query.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq '12*12'
    })
    [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
    [void](Wait-Until 'Escape clears query without hiding' {
        [FulcrumNative]::GetForegroundWindow() -eq $panel -and
            $query.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq ''
    })
    [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
    [void](Wait-Until 'Escape at root hides' { -not [FulcrumNative]::IsWindowVisible($panel) })
    [System.Windows.Forms.SendKeys]::SendWait($summonKeys)
    [void](Wait-Until 'resummoned root accepts input' {
        [FulcrumNative]::GetForegroundWindow() -eq $panel -and $query.Current.HasKeyboardFocus
    })
    $screenCount = [System.Windows.Forms.Screen]::AllScreens.Count
    Write-Output "e2e: native blur, external Escape, same HWND resume and Escape ladder passed; screens=$screenCount"

    # A cold lookup must paint progress while the catalog or OS is busy.
    $footerBeforeFind = (Find-ById $window 'HintBar').Current.Name
    $query.SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait('^a')
    [System.Windows.Forms.SendKeys]::SendWait("find fcmissing$PID")
    $findProgress = Wait-Until 'visible search progress in the footer' {
        $footer = Find-ById $window 'HintBar'
        if ($footer -and -not $footer.Current.IsOffscreen -and
            $footer.Current.Name -match 'Searching|Indexing|正在搜索|正在建立索引') {
            return $footer.Current.Name
        }
        return $null
    } -TimeoutSeconds 10
    [System.Windows.Forms.SendKeys]::SendWait('^a')
    [System.Windows.Forms.SendKeys]::SendWait('12*12')
    [void](Wait-Until 'leaving file search restores navigation hints' {
        (Find-ById $window 'HintBar').Current.Name -eq $footerBeforeFind -and
            (Find-ByNameFragment (Find-ById $window 'ResultsList') '144')
    })

    # Packaged Windows regression: typing (not pasting) a real file-search
    # query must return a file row, not just unrelated fuzzy app rows. The
    # fixture is in Downloads, a documented search root, and is always
    # removed even on failure.
    $fixtureDir = Join-Path $env:USERPROFILE 'Downloads'
    New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
    $fixtureName = "fulcrum-typed-find-$PID.txt"
    $fixturePath = Join-Path $fixtureDir $fixtureName
    $warmName = "fulcrum-warm-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 6)) 文档 #1.txt"
    $sourceDir = Join-Path $fixtureDir ("fc-" + [guid]::NewGuid().ToString("N").Substring(0,8))
    $sourcePath = Join-Path $sourceDir "main.c"
    $secondSourceDir = $null
    $fragment = "fcdup$PID"
    $duplicateName = "$fragment-source.c"
    $copyDirs = @()
    $deepPrefix = "fcnavprobe-$PID"
    $navPrefix = "$deepPrefix-a"
    $deepPaths = 321..1024 | ForEach-Object { Join-Path $sourceDir ("$deepPrefix-b-{0:0000}.txt" -f $_) }
    $navPaths = 0..320 | ForEach-Object { Join-Path $sourceDir ("$navPrefix-{0:000}.txt" -f $_) }
    $warmCreated = $false
    $warmPath = Join-Path $fixtureDir $warmName
    $initialPanelHeight = $window.Current.BoundingRectangle.Height
    try {
        # Prefer an actual second fixed drive on hosted runners. A unique
        # file at its root is outside every user-folder fallback. Never
        # assume a drive letter, change indexing services or mount media.
        if ($env:GITHUB_ACTIONS -eq 'true') {
            $other = [System.IO.DriveInfo]::GetDrives() | Where-Object {
                $_.DriveType -eq 'Fixed' -and $_.IsReady -and
                $_.Name -ne [System.IO.Path]::GetPathRoot($fixtureDir)
            } | Select-Object -First 1
            if ($other) {
                $warmPath = Join-Path $other.Name $warmName
                $probe = Join-Path $other.Name ("fc-peer-" + [guid]::NewGuid().ToString("N"))
                New-Item -ItemType Directory -Path $probe -ErrorAction Stop | Out-Null
                $secondSourceDir = $probe
                Set-Content -LiteralPath (Join-Path $probe 'main.c') -Value 'int peer;' -Encoding ascii
            }
        }
        $warmRoot = [System.IO.Path]::GetPathRoot($warmPath)
        Write-Output "e2e: warm file root $warmRoot, home root $([System.IO.Path]::GetPathRoot($fixtureDir))"
        $stream = [System.IO.File]::Open($warmPath, [System.IO.FileMode]::CreateNew)
        $stream.Dispose()
        $warmCreated = $true
        Set-Content -LiteralPath $warmPath -Value 'warm activation fixture' -Encoding utf8
        New-Item -ItemType Directory -Path $sourceDir -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath $sourcePath -Value 'int main(void) { return 0; }' -Encoding ascii
        # Use a unique name so the 65th file cannot be an unrelated hit.
        # With a second drive the shallower copies also test drive fairness.
        $copyRoot = if ($secondSourceDir) { $secondSourceDir } else { $sourceDir }
        Set-Content -LiteralPath (Join-Path $sourceDir $duplicateName) -Value 'home' -Encoding ascii
        foreach ($n in 1..64) {
            $copyDir = Join-Path $copyRoot ("peer-copy-{0:00}" -f $n)
            New-Item -ItemType Directory -Path $copyDir -ErrorAction Stop | Out-Null
            $copyDirs += $copyDir
            Set-Content -LiteralPath (Join-Path $copyDir $duplicateName) -Value 'peer' -Encoding ascii
        }
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        $sourceTimer = [Diagnostics.Stopwatch]::StartNew()
        [System.Windows.Forms.SendKeys]::SendWait('find main.c')
        # No retry keystrokes. Require the fixture's own path, not an
        # unrelated main.c or a query echoed in the search box.
        [void](Wait-Until 'main.c appears without retyping' {
            $list = Find-ById $window 'ResultsList'
            if ($list -and (Find-ByNameFragment $list (Split-Path $sourceDir -Leaf)) -and
                (Find-ByNameFragment $list 'main.c')) { return $true }
            return $false
        } -TimeoutSeconds 30)
        $sourceTimer.Stop()
        if ($secondSourceDir) {
            # Require both unique parent names in the same live result list.
            # Do not issue a second query while the catalog is catching up.
            [void](Wait-Until 'both volumes visible for find main.c' {
                $list = Find-ById $window 'ResultsList'
                $list -and (Find-ByNameFragment $list (Split-Path $sourceDir -Leaf)) -and
                    (Find-ByNameFragment $list (Split-Path $secondSourceDir -Leaf))
            } -TimeoutSeconds 75)
            Write-Output "e2e: main.c simultaneous matches on home volume and $warmRoot"
            $query.SetFocus()
            [System.Windows.Forms.SendKeys]::SendWait('^a')
            [System.Windows.Forms.SendKeys]::SendWait("find $fragment")
            [void](Wait-Until 'both volumes visible for an incomplete filename' {
                $list = Find-ById $window 'ResultsList'
                $list -and (Find-ByNameFragment $list $duplicateName) -and
                    (Find-ByNameFragment $list (Split-Path $sourceDir -Leaf)) -and
                    (Find-ByNameFragment $list (Split-Path $secondSourceDir -Leaf))
            } -TimeoutSeconds 75)
            Write-Output "e2e: partial filename simultaneous matches on home volume and $warmRoot"
        }
        Write-Output "e2e: find main.c matched the fixture without retyping in $($sourceTimer.ElapsedMilliseconds) ms"
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        [System.Windows.Forms.SendKeys]::SendWait("find $duplicateName")
        function Assert-FilePosition([int]$Position, [int]$Total = 65, [string]$Term = $duplicateName) {
            $progress = @{ last = '' }
            $target = if ($Position -eq 0) { "^\d+ / $Total(?![0-9+])" } else { "^$Position / $Total\b" }
            [void](Wait-Until "position $Position / $Total with original query" {
                $hint = Find-ById $window 'HintBar'
                if (-not $hint) { return $false }
                $label = $hint.Current.Name
                $original = $query.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq "find $Term"
                # These fixtures stay unchanged through all jumps. A refresh
                # must never replace the full list with just its first batch.
                if ($Position -gt 0 -and $original -and $label -match '^\d+ / (\d+)' -and
                    [int]$Matches[1] -ne $Total) {
                    throw "Visible total regressed from $Total to $label"
                }
                if ($progress.last -ne $label) {
                    $progress.last = $label
                    Write-Host "e2e: position '$label' original=$original"
                }
                $original -and $label -match $target
            } -TimeoutSeconds 75)
        }
        # A refinement can preserve a selected path on another drive.
        # Wait for the full set before moving to a known starting position.
        Assert-FilePosition 0
        [System.Windows.Forms.SendKeys]::SendWait('{HOME}')
        Assert-FilePosition 1
        [System.Windows.Forms.SendKeys]::SendWait('{PGDN}')
        Assert-FilePosition 9
        [System.Windows.Forms.SendKeys]::SendWait('{PGDN 7}')
        Assert-FilePosition 65
        [void](Wait-Until 'last exact path visible' {
            Find-ByNameFragment (Find-ById $window 'ResultsList') 'peer-copy-64'
        })
        [System.Windows.Forms.SendKeys]::SendWait('{PGUP}')
        Assert-FilePosition 57
        [System.Windows.Forms.SendKeys]::SendWait('{HOME}')
        Assert-FilePosition 1
        [System.Windows.Forms.SendKeys]::SendWait('{END}')
        Assert-FilePosition 65
        Write-Output 'e2e: continuous 65 matches, original query, both directions and endpoints'
        foreach ($path in ($navPaths + $deepPaths)) { [System.IO.File]::WriteAllText($path, 'sample') }
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        [System.Windows.Forms.SendKeys]::SendWait("find $navPrefix")
        Assert-FilePosition 0 321 $navPrefix
        [System.Windows.Forms.SendKeys]::SendWait('{HOME}')
        Assert-FilePosition 1 321 $navPrefix
        [System.Windows.Forms.SendKeys]::SendWait('{PGDN 32}')
        Assert-FilePosition 257 321 $navPrefix
        Start-Sleep -Milliseconds 200
        if ((Find-ById $window 'StatusText').Current.Name -eq 'No secondary actions for this result') {
            throw 'An empty actions notice survived Escape into file browsing'
        }
        function Assert-VisibleFile([string]$Name) {
            [void](Wait-Until "visible selected file $Name" {
                $list = Find-ById $window 'ResultsList'
                $match = Find-ByNameFragment $list $Name
                if (!$match -or $match.Current.IsOffscreen) { return $false }
                $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
                while ($match -and ![System.Windows.Automation.Automation]::Compare($match, $list)) {
                    $pattern = $null
                    if ($match.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
                        return ([System.Windows.Automation.SelectionItemPattern]$pattern).Current.IsSelected
                    }
                    $match = $walker.GetParent($match)
                }
                $false
            } -TimeoutSeconds 8)
        }
        Assert-VisibleFile "$navPrefix-256.txt"
        Save-TestWindow $window.Current.BoundingRectangle 'find-257.png'
        [System.Windows.Forms.SendKeys]::SendWait('{PGUP 24}')
        Assert-FilePosition 65 321 $navPrefix
        Assert-VisibleFile "$navPrefix-064.txt"
        [System.Windows.Forms.SendKeys]::SendWait('{PGDN 24}')
        Assert-FilePosition 257 321 $navPrefix
        Assert-VisibleFile "$navPrefix-256.txt"
        foreach ($iteration in 1..10) {
            [System.Windows.Forms.SendKeys]::SendWait('{END}')
            Assert-FilePosition 321 321 $navPrefix
            [System.Windows.Forms.SendKeys]::SendWait('{HOME}')
            Assert-FilePosition 1 321 $navPrefix
        }
        Write-Output 'e2e: continuous 321 matches with unchanged query'
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        [System.Windows.Forms.SendKeys]::SendWait("find $deepPrefix")
        Assert-FilePosition 0 1025 $deepPrefix
        [System.Windows.Forms.SendKeys]::SendWait('{HOME}')
        Assert-FilePosition 1 1025 $deepPrefix
        [System.Windows.Forms.SendKeys]::SendWait('{PGDN 64}')
        Assert-FilePosition 513 1025 $deepPrefix
        [System.Windows.Forms.SendKeys]::SendWait('{END}')
        Assert-FilePosition 1025 1025 $deepPrefix
        [System.Windows.Forms.SendKeys]::SendWait('{HOME}')
        Assert-FilePosition 1 1025 $deepPrefix
        Write-Output 'e2e: continuous 1025 matches with an uncached middle range'
        if ($env:FULCRUM_NAV_BUDGET -eq '1') {
            $driver = Join-Path $PSScriptRoot 'navigation.py'
            python $driver seed $data
            if ($LASTEXITCODE) { throw 'Navigation fixture failed' }
            $keyNames = @{ PageDown='PGDN'; PageUp='PGUP'; End='END'; Home='HOME'; Down='DOWN'; Up='UP' }
            $previous = 0
            foreach ($step in (Get-Content (Join-Path $data 'steps.tsv'))) {
                $size, $key, $times, $expected = $step -split "\t"
                $term = "fcload${size}z"
                if ($size -ne $previous) {
                    $query.SetFocus()
                    [System.Windows.Forms.SendKeys]::SendWait("^afind $term")
                    Assert-FilePosition 0 $size $term
                    $previous = $size
                }
                [System.Windows.Forms.SendKeys]::SendWait("{$($keyNames[$key]) $times}")
                Assert-FilePosition $expected $size $term
            }
            python $driver verify $data
            if ($LASTEXITCODE) { throw 'Navigation budget exceeded' }
        }
        Set-Content -LiteralPath $fixturePath -Value 'packaged search fixture' -Encoding utf8
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        # SendKeys traverses the real TextChanged path for each character.
        [System.Windows.Forms.SendKeys]::SendWait("find fulcrum-typed-find-$PID")
        [void](Wait-Until 'typed filename query in QueryBox' {
            $pattern = $query.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
            if (([System.Windows.Automation.ValuePattern]$pattern).Current.Value -eq
                "find fulcrum-typed-find-$PID") { return $true }
            return $false
        })
        [void](Wait-Until 'typed find returns a real file result' {
            $list = Find-ById $window 'ResultsList'
            if ($list -and (Find-ByNameFragment $list $fixtureName)) { return $true }
            return $false
        } -TimeoutSeconds 75)
        $fileSearchPanelHeight = $window.Current.BoundingRectangle.Height
        if ([Math]::Abs($fileSearchPanelHeight - $initialPanelHeight) -gt 3) {
            throw "launcher height jumped while searching files: $initialPanelHeight to $fileSearchPanelHeight"
        }
        # The search fixture has a unique filename. Activate its real row
        # and verify the shell-associated application becomes foreground.
        # Do not change user file associations or terminate unrelated apps.
        Select-FileResult (Find-ById $window 'ResultsList') $fixtureName
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        $fileWindow = Wait-Until 'file opened in foreground by native shell' {
            $foreground = [FulcrumNative]::GetForegroundWindow()
            $caption = [System.Text.StringBuilder]::new(1024)
            [void][FulcrumNative]::GetWindowText($foreground, $caption, $caption.Capacity)
            if ($caption.ToString().Contains([System.IO.Path]::GetFileNameWithoutExtension($fixtureName))) {
                return $foreground
            }
            return $null
        } -TimeoutSeconds 30
        $launcherHandle = [IntPtr]::new([int64]$window.Current.NativeWindowHandle)
        [void](Wait-Until 'launcher hidden after native file activation' {
            -not [FulcrumNative]::IsWindowVisible($launcherHandle)
        })
        # The second launch must summon the existing process, not replace it.
        $secondary = Start-Process -FilePath $executable.FullName -PassThru -WorkingDirectory $repo
        if (-not $secondary.WaitForExit(15000)) {
            $secondary.Kill()
            throw 'secondary launch did not exit after native file activation'
        }
        [void](Wait-Until 'launcher resummoned after file open' {
            [FulcrumNative]::IsWindowVisible($launcherHandle)
        })
        # A different document prevents hiding the launcher and exposing
        # the previous editor window from satisfying the foreground assertion.
        [void](Wait-Until 'launcher foreground before second file activation' {
            [FulcrumNative]::GetForegroundWindow() -eq $launcherHandle
        })
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        [System.Windows.Forms.SendKeys]::SendWait("find fulcrum-warm-$PID")
        $secondFileRow = Wait-Until 'file row after resummoning' {
            Find-ByNameFragment (Find-ById $window 'ResultsList') $warmName
        }
        Select-FileResult (Find-ById $window 'ResultsList') $warmName
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        [void](Wait-Until 'existing file application activated again' {
            $foreground = [FulcrumNative]::GetForegroundWindow()
            $caption = [System.Text.StringBuilder]::new(1024)
            [void][FulcrumNative]::GetWindowText($foreground, $caption, $caption.Capacity)
            (-not [FulcrumNative]::IsWindowVisible($launcherHandle)) -and
                $caption.ToString().Contains([System.IO.Path]::GetFileNameWithoutExtension($warmName))
        } -TimeoutSeconds 30)
        $secondary = Start-Process -FilePath $executable.FullName -PassThru -WorkingDirectory $repo
        if (-not $secondary.WaitForExit(15000)) {
            $secondary.Kill()
            throw 'secondary launch did not exit after repeated file activation'
        }
        [void](Wait-Until 'launcher resummoned for remaining acceptance' {
            [FulcrumNative]::IsWindowVisible($launcherHandle)
        })
        $query = Find-ById $window 'QueryBox'

    } catch {
        Save-AccessibilitySnapshot $window (Join-Path $output 'file-search-failure-accessibility.json')
        throw
    } finally {
        foreach ($path in ($navPaths + $deepPaths)) { [System.IO.File]::Delete($path) }
        Remove-Item -LiteralPath $sourcePath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $sourceDir $duplicateName) -Force -ErrorAction SilentlyContinue
        foreach ($copyDir in $copyDirs) {
            Remove-Item -LiteralPath (Join-Path $copyDir $duplicateName) -Force -ErrorAction SilentlyContinue
            [System.IO.Directory]::Delete($copyDir, $false)
        }
        if ([System.IO.Directory]::Exists($sourceDir)) {
            [System.IO.Directory]::Delete($sourceDir, $false)
        }
        if ($secondSourceDir) {
            Remove-Item -LiteralPath (Join-Path $secondSourceDir 'main.c') -Force -ErrorAction SilentlyContinue
            [System.IO.Directory]::Delete($secondSourceDir, $false)
        }
        if ($warmCreated) { Remove-Item -LiteralPath $warmPath -Force -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $fixturePath -Force -ErrorAction SilentlyContinue
    }

    if ($editor) {
        $query.SetFocus()
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        [System.Windows.Forms.SendKeys]::SendWait("find fulcrum-code-$PID")
        [void](Wait-Until 'VS Code document in real file results' {
            Find-ByNameFragment (Find-ById $window 'ResultsList') $codeName
        })
        Select-FileResult (Find-ById $window 'ResultsList') $codeName
        $query.SetFocus()
        if (-not [FulcrumNative]::IsIconic($editorWindow) -or
            [FulcrumNative]::GetForegroundWindow() -ne $launcherHandle) {
            throw 'Expected minimized Code and foreground Fulcrum before activation'
        }
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        [void](Wait-Until 'original VS Code HWND restored, active and showing target' {
            $caption = [System.Text.StringBuilder]::new(1024)
            [void][FulcrumNative]::GetWindowText($editorWindow, $caption, $caption.Capacity)
            [FulcrumNative]::GetForegroundWindow() -eq $editorWindow -and
                -not [FulcrumNative]::IsIconic($editorWindow) -and
                -not [FulcrumNative]::IsWindowVisible($launcherHandle) -and
                $caption.ToString().Contains($codeName)
        } -TimeoutSeconds 30)
        $codeVerified = $true
        Write-Output 'e2e: original minimized VS Code HWND restored with requested Unicode document'
        $secondary = Start-Process -FilePath $executable.FullName -PassThru -WorkingDirectory $repo
        if (-not $secondary.WaitForExit(15000)) { throw 'secondary launch after Code did not exit' }
        [void](Wait-Until 'launcher active after Code' {
            [FulcrumNative]::GetForegroundWindow() -eq $launcherHandle
        })
        $query = Find-ById $window 'QueryBox'
    }
    # Return to calculator before its existing clipboard/activation assertion.
    $query.SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait('^a')
    [System.Windows.Forms.SendKeys]::SendWait('12*12')
    [void](Wait-Until 'calculator result restored after file search' {
        $list = Find-ById $window 'ResultsList'
        if ($list -and (Find-ByNameFragment $list '144')) { return $true }
        return $false
    })
    Save-AccessibilitySnapshot $window (Join-Path $output 'accessibility.json')

    # Assert the actual input and foreground window before sending Enter.
    # A visible launcher is not necessarily the foreground keyboard target.
    [void](Wait-Until 'calculator query restored' {
        $field = Find-ById $window 'QueryBox'
        if (-not $field) { return $false }
        $value = [System.Windows.Automation.ValuePattern]$field.GetCurrentPattern(
            [System.Windows.Automation.ValuePattern]::Pattern)
        return ($value.Current.Value -eq '12*12')
    })
    $query = Find-ById $window 'QueryBox'
    $query.SetFocus()
    $calculatorHwnd = [IntPtr]::new([int64]$window.Current.NativeWindowHandle)
    try {
        [void](Wait-Until 'calculator keyboard foreground' {
            ([FulcrumNative]::GetForegroundWindow() -eq $calculatorHwnd) -and
                $query.Current.HasKeyboardFocus
        })
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        [void](Wait-Until 'calculator action clipboard event' {
            $text = Get-Clipboard -Raw -ErrorAction SilentlyContinue
            if ($text -and $text.TrimEnd() -eq '144') { return $true }
            return $false
        })
    } catch {
        Save-AccessibilitySnapshot $window (Join-Path $output 'calculator-action-failure-accessibility.json')
        $foreground = [FulcrumNative]::GetForegroundWindow()
        $visible = [FulcrumNative]::IsWindowVisible($calculatorHwnd)
        $clipboardMatches = ((Get-Clipboard -Raw -ErrorAction SilentlyContinue) -eq '144')
        throw "$($_.Exception.Message); foreground=$foreground launcher=$calculatorHwnd visible=$visible clipboardMatches=$clipboardMatches"
    }
    # About must NOT depend on the hidden Alt+Space launcher XamlRoot.
    # WM_APP+7 is an acceptance-only trigger invoking the same ShowAbout()
    # method as the production tray menu. Test the actual packaged WinUI
    # window visibility before ever re-summoning the launcher.
    $mainHwnd = [IntPtr]::new([int64]$window.Current.NativeWindowHandle)
    [void](Wait-Until 'launcher hidden after the calculator action' {
        if (-not [FulcrumNative]::IsWindowVisible($mainHwnd)) { return $true }
        return $false
    })
    $probeForm = [System.Windows.Forms.Form]::new()
    try {
        $probeForm.StartPosition = 'Manual'
        $probeForm.Left = 110
        $probeForm.Top = 130
        $probeForm.Width = 310
        $probeForm.Height = 210
        $probeForm.Show()
        $probeForm.Activate()
        [void](Wait-Until 'test window active before global command' {
            [System.Windows.Forms.Application]::DoEvents()
            [FulcrumNative]::GetForegroundWindow() -eq $probeForm.Handle
        })
        $area = [System.Windows.Forms.Screen]::FromControl($probeForm).WorkingArea
        [System.Windows.Forms.SendKeys]::SendWait('^%{F8}')
        [void](Wait-Until 'saved global command tiles foreground test window' {
            [System.Windows.Forms.Application]::DoEvents()
            [Math]::Abs($probeForm.Width - $area.Width / 2) -le 3 -and
                [Math]::Abs($probeForm.Left - $area.Left) -le 3 -and
                -not [FulcrumNative]::IsWindowVisible($mainHwnd)
        } -TimeoutSeconds 15)
    } finally {
        $probeForm.Dispose()
    }
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if (-not [FulcrumNative]::PostMessage(
            $mainHwnd, [uint32]0x8007, [IntPtr]::Zero, [IntPtr]::Zero)) {
            throw 'could not invoke acceptance-only tray About command'
        }
        $about = Wait-Until "visible independent About window (attempt $attempt)" {
            $condition = [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
            $topLevels = $desktop.FindAll([System.Windows.Automation.TreeScope]::Children, $condition)
            for ($i = 0; $i -lt $topLevels.Count; $i++) {
                $candidate = $topLevels[$i]
                if ($candidate.Current.Name -ne 'About Fulcrum') { continue }
                $handle = [IntPtr]::new([int64]$candidate.Current.NativeWindowHandle)
                if ($handle -ne [IntPtr]::Zero -and [FulcrumNative]::IsWindowVisible($handle)) {
                    return $candidate
                }
            }
            return $null
        }
        if (-not (Find-ByNameFragment $about 'Fulcrum v')) {
            throw 'About window does not show its product version'
        }
        if ([FulcrumNative]::IsWindowVisible($mainHwnd)) {
            throw 'About unexpectedly summoned the hidden search launcher'
        }
        $aboutHwnd = [IntPtr]::new([int64]$about.Current.NativeWindowHandle)
        $aboutWindow = [System.Windows.Automation.WindowPattern]$about.GetCurrentPattern(
            [System.Windows.Automation.WindowPattern]::Pattern)
        $aboutWindow.Close()
        [void](Wait-Until "About closed (attempt $attempt)" {
            if (-not [FulcrumNative]::IsWindowVisible($aboutHwnd)) { return $true }
            return $false
        })
        if ($process.HasExited) { throw 'closing About terminated the resident process' }
    }

    # Update-flow parity with macOS: the dedicated update window must be a
    # visible independent window while the launcher stays hidden; Close
    # hides it without quitting the resident app, and the entry point can
    # reopen it. WM_APP+9 is the acceptance-only trigger; FULCRUM_ACCEPTANCE
    # presents an offline completed check, then an overlong error on reopen.
    Write-Output 'e2e: update window parity block'
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        if (-not [FulcrumNative]::PostMessage(
            $mainHwnd, [uint32]0x8009, [IntPtr]::new($attempt - 1), [IntPtr]::Zero)) {
            throw 'could not invoke acceptance-only update window command'
        }
        $update = Wait-Until "visible independent update window (attempt $attempt)" {
            $condition = [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
            $topLevels = $desktop.FindAll([System.Windows.Automation.TreeScope]::Children, $condition)
            for ($i = 0; $i -lt $topLevels.Count; $i++) {
                $candidate = $topLevels[$i]
                $handle = [IntPtr]::new([int64]$candidate.Current.NativeWindowHandle)
                if ($handle -eq [IntPtr]::Zero -or -not [FulcrumNative]::IsWindowVisible($handle)) { continue }
                if (Find-ById $candidate 'fulcrum-update-close') { return $candidate }
            }
            return $null
        }
        $expected = if ($attempt -eq 1) { 'up to date' } else { 'Update check failed' }
        [void](Wait-Until "update result $expected" {
            $status = Find-ById $update 'fulcrum-update-status'
            $status -and $status.Current.Name -match $expected
        } -TimeoutSeconds 10)
        Assert-UpdateLayout $update $attempt
        if ([FulcrumNative]::IsWindowVisible($mainHwnd)) {
            throw 'update window unexpectedly summoned the hidden search launcher'
        }
        $updateHwnd = [IntPtr]::new([int64]$update.Current.NativeWindowHandle)
        if ($attempt -eq 1) {
            $updateClose = Find-ById $update 'fulcrum-update-close'
            ([System.Windows.Automation.InvokePattern]$updateClose.GetCurrentPattern(
                [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
        } else {
            $updateWindowPattern = [System.Windows.Automation.WindowPattern]$update.GetCurrentPattern(
                [System.Windows.Automation.WindowPattern]::Pattern)
            $updateWindowPattern.Close()
        }
        [void](Wait-Until "update window hidden (attempt $attempt)" {
            if (-not [FulcrumNative]::IsWindowVisible($updateHwnd)) { return $true }
            return $false
        })
        if ($process.HasExited) { throw 'closing the update window terminated the resident process' }
    }

    # OS-owned login startup must be a working WinUI setting, not a
    # synced backend toggle. Use the production Settings window, change
    # HKCU Run in an isolated CI user, then restore the exact prior entry.
    Write-Output 'e2e: settings and start-at-login block'
    if (-not [FulcrumNative]::PostMessage(
        $mainHwnd, [uint32]0x8008, [IntPtr]::Zero, [IntPtr]::Zero)) {
        throw 'cannot invoke native Settings startup acceptance'
    }
    $settingsWindow = Wait-Until 'Fulcrum Settings window' {
        $condition = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
        $windows = $desktop.FindAll([System.Windows.Automation.TreeScope]::Children, $condition)
        for ($i = 0; $i -lt $windows.Count; $i++) {
            if ($windows[$i].Current.Name -eq 'Fulcrum Settings') {
                return $windows[$i]
            }
        }
        return $null
    }
    # Validate every schema-driven Settings destination (the sidebar comes
    # from the backend's settings-ui page rows) plus the settings search.
    [void](Wait-Until 'settings search box' {
        Find-ById $settingsWindow 'settings-search'
    })
    foreach ($section in @('general','files','apps','commands','clipboard','snippets','quicklinks',
            'extensions','workflows','windows','calculator','symbols','system','ai','privacy','sync')) {
        [void](Wait-Until "settings sidebar $section" {
            Find-ById $settingsWindow "settings-sidebar-$section"
        })
    }
    # Group captions must never compete with pages for selection.
    foreach ($group in @('workspace','features','preferences')) {
        $heading = Wait-Until "named settings group $group" {
            $node = Find-ById $settingsWindow "settings-group-$group"
            # The header container can be omitted from the control view.
            # Validate the caption that actually renders inside it.
            if (!$node) {
                $label = @{workspace='Workspace';features='Features';preferences='Preferences'}[$group]
                $node = Find-ByName $settingsWindow $label
            }
            if ($node -and $node.Current.Name) { return $node }
        }
        if ($heading.Current.IsKeyboardFocusable -or $heading.GetCurrentPropertyValue(
            [System.Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty)) {
            throw "Settings group $group is exposed as a selectable page"
        }
    }
    $commandsTab = Find-ById $settingsWindow 'settings-sidebar-commands'
    $commandsSelection = [System.Windows.Automation.SelectionItemPattern]$commandsTab.GetCurrentPattern(
        [System.Windows.Automation.SelectionItemPattern]::Pattern)
    $commandsSelection.Select()
    [void](Wait-Until 'visible Commands editor' {
        $title = Find-ById $settingsWindow 'settings-commands-title'
        if ($title -and -not $title.Current.IsOffscreen) { return $title }
        return $null
    })
    $clearBinding = Wait-Until 'clear left-window binding' {
        Find-ById $settingsWindow 'command-clear-win.left'
    }
    $clearPattern = $clearBinding.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
    $clearPattern.Invoke()
    [void](Wait-Until 'bindings-changed releases Ctrl+Alt+F8 without restart' {
        if ([FulcrumNative]::RegisterHotKey([IntPtr]::Zero, 1234, 3, 0x77)) {
            [void][FulcrumNative]::UnregisterHotKey([IntPtr]::Zero, 1234)
            return $true
        }
        return $false
    })
    # Native Workflow editor acceptance: create a persistent definition,
    # select it, add a real backend-validated step and dry-run with no effects.
    $workflowTab = Find-ById $settingsWindow 'settings-sidebar-workflows'
    $workflowSelection = [System.Windows.Automation.SelectionItemPattern]$workflowTab.GetCurrentPattern(
        [System.Windows.Automation.SelectionItemPattern]::Pattern)
    $workflowSelection.Select()
    # A StackPanel is a layout element, so WinUI does not guarantee it
    # participates in the UIA control tree. Assert real, focusable child
    # controls rather than depending on container AutomationId exposure.
    [void](Wait-Until 'visible native Workflow editor' {
        $createField = Find-ById $settingsWindow 'workflow-create-name'
        $createButton = Find-ById $settingsWindow 'workflow-create'
        if ($createField -and -not $createField.Current.IsOffscreen -and
            $createButton -and -not $createButton.Current.IsOffscreen) {
            return $createField
        }
        return $null
    })
    $workflowName = "citest$PID"
    $workflowNameBox = Wait-Until 'native workflow create field' {
        Find-ById $settingsWindow 'workflow-create-name'
    }
    $workflowNamePattern = [System.Windows.Automation.ValuePattern]$workflowNameBox.GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern)
    $workflowNamePattern.SetValue($workflowName)
    $workflowCreate = Find-ById $settingsWindow 'workflow-create'
    ([System.Windows.Automation.InvokePattern]$workflowCreate.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    $workflowRow = Wait-Until 'workflow persisted and shown by native list' {
        Find-ByName $settingsWindow $workflowName
    }
    ([System.Windows.Automation.InvokePattern]$workflowRow.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    $workflowStepBox = Wait-Until 'native workflow step editor' {
        Find-ById $settingsWindow 'workflow-step-expression'
    }
    ([System.Windows.Automation.ValuePattern]$workflowStepBox.GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern)).SetValue('trim')
    $workflowAdd = Find-ById $settingsWindow 'workflow-add-step'
    ([System.Windows.Automation.InvokePattern]$workflowAdd.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    [void](Wait-Until 'saved workflow Step 1 from the native editor' {
        if (Find-ByNameFragment $settingsWindow "$workflowName · Step 1") { return $true }
        return $false
    })
    $workflowInput = Find-ById $settingsWindow 'workflow-input'
    ([System.Windows.Automation.ValuePattern]$workflowInput.GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern)).SetValue('  accepted  ')
    $workflowDry = Find-ById $settingsWindow 'workflow-dry-run'
    ([System.Windows.Automation.InvokePattern]$workflowDry.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    [void](Wait-Until 'redacted native workflow debug trace' {
        if (Find-ByNameFragment $settingsWindow 'Status: ok (input/output hidden)') {
            return $true
        }
        return $false
    })
    # Edit and reorder through native controls, then verify persisted rows.
    $editStep = Wait-Until 'workflow edit control' {
        Find-ById $settingsWindow 'workflow-edit-step-1'
    }
    ([System.Windows.Automation.InvokePattern]$editStep.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    ([System.Windows.Automation.ValuePattern]$workflowStepBox.GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern)).SetValue('upper')
    ([System.Windows.Automation.InvokePattern]$workflowAdd.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    [void](Wait-Until 'edited workflow step persisted' {
        Find-ByNameFragment $settingsWindow "$workflowName · Step 1: upper"
    })
    ([System.Windows.Automation.ValuePattern]$workflowStepBox.GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern)).SetValue('trim')
    ([System.Windows.Automation.InvokePattern]$workflowAdd.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    [void](Wait-Until 'second workflow step persisted' {
        Find-ByNameFragment $settingsWindow "$workflowName · Step 2: trim"
    })
    $moveUp = Wait-Until 'second step move-up control' {
        Find-ById $settingsWindow 'workflow-move-up-2'
    }
    ([System.Windows.Automation.InvokePattern]$moveUp.GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    [void](Wait-Until 'workflow reorder persisted' {
        if ((Find-ByNameFragment $settingsWindow "$workflowName · Step 1: trim") -and
            (Find-ByNameFragment $settingsWindow "$workflowName · Step 2: upper")) { return $true }
        return $false
    })
    $generalTab = Find-ById $settingsWindow 'settings-sidebar-general'
    $generalSelection = [System.Windows.Automation.SelectionItemPattern]$generalTab.GetCurrentPattern(
        [System.Windows.Automation.SelectionItemPattern]::Pattern)
    $generalSelection.Select()

    foreach ($key in 'windows-display','windows-reset-seconds') {
        [void](Wait-Until "native settings control $key" { Find-ById $settingsWindow "settings-$key" })
    }
    $delayBox = Find-ById $settingsWindow 'settings-windows-reset-seconds'
    $range = [System.Windows.Automation.RangeValuePattern]$delayBox.GetCurrentPattern(
        [System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.Minimum -ne 0 -or $range.Current.Maximum -ne 180 -or $range.Current.Value -ne 30) {
        throw 'wrong session bounds or default'
    }
    foreach ($seconds in 180,1,0) {
        $range.SetValue($seconds)
        [void](Wait-Until "persisted session interval $seconds" {
            $path = Join-Path $data 'settings.json'
            if (-not (Test-Path -LiteralPath $path)) { return $false }
            # A concurrent settings replacement can remove the path after Test-Path.
            try {
                $stored = (Get-Content -Raw -LiteralPath $path -ErrorAction Stop | ConvertFrom-Json).'windows-reset-seconds'
            } catch [System.Management.Automation.ItemNotFoundException], [System.IO.IOException] {
                return $false
            }
            $null -ne $stored -and $stored -eq $seconds
        } -TimeoutSeconds 10)
        if ($seconds -eq 1) {
            # Apply in this process with Settings still open.
            [System.Windows.Forms.SendKeys]::SendWait($summonKeys)
            [void](Wait-Until 'live interval test has launcher focus' {
                [FulcrumNative]::GetForegroundWindow() -eq $panel -and $query.Current.HasKeyboardFocus
            })
            [System.Windows.Forms.SendKeys]::SendWait('^a')
            [System.Windows.Forms.SendKeys]::SendWait('21*21')
            [void](Wait-Until 'live interval has nonempty calculator session' {
                Find-ByNameFragment (Find-ById $window 'ResultsList') '441'
            })
            [System.Windows.Forms.SendKeys]::SendWait($summonKeys)
            [void](Wait-Until 'live interval panel hidden' { -not [FulcrumNative]::IsWindowVisible($panel) })
            Start-Sleep -Milliseconds 1250
            [System.Windows.Forms.SendKeys]::SendWait($summonKeys)
            [void](Wait-Until 'one-second preference expires the session' {
                [FulcrumNative]::GetForegroundWindow() -eq $panel -and
                    $query.Current.HasKeyboardFocus -and
                    $query.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq '' -and
                    -not (Find-ByNameFragment (Find-ById $window 'ResultsList') '441')
            } -TimeoutSeconds 5)
            [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
            [void](Wait-Until 'hide root after live interval check' { -not [FulcrumNative]::IsWindowVisible($panel) })
            Write-Output 'e2e: live one-second timeout returned to root'
        }
    }
    $startupControl = Wait-Until 'native Start at login toggle' {
        Find-ById $settingsWindow 'FulcrumStartAtLogin'
    }
    $togglePattern = [System.Windows.Automation.TogglePattern]$startupControl.GetCurrentPattern(
        [System.Windows.Automation.TogglePattern]::Pattern)
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $priorRunValue = (Get-ItemProperty -Path $runKey -Name Fulcrum -ErrorAction SilentlyContinue).Fulcrum
    try {
        $wasDisabled = $togglePattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off
        $togglePattern.Toggle()
        if ($wasDisabled) {
            [void](Wait-Until 'HKCU Run login entry created' {
                $value = (Get-ItemProperty -Path $runKey -Name Fulcrum -ErrorAction SilentlyContinue).Fulcrum
                if ($value -and $value.Contains('--background')) { return $true }
                return $false
            })
        } else {
            [void](Wait-Until 'HKCU Run login entry removed' {
                $value = (Get-ItemProperty -Path $runKey -Name Fulcrum -ErrorAction SilentlyContinue).Fulcrum
                return (-not $value)
            })
        }
    } finally {
        if ($null -ne $priorRunValue) {
            New-ItemProperty -Path $runKey -Name Fulcrum -Value $priorRunValue -PropertyType String -Force | Out-Null
        } else {
            Remove-ItemProperty -Path $runKey -Name Fulcrum -ErrorAction SilentlyContinue
        }
    }

    # A second OS login launch must exit without disturbing a resident
    # hidden launcher; normal second launches below still summon it.
    $loginSecondary = Start-Process -FilePath $executable.FullName -ArgumentList '--background' -PassThru -WorkingDirectory $repo
    try {
        if (-not $loginSecondary.WaitForExit(15000)) {
            throw 'background login secondary stayed alive'
        }
        if ($loginSecondary.ExitCode -ne 0 -or $process.HasExited) {
            throw 'background login activation interfered with the resident host'
        }
        if ([FulcrumNative]::IsWindowVisible($mainHwnd)) {
            throw 'background login activation unexpectedly summoned the search window'
        }
    } finally {
        if (-not $loginSecondary.HasExited) {
            Stop-Process -Id $loginSecondary.Id -Force -ErrorAction SilentlyContinue
        }
        $loginSecondary.Dispose()
    }

    # Starting a second EXE while the resident host owns the lease must not
    # leave another invisible Fulcrum process. It should summon the original.
    $secondary = Start-Process -FilePath $executable.FullName -PassThru -WorkingDirectory $repo
    try {
        if (-not $secondary.WaitForExit(15000)) {
            throw 'secondary single-instance process stayed alive'
        }
        if ($secondary.ExitCode -ne 0) {
            throw "secondary instance exited with code $($secondary.ExitCode)"
        }
        if ($process.HasExited) { throw 'secondary launch killed the primary instance' }
        $reopened = Wait-Until 'primary launcher re-summoned by secondary launch' {
            $condition = [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
            $desktop.FindFirst([System.Windows.Automation.TreeScope]::Children, $condition)
        }
    } finally {
        if (-not $secondary.HasExited) { Stop-Process -Id $secondary.Id -Force -ErrorAction SilentlyContinue }
        $secondary.Dispose()
    }

    # Close through the exact production QuitApplication function and demand
    # natural process exit (not a test force-kill). The next primary must be
    # free to acquire the same instance ID and expose a usable window again.
    Write-Output 'e2e: requesting QuitApplication (WM_APP+6)'
    $hwnd = [IntPtr]::new([int64]$reopened.Current.NativeWindowHandle)
    if ($hwnd -eq [IntPtr]::Zero -or -not [FulcrumNative]::PostMessage(
        $hwnd, [uint32]0x8006, [IntPtr]::Zero, [IntPtr]::Zero)) {
        throw 'could not request acceptance-only QuitApplication'
    }
    if (-not $process.WaitForExit(30000)) {
        # Evidence for a wedged quit: which top-level windows survive, and
        # whether the main HWND still pumps messages. A live pump with no
        # survivors points at the backend shutdown thread; a dead pump or a
        # surviving window points at the UI side.
        $procId = [uint32]$process.Id
        $survivors = New-Object System.Collections.ArrayList
        $callback = [FulcrumNative+EnumWindowsProc]{
            param($h, $l)
            $owner = [uint32]0
            [void][FulcrumNative]::GetWindowThreadProcessId($h, [ref]$owner)
            if ($owner -eq $procId) {
                $title = New-Object System.Text.StringBuilder 512
                [void][FulcrumNative]::GetWindowText($h, $title, 512)
                $class = New-Object System.Text.StringBuilder 256
                [void][FulcrumNative]::GetClassName($h, $class, 256)
                [void]$survivors.Add([ordered]@{
                    hwnd = $h.ToInt64(); title = $title.ToString()
                    class = $class.ToString()
                    visible = [FulcrumNative]::IsWindowVisible($h)
                })
            }
            return $true
        }
        [void][FulcrumNative]::EnumWindows($callback, [IntPtr]::Zero)
        $pump = 'unknown'
        try {
            $result = [UIntPtr]::Zero
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $sent = [FulcrumNative]::SendMessageTimeout($hwnd, 0x0000,
                [IntPtr]::Zero, [IntPtr]::Zero, 0x0002, 3000, [ref]$result)
            $pump = if ($sent -eq [IntPtr]::Zero) {
                'WM_NULL timed out after 3s - main window not pumping'
            } else { "WM_NULL answered in $($watch.ElapsedMilliseconds) ms" }
        } catch { $pump = "probe failed: $_" }
        [ordered]@{ survivors = @($survivors); mainHwndPump = $pump } |
            ConvertTo-Json -Depth 5 |
            Set-Content -LiteralPath (Join-Path $output 'quit-survivors.json') -Encoding utf8
        throw 'Fulcrum did not terminate after QuitApplication'
    }
    if ($process.ExitCode -ne 0) {
        throw "Fulcrum quit with code $($process.ExitCode)"
    }
    Write-Output 'e2e: quit exited cleanly; relaunching for lease reuse'
    $process.Dispose()
    $process = Start-Process -FilePath $executable.FullName -PassThru `
        -WorkingDirectory $repo `
        -RedirectStandardOutput (Join-Path $output 'relaunch.stdout.log') `
        -RedirectStandardError (Join-Path $output 'relaunch.stderr.log')
    $restarted = Wait-Until 'restarted Fulcrum launcher' {
        $condition = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $process.Id)
        $desktop.FindFirst([System.Windows.Automation.TreeScope]::Children, $condition)
    }
    [void](Wait-Until 'restarted query field' { Find-ById $restarted 'QueryBox' })
    $restartedStatus = Assert-FirstShow $restarted 'restarted'

    # The previous process wrote zero via the real NumberBox. Hide a
    # nonempty query and immediately summon without waiting for a timeout.
    $restartHwnd = [IntPtr]::new([int64]$restarted.Current.NativeWindowHandle)
    $summon = if ($restartedStatus.Current.Name -match 'Ctrl\+Alt\+Space') { '^% ' } else { '% ' }
    $restartQuery = Find-ById $restarted 'QueryBox'
    $restartQuery.SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait('17*17')
    [void](Wait-Until 'nonempty session before immediate reset' {
        Find-ByNameFragment (Find-ById $restarted 'ResultsList') '289'
    })
    [System.Windows.Forms.SendKeys]::SendWait($summon)
    [void](Wait-Until 'hotkey hides without clearing by Escape' {
        -not [FulcrumNative]::IsWindowVisible($restartHwnd)
    })
    [System.Windows.Forms.SendKeys]::SendWait($summon)
    [void](Wait-Until 'persisted zero returns immediately to root' {
        [FulcrumNative]::GetForegroundWindow() -eq $restartHwnd -and
            $restartQuery.Current.HasKeyboardFocus -and
            $restartQuery.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq '' -and
            -not (Find-ByNameFragment (Find-ById $restarted 'ResultsList') '289')
    } -TimeoutSeconds 10)
    Write-Output 'e2e: persisted 180, 1 and 0 seconds; immediate root reset after restart passed'

    # Simulate the Windows Installer Restart Manager close-app handshake
    # against an actually packaged resident process, with the launcher
    # already hidden. QUERY must not kill the app; ENDSESSION must do so
    # gracefully and free the lease (the behavior missing in #148).
    if ($restartHwnd -eq [IntPtr]::Zero -or -not [FulcrumNative]::PostMessage(
        $restartHwnd, [uint32]0x0010, [IntPtr]::Zero, [IntPtr]::Zero)) {
        throw 'could not close transient launcher panel'
    }
    [void](Wait-Until 'launcher hidden before Restart Manager request' {
        if (-not [FulcrumNative]::IsWindowVisible($restartHwnd)) { return $true }
        return $false
    })
    # Non-shell starts previously vanished after about one minute (#196).
    # Keep the packaged process hidden through that window, then require a
    # global summon, fresh RPC result and actual clipboard event (#213).
    if ($process.WaitForExit(65000)) {
        throw "direct relaunch silently exited with code $($process.ExitCode)"
    }
    [System.Windows.Forms.SendKeys]::SendWait($summon)
    [void](Wait-Until 'direct relaunch still responds to hotkey' {
        [FulcrumNative]::GetForegroundWindow() -eq $restartHwnd
    } -TimeoutSeconds 15)
    $restartQuery = Find-ById $restarted 'QueryBox'
    $restartQuery.SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait('^a')
    [System.Windows.Forms.SendKeys]::SendWait('13*13')
    [void](Wait-Until 'live backend after direct relaunch' {
        Find-ByNameFragment (Find-ById $restarted 'ResultsList') '169'
    })
    Set-Clipboard -Value ''
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    [void](Wait-Until 'RVT1 clipboard event after direct relaunch' {
        $text = Get-Clipboard -Raw -ErrorAction SilentlyContinue
        $text -and $text.TrimEnd() -eq '169' -and -not [FulcrumNative]::IsWindowVisible($restartHwnd)
    })
    # WM_QUERYENDSESSION=0x11, WM_ENDSESSION=0x16,
    # ENDSESSION_CLOSEAPP=1. No other test process is targeted.
    $approved = [FulcrumNative]::SendMessage(
        $restartHwnd, [uint32]0x0011, [IntPtr]::Zero, [IntPtr]::new(1))
    if ($approved -ne [IntPtr]::new(1) -or $process.HasExited) {
        throw 'Restart Manager shutdown query was rejected or caused premature exit'
    }
    if (-not [FulcrumNative]::PostMessage(
        $restartHwnd, [uint32]0x0016, [IntPtr]::new(1), [IntPtr]::new(1))) {
        throw 'could not send Restart Manager shutdown confirmation'
    }
    if (-not $process.WaitForExit(30000)) {
        throw 'Fulcrum ignored Restart Manager close-app shutdown'
    }
    if ($process.ExitCode -ne 0) {
        throw "Restart Manager shutdown exited with code $($process.ExitCode)"
    }

    if ((Get-Content -LiteralPath (Join-Path $data 'v3-hit') -Raw) -ne 'V3') {
        throw 'No resident V3 candidate during WinUI acceptance'
    }
    $samples = Get-Content (Join-Path $data 'navigation.tsv')
    $hits = @($samples | Where-Object { $_ -match '^load\t\d+\t0\t0\t\d+\tcache\t' })
    if ($hits.Count -lt 10) { throw "Missing cached navigation evidence ($($hits.Count) loads)" }
    $samples | ForEach-Object { Write-Output "file-nav $_" }
    Write-Output 'e2e: WinUI query returned a resident V3 candidate'
    [ordered]@{
        platform = 'windows'
        artifact = $executable.FullName
        vsCodeExistingWindow = $codeVerified
        coldFindFooter = $findProgress
        firstQuery = 'find main.c'
        firstQueryTotalMs = $coldElapsed
        firstQueryTypingMs = $coldTyping
        firstQueryFeedbackMs = $coldFeedback
        firstQueryHitMs = $coldFirst
        firstQueryCompleteMs = $coldAll
        firstQueryExpectedPaths = $coldRoots.Count
        exactFilenamePageTwo = 'peer-copy-64'
        multiVolumeFilenameMatches = [bool]$secondSourceDir
        warmFileRoot = $warmRoot
        homeFileRoot = [System.IO.Path]::GetPathRoot($fixtureDir)
        screenCount = $screenCount
        actions = @('blur:external-focus','escape:external','hotkey:same-window-resume','escape:actions-query-hide','settings:persist-180-1-0','session:timed-root','session:immediate-root','set:QueryBox=12*12','typed-find:Downloads-file','find:65-identical-names','find:321-page-home-end','open-file:foreground-and-repeat','frame:steady-height','press:Enter','about:while-launcher-hidden','about:close-and-reopen','settings:six-native-tabs-and-workflow-editor','settings:commands-editor','command:tile-and-clear','settings:local-login-registry-roundtrip','launch:background-secondary','launch:secondary','quit:acceptance-tray-path','launch:again','resident:65s-hotkey-and-clipboard','msi-rm:query-and-end-session')
        assertions = @('no blank startup XAML frame','packaged WinUI window activated','QueryBox exposed through UI Automation','query crossed RVT1 into the embedded backend','native result list contains 144','original find query retained at 257 of 321 and across 10 endpoint round trips','typed find returns a real Downloads file row from the packaged Windows host','native file open and repeated activation bring the associated application to the foreground','window frame does not change height between calculator and file search','run-action emitted 144 to the native clipboard','tray About is a visible independent versioned window even while the launcher remains hidden','About can close and reopen without exiting the resident app','six native Settings destinations and visible Commands editor','independent update window centers on open and reopen, long errors scroll above visible actions, Close hides without quitting','native Start at login toggles HKCU Run and restores its prior value','login startup does not summon resident launcher','secondary exited without a phantom process','secondary summons primary','QuitApplication terminated primary normally','relaunch obtained same lease and painted the ready window','Restart Manager shutdown closes the hidden resident process normally')
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $output 'interaction-trace.json') -Encoding utf8
} finally {
    foreach ($fixture in $coldRoots) {
        Remove-Item -LiteralPath (Join-Path $fixture 'main.c') -Force -ErrorAction SilentlyContinue
        [void][IO.Directory]::Delete($fixture, $false)
    }
    if ($editor -and -not $editor.HasExited) {
        [void]$editor.CloseMainWindow()
        [void]$editor.WaitForExit(10000)
    }
    if ($ownClasses) {
        Remove-Item -LiteralPath $assoc,$handler -Recurse -Force -ErrorAction SilentlyContinue
        if ($codeDoc) { Remove-Item -LiteralPath $codeDoc -ErrorAction SilentlyContinue }
    }
    $env:FULCRUM_DATA_DIR = $savedData
    $env:FULCRUM_INSTANCE_ID = $savedInstanceId
    $env:FULCRUM_ACCEPTANCE = $savedAcceptance
    $env:FULCRUM_V3_EVIDENCE = $savedV3
    if ($process -and -not $process.HasExited) {
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        $process.WaitForExit()
    }
    if ($process) { $process.Dispose() }
}
