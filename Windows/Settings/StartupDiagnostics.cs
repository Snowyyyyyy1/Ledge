using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace Ledge.Settings;

internal static class StartupDiagnostics
{
    private const string LogFileName = "Ledge.log";
    private const string FailureFileName = "Ledge.startup-failure.log";
    private const string MuiSatelliteFileName = "Microsoft.ui.xaml.dll.mui";
    private const uint MessageBoxOk = 0x00000000;
    private const uint MessageBoxIconError = 0x00000010;

    private static string? _configuredDiagnosticsDirectory;

    private static readonly string[] RequiredFiles =
    [
        "Ledge.pri",
        Path.Combine("zh-Hans", "Ledge.resources.dll"),
        "Microsoft.UI.dll",
        "Microsoft.UI.pri",
        "Microsoft.UI.Xaml.Controls.dll",
        "Microsoft.UI.Xaml.Controls.pri",
        "Microsoft.ui.xaml.dll",
        "Microsoft.WindowsAppRuntime.dll",
        "Microsoft.WindowsAppRuntime.pri",
        "MRM.dll",
    ];

    public static void ConfigureValidationDirectory(bool validateRuntime, string? configPath)
    {
        if (!validateRuntime || !string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("LEDGE_DIAGNOSTICS_DIR")))
        {
            return;
        }

        if (string.IsNullOrWhiteSpace(configPath))
        {
            return;
        }

        var directory = Path.GetDirectoryName(Path.GetFullPath(configPath));
        if (!string.IsNullOrWhiteSpace(directory))
        {
            _configuredDiagnosticsDirectory = directory;
        }
    }

    public static void EnsureResourceClosure()
    {
        var baseDirectory = Path.GetFullPath(AppContext.BaseDirectory);
        var issues = new List<string>();

        foreach (var relativePath in RequiredFiles)
        {
            var path = Path.Combine(baseDirectory, relativePath);
            if (!File.Exists(path))
            {
                issues.Add(Strings.Format("Missing", relativePath));
            }
            else if (new FileInfo(path).Length == 0)
            {
                issues.Add(Strings.Format("EmptyFile", relativePath));
            }
        }

        if (!TryGetCurrentMuiSatellite(baseDirectory, out var satellitePath, out var satelliteIssue))
        {
            issues.Add(satelliteIssue);
        }

        foreach (var layoutIssue in GetMuiLayoutIssues(baseDirectory))
        {
            issues.Add(layoutIssue);
        }

        if (issues.Count == 0)
        {
            RecordEvent(
                "resource-preflight",
                $"WinUI resource closure passed; uiCulture={CultureInfo.CurrentUICulture.Name}; " +
                $"satellite={satellitePath}; processArchitecture={RuntimeInformation.ProcessArchitecture}");
            return;
        }

        var message = Strings.Get("TheWinUIResourceBundleIsIncompleteSettings") +
                      Environment.NewLine +
                      string.Join(Environment.NewLine, issues) +
                      Environment.NewLine +
                      Environment.NewLine +
                      Strings.Format("RunLedgeFromItsCompleteBundleInstead", baseDirectory);
        var exception = new InvalidOperationException(message);
        RecordException("resource-preflight", exception);
        throw exception;
    }

    public static void RecordException(string phase, Exception exception)
    {
        var details = new StringBuilder()
            .AppendLine($"[{DateTimeOffset.Now:O}] phase={phase}")
            .AppendLine($"baseDirectory={Path.GetFullPath(AppContext.BaseDirectory)}")
            .AppendLine($"uiCulture={CultureInfo.CurrentUICulture.Name}")
            .AppendLine($"processArchitecture={RuntimeInformation.ProcessArchitecture}")
            .AppendLine($"osArchitecture={RuntimeInformation.OSArchitecture}")
            .AppendLine($"type={exception.GetType().FullName}")
            .AppendLine($"hresult=0x{exception.HResult:X8}")
            .AppendLine($"message={exception.Message}")
            .AppendLine(Limit(exception.ToString()))
            .AppendLine();

        WriteLog(details.ToString(), overwriteFailure: true);
    }

    public static void RecordEvent(string phase, string message)
    {
        var details = new StringBuilder()
            .AppendLine($"[{DateTimeOffset.Now:O}] phase={phase}")
            .AppendLine($"baseDirectory={Path.GetFullPath(AppContext.BaseDirectory)}")
            .AppendLine($"uiCulture={CultureInfo.CurrentUICulture.Name}")
            .AppendLine($"processArchitecture={RuntimeInformation.ProcessArchitecture}")
            .AppendLine($"osArchitecture={RuntimeInformation.OSArchitecture}")
            .AppendLine($"message={Limit(message)}")
            .AppendLine();

        WriteLog(details.ToString(), overwriteFailure: false);
    }

    private static string GetDiagnosticsDirectory()
    {
        var explicitDirectory = Environment.GetEnvironmentVariable("LEDGE_DIAGNOSTICS_DIR");
        if (!string.IsNullOrWhiteSpace(explicitDirectory) && Path.IsPathRooted(explicitDirectory))
        {
            return Path.GetFullPath(explicitDirectory);
        }

        if (!string.IsNullOrWhiteSpace(_configuredDiagnosticsDirectory))
        {
            return _configuredDiagnosticsDirectory;
        }

        return Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Ledge");
    }

    private static string Limit(string value) =>
        value.Length <= 8192 ? value : value[..8192] + "\n[truncated]";

    private static void WriteLog(string details, bool overwriteFailure)
    {
        try
        {
            var directory = GetDiagnosticsDirectory();
            Directory.CreateDirectory(directory);
            lock (typeof(StartupDiagnostics))
            {
                File.AppendAllText(Path.Combine(directory, LogFileName), details);
                if (overwriteFailure)
                {
                    File.WriteAllText(Path.Combine(directory, FailureFileName), details);
                }
            }
        }
        catch
        {
            // Diagnostics must not replace the original startup exception.
        }
    }

    public static void WriteRuntimeValidationReport(object report)
    {
        try
        {
            const int maximumReportBytes = 32 * 1024;
            var json = JsonSerializer.Serialize(report, new JsonSerializerOptions
            {
                WriteIndented = false,
            });
            var bytes = Encoding.UTF8.GetBytes(json + Environment.NewLine);
            if (bytes.Length > maximumReportBytes)
            {
                RecordEvent("runtime-validation-report-rejected",
                    $"report exceeded {maximumReportBytes} bytes and was not written");
                return;
            }

            var directory = GetDiagnosticsDirectory();
            Directory.CreateDirectory(directory);
            var reportPath = Path.Combine(directory, "runtime-validation.json");
            var temporaryPath = reportPath + $".{Environment.ProcessId}.tmp";
            File.WriteAllBytes(temporaryPath, bytes);
            File.Move(temporaryPath, reportPath, overwrite: true);
        }
        catch (Exception exception)
        {
            RecordException("runtime-validation-report", exception);
        }
    }

    public static void ShowStartupError(string message)
    {
        try
        {
            _ = MessageBoxW(IntPtr.Zero, message, Strings.Get("LedgeSettingsCouldNotStart"),
                MessageBoxOk | MessageBoxIconError);
        }
        catch
        {
            // A log is still emitted when a message box cannot be created.
        }
    }

    private static bool TryGetCurrentMuiSatellite(
        string baseDirectory,
        out string? satellitePath,
        out string issue)
    {
        satellitePath = null;
        var currentCulture = CultureInfo.CurrentUICulture;
        if (string.IsNullOrWhiteSpace(currentCulture.Name))
        {
            issue = Strings.Get("TheUICultureIsInvariantAWinUI");
            return false;
        }

        try
        {
            var candidates = new List<CultureInfo>();
            for (var culture = currentCulture;
                 !string.IsNullOrWhiteSpace(culture.Name);
                 culture = culture.Parent)
            {
                candidates.Add(culture);
                if (culture.Equals(CultureInfo.InvariantCulture)) break;
            }

            // Windows resource fallback can select a regional satellite for a
            // neutral UI culture (for example zh-Hans -> zh-CN). Prefer exact
            // and parent cultures, then accept a non-empty satellite in the
            // same language. This avoids rejecting a valid self-contained
            // bundle merely because Windows normalized the user's language.
            var directories = Directory.EnumerateDirectories(baseDirectory)
                .Select(Path.GetFileName)
                .Where(name => !string.IsNullOrWhiteSpace(name))
                .ToDictionary(name => name!, name => Path.Combine(baseDirectory, name!),
                    StringComparer.OrdinalIgnoreCase);
            var candidatePriority = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            for (var index = 0; index < candidates.Count; index++)
            {
                candidatePriority.TryAdd(candidates[index].Name, index);
            }

            var orderedNames = candidates
                .Select(culture => culture.Name)
                .Concat(directories.Keys)
                .Distinct(StringComparer.OrdinalIgnoreCase);
            var candidateDirectory = orderedNames
                .Where(name => directories.ContainsKey(name))
                .OrderBy(name => candidatePriority.TryGetValue(name, out var index)
                    ? index
                    : int.MaxValue)
                .ThenBy(name => name, StringComparer.OrdinalIgnoreCase)
                .FirstOrDefault(name =>
                {
                    try
                    {
                        var culture = CultureInfo.GetCultureInfo(name);
                        return string.Equals(culture.TwoLetterISOLanguageName,
                            currentCulture.TwoLetterISOLanguageName,
                            StringComparison.OrdinalIgnoreCase);
                    }
                    catch (CultureNotFoundException)
                    {
                        return false;
                    }
                });

            if (candidateDirectory is null)
            {
                issue = Strings.Format("MissingSatelliteForTheCurrentUICulture", currentCulture.Name, MuiSatelliteFileName);
                return false;
            }

            var candidate = Path.Combine(directories[candidateDirectory], MuiSatelliteFileName);
            if (!File.Exists(candidate))
            {
                issue = Strings.Format("MissingWinUIMUISatellite", candidateDirectory, MuiSatelliteFileName);
                return false;
            }

            if (new FileInfo(candidate).Length == 0)
            {
                issue = Strings.Format("EmptyWinUIMUISatellite", candidateDirectory, MuiSatelliteFileName);
                return false;
            }

            satellitePath = Path.GetFullPath(candidate);
            if (!IsPathUnderDirectory(baseDirectory, satellitePath))
            {
                issue = Strings.Format("TheCurrentUICultureSatelliteIsOutside", satellitePath);
                satellitePath = null;
                return false;
            }

            var exact = string.Equals(candidateDirectory, currentCulture.Name,
                StringComparison.OrdinalIgnoreCase);
            issue = string.Empty;
            return true;
        }
        catch (Exception exception)
        {
            issue = Strings.Format("CouldNotCheckTheCurrentUICulture", exception.Message);
            return false;
        }
    }

    private static IEnumerable<string> GetMuiLayoutIssues(string baseDirectory)
    {
        IEnumerable<string> files = Array.Empty<string>();
        string? enumerationIssue = null;
        try
        {
            files = Directory.EnumerateFiles(baseDirectory, MuiSatelliteFileName, SearchOption.AllDirectories);
        }
        catch (Exception exception)
        {
            enumerationIssue = Strings.Format("CouldNotEnumerateWinUIMUISatellites", exception.Message);
        }

        if (enumerationIssue is not null)
        {
            yield return enumerationIssue;
            yield break;
        }

        foreach (var file in files)
        {
            var relative = Path.GetRelativePath(baseDirectory, file);
            var parts = relative.Split(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (parts.Length != 2 || !string.Equals(parts[1], MuiSatelliteFileName, StringComparison.OrdinalIgnoreCase))
            {
                yield return Strings.Format("WinUIMUISatellitePathMismatchExpectedCulture", relative, MuiSatelliteFileName);
                continue;
            }

            var cultureValid = true;
            try
            {
                _ = CultureInfo.GetCultureInfo(parts[0]);
            }
            catch (CultureNotFoundException)
            {
                cultureValid = false;
            }

            if (!cultureValid)
            {
                yield return Strings.Format("InvalidWinUIMUISatelliteCultureDirectory", relative);
            }

            if (new FileInfo(file).Length == 0)
            {
                yield return Strings.Format("EmptyWinUIMUISatellite058", relative);
            }
        }
    }

    private static bool IsPathUnderDirectory(string directory, string candidate)
    {
        var normalizedDirectory = Path.GetFullPath(directory)
            .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) +
            Path.DirectorySeparatorChar;
        var normalizedCandidate = Path.GetFullPath(candidate);
        return normalizedCandidate.StartsWith(normalizedDirectory, StringComparison.OrdinalIgnoreCase);
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int MessageBoxW(
        IntPtr hWnd,
        string text,
        string caption,
        uint type);
}
