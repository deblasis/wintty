# Read-only UI helpers shared by the desktop harnesses: UIA element lookup
# and full-window screenshots. The harnesses load this after their own
# Add-Type lines and after lib/seam-client.ps1 (Shot and Shot-Pid use
# Get-SeamWinUiWindows; Get-UiaRoot takes the raw handle so a harness with
# its own P/Invoke wrapper can use it without loading seam-client).
#
# Every function keeps the caller's $OutDir: it is read from the calling
# script's scope, the same way each harness's own local helper read it.

function Get-UiaRoot {
    param(
        [Parameter(Mandatory)][int64]$Hwnd64,
        [switch]$Quiet
    )
    try {
        return [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Hwnd64)
    }
    catch {
        if ($Quiet) { return $null }
        throw
    }
}

function Find-Name($Root, [string]$Name) {
    if ($null -eq $Root) { return $null }
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::NameProperty, $Name)
    return $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
}

function Find-ById($Root, [string]$Id) {
    if ($null -eq $Root) { return $null }
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    return $Root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
}

function Wait-Name([int64]$Hwnd64, [string]$Name, [int]$Ms = 3000) {
    $deadline = (Get-Date).AddMilliseconds($Ms)
    do {
        $el = Find-Name (Get-UiaRoot $Hwnd64) $Name
        if ($null -ne $el) { return $el }
        Start-Sleep -Milliseconds 120
    } while ((Get-Date) -lt $deadline)
    return $null
}

function Wait-UiaById([int64]$Hwnd64, [string]$Id, [int]$Ms = 3000) {
    $deadline = (Get-Date).AddMilliseconds($Ms)
    while ((Get-Date) -lt $deadline) {
        $el = Find-ById (Get-UiaRoot $Hwnd64) $Id
        if ($null -ne $el) { return $el }
        Start-Sleep -Milliseconds 120
    }
    return $null
}

function Get-ListItemAncestor($El) {
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $cur = $El
    while ($null -ne $cur) {
        try {
            if ($cur.Current.ControlType.ProgrammaticName -eq 'ControlType.ListItem') { return $cur }
        }
        catch { return $El }
        $cur = $walker.GetParent($cur)
    }
    return $El
}

function Invoke-El($El, [string]$What, [int]$SettleMs = 400) {
    if ($null -eq $El) { throw "HARVEST_MISS: no UIA element for $What" }
    $El.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Write-Host "invoke $What"
    if ($SettleMs -gt 0) { Start-Sleep -Milliseconds $SettleMs }
}

function ConvertTo-ShotSlug([AllowEmptyString()][string]$Title) {
    $safe = ($Title -replace '[^A-Za-z0-9]+', '-').Trim('-')
    if (-not $safe) { return 'untitled' }
    return $safe
}

function Format-Rgb($Color) {
    if ($null -ne $Color -and $null -ne $Color.PSObject.Properties['R']) {
        $r = $Color.R; $g = $Color.G; $b = $Color.B
    }
    else {
        $r = $Color[0]; $g = $Color[1]; $b = $Color[2]
    }
    return ('#{0:X2}{1:X2}{2:X2}' -f $r, $g, $b)
}

function Format-RgbCsv($Color) {
    if ($null -ne $Color -and $null -ne $Color.PSObject.Properties['R']) {
        $r = $Color.R; $g = $Color.G; $b = $Color.B
    }
    else {
        $r = $Color[0]; $g = $Color[1]; $b = $Color[2]
    }
    return ('{0},{1},{2}' -f $r, $g, $b)
}

# A shot target is either a numeric hwnd or a seam session carrying Hwnd64.
# Start-SeamSession returns a Hashtable holding Hwnd64 as a key; some callers
# pass a pscustomobject with it as a property. Both spellings resolve here.
function Get-ShotHwnd64($Target) {
    if ($null -eq $Target) { return [int64]0 }
    if ($Target -is [ValueType] -or $Target -is [string]) { return [int64]$Target }
    if ($Target -is [System.Collections.IDictionary]) {
        if ($Target.Contains('Hwnd64')) { return [int64]$Target['Hwnd64'] }
        return [int64]$Target
    }
    $hwnd = $Target.PSObject.Properties['Hwnd64']
    if ($null -ne $hwnd) { return [int64]$hwnd.Value }
    return [int64]$Target
}

# $Target is either an hwnd (int64/uint32/...) or a seam session carrying
# Hwnd64. A missing rect returns silently unless -ThrowOnMiss asks for the
# loud HARVEST_MISS the pixel oracles use.
function Shot {
    param(
        $Target,
        [Parameter(Mandatory)][string]$Name,
        [switch]$ThrowOnMiss,
        [switch]$PassThru,
        [switch]$Log,
        [switch]$LogTitle,
        [switch]$LogSaved,
        [switch]$Flat,
        [switch]$AssertClear
    )
    $hwnd64 = Get-ShotHwnd64 $Target
    $rc = [SeamWin]::RectOf($hwnd64)
    if ($null -eq $rc) {
        if ($ThrowOnMiss) { throw "HARVEST_MISS: degenerate rect for $Name" }
        return
    }
    if ($AssertClear) {
        Assert-WinttyCaptureClear -Hwnd64 $hwnd64 -X $rc.L -Y $rc.T -Width $rc.W -Height $rc.Hh -What "the shot '$Name'" -Raise
    }
    $bmp = [System.Drawing.Bitmap]::new($rc.W, $rc.Hh)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.CopyFromScreen($rc.L, $rc.T, 0, 0, $bmp.Size)
        $path = if ($Flat) { Join-Path $OutDir "$Name.png" } else { Join-Path $OutDir "shots\$Name.png" }
        $dir = Split-Path -Parent $path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        $bmp.Save($path)
    }
    finally {
        $g.Dispose()
        $bmp.Dispose()
    }
    if ($Log) { Write-Host "shot $Name $($rc.W)x$($rc.Hh)" }
    if ($LogTitle) { Write-Host "shot $Name $($rc.W)x$($rc.Hh) title=$([SeamWin]::TitleOf([SeamWin]::P($hwnd64)))" }
    if ($LogSaved) { Write-Host "saved $Name ($($rc.W)x$($rc.Hh))" }
    if ($PassThru) { return $path }
}

function Save-Shot {
    param(
        $Target,
        [Parameter(Mandatory)][string]$Name,
        [switch]$Flat,
        [switch]$LogSaved,
        [switch]$ThrowOnMiss,
        [switch]$AssertClear,
        [switch]$PassThru
    )
    if ($null -eq $Target) { return }
    $isDictionary = $Target -is [System.Collections.IDictionary]
    $hasHwnd = if ($isDictionary) { $Target.Contains('Hwnd64') }
               else { $null -ne $Target.PSObject.Properties['Hwnd64'] }
    $hasBmp = if ($isDictionary) { $Target.Contains('Bmp') }
              else { $null -ne $Target.PSObject.Properties['Bmp'] }
    if ($Target -isnot [ValueType] -and -not $hasHwnd -and $hasBmp) {
        $bmp = if ($isDictionary) { $Target['Bmp'] } else { $Target.Bmp }
        $path = if ($Flat) { Join-Path $OutDir "$Name.png" } else { Join-Path $OutDir "shots\$Name.png" }
        $dir = Split-Path -Parent $path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        $bmp.Save($path)
        if ($PassThru) { return $path }
        return
    }
    Shot $Target $Name -Flat:$Flat -LogSaved:$LogSaved -ThrowOnMiss:$ThrowOnMiss `
        -AssertClear:$AssertClear -PassThru:$PassThru
}

# The process's visible WinUI top-level windows on the CALLING THREAD'S
# desktop, largest first: Hwnd64, Title, Area. Get-SeamWinUiWindows walks every
# desktop of the window station and answers for an app on a private desktop
# too; this one is the narrower read a harness that launched on the default
# desktop uses when it must not pick up windows from another one.
function Get-WinUiWindows([uint32]$ProcId) {
    $hits = [System.Collections.Generic.List[object]]::new()
    $cb = [SeamWin+EnumProc]{
        param($h, $lp)
        [uint32]$owner = 0; [void][SeamWin]::GetWindowThreadProcessId($h, [ref]$owner)
        if ($owner -ne $ProcId -or -not [SeamWin]::IsWindowVisible($h)) { return $true }
        if ([SeamWin]::ClassOf($h) -ne 'WinUIDesktopWin32WindowClass') { return $true }
        $hwnd64 = $h.ToInt64()
        $rc = [SeamWin]::RectOf($hwnd64)
        if ($null -eq $rc) { return $true }
        $hits.Add([pscustomobject]@{ Hwnd64 = $hwnd64; Title = [SeamWin]::TitleOf($h); Area = ($rc.W * $rc.Hh) })
        return $true
    }
    [void][SeamWin]::EnumWindows($cb, [IntPtr]::Zero)
    return $hits | Sort-Object Area -Descending
}

# The element named $Name under the process's visible top-level windows, on
# the calling desktop. Every window is walked, so when more than one holds a
# match the LAST one enumerated answers - the rule the harness this came from
# relied on. Unlike Get-WinUiWindows this asks nothing about class or rect:
# the caller is hunting a named control that may sit on a small window.
function Find-NameOnPid([uint32]$ProcId, [string]$Name) {
    $script:foundNameOnPid = $null
    $cb = [SeamWin+EnumProc]{
        param($h, $lp)
        [uint32]$owner = 0; [void][SeamWin]::GetWindowThreadProcessId($h, [ref]$owner)
        if ($owner -ne $ProcId -or -not [SeamWin]::IsWindowVisible($h)) { return $true }
        try {
            $el = Find-Name ([System.Windows.Automation.AutomationElement]::FromHandle($h)) $Name
            if ($null -ne $el) { $script:foundNameOnPid = $el }
        }
        catch { }
        return $true
    }
    [void][SeamWin]::EnumWindows($cb, [IntPtr]::Zero)
    return $script:foundNameOnPid
}

# -DesktopScope says which read answers 'this process's windows':
#   All      every desktop of the window station (Get-SeamWinUiWindows), the
#            default and what every harness that never passed the switch used
#   Current  only the calling desktop (Get-WinUiWindows)
function Shot-Pid {
    param(
        [uint32]$ProcId,
        [string]$Prefix,
        [ValidateSet('All', 'Current')][string]$DesktopScope = 'All',
        [switch]$ThrowOnMiss,
        [switch]$LogTitle,
        [switch]$LogCount
    )
    $windows = if ($DesktopScope -eq 'Current') { @(Get-WinUiWindows $ProcId) } else { @(Get-SeamWinUiWindows $ProcId) }
    $i = 0
    foreach ($w in $windows) {
        $safe = ConvertTo-ShotSlug $w.Title
        Shot $w.Hwnd64 ("{0}-{1}-{2}" -f $Prefix, $i, $safe) `
            -ThrowOnMiss:$ThrowOnMiss -LogTitle:$LogTitle
        $i++
    }
    if ($LogCount) { Write-Host "pid windows: $i" }
}

function Get-WindowShot {
    param(
        [Parameter(Mandatory)][int64]$Hwnd64,
        [string]$SavePath = '',
        [string]$MissMessage = 'HARVEST_MISS: degenerate window rect'
    )
    $rc = [SeamWin]::RectOf($Hwnd64)
    if ($null -eq $rc) { throw $MissMessage }
    Assert-WinttyCaptureClear -Hwnd64 $Hwnd64 -X $rc.L -Y $rc.T -Width $rc.W -Height $rc.Hh -What 'the window shot' -Raise
    $bmp = New-Object System.Drawing.Bitmap $rc.W, $rc.Hh
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($rc.L, $rc.T, 0, 0, $bmp.Size)
    $g.Dispose()
    if ($SavePath) { $bmp.Save($SavePath) }
    return [pscustomobject]@{ Bmp = $bmp; L = $rc.L; T = $rc.T }
}

# Select a navigation item in the Settings window. Selection or a loud miss -
# no click fallback, same rule as Invoke-El.
function Select-Nav($root, [string]$name) {
    $el = Find-Name $root $name
    if ($null -eq $el) { throw "HARVEST_MISS: nav '$name'" }
    $pat = $el.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
    $pat.Select()
    Write-Host "select $name"
    Start-Sleep -Milliseconds 700
}

# Wait for the Settings window the process opened beside its main window.
function Wait-SettingsWindow([uint32]$ProcId, [int64]$MainHwnd) {
    $dl = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $dl) {
        $w = @(Get-WinUiWindows $ProcId | Where-Object {
            $_.Hwnd64 -ne $MainHwnd -and $_.Title -match 'Settings'
        })
        if ($w.Count -gt 0) { return $w[0] }
        Start-Sleep -Milliseconds 200
    }
    $titles = @(Get-WinUiWindows $ProcId | ForEach-Object { $_.Title })
    throw "HARVEST_MISS: no Settings window (Open Config probably shelled the file). titles=$($titles -join '|')"
}

# Where a capture named $Label is saved: directly under $OutDir with -Flat,
# under shots/ otherwise.
function Get-WindowCapturePath([string]$Label, [switch]$Flat) {
    if ($Flat) { return (Join-Path $OutDir "$Label.png") }
    return (Join-Path $OutDir "shots\$Label.png")
}

# The window rect a capture samples, as a fresh PSCustomObject: L, T, W, Hh.
# [SeamWin]::RectOf answers null for a window with no usable rect.
function Get-WindowCaptureRect([long]$Hwnd64) {
    $rc = [SeamWin]::RectOf($Hwnd64)
    if ($null -eq $rc) { return $null }
    return [pscustomobject]@{ L = $rc.L; T = $rc.T; W = $rc.W; Hh = $rc.Hh }
}

# One capture of the app window, refusing outright if anything is on top of
# it: a verdict read out of somebody else's pixels is worse than no verdict.
# -ProbeClass names the caller's [*Win] P/Invoke class whose PidAt answers
# which process owns a screen point; the 5x5 probe grid must all belong to
# $ProcId. -Flat saves directly under $OutDir instead of shots/.
# -MissMessage replaces the degenerate-rect wording, and -OcclusionMessage
# replaces the occlusion wording (receives $Label, $Px, $Py, $Owner, $ProcId).
function New-WindowCapture {
    param(
        [Parameter(Mandatory)][long]$Hwnd64,
        [Parameter(Mandatory)][uint32]$ProcId,
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$ProbeClass,
        [switch]$Flat,
        [string]$MissMessage = '',
        [scriptblock]$OcclusionMessage = $null
    )
    $rc = Get-WindowCaptureRect $Hwnd64
    if ($null -eq $rc) {
        if ($MissMessage) { throw $MissMessage }
        throw "HARNESS: degenerate window rect for '$Label'"
    }
    $probe = [type]$ProbeClass
    for ($gx = 1; $gx -le 5; $gx++) {
        for ($gy = 1; $gy -le 5; $gy++) {
            $px = [int]($rc.L + $rc.W * $gx / 6.0)
            $py = [int]($rc.T + $rc.Hh * $gy / 6.0)
            $owner = $probe::PidAt($px, $py)
            if ($owner -ne $ProcId) {
                if ($null -ne $OcclusionMessage) {
                    throw (& $OcclusionMessage $Label $px $py $owner $ProcId)
                }
                throw ("HARNESS: at '{0}' the point {1},{2} inside the window belongs to pid {3}, not to the app under test (pid {4})" -f
                    $Label, $px, $py, $owner, $ProcId)
            }
        }
    }
    $bmp = New-Object System.Drawing.Bitmap $rc.W, $rc.Hh
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($rc.L, $rc.T, 0, 0, $bmp.Size)
    $g.Dispose()
    $bmp.Save((Get-WindowCapturePath $Label -Flat:$Flat))
    return [pscustomobject]@{ Bmp = $bmp; L = $rc.L; T = $rc.T; W = $rc.W; H = $rc.Hh }
}

function Invoke-Chord {
    param(
        $Session,
        [Parameter(Mandatory)][int]$Key,
        [switch]$Plain
    )
    [void](Invoke-SeamCommand $Session @{ op = 'focus'; target = 'frame' })
    $r = Invoke-SeamCommand $Session @{ op = 'chord'; key = $Key; ctrl = $true; shift = -not $Plain.IsPresent }
    if (-not $r.dispatched) {
        throw ("HARVEST_MISS: chord 0x{0:X2} was not dispatched (focus was '{1}')" -f $Key, $r.focus)
    }
}

function Open-Palette {
    param($Session)
    [void](Invoke-SeamCommand $Session @{ op = 'focus'; target = 'frame' })
    $r = Invoke-SeamCommand $Session @{ op = 'chord'; key = 0x50; ctrl = $true; shift = $true }
    if (-not $r.dispatched) {
        throw "HARVEST_MISS: the palette chord was not dispatched (focus was '$($r.focus)')"
    }
    Start-Sleep -Milliseconds 400
}

function Set-PaletteFilter {
    param(
        [Parameter(Mandatory)][int64]$Hwnd64,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [switch]$Log,
        [string]$MissingMessage = 'HARVEST_MISS: no SearchBox in the palette'
    )
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'SearchBox')
    $edit = (Get-UiaRoot $Hwnd64).FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
    if ($null -eq $edit) { throw $MissingMessage }
    $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($Text)
    if ($Log) { Write-Host "filter '$Text'" }
    Start-Sleep -Milliseconds 350
}

function Invoke-PaletteRow {
    param(
        [Parameter(Mandatory)][int64]$Hwnd64,
        [Parameter(Mandatory)][string]$Filter,
        [Parameter(Mandatory)][string]$Title
    )
    Set-PaletteFilter $Hwnd64 $Filter -Log
    $el = Wait-Name $Hwnd64 $Title 1500
    if ($null -eq $el) { throw "HARVEST_MISS: palette row '$Title' not found after filter '$Filter'" }
    Invoke-El (Get-ListItemAncestor $el) $Title
    Start-Sleep -Milliseconds 1200
}

function Invoke-PaletteCommand {
    param(
        $Session,
        [Parameter(Mandatory)][int64]$Hwnd64,
        [Parameter(Mandatory)][string]$Filter,
        [Parameter(Mandatory)][string]$Title,
        [switch]$LogFilter,
        [int]$RowTimeoutMs = 1500,
        [int]$RowPollMs = 120,
        [string]$SearchBoxMiss = 'HARVEST_MISS: no SearchBox in the palette',
        [string]$RowMiss = ''
    )
    Open-Palette $Session
    Set-PaletteFilter $Hwnd64 $Filter -Log:$LogFilter -MissingMessage $SearchBoxMiss
    $el = $null
    if ($RowPollMs -eq 120 -and $RowTimeoutMs -eq 1500) {
        $el = Wait-Name $Hwnd64 $Title $RowTimeoutMs
    }
    else {
        $deadline = (Get-Date).AddMilliseconds($RowTimeoutMs)
        while ((Get-Date) -lt $deadline -and $null -eq $el) {
            $el = Find-Name (Get-UiaRoot $Hwnd64) $Title
            Start-Sleep -Milliseconds $RowPollMs
        }
    }
    if ($null -eq $el) {
        if ($RowMiss) { throw $RowMiss }
        throw "HARVEST_MISS: palette row '$Title' not found after filter '$Filter'"
    }
    Invoke-El (Get-ListItemAncestor $el) $Title
    Start-Sleep -Milliseconds 1200
}
