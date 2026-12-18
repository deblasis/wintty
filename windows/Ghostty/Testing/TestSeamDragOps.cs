#if TESTSEAM
using System;
using System.Threading.Tasks;

namespace Ghostty.Testing;

/// <summary>
/// The drag family: the five gesture commands that drive the vertical
/// strip's real drag engine. Each op resolves to exactly one strip walker
/// and answers with where the row landed and the manager order it left.
/// </summary>
internal static class TestSeamDragOps
{
    internal static void Register(TestSeamOpRegistry registry, MainWindow window)
    {
        var handlers = new Handlers(window);
        registry.Register("drag", false, handlers.Drag);
        registry.Register("drag-paced", false, handlers.DragPaced);
        registry.Register("drag-zone", false, handlers.DragZone);
        registry.Register("drag-header", false, handlers.DragHeader);
        registry.Register("drag-join", false, handlers.DragJoin);
    }

    private sealed class Handlers(MainWindow window)
    {
        internal Task<string> Drag(TestSeamRequest request) =>
            Run(request, strip => strip.TestSeamDragAsync(
                request.Int("from", -1), request.Int("to", -1)));

        internal Task<string> DragPaced(TestSeamRequest request) =>
            // The paced walk films: fine steps on a wall clock so a capture
            // harness has frames between the moves.
            Run(request, strip => strip.TestSeamDragPacedAsync(
                request.Int("from", -1), request.Int("to", -1),
                request.Int("tickMs", 45)));

        internal Task<string> DragZone(TestSeamRequest request) =>
            // Both halves of the release-classified pin contract.
            Run(request, strip => strip.TestSeamDragZoneAsync(
                request.Int("from", -1), request.String("release") == "in"));

        internal Task<string> DragHeader(TestSeamRequest request) =>
            // The drop on a group header; the product's own drop grammar
            // decides what the landing means.
            Run(request, strip => strip.TestSeamDragToHeaderAsync(
                request.Int("from", -1), request.String("group") ?? ""));

        internal Task<string> DragJoin(TestSeamRequest request) =>
            // Both outcomes of the hold-with-a-ring join: hold fills the
            // ring and the release groups the pair, hold=false is the
            // quick release that still sorts. The dwell's clock is the
            // seam's for the length of the gesture, so neither outcome is
            // a race.
            Run(request, strip => strip.TestSeamDragJoinAsync(
                request.Int("from", -1), request.Int("to", -1),
                request.Bool("hold", true)));

        private async Task<string> Run(
            TestSeamRequest request,
            Func<Tabs.VerticalTabStrip, Task<TestSeamDragOutcome>> gesture)
        {
            if (window.TestSeamVerticalStrip is not { } strip)
            {
                return TestSeamResponse.Error(
                    request.Op, "the vertical strip is not the active host");
            }
            return DragJson(request.Op, await gesture(strip));
        }
    }

    /// <summary>
    /// The one drag response: every gesture command answers with where the
    /// row landed and the manager order it left, plus the gesture-clock
    /// timestamps when the walker recorded them (the paced drag's commit
    /// and release, for a filming driver to align frames against).
    /// </summary>
    private static string DragJson(string op, TestSeamDragOutcome outcome)
        => TestSeamResponse.Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", outcome.Ok);
            json.WriteString("op", op);
            if (outcome.Error is { } error) json.WriteString("error", error);
            json.WriteNumber("landed", outcome.Landed);
            json.WriteBoolean("pinned", outcome.Pinned);
            // The join gesture's own two fields, absent from the response for
            // every other drag op: nullable rather than defaulted, so a driver
            // cannot read "not armed, no group" off a gesture that was never
            // asked the question.
            if (outcome.Armed is { } armed) json.WriteBoolean("armed", armed);
            if (outcome.Group is { } group) json.WriteString("group", group);
            if (outcome.CommitMs >= 0) json.WriteNumber("commitMs", outcome.CommitMs);
            if (outcome.ReleaseMs >= 0) json.WriteNumber("releaseMs", outcome.ReleaseMs);
            json.WriteStartArray("order");
            foreach (var title in outcome.Order)
                json.WriteStringValue(title);
            json.WriteEndArray();
            json.WriteEndObject();
        });
}
#endif
