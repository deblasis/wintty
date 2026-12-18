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
    'Get-UiaRoot', 'Find-Name', 'Find-ById', 'Wait-Name',
    'Get-ListItemAncestor', 'Invoke-El', 'ConvertTo-ShotSlug', 'Shot', 'Shot-Pid'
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

# ---- UIA lookup --------------------------------------------------------------

function New-FakeUiaRoot([string]$NameValue, [string]$IdValue) {
    $root = [pscustomobject]@{
        Match = [pscustomobject]@{ Found = $true }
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

# ---- screenshots (null-rect branches) ---------------------------------------

$OutDir = Join-Path ([System.IO.Path]::GetTempPath()) ('harness-helpers-' + [guid]::NewGuid().ToString('N'))
Assert-True ($null -eq (Shot 0 'missing-rect')) 'Shot returns silently for a missing rect'
Assert-True ($null -eq (Shot ([pscustomobject]@{ Hwnd64 = 0 }) 'missing-rect')) 'Shot accepts a seam session target'
Assert-Throws { Shot 0 'missing-rect' -ThrowOnMiss } '*HARVEST_MISS: degenerate rect for missing-rect*' 'Shot -ThrowOnMiss reports a missing rect'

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
    'frame-style-fuzz.ps1'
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
    Assert-True (@(Get-DuplicateHelperFindings -Files @($cleanFixture) -SharedNames $script:sharedNames).Count -eq 0) 'duplicate guard passes a clean fixture'
    $planted = @(Get-DuplicateHelperFindings -Files @($dirtyFixture) -SharedNames $script:sharedNames)
    Assert-True ($planted.Count -eq 1 -and $planted[0] -like 'dirty.ps1:*defines shared helper Shot*') 'duplicate guard catches a planted Shot definition'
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
