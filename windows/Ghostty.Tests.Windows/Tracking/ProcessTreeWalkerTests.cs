using System.Collections.Generic;
using Ghostty.Core.Profiles.Tracking;
using Xunit;

namespace Ghostty.Tests.Windows.Tracking;

public sealed class ProcessTreeWalkerTests
{
    private static Dictionary<uint, List<(uint Pid, string ExeBasename)>> ByParent(
        params (uint Parent, uint Pid, string Exe)[] edges)
    {
        var map = new Dictionary<uint, List<(uint Pid, string ExeBasename)>>();
        foreach (var (parent, pid, exe) in edges)
        {
            if (!map.TryGetValue(parent, out var list))
            {
                list = new List<(uint, string)>();
                map[parent] = list;
            }
            list.Add((pid, exe));
        }
        return map;
    }

    // The walk returns in well under a millisecond. If a cycle guard regresses
    // it never returns, and a test that never returns is a hung test host,
    // not a red test. Run it on a thread and fail by name instead. The thread
    // is a background thread: it dies with the host.
    private static DescendantInfo? Walk(
        Dictionary<uint, List<(uint Pid, string ExeBasename)>> map, uint root)
    {
        DescendantInfo? info = null;
        var t = new System.Threading.Thread(
            () => info = ProcessTreeWalker.DeepestDescendant(map, root));
        t.IsBackground = true;
        t.Start();
        Assert.True(t.Join(TimeSpan.FromSeconds(5)),
            $"DeepestDescendant({root}) did not return within 5 s");
        return info;
    }

    [Fact]
    public void DeepestDescendant_TerminatesOnParentCycle()
    {
        // 100 (root) -> 101 -> 102 -> 101 cycle created by PID reuse.
        var map = ByParent((100, 101, "a.exe"), (101, 102, "b.exe"), (102, 101, "a.exe"));

        var info = Walk(map, 100);

        Assert.NotNull(info);
        Assert.Equal("b.exe", info.Value.ExeBasename);
    }

    [Fact]
    public void DeepestDescendant_SkipsSelfParentBeyondRoot()
    {
        var map = ByParent((100, 101, "a.exe"), (101, 101, "a.exe"));

        var info = Walk(map, 100);

        Assert.NotNull(info);
        Assert.Equal("a.exe", info.Value.ExeBasename);
    }

    [Fact]
    public void DeepestDescendant_RootZeroIsRejected()
    {
        // Toolhelp reports PID 0 as System Idle Process with parent 0.
        var map = ByParent((0, 0, "System Idle Process"), (0, 4, "System"));

        Assert.Null(Walk(map, 0));
    }

    [Fact]
    public void DeepestDescendant_TerminatesOnCycleBackToRoot()
    {
        // Root self-parent plus child-to-root cycle (100 -> 100, 100 -> 101 -> 100).
        var map = ByParent((100, 100, "shell.exe"), (100, 101, "a.exe"), (101, 100, "shell.exe"));

        var info = Walk(map, 100);

        Assert.NotNull(info);
        Assert.Equal("a.exe", info.Value.ExeBasename);
    }

    [Fact]
    public void DeepestDescendant_RootSelfEdgeOnlyIsNotADescendant()
    {
        // A recycled root PID whose parent field is itself. The seed is the
        // only thing that keeps the walker from reporting the root as its
        // own foreground process.
        var map = ByParent((100, 100, "shell.exe"));

        Assert.Null(Walk(map, 100));
    }
}
