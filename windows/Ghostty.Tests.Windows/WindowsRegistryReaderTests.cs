using Ghostty.Core.Profiles;
using Xunit;

namespace Ghostty.Tests.Windows;

public sealed class WindowsRegistryReaderTests
{
    [Fact]
    public void KeyExists_HkcuSoftware_True()
    {
        var reg = new WindowsRegistryReader();
        Assert.True(reg.KeyExists(RegistryHive.CurrentUser, @"Software"));
    }

    [Fact]
    public void KeyExists_Nonexistent_False()
    {
        var reg = new WindowsRegistryReader();
        Assert.False(reg.KeyExists(RegistryHive.LocalMachine,
            @"SOFTWARE\Definitely\Not\A\Real\Key\Xyz"));
    }

    [Fact]
    public void ReadString_MissingValue_ReturnsNull()
    {
        var reg = new WindowsRegistryReader();
        var v = reg.ReadString(RegistryHive.CurrentUser, @"Software", "NoSuchValueName");
        Assert.Null(v);
    }

    /// <summary>
    /// What can be proven about registry views from a test that needs no
    /// elevation. Written for the Cygwin probe (#3315): setup-x86.exe puts an
    /// all-users key in HKLM's 32-bit view, which a 64-bit process cannot see
    /// by default, and a probe that silently misses it looks exactly like
    /// "Cygwin is not installed".
    ///
    /// Two different facts, and only one of them is testable here:
    ///
    /// HKCU\SOFTWARE is SHARED between the views (Microsoft's "Shared and
    /// Redirected Registry Keys" table; confirmed by measurement: a value
    /// written through the 64-bit handle is read through the 32-bit one, and
    /// vice versa). So a per-user Cygwin is found from either view, and the
    /// reader asking twice is harmless but redundant. This is pinned below,
    /// because an earlier version of this very test assumed the opposite and
    /// was wrong.
    ///
    /// HKLM\SOFTWARE is REDIRECTED: the views are separate places. That is
    /// the case the reader's view argument exists for, and it is taken from
    /// the two sources that state it rather than asserted by a test: the
    /// table above, and cygwin-setup's mount.h, which opens the key with
    /// KEY_WOW64_64KEY or KEY_WOW64_32KEY by install architecture. Proving it
    /// by writing would need an elevated test process, which this suite is
    /// not; what is checked here is only that the reader accepts each view
    /// and answers consistently where the truth is known.
    ///
    /// Touches only this test's own key under HKCU, created here and removed
    /// in finally. HKCU because it needs no elevation; nothing about the
    /// machine's installed software is read or written.
    /// </summary>
    [Fact]
    public void ReadString_HkcuSoftwareIsSharedBetweenViews()
    {
        if (!Environment.Is64BitProcess)
        {
            // The premise is a 64-bit process with a 32-bit view to miss.
            return;
        }

        var subKey = @"Software\WinttyTests\RegistryView_" + Guid.NewGuid().ToString("N");
        var reader = new WindowsRegistryReader();

        try
        {
            Write64(subKey, "rootdir", @"C:\cygwin-written-through-64-bit-handle");

            // Written once, on purpose: two writes under one HKCU path would
            // collide, because the views are the same storage here.
            Assert.Equal(@"C:\cygwin-written-through-64-bit-handle",
                reader.ReadString(RegistryHive.CurrentUser, subKey, "rootdir", RegistryBitness.Bitness64));
            Assert.Equal(@"C:\cygwin-written-through-64-bit-handle",
                reader.ReadString(RegistryHive.CurrentUser, subKey, "rootdir", RegistryBitness.Bitness32));
            Assert.Equal(@"C:\cygwin-written-through-64-bit-handle",
                reader.ReadString(RegistryHive.CurrentUser, subKey, "rootdir"));
        }
        finally
        {
            // The views share storage for this path, so one removal clears
            // both, but both are attempted so a surprise costs nothing.
            TryDelete64(subKey);
            TryDelete32(subKey);
        }
    }

    /// <summary>
    /// An unknown bitness is a programming error, not a missing key: it must
    /// throw rather than quietly answer from some default view.
    /// </summary>
    [Fact]
    public void ReadString_UnknownBitness_Throws()
    {
        var reg = new WindowsRegistryReader();
        Assert.Throws<ArgumentOutOfRangeException>(() =>
            reg.ReadString(RegistryHive.CurrentUser, @"Software", "x", (RegistryBitness)42));
    }

    private static void Write64(string subKey, string name, string value)
    {
        using var baseKey = Microsoft.Win32.RegistryKey.OpenBaseKey(
            Microsoft.Win32.RegistryHive.CurrentUser, Microsoft.Win32.RegistryView.Registry64);
        using var key = baseKey.CreateSubKey(subKey, writable: true);
        key.SetValue(name, value, Microsoft.Win32.RegistryValueKind.String);
    }

    private static void TryDelete64(string subKey)
    {
        using var baseKey = Microsoft.Win32.RegistryKey.OpenBaseKey(
            Microsoft.Win32.RegistryHive.CurrentUser, Microsoft.Win32.RegistryView.Registry64);
        baseKey.DeleteSubKeyTree(subKey, throwOnMissingSubKey: false);
    }

    private static void TryDelete32(string subKey)
    {
        using var baseKey = Microsoft.Win32.RegistryKey.OpenBaseKey(
            Microsoft.Win32.RegistryHive.CurrentUser, Microsoft.Win32.RegistryView.Registry32);
        baseKey.DeleteSubKeyTree(subKey, throwOnMissingSubKey: false);
    }
}
