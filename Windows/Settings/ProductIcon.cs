// [INPUT]: Assets/Ledge.ico next to Ledge.exe
// [OUTPUT]: ProductIcon.Create, the product icon as an ImageSource
// [POS]: shared by the MainWindow title bar and the SystemPage About block
// [PROTOCOL]: Update this header on change, then check Windows/Settings/README.md

using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;

namespace Ledge.Settings;

// The product icon (the app's Ledge.ico, copied next to Ledge.exe) for the
// title bar and the About block, so both show the same mark as the taskbar.
internal static class ProductIcon
{
    // Null when the file is missing; callers hide the image instead.
    internal static ImageSource? Create(double logicalWidth)
    {
        var path = Path.Combine(AppContext.BaseDirectory, "Assets", "Ledge.ico");
        if (!File.Exists(path)) return null;
        return new BitmapImage(new Uri(path))
        {
            DecodePixelType = DecodePixelType.Logical,
            DecodePixelWidth = (int)logicalWidth,
        };
    }
}
