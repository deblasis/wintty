using Ghostty.Core.Profiles;
using Xunit;

namespace Ghostty.Tests.Profiles;

/// <summary>
/// What a new pane runs (#1136), one test per rule of the precedence
/// Config.zig documents for <c>command</c>. The shell wiring that feeds the
/// rules is pinned by <c>FirstPaneCommandWiringTests</c>.
/// </summary>
public sealed class PaneCommandPolicyTests
{
    private static ProfileSnapshot DefaultProfile() => new(
        ProfileId: "pwsh",
        Version: 7,
        ResolvedCommand: "pwsh.exe -NoLogo",
        WorkingDirectory: @"C:\Users\me",
        DisplayName: "PowerShell",
        Icon: new IconSpec.BundledKey("pwsh"),
        Visuals: EffectiveVisualOverrides.Empty);

    [Fact]
    public void RestartsOnExit_RequiresProfileOriginAndOptIn()
    {
        var opted = DefaultProfile() with { RestartOnExit = true };
        Assert.True(PaneCommandPolicy.RestartsOnExit(opted));
        Assert.False(PaneCommandPolicy.RestartsOnExit(
            opted with { CommandOrigin = PaneCommandOrigin.LaunchCommand }));
        Assert.False(PaneCommandPolicy.RestartsOnExit(
            opted with { CommandOrigin = PaneCommandOrigin.ConfiguredCommand }));
        Assert.False(PaneCommandPolicy.RestartsOnExit(DefaultProfile()));
        Assert.False(PaneCommandPolicy.RestartsOnExit(null));
    }

    [Fact]
    public void ApplyLaunchCommand_ClearsRestartOnExit()
    {
        var opted = DefaultProfile() with { RestartOnExit = true };

        var pane = PaneCommandPolicy.ApplyLaunchCommand(opted, "cmd /c exit 1", @"C:\x");

        Assert.NotNull(pane);
        Assert.False(pane!.RestartOnExit);
        Assert.Equal(PaneCommandOrigin.LaunchCommand, pane.CommandOrigin);
        Assert.True(PaneCommandPolicy.RestartsOnExit(opted));
    }

    [Fact]
    public void InitialCommand_ClearsRestartOnExit()
    {
        var opted = DefaultProfile() with { RestartOnExit = true };

        var pane = PaneCommandPolicy.LaunchFirstPane(
            opted,
            launchArgv: null,
            Nu,
            defaultProfileSet: true,
            workingDirectory: null,
            initialCommand: new ConfiguredCommand("cmd /c exit 1", IsArgv: true));

        Assert.NotNull(pane);
        Assert.False(pane!.RestartOnExit);
        Assert.False(PaneCommandPolicy.RestartsOnExit(pane));
    }

    [Fact]
    public void Inherit_KeepsTheProfilesRestartOnExit()
    {
        var opted = DefaultProfile() with { RestartOnExit = true };

        var pane = PaneCommandPolicy.Inherit(opted, () => opted);

        Assert.NotNull(pane);
        Assert.True(pane!.RestartOnExit);
    }

    private static readonly ConfiguredCommand Nu = new("nu.exe --login", IsArgv: false);

    // ---- default-profile set: it beats `command` everywhere ---------------

    [Fact]
    public void DefaultProfileSet_BeatsTheConfiguredCommand()
    {
        var snapshot = DefaultProfile();
        Assert.Same(snapshot, PaneCommandPolicy.ImplicitDefault(snapshot, Nu, defaultProfileSet: true));
    }

    [Fact]
    public void DefaultProfileSet_BeatsTheConfiguredCommand_OnALaunchsFirstPane()
    {
        var snapshot = DefaultProfile();
        Assert.Same(snapshot, PaneCommandPolicy.LaunchFirstPane(
            snapshot, launchArgv: null, Nu, defaultProfileSet: true, workingDirectory: null));
    }

    // ---- default-profile unset: `command` runs in every new pane ---------

    [Fact]
    public void CommandSet_DefaultProfileUnset_RunsTheCommand()
    {
        var pane = PaneCommandPolicy.ImplicitDefault(DefaultProfile(), Nu, defaultProfileSet: false);

        Assert.NotNull(pane);
        Assert.Equal("nu.exe --login", pane!.ResolvedCommand);
        Assert.Equal(PaneCommandOrigin.ConfiguredCommand, pane.CommandOrigin);
        Assert.False(pane.CommandIsArgv);
        // It replaced the default, so it does not wear the default's name.
        Assert.Equal("nu", pane.DisplayName);
        Assert.Equal("", pane.ProfileId);
    }

    [Fact]
    public void CommandSet_DefaultProfileUnset_RunsTheCommand_WithNoProfilesAtAll()
    {
        var pane = PaneCommandPolicy.ImplicitDefault(null, Nu, defaultProfileSet: false);
        Assert.Equal("nu.exe --login", pane!.ResolvedCommand);
    }

    [Fact]
    public void CommandSet_DefaultProfileUnset_RunsOnALaunchsFirstPaneToo()
    {
        var pane = PaneCommandPolicy.LaunchFirstPane(
            DefaultProfile(), launchArgv: null, Nu, defaultProfileSet: false, workingDirectory: null);
        Assert.Equal("nu.exe --login", pane!.ResolvedCommand);
    }

    [Fact]
    public void CommandPane_SplitsIntoWhatANewPaneRunsNow()
    {
        // Asked afresh, so a reload that changed `command` (or set a
        // default-profile) reaches the split the same way it reaches Ctrl+T.
        var pane = PaneCommandPolicy.ImplicitDefault(null, Nu, defaultProfileSet: false);
        var now = PaneCommandPolicy.ImplicitDefault(
            null, new ConfiguredCommand("fish", false), defaultProfileSet: false);
        Assert.Same(now, PaneCommandPolicy.Inherit(pane, () => now));
    }

    [Theory]
    [InlineData("nu.exe --login", false, "nu.exe --login")]
    [InlineData("nu.exe --login", true, null)]
    [InlineData("  ", false, null)]
    [InlineData(null, false, null)]
    public void CommandInEffect_OnlyWithoutADefaultProfile(string? text, bool defaultProfileSet, string? want)
    {
        ConfiguredCommand? configured = text is null ? null : new ConfiguredCommand(text, false);
        Assert.Equal(want, PaneCommandPolicy.CommandInEffect(configured, defaultProfileSet));
    }

    [Fact]
    public void DirectCommand_StaysAnArgv()
    {
        var pane = PaneCommandPolicy.ImplicitDefault(
            null, new ConfiguredCommand("tool.exe a&b", IsArgv: true), defaultProfileSet: false);

        Assert.True(pane!.CommandIsArgv);
        Assert.Equal("direct:tool.exe a&b", PaneCommandPolicy.SurfaceCommand(pane));
    }

    // ---- neither set: the registry's default profile ----------------------

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public void NoCommand_LeavesTheDefaultProfile(string? text)
    {
        var snapshot = DefaultProfile();
        ConfiguredCommand? configured = text is null ? null : new ConfiguredCommand(text, false);
        Assert.Same(snapshot, PaneCommandPolicy.ImplicitDefault(snapshot, configured, defaultProfileSet: false));
    }

    // ---- -e: that launch's first pane only --------------------------------

    [Fact]
    public void LaunchCommand_WinsOnTheFirstPane_OverCommandAndDefaultProfile()
    {
        foreach (var set in new[] { false, true })
        {
            var pane = PaneCommandPolicy.LaunchFirstPane(
                DefaultProfile(), "pwsh -File \"C:\\a b\\x.ps1\"", Nu, set, workingDirectory: @"D:\proj");

            Assert.Equal("pwsh -File \"C:\\a b\\x.ps1\"", pane!.ResolvedCommand);
            Assert.True(pane.CommandIsArgv);
            Assert.Equal(PaneCommandOrigin.LaunchCommand, pane.CommandOrigin);
            // wt -- cmd keeps the default profile's identity.
            Assert.Equal("PowerShell", pane.DisplayName);
            // It runs in the caller's directory.
            Assert.Equal(@"D:\proj", pane.WorkingDirectory);
        }
    }

    [Fact]
    public void LaunchDirectory_GoesWithACommandOnly()
    {
        // A shortcut, the taskbar or a jump-list task: the caller's directory
        // is the install folder or System32, so the profile keeps its own.
        Assert.Null(PaneCommandPolicy.LaunchDirectory(null, @"C:\Program Files\Wintty"));
        Assert.Null(PaneCommandPolicy.LaunchDirectory(" ", @"C:\Windows\System32"));
        // -e from a prompt runs the command where the prompt was.
        Assert.Equal(@"D:\proj", PaneCommandPolicy.LaunchDirectory("htop", @"D:\proj"));
    }

    [Fact]
    public void LaunchCommand_IsNotInheritedBySplits()
    {
        var first = PaneCommandPolicy.LaunchFirstPane(
            DefaultProfile(), "htop", Nu, defaultProfileSet: false, workingDirectory: null);
        var fallback = PaneCommandPolicy.ImplicitDefault(DefaultProfile(), Nu, defaultProfileSet: false);

        Assert.Same(fallback, PaneCommandPolicy.Inherit(first, () => fallback));
    }

    [Fact]
    public void LaunchCommand_WithNoProfile_StillCarriesTheCommand()
    {
        var pane = PaneCommandPolicy.LaunchFirstPane(
            null, "\"C:\\Tools\\my tool.exe\" --flag", configured: null,
            defaultProfileSet: false, workingDirectory: @"D:\work");

        Assert.Equal("\"C:\\Tools\\my tool.exe\" --flag", pane!.ResolvedCommand);
        Assert.True(pane.CommandIsArgv);
        Assert.Equal(@"D:\work", pane.WorkingDirectory);
        Assert.Equal("my tool", pane.DisplayName);
    }

    [Fact]
    public void LaunchCommand_IsAlwaysAnArgvAtTheSurface()
    {
        // Harmless payloads that would be syntax to cmd.exe: the surface is
        // told to split the argv and run it directly.
        var pane = PaneCommandPolicy.ApplyLaunchCommand(
            DefaultProfile(), "findstr r.txt&echo.INJECTED %USERNAME%", workingDirectory: null);
        Assert.Equal("direct:findstr r.txt&echo.INJECTED %USERNAME%", PaneCommandPolicy.SurfaceCommand(pane!));
    }

    // ---- a picked profile runs that profile -------------------------------

    [Fact]
    public void PickedProfile_SplitsIntoThatProfile()
    {
        var picked = DefaultProfile() with { ProfileId = "ubuntu", ResolvedCommand = "wsl.exe -d Ubuntu" };
        Assert.Same(picked, PaneCommandPolicy.Inherit(picked, () => DefaultProfile()));
    }

    [Fact]
    public void ProfileCommand_GoesToTheSurfaceAsWritten()
        => Assert.Equal("pwsh.exe -NoLogo", PaneCommandPolicy.SurfaceCommand(DefaultProfile()));

    [Fact]
    public void ApplyLaunchCommand_NoCommand_KeepsTheSnapshot()
    {
        var snapshot = DefaultProfile();
        Assert.Same(snapshot, PaneCommandPolicy.ApplyLaunchCommand(snapshot, null, null));
        Assert.Null(PaneCommandPolicy.ApplyLaunchCommand(null, " ", null));
    }

    // ---- initial-command: a cold launch's first pane, like -e -----------

    [Fact]
    public void InitialCommand_RunsInTheLaunchsFirstPane()
    {
        var pane = PaneCommandPolicy.LaunchFirstPane(
            DefaultProfile(), launchArgv: null, Nu, defaultProfileSet: true,
            workingDirectory: null, initialCommand: new ConfiguredCommand("htop -d 5", IsArgv: false));

        Assert.Equal("htop -d 5", pane!.ResolvedCommand);
        Assert.Equal(PaneCommandOrigin.LaunchCommand, pane.CommandOrigin);
        // Written without direct:, it is a shell string, as the user wrote it.
        Assert.False(pane.CommandIsArgv);
        Assert.Equal("PowerShell", pane.DisplayName);
    }

    [Fact]
    public void InitialCommand_Direct_StaysAnArgv()
    {
        var pane = PaneCommandPolicy.LaunchFirstPane(
            null, launchArgv: null, configured: null, defaultProfileSet: false,
            workingDirectory: null, initialCommand: new ConfiguredCommand("tool.exe a&b", IsArgv: true));
        Assert.Equal("direct:tool.exe a&b", PaneCommandPolicy.SurfaceCommand(pane!));
    }

    [Fact]
    public void InitialCommand_LosesToDashE()
    {
        var pane = PaneCommandPolicy.LaunchFirstPane(
            DefaultProfile(), "vim notes.md", Nu, defaultProfileSet: false,
            workingDirectory: null, initialCommand: new ConfiguredCommand("htop", false));
        Assert.Equal("vim notes.md", pane!.ResolvedCommand);
        Assert.True(pane.CommandIsArgv);
    }

    [Fact]
    public void InitialCommand_IsNotInheritedBySplits()
    {
        var first = PaneCommandPolicy.LaunchFirstPane(
            DefaultProfile(), launchArgv: null, configured: null, defaultProfileSet: false,
            workingDirectory: null, initialCommand: new ConfiguredCommand("htop", false));
        var fallback = DefaultProfile();
        Assert.Same(fallback, PaneCommandPolicy.Inherit(first, () => fallback));
    }

    // ---- closeOnExit "graceful" for a launch command (#1175) ---------------

    [Fact]
    public void LaunchCommandPane_ClosesOnACleanExit()
    {
        var pane = PaneCommandPolicy.LaunchFirstPane(
            DefaultProfile(), "git log", Nu, defaultProfileSet: false, workingDirectory: null);
        Assert.True(PaneCommandPolicy.ClosesOnCleanExit(pane));

        var initial = PaneCommandPolicy.LaunchFirstPane(
            DefaultProfile(), launchArgv: null, configured: null, defaultProfileSet: false,
            workingDirectory: null, initialCommand: new ConfiguredCommand("htop", false));
        Assert.True(PaneCommandPolicy.ClosesOnCleanExit(initial));
    }

    [Fact]
    public void OtherPanes_KeepTheirExitBehaviour()
    {
        Assert.False(PaneCommandPolicy.ClosesOnCleanExit(null));
        Assert.False(PaneCommandPolicy.ClosesOnCleanExit(DefaultProfile()));
        Assert.False(PaneCommandPolicy.ClosesOnCleanExit(
            PaneCommandPolicy.ImplicitDefault(null, Nu, defaultProfileSet: false)));
    }

    // ---- the argv marker is transport, not part of the command -------------

    [Fact]
    public void DisplayCommand_RemovesOnlyTheArgvMarker()
    {
        // A discovered profile's command may be an argv (its own text starts
        // with the marker, so the surface runs it directly). Settings shows
        // the command, and the marker is not part of it.
        Assert.Equal(
            @"""C:\Program Files\Vendor\bin\bash.exe"" --login -i",
            PaneCommandPolicy.DisplayCommand(
                @"direct:""C:\Program Files\Vendor\bin\bash.exe"" --login -i"));

        // Everything that is not the marker is left as written: a command
        // that legitimately starts with the word, and a plain shell string.
        Assert.Equal("directives.txt", PaneCommandPolicy.DisplayCommand("directives.txt"));
        Assert.Equal("pwsh.exe -NoLogo", PaneCommandPolicy.DisplayCommand("pwsh.exe -NoLogo"));
        Assert.Equal("", PaneCommandPolicy.DisplayCommand(null));
    }

    [Theory]
    [InlineData(true, "tool.exe a b", "direct:tool.exe a b")]
    [InlineData(true, "direct:tool.exe a b", "direct:tool.exe a b")]
    [InlineData(false, "direct:tool.exe a b", "direct:tool.exe a b")]
    [InlineData(false, "tool.exe a b", "tool.exe a b")]
    public void SurfaceCommand_CarriesTheArgvMarkerExactlyOnce(bool isArgv, string command, string want)
    {
        // The second row is `-e direct:tool.exe a b`: the command as typed
        // already carries the marker. The surface strips exactly one, so a
        // second would be split as part of argv[0] and the pane would die
        // on launch trying to run a program named "direct:tool.exe". The
        // last two rows are the shell path, where the text is not touched.
        var pane = PaneCommandPolicy.ApplyLaunchCommand(
            DefaultProfile(), command, isArgv, workingDirectory: null);

        Assert.Equal(isArgv, pane!.CommandIsArgv);
        Assert.Equal(want, PaneCommandPolicy.SurfaceCommand(pane));
    }
}
