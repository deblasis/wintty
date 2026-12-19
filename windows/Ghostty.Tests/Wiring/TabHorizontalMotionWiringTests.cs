using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Wiring;

/// <summary>
/// The horizontal strip's motion: the drag lift and the collapse swap's
/// appear-hand. The capture-less engine owns the drag itself -- the arm,
/// the crossings, the release -- so what is pinned here is the polish
/// the host adds around it: the pressed tab's own visual lifts at the
/// threshold and settles back on the release, a shadow carries the
/// depth, and the chip &lt;-&gt; members swap fades what appears while
/// removals stay immediate.
///
/// Two properties are pinned. The motion gate is the first statement of
/// everything that animates, and its cut is total: motion off means no
/// composition work at all, not different composition work -- state
/// correctness never waits on an animation. And every animation is
/// programmatic: the machine's velocity is not spent on any settle yet,
/// so both springs start at rest, the policy the vertical's pin flight
/// runs on.
///
/// Wiring guards, not behaviour tests: what a lift looks like on screen
/// is only observable on a live strip.
/// </summary>
public class TabHorizontalMotionWiringTests
{
    private const string HostSource = "Tabs.TabHost.xaml.cs";

    private static ShellSource Host() => ShellSource.Load(HostSource);

    private static AssignmentExpressionSyntax Assign(SyntaxNode node, string left) =>
        node.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Single(a => a.Left.ToString() == left);

    /// <summary>
    /// The gate is the first statement of everything that animates, and
    /// the cut is total: the motion-off arm returns without so much as a
    /// cleanup call, so a gated strip performs zero animation work. The
    /// settle is held to the same bar from the other side: it runs only
    /// when a lift is live in the field, so a gate that cut the grab
    /// also cut the handback. And decoration stands last in both drag
    /// handlers: the commit's state has landed before anything visual
    /// runs, never the reverse.
    /// </summary>
    [Fact]
    public void TheGate_IsTheFirstStatement_AndTheCutIsTotal()
    {
        var host = Host();

        // Each animated hand is gated first, and the cut is total, but the
        // two hands ask different gates by law: the lift is movement, so
        // it asks the strip's movement route (Full only); the appear-hand
        // is an opacity fade, so it asks the fade-bearing gate, which
        // reduced keeps alive.
        var liftGate = Assert.IsType<IfStatementSyntax>(
            host.Method("StartLift").Body!.Statements.First());
        Assert.Equal(
            "!TabStripMotion.Enabled(SystemAnimationsEnabled(), _highContrast)",
            liftGate.Condition.ToString());
        var fadeGate = Assert.IsType<IfStatementSyntax>(
            host.Method("FadeInAppearing").Body!.Statements.First());
        Assert.Equal(
            "!SystemAnimations.Enabled(MotionSurfaceClass.Chrome)",
            fadeGate.Condition.ToString());
        foreach (var first in new[] { liftGate, fadeGate })
        {
            Assert.Contains(
                first.Statement.DescendantNodesAndSelf().OfType<ReturnStatementSyntax>(),
                r => true);
            Assert.DoesNotContain(
                first.Statement.DescendantNodesAndSelf().OfType<InvocationExpressionSyntax>(),
                c => true);
        }

        // No lift in the field, no settle work: the guard is the settle's
        // first statement, not a branch deep in its build-out.
        var settle = Assert.IsType<IfStatementSyntax>(
            host.Method("SettleLift").Body!.Statements.First());
        Assert.Equal("_lift is not { } lift", settle.Condition.ToString());

        // Decoration stands last in the engine's passes: the lift runs
        // after the seam cover is suppressed, and the settle runs after
        // the reconcile and the bridge update have spoken.
        var begin = host.Method("BeginHorizontalDragVisual");
        var seam = begin.Calls("SelectedTabSeamChanged?.Invoke").Single();
        var lift = begin.Calls("StartLift").Single();
        Assert.True(seam.Span.Start < lift.Span.Start,
            "the lift is decoration and stands last in the drag begin");

        var finish = host.Method("FinishHorizontalDrag");
        var bridge = finish.Calls("QueueBridgeUpdate").Single();
        var settleCall = finish.Calls("SettleDragExit").Single();
        Assert.True(bridge.Span.Start < settleCall.Span.Start,
            "the settle is decoration and stands last in the drag finish");
        Assert.Single(host.Method("SettleDragExit").Calls("SettleLift"));
    }

    /// <summary>
    /// The lift is programmatic at rest. TabView exposes no machine
    /// velocity, so nothing in the gesture reads one: the grab springs
    /// the scale up on the lift tokens, the release springs it down to
    /// exactly rest on the drop-settle tokens, and no keyframe carries a
    /// scale the hand did not earn. The dragged element is named by the
    /// drag start's own args.Item -- the container TabView hands the
    /// event -- and nothing else.
    /// </summary>
    [Fact]
    public void TheLift_IsProgrammatic_AtRest()
    {
        var host = Host();

        // The dragged tab is the session's own item: the element the arm
        // resolved the press through by identity, not a container lookup
        // that can answer for a different slot.
        var begin = host.Method("BeginHorizontalDragVisual");
        var liftCall = begin.Calls("StartLift").Single();
        Assert.Equal("drag.Item", liftCall.Arg(0));

        // Springs only, and every parameter named: the WinRT spring
        // classes document no defaults, so an implicit period would be a
        // guess.
        var start = host.Method("StartLift");
        Assert.Contains(start.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "compositor.CreateSpringVector3Animation");
        Assert.Contains(start.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "compositor.CreateSpringScalarAnimation");
        Assert.DoesNotContain(
            start.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText().EndsWith("KeyFrameAnimation", StringComparison.Ordinal));
        Assert.Equal("TabStripMotion.LiftDampingRatio",
            Assign(start, "scale.DampingRatio").Right.ToString());
        Assert.Contains("TabStripMotion.LiftPeriodMs",
            Assign(start, "scale.Period").Right.ToString());
        Assert.Contains("TabStripMotion.LiftScale",
            Assign(start, "scale.FinalValue").Right.ToString());
        Assert.Equal("TabStripMotion.LiftDampingRatio",
            Assign(start, "shadowIn.DampingRatio").Right.ToString());
        Assert.Equal("TabStripMotion.LiftShadowOpacity",
            Assign(start, "shadowIn.FinalValue").Right.ToString());

        // The handback lands at rest: the full identity, on the settle
        // tokens the vertical's drop uses.
        var settle = host.Method("SettleLift");
        Assert.Equal("TabStripMotion.SettleDampingRatio",
            Assign(settle, "settle.DampingRatio").Right.ToString());
        Assert.Contains("TabStripMotion.SettlePeriodMs",
            Assign(settle, "settle.Period").Right.ToString());
        Assert.Equal("new Vector3(1f, 1f, 1f)",
            Assign(settle, "settle.FinalValue").Right.ToString());

        // No machine velocity exists to read, and none may be invented:
        // the whole gesture is at rest, the flight's policy.
        foreach (var name in new[]
                 {
                     "BeginHorizontalDragVisual", "FinishHorizontalDrag",
                     "StartLift", "SettleLift"
                 })
        {
            Assert.DoesNotContain(
                host.Method(name).DescendantNodes().OfType<MemberAccessExpressionSyntax>(),
                m => m.Name.Identifier.ValueText == "Velocity");
        }
    }

    /// <summary>
    /// The shadow is born and dies with the lift. It is attached as the
    /// tab's child visual -- the one place that composes behind the
    /// tab's own content -- and FinishLift detaches it there, anchored
    /// to the element so the undo reaches the tab whatever the strip did
    /// to its slots in between. Its parameters are the shadow tokens,
    /// and the handback's shadow rides the unlift fade: the spring is
    /// the landing, and the fade is what keeps the shadow from popping
    /// off a tab that is still visibly settling.
    /// </summary>
    [Fact]
    public void TheShadow_IsBornAndDiesWithTheLift_AndTheHandbackIsAFade()
    {
        var host = Host();
        var start = host.Method("StartLift");
        var attach = start.Call("ElementCompositionPreview.SetElementChildVisual");
        Assert.Equal("item", attach.Arg(0));
        Assert.Equal("shadow", attach.Arg(1));
        Assert.Contains("TabStripMotion.LiftShadowBlurRadiusPx",
            Assign(start, "drop.BlurRadius").Right.ToString());
        Assert.Contains("TabStripMotion.LiftShadowOffsetYPx",
            Assign(start, "drop.Offset").Right.ToString());

        var finish = host.Method("FinishLift");
        Assert.NotEmpty(finish.Calls("lift.Guard.Stop"));
        var detach = finish.Call("ElementCompositionPreview.SetElementChildVisual");
        Assert.Equal("lift.Item", detach.Arg(0));
        Assert.Equal("null", detach.Arg(1));

        var fadeOut = Assign(host.Method("SettleLift"), "fadeOut.Duration");
        Assert.Contains("TabStripMotion.UnliftFadeMs", fadeOut.Right.ToString());
    }

    /// <summary>
    /// The collapse swap fades what appears and lingers over nothing.
    /// The chip fades in where it mints, and removals are immediate:
    /// TabView has no item exit, and neither the chip's nor a tab's
    /// removal fades. Which rows a rebuild fades, and the swap flag's
    /// lifetime, are the strip engine's and are tested there
    /// (TabStripEngineTests.RebuildFromManager_fades_only_rows_the_swap_revealed_and_not_held_rows,
    /// ReconcileOrder_clears_the_swap_fade_flag_even_with_no_rows_to_repair).
    /// </summary>
    [Fact]
    public void TheSwapFadesWhatAppears_AndItsClearIsPassOwned()
    {
        var host = Host();

        var mint = host.Method("AddGroupChip");
        Assert.Equal("chip", mint.Call("FadeInAppearing").Arg(0));

        var retire = host.Method("RemoveGroupChip");
        Assert.Empty(retire.Calls("FadeInAppearing"));
        // A tab's removal is the host's removal adapter (the fenced remove
        // itself is the engine's); it takes the row out and fades nothing.
        Assert.Empty(host.Method("RemoveTabElement").Calls("FadeInAppearing"));
        Assert.Empty(host.Method("ForgetTabElement").Calls("FadeInAppearing"));

        // What appears arrives on the fade token -- the crossfade the
        // pin flight's handoff uses -- not on a duration of its own.
        var fadeIn = Assign(host.Method("FadeInAppearing"), "fadeIn.Duration");
        Assert.Contains("TabStripMotion.FadeMs", fadeIn.Right.ToString());
    }

    /// <summary>
    /// A mid-drag commit churns the dragged tab's slot, and the rebind
    /// refuses to let the lift depend on whether composition carries a
    /// visual's scale, center, and child sprite across that: every
    /// crossing re-asserts all three from the element's fresh visual,
    /// set rather than re-springed -- the vertical's RebindFollow
    /// precedent, and the reason the lift neither drops to rest nor
    /// re-bounces at the first commit.
    /// </summary>
    [Fact]
    public void A_crossing_rebinds_the_lift_set_not_respringed()
    {
        var host = Host();
        var commit = host.Method("CommitTabCrossing");
        var move = commit.Call("_manager.Move");
        var rebind = commit.Call("RebindLift");
        Assert.True(
            move.SpanStart < rebind.SpanStart,
            "the rebind must follow the move: it re-asserts the lift on the "
            + "element the churn just re-slotted, so it cannot run first.");

        var rebindBody = host.Method("RebindLift");
        // The guard is first and names the one live lift on the dragged
        // element: nothing else's churn may rebind, and a no-lift strip
        // does no composition work.
        var first = Assert.IsType<IfStatementSyntax>(
            rebindBody.Body!.Statements.First());
        Assert.Equal(
            "_lift is not { } lift || !ReferenceEquals(lift.Item, item)",
            first.Condition.ToString());

        // Center from the element's own size, scale to the lift tokens as
        // a SET -- no spring in the rebind, or every crossing re-bounces
        // the tab the way a fresh grab does.
        Assert.Contains("item.ActualWidth", rebindBody
            .DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Single(a => a.Left.ToString() == "visual.CenterPoint").Right.ToString());
        Assert.Equal(
            "newVector3(TabStripMotion.LiftScale,TabStripMotion.LiftScale,1f)",
            Assign(rebindBody, "visual.Scale").Right.ToString()
                .Replace(" ", "").Replace("\n", "").Replace("\r", ""));
        Assert.Empty(rebindBody.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Where(c => c.CalleeText().EndsWith("CreateSpring", StringComparison.Ordinal)));

        // And the shadow rides the element again: the sprite is the one
        // part that anchors to the element tree, and the churn's answer
        // is to re-attach it, not to rebuild it.
        var attach = rebindBody.Call("ElementCompositionPreview.SetElementChildVisual");
        Assert.Equal("item", attach.Arg(0));
        Assert.Equal("lift.Shadow", attach.Arg(1));
    }

    /// <summary>
    /// The lift cannot outlive its supersede or its teardown. One lift
    /// lives in the field; a fresh grab finishes the one still handing
    /// back, the strip's Unloaded finishes it, and both callbacks that
    /// can end it -- the settle batch and the guard timer -- check the
    /// field before they run, because they fire long after the grab
    /// that armed them. FinishLift itself is the one door: it clears the
    /// field first, so a re-entrant ending cannot tear down a lift it
    /// does not own. The backstop is pinned armed, not merely
    /// configured: a guard that never starts stops nothing, and the
    /// wedged settle batch it exists for is exactly the case no batch
    /// callback reports.
    /// </summary>
    [Fact]
    public void TheLift_CannotOutliveItsSupersedeOrItsTeardown()
    {
        var host = Host();

        var start = host.Method("StartLift");
        Assert.Contains(start.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "FinishLift" && c.Arg(0) == "\"superseded\"");
        Assert.Single(start.Calls("lift.Guard.Start"));

        var unloaded = host.Root.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Single(a => a.Left.ToString() == "Unloaded");
        Assert.NotEmpty(unloaded.Right.Calls("FinishLift"));

        // settle-to-landing and the guard timer's timeout: two endings,
        // one guard shape, the pin flight's rule.
        var guarded = new[] { host.Method("StartLift"), host.Method("SettleLift") }
            .SelectMany(m => m.DescendantNodes().OfType<AnonymousFunctionExpressionSyntax>())
            .Where(f => f.Body is BlockSyntax block
                        && block.DescendantNodes().OfType<InvocationExpressionSyntax>()
                            .Any(c => c.CalleeText() == "FinishLift"))
            .ToList();
        Assert.Equal(2, guarded.Count);
        foreach (var callback in guarded)
        {
            var block = (BlockSyntax)callback.Body!;
            var first = Assert.IsType<IfStatementSyntax>(block.Statements.First());
            Assert.Equal("!ReferenceEquals(_lift, lift)", first.Condition.ToString());
        }

        var finish = host.Method("FinishLift");
        var field = Assert.IsType<IfStatementSyntax>(finish.Body!.Statements.First());
        Assert.Equal("_lift is not { } lift", field.Condition.ToString());
        Assert.Single(finish.AssignsTo("_lift"));
    }

    /// <summary>
    /// The host's half of the drag lifecycle: the begin bundle hands the
    /// gesture to the engine as well as hiding the seam and starting the
    /// lift, and both exits reach the one shared landing. The landing ends
    /// the drag first and binds each engine step to its own host action by
    /// argument name -- an omitted EndDrag leaves the drag live (selection
    /// stood down, field unmeasured, cover hidden) with every engine unit
    /// test still passing, and swapped callbacks land selection before the
    /// order pass.
    /// </summary>
    [Fact]
    public void The_engine_owns_the_drag_lifecycle_and_the_host_binds_every_exit_step()
    {
        var host = Host();

        var begin = host.Method("BeginHorizontalDragVisual");
        var beginDrag = begin.Call("_engine.BeginDrag");
        var seam = begin.Calls("SelectedTabSeamChanged?.Invoke").Single();
        var lift = begin.Calls("StartLift").Single();
        Assert.Equal("0", seam.Arg(0));
        Assert.Equal("0", seam.Arg(1));
        Assert.Equal("null", seam.Arg(2));
        Assert.True(
            beginDrag.SpanStart < seam.SpanStart && beginDrag.SpanStart < lift.SpanStart,
            "the engine must own the live drag before the visual begin bundle runs");

        // The constructor is the one subscription that arms the pointer
        // lifecycle; without it the engine owns drags that never begin.
        var ctor = host.Root.DescendantNodes().OfType<ConstructorDeclarationSyntax>()
            .Single(c => c.Identifier.ValueText == "TabHost");
        Assert.Single(ctor.Calls("HookStripDragInput"));

        // A drop and a cancel share the one landing.
        Assert.Single(host.Method("FinishHorizontalDrag").Calls("SettleDragExit"));
        Assert.Single(host.Method("CancelHorizontalDrag").Calls("SettleDragExit"));

        var settle = host.Method("SettleDragExit");
        var steps = settle.DescendantNodes().OfType<VariableDeclaratorSyntax>()
            .Single(v => v.Identifier.ValueText == "steps");
        var end = steps.Initializer!.Value.AssertCallTo("_engine.EndDrag");
        var run = settle.Call("_engine.RunDragExit");
        Assert.True(
            end.SpanStart < run.SpanStart,
            "EndDrag must run before RunDragExit consumes its steps");
        Assert.Equal("steps", run.Arg(0));

        var named = run.ArgumentList.Arguments.Skip(1).ToList();
        Assert.Equal(
            new[] { "restartLabel", "sweepPinZone", "reconcileOrder", "landSelection", "settleLift" },
            named.Select(a => a.NameColon?.Name.Identifier.ValueText).ToArray());
        var bound = named.ToDictionary(
            a => a.NameColon!.Name.Identifier.ValueText,
            a => a.Expression.ToString());
        Assert.Equal("() => ApplyLabelPhase(_labelRules.DragEnded())", bound["restartLabel"]);
        Assert.Equal("() => ApplyPinZoneChrome()", bound["sweepPinZone"]);
        Assert.Equal("() => _engine.ReconcileOrder()", bound["reconcileOrder"]);
        Assert.Equal("() => SelectActive()", bound["landSelection"]);
        Assert.Equal("() => SettleLift()", bound["settleLift"]);
    }

    [Fact]
    public void A_sub_threshold_release_is_a_click_the_engine_leaves_alone()
    {
        var released = Host().Method("OnStripPointerReleased");
        var statements = released.Body!.Statements;

        var guard = Assert.IsType<IfStatementSyntax>(statements[0]);
        Assert.Equal("_horizontalDrag is not { } drag", guard.Condition.ToString());
        Assert.IsType<ReturnStatementSyntax>(guard.Statement);
        Assert.True(
            statements[1] is ExpressionStatementSyntax
            {
                Expression: AssignmentExpressionSyntax
                {
                    Left: IdentifierNameSyntax { Identifier.ValueText: "_horizontalDrag" },
                    Right: LiteralExpressionSyntax { Token.ValueText: "null" }
                }
            },
            "the handler must disarm before any pass runs: a re-entrant release "
            + "must not finish the same drag twice.");

        var gate = Assert.IsType<IfStatementSyntax>(statements[2]);
        Assert.Equal("drag.Machine.Phase != TabDragPhase.Dragging",
            gate.Condition.ToString());
        var arm = Assert.IsType<BlockSyntax>(gate.Statement);
        Assert.Equal(
            new[] { "ClearJoinDwell", "drag.Machine.Cancel" },
            arm.DescendantNodes().OfType<InvocationExpressionSyntax>()
                .Select(c => c.CalleeText()).OrderBy(s => s, StringComparer.Ordinal).ToArray());
        Assert.Equal(3, arm.Statements.Count);
        Assert.True(
            arm.Statements.Last() is ReturnStatementSyntax { Expression: null },
            "the sub-threshold arm must return: the finish pass is for drags that began.");
    }

    [Fact]
    public void A_crossing_dispatches_and_refusals_stop_the_tick()
    {
        var host = Host();
        var commit = host.Method("CommitHorizontalCrossing");
        var dispatch = Assert.IsType<ConditionalExpressionSyntax>(
            commit.ExpressionBody!.Expression);
        Assert.Equal("drag.Group is { } group", dispatch.Condition.ToString());
        var chip = Assert.IsType<InvocationExpressionSyntax>(dispatch.WhenTrue);
        Assert.Equal("CommitGroupCrossing", chip.CalleeText());
        Assert.Equal("(drag, group, crossing)", chip.ArgumentList.ToString());
        var tab = Assert.IsType<InvocationExpressionSyntax>(dispatch.WhenFalse);
        Assert.Equal("CommitTabCrossing", tab.CalleeText());
        Assert.Equal("(drag, crossing)", tab.ArgumentList.ToString());

        var moved = host.Method("OnStripPointerMoved");
        var loop = moved.DescendantNodes().OfType<WhileStatementSyntax>().Single();
        Assert.Contains(
            "if (!CommitHorizontalCrossing(drag, crossing)) break;",
            loop.Statement.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public void A_tab_crossing_classifies_the_pin_boundary_before_the_move()
    {
        var commit = Host().Method("CommitTabCrossing");

        var classify = commit.Call("TabPinBoundary.Classify");
        Assert.True(
            classify.Arg(0) == "drag.Tab!.IsPinned"
                && classify.Arg(1) == "_manager.PinCount"
                && classify.Arg(2) == "_manager.Tabs.Count"
                && classify.Arg(3) == "managerTo",
            "the boundary must be classified from the machine's manager target");
        var setPinned = commit.Call("_manager.SetPinned");
        var move = commit.Call("_manager.Move");
        Assert.True(
            classify.SpanStart < setPinned.SpanStart && setPinned.SpanStart < move.SpanStart,
            "pin before moving: Move clamps into the row's current zone");

        var nowIndexCall = commit.Calls("TabStripProjection.DragSlots")
            .Single(c => c.SpanStart > move.Span.End);
        var actual = commit.DescendantNodes().OfType<VariableDeclaratorSyntax>()
            .Single(v => v.Identifier.ValueText == "actual");
        Assert.Equal("_manager.IndexOf(drag.Tab)", actual.Initializer!.Value.ToString());
        var actualSlot = commit.DescendantNodes().OfType<VariableDeclaratorSyntax>()
            .Single(v => v.Identifier.ValueText == "actualSlot");
        var slotCall = actualSlot.Initializer!.Value.AssertCallTo("nowIndex.IndexOf");
        Assert.Equal("actual", slotCall.Arg(0));
        Assert.True(
            actual.SpanStart > nowIndexCall.SpanStart,
            "the truth is read back after the move, from the fresh pairing");
        Assert.Equal("nowIndex.IndexOf(actual)", actualSlot.Initializer!.Value.ToString());

        var vanish = commit.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "actualSlot < 0");
        Assert.Contains(
            vanish.Statement.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "CancelHorizontalDrag" && c.Arg(0) == "\"closed\"");
        Assert.NotEmpty(vanish.Statement.DescendantNodesAndSelf()
            .OfType<ReturnStatementSyntax>());

        var clamp = commit.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "actual != managerTo");
        Assert.Contains(
            clamp.Statement.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "drag.Machine.UpdateIndex" && c.Arg(0) == "actualSlot");
        Assert.True(
            clamp.SpanStart > actualSlot.SpanStart,
            "the read-back must follow the move and drives the refusal");
    }

    [Fact]
    public void A_chip_crossing_maps_through_the_unit_formulas_and_reads_the_truth_back()
    {
        var commit = Host().Method("CommitGroupCrossing");

        var down = commit.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Single(c => c.CalleeText() == "TabGroupDragUnits.TargetAfter");
        Assert.Equal("(units, units[dragged], pivot)", down.ArgumentList.ToString());
        var up = commit.Call("TabGroupDragUnits.TargetBefore");
        Assert.Equal("(units, pivot)", up.ArgumentList.ToString());
        var direction = commit.DescendantNodes().OfType<VariableDeclaratorSyntax>()
            .Single(v => v.Identifier.ValueText == "down");
        Assert.Equal("pivot > dragged", direction.Initializer!.Value.ToString());
        var chosen = commit.DescendantNodes().OfType<ConditionalExpressionSyntax>()
            .Single(c => c.Condition.ToString() == "down");
        Assert.Contains("TargetAfter(units, units[dragged], pivot)",
            chosen.WhenTrue.ToString(), StringComparison.Ordinal);
        Assert.Contains("TargetBefore(units, pivot)",
            chosen.WhenFalse.ToString(), StringComparison.Ordinal);

        var groupCommit = commit.Call("_manager.MoveGroup");
        var nowUnits = commit.DescendantNodes().OfType<VariableDeclaratorSyntax>()
            .Single(v => v.Identifier.ValueText == "nowUnits");
        Assert.True(nowUnits.SpanStart > groupCommit.Span.End,
            "the truth is read back from a fresh unit build after MoveGroup");

        var groupVanish = commit.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "now < 0");
        Assert.Contains(
            groupVanish.Statement.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "CancelHorizontalDrag" && c.Arg(0) == "\"closed\"");

        var readBack = commit.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "nowUnits[now].First != target");
        Assert.True(
            readBack.SpanStart > groupCommit.Span.End && readBack.Statement
                .DescendantNodes().OfType<InvocationExpressionSyntax>()
                .Any(c => c.CalleeText() == "drag.Machine.UpdateIndex" && c.Arg(0) == "now"),
            "a clamped run rewinds to its actual unit and refuses the tick");
        Assert.Empty(commit.Calls("_manager.Move"));
    }

    [Fact]
    public void A_drop_on_a_chip_joins_through_the_projector_and_only_by_geometry()
    {
        var fork = Host().Method("ResolveDropAtChip");

        Assert.Empty(fork.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Where(c => c.CalleeText().EndsWith("TabItems.IndexOf", StringComparison.Ordinal)));
        var visible = fork.Call("TabStripProjection.VisibleGroupAt");
        Assert.Equal("_manager", visible.Arg(0));
        Assert.Equal("slot", visible.Arg(1));
        var geometry = fork.Call("DropPointIn");
        Assert.Equal("chip.Item", geometry.Arg(0));

        var join = fork.Call("_manager.JoinGroup");
        Assert.True(
            join.Ancestors().OfType<IfStatementSyntax>().Any(a =>
                a.Condition.ToString().Contains("Contains(_lastDropPosition)",
                    StringComparison.Ordinal)),
            "the join must be gated on the pointer landing inside the chip's bounds");
        Assert.Single(fork.Calls("TabChipDrop.MemberTargetBefore"));
        Assert.Single(fork.Calls("TabChipDrop.MemberTargetAfter"));
        var beside = fork.Call("_manager.Move");
        Assert.True(beside.SpanStart > join.SpanStart,
            "the positioning move is the fork's second arm, after the join");
    }

    [Fact]
    public void The_engine_hooks_the_pointer_without_capture_and_owns_the_drop_point()
    {
        var src = Host();
        var hook = src.Method("HookStripDragInput");
        var finish = src.Method("FinishHorizontalDrag");

        Assert.Equal(5, hook.Calls("HostRoot.AddHandler").Count());
        Assert.All(
            hook.Calls("HostRoot.AddHandler"),
            c => Assert.True(
                c.Arg(1).StartsWith("new PointerEventHandler", StringComparison.Ordinal)
                && c.Arg(2) == "true",
                "every pointer hook must carry handledEventsToo: true"));
        Assert.Empty(src.Root.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Where(c => c.CalleeText().EndsWith("CapturePointer", StringComparison.Ordinal)));

        var record = finish.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .First(a => a.Left is IdentifierNameSyntax id
                        && id.Identifier.ValueText == "_lastDropPosition");
        Assert.True(
            record.DescendantNodes().OfType<InvocationExpressionSyntax>()
                .Any(c => c.CalleeText().EndsWith("GetCurrentPoint", StringComparison.Ordinal)),
            "the recorded point must come from the release event's position.");

        var xaml = ReadEmbedded("Tabs.TabHost.xaml");
        Assert.Contains("CanReorderTabs=\"False\"", xaml, StringComparison.Ordinal);
        Assert.Contains("CanDragTabs=\"False\"", xaml, StringComparison.Ordinal);
        Assert.DoesNotContain("TabStripDragOver", xaml, StringComparison.Ordinal);
        Assert.DoesNotContain("TabStripDrop", xaml, StringComparison.Ordinal);
        Assert.DoesNotContain("TabDragStarting", xaml, StringComparison.Ordinal);
        Assert.DoesNotContain("TabDragCompleted", xaml, StringComparison.Ordinal);
    }

    [Fact]
    public void A_chip_press_arms_the_unit_space_machine()
    {
        var host = Host();
        var pressed = host.Method("OnStripPointerPressed");
        var armChip = host.Method("ArmChipDrag");

        var route = pressed.DescendantNodes().OfType<ConditionalExpressionSyntax>()
            .Single(c => c.Condition.ToString() == "item.Tag is TabGroup group");
        var arm = Assert.IsType<InvocationExpressionSyntax>(route.WhenTrue);
        Assert.Equal("ArmChipDrag", arm.CalleeText());
        Assert.Equal("(group, item, pressX)", arm.ArgumentList.ToString());
        Assert.Equal("ArmTabDrag",
            Assert.IsType<InvocationExpressionSyntax>(route.WhenFalse).CalleeText());

        Assert.Single(armChip.Calls("TabGroupDragUnits.Build"));
        var identity = armChip.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Single(c => c.CalleeText() == "ReferenceEquals");
        Assert.Equal("(units[i].Group, group)", identity.ArgumentList.ToString());
        Assert.Single(armChip.Calls("BuildSession"));

        var rep = host.Method("UnitRepresentative");
        var chipTry = rep.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Single(c => c.CalleeText() == "_chipByGroup.TryGetValue");
        var chipGate = chipTry.Ancestors().OfType<IfStatementSyntax>()
            .First(i => i.Condition.ToString().StartsWith(
                "_chipByGroup.TryGetValue", StringComparison.Ordinal));
        var memberLoop = rep.DescendantNodes().OfType<ForEachStatementSyntax>()
            .Single(f => f.Expression.ToString() == "_manager.MembersOf(group)");
        var rendered = memberLoop.Statement.DescendantNodes()
            .OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString().Contains(
                "TabViewControl.TabItems.IndexOf(item) >= 0", StringComparison.Ordinal));
        Assert.True(chipGate.SpanStart < memberLoop.SpanStart,
            "the chip must speak before the member walk");
        Assert.Contains("TabViewControl.TabItems.IndexOf(item) >= 0",
            rendered.Condition.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public void The_body_and_chip_sessions_carry_their_subject_and_the_release_forwards_the_chips_slot()
    {
        var src = Host();

        var tabBuild = src.Method("ArmTabDrag").Call("BuildSession");
        Assert.Equal("dragged", tabBuild.Arg(0));
        Assert.Equal("null", tabBuild.Arg(1));
        Assert.Equal("item", tabBuild.Arg(2));
        Assert.Equal("pressX", tabBuild.Arg(3));

        var chipBuild = src.Method("ArmChipDrag").Call("BuildSession");
        Assert.Equal("null", chipBuild.Arg(0));
        Assert.Equal("group", chipBuild.Arg(1));
        Assert.Equal("chip", chipBuild.Arg(2));
        Assert.Equal("pressX", chipBuild.Arg(3));

        var finish = src.Method("FinishHorizontalDrag");
        var chipSlot = finish.DescendantNodes().OfType<VariableDeclaratorSyntax>()
            .Single(v => v.Identifier.ValueText == "chipSlot");
        var fork = finish.Call("ResolveDropAtChip");
        Assert.True(
            chipSlot.SpanStart < fork.SpanStart
                && fork.Arg(0) == "drag.Item" && fork.Arg(1) == "chipSlot",
            "the join fork must resolve the released-on chip's slot");
    }

    /// <summary>
    /// The chip swap's host halves and the rebuild's held-row snapshot: the
    /// mint hides the run's rendered members from TabItems, the retire
    /// re-adds only the missing ones and fades them under the engine's
    /// swap-fade argument. The engine passes the flag and the host must
    /// spend it -- a no-op hide leaves presence skew, and a dropped fade
    /// snaps every restored member in.
    /// </summary>
    [Fact]
    public void The_chip_swap_host_halves_hide_and_restore_the_run_with_the_swap_fade()
    {
        var src = Host();

        var hide = src.Method("HideRunMembers");
        var members = hide.Call("_manager.MembersOf");
        Assert.Equal("group", members.Arg(0));
        Assert.Single(hide.Calls("_itemByModel.TryGetValue"));
        var remove = hide.Call("TabViewControl.TabItems.Remove");
        Assert.Equal("item", remove.Arg(0));
        Assert.True(
            remove.Ancestors().OfType<IfStatementSyntax>().Any(i =>
                i.Condition.ToString().Contains("_itemByModel.TryGetValue(member, out var item)",
                    StringComparison.Ordinal)),
            "the hide removes the run's member items through the model map and nothing else");

        var restore = src.Method("RestoreRunMembers");
        var add = restore.Call("TabViewControl.TabItems.Add");
        Assert.Equal("item", add.Arg(0));
        Assert.True(
            add.Ancestors().OfType<IfStatementSyntax>().Any(i =>
                i.Condition.ToString().Contains(
                    "_itemByModel.TryGetValue(member, out var item)", StringComparison.Ordinal)
                && i.Condition.ToString().Contains(
                    "!TabViewControl.TabItems.Contains(item)", StringComparison.Ordinal)),
            "the restore re-adds only a member the strip does not already hold");
        var fade = restore.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "fade");
        Assert.True(
            fade.SpanStart > add.Span.End
                && fade.Statement.DescendantNodes().OfType<InvocationExpressionSyntax>()
                    .Any(c => c.CalleeText() == "FadeInAppearing" && c.Arg(0) == "item"),
            "the restore fades each re-entering row only under the fade parameter");

        // The adapter forwards both group swaps and the fade argument
        // unchanged; a hard-coded false restores presence without the
        // swap's appear-hand.
        var hideAdapter = src.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
            .Single(m => m.Identifier.ValueText == "HideChipRunMembers");
        var hideCall = hideAdapter.ExpressionBody!.Expression.AssertCallTo("HideRunMembers");
        Assert.Equal("group", hideCall.Arg(0));
        var restoreAdapter = src.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
            .Single(m => m.Identifier.ValueText == "RestoreChipRunMembers");
        var restoreCall = restoreAdapter.ExpressionBody!.Expression.AssertCallTo("RestoreRunMembers");
        Assert.Equal("group", restoreCall.Arg(0));
        Assert.Equal("fade", restoreCall.Arg(1));

        // ReAddTabElement is the rebuild's re-entry door: add the held
        // item, fade it only when the fade argument asks.
        var reAdd = src.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
            .Single(m => m.Identifier.ValueText == "ReAddTabElement");
        var missing = reAdd.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "!_itemByModel.TryGetValue(tab, out var item)");
        Assert.IsType<ReturnStatementSyntax>(missing.Statement);
        var readd = reAdd.Call("TabViewControl.TabItems.Add");
        Assert.Equal("item", readd.Arg(0));
        var readdFade = reAdd.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "fade");
        Assert.True(
            readdFade.SpanStart > readd.Span.End
                && readdFade.Statement.DescendantNodes().OfType<InvocationExpressionSyntax>()
                    .Any(c => c.CalleeText() == "FadeInAppearing" && c.Arg(0) == "item"),
            "ReAddTabElement fades the row only under its fade parameter");

        // SnapshotHeldRows classifies what TabItems actually holds from the
        // live tags, so the rebuild's fade excludes rows that stayed put.
        var snapshot = src.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
            .Single(m => m.Identifier.ValueText == "SnapshotHeldRows");
        var loop = snapshot.DescendantNodes().OfType<ForEachStatementSyntax>().Single();
        Assert.Equal("TabViewControl.TabItems", loop.Expression.ToString());
        var chip = snapshot.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "item.Tag is TabGroup chip");
        Assert.Contains(
            chip.Statement.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "held.Add" && c.Arg(0) == "StripRowRef.ForChip(chip)");
        var tab = snapshot.DescendantNodes().OfType<IfStatementSyntax>()
            .Single(i => i.Condition.ToString() == "item.Tag is TabModel tab");
        Assert.Contains(
            tab.Statement.DescendantNodes().OfType<InvocationExpressionSyntax>(),
            c => c.CalleeText() == "held.Add" && c.Arg(0) == "StripRowRef.ForItem(tab)");
    }

    [Fact]
    public void TabHost_keeps_the_retired_events_unwired_in_code_and_markup()
    {
        Assert.Empty(Subscribers("TabDroppedOutside"));
        Assert.False(
            ReadEmbedded("Tabs.TabHost.xaml").Contains("TabDroppedOutside", StringComparison.Ordinal),
            "TabHost.xaml wires TabDroppedOutside; the drag bridge must not grow a detach path.");

        Assert.Empty(Subscribers("TabItemsChanged"));
        var ctor = Host().Root.DescendantNodes().OfType<ConstructorDeclarationSyntax>()
            .Single(c => c.Identifier.ValueText == "TabHost");
        Assert.True(
            ctor.ToString().Contains("TabItemsChanged", StringComparison.Ordinal),
            "the decision to leave TabItemsChanged unwired must stay recorded in the constructor.");
        Assert.False(
            ReadEmbedded("Tabs.TabHost.xaml").Contains("TabItemsChanged", StringComparison.Ordinal),
            "TabHost.xaml wires TabItemsChanged; the code-behind census cannot see a XAML attribute.");
    }

    private static List<string> Subscribers(string eventName)
    {
        var found = new List<string>();
        foreach (var (resource, root) in ShellSource.AllShellSources())
            if (root.DescendantNodes().OfType<AssignmentExpressionSyntax>()
                    .Any(a => a.OperatorToken.IsKind(SyntaxKind.PlusEqualsToken)
                              && a.Left.ToString().EndsWith(eventName, StringComparison.Ordinal)))
                found.Add(resource);
        return found;
    }

    private static string ReadEmbedded(string suffix)
    {
        var asm = System.Reflection.Assembly.GetExecutingAssembly();
        var name = asm.GetManifestResourceNames()
            .Single(n => n.EndsWith(suffix, StringComparison.OrdinalIgnoreCase));
        using var stream = asm.GetManifestResourceStream(name);
        Assert.NotNull(stream);
        using var reader = new System.IO.StreamReader(stream!);
        return reader.ReadToEnd();
    }
}
