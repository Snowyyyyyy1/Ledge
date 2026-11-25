// [INPUT]: SettingsViewModel (shortcuts, startup, language, update checks); ProductIcon; LedgeNative.dll version resource
// [OUTPUT]: SystemPage, the Settings → System page with the About block
// [POS]: one of the three pages MainWindow hosts; row layout through SettingRowLayout
// [PROTOCOL]: Update this header on change, then check Windows/Settings/README.md

using Ledge.Settings.ViewModels;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.ComponentModel;
using System.Diagnostics;

namespace Ledge.Settings.Views;

public sealed partial class SystemPage : Page
{
    private readonly SettingsViewModel _viewModel;

    public SystemPage(SettingsViewModel viewModel)
    {
        InitializeComponent();
        _viewModel = viewModel;
        DataContext = viewModel;
        Loaded += (_, _) =>
        {
            _viewModel.PropertyChanged += ViewModel_PropertyChanged;
            UpdateConflictVisibility();
        };
        Unloaded += (_, _) => _viewModel.PropertyChanged -= ViewModel_PropertyChanged;

        AppIcon.Source = ProductIcon.Create(AppIcon.Width);
        if (AppIcon.Source is null) AppIcon.Visibility = Visibility.Collapsed;

        // The product version is stamped into LedgeNative.dll (version.rc). A
        // development build without it simply shows no version line.
        var version = NativeVersion();
        if (version is null)
            VersionText.Visibility = Visibility.Collapsed;
        else
            VersionText.Text = Strings.Format("VersionFormat", version);
    }

    private static string? NativeVersion()
    {
        var native = Path.Combine(AppContext.BaseDirectory, "LedgeNative.dll");
        if (!File.Exists(native)) return null;
        var version = FileVersionInfo.GetVersionInfo(native).ProductVersion;
        return string.IsNullOrWhiteSpace(version) ? null : version;
    }

    private void ViewModel_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(SettingsViewModel.HotkeyConflictWarning))
            UpdateConflictVisibility();
    }

    // An always-present empty line would leave a gap under the shortcuts group.
    private void UpdateConflictVisibility() =>
        HotkeyConflictText.Visibility = string.IsNullOrEmpty(_viewModel.HotkeyConflictWarning)
            ? Visibility.Collapsed : Visibility.Visible;

    private void SettingRow_SizeChanged(object sender, SizeChangedEventArgs e) => SettingRowLayout.Apply(sender, e);
}
