#requires -Version 7
<#
    Tests for lib/harness-ui.ps1 and lib/harness-results.ps1, plus the AST
    guard that migrated harnesses keep calling the shared helpers instead of
    growing local copies again.

    Plain asserts, no Pester, run directly (exit 0 green, 1 red):

        pwsh -NoProfile -File windows/scripts/HarnessHelpers.Tests.ps1

    No Wintty is launched and no desktop is required: the UIA cases use
    stand-in roots, the shot cases stop at hwnd 0, and Add-Result writes into
    the test's own $script:Results list.
#>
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

# ---- exports -----------------------------------------------------------------

$expectedUi = @(
    'Get-UiaRoot', 'Find-Name', 'Find-ById', 'Wait-Name', 'Wait-UiaById',
    'Get-ListItemAncestor', 'Invoke-El', 'ConvertTo-ShotSlug', 'Shot', 'Shot-Pid',
    'Save-Shot', 'Get-WindowShot', 'Format-Rgb', 'Format-RgbCsv',
    'Invoke-Chord', 'Open-Palette', 'Set-PaletteFilter', 'Invoke-PaletteRow', 'Invoke-PaletteCommand'
)
$expectedResults = @('Add-Result')
foreach ($name in @($expectedUi + $expectedResults)) {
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
Assert-True ($null -eq (Shot 0 'missing-rect')) 'Shot returns silently for a missing rect'
Assert-True ($null -eq (Shot ([pscustomobject]@{ Hwnd64 = 0 }) 'missing-rect')) 'Shot accepts a seam session target'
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
}
finally { $bmp.Dispose() }
Assert-True ($null -eq (Save-Shot $null 'nothing')) 'Save-Shot ignores a null target'
Assert-True ($null -eq (Save-Shot 0 'missing-rect')) 'Save-Shot returns silently for a missing rect'
Assert-Throws { Save-Shot 0 'missing-rect' -ThrowOnMiss } '*HARVEST_MISS: degenerate rect for missing-rect*' 'Save-Shot -ThrowOnMiss reports a missing rect'
Assert-Throws { Get-WindowShot 0 } '*HARVEST_MISS: degenerate window rect*' 'Get-WindowShot reports a missing rect'
Assert-Throws { Get-WindowShot 0 -MissMessage 'HARVEST_MISS: the window has no usable rect' } '*the window has no usable rect*' 'Get-WindowShot takes the miss message the caller used'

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

# ---- AST guard: no local copies in migrated harnesses ------------------------

$script:sharedNames = @($expectedUi + $expectedResults)

function Get-DuplicateHelperFindings([string[]]$Files, [string[]]$SharedNames) {
    $findings = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $Files) {
        if (-not (Test-Path -LiteralPath $file)) {
            $findings.Add("missing file: $file")
            continue
        }
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) {
            $findings.Add("$([System.IO.Path]::GetFileName($file)): parse error: $($errors[0].Message)")
            continue
        }
        foreach ($fn in @($ast.FindAll({
                    param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst]
                }, $true))) {
            if ($SharedNames -contains $fn.Name) {
                $findings.Add("$([System.IO.Path]::GetFileName($file)):$($fn.Extent.StartLineNumber) defines shared helper $($fn.Name)")
            }
        }
    }
    return $findings.ToArray()
}

function Get-MissingLibFindings([string]$File, [string]$LibName) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { return @("$([System.IO.Path]::GetFileName($File)): parse error") }
    $wanted = "lib/$LibName"
    foreach ($cmd in @($ast.FindAll({
                param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
                    $n.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot
            }, $true))) {
        if ($cmd.Extent.Text -like "*$wanted*") { return @() }
    }
    return @("$([System.IO.Path]::GetFileName($File)) does not dot-source $wanted")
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
    'seam-session-resume.ps1'
)

$uiPaths = @($script:migratedUi | ForEach-Object { Join-Path $PSScriptRoot $_ })
$resultPaths = @($script:migratedResults | ForEach-Object { Join-Path $PSScriptRoot $_ })
$dups = @(Get-DuplicateHelperFindings -Files @($uiPaths + $resultPaths) -SharedNames $script:sharedNames)
Assert-True ($dups.Count -eq 0) ("migrated scripts define no shared helper again: " + ($dups -join '; '))
foreach ($path in $uiPaths) {
    $missing = @(Get-MissingLibFindings -File $path -LibName 'harness-ui.ps1')
    Assert-True ($missing.Count -eq 0) ("$([System.IO.Path]::GetFileName($path)) dot-sources lib/harness-ui.ps1")
}
foreach ($path in $resultPaths) {
    $missing = @(Get-MissingLibFindings -File $path -LibName 'harness-results.ps1')
    Assert-True ($missing.Count -eq 0) ("$([System.IO.Path]::GetFileName($path)) dot-sources lib/harness-results.ps1")
}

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
    Assert-True (@(Get-DuplicateHelperFindings -Files @($cleanFixture) -SharedNames $script:sharedNames).Count -eq 0) 'duplicate guard passes a clean fixture'
    $planted = @(Get-DuplicateHelperFindings -Files @($dirtyFixture) -SharedNames $script:sharedNames)
    Assert-True ($planted.Count -eq 1 -and $planted[0] -like 'dirty.ps1:*defines shared helper Shot*') 'duplicate guard catches a planted Shot definition'
    $plantedPalette = @(Get-DuplicateHelperFindings -Files @($dirtyPaletteFixture) -SharedNames $script:sharedNames)
    Assert-True ($plantedPalette.Count -eq 2 -and @($plantedPalette | Where-Object { $_ -like '*defines shared helper Format-Rgb*' }).Count -eq 1 -and @($plantedPalette | Where-Object { $_ -like '*defines shared helper Invoke-PaletteCommand*' }).Count -eq 1) 'duplicate guard catches planted palette and colour helpers'
    Assert-True (@(Get-MissingLibFindings -File $dirtyFixture -LibName 'harness-results.ps1').Count -eq 1) 'lib guard catches a missing dot-source'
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
