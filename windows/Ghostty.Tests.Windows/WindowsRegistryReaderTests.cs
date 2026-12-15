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
    /// HKLM\SOFTWARE is REDIRECTED: the 64-bit and 32-bit views are separate
    /// places, and the reader's view argument exists because of it (an x86
    /// installer puts an all-users key in the 32-bit view, which a 64-bit
    /// process cannot see by default, so a read that silently missed it looks
    /// exactly like a key that was never written).
    ///
    /// Written through the views would need an elevated process, so this reads
    /// a value Windows itself keeps in both: ProgramFilesDir is
    /// "C:\Program Files" in the 64-bit view and "C:\Program Files (x86)" in
    /// the 32-bit one. A reader that ignored the view argument, or opened the
    /// wrong view for either, reads the same string twice.
    /// </summary>
    [Fact]
    public void ReadString_HklmSoftwareIsRedirectedBetweenViews()
    {
        if (!Environment.Is64BitOperatingSystem)
        {
            // No second view to tell apart.
            return;
        }

        var reader = new WindowsRegistryReader();
        const string keyPath = @"SOFTWARE\Microsoft\Windows\CurrentVersion";
        const string valueName = "ProgramFilesDir";

        var view64 = reader.ReadString(RegistryHive.LocalMachine, keyPath, valueName, RegistryBitness.Bitness64);
        var view32 = reader.ReadString(RegistryHive.LocalMachine, keyPath, valueName, RegistryBitness.Bitness32);
        var viewDefault = reader.ReadString(RegistryHive.LocalMachine, keyPath, valueName);

        Assert.False(string.IsNullOrEmpty(view64));
        Assert.False(string.IsNullOrEmpty(view32));

        // The premise the (x86) assertions rest on: the two views really do
        // hold different directories here, instead of the test looking like a
        // reader bug on an image that redirected ProgramFilesDir.
        Assert.False(
            string.Equals(view64, view32, StringComparison.OrdinalIgnoreCase),
            $"Both registry views hold \"{view64}\": ProgramFilesDir is redirected to one path on this image, "
            + "so the (x86) assertions below have no premise here");

        Assert.DoesNotContain("(x86)", view64, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("(x86)", view32, StringComparison.OrdinalIgnoreCase);

        // No view given is the process's own view, as it always was.
        Assert.Equal(Environment.Is64BitProcess ? view64 : view32, viewDefault);
    }

    /// <summary>
    /// HKCU\SOFTWARE is SHARED between the views (Microsoft's "Shared and
    /// Redirected Registry Keys" table; confirmed by measurement: a value
    /// written through the 64-bit handle is read through the 32-bit one, and
    /// vice versa). So a per-user key is found from either view, and the
    /// reader asking twice is harmless but redundant. This is pinned here
    /// because an earlier version of this very test assumed the opposite and
    /// was wrong.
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

        var subKey = ParentKey + @"\RegistryView_" + Guid.NewGuid().ToString("N");
        var reader = new WindowsRegistryReader();
        var createdParent = !ParentKeyExists();

        try
        {
            Write64(subKey, "rootdir", @"C:\value-written-through-64-bit-handle");

            // Written once, on purpose: two writes under one HKCU path would
            // collide, because the views are the same storage here.
            Assert.Equal(@"C:\value-written-through-64-bit-handle",
                reader.ReadString(RegistryHive.CurrentUser, subKey, "rootdir", RegistryBitness.Bitness64));
            Assert.Equal(@"C:\value-written-through-64-bit-handle",
                reader.ReadString(RegistryHive.CurrentUser, subKey, "rootdir", RegistryBitness.Bitness32));
            Assert.Equal(@"C:\value-written-through-64-bit-handle",
                reader.ReadString(RegistryHive.CurrentUser, subKey, "rootdir"));
        }
        finally
        {
            // The views share storage for this path, so one removal clears
            // both, but both are attempted so a surprise costs nothing.
            TryDelete64(subKey);
            TryDelete32(subKey);
            if (createdParent) TryDeleteEmptyParent();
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

    // The tree this fixture owns under HKCU. CreateSubKey makes the parent
    // implicitly, so the test that creates it also takes it away again.
    private const string ParentKey = @"Software\WinttyTests";

    private static void Write64(string subKey, string name, string value)
    {
        using var baseKey = Microsoft.Win32.RegistryKey.OpenBaseKey(
            Microsoft.Win32.RegistryHive.CurrentUser, Microsoft.Win32.RegistryView.Registry64);
        using var key = baseKey.CreateSubKey(subKey, writable: true);
        key.SetValue(name, value, Microsoft.Win32.RegistryValueKind.String);
    }

    private static bool ParentKeyExists()
    {
        using var baseKey = Microsoft.Win32.RegistryKey.OpenBaseKey(
            Microsoft.Win32.RegistryHive.CurrentUser, Microsoft.Win32.RegistryView.Registry64);
        using var key = baseKey.OpenSubKey(ParentKey);
        return key is not null;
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

    // Best effort, and only when this test is the one that created the
    // parent: DeleteSubKey refuses a key that still has subkeys, which is
    // exactly the case where another test (or a parallel run) owns one.
    private static void TryDeleteEmptyParent()
    {
        try
        {
            using var baseKey = Microsoft.Win32.RegistryKey.OpenBaseKey(
                Microsoft.Win32.RegistryHive.CurrentUser, Microsoft.Win32.RegistryView.Registry64);
            baseKey.DeleteSubKey(ParentKey, throwOnMissingSubKey: false);
        }
        catch (InvalidOperationException) { }
        catch (ArgumentException) { }
        catch (UnauthorizedAccessException) { }
        catch (IOException) { }
    }
}
