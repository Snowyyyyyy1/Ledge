// [INPUT]: SettingsViewModel (managed and stowed app lists, indicator colours); RunningApplications; StorageFile thumbnails
// [OUTPUT]: ApplicationsPage, the Settings → Apps page: managed, running and previously stowed app lists
// [POS]: one of the three pages MainWindow hosts; icon loading and the per-app colour swatch live here, names come from AppDisplayNameConverter
// [PROTOCOL]: Update this header on change, then check Windows/Settings/README.md

using Ledge.Settings.Models;
using Ledge.Settings.ViewModels;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Windows.Storage;
using Windows.Storage.FileProperties;

namespace Ledge.Settings.Views;

public sealed partial class ApplicationsPage : Page
{
    // Shared by every row and page visit; a missing or unreadable file caches null
    // and keeps the placeholder glyph under the empty Image.
    // The task is cached, not its result, so rows that load together share one read.
    private static readonly Dictionary<string, Task<BitmapImage?>> Icons = new(StringComparer.OrdinalIgnoreCase);
    // The shell answers E_PENDING while it is still producing a thumbnail. With
    // every row asking at once, Edge, Notepad and Terminal all got it and kept
    // the placeholder for the whole session (Windows VM, 2026-11-25). Loads run
    // one at a time, E_PENDING is retried, and a load that still fails is not
    // cached, so the next visit asks again.
    private const int ThumbnailPendingHResult = unchecked((int)0x8000000A);
    private const int IconLoadAttempts = 4;
    private const int IconRetryDelayMs = 150;
    private static readonly SemaphoreSlim IconLoadGate = new(1, 1);

    private readonly SettingsViewModel _viewModel;
    private List<string> _running = [];

    public ApplicationsPage(SettingsViewModel viewModel)
    {
        InitializeComponent();
        _viewModel = viewModel;
        DataContext = viewModel;
        Loaded += async (_, _) =>
        {
            _viewModel.PropertyChanged += ViewModel_PropertyChanged;
            UpdateReloadVisibility();
            UpdateSectionVisibility();
            await RefreshRunningAsync();
        };
        Unloaded += (_, _) => _viewModel.PropertyChanged -= ViewModel_PropertyChanged;
    }

    private void UpdateReloadVisibility()
    {
        var pending = _viewModel.RequiresNativeRefresh;
        var visibility = pending ? Visibility.Visible : Visibility.Collapsed;
        ReloadAppListButton.Visibility = visibility;
        ReloadAppListHelp.Visibility = visibility;
        // AddManagedProcessPath refuses while Native's own add is unread; say so
        // by disabling the list instead of ignoring the click.
        RunningList.IsEnabled = !pending;
    }

    private void UpdateSectionVisibility()
    {
        var hasManaged = _viewModel.HasManagedProcessPaths;
        ManagedEmptyText.Visibility = hasManaged ? Visibility.Collapsed : Visibility.Visible;
        ManagedFooter.Visibility = hasManaged ? Visibility.Visible : Visibility.Collapsed;
        StowedSection.Visibility = _viewModel.HasStowedApplicationPaths ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ViewModel_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        var all = string.IsNullOrEmpty(e.PropertyName);
        if (all || e.PropertyName == nameof(SettingsViewModel.RequiresNativeRefresh))
            UpdateReloadVisibility();
        if (all || e.PropertyName is nameof(SettingsViewModel.HasManagedProcessPaths) or
            nameof(SettingsViewModel.HasStowedApplicationPaths))
            UpdateSectionVisibility();
        if (all || e.PropertyName == nameof(SettingsViewModel.ManagedProcessPaths))
            UpdateRunningList();
        if (e.PropertyName is nameof(SettingsViewModel.ManagedProcessPaths) or
            nameof(SettingsViewModel.StowedApplicationPaths) or
            nameof(SettingsViewModel.IndicatorCustomColor) or nameof(SettingsViewModel.IndicatorUsesCustomColor))
            RefreshColorButtons(this);
    }

    private async Task RefreshRunningAsync()
    {
        try
        {
            // Names are read here too: the list sorts by them, and each first read
            // opens the executable's version resource.
            _running = await Task.Run(() =>
            {
                var paths = RunningApplications.ProcessPaths();
                foreach (var path in paths) AppDisplayNameConverter.For(path);
                return paths;
            });
        }
        catch (Exception exception) when (exception is ExternalException or DllNotFoundException or
                                              EntryPointNotFoundException)
        {
            // The list is a convenience; an enumeration failure leaves it empty
            // rather than taking the page down.
            _running = [];
        }
        UpdateRunningList();
    }

    private void UpdateRunningList()
    {
        var managed = _viewModel.ManagedProcessPaths;
        var shown = _running
            .Where(path => !managed.Contains(path, StringComparer.OrdinalIgnoreCase))
            .OrderBy(AppDisplayNameConverter.For, StringComparer.CurrentCultureIgnoreCase)
            .ToList();
        RunningList.ItemsSource = shown;
        RunningEmptyText.Visibility = shown.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private async void RefreshRunning_Click(object sender, RoutedEventArgs e) => await RefreshRunningAsync();

    private void AddRunning_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string path }) _viewModel.AddManagedProcessPath(path);
    }

    private async void AppIcon_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not Image { DataContext: string path } image) return;
        var icon = await IconFor(path);
        // The row may have been rebuilt for another app while the thumbnail loaded.
        if (Equals(image.DataContext, path)) image.Source = icon;
    }

    private static Task<BitmapImage?> IconFor(string path)
    {
        if (!Icons.TryGetValue(path, out var icon))
        {
            icon = LoadIcon(path);
            Icons[path] = icon;
        }
        return icon;
    }

    private static async Task<BitmapImage?> LoadIcon(string path)
    {
        await IconLoadGate.WaitAsync();
        try
        {
            for (var attempt = 1; ; attempt++)
            {
                try
                {
                    return await ReadThumbnail(path);
                }
                catch (COMException exception) when (exception.HResult == ThumbnailPendingHResult)
                {
                    if (attempt == IconLoadAttempts)
                    {
                        // Runs on the UI thread, like every other access to Icons.
                        Icons.Remove(path);
                        return null;
                    }
                    await Task.Delay(IconRetryDelayMs * attempt);
                }
                catch (Exception exception) when (exception is FileNotFoundException or UnauthorizedAccessException or
                                                      ArgumentException or IOException or COMException)
                {
                    return null;
                }
            }
        }
        finally
        {
            IconLoadGate.Release();
        }
    }

    private static async Task<BitmapImage?> ReadThumbnail(string path)
    {
        var file = await StorageFile.GetFileFromPathAsync(path);
        using var thumbnail = await file.GetThumbnailAsync(ThumbnailMode.SingleItem, 48, ThumbnailOptions.ResizeThumbnail);
        if (thumbnail is null) return null;
        var icon = new BitmapImage();
        await icon.SetSourceAsync(thumbnail);
        return icon;
    }

    private void RefreshColorButtons(DependencyObject parent)
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
        {
            var child = VisualTreeHelper.GetChild(parent, i);
            if (child is Button { Tag: string, Content: Ellipse } button)
                UpdateColorButton(button);
            RefreshColorButtons(child);
        }
    }

    private static Windows.UI.Color ParseColor(string hex) => Windows.UI.Color.FromArgb(255,
        Convert.ToByte(hex.Substring(1, 2), 16), Convert.ToByte(hex.Substring(3, 2), 16),
        Convert.ToByte(hex.Substring(5, 2), 16));

    private void ApplicationColor_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is Button button) UpdateColorButton(button);
    }

    private void UpdateColorButton(Button button)
    {
        if (button.Tag is not string path) return;
        var hex = _viewModel.GetApplicationIndicatorColor(path);
        var color = _viewModel.GetEffectiveApplicationIndicatorColor(path);
        // A filled dot is a colour the indicator will use; a hollow ring means the
        // colour comes from the app icon, which Settings does not sample.
        button.Content = new Ellipse
        {
            Width = 16, Height = 16, StrokeThickness = 1.5,
            Fill = color is null ? null : new SolidColorBrush(ParseColor(color)),
            Stroke = (Brush)Application.Current.Resources[color is null
                ? "SettingsSecondaryTextBrush" : "SettingsControlBorderBrush"],
        };
        ToolTipService.SetToolTip(button, hex ?? Strings.Get("UseDefault"));
    }

    private void ApplicationColor_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string path } button) return;
        var picker = new ColorPicker { IsAlphaEnabled = false, IsAlphaSliderVisible = false,
            IsAlphaTextInputVisible = false, Color = ParseColor(_viewModel.GetEffectiveApplicationIndicatorColor(path) ?? "#0A84FF") };
        var flyout = new Flyout();
        var panel = new StackPanel { Spacing = 12, MaxWidth = 320 };
        panel.Children.Add(picker);
        panel.Children.Add(new TextBlock { Text = Strings.Get("AppSpecificColorsTakePriorityOtherApps"),
            TextWrapping = TextWrapping.Wrap });
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var confirm = new Button { Content = Strings.Get("Confirm") };
        var cancel = new Button { Content = Strings.Get("Cancel") };
        var reset = new Button { Content = Strings.Get("UseDefault") };
        confirm.Click += (_, _) =>
        {
            var color = picker.Color;
            _viewModel.SetApplicationIndicatorColor(path, $"#{color.R:X2}{color.G:X2}{color.B:X2}");
            UpdateColorButton(button);
            flyout.Hide();
        };
        cancel.Click += (_, _) => flyout.Hide();
        reset.Click += (_, _) =>
        {
            _viewModel.SetApplicationIndicatorColor(path, null);
            UpdateColorButton(button);
            flyout.Hide();
        };
        actions.Children.Add(confirm);
        actions.Children.Add(cancel);
        actions.Children.Add(reset);
        panel.Children.Add(actions);
        flyout.Content = panel;
        flyout.ShowAt(button);
    }

    private async void RefreshApplicationList_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _viewModel.RefreshNativeApplicationListAsync(_viewModel.LifetimeCancellationToken);
        }
        catch (OperationCanceledException)
        {
            // Closing Settings cancels the bridge operation. There is no page
            // left to update and no error should escape an async void handler.
        }
    }

    private void RemoveApplication_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string processPath })
        {
            _viewModel.RemoveManagedProcessPath(processPath);
        }
    }
}
