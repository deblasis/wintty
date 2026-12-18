# Shared result-row and scenario helpers for the seam harnesses. Add-Result
# appends to the caller's $script:Results list (a dot-sourced function's
# $script: scope is the script that loaded it), prints the row in the suite's
# PASS/FAIL shape, and leaves the JSON serialisation to each harness's own
# result file.
#
# The two scenario wrappers read the calling script's own state the way the
# local copies they replace did: $ExePath, $Config and $script:Scenarios from
# the script scope, and whatever -Session names from the caller's scope.

function Add-Result([string]$Name, [bool]$Ok, [string]$Class, [string]$Detail) {
    $script:Results.Add([pscustomobject]@{ name = $Name; ok = $Ok; class = $Class; detail = $Detail })
    if ($Ok) { Write-Host "PASS $Name $Detail" -ForegroundColor Green }
    else { Write-Host "FAIL $Name [$Class] $Detail" -ForegroundColor Red }
}

# 'product' for the prefixes a product failure throws with, 'harness' for
# everything else. $HarnessPatterns name messages that LOOK like a product
# throw but are a pin gap or a missing fork-side op on the tree under test.
function Get-ScenarioFailureClass([string]$Message, [string[]]$HarnessPatterns = @()) {
    foreach ($pattern in $HarnessPatterns) {
        if ($Message -like $pattern) { return 'harness' }
    }
    if ($Message -like 'PRODUCT_*' -or $Message -like 'APP_EXIT*') { return 'product' }
    return 'harness'
}

# One scenario body against a session the CALLER already started, to one row
# of $script:Results through Add-Result. -Session answers the session under
# test (a scriptblock so a function-local variable is read from its own
# scope); an app that has already exited before the body runs is recorded and
# the body is skipped. A throw inside the body is classified, never silent,
# and never eats the rest of the run.
function Invoke-ResultScenario {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Session,
        [Parameter(Mandatory)][scriptblock]$Body,
        [string[]]$HarnessPatterns = @()
    )
    $current = & $Session
    if ($current -and $current.Proc.HasExited) {
        Add-Result $Name $false 'product' "APP_EXIT: the app exited (code $($current.Proc.ExitCode)) before $Name"
        return
    }
    try {
        $detail = & $Body
        Add-Result $Name $true 'product' "$detail"
    }
    catch {
        $msg = "$($_.Exception.Message)"
        if ($_.InvocationInfo) { $msg += " [at $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.PositionMessage -replace '\s+', ' ')]" }
        Add-Result $Name $false (Get-ScenarioFailureClass $msg $HarnessPatterns) $msg
    }
}

# One scenario body against a FRESH app: the coexistence guard, a session
# started with the calling script's $ExePath and $Config, the body, and the
# teardown. -Context names the harness in the guard's refusal; -StartArguments
# are splatted onto Start-SeamSession (a trace file, extra switches);
# -ProductPatterns name further throw prefixes that count as product findings;
# -OnFailure runs while the failed session is still up, for a failure shot.
# The returned entry is the shape these harnesses serialise: name, ok, class,
# error. A crash.log that grew during the scenario is a product failure over
# whatever else the row says.
function Invoke-SeamScenario {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Body,
        [string]$Context = $Name,
        [hashtable]$StartArguments = @{},
        [string[]]$ProductPatterns = @('PRODUCT_*', 'APP_EXIT*'),
        [scriptblock]$OnFailure
    )
    $crashMark = Get-SeamSessionMark
    $s = $null
    $entry = [ordered]@{ name = $Name; ok = $false; class = ''; error = '' }
    Write-Host "=== scenario $Name ==="
    try {
        Assert-NoWinttyFrom -ExePath $ExePath -Context $Context
        $s = Start-SeamSession -ExePath $ExePath -ConfigText $Config @StartArguments
        $script:MainHwnd64 = $s.Hwnd64
        & $Body $s
        if ($s.Proc.HasExited) {
            throw ("APP_EXIT: the app exited during '{0}' (code {1})" -f $Name, $s.Proc.ExitCode)
        }
        $entry.ok = $true
        Write-Host "PASS $Name" -ForegroundColor Green
    }
    catch {
        $msg = "$($_.Exception.Message)"
        $entry.error = $msg
        $class = 'harness'
        foreach ($pattern in $ProductPatterns) {
            if ($msg -like $pattern) { $class = 'product'; break }
        }
        $entry.class = $class
        Write-Host "FAIL $Name [$($entry.class)]: $msg" -ForegroundColor Red
        if ($null -ne $OnFailure -and $null -ne $s -and -not $s.Proc.HasExited) {
            try { & $OnFailure $s $Name } catch { }
        }
    }
    finally {
        if ($null -ne $s) { Stop-SeamSession $s }
    }
    if ((Test-SeamCrashLogWritten -Since $crashMark)) {
        $entry.ok = $false
        $entry.class = 'product'
        $entry.error = ($entry.error + ' crash.log grew during the scenario').Trim()
        Write-Host "FAIL $Name [product]: crash.log grew" -ForegroundColor Red
    }
    $script:Scenarios.Add($entry)
}
