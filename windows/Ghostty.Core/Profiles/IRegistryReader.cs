namespace Ghostty.Core.Profiles;

/// <summary>
/// Registry hive selector. Local enum so Ghostty.Core does not depend
/// on Microsoft.Win32.Registry, which is Windows-only at runtime even
/// though the types are cross-platform.
/// </summary>
public enum RegistryHive
{
    LocalMachine,
    CurrentUser,
}

/// <summary>
/// Which registry view a read targets. On 64-bit Windows, HKLM\SOFTWARE has
/// two views, 64-bit and 32-bit (WOW6432Node), and a process sees only its
/// own bitness unless it asks. Cygwin's installer picks its view by the
/// install's architecture, so its probe has to ask.
///
/// This is not true of every hive. HKCU\SOFTWARE is shared between the views
/// (Microsoft, "Shared and Redirected Registry Keys"): a value there is
/// visible from either, so asking for a view under HKCU is harmless but
/// redundant. WindowsRegistryReaderTests pins that by measurement.
///
/// Named "Bitness", not "View", on purpose: Ghostty.Core does not reference
/// Microsoft.Win32.Registry, and a type with the same name here would make
/// every use inside the production reader ambiguous.
/// </summary>
public enum RegistryBitness
{
    /// <summary>The process's own view: what every probe read before this
    /// enum existed, and still the default.</summary>
    Default,

    /// <summary>The 64-bit view, from a process of either bitness.</summary>
    Bitness64,

    /// <summary>The 32-bit view, from a process of either bitness.</summary>
    Bitness32,
}

/// <summary>
/// Read-only registry access. Probes never write. Production wrapper
/// uses Microsoft.Win32.Registry; tests use FakeRegistryReader.
/// </summary>
public interface IRegistryReader
{
    string? ReadString(RegistryHive hive, string keyPath, string valueName);
    bool KeyExists(RegistryHive hive, string keyPath);

    /// <summary>
    /// <see cref="ReadString"/> against a specific registry view. A default
    /// interface member so the test fake and any other implementer keep
    /// compiling: one that does not know about views answers from the only
    /// view it has.
    /// </summary>
    string? ReadString(RegistryHive hive, string keyPath, string valueName, RegistryBitness view)
        => ReadString(hive, keyPath, valueName);
}
