using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Wiring;

/// <summary>
/// A split divides the pane it was asked to divide, never whichever leaf
/// last took focus.
///
/// The window is structural, not timing luck: the split splice is
/// synchronous while the newborn's focus is queued a dispatcher turn
/// (<c>PaneHost.Split</c>'s <c>DispatcherQueue.TryEnqueue</c>), so any
/// <c>GotFocus</c> that lands in that turn -- the splice's own focus
/// restoration, a daemon attach completing, a creation-time AutoFocus --
/// rewrites <c>_activeLeaf</c> through <c>OnTerminalGotFocus</c>. A seam
/// split that names <c>leaf=N</c> and then trusts the active slot to still
/// hold N divides a different pane, and its ack (which reports the
/// newborn, found by reference) still reads plausible.
///
/// The shell assembly cannot be loaded into a test host
/// (<c>Ghostty.Tests.csproj</c> deliberately does not reference
/// <c>Ghostty.csproj</c>: that would drag the WinAppSDK MRT/PRI build
/// targets into a plain net10.0 host, and the WinUI test host does not
/// reference it either), so what a test can reach of <c>PaneHost</c> is
/// its source. These are wiring guards in this suite's established sense:
/// they prove the call sites are still shaped the way the fix left them --
/// the named leaf is the one handed to <c>PaneTree.Split</c>, the seam's
/// op hands the leaf it resolved, and the reply names the leaf that was
/// divided by its index in the post-split tree. Whether a live window then
/// lands the split is only observable against a running app; that proof is
/// owed on the desktop lane.
///
/// These pins are call-site shape, not dataflow: a second dispatch through
/// a delegate, or a write through a <c>ref</c> parameter, leaves the pinned
/// statements exactly as written and reads as no change here.
/// </summary>
public class SplitTargetWiringTests
{
    private static MethodDeclarationSyntax Method(string file, string name, int paramCount)
        => ShellSource.Load(file).Method(name, paramCount);

    /// <summary>
    /// The divided leaf is the named target when there is one and the
    /// active leaf otherwise. Two spellings say exactly that -- a
    /// coalesce, or a null test on <c>target</c> choosing between the two
    /// -- so pin the answer, not the syntax: a rewrite that keeps the
    /// meaning must not red, and one that flips it must.
    /// </summary>
    private static void AssertDividesTheTargetOrTheActiveLeaf(ExpressionSyntax expression)
    {
        static string Squash(string text) => Regex.Replace(text, @"\s+", "");
        switch (expression)
        {
            case BinaryExpressionSyntax coalesce when coalesce.IsKind(SyntaxKind.CoalesceExpression):
                Assert.Equal("target", coalesce.Left.ToString());
                Assert.Equal("_activeLeaf", coalesce.Right.ToString());
                return;
            case ConditionalExpressionSyntax conditional:
                var test = Squash(conditional.Condition.ToString());
                bool? targetIsNull = test switch
                {
                    "targetisnull" or "target==null" => true,
                    "targetisnotnull" or "target!=null" => false,
                    _ => null,
                };
                Assert.True(
                    targetIsNull is not null,
                    $"expected the divided leaf to be chosen by a null test on 'target', found '{conditional.Condition}'");
                Assert.Equal(
                    "_activeLeaf",
                    (targetIsNull!.Value ? conditional.WhenTrue : conditional.WhenFalse).ToString());
                Assert.Equal(
                    "target",
                    (targetIsNull.Value ? conditional.WhenFalse : conditional.WhenTrue).ToString());
                return;
            default:
                Assert.Fail(
                    $"expected the divided leaf to be the named target or the active leaf, found '{expression}'");
                return;
        }
    }

    /// <summary>The one method called <paramref name="name"/> whose
    /// parameters are exactly <paramref name="types"/>, so an overload set
    /// can be addressed by shape instead of by an ordering nobody wrote
    /// down.</summary>
    private static MethodDeclarationSyntax Overload(string file, string name, params string[] types)
    {
        var found = ShellSource.Load(file).Root.DescendantNodes()
            .OfType<MethodDeclarationSyntax>()
            .Where(m => m.Identifier.ValueText == name
                        && m.ParameterList.Parameters
                            .Select(p => p.Type?.ToString() ?? "")
                            .SequenceEqual(types))
            .ToList();
        Assert.True(
            found.Count == 1,
            $"expected one '{name}({string.Join(", ", types)})' in {file}, found {found.Count}");
        return found[0];
    }

    private static SwitchSectionSyntax TheSplitOp() =>
        ShellSource.Load("Testing.TestSeam.cs").Case("ExecuteOnUiThreadAsync", "\"split\"");

    /// <summary>
    /// The tree splice divides the leaf its caller named. <c>_activeLeaf</c>
    /// survives in exactly one place -- the fallback the chord's untargeted
    /// form takes when no pane was named -- so a named target can never be
    /// overruled by a late focus write.
    /// </summary>
    [Fact]
    public void TheSplit_DividesTheLeafItWasGiven_AndReadsTheActiveLeafOnlyWhenNoneWasNamed()
    {
        // The targeted overload the seam needs: the orientation, and the
        // pane to divide.
        var targeted = Overload("Panes.PaneHost.cs", "Split", "PaneOrientation", "LeafPane");
        var delegation = targeted.Calls("Split")
            .Where(c => c.ArgumentList.Arguments.Count == 3)
            .ToList();
        Assert.True(
            delegation.Count == 1,
            $"expected the targeted Split to delegate one three-argument split, found {delegation.Count}");
        Assert.Equal("target", delegation[0].Arg(2));

        // The body: the pane handed to the splice is the target it was
        // asked for, resolved against the live tree at this call.
        var core = Overload("Panes.PaneHost.cs", "Split", "PaneOrientation", "ProfileSnapshot?", "LeafPane?");
        var splice = core.Body!.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Where(a => a.Left.ToString() == "_root"
                        && a.Right is InvocationExpressionSyntax call
                        && call.CalleeText() == "PaneTree.Split")
            .ToList();
        Assert.True(splice.Count == 1, $"expected one PaneTree.Split splice, found {splice.Count}");
        var divided = ((InvocationExpressionSyntax)splice[0].Right).ArgExpression(1).ToString();
        var oldActive = core.Body.DescendantNodes().OfType<VariableDeclaratorSyntax>()
            .Single(v => v.Identifier.ValueText == "oldActive");
        Assert.Equal(divided, oldActive.Identifier.ValueText);
        AssertDividesTheTargetOrTheActiveLeaf(oldActive.Initializer!.Value);

        // The declarator is the only write: a later re-binding of either
        // name would move the split past the checks above without
        // touching them.
        Assert.Empty(core.Body!.AssignsTo("oldActive"));
        Assert.Empty(core.Body.AssignsTo("target"));
    }

    /// <summary>
    /// The seam's <c>split</c> op, asked for <c>leaf=N</c>, resolves N
    /// against the live tree at the call and hands that leaf to the split.
    /// It no longer makes the leaf active first, which was the race: the
    /// hold it ran could pass and a focus change could still land before
    /// the splice read the active slot.
    /// </summary>
    [Fact]
    public void TheSeamSplitOp_HandsTheLeafItWasAskedFor_ToTheSplit()
    {
        var op = TheSplitOp();

        // The request -> leaf derivation: the index the driver wrote,
        // resolved through the one helper that owns the accepted range
        // against the list read at the call. A hand-rolled
        // `leavesBefore[0]`, an off-by-one or a widened comparison would
        // divide a leaf nobody asked for and still read plausible.
        var leavesBefore = Assert.Single(
            op.DescendantNodes().OfType<VariableDeclaratorSyntax>(),
            v => v.Identifier.ValueText == "leavesBefore");
        Assert.Equal("host.TestSeamLeaves", leavesBefore.Initializer!.Value.ToString());
        var targetLeaf = Assert.Single(
            op.DescendantNodes().OfType<VariableDeclaratorSyntax>(),
            v => v.Identifier.ValueText == "targetLeaf");
        var resolve = targetLeaf.Initializer!.Value.AssertCallTo("PaneTree.LeafAt");
        Assert.Equal("leavesBefore", resolve.Arg(0));
        Assert.Equal("target", resolve.Arg(1));

        // The refusal the driver reads covers a named index only: a
        // negative target is "no leaf named" (the untargeted form), so
        // both terms of this condition are load-bearing.
        var refusal = Assert.Single(
            op.DescendantNodes().OfType<IfStatementSyntax>(),
            i => i.ToString().Contains("no leaf at index", StringComparison.Ordinal));
        var bounds = Assert.IsType<BinaryExpressionSyntax>(refusal.Condition);
        Assert.Equal(SyntaxKind.LogicalAndExpression, bounds.Kind());
        Assert.Equal("target >= 0", bounds.Left.ToString());
        Assert.Equal("targetLeaf is null", bounds.Right.ToString());
        Assert.Contains("no leaf at index", refusal.Statement.ToString(), StringComparison.Ordinal);

        // Two dispatch forms, one site each: the named leaf goes to the
        // targeted entry, and only the untargeted form reaches Invoke.
        var targeted = Assert.Single(op.CallsEndingWith(".Split"));
        Assert.Equal(2, targeted.ArgumentList.Arguments.Count);
        Assert.Equal("targetLeaf", targeted.Arg(1));
        Assert.Single(op.CallsEndingWith(".Invoke"));

        // The list N is resolved against is read at the call, before the
        // dispatch. It is also the baseline the reply finds the newborn
        // against ("in the post-split list, not in this one"), which only
        // means the leaves that were there before the split if it is read
        // first.
        var dispatch = op.CallsEndingWith(".Split")
            .Concat(op.CallsEndingWith(".Invoke"))
            .OrderBy(c => c.SpanStart)
            .ToList();
        Assert.NotEmpty(dispatch);
        Assert.True(
            leavesBefore.SpanStart < dispatch[0].SpanStart,
            "the pre-split leaf list must be read at the call, before the dispatch");

        Assert.Empty(op.CallsEndingWith("TestSeamMakeActive"));
    }

    /// <summary>
    /// The reply carries <c>splitAt</c>: the index of the leaf the split
    /// divided, taken from the tree the dispatch left behind. The divided
    /// leaf is named by reference -- the newborn's sibling -- because an
    /// index read before the dispatch is the request echoed back for the
    /// targeted form, and for either form it names a different leaf
    /// whenever the split's own settle completed a soft close.
    /// </summary>
    [Fact]
    public void TheSeamSplitReply_NamesTheLeafThatWasDivided_AsSplitAt()
    {
        var op = TheSplitOp();
        var writes = op.CallsEndingWith("WriteNumber")
            .Where(c => c.ArgumentList.Arguments.Count > 0 && c.Arg(0) == "\"splitAt\"")
            .ToList();
        Assert.True(writes.Count == 1, $"expected one splitAt write, found {writes.Count}");
        Assert.Equal("splitAt", writes[0].Arg(1));

        // By reference: the newborn's sibling under the split node the
        // dispatch created. Not the request, and not the newborn.
        var divided = Assert.Single(
            op.DescendantNodes().OfType<VariableDeclaratorSyntax>(),
            v => v.Identifier.ValueText == "divided");
        var sibling = divided.Initializer!.Value.AssertCallTo("PaneTree.DividedLeafOf");
        Assert.Equal("host.RootNode", sibling.Arg(0));
        Assert.Equal("newborn", sibling.Arg(1));

        // The newborn is the leaf the split ADDED: the entry of the
        // post-split list the pre-split list does not hold. Asking that
        // list for the TARGET's entry instead reads green here -- it
        // answers the newborn's sibling, and DividedLeafOf is
        // sibling-symmetric, so `divided` is the newborn and splitAt is
        // the off-by-one reply this test exists to prevent. The negation
        // is load-bearing: without it the first OLD leaf becomes the
        // "newborn" and the reply names that leaf's sibling.
        var newborn = Assert.Single(
            op.DescendantNodes().OfType<VariableDeclaratorSyntax>(),
            v => v.Identifier.ValueText == "newborn");
        Assert.Equal(
            "leavesAfter.FirstOrDefault(l=>!leavesBefore.Contains(l))",
            Regex.Replace(newborn.Initializer!.Value.ToString(), @"\s+", ""));

        // The index comes from the post-split leaf list, by identity.
        var declaration = Assert.Single(
            op.DescendantNodes().OfType<VariableDeclaratorSyntax>(),
            v => v.Identifier.ValueText == "splitAt");
        var index = declaration.Initializer!.Value.AssertCallTo("leavesAfter.IndexOf");
        Assert.Equal("divided", index.Arg(0));
        Assert.DoesNotContain("target", index.ToString(), StringComparison.Ordinal);
        Assert.DoesNotContain("TestSeamActiveLeafIndex", index.ToString(), StringComparison.Ordinal);

        // Both reads land after the dispatch, and before the ack drains a
        // turn: the leaf exists only once the splice has run, and the
        // index only describes the tree that split left.
        var dispatch = op.CallsEndingWith(".Split")
            .Concat(op.CallsEndingWith(".Invoke"))
            .OrderBy(c => c.SpanStart)
            .ToList();
        Assert.NotEmpty(dispatch);
        var leavesAfter = Assert.Single(
            op.DescendantNodes().OfType<VariableDeclaratorSyntax>(),
            v => v.Identifier.ValueText == "leavesAfter");
        Assert.True(
            dispatch[0].SpanStart < leavesAfter.SpanStart,
            "the post-split leaf list must be read after the split was dispatched, or every "
            + "index in it still describes the tree the settle has already changed");
        Assert.True(
            dispatch[0].SpanStart < divided.SpanStart && divided.SpanStart < declaration.SpanStart,
            "the divided leaf and its index must be read off the tree after the split was dispatched");
        var drained = Assert.Single(
            op.DescendantNodes().OfType<AwaitExpressionSyntax>(),
            a => a.Expression.ToString().Contains("WaitForLowPriorityAsync", StringComparison.Ordinal));
        Assert.True(
            declaration.SpanStart < drained.SpanStart,
            "splitAt must be fixed before the ack drains a dispatcher turn");
    }

    /// <summary>
    /// A named leaf that is no longer in the tree is refused, and the
    /// refusal costs nothing: it runs right after the settle that can
    /// complete a soft close, and before the undo capture, so a refused
    /// split pushes no phantom undo entry and clears no redo stack, and
    /// never reaches the splice.
    /// </summary>
    [Fact]
    public void ANamedLeafThatIsGone_IsRefusedBeforeAnythingIsRecordedOrSpliced()
    {
        var core = Overload("Panes.PaneHost.cs", "Split", "PaneOrientation", "ProfileSnapshot?", "LeafPane?");
        var body = core.Body!.Statements;

        // Exactly one refusal, and it is this one: a named target that is
        // neither the root nor a member of the tree.
        var throws = core.Body.DescendantNodes().OfType<ThrowStatementSyntax>().ToList();
        var refusal = Assert.Single(
            throws,
            t => t.Expression is ObjectCreationExpressionSyntax created
                 && created.Type.ToString() == "InvalidOperationException");
        var guard = Assert.IsType<IfStatementSyntax>(refusal.Ancestors().OfType<StatementSyntax>().First());
        // The throw is what the guard DOES when the condition holds, never
        // its alternative: `if (cond) { } else throw` refuses exactly the
        // opposite leaf set.
        Assert.Contains(refusal, guard.Statement.DescendantNodesAndSelf());
        // Compared without whitespace: the condition is written across
        // lines, and what matters is its three terms and their order.
        static string Squash(string text) => Regex.Replace(text, @"\s+", "");
        Assert.Equal(
            Squash("target is not null && !ReferenceEquals(_root, target) && PaneTree.FindParent(_root, target) is null"),
            Squash(guard.Condition.ToString()));

        // Before the splice, so a leaf that is gone can never be taken for
        // the root.
        var splice = body
            .SelectMany(s => s.DescendantNodesAndSelf().OfType<AssignmentExpressionSyntax>())
            .Single(a => a.Left.ToString() == "_root"
                         && a.Right is InvocationExpressionSyntax call
                         && call.CalleeText() == "PaneTree.Split");
        Assert.True(
            guard.SpanStart < splice.SpanStart,
            "the refusal must come before the PaneTree.Split splice");

        // And before anything this split would leave behind: the fade
        // settle may complete a soft close (that is what can remove the
        // target), so the refusal follows it and precedes the rest.
        var settle = body.SelectMany(s => s.DescendantNodesAndSelf().OfType<InvocationExpressionSyntax>())
            .Single(i => i.CalleeText() == "SettlePaneFades");
        var capture = body.SelectMany(s => s.DescendantNodesAndSelf().OfType<InvocationExpressionSyntax>())
            .Single(i => i.CalleeText() == "CaptureForUndo");
        Assert.True(
            settle.SpanStart < guard.SpanStart,
            "the refusal must follow the fade settle: that settle can complete a soft close and remove the target");
        Assert.True(
            guard.SpanStart < capture.SpanStart,
            "the refusal must precede the undo capture: a refused split must push no phantom undo entry");
    }

    /// <summary>
    /// The router's targeted entry resolves the same active tab's host the
    /// chords do -- so a seam split cannot drift from the real action --
    /// and hands it the named leaf with the orientation its own action
    /// names, case by case.
    /// </summary>
    [Fact]
    public void TheTargetedRouterDispatch_HandsTheNamedLeafToTheHost()
    {
        var router = Overload("Input.PaneActionRouter.cs", "Split", "PaneAction", "LeafPane");

        // The same host the untargeted dispatch resolves: the tab that is
        // active when the split runs, not a cached one from an earlier
        // turn.
        var host = Assert.Single(
            router.Body!.DescendantNodes().OfType<VariableDeclaratorSyntax>(),
            v => v.Identifier.ValueText == "concrete");
        Assert.Equal("(PaneHost)_tabs.ActiveTab.PaneHost", host.Initializer!.Value.ToString());

        // Each split case, by the action it handles: its one call passes
        // that action's orientation and the named leaf. The other arms
        // (the refusal) are not this guard's subject.
        var cases = router.Body.DescendantNodes().OfType<SwitchSectionSyntax>().ToList();
        foreach (var (action, orientation) in new[]
                 {
                     ("PaneAction.SplitVertical", "PaneOrientation.Vertical"),
                     ("PaneAction.SplitHorizontal", "PaneOrientation.Horizontal"),
                 })
        {
            var section = Assert.Single(
                cases,
                c => c.Labels.Any(l => l.ToString() == "case " + action + ":"));
            var call = Assert.Single(section.CallsEndingWith(".Split"));
            Assert.Equal(orientation, call.Arg(0));
            Assert.Equal("target", call.Arg(1));
        }
    }

    /// <summary>
    /// The targeted split inherits the DIVIDED leaf's profile snapshot, so
    /// a named split of a pwsh pane spawns pwsh rather than the default
    /// shell. Nulling it, or reading the active leaf's instead, keeps every
    /// surface test green while changing which shell the pane runs.
    /// </summary>
    [Fact]
    public void TheTargetedSplit_InheritsTheDividedLeafsProfileSnapshot()
    {
        var targeted = Overload("Panes.PaneHost.cs", "Split", "PaneOrientation", "LeafPane");
        var delegation = Assert.Single(
            targeted.Calls("Split"), c => c.ArgumentList.Arguments.Count == 3);
        var inherited = delegation.ArgExpression(1).AssertCallTo("PaneCommandPolicy.Inherit");
        Assert.Equal("target.Snapshot", inherited.Arg(0));
        Assert.Equal("target", delegation.Arg(2));
    }

    /// <summary>
    /// The chord's snapshot form names no pane, and must keep doing so. A
    /// leaf read at that line is the leaf that was active before the
    /// settle at the head of the split; inside a soft close's fade that is
    /// the leaf the settle is about to remove, and the vanished-target
    /// guard would throw on a UI event path. Null defers the read to the
    /// split, after the settle.
    /// </summary>
    [Fact]
    public void TheChordsSnapshotSplit_LeavesTheTargetToTheSplit()
    {
        var chord = Overload("Panes.PaneHost.cs", "Split", "PaneOrientation", "ProfileSnapshot?");
        var delegation = Assert.Single(chord.Calls("Split"));
        Assert.Equal(3, delegation.ArgumentList.Arguments.Count);
        Assert.Equal("target: null", delegation.Arg(2));
    }

    /// <summary>
    /// Pinned, not new: a key press names no pane, so the chord's dispatch
    /// hands the host the orientation alone and the host divides whatever
    /// leaf holds the active slot when the split runs -- not the leaf that
    /// was active when the key was pressed, because the host hops the
    /// action to the UI thread before it reaches the router. That is what
    /// a key press means, and this change deliberately leaves it alone.
    /// </summary>
    [Fact]
    public void TheChordDispatch_StillNamesNoPane()
    {
        var invoke = ShellSource.Load("Input.PaneActionRouter.cs").Method("Invoke");
        var splits = invoke.Body!.CallsEndingWith(".Split").ToList();
        Assert.Equal(2, splits.Count);
        Assert.All(splits, c => Assert.Single(c.ArgumentList.Arguments));

        var chord = Method("Panes.PaneHost.cs", "Split", 1);
        Assert.Contains("_activeLeaf.Snapshot", chord.ExpressionBody!.ToString(), StringComparison.Ordinal);
    }
}
