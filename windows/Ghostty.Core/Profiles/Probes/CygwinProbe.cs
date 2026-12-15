using System;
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
/// The command reuses GitBashProbe's launch shape: <c>--login -i</c> is an
/// interactive login shell, so it sources /etc/profile and sets up the
/// default Cygwin environment, as it does for Git Bash and MSYS2 here.
/// winpty.exe is wrapped in when it is present beside bash, for the same
/// job-control reason Git Bash and MSYS2 have it, and left out when it is
/// not: the wrap follows the files on disk, not an assumption about what
/// Cygwin packages.
///
/// The command carries libghostty's <c>direct:</c> prefix, so it reaches the
/// pane as an argv. As a plain string it is at the mercy of the root: the
/// installer lets the user type it, libghostty hands any string holding a
/// cmd.exe metacharacter to <c>cmd.exe /C</c>, and cmd then splits an
/// unquoted path at <c>&amp;</c> and expands <c>%VAR%</c> even inside quotes.
/// A root like <c>D:\R&amp;D\cygwin64</c> would open a dead pane. Quoting
/// cannot fix the <c>%</c> case, so the probe does not try to out-guess
/// cmd.exe: it marks the string as an argv, which its shape already is.
/// Settings shows it without the marker
/// (<see cref="PaneCommandPolicy.DisplayCommand"/>); launch paths keep it.
/// </summary>
internal sealed class CygwinProbe(IRegistryReader reg, IFileSystem fs) : IInstalledShellProbe
{
    public string ProbeId => "cygwin";

    private const string KeyPath = @"SOFTWARE\Cygwin\setup";
    private const string ValueName = "rootdir";

    /// <summary>
    /// Probing runs on a pool thread, not the caller's. Discovery can happen
    /// at startup on the UI thread (ProfileRegistry starts it from its
    /// constructor), and every candidate root is a filesystem touch: a dead
    /// network share blocks its thread until SMB gives up (measured ~21 s).
    /// Running it here also leaves the returned task unfinished when the
    /// caller gets it, so the caller's await yields instead of running the
    /// whole probe inline.
    /// </summary>
    public Task<IReadOnlyList<DiscoveredProfile>> DiscoverAsync(CancellationToken ct)
        => Task.Run<IReadOnlyList<DiscoveredProfile>>(() => Discover(ct), ct);

    private IReadOnlyList<DiscoveredProfile> Discover(CancellationToken ct)
    {
        // Each candidate root is accepted only if its bash is really there: a
        // leftover key from an uninstall must neither surface a profile whose
        // command fails on first launch, nor hide a real install behind it.
        var install = FindInstall(ct);
        if (install is null) return Array.Empty<DiscoveredProfile>();

        var bash = install.Value.Bash;
        var winpty = Path.Combine(install.Value.Root, "bin", "winpty.exe");
        var command = PaneCommandPolicy.SurfaceArgvPrefix
            + (fs.FileExists(winpty)
                ? $"{ProbeUtil.QuoteIfNeeded(winpty)} {ProbeUtil.QuoteIfNeeded(bash)} --login -i"
                : $"{ProbeUtil.QuoteIfNeeded(bash)} --login -i");

        return new[]
        {
            new DiscoveredProfile(
                Id: "cygwin",
                Name: "Cygwin",
                Command: command,
                ProbeId: ProbeId,
                Icon: new IconSpec.BundledKey("bash")),
        };
    }

    /// <summary>
    /// The first install root that really has a bash.exe, with that bash's
    /// full path, or null.
    ///
    /// Candidate order, most preferred first: all-users before per-user (every
    /// account can reach an all-users install), and within a hive the 64-bit
    /// view before the 32-bit one (a current Cygwin writes the 64-bit view).
    /// HKCU's two views are the same storage, so the second read there finds
    /// the same key; it costs one call and keeps the hives symmetric. A
    /// candidate whose bash.exe is missing is skipped rather than returned, so
    /// a stale key cannot hide a real install that comes after it.
    /// </summary>
    private (string Root, string Bash)? FindInstall(CancellationToken ct)
    {
        foreach (var hive in new[] { RegistryHive.LocalMachine, RegistryHive.CurrentUser })
        {
            foreach (var view in new[] { RegistryBitness.Bitness64, RegistryBitness.Bitness32 })
            {
                ct.ThrowIfCancellationRequested();

                var root = reg.ReadString(hive, KeyPath, ValueName, view);
                if (string.IsNullOrEmpty(root)) continue;

                // Refused before it is touched. A share whose host is gone
                // blocks this thread in FileExists until SMB times out, and a
                // Cygwin on a share is not a shell this machine can rely on at
                // launch either. The \\?\ form is the local extended-length
                // spelling of the same path; \\?\UNC\ is still a share.
                if (IsNetworkRoot(root)) continue;

                // Asked of the value as read: a trimmed or normalised copy
                // would no longer hold the characters being refused.
                if (HasCharactersAPathCannotHold(root)) continue;

                var bash = Path.Combine(root, "bin", "bash.exe");
                if (fs.FileExists(bash)) return (root, bash);
            }
        }

        return null;
    }

    /// <summary>
    /// Whether <paramref name="root"/> names a share rather than a local
    /// path, in either separator spelling Win32 accepts. The test-side gate
    /// asks the same question, so a share root it cannot use is refused
    /// here too.
    /// </summary>
    internal static bool IsNetworkRoot(string root)
    {
        // Win32 treats "/" as a separator, so "//host/share" is the same UNC
        // path as "\\host\share" (and "//?/UNC/..." is its extended form).
        // Normalise before the prefix test, or the refusal is spelling-
        // sensitive and a forward-slash root is stat'ed after all.
        var normalized = root.Replace('/', '\\');
        const string extendedPrefix = @"\\?\";
        if (normalized.StartsWith(extendedPrefix, StringComparison.Ordinal))
            return normalized.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase);
        return normalized.StartsWith(@"\\", StringComparison.Ordinal);
    }

    /// <summary>
    /// Whether <paramref name="root"/> holds a character a filesystem path
    /// cannot: one below 0x20, or a double quote. The probe can only refuse
    /// such a root here, before it is combined into a path, because the
    /// existence check is no evidence about the string: Win32 resolves ".."
    /// lexically before the open, so a root like
    /// <c>C:\no<TAB>such\..\cygwin64</c> names a bash that really is there
    /// while the tab is still in the value. Surfaced, the root is not a path
    /// any more but the text of a command line: the argv parser splits at the
    /// tab, so argv[0] is cut short and the pane dies on first launch, and a
    /// quote is quoting syntax there, so argv[0] is no longer the path that
    /// was checked.
    /// </summary>
    internal static bool HasCharactersAPathCannotHold(string root)
    {
        foreach (var c in root)
        {
            if (c < 0x20 || c == '"') return true;
        }

        return false;
    }
}
