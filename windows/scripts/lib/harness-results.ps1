# Shared result-row helpers for the seam harnesses. Add-Result appends to the
# caller's $script:Results list (a dot-sourced function's $script: scope is
# the script that loaded it), prints the row in the suite's PASS/FAIL shape,
# and leaves the JSON serialisation to each harness's own result file.

function Add-Result([string]$Name, [bool]$Ok, [string]$Class, [string]$Detail) {
    $script:Results.Add([pscustomobject]@{ name = $Name; ok = $Ok; class = $Class; detail = $Detail })
    if ($Ok) { Write-Host "PASS $Name $Detail" -ForegroundColor Green }
    else { Write-Host "FAIL $Name [$Class] $Detail" -ForegroundColor Red }
}
