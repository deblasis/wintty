#if TESTSEAM
using System.Threading.Tasks;

namespace Ghostty.Testing;

/// <summary>
/// The profile family: enumeration of the resolved visible registry and
/// opening one named profile in a new tab through the window's own funnel.
/// </summary>
internal static class TestSeamProfileOps
{
    internal static void Register(TestSeamOpRegistry registry, MainWindow window)
    {
        registry.Register("profiles", false, request =>
            Task.FromResult(Profiles(request)));
        registry.Register("open-profile", false, request =>
            OpenProfileAsync(window, request));
    }

    private static string Profiles(TestSeamRequest request)
    {
        var registry = App.ProfileRegistry;
        if (registry is null) return TestSeamResponse.Error(request.Op, "no profile registry");
        var profiles = registry.Profiles;
        return TestSeamResponse.Ok(request.Op, json =>
        {
            json.WriteNumber("count", profiles.Count);
            if (registry.DefaultProfileId is { } def) json.WriteString("default", def);
            else json.WriteNull("default");
            json.WriteStartArray("profiles");
            foreach (var profile in profiles)
            {
                json.WriteStartObject();
                json.WriteString("id", profile.Id);
                json.WriteString("name", profile.Name);
                json.WriteString("command", profile.Command);
                json.WriteBoolean("default", profile.IsDefault);
                json.WriteBoolean("restartsOnExit", profile.RestartOnExit);
                json.WriteEndObject();
            }
            json.WriteEndArray();
        });
    }

    private static async Task<string> OpenProfileAsync(
        MainWindow window, TestSeamRequest request)
    {
        var id = request.String("id");
        if (string.IsNullOrEmpty(id)) return TestSeamResponse.Error(request.Op, "id is required");
        // OpenProfile falls back to the default profile for an id it cannot
        // resolve; a driver asking for a named profile must hear that it is
        // not there rather than get a different one.
        if (App.ProfileRegistry?.Resolve(id) is null)
            return TestSeamResponse.Error(request.Op, $"no profile '{id}'");
        var manager = window.TabManager;
        window.OpenProfile(id, Ghostty.Core.Profiles.ProfileLaunchTarget.NewTab);
        await TestSeam.WaitForLowPriorityAsync(window.DispatcherQueue);
        return TestSeam.OkWithState(window, manager, request.Op);
    }
}
#endif
