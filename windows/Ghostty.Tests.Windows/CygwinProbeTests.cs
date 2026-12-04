using System.Threading;
using Ghostty.Core.Profiles;
using Ghostty.Core.Profiles.Probes;
using Xunit;

namespace Ghostty.Tests.Windows;

/// <summary>
/// App.xaml.cs's registration line is compiled only with the app project,
/// which needs the native ghostty.dll from a full zig build. This is the
/// nearest check that does not: the same constructor call, with the same
/// argument types, against the real implementations. If the probe's
/// parameters or their order drift from that call, this stops compiling.
/// It does not compile App.xaml.cs itself.
///
/// Read-only: the probe never writes, and neither does this test.
///
/// What a machine without Cygwin can show (the CI hosts, so far): the real
/// registry and filesystem answer without an exception, and no Cygwin means
/// no profile. A machine WITH Cygwin would additionally show the found
/// profile naming its bash; the second assertion covers that case, and is
/// simply not reached on a machine that has none.
/// </summary>
public sealed class CygwinProbeTests
{
    [Fact]
    public async System.Threading.Tasks.Task ConstructedWithProductionDependencies_DiscoversWithoutThrowing()
    {
        var registryReader = new WindowsRegistryReader();
        var fileSystem = new WindowsFileSystem();

        var probe = new CygwinProbe(registryReader, fileSystem);
        var result = await probe.DiscoverAsync(CancellationToken.None);

        // Whether Cygwin is installed on the build machine is not this test's
        // business; what is, is that the real registry and filesystem answer
        // without an exception, and that a found install has the bash it claims.
        Assert.NotNull(result);
        foreach (var profile in result)
        {
            Assert.Equal("cygwin", profile.Id);
            Assert.Contains(@"\bin\bash.exe", profile.Command);
        }
    }
}
