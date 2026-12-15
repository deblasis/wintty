using System;
using System.IO;
using System.Threading;
using Ghostty.Core.Profiles;
using Ghostty.Core.Profiles.Probes;

namespace Ghostty.Tests.Windows;

/// <summary>
/// Answers "is a Cygwin install visible from this host?", and hands back its
/// root and bash so the gated test does not have to ask again.
///
/// It exists as a gate rather than as an early-out inside the test because an
/// early-out that returns is recorded by xunit as a pass: a test that ran
/// nothing then reports the same green as a test that proved something.
/// Skipping says what actually happened.
///
/// It reads the registry through the production reader but walks the hives and
/// views itself. Leaning on the probe under test would make "the probe no
/// longer finds Cygwin" skip instead of fail.
///
/// Cached for the lifetime of the test host: xunit reads Skip at discovery,
/// once per decorated test.
/// </summary>
internal static class CygwinRoot
{
    private const string KeyPath = @"SOFTWARE\Cygwin\setup";
    private const string ValueName = "rootdir";

    private static readonly Lazy<(string? Root, string? Bash, string? Unavailable)> Result =
        new(Detect, LazyThreadSafetyMode.ExecutionAndPublication);

    /// <summary>Null when an install was found, otherwise a reason for a CI log.</summary>
    internal static string? Unavailable => Result.Value.Unavailable;

    /// <summary>The install root. Non-null whenever <see cref="Unavailable"/> is null.</summary>
    internal static string Root => Result.Value.Root!;

    /// <summary>Its <c>bin\bash.exe</c>, the file the probe's command must name.</summary>
    internal static string Bash => Result.Value.Bash!;

    private static (string? Root, string? Bash, string? Unavailable) Detect()
    {
        try
        {
            var reg = new WindowsRegistryReader();
            foreach (var hive in new[] { RegistryHive.LocalMachine, RegistryHive.CurrentUser })
            {
                foreach (var view in new[] { RegistryBitness.Bitness64, RegistryBitness.Bitness32 })
                {
                    var root = reg.ReadString(hive, KeyPath, ValueName, view);
                    if (string.IsNullOrEmpty(root)) continue;

                    // A share root is refused by the probe, so it is not a
                    // Cygwin this machine will surface. Asking File.Exists
                    // about it here would also stall xunit discovery for the
                    // SMB timeout on a host whose share is gone.
                    if (CygwinProbe.IsNetworkRoot(root)) continue;

                    // Refused by the probe as well. A root holding such a
                    // character is not one the probe surfaces, and a bash
                    // File.Exists reports under it is not the command the
                    // probe would name.
                    if (CygwinProbe.HasCharactersAPathCannotHold(root)) continue;

                    var bash = Path.Combine(root, "bin", "bash.exe");
                    if (File.Exists(bash)) return (root, bash, null);
                }
            }

            return (null, null,
                "No Cygwin install is visible on this host: neither registry hive, in either view, "
                + @"holds a local rootdir whose bin\bash.exe exists (a network root, or one "
                + "holding a character a path cannot, is refused)");
        }
        catch (Exception ex)
        {
            // A registry that cannot be read is not a verdict about whether
            // Cygwin is installed; the reason says which of the two it was.
            return (null, null, "The Cygwin registry root could not be read: " + ex.Message);
        }
    }
}
