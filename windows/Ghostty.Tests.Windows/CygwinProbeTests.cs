using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using Ghostty.Core.Profiles;
using Ghostty.Core.Profiles.Probes;
using Xunit;

namespace Ghostty.Tests.Windows;

/// <summary>
/// The Cygwin probe against the real Windows registry and filesystem, built
/// the way App.xaml.cs registers it: same constructor, same argument types.
/// If the probe's parameters or their order drift from that call, this stops
/// compiling. It does not compile App.xaml.cs itself.
///
/// Read-only: the probe never writes, and neither do these tests.
///
/// Cygwin is not installed on every host (the CI images, so far), and a test
/// that only asserted "no profile" there would prove nothing. The first test
/// therefore skips with a reason, decided by CygwinRoot's independent walk of
/// the registry. The second needs no Cygwin at all.
/// </summary>
public sealed class CygwinProbeTests
{
    // The marker libghostty reads in band to run a command as an argv
    // (Command.fromHost). Spelled out rather than taken from the production
    // constant: this is the contract with the native side.
    private const string DirectPrefix = "direct:";

    /// <summary>
    /// A registry that hands back one root for every hive and view, and holds
    /// its first read until the test releases it. That makes "the caller got
    /// a pending task" observable without a stopwatch: a discovery that ran
    /// the probe inline cannot return until the read does.
    /// </summary>
    private sealed class HeldRegistry(string root) : IRegistryReader
    {
        internal readonly ManualResetEventSlim Entered = new(false);
        internal readonly ManualResetEventSlim Finished = new(false);
        internal readonly ManualResetEventSlim Release = new(false);

        public string? ReadString(RegistryHive hive, string keyPath, string valueName)
            => ReadString(hive, keyPath, valueName, RegistryBitness.Default);

        public string? ReadString(RegistryHive hive, string keyPath, string valueName, RegistryBitness view)
        {
            Entered.Set();
            // Bounded so a caller that runs the probe inline still gets an
            // answer; the test then sees Finished set and fails on the
            // contract instead of hanging the test host.
            Release.Wait(TimeSpan.FromSeconds(10));
            Finished.Set();
            return root;
        }

        public bool KeyExists(RegistryHive hive, string keyPath) => true;
    }

    /// <summary>
    /// The one file the probe should find: its bash. Everything else is
    /// absent, as a test host without Cygwin is.
    /// </summary>
    private sealed class OneFileSystem(string file) : IFileSystem
    {
        public bool FileExists(string path) => string.Equals(path, file, StringComparison.OrdinalIgnoreCase);
        public string? GetKnownFolder(KnownFolderId id) => null;
        public DateTime? GetLastWriteTimeUtc(string path) => null;
        public Task<byte[]> ReadAllBytesAsync(string path, CancellationToken ct)
            => throw new NotSupportedException();
        public Task WriteAllBytesAsync(string path, byte[] bytes, CancellationToken ct)
            => throw new NotSupportedException();
    }

    [CygwinFact]
    public async Task Discover_WithARealCygwin_NamesItsBashAsAnArgv()
    {
        var root = CygwinRoot.Root;
        var bash = CygwinRoot.Bash;
        Assert.True(File.Exists(bash));

        var probe = new CygwinProbe(new WindowsRegistryReader(), new WindowsFileSystem());
        var result = await probe.DiscoverAsync(CancellationToken.None);

        var p = Assert.Single(result);
        Assert.Equal("cygwin", p.Id);
        Assert.Equal("Cygwin", p.Name);
        Assert.Equal("cygwin", p.ProbeId);
        Assert.Equal(new IconSpec.BundledKey("bash"), p.Icon);

        // direct: keeps the argv off cmd.exe; the bash it names is the one on
        // disk, and the winpty wrap follows the file beside it.
        Assert.StartsWith(DirectPrefix, p.Command);
        var argv = p.Command[DirectPrefix.Length..];
        Assert.Contains(bash, argv);
        Assert.EndsWith("--login -i", argv);

        var winpty = Path.Combine(root, "bin", "winpty.exe");
        if (File.Exists(winpty))
        {
            Assert.Contains(winpty, argv);
            Assert.True(
                argv.IndexOf(winpty, StringComparison.Ordinal)
                    < argv.IndexOf(bash, StringComparison.Ordinal),
                "winpty wraps bash, so it must come first: " + argv);
        }
        else
        {
            // The whole command is bash and its arguments: the wrap follows
            // winpty.exe on disk, not a substring of the install's path, so a
            // root whose own name contains "winpty" cannot fake the wrap.
            Assert.Equal(ProbeUtil.QuoteIfNeeded(bash) + " --login -i", argv);
        }
    }

    [Fact]
    public async Task DiscoverAsync_RunsTheProbeOffTheCallersThread()
    {
        // At startup the caller is the UI thread (ProfileRegistry starts
        // discovery from its constructor), and a dead share blocks the probe
        // in File.Exists for the SMB connect timeout (~21 s measured), so the
        // caller must get a pending task back and the probing must run
        // elsewhere. HeldRegistry makes that observable without a stopwatch:
        // its read cannot finish until this test releases it, so a discovery
        // that ran the probe inline returns with Finished already set.
        var bash = @"C:\cygwin64\bin\bash.exe";
        var reg = new HeldRegistry(@"C:\cygwin64");
        var service = new DiscoveryService(new[] { new CygwinProbe(reg, new OneFileSystem(bash)) });

        var task = service.DiscoverAsync(CancellationToken.None);
        try
        {
            Assert.True(reg.Entered.Wait(TimeSpan.FromSeconds(10)), "the probe never started");
            Assert.False(reg.Finished.IsSet, "discovery ran the probe on the caller's thread");
        }
        finally
        {
            reg.Release.Set();
        }

        var p = Assert.Single(await task);
        Assert.Equal("direct:" + bash + " --login -i", p.Command);
    }
}
