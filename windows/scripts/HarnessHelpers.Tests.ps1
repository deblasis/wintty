#requires -Version 7
<#
    Tests for lib/harness-ui.ps1, lib/harness-results.ps1 and
    lib/seam-geometry.ps1, plus the AST guard that migrated harnesses keep
    calling the shared helpers instead of growing local copies again.

    Plain asserts, no Pester, run directly (exit 0 green, 1 red):

        pwsh -NoProfile -File windows/scripts/HarnessHelpers.Tests.ps1

    No Wintty is launched and no desktop is required: the UIA cases use
    stand-in roots, the shot cases stop at hwnd 0, and Add-Result writes into
    the test's own $script:Results list.
#>
param(
    # The fuzz suite passes this to every manifest harness; these unit tests
    # launch nothing and ignore it.
    [string]$ExePath = ''
)
$ErrorActionPreference = 'Stop'

$script:fails = 0
function Assert-True($cond, $msg) {
    if (-not $cond) { $script:fails++; Write-Host "FAIL: $msg" -ForegroundColor Red }
    else { Write-Host "ok: $msg" }
}

function Assert-Throws([scriptblock]$Body, [string]$Pattern, [string]$msg) {
    $threw = $false
    try { & $Body | Out-Null }
    catch {
        $threw = $true
        if ($Pattern -and $_.Exception.Message -notlike $Pattern) {
            $script:fails++
            Write-Host "FAIL: $msg (message was '$($_.Exception.Message)')" -ForegroundColor Red
            return
        }
    }
    if (-not $threw) { $script:fails++; Write-Host "FAIL: $msg (did not throw)" -ForegroundColor Red }
    else { Write-Host "ok: $msg" }
}

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
. (Join-Path $PSScriptRoot 'lib/seam-client.ps1')
. (Join-Path $PSScriptRoot 'lib/harness-ui.ps1')
. (Join-Path $PSScriptRoot 'lib/harness-results.ps1')
. (Join-Path $PSScriptRoot 'lib/seam-geometry.ps1')

# The floor and wrap-signature constants the two pane harnesses define at
# script scope; lib/seam-geometry.ps1 reads them from its caller's scope.
$MinCols = 2
$MinRows = 2
$WrapRunLimit = 10

# ---- exports -----------------------------------------------------------------

$expectedUi = @(
    'Get-UiaRoot', 'Find-Name', 'Find-ById', 'Wait-Name', 'Wait-UiaById',
    'Get-ListItemAncestor', 'Invoke-El', 'ConvertTo-ShotSlug', 'Get-ShotHwnd64', 'Shot', 'Shot-Pid',
    'Save-Shot', 'Get-WindowShot', 'Format-Rgb', 'Format-RgbCsv',
    'Invoke-Chord', 'Open-Palette', 'Set-PaletteFilter', 'Invoke-PaletteRow', 'Invoke-PaletteCommand',
    'Get-WinUiWindows', 'Find-NameOnPid',
    'Select-Nav', 'Wait-SettingsWindow', 'New-WindowCapture', 'Get-WindowCapturePath', 'Get-WindowCaptureRect'
)
$expectedResults = @('Add-Result', 'Get-ScenarioFailureClass', 'Invoke-ResultScenario', 'Invoke-SeamScenario')
$expectedGeometry = @(
    'Read-Size', 'Read-Screen', 'Get-Settled', 'Format-Pane', 'Format-Screen',
    'Test-Pane', 'Count-OneCharRun', 'Test-OneCharWrap', 'Test-Newborn', 'Wait-PaneOutput'
)
foreach ($name in @($expectedUi + $expectedResults + $expectedGeometry)) {
    Assert-True ([bool](Get-Command $name -CommandType Function -ErrorAction SilentlyContinue)) "shared helper exports $name"
}

# ---- pure formatting ---------------------------------------------------------

Assert-True ((ConvertTo-ShotSlug 'Inspector — Wintty') -eq 'Inspector-Wintty') 'shot slug folds punctuation and spaces to single hyphens'
Assert-True ((ConvertTo-ShotSlug 'Tab_1: Close?') -eq 'Tab-1-Close') 'shot slug trims the trailing hyphen'
Assert-True ((ConvertTo-ShotSlug '') -eq 'untitled') 'empty shot title becomes untitled'
Assert-True ((ConvertTo-ShotSlug '   ---') -eq 'untitled') 'punctuation-only shot title becomes untitled'
Assert-True ((ConvertTo-ShotSlug '123') -eq '123') 'digits survive the shot slug'
Assert-True ((Format-Rgb ([pscustomobject]@{ R = 18; G = 52; B = 86 })) -eq '#123456') 'Format-Rgb formats an R/G/B object as hex'
Assert-True ((Format-Rgb @(18, 52, 86)) -eq '#123456') 'Format-Rgb formats an R/G/B array as hex'
Assert-True ((Format-RgbCsv ([pscustomobject]@{ R = 18; G = 52; B = 86 })) -eq '18,52,86') 'Format-RgbCsv formats an R/G/B object as decimals'

# ---- pane geometry -----------------------------------------------------------

$sizeOk = [pscustomobject]@{
    live = $true; scale = 1.0
    spawnCols = 80; spawnRows = 24; spawnWidthPx = 800; spawnHeightPx = 480
    cols = 80; rows = 24; widthPx = 800; heightPx = 480
    cellWidthPx = 10; cellHeightPx = 20
}
Assert-True ((Format-Pane $sizeOk) -eq 'pty 80x24 (800x480 px), pane 80x24 (800x480 px)') 'Format-Pane reads the spawn and settled size'
Assert-True ((Format-Screen "one`n`ntwo`nthree") -eq 'one | two | three') 'Format-Screen drops blank lines and joins with pipes'
Assert-True ((Count-OneCharRun "ab`nx`ny`nz`ncd") -eq 3) 'Count-OneCharRun counts the longest run of one-character lines'
Assert-True ($null -eq (Test-OneCharWrap 'wrap' ((1..9 | ForEach-Object { 'x' }) -join "`n") 80)) 'Test-OneCharWrap passes a run below the wrap limit'
Assert-True ($null -ne (Test-OneCharWrap 'wrap' ((1..10 | ForEach-Object { 'x' }) -join "`n") 80)) 'Test-OneCharWrap flags the wrap signature at the limit'
Assert-True ($null -eq (Test-OneCharWrap 'wrap' ((1..10 | ForEach-Object { 'x' }) -join "`n") 1)) 'Test-OneCharWrap ignores cols <= 1 (a floor finding)'

Assert-True ($null -eq (Test-Pane 'exact' $sizeOk)) 'Test-Pane passes an exact spawn and settled size'
$sizeNear = $sizeOk.PSObject.Copy()
$sizeNear.spawnWidthPx = 804
Assert-True ($null -ne (Test-Pane 'near' $sizeNear)) 'Test-Pane default requires exact pixels (the resume rule)'
Assert-True ($null -eq (Test-Pane 'near' $sizeNear -AllowCellSlack)) 'Test-Pane -AllowCellSlack tolerates a sub-cell pixel delta (the birth rule)'
$sizeFar = $sizeOk.PSObject.Copy()
$sizeFar.spawnWidthPx = 810
Assert-True ($null -ne (Test-Pane 'far' $sizeFar -AllowCellSlack)) 'Test-Pane -AllowCellSlack still rejects a delta of a full cell'
$sizeGrid = $sizeOk.PSObject.Copy()
$sizeGrid.spawnCols = 79
Assert-True ($null -ne (Test-Pane 'grid' $sizeGrid -AllowCellSlack)) 'Test-Pane still requires the exact grid with -AllowCellSlack'

Assert-True (@(Test-Newborn 'exact' $sizeOk 'hello').Count -eq 0) 'Test-Newborn passes a healthy pane'
Assert-True (@(Test-Newborn 'near' $sizeNear 'hello').Count -eq 1) 'Test-Newborn default keeps Test-Pane exact'
Assert-True (@(Test-Newborn 'near' $sizeNear 'hello' -AllowCellSlack).Count -eq 0) 'Test-Newborn -AllowCellSlack carries the birth pixel tolerance'
$sizeResized = $sizeOk.PSObject.Copy()
$sizeResized.spawnCols = 2
$sizeResized.spawnRows = 2
Assert-True (@(Test-Newborn 'resized' $sizeResized 'hi').Count -eq 1) 'Test-Newborn default flags a pane resized after birth'
Assert-True (@(Test-Newborn 'resized' $sizeResized 'hi' -PaneWasResizedAfterBirth).Count -eq 0) 'Test-Newborn -PaneWasResizedAfterBirth skips the equality for a resized split leaf'
$sizeSmall = $sizeOk.PSObject.Copy()
$sizeSmall.spawnCols = 1; $sizeSmall.spawnRows = 1; $sizeSmall.cols = 1; $sizeSmall.rows = 1
$floorFails = @(Test-Newborn 'floor' $sizeSmall 'hello')
Assert-True ($floorFails.Count -eq 2 -and @($floorFails | Where-Object { $_ -match 'I-1' }).Count -eq 2) 'Test-Newborn flags the settled and creation floor separately'
$wrapFails = @(Test-Newborn 'wraptest' $sizeOk ((1..10 | ForEach-Object { 'x' }) -join "`n"))
Assert-True ($wrapFails.Count -eq 1 -and $wrapFails[0] -match 'I-3') 'Test-Newborn flags the one-char wrap signature'

& {
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        return [pscustomobject]@{ live = $false; scale = 1.0 }
    }
    $r = Read-Size @{ Hwnd64 = 0 } 0
    Assert-True ($r.live -eq $false) 'Read-Size reads surface-size through Invoke-SeamCommand'
}
& {
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        return [pscustomobject]@{ live = $false }
    }
    Assert-Throws { Read-Size @{ Hwnd64 = 0 } 0 } "*HARNESS: the seam no longer reports 'scale'*" 'Read-Size refuses a reply missing a field it pins'
}
& {
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        return [pscustomobject]@{ text = 'hello MARKER world' }
    }
    $screen = Read-Screen @{ Hwnd64 = 0 } 0 -1
    Assert-True ($screen.text -match 'MARKER') 'Read-Screen reads screen-text through Invoke-SeamCommand'
    $waited = Wait-PaneOutput @{ Hwnd64 = 0 } 0 -1 'MARKER' 2
    Assert-True ($null -ne $waited -and $waited.text -match 'MARKER') 'Wait-PaneOutput returns the screen once the marker is present'
}
& {
    $script:sizeReads = 0
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        $script:sizeReads++
        return [pscustomobject]@{
            live = $true; scale = 1.0
            spawnCols = 80; spawnRows = 24; spawnWidthPx = 800; spawnHeightPx = 480
            cols = 80; rows = 24; widthPx = 800; heightPx = 480
            cellWidthPx = 10; cellHeightPx = 20
        }
    }
    $settled = Get-Settled @{ Hwnd64 = 0 } 0 5
    Assert-True ($null -ne $settled -and $script:sizeReads -ge 2) 'Get-Settled reads until two reads agree'
}

# ---- UIA lookup --------------------------------------------------------------

function New-FakeUiaRoot([string]$NameValue, [string]$IdValue) {
    $valuePattern = [pscustomobject]@{ Value = $null }
    $valuePattern | Add-Member -MemberType ScriptMethod -Name SetValue -Value { param($text) $this.Value = $text }
    $match = [pscustomobject]@{ Found = $true; Pattern = $valuePattern }
    $match | Add-Member -MemberType ScriptMethod -Name GetCurrentPattern -Value { param($pattern) $this.Pattern }
    $root = [pscustomobject]@{
        Match = $match
        NameValue = $NameValue
        IdValue = $IdValue
        Calls = [System.Collections.Generic.List[object]]::new()
    }
    $root | Add-Member -MemberType ScriptMethod -Name FindFirst -Value {
        param($scope, $cond)
        $this.Calls.Add([pscustomobject]@{
            Scope = $scope
            Property = $cond.Property.ProgrammaticName
            Value = $cond.Value
        })
        if ($cond.Property.ProgrammaticName -eq 'AutomationElementIdentifiers.NameProperty' -and
            $cond.Value -eq $this.NameValue) { return $this.Match }
        if ($cond.Property.ProgrammaticName -eq 'AutomationElementIdentifiers.AutomationIdProperty' -and
            $cond.Value -eq $this.IdValue) { return $this.Match }
        return $null
    }
    return $root
}

$root = New-FakeUiaRoot 'Search settings' 'SearchBox'
$found = Find-Name $root 'Search settings'
Assert-True ($null -ne $found -and $found.Found) 'Find-Name returns the matching element'
$call = $root.Calls[0]
Assert-True ($call.Scope -eq [System.Windows.Automation.TreeScope]::Descendants) 'Find-Name searches descendants'
Assert-True ($call.Property -eq 'AutomationElementIdentifiers.NameProperty') 'Find-Name conditions on NameProperty'
Assert-True ($call.Value -eq 'Search settings') 'Find-Name passes the wanted name'
Assert-True ($null -eq (Find-Name $root 'something else')) 'Find-Name returns null on no match'
Assert-True ($null -eq (Find-Name $null 'anything')) 'Find-Name returns null for a null root'

$byIdRoot = New-FakeUiaRoot 'ignored' 'PaneToggleButton'
$byId = Find-ById $byIdRoot 'PaneToggleButton'
Assert-True ($null -ne $byId -and $byId.Found) 'Find-ById returns the matching element'
Assert-True ($byIdRoot.Calls[0].Property -eq 'AutomationElementIdentifiers.AutomationIdProperty') 'Find-ById conditions on AutomationIdProperty'
Assert-True ($null -eq (Find-ById $byIdRoot 'other')) 'Find-ById returns null on no match'
Assert-True ($null -eq (Find-ById $null 'PaneToggleButton')) 'Find-ById returns null for a null root'

Assert-True ($null -eq (Get-UiaRoot 0 -Quiet)) 'Get-UiaRoot -Quiet turns an invalid hwnd into null'
Assert-Throws { Get-UiaRoot 0 } '*hwnd*' 'Get-UiaRoot without -Quiet still reports an invalid hwnd'

$item = [pscustomobject]@{
    Current = [pscustomobject]@{
        ControlType = [pscustomobject]@{ ProgrammaticName = 'ControlType.ListItem' }
    }
}
Assert-True ([object]::ReferenceEquals((Get-ListItemAncestor $item), $item)) 'Get-ListItemAncestor returns a ListItem itself'

# Select-Nav selects the named Settings nav item and refuses a missing one.
Assert-Throws { Select-Nav (New-FakeUiaRoot 'none' 'x') 'Absent' } "*HARVEST_MISS: nav 'Absent'*" 'Select-Nav reports a missing nav item'
$script:navSelected = $false
$navPat = [pscustomobject]@{}
$navPat | Add-Member -MemberType ScriptMethod -Name Select -Value { $script:navSelected = $true }
$navEl = [pscustomobject]@{}
$navEl | Add-Member -MemberType ScriptMethod -Name GetCurrentPattern -Value { param($p) $navPat }
$navRoot = [pscustomobject]@{ Match = $navEl }
$navRoot | Add-Member -MemberType ScriptMethod -Name FindFirst -Value {
    param($scope, $cond)
    if ($cond.Value -eq 'Appearance') { return $this.Match }
    return $null
}
$navOut = (Select-Nav $navRoot 'Appearance' 6>&1) | Out-String
Assert-True ($script:navSelected -and $navOut -match 'select Appearance') 'Select-Nav selects the named nav item and logs it'

# Wait-SettingsWindow walks Get-WinUiWindows for the window beside the main hwnd.
& {
    function Get-WinUiWindows([uint32]$ProcId) {
        @(
            [pscustomobject]@{ Hwnd64 = 10; Title = 'Wintty' },
            [pscustomobject]@{ Hwnd64 = 11; Title = 'Settings' }
        )
    }
    $settingsWin = Wait-SettingsWindow 42 10
    Assert-True ($null -ne $settingsWin -and $settingsWin.Hwnd64 -eq 11) 'Wait-SettingsWindow picks the Settings window beside the main hwnd'
}

# New-WindowCapture's miss wording is the caller's default or an override.
Assert-Throws { New-WindowCapture 0 ([uint32]1) 'probe' -ProbeClass 'Unused' } "*HARNESS: degenerate window rect for 'probe'*" 'New-WindowCapture reports a missing rect with the label'
Assert-Throws { New-WindowCapture 0 ([uint32]1) 'probe' -ProbeClass 'Unused' -MissMessage 'HARVEST_MISS: degenerate window rect' } '*HARVEST_MISS: degenerate window rect*' 'New-WindowCapture -MissMessage carries the caller wording'

# The probe loop and the occlusion override, with no screen: a stub probe
# class answers the owner of each probed point and the rect comes from a
# shadowed Get-WindowCaptureRect. A foreign owner throws inside the probe
# grid, before anything is copied from the screen. The override RETURNS its
# message, as tab-tag-ink.ps1's does: the capture's own throw is the one
# statement that stops it, so the thrown text is asserted, not only that the
# override ran or in what order it received its arguments.
Add-Type -TypeDefinition @'
public static class CaptureProbeStub {
    public static uint PidAt(int x, int y) { return (x == 110 && y == 90) ? 999u : 1u; }
}
'@
& {
    function Get-WindowCaptureRect([long]$Hwnd64) {
        return [pscustomobject]@{ L = 10; T = 10; W = 600; Hh = 480 }
    }
    $script:captureOverrideArgs = $null
    Assert-Throws {
        New-WindowCapture 5 ([uint32]1) 'strip' -ProbeClass 'CaptureProbeStub' -OcclusionMessage {
            param($Label, $Px, $Py, $Owner, $ProcId)
            $script:captureOverrideArgs = @($Label, $Px, $Py, $Owner, $ProcId)
            "OCCLUDED-STUB: $Px,$Py pid $Owner"
        }
    } 'OCCLUDED-STUB: 110,90 pid 999' 'New-WindowCapture throws the message the override returns'
    Assert-True (($script:captureOverrideArgs -join ',') -eq 'strip,110,90,999,1') ("New-WindowCapture passes the override (Label, Px, Py, Owner, ProcId) in that order: " + ($script:captureOverrideArgs -join ','))
    Assert-Throws { New-WindowCapture 5 ([uint32]1) 'strip' -ProbeClass 'CaptureProbeStub' } "*HARNESS: at 'strip' the point 110,90 inside the window belongs to pid 999, not to the app under test (pid 1)*" 'New-WindowCapture uses the switcher wording when no override is passed'
}

$script:invokePattern = [pscustomobject]@{ Invoked = $false }
$script:invokePattern | Add-Member -MemberType ScriptMethod -Name Invoke -Value { $this.Invoked = $true }
$el = [pscustomobject]@{ Pattern = $script:invokePattern }
$el | Add-Member -MemberType ScriptMethod -Name GetCurrentPattern -Value { param($p) $this.Pattern }
$invokeOut = (Invoke-El $el 'the button' -SettleMs 0 6>&1) | Out-String
Assert-True $script:invokePattern.Invoked 'Invoke-El invokes through InvokePattern'
Assert-True ($invokeOut -match 'invoke the button') 'Invoke-El prints the invoked name'
Assert-Throws { Invoke-El $null 'missing control' } '*HARVEST_MISS: no UIA element for missing control*' 'Invoke-El throws on a missing element'

# Wait-UiaById keeps asking until the id appears, or answers null at the deadline.
& {
    $script:waitCalls = 0
    function Get-UiaRoot([int64]$Hwnd64, [switch]$Quiet) {
        $script:waitCalls++
        $root = New-FakeUiaRoot 'ignored' 'NavView'
        if ($script:waitCalls -lt 2) { return (New-FakeUiaRoot 'ignored' 'nothing') }
        return $root
    }
    $hit = Wait-UiaById 1 'NavView' 2000
    Assert-True ($null -ne $hit -and $hit.Found -and $script:waitCalls -ge 2) 'Wait-UiaById retries until the AutomationId appears'
    $miss = Wait-UiaById 1 'Absent' 250
    Assert-True ($null -eq $miss) 'Wait-UiaById answers null at the deadline'
}

# ---- screenshots (null-rect branches) ---------------------------------------

$OutDir = Join-Path ([System.IO.Path]::GetTempPath()) ('harness-helpers-' + [guid]::NewGuid().ToString('N'))

# The capture save path follows -Flat; the capture itself needs a screen, so
# the path choice is a function of its own.
Assert-True ((Get-WindowCapturePath 'shot') -eq (Join-Path $OutDir 'shots\shot.png')) 'Get-WindowCapturePath saves under shots/ by default'
Assert-True ((Get-WindowCapturePath 'shot' -Flat) -eq (Join-Path $OutDir 'shot.png')) 'Get-WindowCapturePath -Flat saves directly under the out dir'
Assert-True ($null -eq (Shot 0 'missing-rect')) 'Shot returns silently for a missing rect'
Assert-True ($null -eq (Shot ([pscustomobject]@{ Hwnd64 = 0 }) 'missing-rect')) 'Shot accepts a pscustomobject seam session target'
# Start-SeamSession returns a Hashtable, so a session target has Hwnd64 as a
# key rather than a PSObject property. Pass the real shape.
$seamSession = @{
    Hwnd64 = [int64]0
    Proc = [pscustomobject]@{ HasExited = $false; ExitCode = 0 }
}
Assert-True ($null -eq (Shot $seamSession 'missing-rect-hashtable')) 'Shot accepts the hashtable seam session Start-SeamSession returns'
Assert-Throws { Shot $seamSession 'missing-rect-hashtable' -ThrowOnMiss } '*HARVEST_MISS: degenerate rect for missing-rect-hashtable*' 'Shot -ThrowOnMiss reports the missing rect for a hashtable session instead of a cast error'
Assert-Throws { Shot 0 'missing-rect' -ThrowOnMiss } '*HARVEST_MISS: degenerate rect for missing-rect*' 'Shot -ThrowOnMiss reports a missing rect'

# Save-Shot takes an already-captured bitmap or an hwnd, and picks its folder
# and log line from the switches the migrated harnesses used.
$bmp = [System.Drawing.Bitmap]::new(4, 3)
try {
    $shotObject = [pscustomobject]@{ Bmp = $bmp }
    $savedPath = Save-Shot $shotObject 'shot-object' -PassThru
    Assert-True ($savedPath -eq (Join-Path $OutDir 'shots\shot-object.png') -and (Test-Path -LiteralPath $savedPath)) 'Save-Shot saves a shot object under shots/'
    $flatPath = Save-Shot $shotObject 'shot-flat' -Flat -PassThru
    Assert-True ($flatPath -eq (Join-Path $OutDir 'shot-flat.png') -and (Test-Path -LiteralPath $flatPath)) 'Save-Shot -Flat saves directly under the out dir'
    $hashtableShot = @{ Bmp = $bmp }
    $hashtableSavedPath = Save-Shot $hashtableShot 'hashtable-shot' -Flat -PassThru
    Assert-True ($hashtableSavedPath -eq (Join-Path $OutDir 'hashtable-shot.png') -and (Test-Path -LiteralPath $hashtableSavedPath)) 'Save-Shot accepts a hashtable shot object carrying Bmp'
}
finally { $bmp.Dispose() }
Assert-True ($null -eq (Save-Shot $null 'nothing')) 'Save-Shot ignores a null target'
Assert-True ($null -eq (Save-Shot 0 'missing-rect')) 'Save-Shot returns silently for a missing rect'
Assert-True ($null -eq (Save-Shot ([pscustomobject]@{ Hwnd64 = 0 }) 'missing-rect')) 'Save-Shot accepts a pscustomobject seam session target'
Assert-True ($null -eq (Save-Shot $seamSession 'missing-rect-hashtable')) 'Save-Shot accepts the hashtable seam session target'
Assert-Throws { Save-Shot 0 'missing-rect' -ThrowOnMiss } '*HARVEST_MISS: degenerate rect for missing-rect*' 'Save-Shot -ThrowOnMiss reports a missing rect'
Assert-Throws { Save-Shot $seamSession 'missing-rect-hashtable' -ThrowOnMiss } '*HARVEST_MISS: degenerate rect for missing-rect-hashtable*' 'Save-Shot -ThrowOnMiss reports the missing rect for a hashtable session instead of a cast error'
Assert-Throws { Get-WindowShot 0 } '*HARVEST_MISS: degenerate window rect*' 'Get-WindowShot reports a missing rect'
Assert-Throws { Get-WindowShot 0 -MissMessage 'HARVEST_MISS: the window has no usable rect' } '*the window has no usable rect*' 'Get-WindowShot takes the miss message the caller used'

# ---- desktop enumerators -----------------------------------------------------

$winProbe = @(Get-WinUiWindows ([uint32]0))
Assert-True ($winProbe.Count -eq 0) 'Get-WinUiWindows reads the calling desktop for pid 0 without error'
Assert-True ($null -eq (Find-NameOnPid 0 'no-such-control')) 'Find-NameOnPid returns null when no window owns the pid'

# Shot-Pid must dispatch to the enumerator the scope names. Stub both so a
# change that widens Current to every desktop fails on the observed call.
& {
    $script:scopeCalls = [System.Collections.Generic.List[string]]::new()
    $script:shotNames = [System.Collections.Generic.List[string]]::new()
    function Get-WinUiWindows([uint32]$ProcId) {
        $script:scopeCalls.Add('current')
        return @([pscustomobject]@{ Hwnd64 = 0; Title = 'current-window'; Area = 1 })
    }
    function Get-SeamWinUiWindows([uint32]$ProcId) {
        $script:scopeCalls.Add('all')
        return @([pscustomobject]@{ Hwnd64 = 0; Title = 'all-window'; Area = 1 })
    }
    function Shot($Target, [string]$Name, [switch]$ThrowOnMiss, [switch]$LogTitle) {
        $script:shotNames.Add($Name)
    }
    Shot-Pid 1 'p' -DesktopScope Current
    Assert-True ($script:scopeCalls[-1] -eq 'current' -and $script:shotNames[-1] -eq 'p-0-current-window') 'Shot-Pid -DesktopScope Current enumerates only the current desktop'
    $script:scopeCalls.Clear(); $script:shotNames.Clear()
    Shot-Pid 1 'p' -DesktopScope All
    Assert-True ($script:scopeCalls[-1] -eq 'all' -and $script:shotNames[-1] -eq 'p-0-all-window') 'Shot-Pid -DesktopScope All enumerates every desktop'
    $script:scopeCalls.Clear(); $script:shotNames.Clear()
    Shot-Pid 1 'p'
    Assert-True ($script:scopeCalls[-1] -eq 'all' -and $script:shotNames[-1] -eq 'p-0-all-window') 'Shot-Pid defaults to All desktops'
}

# ---- seam chords and the palette -------------------------------------------

# The seam stub lives inside each child scope on purpose: a file-scope
# Invoke-SeamCommand here would shadow the one lib/seam-client.ps1 defines,
# which the suite's own duplicate-scope check refuses.
$script:seamCalls = [System.Collections.Generic.List[object]]::new()
$script:chordDispatched = $true
# The stub is defined in the child scope that runs $Body. A helper that
# defined it would keep it local to itself, so New-SeamStubScope spells it
# out here and each & { } palette block below spells it out first thing.
function New-SeamStubScope([scriptblock]$Body) {
    & {
        function Invoke-SeamCommand($Session, [hashtable]$Command) {
            $script:seamCalls.Add($Command)
            if ($Command.op -eq 'chord') { return [pscustomobject]@{ focus = 'frame'; dispatched = [bool]$script:chordDispatched } }
            return [pscustomobject]@{ focus = 'frame' }
        }
        & $Body
    }
}
$session = [pscustomobject]@{ Hwnd64 = 0 }
$script:seamCalls.Clear()
New-SeamStubScope { Invoke-Chord $session 0x49 }
Assert-True ($script:seamCalls.Count -eq 2 -and $script:seamCalls[0].op -eq 'focus' -and $script:seamCalls[0].target -eq 'frame') 'Invoke-Chord focuses the frame first'
Assert-True ($script:seamCalls[1].op -eq 'chord' -and $script:seamCalls[1].key -eq 0x49 -and $script:seamCalls[1].ctrl -eq $true -and $script:seamCalls[1].shift -eq $true) 'Invoke-Chord sends Ctrl+Shift by default'
$script:seamCalls.Clear()
New-SeamStubScope { Invoke-Chord $session 0x54 -Plain }
Assert-True ($script:seamCalls[1].shift -eq $false) 'Invoke-Chord -Plain sends Ctrl alone'
$script:chordDispatched = $false
New-SeamStubScope { Assert-Throws { Invoke-Chord $session 0x49 } '*HARVEST_MISS: chord 0x49 was not dispatched*' 'Invoke-Chord throws when the chord is not dispatched' }
$script:chordDispatched = $true
$script:seamCalls.Clear()
& {
    # Call 1 is the SearchBox lookup; every later call is the row lookup.
    $script:paletteRootCalls = 0
    function Get-UiaRoot([int64]$Hwnd64, [switch]$Quiet) {
        $script:paletteRootCalls++
        if ($script:paletteRootCalls -eq 1) { return (New-FakeUiaRoot 'ignored' 'SearchBox') }
        return (New-FakeUiaRoot 'Toggle Inspector' 'SearchBox')
    }
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        $script:seamCalls.Add($Command)
        if ($Command.op -eq 'chord') { return [pscustomobject]@{ focus = 'frame'; dispatched = [bool]$script:chordDispatched } }
        return [pscustomobject]@{ focus = 'frame' }
    }
    $script:paletteInvoked = $false
    function Get-ListItemAncestor($El) { return $El }
    function Invoke-El($El, [string]$What, [int]$SettleMs = 400) { $script:paletteInvoked = $true }
    $out = (Invoke-PaletteCommand $session 1 'inspector' 'Toggle Inspector' 6>&1) | Out-String
    Assert-True $script:paletteInvoked 'Invoke-PaletteCommand invokes the matched row'
    Assert-True ($out -notmatch 'filter ') 'Invoke-PaletteCommand stays quiet unless -LogFilter is passed'
}
$script:seamCalls.Clear()
& {
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        $script:seamCalls.Add($Command)
        if ($Command.op -eq 'chord') { return [pscustomobject]@{ focus = 'frame'; dispatched = [bool]$script:chordDispatched } }
        return [pscustomobject]@{ focus = 'frame' }
    }
    $script:paletteRootCalls = 0
    function Get-UiaRoot([int64]$Hwnd64, [switch]$Quiet) {
        $script:paletteRootCalls++
        if ($script:paletteRootCalls -eq 1) { return (New-FakeUiaRoot 'ignored' 'SearchBox') }
        return (New-FakeUiaRoot 'Toggle Inspector' 'SearchBox')
    }
    $script:paletteInvoked = $false
    function Get-ListItemAncestor($El) { return $El }
    function Invoke-El($El, [string]$What, [int]$SettleMs = 400) { $script:paletteInvoked = $true }
    $out = (Invoke-PaletteCommand $session 1 'inspector' 'Toggle Inspector' -LogFilter 6>&1) | Out-String
    Assert-True ($script:paletteInvoked -and $out -match "filter 'inspector'") 'Invoke-PaletteCommand -LogFilter prints the filter line'
}
$script:chordDispatched = $false
New-SeamStubScope { Assert-Throws { Open-Palette $session } '*HARVEST_MISS: the palette chord was not dispatched*' 'Open-Palette reports an undispatched chord' }
$script:chordDispatched = $true
$script:seamCalls.Clear()
& {
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        $script:seamCalls.Add($Command)
        if ($Command.op -eq 'chord') { return [pscustomobject]@{ focus = 'frame'; dispatched = [bool]$script:chordDispatched } }
        return [pscustomobject]@{ focus = 'frame' }
    }
    function Get-UiaRoot([int64]$Hwnd64, [switch]$Quiet) { return (New-FakeUiaRoot 'ignored' 'nothing') }
    Assert-Throws { Invoke-PaletteCommand $session 1 'inspector' 'Toggle Inspector' } '*HARVEST_MISS: no SearchBox in the palette*' 'Invoke-PaletteCommand reports a missing SearchBox'
}
& {
    function Get-UiaRoot([int64]$Hwnd64, [switch]$Quiet) { return (New-FakeUiaRoot 'ignored' 'nothing') }
    Assert-Throws { Set-PaletteFilter 1 'inspector' } '*HARVEST_MISS: no SearchBox in the palette*' 'Set-PaletteFilter default miss wording matches the migrated harnesses'
    Assert-Throws { Set-PaletteFilter 1 'inspector' -MissingMessage 'HARVEST_MISS: no SearchBox in palette' } '*HARVEST_MISS: no SearchBox in palette*' 'Set-PaletteFilter -MissingMessage carries the settings harness wording'
}
$script:seamCalls.Clear()
& {
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        $script:seamCalls.Add($Command)
        if ($Command.op -eq 'chord') { return [pscustomobject]@{ focus = 'frame'; dispatched = [bool]$script:chordDispatched } }
        return [pscustomobject]@{ focus = 'frame' }
    }
    $script:paletteRootCalls = 0
    function Get-UiaRoot([int64]$Hwnd64, [switch]$Quiet) {
        $script:paletteRootCalls++
        if ($script:paletteRootCalls -eq 1) { return (New-FakeUiaRoot 'ignored' 'SearchBox') }
        return (New-FakeUiaRoot 'Other row' 'SearchBox')
    }
    Assert-Throws { Invoke-PaletteCommand $session 1 'inspector' 'Toggle Inspector' -RowTimeoutMs 200 -RowPollMs 20 -RowMiss 'row-miss-text' } '*row-miss-text*' 'Invoke-PaletteCommand -RowMiss carries the caller wording and gives up at the deadline'
}
$script:seamCalls.Clear()
& {
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        $script:seamCalls.Add($Command)
        if ($Command.op -eq 'chord') { return [pscustomobject]@{ focus = 'frame'; dispatched = [bool]$script:chordDispatched } }
        return [pscustomobject]@{ focus = 'frame' }
    }
    function Get-UiaRoot([int64]$Hwnd64, [switch]$Quiet) { return (New-FakeUiaRoot 'Other row' 'SearchBox') }
    Assert-Throws { Invoke-PaletteCommand $session 1 'inspector' 'Toggle Inspector' -RowTimeoutMs 200 -RowPollMs 20 } '*HARVEST_MISS: palette row*not found after filter*' 'Invoke-PaletteCommand reports a row that never appears'
}
$script:seamCalls.Clear()
& {
    function Invoke-SeamCommand($Session, [hashtable]$Command) {
        $script:seamCalls.Add($Command)
        if ($Command.op -eq 'chord') { return [pscustomobject]@{ focus = 'frame'; dispatched = [bool]$script:chordDispatched } }
        return [pscustomobject]@{ focus = 'frame' }
    }
    function Get-UiaRoot([int64]$Hwnd64, [switch]$Quiet) { return (New-FakeUiaRoot 'Search Scrollback' 'SearchBox') }
    $script:paletteInvoked = $false
    function Get-ListItemAncestor($El) { return $El }
    function Invoke-El($El, [string]$What, [int]$SettleMs = 400) { $script:paletteInvoked = $true }
    $out = (Invoke-PaletteRow 1 'search' 'Search Scrollback' 6>&1) | Out-String
    Assert-True ($script:paletteInvoked -and $out -match "filter 'search'") 'Invoke-PaletteRow filters, logs and invokes the row'
}

# ---- Add-Result --------------------------------------------------------------

$script:Results = [System.Collections.Generic.List[object]]::new()
$passOut = @(Add-Result 'case-pass' $true 'product' 'detail one' 6>&1) | Out-String
Assert-True ($script:Results.Count -eq 1) 'Add-Result appends one row'
$row = $script:Results[0]
Assert-True ($row.name -eq 'case-pass' -and $row.ok -eq $true -and $row.class -eq 'product' -and $row.detail -eq 'detail one') 'Add-Result stores name, ok, class and detail'
Assert-True ($passOut -match 'PASS case-pass detail one') 'Add-Result prints the PASS line'

$failOut = @(Add-Result 'case-fail' $false 'harness' 'broken setup' 6>&1) | Out-String
Assert-True ($script:Results.Count -eq 2) 'Add-Result appends the failing row too'
$row = $script:Results[1]
Assert-True ($row.ok -eq $false -and $row.class -eq 'harness') 'Add-Result stores the failing verdict'
Assert-True ($failOut -match 'FAIL case-fail \[harness\] broken setup') 'Add-Result prints the FAIL line'

Assert-True ((Get-ScenarioFailureClass 'PRODUCT_FAIL: text') -eq 'product') 'Get-ScenarioFailureClass classifies PRODUCT_* as product'
Assert-True ((Get-ScenarioFailureClass 'APP_EXIT: gone') -eq 'product') 'Get-ScenarioFailureClass classifies APP_EXIT* as product'
Assert-True ((Get-ScenarioFailureClass 'setup broke') -eq 'harness') 'Get-ScenarioFailureClass classifies other messages as harness'
Assert-True ((Get-ScenarioFailureClass "unknown op 'profiles' is missing" @("*unknown op 'profiles'*")) -eq 'harness') 'Get-ScenarioFailureClass lets a harness pattern override a product-looking message'

& {
    $script:Results = [System.Collections.Generic.List[object]]::new()
    $script:sessionObj = [pscustomobject]@{ Proc = [pscustomobject]@{ HasExited = $false; ExitCode = 0 } }
    Invoke-ResultScenario -Name 'row-pass' -Session { $script:sessionObj } -Body { 'row detail' }
    Assert-True ($script:Results.Count -eq 1 -and $script:Results[0].name -eq 'row-pass' -and $script:Results[0].ok -eq $true -and $script:Results[0].class -eq 'product' -and $script:Results[0].detail -eq 'row detail') 'Invoke-ResultScenario records a passing row with the body detail'
    Invoke-ResultScenario -Name 'row-harness' -Session { $script:sessionObj } -Body { throw 'setup broke' }
    Assert-True ($script:Results[1].ok -eq $false -and $script:Results[1].class -eq 'harness' -and $script:Results[1].detail -like 'setup broke*') 'Invoke-ResultScenario records an unclassified throw as harness'
    Invoke-ResultScenario -Name 'row-product' -Session { $script:sessionObj } -Body { throw 'PRODUCT_FAIL: wrong paint' }
    Assert-True ($script:Results[2].class -eq 'product' -and $script:Results[2].detail -like 'PRODUCT_FAIL: wrong paint*') 'Invoke-ResultScenario classifies PRODUCT_FAIL as product'
    Invoke-ResultScenario -Name 'row-pin-gap' -Session { $script:sessionObj } -Body { throw "unknown op 'profiles' is missing" } -HarnessPatterns @("*unknown op 'profiles'*")
    Assert-True ($script:Results[3].class -eq 'harness') 'Invoke-ResultScenario -HarnessPatterns keeps a pin-gap message in harness'
    $script:sessionObj.Proc.HasExited = $true; $script:sessionObj.Proc.ExitCode = 9
    $script:rowBodyRan = $false
    Invoke-ResultScenario -Name 'row-exited' -Session { $script:sessionObj } -Body { $script:rowBodyRan = $true; 'ignored' }
    Assert-True ($script:Results[4].ok -eq $false -and $script:Results[4].class -eq 'product' -and $script:Results[4].detail -like '*APP_EXIT*9*' -and -not $script:rowBodyRan) 'Invoke-ResultScenario skips the body after an app exit'
}

& {
    $script:ExePath = 'C:\fake\Wintty.exe'
    $script:Config = 'config text'
    $script:Scenarios = [System.Collections.Generic.List[object]]::new()
    $script:startCalls = [System.Collections.Generic.List[object]]::new()
    $script:stopCalls = [System.Collections.Generic.List[string]]::new()
    $script:crashGrew = $false
    $script:guardContext = ''
    function Get-SeamSessionMark { return 7 }
    function Assert-NoWinttyFrom { param($ExePath, $Context) $script:guardContext = $Context }
    function Start-SeamSession {
        param($ExePath, $ConfigText, [string]$TraceFile = '')
        $script:startCalls.Add([pscustomobject]@{ ExePath = $ExePath; ConfigText = $ConfigText; TraceFile = $TraceFile })
        return [pscustomobject]@{ Hwnd64 = 4242; Proc = [pscustomobject]@{ HasExited = $false; ExitCode = 0 } }
    }
    function Stop-SeamSession { param($Session) $script:stopCalls.Add('stop') }
    function Test-SeamCrashLogWritten { param([int]$Since = 0) return $script:crashGrew }
    Invoke-SeamScenario -Name 'sc-ok' -Body { param($s) 'body detail' } -Context 'The test scenario' -StartArguments @{ TraceFile = 'trace-sc-ok.trace' }
    Assert-True ($script:Scenarios.Count -eq 1 -and $script:Scenarios[0].ok -eq $true -and $script:Scenarios[0].class -eq '' -and $script:Scenarios[0].error -eq '') 'Invoke-SeamScenario records a passing scenario row'
    Assert-True ($script:startCalls[0].ExePath -eq $script:ExePath -and $script:startCalls[0].ConfigText -eq $script:Config -and $script:startCalls[0].TraceFile -eq 'trace-sc-ok.trace') 'Invoke-SeamScenario starts with the script config and splatted arguments'
    Assert-True ($script:guardContext -eq 'The test scenario' -and $script:MainHwnd64 -eq 4242 -and $script:stopCalls.Count -eq 1) 'Invoke-SeamScenario guards, records the hwnd and stops the session'
    $script:stopCalls.Clear()
    Invoke-SeamScenario -Name 'sc-fail' -Body { param($s) throw 'PRODUCT_FAIL: bad state' } -Context 'The test scenario' -OnFailure { param($s, $n) $script:stopCalls.Add("failure:$($s.Hwnd64):$n") }
    Assert-True ($script:Scenarios[1].ok -eq $false -and $script:Scenarios[1].class -eq 'product' -and $script:Scenarios[1].error -like '*PRODUCT_FAIL: bad state*') 'Invoke-SeamScenario records a product throw'
    Assert-True ($script:stopCalls[-1] -eq 'stop' -and $script:stopCalls[-2] -eq 'failure:4242:sc-fail') 'Invoke-SeamScenario runs OnFailure before teardown with the session and name'
    Invoke-SeamScenario -Name 'sc-count' -Body { param($s) throw 'COUNT_MISS: mismatch' } -ProductPatterns @('PRODUCT_*', 'APP_EXIT*', 'COUNT_MISS*')
    Assert-True ($script:Scenarios[2].class -eq 'product') 'Invoke-SeamScenario -ProductPatterns extends the product prefixes'
    Invoke-SeamScenario -Name 'sc-exit' -Body { param($s) $s.Proc.HasExited = $true; $s.Proc.ExitCode = 11 }
    Assert-True ($script:Scenarios[3].class -eq 'product' -and $script:Scenarios[3].error -like '*APP_EXIT*11*') 'Invoke-SeamScenario records an app exit after the body as product'
    $script:crashGrew = $true
    Invoke-SeamScenario -Name 'sc-crash' -Body { param($s) }
    Assert-True ($script:Scenarios[4].ok -eq $false -and $script:Scenarios[4].class -eq 'product' -and $script:Scenarios[4].error -like '*crash.log grew during the scenario*') 'Invoke-SeamScenario records crash.log growth as product'
    $script:crashGrew = $false
}

# ---- AST guard: no local copies in migrated harnesses ------------------------

# A function's name as the parser reports it may carry a scope modifier
# (script:, global:, local:, private:) and a module qualifier (Mod\Name,
# global:Mod\Name); all of them replace the unqualified name at run time.
function Get-BareHelperName([string]$Name) {
    $last = ($Name -split '[\\:]')[-1]
    return $last
}

# A literal that addresses the function drive, as an item path
# (function:Name, Function:\global:Name) or a drive-qualified variable
# (${function:Name}, $function:script:Name). Returns the bare function name,
# or $null when the text targets another drive or is not a literal.
function Get-FunctionDriveName([string]$Text) {
    if ($Text -notmatch '^[Ff][Uu][Nn][Cc][Tt][Ii][Oo][Nn]:\\?(.*)$') { return $null }
    $rest = $Matches[1]
    if ($rest -notmatch '^[\w\\:-]+$') { return $null }
    return Get-BareHelperName $rest
}

# Item cmdlets that can write a function: path, and the parameters, by name
# and by position among the unbound arguments, that carry the written path. A
# source-only occurrence (Copy-Item function:Shot C:\x) is a read and is not
# a listed slot. Set-Alias and New-Alias take a bare name instead of a path,
# and an alias resolves before a function of the same name.
$script:functionWriteCommands = @{
    'Set-Item'    = @{ Names = @('Path', 'LiteralPath', 'PSPath', 'LP'); Positions = @(0); Bare = $false }
    'si'          = @{ Names = @('Path', 'LiteralPath', 'PSPath', 'LP'); Positions = @(0); Bare = $false }
    'New-Item'    = @{ Names = @('Path'); Positions = @(0); Bare = $false }
    'ni'          = @{ Names = @('Path'); Positions = @(0); Bare = $false }
    'Copy-Item'   = @{ Names = @('Destination', 'To'); Positions = @(1); Bare = $false }
    'cp'          = @{ Names = @('Destination', 'To'); Positions = @(1); Bare = $false }
    'cpi'         = @{ Names = @('Destination', 'To'); Positions = @(1); Bare = $false }
    'copy'        = @{ Names = @('Destination', 'To'); Positions = @(1); Bare = $false }
    'Move-Item'   = @{ Names = @('Destination', 'To'); Positions = @(1); Bare = $false }
    'mv'          = @{ Names = @('Destination', 'To'); Positions = @(1); Bare = $false }
    'mi'          = @{ Names = @('Destination', 'To'); Positions = @(1); Bare = $false }
    'move'        = @{ Names = @('Destination', 'To'); Positions = @(1); Bare = $false }
    'Set-Content' = @{ Names = @('Path', 'LiteralPath', 'PSPath', 'LP'); Positions = @(0); Bare = $false }
    'Set-Alias'   = @{ Names = @('Name'); Positions = @(0); Bare = $true }
    'sal'         = @{ Names = @('Name'); Positions = @(0); Bare = $true }
    'New-Alias'   = @{ Names = @('Name'); Positions = @(0); Bare = $true }
    'nal'         = @{ Names = @('Name'); Positions = @(0); Bare = $true }
}

# A finding names a file by its path under $Root with forward slashes, as both
# sweeps key it, when it lives there, and by its bare name otherwise (the
# fixtures in the temp directory).
function Get-FindingFileName([string]$File, [string]$Root = $PSScriptRoot) {
    $relative = [System.IO.Path]::GetRelativePath($Root, $File)
    if ($relative.StartsWith('..') -or [System.IO.Path]::IsPathRooted($relative)) { return [System.IO.Path]::GetFileName($File) }
    return $relative.Replace('\', '/')
}

function Get-DuplicateHelperFindings([string[]]$Files, [string[]]$SharedNames, [string]$Root = $PSScriptRoot) {
    $findings = [System.Collections.Generic.List[string]]::new()
    $shared = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $SharedNames) { [void]$shared.Add($n) }
    foreach ($file in $Files) {
        if (-not (Test-Path -LiteralPath $file)) {
            $findings.Add("missing file: $file")
            continue
        }
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) {
            $findings.Add("$(Get-FindingFileName $file $Root): parse error: $($errors[0].Message)")
            continue
        }
        $name = Get-FindingFileName $file $Root
        foreach ($fn in @($ast.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst]
                }, $true))) {
            $bare = Get-BareHelperName $fn.Name
            if ($shared.Contains($bare)) {
                $findings.Add("${name}:$($fn.Extent.StartLineNumber) defines shared helper $bare")
            }
        }
        # A function-drive write that is not a definition: an item cmdlet
        # pointed at function:Name, an alias planted over the name, or an
        # assignment whose target is the ${function:Name} variable. A read of
        # the same variable (passing ${function:Fail} as an argument) is not
        # an assignment target and stays legal.
        foreach ($cmd in @($ast.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.CommandAst]
                }, $true))) {
            # A command whose name is computed (& $x, . $x) has none to look up.
            $commandName = $cmd.GetCommandName()
            if ([string]::IsNullOrEmpty($commandName)) { continue }
            $spec = $script:functionWriteCommands[$commandName]
            if ($null -eq $spec) { continue }
            $els = @($cmd.CommandElements)
            $slot = 0
            for ($i = 1; $i -lt $els.Count; $i++) {
                $el = $els[$i]
                $arg = $null; $hits = $false
                if ($el -is [System.Management.Automation.Language.CommandParameterAst]) {
                    # The argument after a parameter belongs to it, whichever
                    # parameter it is: it is never a positional argument.
                    if ($null -ne $el.Argument) { $arg = $el.Argument }
                    elseif ($i + 1 -lt $els.Count -and $els[$i + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) { $i++; $arg = $els[$i] }
                    $hits = $null -ne $arg -and $spec.Names -contains $el.ParameterName
                }
                else {
                    $hits = $spec.Positions -contains $slot
                    $arg = $el
                    $slot++
                }
                if (-not $hits -or $null -eq $arg) { continue }
                if ($arg -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
                $target = $arg.Value
                if ($spec.Bare) {
                    # An alias named like a helper shadows it at every call site.
                    if ($shared.Contains((Get-BareHelperName $target))) {
                        $findings.Add("${name}:$($cmd.Extent.StartLineNumber) plants an alias over shared helper $target")
                    }
                    continue
                }
                $helper = Get-FunctionDriveName $target
                if ($null -ne $helper -and $shared.Contains($helper)) {
                    $findings.Add("${name}:$($cmd.Extent.StartLineNumber) writes shared helper $helper through the function drive")
                }
            }
        }
        # New-Item -Path function:\ -Name Shot names the new item bare; the
        # name is the function only when the paired path is the function drive.
        foreach ($cmd in @($ast.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
                        $n.GetCommandName() -in 'New-Item', 'ni'
                }, $true))) {
            $els = @($cmd.CommandElements)
            $path = ''; $item = $null
            for ($i = 1; $i -lt $els.Count; $i++) {
                if ($els[$i] -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
                if ($els[$i].ParameterName -eq 'Name' -and $null -ne $els[$i].Argument) { $item = $els[$i].Argument }
                if ($els[$i].ParameterName -in 'Path', 'Name' -and $i + 1 -lt $els.Count -and
                    $els[$i + 1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                    if ($els[$i].ParameterName -eq 'Name') { $item = $els[$i + 1] } else { $path = $els[$i + 1].Value }
                }
            }
            if ($null -eq $item -or $item -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
            if ($path -notmatch '^[Ff][Uu][Nn][Cc][Tt][Ii][Oo][Nn]:\\?$') { continue }
            if ($shared.Contains($item.Value)) {
                $findings.Add("${name}:$($cmd.Extent.StartLineNumber) writes shared helper $($item.Value) through the function drive")
            }
        }
        foreach ($set in @($ast.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                        $n.Left -is [System.Management.Automation.Language.VariableExpressionAst]
                }, $true))) {
            $helper = Get-FunctionDriveName $set.Left.VariablePath.UserPath
            if ($null -ne $helper -and $shared.Contains($helper)) {
                $findings.Add("${name}:$($set.Extent.StartLineNumber) assigns shared helper $helper through the function drive")
            }
        }
    }
    return $findings.ToArray()
}

function Get-MissingLibFindings([string]$File, [string]$LibName) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { return @("$([System.IO.Path]::GetFileName($File)): parse error") }
    # A consumer outside lib/ names it through the folder (lib/<name>); one
    # that lives beside it names the file alone, possibly double-quoted. Both
    # spellings are one pattern, and the library itself is not its own
    # consumer: it never dot-sources its own name at top level.
    $pattern = "(?i)(?:^|[\\/'`"\s])(?:lib[\\/])?" + [regex]::Escape($LibName) + "(?:$|[\\/'`"\s\)])"
    foreach ($cmd in @($ast.FindAll({
                param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
                    $n.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot
            }, $true))) {
        if ($cmd.Extent.Text -notmatch $pattern) { continue }
        # Only a load-time dot-source counts: walking up must reach this file's
        # root ScriptBlockAst through pipelines and its named block alone. A
        # dot-source inside a function, scriptblock, conditional, loop or try
        # has another ancestor and is refused.
        $parent = $cmd.Parent
        $topLevel = $true
        while ($null -ne $parent -and -not [object]::ReferenceEquals($parent, $ast)) {
            $isNamedBlock = $parent -is [System.Management.Automation.Language.NamedBlockAst]
            if ($parent -isnot [System.Management.Automation.Language.PipelineAst] -and -not $isNamedBlock) {
                $topLevel = $false; break
            }
            if ($isNamedBlock -and -not [object]::ReferenceEquals($parent.Parent, $ast)) {
                $topLevel = $false; break
            }
            $parent = $parent.Parent
        }
        if ($topLevel -and [object]::ReferenceEquals($parent, $ast)) { return @() }
    }
    return @("$([System.IO.Path]::GetFileName($File)) does not dot-source lib/$LibName at top level")
}

# The scripts a library guard must cover are the ones that actually load it:
# a top-level dot-source of that exact library, excluding the guard test itself.
# The sweep is recursive, so a consumer under lib/ is found too, and a script
# is keyed by its path under the root, forward slashes, as the call-site
# sweep keys it.
function Get-LibConsumerFiles {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$LibName,
        [string[]]$ExcludeNames = @()
    )
    $hits = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -Filter '*.ps1' -File -Recurse | Where-Object { $_.Name -ne 'HarnessHelpers.Tests.ps1' } | Sort-Object FullName)) {
        if ($ExcludeNames -contains $f.Name) { continue }
        if (@(Get-MissingLibFindings -File $f.FullName -LibName $LibName).Count -eq 0) {
            $hits.Add([System.IO.Path]::GetRelativePath($Root, $f.FullName).Replace('\', '/'))
        }
    }
    return $hits.ToArray()
}

$script:migratedUi = @(
    'mouse-fuzz-dialogs.ps1',
    'mouse-fuzz-remain.ps1',
    'mouse-fuzz-inspector.ps1',
    'mouse-fuzz-confirm-always.ps1',
    'mouse-fuzz-jumplist.ps1',
    'mouse-fuzz-tab-drag.ps1',
    'mouse-fuzz-tab-close-selection.ps1',
    'vtabs-drag-filmstrip.ps1',
    'frame-style-fuzz.ps1',
    'mouse-fuzz-ime-cjk.ps1',
    'mouse-fuzz-paste-payloads.ps1',
    'mouse-fuzz-probe.ps1',
    'mouse-fuzz-remain-title.ps1',
    'mouse-fuzz-undo-osc.ps1',
    'mouse-fuzz-settings.ps1',
    'mouse-fuzz-mica-dpi.ps1',
    'pane-focus-tab-switch.ps1',
    'contrast-oracle.ps1',
    'theme-matrix.ps1',
    'search-fuzz.ps1',
    'idle-badge-check.ps1',
    'shader-notice-fuzz.ps1',
    'vtabs-switcher-capture.ps1',
    'switcher-groups.ps1',
    'switcher-preview-theme.ps1',
    'tab-tag-ink.ps1'
)
$script:migratedResults = @(
    'seam-consumed-close-key.ps1',
    'seam-ime-bytes.ps1',
    'seam-initial-size.ps1',
    'seam-keyboard-protocol.ps1',
    'seam-session-resume.ps1',
    'frame-keybind-check.ps1',
    'mouse-fuzz-tab-drag.ps1',
    'pane-focus-tab-switch.ps1'
)
$script:migratedGeometry = @(
    'seam-initial-size.ps1',
    'seam-session-resume.ps1'
)

function Get-ScriptAst([string]$File) {
    $tokens = $null; $errors = $null
    return [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$tokens, [ref]$errors)
}

# The names a library exports are read from the library itself: every
# top-level function it defines, in source order. A hand-kept list is what a
# guard silently outlives (a helper added to the library and re-defined in a
# consumer is invisible to a list nobody updated), so the list above is only
# an expectation and the sweep below uses what the file really declares.
function Get-LibraryFunctionNames([string]$LibName) {
    $ast = Get-ScriptAst (Join-Path $PSScriptRoot "lib/$LibName")
    return @($ast.EndBlock.Statements |
            Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } |
            ForEach-Object { $_.Name })
}

# A script may not redefine a name exported by a library it dot-sources. The
# check is per library: a harness that loads only harness-results is free to
# keep a local Invoke-Chord with its own semantics, because nothing it loads
# exports that name.
$script:libraryExpectations = @{
    'harness-ui.ps1'      = $expectedUi
    'harness-results.ps1' = $expectedResults
    'seam-geometry.ps1'   = $expectedGeometry
}
$script:libraryMembers = @{
    'harness-ui.ps1'      = $script:migratedUi
    'harness-results.ps1' = $script:migratedResults
    'seam-geometry.ps1'   = $script:migratedGeometry
}
foreach ($lib in 'harness-ui.ps1', 'harness-results.ps1', 'seam-geometry.ps1') {
    # A removed key used to hand the sweep a $null name list, which refuses
    # nothing and fails nothing: the key's absence is a named failure.
    Assert-True ($script:libraryMembers.ContainsKey($lib)) ("the library guard table names lib/$lib")
    Assert-True ($script:libraryExpectations.ContainsKey($lib)) ("the export expectations name lib/$lib")
    $exported = @(Get-LibraryFunctionNames $lib)
    $expectationDiff = @(Compare-Object -ReferenceObject @($script:libraryExpectations[$lib] | Sort-Object) -DifferenceObject @($exported | Sort-Object))
    $expectationText = @($expectationDiff | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join ', '
    Assert-True ($expectationDiff.Count -eq 0) ("lib/$lib defines exactly the helpers the export list names: " + $expectationText)
    $members = $script:libraryMembers[$lib]
    $expectedNames = @($members | Sort-Object)
    # Discovered consumers are keyed by their path under the root, as the
    # unlisted-caller sweep below keys them; the guarded list is by bare name.
    $discovered = @(Get-LibConsumerFiles -Root $PSScriptRoot -LibName $lib -ExcludeNames @('HarnessHelpers.Tests.ps1'))
    # The guarded list names scripts by bare name; a consumer found under a
    # folder is reported by the path discovery keyed it by, so two scripts of
    # one name in different folders stay apart.
    $mismatch = @(Compare-Object -ReferenceObject $expectedNames -DifferenceObject @($discovered | Sort-Object))
    $mismatchText = @($mismatch | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join ', '
    Assert-True ($mismatch.Count -eq 0) ("guarded scripts for lib/$lib match the consumers that dot-source it: " + $mismatchText)
    $paths = @(@($members) + $discovered | Sort-Object -Unique | ForEach-Object { Join-Path $PSScriptRoot $_ })
    $dups = @(Get-DuplicateHelperFindings -Files $paths -SharedNames $exported)
    Assert-True ($dups.Count -eq 0) ("scripts loading $lib define none of its helpers again: " + ($dups -join '; '))
    foreach ($path in $paths) {
        $missing = @(Get-MissingLibFindings -File $path -LibName $lib)
        Assert-True ($missing.Count -eq 0) ("$([System.IO.Path]::GetFileName($path)) dot-sources lib/$lib")
    }
}
# The union still guards the fixture negative controls below.
$script:sharedNames = @($expectedUi + $expectedResults + $expectedGeometry)

# The settings harness's one Shot-Pid call must keep the current-desktop read.
function Get-ShotPidDesktopScopeFindings([string]$File) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { return @("parse error: $($errors[0].Message)") }
    $calls = @($ast.FindAll({
                param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
                    $n.GetCommandName() -eq 'Shot-Pid'
            }, $true))
    if ($calls.Count -eq 0) { return @('no Shot-Pid call') }
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($call in $calls) {
        $els = @($call.CommandElements)
        $scoped = $false
        for ($i = 0; $i -lt ($els.Count - 1); $i++) {
            if ($els[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and
                $els[$i].ParameterName -eq 'DesktopScope' -and
                $els[$i + 1] -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $els[$i + 1].Value -eq 'Current') { $scoped = $true; break }
        }
        if (-not $scoped) { $out.Add("line $($call.Extent.StartLineNumber) does not pass -DesktopScope Current") }
    }
    return $out.ToArray()
}

$settingsPath = Join-Path $PSScriptRoot 'mouse-fuzz-settings.ps1'
$scopeFindings = @(Get-ShotPidDesktopScopeFindings -File $settingsPath)
Assert-True ($scopeFindings.Count -eq 0) ("mouse-fuzz-settings.ps1 Shot-Pid keeps current-desktop scope: " + ($scopeFindings -join '; '))

# ---- the parameterised call sites --------------------------------------------
#
# The shared helpers carry the differences between their old local copies as
# switches, so a switch dropped or re-valued at one call site is a silent
# behaviour change no parser sees (the birth oracle going exact-pixel, a
# capture probing a class the script never compiles). Every call site of a
# parameterised helper is pinned by name: which switches it passes and the
# literal value of each. A pinned site that has vanished is a failure too, so
# the table cannot outlive the calls it describes.

# One command's named arguments: parameter name to its literal text. A bare
# switch is $true; -Switch:$false is $false. The literal is the source text,
# so a quoted class name or message is compared exactly.
function Get-CommandSwitches($Call) {
    $out = @{}
    $els = @($Call.CommandElements)
    for ($i = 1; $i -lt $els.Count; $i++) {
        $el = $els[$i]
        if ($el -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
        $value = $true
        $arg = $el.Argument
        if ($null -eq $arg -and $i + 1 -lt $els.Count -and
            $els[$i + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) {
            $i++
            $arg = $els[$i]
        }
        if ($null -ne $arg) {
            $value = if ($arg -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $arg.Value }
                     elseif ($arg -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) { '<scriptblock>' }
                     else { $arg.Extent.Text }
        }
        $out[$el.ParameterName] = $value
    }
    return $out
}

function Get-CommandCalls([string]$File, [string]$Name) {
    $ast = Get-ScriptAst $File
    return @($ast.FindAll({
                param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
                    $n.GetCommandName() -eq $Name
            }, $true))
}

# The classes a script's own Add-Type blocks declare: the probe a capture may
# name is one this script compiles.
function Get-AddTypeClasses([string]$File) {
    $ast = Get-ScriptAst $File
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($add in @($ast.FindAll({
                param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
                    $n.GetCommandName() -eq 'Add-Type'
            }, $true))) {
        $els = @($add.CommandElements)
        for ($i = 1; $i -lt $els.Count; $i++) {
            if ($els[$i] -isnot [System.Management.Automation.Language.CommandParameterAst] -or
                $els[$i].ParameterName -ne 'TypeDefinition') { continue }
            # The definition is either the parameter's own argument or the
            # element after it (Add-Type -TypeDefinition @'...'@).
            $def = $els[$i].Argument
            if ($null -eq $def -and $i + 1 -lt $els.Count) { $def = $els[$i + 1] }
            if ($def -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
            foreach ($m in [regex]::Matches($def.Value, 'public static class (\w+)')) {
                $names.Add($m.Groups[1].Value)
            }
        }
    }
    return $names.ToArray()
}

# $Sites maps a script name to the calls it must hold: the helper name, the
# zero-based ordinal of that call among the script's calls of the same helper
# in source order, and the switches it passes. A site that passes an unpinned
# switch fails, and so does a pinned switch that is missing or carries another
# value.
function Get-CallSiteSwitchFindings([hashtable]$Sites, [string]$Root = $PSScriptRoot) {
    $out = [System.Collections.Generic.List[string]]::new()
    # Get-WindowCapturePath is in the list for the library's own save call:
    # New-WindowCapture forwards -Flat to it, and that forward is a call site
    # like any consumer's.
    $parameterised = 'Test-Newborn', 'New-WindowCapture', 'Wait-SettingsWindow', 'Select-Nav', 'Get-WindowCapturePath'
    foreach ($file in @($Sites.Keys | Sort-Object)) {
        $path = Join-Path $Root $file
        $classes = @(Get-AddTypeClasses $path)
        $wanted = @($Sites[$file])
        $seen = 0
        foreach ($name in $parameterised) {
            $ordinal = 0
            foreach ($call in @(Get-CommandCalls -File $path -Name $name)) {
                $seen++
                $line = $call.Extent.StartLineNumber
                $switches = Get-CommandSwitches $call
                $site = @($wanted | Where-Object { $_.Call -eq $name -and $_.N -eq $ordinal })
                $ordinal++
                if ($site.Count -eq 0) {
                    $out.Add("$($file):$line $name is not a pinned call site")
                    continue
                }
                foreach ($key in @($site[0].Switches.Keys)) {
                    $want = $site[0].Switches[$key]
                    if (-not $switches.ContainsKey($key)) {
                        $out.Add("$($file):$line $name does not pass -$key")
                    }
                    elseif ("$($switches[$key])" -cne "$want") {
                        $out.Add("$($file):$line $name passes -$key '$($switches[$key])', not '$want'")
                    }
                    if ($want -is [string] -and $key -eq 'ProbeClass' -and $classes -notcontains $want) {
                        $out.Add("$($file):$line $name probes '$want', a class this script's Add-Type never declares")
                    }
                }
                foreach ($key in @($switches.Keys | Where-Object { -not $site[0].Switches.ContainsKey($_) })) {
                    $out.Add("$($file):$line $name passes -$key '$($switches[$key])', which its base call site never passed")
                }
            }
        }
        if ($seen -ne $wanted.Count) {
            $out.Add("$($file) has $($seen) parameterised calls but the table pins $($wanted.Count)")
        }
    }
    # A harness that calls a parameterised helper and is absent from the table
    # would be swept by nothing: every such script has to be listed. The sweep
    # is recursive, so a caller under lib/ is seen; a script is keyed by its
    # path under the root, which is a bare name at the top level.
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -Filter '*.ps1' -File -Recurse | Where-Object { $_.Name -ne 'HarnessHelpers.Tests.ps1' } | Sort-Object FullName)) {
        $relative = [System.IO.Path]::GetRelativePath($Root, $f.FullName).Replace('\', '/')
        if ($Sites.ContainsKey($relative)) { continue }
        foreach ($name in $parameterised) {
            if (@(Get-CommandCalls -File $f.FullName -Name $name).Count -gt 0) {
                $out.Add("$relative calls $name but is not in the call-site table")
            }
        }
    }
    return $out.ToArray()
}

$script:callSites = @{
    'seam-initial-size.ps1' = @(
        @{ Call = 'Test-Newborn'; N = 0; Switches = @{ AllowCellSlack = $true } }
        @{ Call = 'Test-Newborn'; N = 1; Switches = @{ PaneWasResizedAfterBirth = $true; AllowCellSlack = $true } }
        @{ Call = 'Test-Newborn'; N = 2; Switches = @{ AllowCellSlack = $true } }
        @{ Call = 'Test-Newborn'; N = 3; Switches = @{ AllowCellSlack = $true } }
        @{ Call = 'Test-Newborn'; N = 4; Switches = @{ AllowCellSlack = $true } }
        @{ Call = 'Test-Newborn'; N = 5; Switches = @{ AllowCellSlack = $true } }
        @{ Call = 'Test-Newborn'; N = 6; Switches = @{ AllowCellSlack = $true } }
    )
    'seam-session-resume.ps1' = @(
        # The resume oracle is exact pixels on a pane read at its own rebirth.
        @{ Call = 'Test-Newborn'; N = 0; Switches = @{} }
    )
    'switcher-groups.ps1' = @(
        @{ Call = 'New-WindowCapture'; N = 0; Switches = @{ ProbeClass = 'SwitcherWin' } }
        @{ Call = 'New-WindowCapture'; N = 1; Switches = @{ ProbeClass = 'SwitcherWin' } }
        @{ Call = 'New-WindowCapture'; N = 2; Switches = @{ ProbeClass = 'SwitcherWin' } }
    )
    'switcher-preview-theme.ps1' = @(
        @{ Call = 'New-WindowCapture'; N = 0; Switches = @{ ProbeClass = 'PreviewWin' } }
    )
    'tab-tag-ink.ps1' = @(
        # OcclusionMessage is a scriptblock; only its presence is pinned here.
        @{ Call = 'New-WindowCapture'; N = 0; Switches = @{ ProbeClass = 'TagInkWin'; Flat = $true; MissMessage = 'HARVEST_MISS: degenerate window rect'; OcclusionMessage = '<scriptblock>' } }
    )
    'mouse-fuzz-settings.ps1' = @(
        @{ Call = 'Wait-SettingsWindow'; N = 0; Switches = @{} }
        @{ Call = 'Select-Nav'; N = 0; Switches = @{} }
        @{ Call = 'Select-Nav'; N = 1; Switches = @{} }
    )
    'mouse-fuzz-mica-dpi.ps1' = @(
        @{ Call = 'Wait-SettingsWindow'; N = 0; Switches = @{} }
        @{ Call = 'Select-Nav'; N = 0; Switches = @{} }
        @{ Call = 'Select-Nav'; N = 1; Switches = @{} }
    )
    # The library's own save call: New-WindowCapture must forward its -Flat
    # to Get-WindowCapturePath unchanged. Inverting or dropping the forward
    # saves tab-tag-ink's strip under shots/ instead of the out root, and no
    # screen-free test executes that line.
    'lib/harness-ui.ps1' = @(
        @{ Call = 'Get-WindowCapturePath'; N = 0; Switches = @{ Flat = '$Flat' } }
    )
}
$siteFindings = @(Get-CallSiteSwitchFindings -Sites $script:callSites)
Assert-True ($siteFindings.Count -eq 0) ("every parameterised call site keeps its switches: " + ($siteFindings -join '; '))

# The call-site guard's own teeth, on fixtures: a dropped switch, a re-valued
# literal, a probe class the script never compiles and a script missing from
# the table are each reported, and a faithful copy is not.
$callSiteFixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('harness-callsites-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $callSiteFixtureRoot | Out-Null
try {
    $addType = "Add-Type -TypeDefinition @'`npublic static class OwnWin { public static uint PidAt(int x, int y) { return 1u; } }`n'@`n"
    $faithful = Join-Path $callSiteFixtureRoot 'faithful.ps1'
    [System.IO.File]::WriteAllText($faithful, $addType + "Test-Newborn 'a' `$b `$c -AllowCellSlack`n`$cap = New-WindowCapture 1 ([uint32]1) 'x' -ProbeClass 'OwnWin' -Flat`n")
    $faithfulSites = @{
        'faithful.ps1' = @(
            @{ Call = 'Test-Newborn'; N = 0; Switches = @{ AllowCellSlack = $true } }
            @{ Call = 'New-WindowCapture'; N = 0; Switches = @{ ProbeClass = 'OwnWin'; Flat = $true } }
        )
    }
    Assert-True (@(Get-CallSiteSwitchFindings -Sites $faithfulSites -Root $callSiteFixtureRoot).Count -eq 0) 'call-site guard passes a faithful script'

    $dropped = Join-Path $callSiteFixtureRoot 'dropped.ps1'
    [System.IO.File]::WriteAllText($dropped, "Test-Newborn 'a' `$b `$c`n")
    # Every sweep sees every fixture under the root, so each row reads the
    # findings for its own script.
    $droppedFindings = @(Get-CallSiteSwitchFindings -Sites @{ 'dropped.ps1' = @(@{ Call = 'Test-Newborn'; N = 0; Switches = @{ AllowCellSlack = $true } }) } -Root $callSiteFixtureRoot | Where-Object { $_ -like 'dropped.ps1:*' })
    Assert-True ($droppedFindings.Count -eq 1 -and $droppedFindings[0] -like 'dropped.ps1:1 Test-Newborn does not pass -AllowCellSlack') 'call-site guard reports a dropped switch'

    $revalued = Join-Path $callSiteFixtureRoot 'revalued.ps1'
    [System.IO.File]::WriteAllText($revalued, $addType + "`$cap = New-WindowCapture 1 ([uint32]1) 'x' -ProbeClass 'OtherWin'`n")
    $revaluedSites = @{ 'revalued.ps1' = @(@{ Call = 'New-WindowCapture'; N = 0; Switches = @{ ProbeClass = 'OwnWin' } }) }
    $revaluedFindings = @(Get-CallSiteSwitchFindings -Sites $revaluedSites -Root $callSiteFixtureRoot | Where-Object { $_ -like 'revalued.ps1:*' })
    # The here-string Add-Type occupies three lines, so the capture is line 4.
    Assert-True ($revaluedFindings.Count -eq 1 -and $revaluedFindings[0] -like "revalued.ps1:4 New-WindowCapture passes -ProbeClass 'OtherWin', not 'OwnWin'*") 'call-site guard reports a re-valued literal'

    $foreign = Join-Path $callSiteFixtureRoot 'foreign.ps1'
    [System.IO.File]::WriteAllText($foreign, $addType + "`$cap = New-WindowCapture 1 ([uint32]1) 'x' -ProbeClass 'ElsewhereWin'`n")
    $foreignSites = @{ 'foreign.ps1' = @(@{ Call = 'New-WindowCapture'; N = 0; Switches = @{ ProbeClass = 'ElsewhereWin' } }) }
    $foreignFindings = @(Get-CallSiteSwitchFindings -Sites $foreignSites -Root $callSiteFixtureRoot | Where-Object { $_ -like 'foreign.ps1:*' })
    Assert-True ($foreignFindings.Count -eq 1 -and $foreignFindings[0] -like "foreign.ps1:4 New-WindowCapture probes 'ElsewhereWin', a class this script's Add-Type never declares*") 'call-site guard reports a probe class the script never compiles'

    $extraSwitch = Join-Path $callSiteFixtureRoot 'extra.ps1'
    [System.IO.File]::WriteAllText($extraSwitch, "Test-Newborn 'a' `$b `$c -AllowCellSlack -PaneWasResizedAfterBirth`n")
    $extraFindings = @(Get-CallSiteSwitchFindings -Sites @{ 'extra.ps1' = @(@{ Call = 'Test-Newborn'; N = 0; Switches = @{ AllowCellSlack = $true } }) } -Root $callSiteFixtureRoot | Where-Object { $_ -like 'extra.ps1:*' })
    Assert-True ($extraFindings.Count -eq 1 -and $extraFindings[0] -like 'extra.ps1:1 Test-Newborn passes -PaneWasResizedAfterBirth*') 'call-site guard reports a switch the base call site never passed'

    # A script that calls a parameterised helper and is absent from the table
    # is reported by name: the faithful table alone must list the other four,
    # and the sweep reaches into subdirectories.
    $wrapped = Join-Path $callSiteFixtureRoot 'lib/wrapped.ps1'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $wrapped) | Out-Null
    [System.IO.File]::WriteAllText($wrapped, "function Invoke-Wrapped { Test-Newborn 'wrapped' `$a `$b }`n")
    $unlisted = @(Get-CallSiteSwitchFindings -Sites $faithfulSites -Root $callSiteFixtureRoot | Where-Object { $_ -like '*is not in the call-site table' })
    Assert-True ($unlisted.Count -eq 5 -and @($unlisted | Where-Object { $_ -like 'dropped.ps1 calls Test-Newborn*' }).Count -eq 1) 'call-site guard reports scripts that call a parameterised helper but are absent from the table'
    Assert-True (@($unlisted | Where-Object { $_ -eq 'lib/wrapped.ps1 calls Test-Newborn but is not in the call-site table' }).Count -eq 1) 'call-site guard sweeps subdirectories for callers absent from the table'
}
finally {
    Remove-Item -LiteralPath $callSiteFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# Get-WinUiWindows itself must stay the calling-desktop walk, never delegating
# to the all-desktops reader.
$uiAst = $null
$uiTokens = $null; $uiErrors = $null
$uiAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'lib/harness-ui.ps1'), [ref]$uiTokens, [ref]$uiErrors)
$enumFn = @($uiAst.FindAll({
            param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $n.Name -eq 'Get-WinUiWindows'
        }, $true)) | Select-Object -First 1
Assert-True ($null -ne $enumFn) 'lib/harness-ui.ps1 defines Get-WinUiWindows'
Assert-True ($null -ne $enumFn -and $enumFn.Extent.Text -match '\[SeamWin\]::EnumWindows' -and
    $enumFn.Extent.Text -notmatch 'Get-SeamWinUiWindows|SeamDesk') 'Get-WinUiWindows enumerates the calling desktop only'

# The guard's own negative control: a fixture with a planted duplicate must
# be reported, and the clean fixture must not be.
$fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('harness-guard-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $fixtureRoot | Out-Null
try {
    $cleanFixture = Join-Path $fixtureRoot 'clean.ps1'
    $dirtyFixture = Join-Path $fixtureRoot 'dirty.ps1'
    [System.IO.File]::WriteAllText($cleanFixture, ". (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1')`nfunction Local-Helper { 1 }`n")
    [System.IO.File]::WriteAllText($dirtyFixture, ". (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1')`nfunction Shot { 1 }`n")
    $dirtyPaletteFixture = Join-Path $fixtureRoot 'dirty-palette.ps1'
    [System.IO.File]::WriteAllText($dirtyPaletteFixture, ". (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1')`nfunction Format-Rgb { 1 }`nfunction Invoke-PaletteCommand { 1 }`n")
    $dirtyNewFixture = Join-Path $fixtureRoot 'dirty-new.ps1'
    [System.IO.File]::WriteAllText($dirtyNewFixture, ". (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1')`nfunction Get-WinUiWindows { 1 }`nfunction Find-NameOnPid { 1 }`nfunction Invoke-SeamScenario { 1 }`n")
    $goodScopeFixture = Join-Path $fixtureRoot 'scope-good.ps1'
    $badScopeFixture = Join-Path $fixtureRoot 'scope-bad.ps1'
    [System.IO.File]::WriteAllText($goodScopeFixture, "Shot-Pid `$pid32 'all' -DesktopScope Current`n")
    [System.IO.File]::WriteAllText($badScopeFixture, "Shot-Pid `$pid32 'all'`n")
    Assert-True (@(Get-DuplicateHelperFindings -Files @($cleanFixture) -SharedNames $script:sharedNames).Count -eq 0) 'duplicate guard passes a clean fixture'
    $planted = @(Get-DuplicateHelperFindings -Files @($dirtyFixture) -SharedNames $script:sharedNames)
    Assert-True ($planted.Count -eq 1 -and $planted[0] -like 'dirty.ps1:*defines shared helper Shot*') 'duplicate guard catches a planted Shot definition'
    # Scope-qualified definitions and function-drive writes both replace a
    # shared helper at run time; neither is a plain FunctionDefinitionAst
    # named like the helper.
    $scopedFixture = Join-Path $fixtureRoot 'scoped.ps1'
    [System.IO.File]::WriteAllText($scopedFixture, "function script:Shot { 1 }`n")
    $plantedScoped = @(Get-DuplicateHelperFindings -Files @($scopedFixture) -SharedNames $script:sharedNames)
    Assert-True ($plantedScoped.Count -eq 1 -and $plantedScoped[0] -like 'scoped.ps1:*defines shared helper Shot*') 'duplicate guard catches a scope-qualified shared helper definition'
    $providerFixture = Join-Path $fixtureRoot 'provider.ps1'
    [System.IO.File]::WriteAllText($providerFixture, "Set-Item function:Shot { 1 }`n")
    $plantedProvider = @(Get-DuplicateHelperFindings -Files @($providerFixture) -SharedNames $script:sharedNames)
    Assert-True ($plantedProvider.Count -eq 1 -and $plantedProvider[0] -like 'provider.ps1:*Shot*') 'duplicate guard catches a shared helper written through the function drive'
    $scopedVariantsFixture = Join-Path $fixtureRoot 'scoped-variants.ps1'
    [System.IO.File]::WriteAllText($scopedVariantsFixture, "function global:shot { 1 }`nfunction local:Add-Result { 1 }`nfunction private:Mod\Invoke-SeamScenario { 1 }`nfunction Local-Helper { 1 }`n")
    $plantedScopedVariants = @(Get-DuplicateHelperFindings -Files @($scopedVariantsFixture) -SharedNames $script:sharedNames)
    Assert-True ($plantedScopedVariants.Count -eq 3 -and @($plantedScopedVariants | Where-Object { $_ -like '*defines shared helper shot*' }).Count -eq 1 -and @($plantedScopedVariants | Where-Object { $_ -like '*defines shared helper Add-Result*' }).Count -eq 1 -and @($plantedScopedVariants | Where-Object { $_ -like '*defines shared helper Invoke-SeamScenario*' }).Count -eq 1) 'duplicate guard strips global, local, private and module qualifiers and folds case'
    $writeVariantsFixture = Join-Path $fixtureRoot 'write-variants.ps1'
    # The bare $function:Name form only parses for unhyphenated names, so the
    # hyphenated helpers use the braced ${function:Name} form.
    [System.IO.File]::WriteAllText($writeVariantsFixture, "si -Path function:\global:Save-Shot -Value { 1 }`nni -Path function:Shot -Value { 1 }`ncp function:Local function:Shot-Pid`n`${function:Format-Rgb} = { 1 }`n`${function:Add-Result} = { 1 }`n`$function:shot = { 1 }`nSet-Alias Invoke-SeamScenario Local-Helper`nsal -Name Add-Result -Value Local-Helper`nCopy-Item function:Shot C:\temp\dump.txt`nni -ItemType Directory -Path `$OutDir, (Join-Path `$OutDir 'shots') -Name Shot`nni -ItemType Function -Path function:\ -Name Get-WinUiWindows -Value { 1 }`n")
    $plantedWriteVariants = @(Get-DuplicateHelperFindings -Files @($writeVariantsFixture) -SharedNames $script:sharedNames)
    Assert-True ($plantedWriteVariants.Count -eq 9 -and @($plantedWriteVariants | Where-Object { $_ -like '*Save-Shot*' }).Count -eq 1 -and @($plantedWriteVariants | Where-Object { $_ -like '*Shot' -or $_ -like '*Shot *' }).Count -eq 3 -and @($plantedWriteVariants | Where-Object { $_ -like '*Shot-Pid*' }).Count -eq 1 -and @($plantedWriteVariants | Where-Object { $_ -like '*Format-Rgb*' }).Count -eq 1 -and @($plantedWriteVariants | Where-Object { $_ -like '*Add-Result*' }).Count -eq 2 -and @($plantedWriteVariants | Where-Object { $_ -like '*Invoke-SeamScenario*' }).Count -eq 1 -and @($plantedWriteVariants | Where-Object { $_ -like '*Get-WinUiWindows*' }).Count -eq 1) 'duplicate guard catches item cmdlets, drive-qualified assignments and alias cmdlets over shared names, and leaves function-drive sources and a filesystem New-Item alone'
    # Reads of the function drive are not writes: a shared scriptblock handed
    # to a parameter, returned or compared must not be reported.
    $readFixture = Join-Path $fixtureRoot 'read.ps1'
    [System.IO.File]::WriteAllText($readFixture, "Add-Result -FindingsSink `${function:Fail}`nInvoke-SeamScenario -Name 'x' -OnFailure `${function:Save-Shot}`n`$sink = `${function:Fail}`nif (`${function:Shot}) { }`n")
    Assert-True (@(Get-DuplicateHelperFindings -Files @($readFixture) -SharedNames $script:sharedNames).Count -eq 0) 'duplicate guard leaves function-drive reads alone'
    $plantedPalette = @(Get-DuplicateHelperFindings -Files @($dirtyPaletteFixture) -SharedNames $script:sharedNames)
    Assert-True ($plantedPalette.Count -eq 2 -and @($plantedPalette | Where-Object { $_ -like '*defines shared helper Format-Rgb*' }).Count -eq 1 -and @($plantedPalette | Where-Object { $_ -like '*defines shared helper Invoke-PaletteCommand*' }).Count -eq 1) 'duplicate guard catches planted palette and colour helpers'
    Assert-True (@(Get-MissingLibFindings -File $dirtyFixture -LibName 'harness-results.ps1').Count -eq 1) 'lib guard catches a missing dot-source'
    $nestedLibFixture = Join-Path $fixtureRoot 'nested-lib.ps1'
    [System.IO.File]::WriteAllText($nestedLibFixture, "function Never { . (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1') }`n")
    $nestedLibFindings = @(Get-MissingLibFindings -File $nestedLibFixture -LibName 'harness-ui.ps1')
    Assert-True ($nestedLibFindings.Count -eq 1 -and $nestedLibFindings[0] -like '*does not dot-source lib/harness-ui.ps1 at top level*') 'lib guard refuses a dot-source nested in a never-called function'
    $deadBranchLibFixture = Join-Path $fixtureRoot 'dead-branch-lib.ps1'
    [System.IO.File]::WriteAllText($deadBranchLibFixture, "if (`$false) { . (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1') }`n")
    Assert-True (@(Get-MissingLibFindings -File $deadBranchLibFixture -LibName 'harness-ui.ps1').Count -eq 1) 'lib guard refuses a dot-source inside a dead branch'
    $wrongLibFixture = Join-Path $fixtureRoot 'wrong-lib.ps1'
    [System.IO.File]::WriteAllText($wrongLibFixture, ". (Join-Path `$PSScriptRoot 'lib/other-harness-ui.ps1')`n")
    Assert-True (@(Get-MissingLibFindings -File $wrongLibFixture -LibName 'harness-ui.ps1').Count -eq 1) 'lib guard requires the exact library file name'
    $newConsumerRoot = Join-Path $fixtureRoot 'new-consumer'
    New-Item -ItemType Directory -Force -Path $newConsumerRoot | Out-Null
    $newConsumerFixture = Join-Path $newConsumerRoot 'new-consumer.ps1'
    [System.IO.File]::WriteAllText($newConsumerFixture, ". (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1')`nfunction Shot { 1 }`n")
    $discoveredFixtures = @(Get-LibConsumerFiles -Root $newConsumerRoot -LibName 'harness-ui.ps1' -ExcludeNames @('HarnessHelpers.Tests.ps1'))
    Assert-True ($discoveredFixtures.Count -eq 1 -and $discoveredFixtures[0] -eq 'new-consumer.ps1') 'consumer discovery finds a newly added harness that dot-sources the library, keyed by its path under the root'
    $newConsumerFindings = @(Get-DuplicateHelperFindings -Files @($discoveredFixtures | ForEach-Object { Join-Path $newConsumerRoot $_ }) -SharedNames $script:sharedNames)
    Assert-True ($newConsumerFindings.Count -eq 1 -and $newConsumerFindings[0] -like 'new-consumer.ps1:*defines shared helper Shot*') 'full guard catches a planted duplicate in an unlisted new consumer'
    $listMismatch = @(Compare-Object @('clean.ps1') @($discoveredFixtures | ForEach-Object { [System.IO.Path]::GetFileName($_) }))
    Assert-True ($listMismatch.Count -gt 0) 'guarded-list comparison reports a consumer the list does not name'
    $plantedNew = @(Get-DuplicateHelperFindings -Files @($dirtyNewFixture) -SharedNames $script:sharedNames)
    Assert-True ($plantedNew.Count -eq 3 -and @($plantedNew | Where-Object { $_ -like '*defines shared helper Get-WinUiWindows*' }).Count -eq 1 -and @($plantedNew | Where-Object { $_ -like '*defines shared helper Find-NameOnPid*' }).Count -eq 1 -and @($plantedNew | Where-Object { $_ -like '*defines shared helper Invoke-SeamScenario*' }).Count -eq 1) 'duplicate guard catches planted enumerator and scenario-wrapper helpers'
    # The same two spellings inside an otherwise clean consumer, as the
    # repo-wide guard meets them.
    $scopedConsumerRoot = Join-Path $fixtureRoot 'scoped-consumer'
    New-Item -ItemType Directory -Force -Path $scopedConsumerRoot | Out-Null
    $scopedConsumerFixture = Join-Path $scopedConsumerRoot 'scoped-consumer.ps1'
    [System.IO.File]::WriteAllText($scopedConsumerFixture, ". (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1')`nfunction script:Shot { 1 }`n")
    $scopedConsumerPaths = @(Get-LibConsumerFiles -Root $scopedConsumerRoot -LibName 'harness-ui.ps1' -ExcludeNames @('HarnessHelpers.Tests.ps1'))
    $scopedConsumerFindings = @(Get-DuplicateHelperFindings -Files @($scopedConsumerPaths | ForEach-Object { Join-Path $scopedConsumerRoot $_ }) -SharedNames $script:sharedNames)
    Assert-True ($scopedConsumerFindings.Count -eq 1 -and $scopedConsumerFindings[0] -like 'scoped-consumer.ps1:*defines shared helper Shot*') 'full guard catches a scope-qualified duplicate in an unlisted new consumer'
    $providerConsumerFixture = Join-Path $scopedConsumerRoot 'provider-consumer.ps1'
    [System.IO.File]::WriteAllText($providerConsumerFixture, ". (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1')`nSet-Item function:Shot { 1 }`n")
    $providerConsumerPaths = @(Get-LibConsumerFiles -Root $scopedConsumerRoot -LibName 'harness-ui.ps1' -ExcludeNames @('HarnessHelpers.Tests.ps1'))
    $providerConsumerFindings = @(Get-DuplicateHelperFindings -Files @($providerConsumerPaths | ForEach-Object { Join-Path $scopedConsumerRoot $_ }) -SharedNames $script:sharedNames)
    Assert-True ($providerConsumerFindings.Count -eq 2 -and @($providerConsumerFindings | Where-Object { $_ -like 'scoped-consumer.ps1:*' }).Count -eq 1 -and @($providerConsumerFindings | Where-Object { $_ -like 'provider-consumer.ps1:*Shot*' }).Count -eq 1) 'full guard catches a function-drive write in an unlisted new consumer'
    $readConsumerFixture = Join-Path $scopedConsumerRoot 'read-consumer.ps1'
    [System.IO.File]::WriteAllText($readConsumerFixture, ". (Join-Path `$PSScriptRoot 'lib/harness-ui.ps1')`nInvoke-SeamScenario -Name 'x' -OnFailure `${function:Save-Shot}`n")
    $readConsumerPaths = @(Get-LibConsumerFiles -Root $scopedConsumerRoot -LibName 'harness-ui.ps1' -ExcludeNames @('HarnessHelpers.Tests.ps1'))
    $readConsumerFindings = @(Get-DuplicateHelperFindings -Files @($readConsumerPaths | ForEach-Object { Join-Path $scopedConsumerRoot $_ }) -SharedNames $script:sharedNames)
    Assert-True (@($readConsumerFindings | Where-Object { $_ -like 'read-consumer.ps1:*' }).Count -eq 0) 'full guard passes a consumer that only reads the function drive'
    Assert-True (@($readConsumerFindings | Where-Object { $_ -like 'scoped-consumer.ps1:*' -or $_ -like 'provider-consumer.ps1:*' }).Count -eq 2) 'full guard still reports the two planted consumers beside the reading one'
    # A consumer that lives inside lib/ dot-sources the library by its file
    # name alone, and discovery must reach it by its relative path: the
    # spelling a lib/ consumer uses, with a planted duplicate beside it, is
    # found and reported.
    $siblingRoot = Join-Path $fixtureRoot 'sibling-consumer/lib'
    New-Item -ItemType Directory -Force -Path $siblingRoot | Out-Null
    $siblingConsumerFixture = Join-Path $siblingRoot 'sibling-consumer.ps1'
    [System.IO.File]::WriteAllText($siblingConsumerFixture, ". `"`$PSScriptRoot/harness-ui.ps1`"`nfunction Shot { 1 }`n")
    $siblingRootParent = Split-Path -Parent $siblingRoot
    $siblingPaths = @(Get-LibConsumerFiles -Root $siblingRootParent -LibName 'harness-ui.ps1' -ExcludeNames @('HarnessHelpers.Tests.ps1'))
    $siblingFindings = @(Get-DuplicateHelperFindings -Files @($siblingPaths | ForEach-Object { Join-Path $siblingRootParent $_ }) -SharedNames $script:sharedNames)
    Assert-True ($siblingPaths.Count -eq 1 -and $siblingPaths[0] -eq 'lib/sibling-consumer.ps1') 'consumer discovery reaches a consumer inside lib/ and keys it by its relative path'
    Assert-True (@(Get-MissingLibFindings -File $siblingConsumerFixture -LibName 'harness-ui.ps1').Count -eq 0) 'lib guard accepts the sibling spelling a consumer inside lib/ uses'
    Assert-True ($siblingFindings.Count -eq 1 -and $siblingFindings[0] -like 'sibling-consumer.ps1:*defines shared helper Shot*') 'full guard catches a planted duplicate in a consumer inside lib/'
    $siblingNestedFixture = Join-Path $siblingRoot 'sibling-nested.ps1'
    [System.IO.File]::WriteAllText($siblingNestedFixture, "function Never-Called { . `"`$PSScriptRoot/harness-ui.ps1`" }`n")
    Assert-True (@(Get-MissingLibFindings -File $siblingNestedFixture -LibName 'harness-ui.ps1').Count -eq 1) 'lib guard refuses a sibling-spelled dot-source nested in a function'
    $siblingPathsAfter = @(Get-LibConsumerFiles -Root $siblingRootParent -LibName 'harness-ui.ps1' -ExcludeNames @('HarnessHelpers.Tests.ps1'))
    Assert-True ($siblingPathsAfter.Count -eq 1 -and $siblingPathsAfter[0] -eq 'lib/sibling-consumer.ps1') 'consumer discovery leaves out a file whose only sibling-spelled dot-source is nested'
    # The library is not its own consumer: it does not load its own name.
    Assert-True (@(Get-LibConsumerFiles -Root $PSScriptRoot -LibName 'seam-geometry.ps1' -ExcludeNames @('HarnessHelpers.Tests.ps1')) -notcontains 'lib/seam-geometry.ps1') 'a library is not discovered as a consumer of itself'
    Assert-True (@(Get-ShotPidDesktopScopeFindings -File $goodScopeFixture).Count -eq 0) 'desktop-scope guard accepts -DesktopScope Current'
    Assert-True (@(Get-ShotPidDesktopScopeFindings -File $badScopeFixture).Count -eq 1) 'desktop-scope guard rejects a bare Shot-Pid call'
}
finally {
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Remove-Item -LiteralPath $OutDir -Recurse -Force -ErrorAction SilentlyContinue

if ($script:fails -gt 0) {
    Write-Host "HARNESS HELPERS TESTS FAILED: $($script:fails) failure(s)" -ForegroundColor Red
    exit 1
}
Write-Host 'HARNESS HELPERS TESTS OK' -ForegroundColor Green
exit 0
