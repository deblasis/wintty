using System;
using System.IO;
using System.Runtime.Versioning;
using System.Security;
using Microsoft.Win32;

namespace Ghostty.Core.Profiles;

/// <summary>
/// Production IRegistryReader. Read-only by design; probes never write.
/// Missing keys/values return null/false rather than throwing.
///
/// This is the one IRegistryReader implementation that reads the registry
/// through Microsoft.Win32.Registry, so the two "RegistryHive"s and the two
/// view enums meet here. The BCL's are always written with their full name;
/// bare names are this assembly's.
/// </summary>
[SupportedOSPlatform("windows")]
internal sealed class WindowsRegistryReader : IRegistryReader
{
    public string? ReadString(RegistryHive hive, string keyPath, string valueName)
        => ReadString(hive, keyPath, valueName, RegistryBitness.Default);

    public string? ReadString(RegistryHive hive, string keyPath, string valueName, RegistryBitness bitness)
    {
        using var key = TryOpen(hive, keyPath, bitness);
        if (key is null) return null;
        try
        {
            return key.GetValue(valueName) as string;
        }
        catch (UnauthorizedAccessException) { return null; }
        catch (SecurityException) { return null; }
        catch (IOException) { return null; }
    }

    public bool KeyExists(RegistryHive hive, string keyPath)
    {
        using var key = TryOpen(hive, keyPath, RegistryBitness.Default);
        return key is not null;
    }

    // Returns null on missing key OR on access-denied OR on I/O failure.
    // Probes run speculatively across candidate keys; a restricted HKLM
    // subtree or a transient hive I/O error must not abort discovery.
    private static RegistryKey? TryOpen(RegistryHive hive, string keyPath, RegistryBitness bitness)
    {
        // Default hands back the process-wide cached base keys, which must
        // not be disposed here: other code shares them for the life of the
        // process. The other bitnesses return a handle this call owns.
        var ownsRoot = bitness != RegistryBitness.Default;
        try
        {
            var root = OpenRoot(hive, bitness);
            if (ownsRoot)
            {
                using (root)
                {
                    return root.OpenSubKey(keyPath);
                }
            }

            return root.OpenSubKey(keyPath);
        }
        catch (UnauthorizedAccessException) { return null; }
        catch (SecurityException) { return null; }
        catch (IOException) { return null; }
    }

    // The view belongs to the hive handle, so it is chosen when the base key
    // is opened, not later on OpenSubKey. Default keeps the process's own
    // view: what the cached Registry.LocalMachine / Registry.CurrentUser keys
    // give, and what every probe read before bitness existed.
    private static RegistryKey OpenRoot(RegistryHive hive, RegistryBitness bitness)
    {
        var bclHive = hive switch
        {
            RegistryHive.LocalMachine => Microsoft.Win32.RegistryHive.LocalMachine,
            RegistryHive.CurrentUser => Microsoft.Win32.RegistryHive.CurrentUser,
            _ => throw new ArgumentOutOfRangeException(nameof(hive), hive, null),
        };

        return bitness switch
        {
            RegistryBitness.Default => bclHive == Microsoft.Win32.RegistryHive.LocalMachine
                ? Registry.LocalMachine
                : Registry.CurrentUser,

            RegistryBitness.Bitness64 =>
                RegistryKey.OpenBaseKey(bclHive, Microsoft.Win32.RegistryView.Registry64),

            RegistryBitness.Bitness32 =>
                RegistryKey.OpenBaseKey(bclHive, Microsoft.Win32.RegistryView.Registry32),

            _ => throw new ArgumentOutOfRangeException(nameof(bitness), bitness, null),
        };
    }
}
