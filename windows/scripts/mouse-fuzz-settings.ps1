#requires -Version 7
# Palette Open Config with windows-settings-ui=true (isolated XDG).
# Seam-launched (#930): the palette opens through focus{frame} +
# chord{0x50,ctrl,shift} - the window's real routing, one call below the
# framework - instead of a right-click on the pane grid. Everything inside
# the palette and the Settings window was already UIA and stays UIA; the
# old bounds-click fallback on an element without InvokePattern is gone
# (a loud HARVEST_MISS now), so this harness synthesizes zero OS input.
# No desktop-root walk. UIA scoped to Wintty hwnds only.
param(
    [Parameter(Mandatory)][string]$ExePath,
    [Parameter(Mandatory)][string]$OutDir
)
. (Join-Path $PSScriptRoot 'lib/wintty-process.ps1')
. (Join-Path $PSScriptRoot 'lib/seam-client.ps1')
. (Join-Path $PSScriptRoot 'lib/harness-ui.ps1')
$ErrorActionPreference = 'Stop'

# A PRODUCT_FAIL throw is a defect in the build under test, so it has to leave
# with 2. Thrown, it escapes to pwsh and becomes exit 1 - "the harness could
# not run" - which the suite retries and then reports as an area nothing is
# known about. Every finally below still runs: exit from a trap unwinds
# through them, and `break` rethrows anything that is not a product failure so
# a genuine harness failure still leaves with 1.
trap {
    if ("$_" -like 'PRODUCT_FAIL*') {
        Write-Host "$_" -ForegroundColor Red
        exit 2
    }
    break
}
New-Item -ItemType Directory -Force -Path $OutDir, (Join-Path $OutDir 'shots') | Out-Null

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
public static class MzS {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L,T,R,B; }
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    // Posted to the app's own window only - window-targeted, no foreground
    // steal, the same pattern frame-keybind-live-key uses.
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
    public static void Key(long hwnd, int vk) {
        var h = P(hwnd);
        PostMessage(h, 0x0100, (IntPtr)vk, IntPtr.Zero);
        Thread.Sleep(40);
        PostMessage(h, 0x0101, (IntPtr)vk, IntPtr.Zero);
    }
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lp);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    public delegate bool EnumProc(IntPtr h, IntPtr lp);
    public class WinRect { public int L,T,R,B; public int W { get { return R-L; } } public int Hh { get { return B-T; } } }
    public static IntPtr P(long hwnd) { return new IntPtr(hwnd); }
    public static WinRect RectOf(long hwnd) {
        var h = P(hwnd); RECT r;
        if (!IsWindow(h) || !GetWindowRect(h, out r)) return null;
        var wr = new WinRect { L=r.L,T=r.T,R=r.R,B=r.B };
        return (wr.W < 80 || wr.Hh < 80) ? null : wr;
    }
    public static string ClassOf(IntPtr h) {
        var sb = new StringBuilder(256); GetClassName(h, sb, 256); return sb.ToString();
    }
    public static string TitleOf(IntPtr h) {
        var sb = new StringBuilder(512); GetWindowText(h, sb, 512); return sb.ToString();
    }
}
'@

function Get-WinUiWindows([uint32]$ProcId) {
    $hits = [System.Collections.Generic.List[object]]::new()
    $cb = [MzS+EnumProc]{
        param($h,$lp)
        [uint32]$o=0; [void][MzS]::GetWindowThreadProcessId($h,[ref]$o)
        if ($o -ne $ProcId -or -not [MzS]::IsWindowVisible($h)) { return $true }
        if ([MzS]::ClassOf($h) -ne 'WinUIDesktopWin32WindowClass') { return $true }
        $hwnd64 = $h.ToInt64()
        $rc = [MzS]::RectOf($hwnd64)
        if ($null -eq $rc) { return $true }
        $hits.Add([pscustomobject]@{ Hwnd64=$hwnd64; Title=[MzS]::TitleOf($h); Area=($rc.W*$rc.Hh) })
        return $true
    }
    [void][MzS]::EnumWindows($cb,[IntPtr]::Zero)
    return $hits | Sort-Object Area -Descending
}

function Select-Nav($root, [string]$name) {
    $el = Find-Name $root $name
    if ($null -eq $el) { throw "HARVEST_MISS: nav '$name'" }
    # Selection or a loud miss - no click fallback, same rule as Invoke-El.
    $pat = $el.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
    $pat.Select()
    Write-Host "select $name"
    Start-Sleep -Milliseconds 700
}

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

function New-ConfigText {
    # Same content policy the isolated XDG copy had: the developer's real
    # config, with windows-settings-ui forced on - Start-SeamSession stages
    # it as the whole of XDG_CONFIG_HOME.
    $src = Join-Path $env:APPDATA 'Ghostty\config'
    $raw = if (Test-Path -LiteralPath $src) { [IO.File]::ReadAllText($src) } else { "command = pwsh.exe`n" }
    if ($raw -notmatch '(?m)^windows-settings-ui\s*=\s*true\s*$') {
        $raw = "windows-settings-ui = true`n" + $raw
    }
    # Single-instance off first, so the launch may run beside another
    # Wintty; a copied config that turns it back on is refused by the
    # coexistence guard beside one, which checks every line.
    return "windows-single-instance = false`nwindows-settings-ui = true`n" + $raw
}

$crashMark = Get-SeamSessionMark

$session = $null
$keybindKilled = $false
$settingsTitle = $null
$pages = @()
$script:vtabFound = @()

Assert-NoWinttyFrom -ExePath $ExePath -Context 'The settings harness'
try {
    $session = Start-SeamSession -ExePath $ExePath -ConfigText (New-ConfigText)
    $proc = $session.Proc
    $pid32 = [uint32]$proc.Id
    $hwnd64 = [int64]$session.Hwnd64
    Write-Host "hwnd=$hwnd64 pid=$pid32"
    Shot $hwnd64 '00-launch' -ThrowOnMiss -LogTitle

    Invoke-PaletteCommand $session $hwnd64 'open config' 'Open Config' -LogFilter -RowTimeoutMs 1200 -RowPollMs 80 `
        -SearchBoxMiss 'HARVEST_MISS: no SearchBox in palette' `
        -RowMiss "HARVEST_MISS: palette item 'Open Config' not under hwnd after filter 'open config'"
    $settings = Wait-SettingsWindow $pid32 $hwnd64
    $settingsHwnd = [int64]$settings.Hwnd64
    $settingsTitle = $settings.Title
    Write-Host "settings hwnd=$settingsHwnd title=$settingsTitle"
    Shot $settingsHwnd '01-settings-open' -ThrowOnMiss -LogTitle
    Shot-Pid $pid32 '01b-all' -ThrowOnMiss -LogTitle -LogCount

    $sroot = [System.Windows.Automation.AutomationElement]::FromHandle([MzS]::P($settingsHwnd))
    # Keybindings last: ItemsSource of internal row types can kill the UI thread.
    $nav = @(
        @{ Name = 'Appearance'; Shot = '02-appearance' },
        @{ Name = 'Profiles'; Shot = '03-profiles' },
        @{ Name = 'Colors'; Shot = '04-colors' },
        @{ Name = 'Terminal'; Shot = '05-terminal' },
        @{ Name = 'Advanced'; Shot = '06-advanced' },
        @{ Name = 'Raw Editor'; Shot = '07-raw' },
        @{ Name = 'General'; Shot = '08-general' }
    )
    foreach ($n in $nav) {
        $proc.Refresh(); if ($proc.HasExited) { throw "PRODUCT_FAIL died before $($n.Name) exit=$($proc.ExitCode)" }
        $sroot = [System.Windows.Automation.AutomationElement]::FromHandle([MzS]::P($settingsHwnd))
        Select-Nav $sroot $n.Name
        $pages += $n.Name
        Shot $settingsHwnd $n.Shot -ThrowOnMiss -LogTitle
    }

    $sroot = [System.Windows.Automation.AutomationElement]::FromHandle([MzS]::P($settingsHwnd))
    $vtabCards = @(
        'Vertical tab width',
        'Pin vertical tabs expanded',
        'Expand vertical tabs on hover'
    )
    $script:vtabFound = @()
    foreach ($name in $vtabCards) {
        if ($null -ne (Find-Name $sroot $name)) { $script:vtabFound += $name }
        else { Write-Host "HARVEST_MISS: settings card '$name'" }
    }
    Write-Host "vtabCards=$($script:vtabFound -join ',')/$($vtabCards.Count)"

    $sroot = [System.Windows.Automation.AutomationElement]::FromHandle([MzS]::P($settingsHwnd))
    $search = Find-Name $sroot 'Search settings'
    if ($null -eq $search) {
        $editCt = [System.Windows.Automation.ControlType]::Edit
        $cond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty, $editCt)
        $search = $sroot.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
    }
    if ($null -ne $search) {
        try {
            $vp = $search.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
            $vp.SetValue('font')
            Write-Host "search font"
            Start-Sleep -Milliseconds 800
            Shot $settingsHwnd '09-search-font' -ThrowOnMiss -LogTitle
            $pages += 'search:font'
            # Nav while _pendingQuery is set is a no-op (results pane stays).
            # Clear via ValuePattern so Keybindings actually constructs.
            $vp.SetValue('')
            Write-Host "search cleared"
            [MzS]::Key($settingsHwnd, 0x1B)
            Start-Sleep -Milliseconds 500
            Shot $settingsHwnd '09b-search-cleared' -ThrowOnMiss -LogTitle
        } catch { Write-Host "search set failed: $_" }
    } else {
        Write-Host "HARVEST_MISS: no Search settings box"
    }

    try {
        $sroot = [System.Windows.Automation.AutomationElement]::FromHandle([MzS]::P($settingsHwnd))
        Select-Nav $sroot 'Keybindings'
        # Loaded → ApplyFilter → ItemsSource can kill the UI thread after Select returns.
        Start-Sleep -Seconds 2
        $proc.Refresh()
        if ($proc.HasExited -or $null -eq [MzS]::RectOf($settingsHwnd)) {
            $keybindKilled = $true
            Write-Host "PRODUCT_FAIL: died after Keybindings nav (ItemsSource ABI)"
        } else {
            $pages += 'Keybindings'
            Shot $settingsHwnd '10-keybindings' -ThrowOnMiss -LogTitle
        }
    } catch {
        $proc.Refresh()
        $keybindKilled = $true
        Write-Host "keybindings nav: $_ killed=$($proc.HasExited)"
    }

    $proc.Refresh()
    if (-not $proc.HasExited -and -not $keybindKilled) {
        try {
            $sroot = [System.Windows.Automation.AutomationElement]::FromHandle([MzS]::P($settingsHwnd))
            $close = Find-Name $sroot 'Close'
            if ($null -ne $close) { Invoke-El $close 'Close Wintty Settings' }
            else { Write-Host "HARVEST_MISS: no Close on Settings" }
        } catch { Write-Host "close settings: $_" }
        Start-Sleep -Milliseconds 400
        if ($null -ne [MzS]::RectOf($hwnd64)) { Shot $hwnd64 '11-after-settings-close' -ThrowOnMiss -LogTitle }
        else { Write-Host "main hwnd gone after settings close" }
    }
}
finally {
    if ($null -ne $session) { Stop-SeamSession $session }
}

$crashGrew = (Test-SeamCrashLogWritten -Since $crashMark)
$result = @{
    aliveAtEnd = $false
    keybindKilled = $keybindKilled
    crashGrew = $crashGrew
    settingsTitle = $settingsTitle
    pages = $pages
    vtabCards = $script:vtabFound
}
$result | ConvertTo-Json | Set-Content (Join-Path $OutDir 'result.json')
Write-Host (Get-Content (Join-Path $OutDir 'result.json') -Raw)
if ($keybindKilled -or $crashGrew -or ($script:vtabFound.Count -lt 3)) { exit 2 }
exit 0
