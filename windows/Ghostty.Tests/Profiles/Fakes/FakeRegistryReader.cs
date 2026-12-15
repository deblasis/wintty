using System.Collections.Generic;
using Ghostty.Core.Profiles;

namespace Ghostty.Tests.Profiles.Fakes;

/// <summary>
/// Dictionary-backed registry fake. Tests configure values via
/// <see cref="SetValue"/>; absent keys/values return null/false.
///
/// Values carry the registry view they were set in, and the fake models what
/// Windows does with those views, which differs by hive:
///
/// <list type="bullet">
/// <item><b>HKLM</b>: the 64-bit and 32-bit views are separate places. A
/// 64-bit process reads the 64-bit one by default and cannot see the other
/// unless it asks. A 32-bit installer writes the 32-bit one.</item>
/// <item><b>HKCU</b>: the views are shared for the paths a probe reads. A
/// value is visible from either view, so asking twice finds the same key
/// (harmless, redundant). Source: Microsoft's "Shared and Redirected Registry
/// Keys" table, and measured in WindowsRegistryReaderTests.</item>
/// </list>
///
/// <see cref="SetValue"/> without a view writes the default view, so every
/// test that predates registry bitness reads what it always read. Wintty is a
/// 64-bit process, so its default view IS the 64-bit view; the fake says so.
///
/// Keeping the HKLM views apart is what lets a test tell "asked for the 32-bit
/// view" from "was handed it": a value set in the 32-bit view is invisible to
/// a read of the 64-bit one. The HKCU sharing means a 32-bit-only value
/// belongs under HKLM: under HKCU it would be found even by a read that never
/// asked for the 32-bit view.
/// </summary>
internal sealed class FakeRegistryReader : IRegistryReader
{
    private readonly Dictionary<string, string> _values = new();
    private readonly HashSet<string> _keys = new();

    public void SetKey(RegistryHive hive, string keyPath)
        => _keys.Add(KeyKey(hive, keyPath));

    public void SetValue(RegistryHive hive, string keyPath, string valueName, string value)
        => SetValue(hive, keyPath, valueName, value, RegistryBitness.Default);

    public void SetValue(RegistryHive hive, string keyPath, string valueName, string value, RegistryBitness bitness)
    {
        _values[ValueKey(hive, keyPath, valueName, bitness)] = value;
        _keys.Add(KeyKey(hive, keyPath));
    }

    public string? ReadString(RegistryHive hive, string keyPath, string valueName)
        => ReadString(hive, keyPath, valueName, RegistryBitness.Default);

    public string? ReadString(RegistryHive hive, string keyPath, string valueName, RegistryBitness bitness)
        => _values.TryGetValue(ValueKey(hive, keyPath, valueName, bitness), out var v) ? v : null;

    public bool KeyExists(RegistryHive hive, string keyPath)
        => _keys.Contains(KeyKey(hive, keyPath));

    private static string KeyKey(RegistryHive hive, string keyPath) => $"{hive}::{keyPath}";

    private static string ValueKey(RegistryHive hive, string keyPath, string valueName, RegistryBitness bitness)
        => $"{hive}::{keyPath}::{valueName}::{Canonical(hive, bitness)}";

    // Three labels, two real views under HKLM, and one under HKCU.
    //  - A 64-bit process's default view is its 64-bit view.
    //  - HKCU shares its Software tree between the views, so every label
    //    there names the same place.
    private static RegistryBitness Canonical(RegistryHive hive, RegistryBitness bitness)
    {
        if (bitness == RegistryBitness.Default) bitness = RegistryBitness.Bitness64;
        if (hive == RegistryHive.CurrentUser) bitness = RegistryBitness.Bitness64;
        return bitness;
    }
}
