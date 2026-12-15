using System.IO;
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
/// the registry and never a guessed directory, that it reaches both the
/// 64-bit and the 32-bit registry view (setup-x86.exe still installs), and that
/// the command it emits is an argv: a root holding a cmd.exe metacharacter
/// must never be handed to cmd.exe.
/// </summary>
public sealed class CygwinProbeTests
{
    private const string KeyPath = @"SOFTWARE\Cygwin\setup";
    private const string ValueName = "rootdir";

    // The marker libghostty reads in band to run a command as an argv
    // (Command.fromHost). Spelled out rather than taken from the production
    // constant: this is the contract with the native side.
    private const string DirectPrefix = "direct:";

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
        Assert.Equal(new IconSpec.BundledKey("bash"), p.Icon);
        // --login -i sources /etc/profile and gives an interactive login
        // shell. QuoteIfNeeded leaves a path with no space bare, so that is
        // what the command holds here; the next test covers a root that
        // needs quoting.
        Assert.Equal(@"direct:D:\Tools\cygwin\bin\bash.exe --login -i", p.Command);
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
        Assert.Equal(@"direct:""C:\Program Files\Cygwin\bin\bash.exe"" --login -i", p.Command);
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

    [Theory]
    [InlineData(@"D:\R&D\cygwin64")]
    [InlineData(@"D:\cygwin(x86)")]
    public async System.Threading.Tasks.Task Discover_CmdMetacharacterInRoot_IsCarriedAsDirectArgv(string root)
    {
        // libghostty hands any command string holding a cmd.exe
        // metacharacter to cmd.exe /C, which splits an unquoted path at '&'
        // and expands '%...%' even inside quotes. The direct: marker keeps
        // the same string out of cmd.exe; the root is still one argv token.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, root);

        var bash = Path.Combine(root, "bin", "bash.exe");
        var fs = new FakeFileSystem();
        fs.AddFile(bash);

        var p = Assert.Single(await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None));

        Assert.StartsWith(DirectPrefix, p.Command);
        // The path holds no whitespace, so no quoting is needed or added and
        // the first space-separated token is the whole path.
        var argv = p.Command[DirectPrefix.Length..];
        Assert.Equal(bash, argv.Split(' ')[0]);
        Assert.Equal("--login -i", argv[(bash.Length + 1)..]);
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
        // Both halves, spelled out: the winpty wrap and the bash it wraps are
        // separate argv tokens, and a mutation that drops either quoting or
        // either program must fail here.
        Assert.Equal(
            @"direct:C:\cygwin64\bin\winpty.exe C:\cygwin64\bin\bash.exe --login -i",
            p.Command);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_WinptyPresentWithSpaceInRoot_QuotesBothExes()
    {
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"C:\Program Files\Cygwin");

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\Program Files\Cygwin\bin\bash.exe");
        fs.AddFile(@"C:\Program Files\Cygwin\bin\winpty.exe");

        var p = Assert.Single(await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None));

        Assert.Equal(
            @"direct:""C:\Program Files\Cygwin\bin\winpty.exe"" ""C:\Program Files\Cygwin\bin\bash.exe"" --login -i",
            p.Command);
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
    public async System.Threading.Tasks.Task Discover_NetworkRoot_IsRefusedWithoutTouchingIt()
    {
        // Checking a dead share for bash.exe blocks the thread until SMB
        // gives up (~21 s measured), and at startup that thread is the UI
        // thread. The bash "exists" here, so only the guard can keep this
        // empty: a probe that asked the filesystem would return a profile.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"\\192.0.2.1\share\cygwin64");

        var fs = new FakeFileSystem();
        fs.AddFile(@"\\192.0.2.1\share\cygwin64\bin\bash.exe");

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        Assert.Empty(result);
    }

    [Theory]
    [InlineData(@"//192.0.2.1/share/cygwin64")]
    [InlineData(@"//?/UNC/192.0.2.1/share/cygwin64")]
    public async System.Threading.Tasks.Task Discover_ForwardSlashNetworkRoot_IsRefusedWithoutTouchingIt(string root)
    {
        // Win32 accepts "/" as a separator, so this is the same dead share as
        // the row above with its separators the other way round. The bash
        // "exists" here too: only a guard that normalises the spelling keeps
        // this empty, and a probe that missed it would stat the share.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, root);

        var fs = new FakeFileSystem();
        fs.AddFile(Path.Combine(root, "bin", "bash.exe"));

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        Assert.Empty(result);
    }

    /// <summary>
    /// A filesystem that answers yes to one path and records every path it
    /// is asked about. Unlike <see cref="FakeFileSystem"/>, which only shows
    /// what a test put in, this shows whether the probe asked: "never asked"
    /// is the claim the refusal rows make, and a lookup that was told no
    /// leaves no trace in the shared fake.
    /// </summary>
    private sealed class RecordingFileSystem(string exists) : IFileSystem
    {
        private readonly System.Text.StringBuilder _asked = new();

        /// <summary>Every path asked about so far, one per line. Empty when never asked.</summary>
        internal string Asked => _asked.ToString();

        public bool FileExists(string path)
        {
            _asked.AppendLine(path);
            return string.Equals(path, exists, StringComparison.Ordinal);
        }

        public string? GetKnownFolder(KnownFolderId id) => null;
        public DateTime? GetLastWriteTimeUtc(string path) => null;
        public Task<byte[]> ReadAllBytesAsync(string path, CancellationToken ct) => throw new NotSupportedException();
        public Task WriteAllBytesAsync(string path, byte[] bytes, CancellationToken ct) => throw new NotSupportedException();
    }

    [Theory]
    [InlineData("C:\\no\tsuch\\..\\real\\cygwin64")]
    [InlineData("C:\\no\nsuch\\..\\real\\cygwin64")]
    [InlineData("C:\\no\"such\\..\\real\\cygwin64")]
    public async System.Threading.Tasks.Task Discover_RootHoldingACharacterAPathCannotHold_IsRefusedWithoutTouchingIt(string root)
    {
        // Win32 resolves ".." lexically before it opens anything, so the
        // segment the bad character sits in never reaches the file: the bash
        // under this root is the one under C:\real\cygwin64, and File.Exists
        // says yes for it. Surfaced, the root then reaches the pane as text
        // the argv parser reads: it splits at a tab or a line feed, so
        // argv[0] is cut short, and a quote is syntax, so argv[0] is no
        // longer the path that was checked. The bash "exists" here too, so
        // only refusing the root keeps this empty.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, root);

        // The raw registry value, not the path Path.Combine would build: the
        // refusal has to happen before the path exists, on the string as
        // read. A probe that trimmed or normalised first would see a clean
        // root here and pass this row on the filesystem's answer.
        var bash = Path.Combine(root, "bin", "bash.exe");
        var fs = new RecordingFileSystem(bash);
        var probe = new CygwinProbe(reg, fs);

        var result = await probe.DiscoverAsync(CancellationToken.None);

        Assert.Empty(result);
        // An empty result alone would also pass for a probe that asked and
        // was told no. The filesystem must not have been asked at all.
        Assert.Equal(string.Empty, fs.Asked);
    }

    [Fact]
    public async System.Threading.Tasks.Task Discover_ExtendedLengthLocalRoot_IsFound()
    {
        // \\?\ is the local extended-length spelling of a drive path, not a
        // share: the network guard must let it through.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, @"\\?\C:\cygwin64");

        var fs = new FakeFileSystem();
        fs.AddFile(@"\\?\C:\cygwin64\bin\bash.exe");

        var p = Assert.Single(await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None));

        Assert.StartsWith(DirectPrefix, p.Command);
        Assert.Contains(@"\\?\C:\cygwin64\bin\bash.exe", p.Command);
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
    public async System.Threading.Tasks.Task Discover_32BitMachineRootWinsOver64BitUserRoot()
    {
        // The documented order: all-users before per-user, and only then the
        // 64-bit view before the 32-bit one. A per-user 64-bit install must
        // not outrank an all-users 32-bit one.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.CurrentUser, KeyPath, ValueName,
            @"C:\Users\me\cygwin64", RegistryBitness.Bitness64);
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName,
            @"C:\cygwin", RegistryBitness.Bitness32);

        var fs = new FakeFileSystem();
        fs.AddFile(@"C:\cygwin\bin\bash.exe");
        fs.AddFile(@"C:\Users\me\cygwin64\bin\bash.exe");

        var p = Assert.Single(await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None));

        Assert.Contains(@"C:\cygwin\bin\bash.exe", p.Command);
        Assert.DoesNotContain("cygwin64", p.Command);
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
        // Both installed in the same hive: the current (64-bit) one wins,
        // matching the order the probe reads views in.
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
        // setup.exe stores the root as typed. Path.Combine drops a trailing
        // separator on its own, and a drive root keeps its "C:" because the
        // separator stays attached to the root segment.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, KeyPath, ValueName, registered);

        var fs = new FakeFileSystem();
        fs.AddFile(expectedBash);

        var result = await new CygwinProbe(reg, fs).DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Equal(expectedBash, p.Command[DirectPrefix.Length..].Replace(" --login -i", "").Trim('"'));
    }
}
