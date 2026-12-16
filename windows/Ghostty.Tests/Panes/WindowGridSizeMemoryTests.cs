using Ghostty.Core.Panes;
using Xunit;

namespace Ghostty.Tests.Panes;

// The memory behind resize_window restore: a grid the window already showed
// must return to the exact outer size it had, not to an exact cell multiple.
public class WindowGridSizeMemoryTests
{
    [Fact]
    public void RememberedGrid_RecallsItsOuterWindowSize()
    {
        var memory = new WindowGridSizeMemory();
        memory.Remember(74, 22, 10, 21, 760, 521);
        Assert.True(memory.TryRecall(74, 22, 10, 21, out var size));
        Assert.Equal((760, 521), size);
    }

    [Fact]
    public void RememberIfMissing_DoesNotReplaceTheEarlierSize()
    {
        var memory = new WindowGridSizeMemory();
        memory.RememberIfMissing(74, 22, 10, 21, 760, 521);
        memory.RememberIfMissing(74, 22, 10, 21, 804, 521);
        Assert.True(memory.TryRecall(74, 22, 10, 21, out var size));
        Assert.Equal((760, 521), size);
    }

    [Fact]
    public void Remember_ReplacesTheEarlierSize()
    {
        var memory = new WindowGridSizeMemory();
        memory.Remember(74, 22, 10, 21, 760, 521);
        memory.Remember(74, 22, 10, 21, 812, 521);
        Assert.True(memory.TryRecall(74, 22, 10, 21, out var size));
        Assert.Equal((812, 521), size);
    }

    [Fact]
    public void GridsAndCellPixelSizes_AreSeparateEntries()
    {
        var memory = new WindowGridSizeMemory();
        memory.Remember(74, 22, 10, 21, 760, 521);
        memory.Remember(80, 22, 10, 21, 824, 521);
        memory.Remember(74, 22, 20, 42, 1520, 1042);

        Assert.True(memory.TryRecall(74, 22, 10, 21, out var a));
        Assert.True(memory.TryRecall(80, 22, 10, 21, out var b));
        Assert.True(memory.TryRecall(74, 22, 20, 42, out var c));
        Assert.Equal((760, 521), a);
        Assert.Equal((824, 521), b);
        Assert.Equal((1520, 1042), c);
        Assert.False(memory.TryRecall(132, 22, 10, 21, out _));
    }

    [Theory]
    [InlineData(0, 22)]
    [InlineData(74, 0)]
    public void InvalidGrid_IsNeitherStoredNorRecalled(int columns, int rows)
    {
        var memory = new WindowGridSizeMemory();
        memory.Remember(columns, rows, 10, 21, 760, 521);
        Assert.False(memory.TryRecall(columns, rows, 10, 21, out _));
    }

    [Fact]
    public void ZeroCellPixels_AreNeitherStoredNorRecalled()
    {
        var memory = new WindowGridSizeMemory();
        memory.Remember(74, 22, 0, 21, 760, 521);
        memory.Remember(74, 22, 10, 0, 760, 521);
        Assert.False(memory.TryRecall(74, 22, 0, 21, out _));
        Assert.False(memory.TryRecall(74, 22, 10, 0, out _));
    }

    [Theory]
    [InlineData(740, 462, 10, 21, 74, 22)]
    // The payload is ceil(columns * cell / scale) DIPs, so a scaled round
    // trip can land a pixel low or high; the grid is the nearest count.
    [InlineData(739, 461, 10, 21, 74, 22)]
    [InlineData(741, 463, 10, 21, 74, 22)]
    [InlineData(1320, 462, 10, 21, 132, 22)]
    [InlineData(740, 0, 10, 21, 0, 0)]
    [InlineData(740, 462, 0, 21, 0, 0)]
    public void GridForPixels_RoundsToTheCellCount(
        int widthPx, int heightPx, uint cellWidthPx, uint cellHeightPx, int wantColumns, int wantRows)
    {
        Assert.Equal((wantColumns, wantRows), WindowGridSizeMemory.GridForPixels(widthPx, heightPx, cellWidthPx, cellHeightPx));
    }
}
