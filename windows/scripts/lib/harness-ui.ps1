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
        [switch]$AssertClear
    )
    $hwnd64 = if ($Target -is [ValueType]) { [int64]$Target }
              elseif ($null -ne $Target -and $null -ne $Target.PSObject.Properties['Hwnd64']) { [int64]$Target.Hwnd64 }
              else { [int64]$Target }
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
        $path = Join-Path $OutDir "shots\$Name.png"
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
    if ($PassThru) { return $path }
}

function Shot-Pid([uint32]$ProcId, [string]$Prefix) {
    $i = 0
    foreach ($w in @(Get-SeamWinUiWindows $ProcId)) {
        $safe = ConvertTo-ShotSlug $w.Title
        Shot $w.Hwnd64 ("{0}-{1}-{2}" -f $Prefix, $i, $safe)
        $i++
    }
}
