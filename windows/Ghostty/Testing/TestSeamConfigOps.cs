#if TESTSEAM
using System;
using System.Collections.Generic;
using System.Text.Json;
using System.Threading.Tasks;

namespace Ghostty.Testing;

/// <summary>
/// The config family: driving the OS colour-scheme transaction, the high
/// contrast palette override and the service's own reload, and reading the
/// live config and applied change log. The change log is armed once and
/// shared by every op in the family.
/// </summary>
internal static class TestSeamConfigOps
{
    internal static void Register(TestSeamOpRegistry registry, MainWindow window)
    {
        var handlers = new Handlers(window);
        registry.Register("config-state", false, handlers.ConfigState);
        registry.Register("high-contrast", false, handlers.HighContrast);
        registry.Register("reload-config", false, handlers.ReloadConfig);
        registry.Register("system-color-scheme", false, handlers.SystemColorScheme);
        registry.Register("window-opacity", false, handlers.WindowOpacity);
    }

    private sealed class Handlers(MainWindow window)
    {
        internal Task<string> SystemColorScheme(TestSeamRequest request)
        {
            // Drive the same scheme transaction the OS event uses; no
            // desktop state is touched. The caller polls config-state
            // for the applied generation.
            ArmConfigChangeLog(window);
            var dark = request.Bool("dark", true);
            var applied = window.TestSeamApplySystemColorScheme(dark);
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteBoolean("applied", applied);
                json.WriteBoolean("pendingDark", window.TestSeamConfig.PendingDark);
                json.WriteBoolean("appliedDark", window.TestSeamConfig.AppliedDark);
                json.WriteNumber(
                    "appliedGeneration", window.TestSeamConfig.AppliedGeneration);
                json.WriteNumber(
                    "schemeAttempts", window.TestSeamConfig.SchemeAttempts);
            }));
        }

        internal Task<string> WindowOpacity(TestSeamRequest request)
        {
            // The opacity commands' own path (AdjustOpacity): 5% steps and
            // its reset to 1.0. No direction reads the live value alone.
            var direction = request.String("direction");
            if (direction is not null)
            {
                int? step = direction switch
                {
                    "up" => 1,
                    "down" => -1,
                    "reset" => 0,
                    _ => null,
                };
                if (step is null)
                    return Task.FromResult(TestSeamResponse.Error(
                        request.Op, "direction must be up, down or reset"));
                window.TestSeamAdjustOpacity(step.Value);
            }
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber(
                    "opacity", Math.Round(window.TestSeamConfig.BackgroundOpacity, 3));
            }));
        }

        internal Task<string> HighContrast(TestSeamRequest request)
        {
            // HighContrastMonitor's own call, without an OS flip: the
            // palette given ("#rrggbb" each), or none with off=true. The
            // answer is the state right after the call, which is before
            // any reload the call scheduled for later has run.
            Ghostty.Core.Accessibility.HighContrastColors? colors = null;
            if (!request.Bool("off", false))
            {
                // Four literal reads in a fixed order, each validated before
                // the next is taken: the argument name is spelled at its own
                // read, so the registry's argument pin sees every one.
                var background = ParseColorRef(request.String("background"));
                if (background is null)
                    return Task.FromResult(TestSeamResponse.Error(
                        request.Op, "'background' must be #rrggbb"));
                var foreground = ParseColorRef(request.String("foreground"));
                if (foreground is null)
                    return Task.FromResult(TestSeamResponse.Error(
                        request.Op, "'foreground' must be #rrggbb"));
                var selectionBackground = ParseColorRef(request.String("selectionBackground"));
                if (selectionBackground is null)
                    return Task.FromResult(TestSeamResponse.Error(
                        request.Op, "'selectionBackground' must be #rrggbb"));
                var selectionForeground = ParseColorRef(request.String("selectionForeground"));
                if (selectionForeground is null)
                    return Task.FromResult(TestSeamResponse.Error(
                        request.Op, "'selectionForeground' must be #rrggbb"));
                colors = new Ghostty.Core.Accessibility.HighContrastColors(
                    background.Value, foreground.Value,
                    selectionBackground.Value, selectionForeground.Value);
            }
            ArmConfigChangeLog(window);
            window.TestSeamConfig.SetHighContrastOverride(colors);
            return Task.FromResult(ConfigStateJson(window, request.Op, applied: null));
        }

        internal Task<string> ReloadConfig(TestSeamRequest request)
        {
            // The service's own Reload, as a reload-config action runs
            // it. Answers whether it applied.
            ArmConfigChangeLog(window);
            var applied = window.TestSeamConfig.Reload();
            return Task.FromResult(ConfigStateJson(window, request.Op, applied));
        }

        internal Task<string> ConfigState(TestSeamRequest request)
        {
            // The live config now, and every applied reload since the
            // log was armed, each as it stood the moment it applied.
            ArmConfigChangeLog(window);
            return Task.FromResult(ConfigStateJson(window, request.Op, applied: null));
        }
    }

    /// <summary>
    /// Every applied reload since the log was armed: the live native
    /// background and the High Contrast background the service reports,
    /// recorded when that reload's ConfigChanged fan-out runs. Reload POSTS
    /// the fan-out to the dispatcher, so an entry is taken a dispatcher turn
    /// after the reload applied. It still precedes anything that reacts to
    /// the change (HighContrastMonitor, which on a desktop with High Contrast
    /// off asks for no palette again, is posted from inside the fan-out), but
    /// an item already queued between the reload and its fan-out can move the
    /// live config first. That errs toward a missed palette, a false red,
    /// never a false green. Because the entry is late, an op's own answer is
    /// the place to read what a reload did synchronously, not this log.
    /// </summary>
    private static readonly List<(uint? Native, uint? HighContrast)> ConfigChanges = new();
    private static bool _configChangeLogArmed;

    private static void ArmConfigChangeLog(MainWindow window)
    {
        if (_configChangeLogArmed) return;
        _configChangeLogArmed = true;
        window.TestSeamConfig.ConfigChanged += config =>
        {
            var service = (Ghostty.Services.ConfigService)config;
            ConfigChanges.Add((service.GetLiveNativeColor("background"), service.HighContrastBackground));
        };
    }

    private static string ConfigStateJson(MainWindow window, string op, bool? applied)
        => TestSeamResponse.Json(json =>
        {
            var config = window.TestSeamConfig;
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            if (applied is { } a) json.WriteBoolean("applied", a);
            TestSeam.WriteHex(json, "nativeBackground", config.GetLiveNativeColor("background"));
            TestSeam.WriteHex(json, "highContrastBackground", config.HighContrastBackground);
            json.WriteBoolean("appliedDark", config.AppliedDark);
            json.WriteBoolean("pendingDark", config.PendingDark);
            json.WriteNumber("appliedGeneration", config.AppliedGeneration);
            json.WriteNumber("schemeAttempts", config.SchemeAttempts);
            json.WriteStartArray("changes");
            foreach (var (native, highContrast) in ConfigChanges)
            {
                json.WriteStartObject();
                TestSeam.WriteHex(json, "nativeBackground", native);
                TestSeam.WriteHex(json, "highContrastBackground", highContrast);
                json.WriteEndObject();
            }
            json.WriteEndArray();
            json.WriteEndObject();
        });

    /// <summary>"#rrggbb" to a Win32 COLORREF (0x00BBGGRR), or null.</summary>
    private static uint? ParseColorRef(string? hex)
    {
        if (hex is not { Length: 7 } || hex[0] != '#') return null;
        if (!uint.TryParse(hex.AsSpan(1), System.Globalization.NumberStyles.HexNumber,
                System.Globalization.CultureInfo.InvariantCulture, out var rgb))
            return null;
        var r = (rgb >> 16) & 0xFF;
        var g = (rgb >> 8) & 0xFF;
        var b = rgb & 0xFF;
        return (b << 16) | (g << 8) | r;
    }
}
#endif
