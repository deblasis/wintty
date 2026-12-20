using System.Linq;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Xunit;

namespace Ghostty.Tests.Wiring;

/// <summary>
/// After a nudge, the layout grid a pane records must be the panel's real
/// grid and never the program's requested one. ResizeSurfaceWindow reads
/// that record (LayoutGridMetrics) to decide the next resize request, so a
/// record left at the request's grid mis-sizes the decision that follows.
///
/// The record is written in exactly one place: PushSurfaceSize, from the
/// grid it reads back after its own push. The nudge pushes two sizes in a
/// row, the requested one and then the panel's, so the record follows
/// whichever push comes LAST. Routing the restore through PushSurfaceSize
/// makes that last push the one that records, and the requested size can no
/// longer be what is left behind. A second direct push here, ahead of the
/// PushSurfaceSize call or in place of it, leaves the record stale instead.
///
/// Not observable without a live window, which is why it is pinned on the
/// syntax here.
/// </summary>
public sealed class SurfaceResizeRecordWiringTests
{
    private const string TerminalFile = "Controls.TerminalControl.xaml.cs";

    private static MethodDeclarationSyntax Nudge() =>
        ShellSource.Load(TerminalFile).Method("NudgeSurfaceResize", 2);

    private static MethodDeclarationSyntax PushSurfaceSize() =>
        ShellSource.Load(TerminalFile).Method("PushSurfaceSize");

    /// <summary>
    /// Whether the statement is a bare call to PushSurfaceSize, read off the
    /// parsed shape rather than off its text: a statement spells its own
    /// semicolon, and a comparison that forgot that fails on correct code.
    /// </summary>
    private static bool IsBarePushSurfaceSize(StatementSyntax statement) =>
        statement is ExpressionStatementSyntax { Expression: InvocationExpressionSyntax call }
        && call.CalleeText() == "PushSurfaceSize";

    /// <summary>
    /// The one write of the record, and the method that holds it. Stated
    /// first so the facts below rest on a single, named writer.
    /// </summary>
    [Fact]
    public void TheLayoutGridIsWrittenOnlyByPushSurfaceSize()
    {
        var terminal = ShellSource.Load(TerminalFile);

        var writers = terminal.Root
            .DescendantNodes()
            .OfType<AssignmentExpressionSyntax>()
            .Where(a => a.Left.ToString() == "_layoutGrid")
            .Select(a => a.Ancestors()
                .OfType<MethodDeclarationSyntax>().First().Identifier.ValueText)
            .ToList();

        Assert.Equal(new[] { "PushSurfaceSize" }, writers);
    }

    /// <summary>
    /// The nudge's last statement is the push that records. The requested
    /// size is pushed first and then overwritten, so the record is the
    /// panel's.
    /// </summary>
    [Fact]
    public void ANudgeEndsOnThePushThatRecordsTheGrid()
    {
        var body = Nudge().Body!.Statements;

        Assert.NotEmpty(body);
        Assert.True(IsBarePushSurfaceSize(body.Last()),
            "NudgeSurfaceResize must end on a call to PushSurfaceSize: the requested size is "
            + "pushed first and then overwritten, so the record follows whichever push is last");
    }

    /// <summary>
    /// The nudge makes exactly one push of its own. Two direct pushes leave
    /// the second unrecorded, which is the stale shape this pins out.
    /// </summary>
    [Fact]
    public void ANudgeMakesOneDirectSizePush()
    {
        var body = Nudge().Body!;
        var direct = body.Calls("NativeMethods.SurfaceSetSize");

        Assert.Single(direct);
        Assert.True(IsBarePushSurfaceSize(body.Statements.Last()),
            "with one direct push, the restore must be the PushSurfaceSize call that records it");
    }

    /// <summary>
    /// The recorder reads the grid back after its push and records that
    /// read, so what it leaves behind is the size it pushed, not one it was
    /// handed.
    /// </summary>
    [Fact]
    public void PushSurfaceSizeRecordsTheGridItPushed()
    {
        var push = PushSurfaceSize();
        var statements = push.Body!.Statements;

        var pushedAt = statements.ToList().FindIndex(
            s => s.ToString().Contains("NativeMethods.SurfaceSetSize"));
        var readAt = statements.ToList().FindIndex(
            s => s.ToString().Contains("NativeMethods.SurfaceSize("));
        var recordedAt = statements.ToList().FindIndex(
            s => s.ToString().Contains("_layoutGrid ="));

        Assert.True(pushedAt >= 0, "PushSurfaceSize must push a size");
        Assert.True(readAt > pushedAt,
            "PushSurfaceSize must read the grid back after its push, not before it");
        Assert.True(recordedAt > readAt,
            "PushSurfaceSize must record the grid it read back, not one from before the read");
    }
}
