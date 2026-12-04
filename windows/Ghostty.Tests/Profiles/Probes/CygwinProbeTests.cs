using System.Threading;
using Ghostty.Core.Profiles;
using Ghostty.Core.Profiles.Probes;
using Ghostty.Tests.Profiles.Fakes;
using Xunit;

namespace Ghostty.Tests.Profiles.Probes;

/// <summary>
/// Cygwin's installer asks where to put it, so the root cannot be a known path
/// the way MSYS2's is: it is read from the registry the installer writes
/// (SOFTWARE\Cygwin\setup, "rootdir"). These rows pin that the probe follows
/// the registry and never a guessed directory, and that it reaches both the
/// 64-bit and the 32-bit registry view, because setup-x86.exe still installs.
/// </summary>
public sealed class CygwinProbeTests
{
    private const string KeyPath = @"SOFTWARE\Cygwin\setup";
    private const string ValueName = "rootdir";

    [Fact]
    public async System.Threading.Tasks.Task Discover_RegistryRootWithBash_ReturnsProfile()
    {
        // A custom install root, deliberately not C:\cygwin64: a hard-coded
        // root would miss this machine entirely.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"D:\Tools\cygwin");

        var fs = new FakeFileSystem();
        fs.AddFile(@"D:\Tools\cygwin\bin\bash.exe");

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Equal("cygwin", p.Id);
        Assert.Equal("Cygwin", p.Name);
        Assert.Equal("cygwin", p.ProbeId);
        // --login -i sources /etc/profile, as the Start menu launcher does.
        // QuoteIfNeeded leaves a path with no space bare, so that is what the
        // command holds here; the next test covers a root that needs quoting.
        Assert.Equal(@"D:\Tools\cygwin\bin\bash.exe --login -i", p.Command);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_RootWithSpace_IsQuotedAsOneArgument()
    {
        // A root under Program Files is the common case for an all-users
        // install. Unquoted, libghostty's argument parser would split it at
        // the space and CreateProcessW would fail (ProbeUtil's own example).
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\Program Files\Cygwin");

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\Program Files\Cygwin\bin\bash.exe");

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Equal(@"""C:\Program Files\Cygwin\bin\bash.exe"" --login -i", p.Command);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_PerUserInstall_ReturnsProfile()
    {
        // setup.exe falls back to HKCU when HKLM is refused (no elevation).
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.CurrentUser, KeyPath, ValueName, @"C:\Users\me\cygwin64");

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\Users\me\cygwin64\bin\bash.exe");

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        Assert.Single(result);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_BashInBinNotUsrBin_IsTheOneProbed()
    {
        // Cygwin's layout differs from MSYS2's: bash is <root>\bin\bash.exe,
        // not <root>\usr\bin\bash.exe. A probe that reused MSYS2's path would
        // find nothing on a real Cygwin.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin64");

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\cygwin64\usr\bin\bash.exe"); // the MSYS2 layout, present but wrong

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        Assert.Empty(result);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_WinptyPresent_WrapsBash()
    {
        // Follows the files on disk: when winpty is beside bash, wrap with it
        // for the same job-control reason Git Bash and MSYS2 do.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin64");

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\cygwin64\bin\bash.exe");
        fs.AddFile(@"C:\cygwin64\bin\winpty.exe");

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.StartsWith(@"C:\cygwin64\bin\winpty.exe ", p.Command);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_WinptyAbsent_DoesNotWrap()
    {
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin64");

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\cygwin64\bin\bash.exe");

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.DoesNotContain("winpty", p.Command);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_RegistryPresentButBashMissing_ReturnsEmpty()
    {
        // An uninstall that left its key behind must not surface a profile
        // whose command fails on first launch.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin64");

        var result = await new CygwinProbe(reg, new FakeFileSystem()).DiscoverAsync(CancellationToken.None);

        Assert.Empty(result);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_NoCygwin_ReturnsEmpty()
    {
        var result = await new CygwinProbe(new FakeRegistryReader(), new FakeFileSystem())
            .DiscoverAsync(CancellationToken.None);

        Assert.Empty(result);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_MachineRootWinsOverUserRoot()
    {
        // Both present in the same view: the all-users install is the one
        // every account can reach, so it is the one surfaced.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin64");
        reg.SetValue(RegistryHive.CurrentUser, KeyPath, ValueName, @"C:\Users\me\cygwin64");

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\cygwin64\bin\bash.exe");
        fs.AddFile(@"C:\Users\me\cygwin64\bin\bash.exe");

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Contains(@"C:\cygwin64\bin\bash.exe", p.Command);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_OnlyIn32BitView_IsFound()
    {
        // The row this probe's registry-view support exists for. A 32-bit
        // Cygwin writes the 32-bit view only; a 64-bit process reading its own
        // view finds nothing. The fake keeps the views apart, so this can pass
        // only by asking for the 32-bit view.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin", RegistryBitness.Bitness32);

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\cygwin\bin\bash.exe");

        // Guard the premise: the default view really does not hold this value.
        Assert.Null(reg.ReadString(RegistryHive.LocalMachine, KeyPath, ValueName));

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Contains(@"C:\cygwin\bin\bash.exe", p.Command);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_64BitRootWinsOver32BitRoot()
    {
        // Both installed: the current (64-bit) one wins, matching the order
        // the probe reads views in.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin64", RegistryBitness.Bitness64);
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin", RegistryBitness.Bitness32);

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\cygwin64\bin\bash.exe");
        fs.AddFile(@"C:\cygwin\bin\bash.exe");

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Contains(@"C:\cygwin64\bin\bash.exe", p.Command);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_64BitRootStaleButBashMissing_FallsBackTo32BitRoot()
    {
        // A stale 64-bit key (uninstall left it) must not hide a real 32-bit
        // install: the probe keeps looking when a candidate root has no bash.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin64", RegistryBitness.Bitness64);
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\cygwin", RegistryBitness.Bitness32);

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\cygwin\bin\bash.exe"); // only the 32-bit install is real

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Contains(@"C:\cygwin\bin\bash.exe", p.Command);
        Assert.DoesNotContain("cygwin64", p.Command);
    }

    [Theory]
    [InlineData(@"C:\cygwin64", @"C:\cygwin64\bin\bash.exe")]
    [InlineData(@"C:\cygwin64\", @"C:\cygwin64\bin\bash.exe")]
    [InlineData(@"C:\", @"C:\bin\bash.exe")]
    public async System.Threading.Tasks.Task Discover_RootSpellings_AllYieldTheSameBash(string registered, string expectedBash)
    {
        // setup.exe stores the root as typed. A trailing separator must not
        // double up, and a drive root must not collapse to "C:" (which means
        // the current directory on that drive) or "D:" (a drive-relative path).
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, registered);

        var fs = new FakeFileSystem();
        fs.AddFile(expectedBash);

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Equal(expectedBash, p.Command.Replace(" --login -i", "").Trim('"'));
    }
}
