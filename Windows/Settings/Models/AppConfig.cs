using System.Globalization;
using System.Text;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Ledge.Settings.Models;

public sealed class AppConfig
{
    public const uint DefaultModifiers = 0x0001u | 0x0002u; // MOD_ALT | MOD_CONTROL

    private static readonly HashSet<string> AnimationStyles =
    [
        "classic", "linear", "easeIn", "easeOut", "systemDefault",
        "smoothSpring", "snappy", "notchDrop"
    ];

    private static readonly HashSet<string> Languages = ["system", "zh-Hans", "en"];
    private static readonly HashSet<string> UpdateCheckFrequencies = ["never", "everyLaunch", "weekly"];
    private static readonly Regex HexColor = new("^#[0-9A-Fa-f]{6}$", RegexOptions.CultureInvariant);

    [JsonPropertyName("hoverDelayMs")]
    public int HoverDelayMs { get; set; } = 150;

    [JsonPropertyName("hoverToleranceX")]
    public double HoverToleranceX { get; set; } = 12.0;

    [JsonPropertyName("hoverToleranceY")]
    public double HoverToleranceY { get; set; } = 12.0;

    [JsonPropertyName("collapseDwellMs")]
    public int CollapseDwellMs { get; set; } = 220;

    [JsonPropertyName("slideDurationMs")]
    public int SlideDurationMs { get; set; } = 220;

    [JsonPropertyName("animationStyle")]
    public string AnimationStyle { get; set; } = "classic";

    [JsonPropertyName("indicatorShowTab")]
    public bool IndicatorShowTab { get; set; } = true;

    [JsonPropertyName("indicatorOpacity")]
    public double IndicatorOpacity { get; set; } = 1.0;

    [JsonPropertyName("indicatorIconSize")]
    public double IndicatorIconSize { get; set; } = 32.0;

    // Legacy compatibility field; native still accepts and emits it, but the
    // default indicator no longer renders a rail.
    [JsonPropertyName("indicatorRailWidth")]
    public double IndicatorRailWidth { get; set; } = 3.0;

    [JsonPropertyName("indicatorUsesCustomColor")]
    public bool IndicatorUsesCustomColor { get; set; }

    [JsonPropertyName("pinnedWindowOutline")]
    public bool PinnedWindowOutline { get; set; }

    [JsonPropertyName("indicatorCustomColor")]
    public string IndicatorCustomColor { get; set; } = "#0A84FF";

    [JsonPropertyName("revealHotkeyEnabled")]
    public bool RevealHotkeyEnabled { get; set; } = true;

    [JsonPropertyName("revealHotkeyModifiers")]
    public uint RevealHotkeyModifiers { get; set; } = DefaultModifiers;

    [JsonPropertyName("revealHotkeyVirtualKey")]
    public uint RevealHotkeyVirtualKey { get; set; } = 0x53; // S

    [JsonPropertyName("stowHotkeyEnabled")]
    public bool StowHotkeyEnabled { get; set; } = true;

    [JsonPropertyName("stowHotkeyModifiers")]
    public uint StowHotkeyModifiers { get; set; } = DefaultModifiers;

    [JsonPropertyName("stowHotkeyVirtualKey")]
    public uint StowHotkeyVirtualKey { get; set; } = 0xDC; // VK_OEM_5

    [JsonPropertyName("launchAtLogin")]
    public bool LaunchAtLogin { get; set; }

    [JsonPropertyName("language")]
    public string Language { get; set; } = "system";

    [JsonPropertyName("updateCheckFrequency")]
    public string UpdateCheckFrequency { get; set; } = "weekly";

    [JsonPropertyName("managedProcessPaths")]
    public List<string> ManagedProcessPaths { get; set; } = [];

    [JsonPropertyName("applicationIndicatorColors")]
    public Dictionary<string, string> ApplicationIndicatorColors { get; set; } = new(StringComparer.OrdinalIgnoreCase);

    // Mirror of the native `knownApp=` records: applications Ledge has
    // explicitly stowed at least once. Native owns this list. The companion
    // reads it so the Applications page can offer a per-application colour for
    // an app that was never opted into automatic takeover, and deliberately
    // never writes it back (see ToNativeKeyValue), so an older companion
    // cannot erase it.
    [JsonPropertyName("knownAppPaths")]
    public List<string> KnownAppPaths { get; set; } = [];

    // Mirrors kMaxKnownAppPaths in Native/AppConfig.cpp.
    public const int MaxKnownAppPaths = 50;

    public AppConfig NormalizeCopy()
    {
        var copy = Copy();
        copy.HoverDelayMs = Math.Clamp(copy.HoverDelayMs, 0, 800);
        copy.HoverToleranceX = Math.Clamp(copy.HoverToleranceX, 0.0, 100.0);
        copy.HoverToleranceY = Math.Clamp(copy.HoverToleranceY, 0.0, 100.0);
        copy.CollapseDwellMs = Math.Clamp(copy.CollapseDwellMs, 0, 1000);
        copy.SlideDurationMs = Math.Clamp(copy.SlideDurationMs, 0, 500);
        copy.AnimationStyle = copy.AnimationStyle is not null && AnimationStyles.Contains(copy.AnimationStyle)
            ? copy.AnimationStyle
            : "classic";
        copy.IndicatorOpacity = Math.Clamp(copy.IndicatorOpacity, 0.2, 1.0);
        copy.IndicatorIconSize = Math.Clamp(copy.IndicatorIconSize, 24.0, 64.0);
        copy.IndicatorRailWidth = Math.Clamp(copy.IndicatorRailWidth, 1.0, 12.0);
        copy.IndicatorCustomColor = copy.IndicatorCustomColor is not null && HexColor.IsMatch(copy.IndicatorCustomColor)
            ? copy.IndicatorCustomColor.ToUpperInvariant()
            : "#0A84FF";
        copy.Language = copy.Language is not null && Languages.Contains(copy.Language) ? copy.Language : "system";
        copy.UpdateCheckFrequency = copy.UpdateCheckFrequency is not null &&
            UpdateCheckFrequencies.Contains(copy.UpdateCheckFrequency) ? copy.UpdateCheckFrequency : "weekly";
        copy.ManagedProcessPaths = NormalizeManagedProcessPaths(copy.ManagedProcessPaths);
        copy.KnownAppPaths = NormalizeKnownAppPaths(copy.KnownAppPaths);
        copy.ApplicationIndicatorColors = new(StringComparer.OrdinalIgnoreCase);
        foreach (var (path, color) in ApplicationIndicatorColors ?? [])
        {
            if (TryNormalizeApplicationIndicatorColor(path, color, out var executable, out var hex))
                copy.ApplicationIndicatorColors[executable] = hex;
        }
        if (copy.RevealHotkeyModifiers == 0 || copy.RevealHotkeyVirtualKey == 0)
        {
            copy.RevealHotkeyModifiers = DefaultModifiers;
            copy.RevealHotkeyVirtualKey = 0x53;
        }
        if (copy.StowHotkeyModifiers == 0 || copy.StowHotkeyVirtualKey == 0)
        {
            copy.StowHotkeyModifiers = DefaultModifiers;
            copy.StowHotkeyVirtualKey = 0xDC;
        }
        return copy;
    }

    public IReadOnlyList<string> Validate()
    {
        var errors = new List<string>();
        if (IndicatorCustomColor is null || !HexColor.IsMatch(IndicatorCustomColor))
        {
            errors.Add(Strings.Get("CustomColorsMustUseRRGGBBFormat"));
        }

        foreach (var path in ManagedProcessPaths ?? [])
        {
            if (!TryNormalizeWindowsProcessPath(path, out _))
            {
                errors.Add(Strings.Format("InvalidManagedAppPathEnterAnAbsolute", path ?? string.Empty));
            }
        }

        foreach (var (path, color) in ApplicationIndicatorColors ?? [])
        {
            if (!TryNormalizeApplicationIndicatorColor(path, color, out _, out _))
                errors.Add(Strings.Format("InvalidAppColorOrExecutablePathUse", path));
        }
        return errors;
    }

    public static AppConfig ParseNativeKeyValue(string serialized)
    {
        ArgumentNullException.ThrowIfNull(serialized);

        var candidate = new AppConfig();
        var versionSeen = false;
        foreach (var rawLine in serialized.Split('\n'))
        {
            var line = rawLine.TrimEnd('\r').TrimStart('\uFEFF');
            var separator = line.IndexOf('=');
            if (separator < 0)
            {
                continue;
            }

            var key = line[..separator].Trim();
            var value = line[(separator + 1)..].Trim();
            switch (key)
            {
                case "version":
                    if (versionSeen || value != "1")
                    {
                        throw new FormatException(Strings.Get("NativeConfigurationMustContainExactlyOneVersion"));
                    }
                    versionSeen = true;
                    break;
                case "hoverDelayMs" when int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var hoverDelay):
                    candidate.HoverDelayMs = hoverDelay;
                    break;
                case "hoverToleranceX" when double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out var toleranceX):
                    candidate.HoverToleranceX = toleranceX;
                    break;
                case "hoverToleranceY" when double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out var toleranceY):
                    candidate.HoverToleranceY = toleranceY;
                    break;
                case "collapseDwellMs" when int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var collapseDwell):
                    candidate.CollapseDwellMs = collapseDwell;
                    break;
                case "slideDurationMs" when int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var slideDuration):
                    candidate.SlideDurationMs = slideDuration;
                    break;
                case "animationStyle" when AnimationStyles.Contains(value):
                    candidate.AnimationStyle = value;
                    break;
                case "indicatorShowTab" when TryParseBool(value, out var showTab):
                    candidate.IndicatorShowTab = showTab;
                    break;
                case "indicatorOpacity" when double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out var opacity):
                    candidate.IndicatorOpacity = opacity;
                    break;
                case "indicatorIconSize" when double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out var iconSize):
                    candidate.IndicatorIconSize = iconSize;
                    break;
                case "indicatorRailWidth" when double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out var railWidth):
                    candidate.IndicatorRailWidth = railWidth;
                    break;
                case "indicatorUsesCustomColor" when TryParseBool(value, out var customColor):
                    candidate.IndicatorUsesCustomColor = customColor;
                    break;
                case "pinnedWindowOutline" when TryParseBool(value, out var pinnedOutline):
                    candidate.PinnedWindowOutline = pinnedOutline;
                    break;
                case "indicatorCustomColor" when HexColor.IsMatch(value):
                    candidate.IndicatorCustomColor = value;
                    break;
                case "revealHotkeyEnabled" when TryParseBool(value, out var revealEnabled):
                    candidate.RevealHotkeyEnabled = revealEnabled;
                    break;
                case "revealHotkeyModifiers" when uint.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var revealModifiers):
                    candidate.RevealHotkeyModifiers = revealModifiers;
                    break;
                case "revealHotkeyVirtualKey" when uint.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var revealKey):
                    candidate.RevealHotkeyVirtualKey = revealKey;
                    break;
                case "stowHotkeyEnabled" when TryParseBool(value, out var stowEnabled):
                    candidate.StowHotkeyEnabled = stowEnabled;
                    break;
                case "stowHotkeyModifiers" when uint.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var stowModifiers):
                    candidate.StowHotkeyModifiers = stowModifiers;
                    break;
                case "stowHotkeyVirtualKey" when uint.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var stowKey):
                    candidate.StowHotkeyVirtualKey = stowKey;
                    break;
                case "launchAtLogin" when TryParseBool(value, out var launchAtLogin):
                    candidate.LaunchAtLogin = launchAtLogin;
                    break;
                case "language" when Languages.Contains(value):
                    candidate.Language = value;
                    break;
                case "updateCheckFrequency" when UpdateCheckFrequencies.Contains(value):
                    candidate.UpdateCheckFrequency = value;
                    break;
                case "managedProcessPaths":
                    candidate.ManagedProcessPaths = value.Split(';', StringSplitOptions.RemoveEmptyEntries).ToList();
                    break;
                case "knownApp":
                    AddKnownAppPath(candidate.KnownAppPaths, value);
                    break;
                case "appIndicatorColor":
                    var divider = value.IndexOf('|');
                    if (divider >= 0 && TryNormalizeApplicationIndicatorColor(value[(divider + 1)..], value[..divider],
                            out var executable, out var hex))
                        candidate.ApplicationIndicatorColors[executable] = hex;
                    break;
            }
        }

        if (!versionSeen)
        {
            throw new FormatException(Strings.Get("NativeConfigurationIsMissingVersion"));
        }

        return candidate.NormalizeCopy();
    }

    public string ToNativeKeyValue()
    {
        var normalized = NormalizeCopy();
        var output = new StringBuilder();
        output.AppendLine("version=1");
        output.Append("hoverDelayMs=").AppendLine(normalized.HoverDelayMs.ToString(CultureInfo.InvariantCulture));
        output.Append("hoverToleranceX=").AppendLine(normalized.HoverToleranceX.ToString("R", CultureInfo.InvariantCulture));
        output.Append("hoverToleranceY=").AppendLine(normalized.HoverToleranceY.ToString("R", CultureInfo.InvariantCulture));
        output.Append("collapseDwellMs=").AppendLine(normalized.CollapseDwellMs.ToString(CultureInfo.InvariantCulture));
        output.Append("slideDurationMs=").AppendLine(normalized.SlideDurationMs.ToString(CultureInfo.InvariantCulture));
        output.Append("animationStyle=").AppendLine(normalized.AnimationStyle);
        output.Append("indicatorShowTab=").AppendLine(ToNativeBool(normalized.IndicatorShowTab));
        output.Append("indicatorOpacity=").AppendLine(normalized.IndicatorOpacity.ToString("R", CultureInfo.InvariantCulture));
        output.Append("indicatorIconSize=").AppendLine(normalized.IndicatorIconSize.ToString("R", CultureInfo.InvariantCulture));
        output.Append("indicatorRailWidth=").AppendLine(normalized.IndicatorRailWidth.ToString("R", CultureInfo.InvariantCulture));
        output.Append("indicatorUsesCustomColor=").AppendLine(ToNativeBool(normalized.IndicatorUsesCustomColor));
        output.Append("pinnedWindowOutline=").AppendLine(ToNativeBool(normalized.PinnedWindowOutline));
        output.Append("indicatorCustomColor=").AppendLine(normalized.IndicatorCustomColor);
        output.Append("revealHotkeyEnabled=").AppendLine(ToNativeBool(normalized.RevealHotkeyEnabled));
        output.Append("revealHotkeyModifiers=").AppendLine(normalized.RevealHotkeyModifiers.ToString(CultureInfo.InvariantCulture));
        output.Append("revealHotkeyVirtualKey=").AppendLine(normalized.RevealHotkeyVirtualKey.ToString(CultureInfo.InvariantCulture));
        output.Append("stowHotkeyEnabled=").AppendLine(ToNativeBool(normalized.StowHotkeyEnabled));
        output.Append("stowHotkeyModifiers=").AppendLine(normalized.StowHotkeyModifiers.ToString(CultureInfo.InvariantCulture));
        output.Append("stowHotkeyVirtualKey=").AppendLine(normalized.StowHotkeyVirtualKey.ToString(CultureInfo.InvariantCulture));
        output.Append("launchAtLogin=").AppendLine(ToNativeBool(normalized.LaunchAtLogin));
        output.Append("language=").AppendLine(normalized.Language);
        output.Append("updateCheckFrequency=").AppendLine(normalized.UpdateCheckFrequency);
        output.Append("managedProcessPaths=").AppendLine(string.Join(';', normalized.ManagedProcessPaths));
        foreach (var (path, color) in normalized.ApplicationIndicatorColors.OrderBy(pair => pair.Key, StringComparer.OrdinalIgnoreCase))
            output.Append("appIndicatorColor=").Append(color).Append('|').AppendLine(path);
        // KnownAppPaths is intentionally not serialized. Native owns that
        // record and keeps its own copy across an Apply, so a companion that
        // never learned the key cannot erase the colour entry points, and
        // applying settings can never look like opting an app into takeover.
        return output.ToString();
    }

    public void ResetInteraction()
    {
        var defaults = new AppConfig();
        HoverDelayMs = defaults.HoverDelayMs;
        HoverToleranceX = defaults.HoverToleranceX;
        HoverToleranceY = defaults.HoverToleranceY;
        CollapseDwellMs = defaults.CollapseDwellMs;
        SlideDurationMs = defaults.SlideDurationMs;
        AnimationStyle = defaults.AnimationStyle;
        IndicatorShowTab = defaults.IndicatorShowTab;
        IndicatorOpacity = defaults.IndicatorOpacity;
        IndicatorIconSize = defaults.IndicatorIconSize;
        IndicatorRailWidth = defaults.IndicatorRailWidth;
        IndicatorUsesCustomColor = defaults.IndicatorUsesCustomColor;
        PinnedWindowOutline = defaults.PinnedWindowOutline;
        IndicatorCustomColor = defaults.IndicatorCustomColor;
        ApplicationIndicatorColors = new(StringComparer.OrdinalIgnoreCase);
        RevealHotkeyEnabled = defaults.RevealHotkeyEnabled;
        RevealHotkeyModifiers = defaults.RevealHotkeyModifiers;
        RevealHotkeyVirtualKey = defaults.RevealHotkeyVirtualKey;
        StowHotkeyEnabled = defaults.StowHotkeyEnabled;
        StowHotkeyModifiers = defaults.StowHotkeyModifiers;
        StowHotkeyVirtualKey = defaults.StowHotkeyVirtualKey;
    }

    public AppConfig Copy()
    {
        var copy = (AppConfig)MemberwiseClone();
        copy.ManagedProcessPaths = [.. ManagedProcessPaths];
        copy.KnownAppPaths = [.. KnownAppPaths];
        // Preserve raw entries for Validate; NormalizeCopy canonicalizes identity.
        copy.ApplicationIndicatorColors = ApplicationIndicatorColors is null
            ? new(StringComparer.OrdinalIgnoreCase)
            : new(ApplicationIndicatorColors, ApplicationIndicatorColors.Comparer);
        return copy;
    }

    public static bool TryNormalizeApplicationIndicatorColor(string? path, string? color,
        out string executable, out string hex)
    {
        executable = hex = string.Empty;
        if (color is null || color.Length != 7 || !HexColor.IsMatch(color) || path is null ||
            path.Any(character => char.IsControl(character) || "<>\"|?*".Contains(character)) ||
            !TryNormalizeWindowsProcessPath(path, out var normalized)) return false;
        var body = normalized.StartsWith(@"\\", StringComparison.Ordinal) ? normalized[2..] : normalized[3..];
        var segments = body.Split('\\');
        if ((!normalized.StartsWith(@"\\", StringComparison.Ordinal) && !char.IsAsciiLetter(normalized[0])) ||
            body.Length == 0 || body.Contains(':') || normalized.EndsWith('\\') ||
            !normalized.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) ||
            (normalized.StartsWith(@"\\", StringComparison.Ordinal) && segments.Length < 3) ||
            segments.Any(segment => segment.EndsWith(' ') || segment.EndsWith('.'))) return false;
        executable = normalized;
        hex = color.ToUpperInvariant();
        return true;
    }

    private static List<string> NormalizeManagedProcessPaths(IEnumerable<string>? paths)
    {
        var result = new List<string>();
        if (paths is null) return result;

        foreach (var candidate in paths)
        {
            if (TryNormalizeWindowsProcessPath(candidate, out var normalized) &&
                !result.Contains(normalized, StringComparer.OrdinalIgnoreCase))
            {
                result.Add(normalized);
            }
        }

        return result;
    }

    // `knownApp=` lines are repeated, carrying the same fully-qualified
    // executable identity as managedProcessPaths, so they use the same gate and
    // the same case-insensitive deduplication. Mirrors AddKnownAppPath in
    // Native/AppConfig.cpp; the companion only reads this list.
    private static void AddKnownAppPath(List<string> paths, string? value)
    {
        if (!TryNormalizeWindowsProcessPath(value, out var normalized) ||
            paths.Contains(normalized, StringComparer.OrdinalIgnoreCase))
        {
            return;
        }

        paths.Add(normalized);
        if (paths.Count > MaxKnownAppPaths)
        {
            paths.RemoveRange(0, paths.Count - MaxKnownAppPaths);
        }
    }

    private static List<string> NormalizeKnownAppPaths(IEnumerable<string>? paths)
    {
        var result = new List<string>();
        foreach (var candidate in paths ?? [])
        {
            AddKnownAppPath(result, candidate);
        }

        return result;
    }

    public static bool TryNormalizeWindowsProcessPath(string? candidate, out string normalized)
    {
        normalized = string.Empty;
        if (candidate is null)
        {
            return false;
        }

        var trimmed = TrimWindowsProtocolWhitespace(candidate);
        if (trimmed.Length == 0 ||
            trimmed.Contains(';') ||
            trimmed.Contains('\r') ||
            trimmed.Contains('\n') ||
            trimmed.Contains('\0'))
        {
            return false;
        }

        // The settings protocol carries Windows paths even when its tests run
        // on macOS/Linux. Validate the Windows lexical form before applying
        // any host path API, otherwise a host-relative path can be accepted or
        // rewritten differently on each platform.
        var windowsPath = trimmed.Replace('/', '\\');
        var isDriveAbsolute = windowsPath.Length >= 3 &&
                              char.IsLetter(windowsPath[0]) &&
                              windowsPath[1] == ':' &&
                              windowsPath[2] == '\\';
        var isUnc = windowsPath.StartsWith(@"\\", StringComparison.Ordinal) &&
                    windowsPath.Length > 2 &&
                    !windowsPath.StartsWith(@"\\\", StringComparison.Ordinal) &&
                    !windowsPath.StartsWith(@"\\?\", StringComparison.Ordinal) &&
                    !windowsPath.StartsWith(@"\\.\", StringComparison.Ordinal);
        if (!isDriveAbsolute && !isUnc)
        {
            return false;
        }

        var pathBody = isDriveAbsolute ? windowsPath[3..] : windowsPath[2..];
        var segments = pathBody.Split('\\', StringSplitOptions.RemoveEmptyEntries);
        if (isUnc && segments.Length < 2)
        {
            return false;
        }

        // GetFullPathNameW, which the Native side uses, collapses repeated
        // separators and resolves "." / ".." without ever escaping the
        // drive or UNC share root. Reproduce that behavior lexically here so
        // the WinUI companion behaves the same way on non-Windows hosts too.
        var rootSegmentCount = isUnc ? 2 : 0;
        var canonicalSegments = new List<string>(segments.Length);
        foreach (var segment in segments)
        {
            if (segment == ".")
            {
                continue;
            }

            if (segment == "..")
            {
                if (canonicalSegments.Count > rootSegmentCount)
                {
                    canonicalSegments.RemoveAt(canonicalSegments.Count - 1);
                }

                continue;
            }

            canonicalSegments.Add(segment);
        }

        if (isUnc)
        {
            if (canonicalSegments.Count < 2)
            {
                return false;
            }

            normalized = $"\\\\{canonicalSegments[0]}\\{canonicalSegments[1]}";
            if (canonicalSegments.Count > 2)
            {
                normalized += "\\" + string.Join('\\', canonicalSegments.Skip(2));
            }
        }
        else
        {
            var driveRoot = windowsPath[..3];
            normalized = canonicalSegments.Count == 0
                ? driveRoot
                : driveRoot + string.Join('\\', canonicalSegments);
        }

        // Preserve a meaningful trailing separator for directory-like legacy
        // values, while keeping the drive/share root in its canonical form.
        if (windowsPath.EndsWith('\\') &&
            !normalized.EndsWith('\\') &&
            normalized.Length > (isUnc ? $"\\\\{canonicalSegments[0]}\\{canonicalSegments[1]}".Length : 3))
        {
            normalized += '\\';
        }

        return true;
    }

    private static string TrimWindowsProtocolWhitespace(string value)
    {
        static bool IsTrimCharacter(char character) =>
            character is ' ' or '\t' or '\r' or '\n';

        var start = 0;
        while (start < value.Length && IsTrimCharacter(value[start]))
        {
            start++;
        }

        var end = value.Length;
        while (end > start && IsTrimCharacter(value[end - 1]))
        {
            end--;
        }

        return value[start..end];
    }

    private static bool TryParseBool(string value, out bool result)
    {
        if (value is "1" or "true" or "TRUE")
        {
            result = true;
            return true;
        }
        if (value is "0" or "false" or "FALSE")
        {
            result = false;
            return true;
        }
        result = false;
        return false;
    }

    private static string ToNativeBool(bool value) => value ? "1" : "0";
}
