using Ghostty.Core.Profiles.Tracking;
using Xunit;

namespace Ghostty.Tests.Windows.Tracking;

public sealed class WindowsActiveProcessTrackerTests
{
    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    [InlineData(int.MinValue)]
    public void Register_IgnoresNonPositiveRootPid(int rootPid)
    {
        using var tracker = new WindowsActiveProcessTracker(60_000, 60_000);

        tracker.Register(rootPid);

        Assert.False(tracker.IsRegistered(rootPid));
    }

    [Fact]
    public void Register_And_Unregister_PositiveRootPid()
    {
        using var tracker = new WindowsActiveProcessTracker(60_000, 60_000);

        tracker.Register(1234);
        Assert.True(tracker.IsRegistered(1234));

        tracker.Unregister(1234);
        Assert.False(tracker.IsRegistered(1234));
    }
}
