using Ghostty.Core.Profiles;
using Xunit;

namespace Ghostty.Tests.Profiles.Fakes;

/// <summary>
/// The registry fake's model of Windows, pinned so it cannot drift back to a
/// guess. An earlier version of these tests was written against a fake that
/// kept every view separate under every hive, and that is not what Windows
/// does for HKCU: the real-registry test caught it. These rows are the
/// contract between the fake and the tests that rely on it.
/// </summary>
public sealed class FakeRegistryReaderTests
{
    private const string Key = @"SOFTWARE\FakeRegistryReaderTests";
    private const string Name = "value";

    [Fact]
    public void DefaultView_IsThe64BitView()
    {
        // Wintty is a 64-bit process, so that is what "no view given" means.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, Key, Name, "from-default");

        Assert.Equal("from-default", reg.ReadString(RegistryHive.LocalMachine, Key, Name, RegistryBitness.Bitness64));
        Assert.Null(reg.ReadString(RegistryHive.LocalMachine, Key, Name, RegistryBitness.Bitness32));
    }

    [Fact]
    public void LocalMachine_ViewsAreSeparatePlaces()
    {
        // The property any test of a 32-bit-view read depends on.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.LocalMachine, Key, Name, "sixty-four", RegistryBitness.Bitness64);
        reg.SetValue(RegistryHive.LocalMachine, Key, Name, "thirty-two", RegistryBitness.Bitness32);

        Assert.Equal("sixty-four", reg.ReadString(RegistryHive.LocalMachine, Key, Name, RegistryBitness.Bitness64));
        Assert.Equal("thirty-two", reg.ReadString(RegistryHive.LocalMachine, Key, Name, RegistryBitness.Bitness32));
    }

    [Fact]
    public void CurrentUser_ViewsAreShared()
    {
        // Windows shares HKCU between the views, so there is one value and
        // every view reads that same value back. (Two different values could
        // not coexist here, which is exactly what distinguishes HKCU from
        // HKLM above.)
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.CurrentUser, Key, Name, "written-as-64", RegistryBitness.Bitness64);

        Assert.Equal("written-as-64", reg.ReadString(RegistryHive.CurrentUser, Key, Name, RegistryBitness.Bitness64));
        Assert.Equal("written-as-64", reg.ReadString(RegistryHive.CurrentUser, Key, Name, RegistryBitness.Bitness32));
        Assert.Equal("written-as-64", reg.ReadString(RegistryHive.CurrentUser, Key, Name));
    }

    [Fact]
    public void CurrentUser_WrittenThrough32BitView_IsSeenByDefaultRead()
    {
        // The direction that matters for a per-user 32-bit install: it is
        // visible without asking for its view.
        var reg = new FakeRegistryReader();
        reg.SetValue(RegistryHive.CurrentUser, Key, Name, "written-as-32", RegistryBitness.Bitness32);

        Assert.Equal("written-as-32", reg.ReadString(RegistryHive.CurrentUser, Key, Name));
    }

    [Fact]
    public void MissingValue_ReadsNullInEveryView()
    {
        var reg = new FakeRegistryReader();

        Assert.Null(reg.ReadString(RegistryHive.LocalMachine, Key, Name));
        Assert.Null(reg.ReadString(RegistryHive.LocalMachine, Key, Name, RegistryBitness.Bitness32));
        Assert.Null(reg.ReadString(RegistryHive.CurrentUser, Key, Name, RegistryBitness.Bitness64));
        Assert.False(reg.KeyExists(RegistryHive.LocalMachine, Key));
    }
}
