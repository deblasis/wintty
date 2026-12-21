# Pane-geometry helpers shared by the birth (seam-initial-size.ps1) and
# session-resumption (seam-session-resume.ps1) harnesses. Each consumer
# dot-sources this after lib/seam-client.ps1 and defines the same floor and
# wrap-signature constants ($MinCols, $MinRows, $WrapRunLimit), which these
# helpers read from the calling script's scope, the same way lib/harness-ui.ps1
# reads the caller's $OutDir.

function Read-Size($s, [int]$Index) {
    $r = Invoke-SeamCommand $s @{ op = 'surface-size'; index = $Index }
    foreach ($field in 'live', 'scale') {
        if ($null -eq $r.PSObject.Properties[$field]) { throw "HARNESS: the seam no longer reports '$field'" }
    }
    if ($r.live) {
        foreach ($field in 'spawnCols', 'spawnRows', 'spawnWidthPx', 'spawnHeightPx', 'cols', 'rows', 'widthPx', 'heightPx', 'cellWidthPx', 'cellHeightPx') {
            if ($null -eq $r.PSObject.Properties[$field]) { throw "HARNESS: the seam no longer reports '$field'" }
        }
    }
    return $r
}

# A leaf's own viewport, off the cell grid. leaf=-1 reads the active
# leaf, which after a split is the newborn. "no live surface" is a
# documented transient (the surface spawns asynchronously; surface-size
# answers live=false gracefully but screen-text errors on it), so it
# retries within a short budget rather than failing the scenario
# outright.
function Read-Screen($s, [int]$Index, [int]$Leaf) {
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ($true) {
        try {
            return Invoke-SeamCommand $s @{ op = 'screen-text'; index = $Index; leaf = $Leaf }
        }
        catch {
            if ($_.Exception.Message -notmatch 'no live surface' -or
                [DateTime]::UtcNow -ge $deadline) {
                # Self-describing failure: the surface-state readback says
                # WHICH stuck state the pane is in (never measured, gave
                # up, or still retrying), so the row's error is the
                # diagnosis instead of a blind PRODUCT_FAIL.
                if ($_.Exception.Message -match 'no live surface') {
                    $st = $null
                    try { $st = Invoke-SeamCommand $s @{ op = 'surface-state'; index = $Index; leaf = $Leaf } } catch { }
                    if ($st) {
                        throw ("{0} [surface-state: live={1} attempted={2} retriesLeft={3} panel={4}x{5}]" -f `
                            $_.Exception.Message, $st.hasSurface, $st.attempted, $st.retriesLeft, $st.panelW, $st.panelH)
                    }
                }
                throw
            }
            Start-Sleep -Milliseconds 250
        }
    }
}

# The pane's settled size: read until two reads a second apart agree, so a
# layout pass still in flight is not taken for the answer. The budget is
# the profile kind's settle budget - never a uniform constant.
function Get-Settled($s, [int]$Index, [int]$BudgetSec = 15) {
    $prev = $null
    $r = $null
    $deadline = (Get-Date).AddSeconds($BudgetSec)
    while ((Get-Date) -lt $deadline) {
        $r = Read-Size $s $Index
        if ($r.live -and $prev -and $prev.live -and $prev.widthPx -eq $r.widthPx -and $prev.heightPx -eq $r.heightPx) { break }
        $prev = $r
        Start-Sleep -Milliseconds 1000
    }
    if (-not $r.live) { throw "HARNESS: tab $Index never got a live surface inside ${BudgetSec}s" }
    return $r
}

function Format-Pane($r) {
    return "pty $($r.spawnCols)x$($r.spawnRows) ($($r.spawnWidthPx)x$($r.spawnHeightPx) px), pane $($r.cols)x$($r.rows) ($($r.widthPx)x$($r.heightPx) px)"
}

function Format-Screen([string]$Text) {
    return ((($Text -split "`n") | Where-Object { $_.TrimEnd() -ne '' } | Select-Object -First 6) -join ' | ')
}

# The #1159 equality oracle: the pty started at the pane's size. The
# GRID must match exactly (born at the settled grid is the claim).
#
# By default the PIXEL axes must match exactly too, which is the rule the
# resume harness judges restored panes by. -AllowCellSlack carries the birth
# harness's tolerance instead: the PIXEL axes may differ by under one cell
# each way - a pane created at the window's pre-DWM-settle extent holds a
# delta the grid cannot see (a 4px height overshoot at a ~21px cell), and the
# settled pane reports the settled extent, so an exact-pixel equality would
# fail a healthy launch pane whose creation fired at the first sizing pass.
function Test-Pane {
    param(
        [string]$What,
        $r,
        [switch]$AllowCellSlack
    )
    if ($r.spawnCols -ne $r.cols -or $r.spawnRows -ne $r.rows) {
        return "${What}: $(Format-Pane $r)"
    }
    if (-not $AllowCellSlack) {
        if ($r.spawnWidthPx -ne $r.widthPx -or $r.spawnHeightPx -ne $r.heightPx) {
            return "${What}: $(Format-Pane $r)"
        }
        return $null
    }
    $cellW = if ($r.cellWidthPx -gt 0) { [double]$r.cellWidthPx } else { 10 }
    $cellH = if ($r.cellHeightPx -gt 0) { [double]$r.cellHeightPx } else { 20 }
    if ([math]::Abs([double]$r.spawnWidthPx - [double]$r.widthPx) -ge $cellW -or
        [math]::Abs([double]$r.spawnHeightPx - [double]$r.heightPx) -ge $cellH) {
        return "${What}: $(Format-Pane $r)"
    }
    return $null
}

# The longest run of consecutive one-character lines in a screen.
function Count-OneCharRun([string]$Text) {
    $run = 0
    $worst = 0
    foreach ($line in ($Text -split "`n")) {
        if ($line.TrimEnd().Length -eq 1) { $run++; if ($run -gt $worst) { $worst = $run } }
        else { $run = 0 }
    }
    return $worst
}

# The I-3 signature: one-character-per-line wrap while the grid is wider
# than one column. This is a signature detector, not a wrapping
# assertion; cols <= 1 is the floor's finding, not this one.
function Test-OneCharWrap([string]$What, [string]$Text, [int]$Cols) {
    if ($Cols -le 1) { return $null }
    $worst = Count-OneCharRun $Text
    if ($worst -ge $WrapRunLimit) {
        return "${What}: ${worst} consecutive one-character lines at cols ${Cols}: the one-char-per-line wrap signature (I-3)"
    }
    return $null
}

# The absolute-floor oracle on one pane: settled AND creation size meet
# the floor, and the screen carries no wrap signature. The creation-side
# floor applies to every pane however late it is read - a pane BORN
# degenerate and resized wider afterwards still shows its degenerate
# spawn size, which is exactly the #1262 shape. The #1159 EQUALITY is
# UNCONDITIONAL: the pane under test's pty must have started at its
# settled size, because every pane this function judges directly was read
# at its own birth. The only exception is spelled out loud below
# (-PaneWasResizedAfterBirth) for split leaves that a later split in the
# chain resized after their birth: their creation size stays the
# historical one, which is correct product behavior. A call site cannot
# lose the equality by forgetting an argument - omitting the switch IS
# the check.
#
# -AllowCellSlack forwards the birth harness's pixel tolerance to Test-Pane;
# omitting it keeps Test-Pane's exact-pixel equality.
function Test-Newborn {
    param(
        [string]$What,
        $r,
        [string]$ScreenText,
        [switch]$PaneWasResizedAfterBirth,
        [switch]$AllowCellSlack
    )
    $fails = @()
    if ([int]$r.cols -lt $MinCols -or [int]$r.rows -lt $MinRows) {
        $fails += "${What}: settled at $($r.cols)x$($r.rows), floor is ${MinCols}x${MinRows} (I-1)"
    }
    if ([int]$r.spawnCols -lt $MinCols -or [int]$r.spawnRows -lt $MinRows) {
        $fails += "${What}: born at $($r.spawnCols)x$($r.spawnRows), floor is ${MinCols}x${MinRows} (I-1, creation size)"
    }
    if (-not $PaneWasResizedAfterBirth -and ($f = Test-Pane $What $r -AllowCellSlack:$AllowCellSlack)) { $fails += $f }
    if ($f = Test-OneCharWrap $What $ScreenText ([int]$r.cols)) { $fails += $f }
    return $fails
}

# Wait until the pane's own program output is on screen, in either shape
# a grid can hold it: the marker as a line (sane grid) or its vertical
# wrap (the #1262 shape - at least 8 one-char lines means output landed
# and wrapped). 8 is deliberately below the $WrapRunLimit=10 signature
# Test-Newborn flags: arrival versus defect, so a marker-less 8-9 run
# returns here and the oracle still judges it non-signature. $null when
# nothing arrived inside the budget.
function Wait-PaneOutput($s, [int]$Index, [int]$Leaf, [string]$Marker, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $screen = Read-Screen $s $Index $Leaf
        # Whitespace stripped before the match: a marker wrapped across
        # lines at the pane's own width (or one char per line in the
        # degenerate case) is still the marker's bytes on screen.
        if ((("$($screen.text)" -replace '\s', '') -like "*$Marker*")) { return $screen }
        if ((Count-OneCharRun $screen.text) -ge 8) { return $screen }
        Start-Sleep -Milliseconds 250
    }
    return $null
}
