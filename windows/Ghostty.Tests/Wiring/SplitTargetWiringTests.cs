using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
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
/// op hands the leaf it resolved, and the reply says which leaf it
/// divided. Whether a live window then lands the split is only observable
/// against a running app; that proof is owed on the desktop lane.
/// </summary>
public class SplitTargetWiringTests
{
    private static MethodDeclarationSyntax Method(string file, string name, int paramCount)
    {
        var found = ShellSource.Load(file).Root.DescendantNodes()
            .OfType<MethodDeclarationSyntax>()
            .Where(m => m.Identifier.ValueText == name
                        && m.ParameterList.Parameters.Count == paramCount)
            .ToList();
        Assert.True(
            found.Count == 1,
            $"expected one {paramCount}-parameter '{name}' in {file}, found {found.Count}");
        return found[0];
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
        Assert.Equal(
            "target ?? _activeLeaf",
            oldActive.Initializer!.Value.ToString());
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
        var text = op.ToString();
        // Still bounds-checked against the live tree, with the refusal the
        // driver already reads.
        Assert.Contains("host.TestSeamLeaves", text, StringComparison.Ordinal);
        Assert.Contains("no leaf at index", text, StringComparison.Ordinal);

        var dispatch = op.CallsEndingWith(".Split");
        Assert.True(
            dispatch.Count == 1,
            $"expected the split op to dispatch exactly one targeted split, found {dispatch.Count}");
        Assert.Equal(2, dispatch[0].ArgumentList.Arguments.Count);
        Assert.Equal("targetLeaf", dispatch[0].Arg(1));

        Assert.Empty(op.CallsEndingWith("TestSeamMakeActive"));
    }

    /// <summary>
    /// The reply carries <c>splitAt</c>: the index of the leaf that was
    /// divided, read off the live tree before the dispatch. A driver can
    /// then tell "landed where asked" from "landed on the focused pane"
    /// without inferring it from a share oracle several splits later.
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

        var declaration = op.DescendantNodes().OfType<VariableDeclaratorSyntax>()
            .SingleOrDefault(v => v.Identifier.ValueText == "splitAt");
        Assert.NotNull(declaration);
        var initializer = declaration!.Initializer!.Value.ToString();
        // "From the live tree", not from the request the driver sent: the
        // untargeted form's divided leaf is the active one, and its index
        // is read off the tree.
        Assert.Contains("TestSeamActiveLeafIndex", initializer, StringComparison.Ordinal);

        var dispatch = op.CallsEndingWith(".Split")
            .Concat(op.CallsEndingWith(".Invoke"))
            .OrderBy(c => c.SpanStart)
            .ToList();
        Assert.NotEmpty(dispatch);
        Assert.True(
            declaration.SpanStart < dispatch[0].SpanStart,
            "splitAt is read after the split was dispatched; the divided leaf is the one resolved before it");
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
        var cases = router.Body!.DescendantNodes().OfType<SwitchSectionSyntax>().ToList();
        Assert.Equal(3, cases.Count);

        // Each split case, by the action it handles: its one call passes
        // that action's orientation and the named leaf.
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
    /// Pinned, not new: a key press names no pane, so the chord's dispatch
    /// hands the host the orientation alone and the host divides the active
    /// leaf -- the pane the highlight is drawn around. That is what a key
    /// press means, and this change deliberately leaves it alone.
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
