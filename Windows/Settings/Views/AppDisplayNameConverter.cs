// [INPUT]: FileVersionInfo of an executable path
// [OUTPUT]: AppDisplayNameConverter, the readable app name for a path (also used directly through For)
// [POS]: shared by the ApplicationsPage lists for display and sort order
// [PROTOCOL]: Update this header on change, then check Windows/Settings/README.md

using Microsoft.UI.Xaml.Data;
using System.Collections.Concurrent;
using System.Diagnostics;

namespace Ledge.Settings.Views;

// Lists show an app by the name its executable declares, with the path as a
// second line; a bare path made every row read like a file browser. Falls back
// to the product name when the description is only a file name, then to the
// file name when the version resource is missing or unreadable.
public sealed class AppDisplayNameConverter : IValueConverter
{
    // Also filled from a worker thread when the Applications page warms the running list.
    private static readonly ConcurrentDictionary<string, string> Names = new(StringComparer.OrdinalIgnoreCase);

    public object Convert(object value, Type targetType, object parameter, string language) =>
        value is string path ? For(path) : string.Empty;

    public object ConvertBack(object value, Type targetType, object parameter, string language) =>
        throw new NotSupportedException();

    internal static string For(string path) => Names.GetOrAdd(path, Resolve);

    private static string Resolve(string path)
    {
        string? name = null;
        try
        {
            var info = FileVersionInfo.GetVersionInfo(path);
            name = info.FileDescription?.Trim();
            // Store-packaged Notepad describes itself as "Notepad.exe"; its
            // product name is the readable one.
            if (name is not null && name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                name = info.ProductName?.Trim();
        }
        catch (Exception exception) when (exception is FileNotFoundException or UnauthorizedAccessException or IOException or ArgumentException)
        {
        }
        return string.IsNullOrEmpty(name) ? Path.GetFileNameWithoutExtension(path) : name;
    }
}
