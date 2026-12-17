# Windows build environment doctor for Wintty.
# Checks host OS/GPU/session, required & optional tools, Windows SDK, dxc, Graphics Tools, and Smart App Control.

$ErrorActionPreference = 'SilentlyContinue'
$script:HasMissing = $false

function Write-Status($Name, $State, $Detail) {
    if ($State -eq 'MISS') { $script:HasMissing = $true }
    $displayState = if (-not [Console]::IsOutputRedirected) {
        switch ($State) {
            'OK'   { "$($PSStyle.Foreground.Green)$State$($PSStyle.Reset)" }
            'WARN' { "$($PSStyle.Foreground.Yellow)$State$($PSStyle.Reset)" }
            'MISS' { "$($PSStyle.Foreground.Red)$State$($PSStyle.Reset)" }
            default { $State }
        }
    } else { $State }
    [PSCustomObject]@{
        State  = $displayState
        Name   = $Name
        Detail = $Detail
    }
}

# 1. Host OS & Arch
$osVer = [System.Environment]::OSVersion.Version
$arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
if ($osVer.Build -ge 22000 -and $arch -eq 'X64') {
    Write-Status 'Host OS' 'OK' "Windows 11 (Build $($osVer.Build), $arch)"
} else {
    Write-Status 'Host OS' 'WARN' "Build $($osVer.Build), $arch (Windows 11 x64 required)"
}

# 2. GPU & RDP session
$gpus = (Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name) -join ', '
if ($gpus) {
    Write-Status 'GPU' 'OK' $gpus
} else {
    Write-Status 'GPU' 'WARN' 'No video controller detected'
}

if ($env:SESSIONNAME -like 'RDP-*') {
    Write-Status 'Session' 'WARN' "$($env:SESSIONNAME) (OSS DX12 build has no software fallback in RDP)"
} else {
    Write-Status 'Session' 'OK' ($env:SESSIONNAME ?? 'Console')
}

# 3. PowerShell 7
$pwshVer = $PSVersionTable.PSVersion.ToString()
if ($PSVersionTable.PSVersion.Major -ge 7) {
    Write-Status 'pwsh' 'OK' $pwshVer
} else {
    Write-Status 'pwsh' 'WARN' "$pwshVer (PowerShell 7+ recommended)"
}

# 4. just
$justCmd = Get-Command just
if ($justCmd) {
    Write-Status 'just' 'OK' ((& just --version) -replace '^just\s+', '')
} else {
    Write-Status 'just' 'MISS' 'winget install Casey.Just'
}

# 5. zig (>= 0.16)
$zigCmd = Get-Command zig
if ($zigCmd) {
    $zigVer = (& zig version).Trim()
    if ([version]($zigVer -replace '-.*$', '') -ge [version]'0.16.0') {
        Write-Status 'zig' 'OK' $zigVer
    } else {
        Write-Status 'zig' 'MISS' "$zigVer (requires >= 0.16.0)"
    }
} else {
    Write-Status 'zig' 'MISS' 'winget install zig.zig'
}

# 6. dotnet (>= 10.0)
$dotnetCmd = Get-Command dotnet
if ($dotnetCmd) {
    $dotnetVer = (& dotnet --version).Trim()
    if ([version]($dotnetVer -replace '-.*$', '') -ge [version]'10.0.0') {
        Write-Status 'dotnet' 'OK' $dotnetVer
    } else {
        Write-Status 'dotnet' 'MISS' "$dotnetVer (requires >= 10.0.0)"
    }
} else {
    Write-Status 'dotnet' 'MISS' 'winget install Microsoft.DotNet.SDK.10'
}

# 7. Windows SDK
$sdkBase = "${env:ProgramFiles(x86)}\Windows Kits\10\Include"
if (Test-Path $sdkBase) {
    $vers = Get-ChildItem $sdkBase -Directory | Select-Object -ExpandProperty Name
    Write-Status 'Windows SDK' 'OK' ($vers -join ', ')
} else {
    Write-Status 'Windows SDK' 'WARN' 'Not found (needed for msvc; optional for mingw). winget install Microsoft.WindowsSDK.10.0.26100'
}

# 8. dxc.exe
$dxcPath = (Get-Command dxc.exe).Source
if (-not $dxcPath -and (Test-Path '.zig-cache\dxc\bin\x64\dxc.exe')) {
    $dxcPath = (Resolve-Path '.zig-cache\dxc\bin\x64\dxc.exe').Path
}
if ($dxcPath) {
    Write-Status 'dxc.exe' 'OK' $dxcPath
} else {
    Write-Status 'dxc.exe' 'WARN' 'Not found (auto-fetched by `just build-dll mingw`)'
}

# 9. Graphics Tools (D3D12 debug layer)
$d3d12Debug = Test-Path "$env:WINDIR\System32\d3d12SDKLayers.dll"
if ($d3d12Debug) {
    Write-Status 'Graphics Tools' 'OK' 'd3d12SDKLayers.dll present'
} else {
    Write-Status 'Graphics Tools' 'WARN' 'Not installed (optional; needed only for D3D12 debug layer)'
}

# 10. Smart App Control
$sac = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' -Name VerifiedAndReputablePolicyState).VerifiedAndReputablePolicyState
switch ($sac) {
    0 { Write-Status 'Smart App Control' 'OK' 'Off (0)' }
    1 { Write-Status 'Smart App Control' 'WARN' 'On (1) - may block local Zig/Wintty binaries' }
    2 { Write-Status 'Smart App Control' 'OK' 'Evaluation (2)' }
    default { Write-Status 'Smart App Control' 'WARN' "Unknown ($sac)" }
}

# 11. incoda (optional)
$inc = (Get-Command incoda).Source
if (-not $inc) {
    $candidate = Join-Path $env:LOCALAPPDATA 'Programs\incoda\incoda.exe'
    if (Test-Path $candidate) { $inc = $candidate }
}
if ($inc) {
    Write-Status 'incoda' 'OK' $inc
} else {
    Write-Status 'incoda' 'WARN' 'Not found (optional; needed only for _build-in-lane without no-lane)'
}

if ($script:HasMissing) { exit 1 }
