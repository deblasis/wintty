#if TESTSEAM
using System.Threading.Tasks;

namespace Ghostty.Testing;

/// <summary>
/// The window family: the focus and routed-key-down probe. It reads only,
/// and answers through the shared focus response so the numbers stay the
/// ones the focus and chord ops report.
/// </summary>
internal static class TestSeamWindowOps
{
    internal static void Register(TestSeamOpRegistry registry, MainWindow window)
    {
        registry.Register("probe", false, request => Probe(window, request));
    }

    private static Task<string> Probe(MainWindow window, TestSeamRequest request)
        // Reads only: where focus sits and how many KeyDown events
        // the window content has seen. The one op that answers
        // "did the framework deliver that key?" for a press this
        // seam did not itself make.
        => Task.FromResult(TestSeam.OkWithFocus(
            window, window.TabManager, request.Op,
            window.TestSeamFocusLocation, null));
}
#endif
