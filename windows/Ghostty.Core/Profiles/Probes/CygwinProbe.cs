using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;

namespace Ghostty.Core.Profiles.Probes;

/// <summary>
/// Probes a Cygwin install and surfaces its bash as a profile.
///
/// Detection is registry-based, unlike MSYS2's well-known root: Cygwin's
/// setup.exe asks where to install, so there is no path to trust. The key is
/// the one the installer writes and reads back itself (mount.cc in
/// cygwin-setup): <c>SOFTWARE\Cygwin\setup</c>, value <c>rootdir</c>. setup.exe
/// writes HKCU instead of HKLM whenever HKLM is refused, so a machine can
/// hold either; both are read, and the all-users root wins when both exist
/// because every account can reach it.
///
/// The registry view matters. setup.exe opens its key with KEY_WOW64_64KEY
/// for a 64-bit install and KEY_WOW64_32KEY for a 32-bit one (mount.h), and
/// setup-x86.exe is still downloadable, so both installs exist. Wintty is a
/// 64-bit process and would see only the 64-bit view by default, so the
/// 32-bit view is asked for explicitly. A leftover 32-bit Cygwin is then
/// found instead of silently missed.
///
/// Only <c>rootdir</c> is read. The installer also writes an arch-specific
/// copy under <c>setup\x86_64</c>, but create_install_root writes it from the
/// same value one line later, so it adds a key and no information.
///
/// The command reuses GitBashProbe's launch shape: <c>--login -i</c> sources
/// /etc/profile, as the bash launcher setup.exe puts on the Start menu does.
/// winpty.exe is wrapped in when it is present beside bash, for the same
/// job-control reason Git Bash and MSYS2 have it, and left out when it is
/// not: the wrap follows the files on disk, not an assumption about what
/// Cygwin packages.
/// </summary>
internal sealed class CygwinProbe(IRegistryReader reg, IFileSystem fs) : IInstalledShellProbe
{
    public string ProbeId => "cygwin";

    private const string KeyPath = @"SOFTWARE\Cygwin\setup";
    private const string ValueName = "rootdir";

    public Task<IReadOnlyList<DiscoveredProfile>> DiscoverAsync(CancellationToken ct)
    {
        // Each candidate root is accepted only if its bash is really there: a
        // leftover key from an uninstall must neither surface a profile whose
        // command fails on first launch, nor hide a real install behind it.
        var install = FindInstall();
        if (install is null)
            return Task.FromResult<IReadOnlyList<DiscoveredProfile>>(System.Array.Empty<DiscoveredProfile>());

        var winpty = Path.Combine(install.Value.Root, "bin", "winpty.exe");
        var command = fs.FileExists(winpty)
            ? $"{ProbeUtil.QuoteIfNeeded(winpty)} {ProbeUtil.QuoteIfNeeded(install.Value.Bash)} --login -i"
            : $"{ProbeUtil.QuoteIfNeeded(install.Value.Bash)} --login -i";

        var profile = new DiscoveredProfile(
            Id: "cygwin",
            Name: "Cygwin",
            Command: command,
            ProbeId: ProbeId,
            Icon: new IconSpec.BundledKey("bash"));

        return Task.FromResult<IReadOnlyList<DiscoveredProfile>>(new[] { profile });
    }

    /// <summary>
    /// The first install root that really has a bash.exe, with that bash's
    /// full path, or null.
    ///
    /// Candidate order, most preferred first: all-users before per-user (every
    /// account can reach an all-users install), and the 64-bit view before the
    /// 32-bit one (a current Cygwin writes the 64-bit view). A candidate whose
    /// bash.exe is missing is skipped rather than returned, so a stale key
    /// cannot hide a real install that comes after it.
    /// </summary>
    private (string Root, string Bash)? FindInstall()
    {
        foreach (var view in new[] { RegistryBitness.Bitness64, RegistryBitness.Bitness32 })
        {
            foreach (var hive in new[] { RegistryHive.LocalMachine, RegistryHive.CurrentUser })
            {
                var root = reg.ReadString(hive, KeyPath, ValueName, view);
                if (string.IsNullOrEmpty(root)) continue;

                // Trim a trailing separator the registry value may carry, so
                // Path.Combine yields <root>\bin\bash.exe and never a doubled one.
                // A drive root ("C:\\") is left alone: trimmed to "C:" it would
                // mean the current directory on that drive, not its root, and
                // Cygwin installed at a drive root is a legal install.
                var trimmed = root.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                if (trimmed.Length > 0 && Path.IsPathFullyQualified(trimmed)) root = trimmed;

                var bash = Path.Combine(root, "bin", "bash.exe");
                if (fs.FileExists(bash)) return (root, bash);
            }
        }

        return null;
    }
}
