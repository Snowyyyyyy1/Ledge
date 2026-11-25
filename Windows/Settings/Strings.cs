using System.Collections;
using System.Globalization;
using System.Resources;
using Ledge.Settings.Models;

namespace Ledge.Settings;

/// <summary>Settings display resources. Native owns the persisted language choice.</summary>
internal static class Strings
{
    private static readonly ResourceManager Resources = new(
        "Ledge.Settings.Resources.UiStrings", typeof(Strings).Assembly);
    private static CultureInfo _culture = ResolveCulture("system", CultureInfo.CurrentUICulture);

    internal static CultureInfo ResolveCulture(string? language, CultureInfo systemCulture) =>
        CultureInfo.GetCultureInfo(language == "zh-Hans" ||
            (language is not "en" && systemCulture.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase))
                ? "zh-Hans" : "en");

    internal static void Configure(string? language) =>
        _culture = ResolveCulture(language, CultureInfo.CurrentUICulture);

    internal static string DisplayCultureName => _culture.Name;

    internal static string Get(string key) => Resources.GetString(key, _culture)
        ?? throw new MissingManifestResourceException($"Missing settings resource: {key}");

    internal static string Format(string key, params object?[] values) =>
        string.Format(_culture, Get(key), values);

    internal static IEnumerable<KeyValuePair<string, string>> GetAll()
    {
        var neutral = Resources.GetResourceSet(CultureInfo.InvariantCulture, true, true)
            ?? throw new MissingManifestResourceException("Missing settings resources.");
        foreach (DictionaryEntry entry in neutral)
        {
            var key = (string)entry.Key;
            yield return new(key, Get(key));
        }
    }

    internal static string ReadPersistedLanguage(string configPath)
    {
        try
        {
            return AppConfig.ParseNativeKeyValue(File.ReadAllText(configPath)).Language;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or FormatException)
        {
            // Loading settings will explain the configuration error. Language
            // fallback never writes or repairs Native's file.
            System.Diagnostics.Debug.WriteLine($"Settings language fallback: {exception.Message}");
            return "system";
        }
    }
}
