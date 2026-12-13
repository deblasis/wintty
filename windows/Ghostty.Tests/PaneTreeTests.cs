using System.Linq;
using Ghostty.Core.Panes;
using Xunit;

namespace Ghostty.Tests;

/// <summary>
/// Unit tests for <see cref="PaneTree"/>. Exercises the pure tree
/// operations without a WinUI 3 host; <see cref="LeafPane"/>'s
/// internal test constructor leaves Terminal null because
/// <see cref="PaneTree"/> compares leaves by reference only.
/// </summary>
public sealed class PaneTreeTests
{
    // FindParent -------------------------------------------------------

    [Fact]
    public void FindParent_RootIsTarget_ReturnsNull()
    {
        var root = new LeafPane();
        Assert.Null(PaneTree.FindParent(root, root));
    }

    [Fact]
    public void FindParent_DirectChild_ReturnsSplitAndChildFlag()
    {
        var left = new LeafPane();
        var right = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, left, right);

        var leftParent = PaneTree.FindParent(root, left);
        var rightParent = PaneTree.FindParent(root, right);

        Assert.NotNull(leftParent);
        Assert.Same(root, leftParent!.Value.Parent);
        Assert.True(leftParent.Value.TargetIsChild1);

        Assert.NotNull(rightParent);
        Assert.Same(root, rightParent!.Value.Parent);
        Assert.False(rightParent.Value.TargetIsChild1);
    }

    [Fact]
    public void FindParent_NestedChild_WalksTree()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var c = new LeafPane();
        var inner = new SplitPane(PaneOrientation.Horizontal, b, c);
        var root = new SplitPane(PaneOrientation.Vertical, a, inner);

        var parentOfC = PaneTree.FindParent(root, c);

        Assert.NotNull(parentOfC);
        Assert.Same(inner, parentOfC!.Value.Parent);
        Assert.False(parentOfC.Value.TargetIsChild1);
    }

    [Fact]
    public void FindParent_NodeNotInTree_ReturnsNull()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, a, b);
        var outsider = new LeafPane();

        Assert.Null(PaneTree.FindParent(root, outsider));
    }

    // FirstLeaf --------------------------------------------------------

    [Fact]
    public void FirstLeaf_SingleLeaf_ReturnsItself()
    {
        var leaf = new LeafPane();
        Assert.Same(leaf, PaneTree.FirstLeaf(leaf));
    }

    [Fact]
    public void FirstLeaf_WalksChild1Chain()
    {
        var deepest = new LeafPane();
        var right = new LeafPane();
        var inner = new SplitPane(PaneOrientation.Vertical, deepest, new LeafPane());
        var root = new SplitPane(PaneOrientation.Horizontal, inner, right);

        Assert.Same(deepest, PaneTree.FirstLeaf(root));
    }

    // Split ------------------------------------------------------------

    [Fact]
    public void Split_LeafRoot_NewRootIsSplit()
    {
        var target = new LeafPane();
        var added = new LeafPane();

        var newRoot = PaneTree.Split(target, target, added, PaneOrientation.Vertical);

        var split = Assert.IsType<SplitPane>(newRoot);
        Assert.Same(target, split.Child1);
        Assert.Same(added, split.Child2);
        Assert.Equal(PaneOrientation.Vertical, split.Orientation);
        Assert.Equal(0.5, split.Ratio);
    }

    [Fact]
    public void Split_NonRootLeafOnChild1_WrapsInPlace()
    {
        var target = new LeafPane();
        var sibling = new LeafPane();
        var added = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, target, sibling);

        var newRoot = PaneTree.Split(root, target, added, PaneOrientation.Horizontal);

        Assert.Same(root, newRoot);
        var wrapper = Assert.IsType<SplitPane>(root.Child1);
        Assert.Same(target, wrapper.Child1);
        Assert.Same(added, wrapper.Child2);
        Assert.Equal(PaneOrientation.Horizontal, wrapper.Orientation);
        Assert.Same(sibling, root.Child2);
    }

    [Fact]
    public void Split_NonRootLeafOnChild2_WrapsInPlace()
    {
        var sibling = new LeafPane();
        var target = new LeafPane();
        var added = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, sibling, target);

        var newRoot = PaneTree.Split(root, target, added, PaneOrientation.Vertical);

        Assert.Same(root, newRoot);
        Assert.Same(sibling, root.Child1);
        var wrapper = Assert.IsType<SplitPane>(root.Child2);
        Assert.Same(target, wrapper.Child1);
        Assert.Same(added, wrapper.Child2);
    }

    // Close ------------------------------------------------------------

    [Fact]
    public void Close_RootLeaf_ReturnsNull()
    {
        var root = new LeafPane();
        Assert.Null(PaneTree.Close(root, root));
    }

    [Fact]
    public void Close_ParentIsRoot_SiblingBecomesRoot()
    {
        var target = new LeafPane();
        var sibling = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, target, sibling);

        var newRoot = PaneTree.Close(root, target);

        Assert.Same(sibling, newRoot);
    }

    [Fact]
    public void Close_ParentIsRoot_ClosingChild2_SiblingBecomesRoot()
    {
        var sibling = new LeafPane();
        var target = new LeafPane();
        var root = new SplitPane(PaneOrientation.Horizontal, sibling, target);

        var newRoot = PaneTree.Close(root, target);

        Assert.Same(sibling, newRoot);
    }

    [Fact]
    public void Close_NestedTarget_CollapsesParentInPlace()
    {
        // root = V(a, H(target, c))
        // closing target should leave root = V(a, c).
        var a = new LeafPane();
        var target = new LeafPane();
        var c = new LeafPane();
        var inner = new SplitPane(PaneOrientation.Horizontal, target, c);
        var root = new SplitPane(PaneOrientation.Vertical, a, inner);

        var newRoot = PaneTree.Close(root, target);

        Assert.Same(root, newRoot);
        Assert.Same(a, root.Child1);
        Assert.Same(c, root.Child2);
    }

    [Fact]
    public void Close_NestedTarget_SiblingIsSubtree()
    {
        // root = V(a, H(target, nested(d, e)))
        // closing target leaves root = V(a, nested(d, e)).
        var a = new LeafPane();
        var target = new LeafPane();
        var d = new LeafPane();
        var e = new LeafPane();
        var nested = new SplitPane(PaneOrientation.Vertical, d, e);
        var inner = new SplitPane(PaneOrientation.Horizontal, target, nested);
        var root = new SplitPane(PaneOrientation.Vertical, a, inner);

        var newRoot = PaneTree.Close(root, target);

        Assert.Same(root, newRoot);
        Assert.Same(nested, root.Child2);
        Assert.Same(d, ((SplitPane)root.Child2).Child1);
        Assert.Same(e, ((SplitPane)root.Child2).Child2);
    }

    [Fact]
    public void Close_ThreeLevelsDeep_CollapsesCorrectly()
    {
        // root = V(a, H(V(target, b), c))
        // closing target should leave root = V(a, H(b, c)).
        var a = new LeafPane();
        var target = new LeafPane();
        var b = new LeafPane();
        var c = new LeafPane();
        var deepSplit = new SplitPane(PaneOrientation.Vertical, target, b);
        var mid = new SplitPane(PaneOrientation.Horizontal, deepSplit, c);
        var root = new SplitPane(PaneOrientation.Vertical, a, mid);

        var newRoot = PaneTree.Close(root, target);

        Assert.Same(root, newRoot);
        Assert.Same(a, root.Child1);
        var midAfter = Assert.IsType<SplitPane>(root.Child2);
        Assert.Same(b, midAfter.Child1);
        Assert.Same(c, midAfter.Child2);
    }

    [Fact]
    public void Close_TargetNotInTree_ReturnsOriginalRoot()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, a, b);
        var outsider = new LeafPane();

        var newRoot = PaneTree.Close(root, outsider);

        Assert.Same(root, newRoot);
    }

    [Fact]
    public void Close_LeavesAfterClose_ReflectsCollapsedTree()
    {
        // root = V(a, H(target, c)) -> after close -> V(a, c)
        var a = new LeafPane();
        var target = new LeafPane();
        var c = new LeafPane();
        var inner = new SplitPane(PaneOrientation.Horizontal, target, c);
        var root = new SplitPane(PaneOrientation.Vertical, a, inner);

        var newRoot = PaneTree.Close(root, target)!;

        Assert.Equal(new[] { a, c }, PaneTree.Leaves(newRoot).ToArray());
    }

    [Fact]
    public void Close_ThenSplit_RoundTrip()
    {
        // Start with V(a, b), close a -> b is root.
        // Split b -> V(b, c) is new root.
        var a = new LeafPane();
        var b = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, a, b);

        var afterClose = PaneTree.Close(root, a)!;
        Assert.Same(b, afterClose);

        var c = new LeafPane();
        var afterSplit = PaneTree.Split(afterClose, b, c, PaneOrientation.Horizontal);

        var split = Assert.IsType<SplitPane>(afterSplit);
        Assert.Same(b, split.Child1);
        Assert.Same(c, split.Child2);
        Assert.Equal(new[] { b, c }, PaneTree.Leaves(afterSplit).ToArray());
    }

    // Leaves -----------------------------------------------------------

    [Fact]
    public void Leaves_SingleLeaf_YieldsItself()
    {
        var leaf = new LeafPane();
        Assert.Equal(new[] { leaf }, PaneTree.Leaves(leaf));
    }

    [Fact]
    public void Leaves_LeftToRightOrder()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var c = new LeafPane();
        var d = new LeafPane();
        var root = new SplitPane(
            PaneOrientation.Vertical,
            new SplitPane(PaneOrientation.Horizontal, a, b),
            new SplitPane(PaneOrientation.Horizontal, c, d));

        Assert.Equal(new[] { a, b, c, d }, PaneTree.Leaves(root));
    }

    [Fact]
    public void Leaves_Count_MatchesManualCount()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var c = new LeafPane();
        var root = new SplitPane(
            PaneOrientation.Vertical, a,
            new SplitPane(PaneOrientation.Horizontal, b, c));

        Assert.Equal(3, PaneTree.Leaves(root).Count());
    }

    // Equalize ---------------------------------------------------------

    [Fact]
    public void Equalize_SingleLeaf_NoOp()
    {
        var leaf = new LeafPane();
        PaneTree.Equalize(leaf); // should not throw
    }

    [Fact]
    public void Equalize_ResetsRatiosToHalf()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var c = new LeafPane();
        var inner = new SplitPane(PaneOrientation.Horizontal, b, c, ratio: 0.3);
        var root = new SplitPane(PaneOrientation.Vertical, a, inner) { Ratio = 0.7 };

        PaneTree.Equalize(root);

        Assert.Equal(0.5, root.Ratio);
        Assert.Equal(0.5, inner.Ratio);
    }

    [Fact]
    public void Equalize_DeepTree_ResetsAllLevels()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var c = new LeafPane();
        var d = new LeafPane();
        var deep = new SplitPane(PaneOrientation.Vertical, c, d, ratio: 0.2);
        var mid = new SplitPane(PaneOrientation.Horizontal, b, deep) { Ratio = 0.8 };
        var root = new SplitPane(PaneOrientation.Vertical, a, mid) { Ratio = 0.6 };

        PaneTree.Equalize(root);

        Assert.Equal(0.5, root.Ratio);
        Assert.Equal(0.5, mid.Ratio);
        Assert.Equal(0.5, deep.Ratio);
    }

    // NextLeafInOrder / PreviousLeafInOrder ----------------------------

    [Fact]
    public void NextLeafInOrder_SingleLeaf_ReturnsNull()
    {
        var leaf = new LeafPane();
        Assert.Null(PaneTree.NextLeafInOrder(leaf, leaf));
    }

    [Fact]
    public void PreviousLeafInOrder_SingleLeaf_ReturnsNull()
    {
        var leaf = new LeafPane();
        Assert.Null(PaneTree.PreviousLeafInOrder(leaf, leaf));
    }

    [Fact]
    public void NextLeafInOrder_TwoLeaves_AlternatesAndWraps()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, a, b);

        Assert.Same(b, PaneTree.NextLeafInOrder(root, a));
        // Wraps back to the first leaf from the last.
        Assert.Same(a, PaneTree.NextLeafInOrder(root, b));
    }

    [Fact]
    public void PreviousLeafInOrder_TwoLeaves_AlternatesAndWraps()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, a, b);

        Assert.Same(a, PaneTree.PreviousLeafInOrder(root, b));
        // Wraps from the first leaf back to the last.
        Assert.Same(b, PaneTree.PreviousLeafInOrder(root, a));
    }

    [Fact]
    public void NextLeafInOrder_DeepTree_FollowsLeftToRightTraversal()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var c = new LeafPane();
        var d = new LeafPane();
        var root = new SplitPane(
            PaneOrientation.Vertical,
            new SplitPane(PaneOrientation.Horizontal, a, b),
            new SplitPane(PaneOrientation.Horizontal, c, d));

        Assert.Same(b, PaneTree.NextLeafInOrder(root, a));
        Assert.Same(c, PaneTree.NextLeafInOrder(root, b));
        Assert.Same(d, PaneTree.NextLeafInOrder(root, c));
        Assert.Same(a, PaneTree.NextLeafInOrder(root, d));
    }

    [Fact]
    public void PreviousLeafInOrder_DeepTree_WalksBackwards()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var c = new LeafPane();
        var d = new LeafPane();
        var root = new SplitPane(
            PaneOrientation.Vertical,
            new SplitPane(PaneOrientation.Horizontal, a, b),
            new SplitPane(PaneOrientation.Horizontal, c, d));

        Assert.Same(c, PaneTree.PreviousLeafInOrder(root, d));
        Assert.Same(b, PaneTree.PreviousLeafInOrder(root, c));
        Assert.Same(a, PaneTree.PreviousLeafInOrder(root, b));
        Assert.Same(d, PaneTree.PreviousLeafInOrder(root, a));
    }

    [Fact]
    public void NextLeafInOrder_LeafNotInTree_ReturnsNull()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, a, b);
        var orphan = new LeafPane();

        Assert.Null(PaneTree.NextLeafInOrder(root, orphan));
    }

    [Fact]
    public void PreviousLeafInOrder_LeafNotInTree_ReturnsNull()
    {
        var a = new LeafPane();
        var b = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, a, b);
        var orphan = new LeafPane();

        Assert.Null(PaneTree.PreviousLeafInOrder(root, orphan));
    }

    // ResizeSplit ------------------------------------------------------

    [Fact]
    public void ResizeSplit_SingleLeafRoot_ReturnsFalse()
    {
        var leaf = new LeafPane();
        Assert.False(PaneTree.ResizeSplit(leaf, leaf, ResizeDirection.Right, 0.1));
    }

    [Fact]
    public void ResizeSplit_VerticalSplit_RightGrowsChild1()
    {
        var left = new LeafPane();
        var right = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, left, right, ratio: 0.5);

        Assert.True(PaneTree.ResizeSplit(root, left, ResizeDirection.Right, 0.1));
        Assert.Equal(0.6, root.Ratio, 6);
    }

    [Fact]
    public void ResizeSplit_VerticalSplit_LeftShrinksChild1()
    {
        var left = new LeafPane();
        var right = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, left, right, ratio: 0.5);

        Assert.True(PaneTree.ResizeSplit(root, right, ResizeDirection.Left, 0.1));
        Assert.Equal(0.4, root.Ratio, 6);
    }

    [Fact]
    public void ResizeSplit_HorizontalSplit_DownGrowsChild1()
    {
        var top = new LeafPane();
        var bottom = new LeafPane();
        var root = new SplitPane(PaneOrientation.Horizontal, top, bottom, ratio: 0.5);

        Assert.True(PaneTree.ResizeSplit(root, top, ResizeDirection.Down, 0.1));
        Assert.Equal(0.6, root.Ratio, 6);
    }

    [Fact]
    public void ResizeSplit_HorizontalSplit_UpShrinksChild1()
    {
        var top = new LeafPane();
        var bottom = new LeafPane();
        var root = new SplitPane(PaneOrientation.Horizontal, top, bottom, ratio: 0.5);

        Assert.True(PaneTree.ResizeSplit(root, bottom, ResizeDirection.Up, 0.1));
        Assert.Equal(0.4, root.Ratio, 6);
    }

    [Fact]
    public void ResizeSplit_NoMatchingAncestor_ReturnsFalse()
    {
        // Vertical split only. Pressing Up/Down has no horizontal
        // ancestor to act on; should no-op.
        var left = new LeafPane();
        var right = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, left, right, ratio: 0.5);

        Assert.False(PaneTree.ResizeSplit(root, left, ResizeDirection.Up, 0.1));
        Assert.Equal(0.5, root.Ratio);
    }

    [Fact]
    public void ResizeSplit_WalksToNearestMatchingAncestor()
    {
        // Active leaf is `leafB`, sitting inside an inner vertical
        // split. Pressing Down should walk past the vertical parent
        // to find the outer horizontal split and adjust IT.
        var leafA = new LeafPane();
        var leafB = new LeafPane();
        var leafC = new LeafPane();
        var innerVert = new SplitPane(PaneOrientation.Vertical, leafB, leafC, ratio: 0.5);
        var outerHorz = new SplitPane(PaneOrientation.Horizontal, leafA, innerVert, ratio: 0.5);

        Assert.True(PaneTree.ResizeSplit(outerHorz, leafB, ResizeDirection.Down, 0.1));
        // Inner vertical untouched, outer horizontal grew Child1 (leafA).
        Assert.Equal(0.5, innerVert.Ratio);
        Assert.Equal(0.6, outerHorz.Ratio, 6);
    }

    [Fact]
    public void ResizeSplit_ClampsToMaxRatio()
    {
        var left = new LeafPane();
        var right = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, left, right, ratio: SplitPane.MaxRatio - 0.01);

        Assert.True(PaneTree.ResizeSplit(root, left, ResizeDirection.Right, 0.5));
        Assert.Equal(SplitPane.MaxRatio, root.Ratio, 6);
    }

    [Fact]
    public void ResizeSplit_ClampsToMinRatio()
    {
        var left = new LeafPane();
        var right = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, left, right, ratio: SplitPane.MinRatio + 0.01);

        Assert.True(PaneTree.ResizeSplit(root, right, ResizeDirection.Left, 0.5));
        Assert.Equal(SplitPane.MinRatio, root.Ratio, 6);
    }

    // LeafAt -----------------------------------------------------------

    /// <summary>
    /// The accepted range is 0 to count-1 inclusive. Both ends are the
    /// interesting mutations: an index one past the last is the one a
    /// bounds check written as `>` lets through, and a negative index is
    /// what "no leaf named" looks like before a caller checks it.
    /// </summary>
    [Fact]
    public void LeafAt_ResolvesOnlyIndexesThatNameALeaf()
    {
        var first = new LeafPane();
        var second = new LeafPane();
        var leaves = PaneTree.Leaves(
            new SplitPane(PaneOrientation.Vertical, first, second)).ToList();

        Assert.Same(first, PaneTree.LeafAt(leaves, 0));
        Assert.Same(second, PaneTree.LeafAt(leaves, 1));
        Assert.Null(PaneTree.LeafAt(leaves, 2));
        Assert.Null(PaneTree.LeafAt(leaves, -1));
    }

    // DividedLeafOf ----------------------------------------------------

    [Fact]
    public void DividedLeafOf_PlainSplit_ReturnsTheLeafThatWasDivided()
    {
        var left = new LeafPane();
        var right = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, left, right);
        var newborn = new LeafPane();

        var afterSplit = PaneTree.Split(root, right, newborn, PaneOrientation.Horizontal);

        Assert.Same(right, PaneTree.DividedLeafOf(afterSplit, newborn));
    }

    /// <summary>
    /// The shifted-index case. A close removes a leaf before the split, so
    /// the divided leaf's index moves: a caller that read it before the
    /// close names the newborn afterwards. The reference answer does not.
    /// </summary>
    [Fact]
    public void DividedLeafOf_SplitAfterAClose_ReturnsTheDividedLeafAtItsNewIndex()
    {
        var first = new LeafPane();
        var second = new LeafPane();
        var root = new SplitPane(PaneOrientation.Vertical, first, second);
        Assert.Equal(1, PaneTree.Leaves(root).ToList().IndexOf(second));

        // What the settle at the head of a split completes: the close
        // already committed to, whose surviving sibling becomes the root.
        var afterClose = PaneTree.Close(root, first)!;
        Assert.Same(second, afterClose);
        Assert.Equal(0, PaneTree.Leaves(afterClose).ToList().IndexOf(second));

        var newborn = new LeafPane();
        var afterSplit = PaneTree.Split(afterClose, second, newborn, PaneOrientation.Horizontal);

        var divided = PaneTree.DividedLeafOf(afterSplit, newborn);
        Assert.Same(second, divided);
        var leaves = PaneTree.Leaves(afterSplit).ToList();
        // The index the divided leaf had before the close (1) is the
        // newborn's index after the split; the reference is 0.
        Assert.Equal(1, leaves.IndexOf(newborn));
        Assert.Equal(0, leaves.IndexOf(divided!));
    }

    [Fact]
    public void DividedLeafOf_SingleLeafRoot_ReturnsIt()
    {
        var only = new LeafPane();
        var newborn = new LeafPane();

        var afterSplit = PaneTree.Split(only, only, newborn, PaneOrientation.Vertical);

        Assert.Same(only, PaneTree.DividedLeafOf(afterSplit, newborn));
    }
}
