using System.Linq;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Wiring;

/// <summary>
/// A transient notice must actually leave on its own, and Enter or Space
/// must dismiss a focused one; both live in AddBar, the only place a bar is
/// born.
/// </summary>
public sealed class NotificationHostWiringTests
{
    private static ShellSource Host() => ShellSource.Load("Controls.Notifications.NotificationHost.xaml.cs");

    /// <summary>
    /// WinUI folds a StackPanel's own Margin into its DesiredSize even with
    /// zero children, so leaving the host Visible while empty would keep the
    /// Auto dock row -- and the host's own opaque background -- permanently
    /// open (fix round 1, finding 1). Starting Collapsed is what makes "no
    /// notices" actually mean zero height.
    /// </summary>
    [Fact]
    public void Constructor_StartsCollapsed()
    {
        var ctor = Host().Root.DescendantNodes().OfType<ConstructorDeclarationSyntax>()
            .Single(c => c.Identifier.ValueText == "NotificationHost");
        var setsCollapsed = ctor.Body!.Statements
            .OfType<ExpressionStatementSyntax>()
            .Any(s => s.Expression is AssignmentExpressionSyntax
            {
                Left: IdentifierNameSyntax { Identifier.ValueText: "Visibility" },
            } assignment && assignment.Right.ToString() == "Visibility.Collapsed");
        Assert.True(
            setsCollapsed,
            "the constructor must start the host Collapsed, or an empty StackPanel's own Margin "
            + "keeps the Auto dock row permanently open");
    }

    /// <summary>
    /// Every path that changes <see cref="_bars"/> -- adding a notice,
    /// removing one, and the two bulk-clear paths -- has to agree on the
    /// same collapse-when-empty decision, found by shape (a method that sets
    /// Visibility from _bars.Count) rather than by a hardcoded name, so this
    /// does not just re-assert one method's name back at it.
    /// </summary>
    [Fact]
    public void VisibilityTracksWhetherAnyBarIsActive()
    {
        var src = Host();

        // Not restricted to block-bodied methods, and not matched on the
        // assignment's right-hand side: the updater computes the next value
        // into a local first (so it can compare against the current one and
        // announce a real flip), which leaves the assignment reading
        // `Visibility = next`. Match the method that both assigns Visibility
        // and consults _bars.Count.
        var updater = src.Root.DescendantNodes().OfType<MethodDeclarationSyntax>()
            .Where(m => m.DescendantNodes().OfType<AssignmentExpressionSyntax>()
                    .Any(a => a.Left is IdentifierNameSyntax { Identifier.ValueText: "Visibility" })
                && m.ToString().Contains("_bars.Count"))
            .ToList();
        Assert.True(
            updater.Count == 1,
            $"expected exactly one method that sets Visibility from _bars.Count, found {updater.Count}");
        var helperName = updater[0].Identifier.ValueText;

        foreach (var caller in new[] { "AddBar", "RemoveBar", "OnUnloaded", "OnActiveChanged" })
        {
            var calls = src.Method(caller).Body!.DescendantNodes()
                .OfType<InvocationExpressionSyntax>()
                .Select(i => i.Expression.ToString());
            Assert.Contains(
                calls,
                c => c == helperName);
        }

        // The flip is announced at the source, before the layout pass it
        // causes. It cannot be carried by the host's own SizeChanged: a
        // collapsed element is skipped by Measure and Arrange, so the
        // leaving transition raises no size event at all, and the arriving
        // one arranges the terminal first. Losing this puts the cols x rows
        // pill back on exactly the transitions the dock is meant to be
        // quiet through, which no rendering test in this repo would catch.
        // CalleeText, not Expression: a null-conditional call parses with the
        // receiver hoisted out, so the invocation's own expression reads as
        // ".Invoke" and a match on it finds nothing.
        var body = updater[0].Body!;
        Assert.Single(body.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Where(i => i.CalleeText() == "DockOccupancyChanged?.Invoke"));

        // Only on a real change: announcing every call would stamp a layout
        // switch on notices that come and go while the dock stays visible,
        // which the window's SizeChanged handler already covers.
        Assert.Contains(
            body.DescendantNodes().OfType<IfStatementSyntax>(),
            s => s.Condition.ToString().Contains("Visibility ==")
                 && s.Statement.ToString().Contains("return"));
    }

    [Fact]
    public void TheWindowWiresOccupancyToTheLayoutSwitchStamp_AndDropsItOnTeardown()
    {
        var window = ShellSource.Load("MainWindow.xaml.cs");

        var assignments = window.Root.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Where(a => a.Left.ToString() == "NotificationHost.DockOccupancyChanged")
            .ToList();

        // One wire-up and one teardown. The hook is invoked from
        // UpdateVisibility, which a late auto-dismiss timer can still reach
        // while the tree is coming down, so leaving it attached calls back
        // into a window that is already disposing.
        Assert.Equal(2, assignments.Count);
        Assert.Contains(assignments, a => a.Right.ToString() == "NoteLayoutSwitchToSurfaces");
        Assert.Contains(assignments, a => a.Right.ToString() == "null");
    }

    /// <summary>
    /// Tightened from a substring census (fix round 1, finding 7): the old
    /// version accepted "AutoDismissAfter" and "CreateTimer" appearing
    /// anywhere in AddBar's text, which a timer that is created and stored
    /// but never started would still satisfy. This pins the actual call:
    /// the local the AutoDismissAfter branch creates via CreateTimer() must
    /// itself be the receiver of a .Start() in that same branch.
    /// </summary>
    [Fact]
    public void AddBar_ArmsAndStartsTheAutoDismissTimer_WhenTheNoticeAsksForOne()
    {
        var body = Host().Method("AddBar").Body!;
        var guard = body.Statements.OfType<IfStatementSyntax>()
            .Where(i => i.Condition.ToString().Contains("AutoDismissAfter"))
            .ToList();
        Assert.True(
            guard.Count == 1,
            $"expected exactly one AutoDismissAfter guard in AddBar, found {guard.Count}");
        var block = Assert.IsType<BlockSyntax>(guard[0].Statement);

        var timerVar = block.Statements
            .OfType<LocalDeclarationStatementSyntax>()
            .SelectMany(d => d.Declaration.Variables)
            .FirstOrDefault(v => v.Initializer?.Value is InvocationExpressionSyntax inv
                && inv.Expression.ToString().EndsWith("CreateTimer"));
        Assert.True(
            timerVar is not null,
            "expected AddBar's AutoDismissAfter branch to create a timer via CreateTimer()");

        var started = block.Statements
            .OfType<ExpressionStatementSyntax>()
            .Any(s => s.Expression is InvocationExpressionSyntax inv
                && inv.Expression.ToString() == timerVar!.Identifier.ValueText + ".Start");
        Assert.True(
            started,
            "the timer AddBar creates for AutoDismissAfter must actually be started: a bare "
            + "Contains(\"CreateTimer\") check would still pass an armed-but-never-started timer, "
            + "and a transient notice that never starts its timer never dismisses itself");
    }

    /// <summary>
    /// Tightened from a substring census (fix round 1, finding 7): the old
    /// version accepted "VirtualKey.Enter", "VirtualKey.Space" and
    /// "FocusOnShow" appearing anywhere in AddBar's text, which a handler
    /// that sets e.Handled and does nothing else would still satisfy. This
    /// pins that the Enter-or-Space branch inside the FocusOnShow guard's
    /// KeyDown handler actually calls Dismiss.
    /// </summary>
    [Fact]
    public void AddBar_EnterOrSpace_ActuallyDismissesTheFocusedNotice()
    {
        var body = Host().Method("AddBar").Body!;
        var guard = body.Statements.OfType<IfStatementSyntax>()
            .Where(i => i.Condition.ToString().Contains("FocusOnShow"))
            .ToList();
        Assert.True(
            guard.Count == 1,
            $"expected exactly one FocusOnShow guard in AddBar, found {guard.Count}");

        var keyDownHandlers = guard[0].DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Where(a => a.IsKind(SyntaxKind.AddAssignmentExpression) && a.Left.ToString().EndsWith("KeyDown"))
            .Select(a => a.Right)
            .ToList();
        Assert.True(
            keyDownHandlers.Count == 1,
            $"expected exactly one KeyDown += inside the FocusOnShow branch, found {keyDownHandlers.Count}");

        var keyGuard = keyDownHandlers[0].DescendantNodes().OfType<IfStatementSyntax>()
            .Where(i => i.Condition.ToString().Contains("VirtualKey.Enter")
                && i.Condition.ToString().Contains("VirtualKey.Space"))
            .ToList();
        Assert.True(keyGuard.Count == 1, "expected one Enter-or-Space guard inside the KeyDown handler");

        // Directly, or through DismissFromKey, which raises the
        // consumed-close signal for the key and then dismisses.
        static bool CallsDismiss(SyntaxNode scope) => scope.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Any(i => i.Expression.ToString().EndsWith(".Dismiss"));
        var viaAct = keyGuard[0].DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Any(i => i.Expression.ToString() == "DismissFromKey");
        var dismisses = CallsDismiss(keyGuard[0])
            || (viaAct && CallsDismiss(Host().Method("DismissFromKey")));
        Assert.True(
            dismisses,
            "the Enter/Space branch must actually call Dismiss on the notice: a handler that only "
            + "sets e.Handled = true would still contain every token this fact used to look for");
    }

    /// <summary>
    /// A click on an action must leave the keyboard where it was. Most
    /// actions dismiss the notice, so a button that took focus on the press
    /// leaves the tree still holding it, and the next keystrokes go nowhere
    /// (#1533). The tab rows' close button refuses focus the same way (see
    /// StripCloseFocusWiringTests) and also leaves the tab order. An action
    /// must not: WinUI cannot focus a control that is not a tab stop, and on
    /// a bar that takes the keyboard (FocusOnShow) Enter and Space dismiss
    /// the notice, so only Tab leads to an action.
    /// </summary>
    [Fact]
    public void ActionButtons_RefuseFocusFromAClick_AndStayInTheTabOrder()
    {
        var host = Host();

        // Every button this host builds, not only MakeButton's: a second
        // construction site would be a button without the switch.
        var built = host.Root.DescendantNodes().OfType<ObjectCreationExpressionSyntax>()
            .Where(o => o.Type.ToString() == "Button")
            .Select(o => o.FirstAncestorOrSelf<MethodDeclarationSyntax>()?.Identifier.ValueText)
            .ToList();
        Assert.True(
            built.Count == 1 && built[0] == "MakeButton",
            "MakeButton must be the one place this host builds a Button; found "
            + $"[{string.Join(", ", built)}]");

        var make = host.Method("MakeButton");
        var onClick = SetTo(make, "AllowFocusOnInteraction");
        Assert.True(
            onClick.Count == 1 && onClick[0] == "false",
            "an action button must set AllowFocusOnInteraction = false, or a click moves the "
            + "keyboard onto a button its own action is about to remove; found "
            + $"[{string.Join(", ", onClick)}]");

        var tabStop = SetTo(make, "IsTabStop");
        Assert.True(
            tabStop.All(value => value == "true"),
            "an action button must stay a tab stop, or the keyboard cannot reach the action at "
            + $"all; found [{string.Join(", ", tabStop)}]");
    }

    /// <summary>
    /// Every value <paramref name="method"/> assigns to
    /// <paramref name="property"/>, in an object initializer or by a
    /// statement.
    /// </summary>
    private static List<string> SetTo(MethodDeclarationSyntax method, string property) =>
        method.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Where(a => a.Left.ToString() == property
                || a.Left.ToString().EndsWith("." + property, StringComparison.Ordinal))
            .Select(a => a.Right.ToString())
            .ToList();

    /// <summary>
    /// Every window shows the same notice, so one can leave a window the
    /// user is not in. Focus() activates the window it is called in, so a
    /// hand-back there has to wait until the user is back, or a notice
    /// timing out takes the keyboard from the window being typed in.
    /// </summary>
    [Fact]
    public void ABackgroundWindow_WaitsForTheUserBeforeItTakesFocusBack()
    {
        var window = ShellSource.Load("MainWindow.xaml.cs");
        var wired = window.Root.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Where(a => a.Left.ToString() == "NotificationHost.FocusReturn")
            .Select(a => a.Right.ToString())
            .ToList();
        Assert.True(
            wired.SequenceEqual(new[] { "ReturnFocusFromNotice", "null" }),
            "the notice host's hand-back must go through ReturnFocusFromNotice, and be dropped on "
            + $"teardown; found [{string.Join(", ", wired)}]");

        var handBack = window.Method("ReturnFocusFromNotice");
        var onReturn = Assert.Single(
            handBack.DescendantNodes().OfType<LocalFunctionStatementSyntax>(),
            f => f.Identifier.ValueText == "OnReturn");
        var calls = handBack.Calls("FocusActiveLeaf");
        Assert.True(calls.Count == 2, $"expected one hand-back now and one later, found {calls.Count}");

        // Now, behind the question whether this window is the active one. A
        // local standing for either side is read as the value it was given.
        string Value(ExpressionSyntax side) =>
            (handBack.DescendantNodes().OfType<VariableDeclaratorSyntax>()
                .FirstOrDefault(v => v.Identifier.ValueText == side.ToString())?.Initializer?.Value
                ?? side).ToString();
        var now = Assert.Single(calls, c => !c.Ancestors().Contains(onReturn));
        var gate = now.Ancestors().OfType<IfStatementSyntax>().FirstOrDefault();
        Assert.True(
            gate?.Condition is BinaryExpressionSyntax same
            && same.IsKind(SyntaxKind.EqualsExpression)
            && new[] { Value(same.Left), Value(same.Right) }.Order(StringComparer.Ordinal).SequenceEqual(new[]
            {
                "PInvoke.GetActiveWindow()",
                "new HWND(WindowNative.GetWindowHandle(this))",
            })
            && gate.Statement.DescendantNodes().OfType<ReturnStatementSyntax>().Any(),
            $"only the active window may take focus at once; found the gate '{gate?.Condition}'");

        // Otherwise once, on the next activation. Going to the background is
        // an Activated event too, and must not spend it.
        static bool Is(AssignmentExpressionSyntax a, SyntaxKind kind) =>
            a.IsKind(kind) && a.Left.ToString() == "Activated" && a.Right.ToString() == "OnReturn";
        var subscribes = handBack.DescendantNodes().OfType<AssignmentExpressionSyntax>()
            .Count(a => Is(a, SyntaxKind.AddAssignmentExpression));
        Assert.True(subscribes == 1, "a background window must wait for its next activation");
        var body = onReturn.Body!.Statements;
        Assert.True(
            body[0] is IfStatementSyntax { Statement: ReturnStatementSyntax } guard
            && guard.Condition.ToString()
                == "args.WindowActivationState == WindowActivationState.Deactivated",
            $"a Deactivated event must not count as the user coming back; found '{body[0]}'");
        Assert.True(
            onReturn.DescendantNodes().OfType<AssignmentExpressionSyntax>()
                .Count(a => Is(a, SyntaxKind.SubtractAssignmentExpression)) == 1,
            "the wait must end with the first activation");

        // And then only if nothing has moved focus since, asked a turn
        // later so the click that brought the user back is counted. A click
        // on the very button focus was left on moves nothing, so that button
        // must not be down either.
        var later = Assert.Single(calls, c => c.Ancestors().Contains(onReturn));
        var unmoved = later.Ancestors().OfType<IfStatementSyntax>().FirstOrDefault();
        Assert.True(
            unmoved?.Condition.ToString()
                == "ReferenceEquals(FocusedElement(), left) && left is not ButtonBase { IsPressed: true }"
            && unmoved.Ancestors().OfType<InvocationExpressionSyntax>()
                .Any(i => i.CalleeText() == "DispatcherQueue.TryEnqueue"),
            "a returning user's own click must keep the focus it took; found the condition "
            + $"'{unmoved?.Condition}'");
    }

    /// <summary>
    /// The hand-back is owed exactly when the bar holds focus as it leaves.
    /// An unconditional one steals focus on every dismissal, including a
    /// notice the user never focused or has since moved off. One that also
    /// asks for notice.FocusOnShow leaves the keyboard outside every pane
    /// when a notice that arrived on its own was focused later, by a click
    /// on its close button or by Tab (#1533).
    /// </summary>
    [Fact]
    public void RemoveBar_StopsTheTimer_AndReturnsFocusOnlyWhenTheBarStillHasIt()
    {
        var body = Host().Method("RemoveBar").Body!;
        var removeIf = body.Statements.OfType<IfStatementSyntax>()
            .Where(i => i.Condition.ToString().Contains("_bars.Remove"))
            .ToList();
        Assert.True(
            removeIf.Count == 1,
            $"expected exactly one `_bars.Remove` guard in RemoveBar, found {removeIf.Count}");
        var block = Assert.IsType<BlockSyntax>(removeIf[0].Statement);

        var stopped = block.DescendantNodes().OfType<InvocationExpressionSyntax>()
            .Any(i => i.Expression.ToString().EndsWith(".Stop"));
        Assert.True(stopped, "RemoveBar must stop the notice's timer, if it had one");

        // The decision that gates FocusReturn, whatever it is named. The
        // whole initializer is the question, so a second condition cannot
        // ride along with it.
        var decision = block.Statements.OfType<LocalDeclarationStatementSyntax>()
            .SelectMany(d => d.Declaration.Variables)
            .Where(v => v.Initializer?.Value.ToString() == "BarHasFocus(bar)")
            .ToList();
        Assert.True(
            decision.Count == 1,
            $"expected exactly one local in RemoveBar holding BarHasFocus(bar), found {decision.Count}");

        // Asked before the bar closes or leaves the tree. IsOpen = false
        // collapses the bar's content, which moves focus off an action or
        // the close button at once: a read after it reports no focus for
        // exactly the bars this hand-back is for.
        var leaving = block.DescendantNodes()
            .Where(n => n is AssignmentExpressionSyntax a && a.Left.ToString() == "bar.IsOpen"
                || n is InvocationExpressionSyntax i && i.Expression.ToString() == "Stack.Children.Remove")
            .ToList();
        Assert.True(
            leaving.Count == 2,
            "expected RemoveBar to close the bar once and remove it once, found "
            + $"[{string.Join(", ", leaving)}]");
        Assert.All(leaving, step => Assert.True(
            decision[0].SpanStart < step.SpanStart,
            $"BarHasFocus must be read before `{step}`, which takes focus out of the bar"));

        // FocusReturn?.Invoke() is a conditional-access expression: the
        // receiver ("FocusReturn") belongs to the ConditionalAccessExpression,
        // not to the nested InvocationExpression (whose own Expression is
        // just the bound ".Invoke"), so the receiver has to be matched at
        // that outer node.
        var focusCall = block.Statements.OfType<IfStatementSyntax>()
            .Where(i => i.DescendantNodes().OfType<ConditionalAccessExpressionSyntax>()
                .Any(c => c.Expression.ToString() == "FocusReturn"
                    && c.WhenNotNull is InvocationExpressionSyntax invoke
                    && invoke.Expression.ToString() == ".Invoke"))
            .ToList();
        Assert.True(
            focusCall.Count == 1,
            "expected exactly one `if (...) FocusReturn?.Invoke();` in RemoveBar");
        Assert.True(
            focusCall[0].Condition.ToString() == decision[0].Identifier.ValueText,
            "focus must return whenever the bar held it, whatever the notice's FocusOnShow: "
            + $"expected the condition '{decision[0].Identifier.ValueText}', found "
            + $"'{focusCall[0].Condition}'");

        // And only once the bar is gone. A background window notes where
        // focus went and hands it back when the user finds it still there;
        // asked any earlier it would note a button that is about to go.
        Assert.All(leaving, step => Assert.True(
            focusCall[0].SpanStart > step.SpanStart,
            $"FocusReturn must come after `{step}`, or a background window never hands focus back"));
    }
}
