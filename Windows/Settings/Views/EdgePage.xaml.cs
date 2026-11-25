using Ledge.Settings.ViewModels;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using System.Globalization;
using Windows.UI;

namespace Ledge.Settings.Views;

public sealed partial class EdgePage : Page
{
    // Stage geometry, mirroring macOS EdgeStagePreview: the stowed window waits just
    // past the right edge; the expanded one rests a margin inside it, with the pin
    // tab hanging off its left side. The stage has no hover to show, so the tab
    // is the peek strip until pinned and fully extended once pinned.
    private const double StowedOvershoot = 6;
    private const double ExpandedMargin = 18;
    private const double PinPeekWidth = 7;
    private const double PinExtendedWidth = 30;
    private const double OutlineInset = 3;

    private enum StageState { Collapsed, Expanded, Pinned }

    private StageState _state = StageState.Collapsed;
    private Storyboard? _slide;

    public SettingsViewModel ViewModel { get; }

    public EdgePage(SettingsViewModel viewModel)
    {
        ViewModel = viewModel;
        InitializeComponent();
        DataContext = viewModel;
        Unloaded += (_, _) => _slide?.Stop();
        ApplyState();
    }

    public Visibility TabVisibility(bool showTab) =>
        showTab ? Visibility.Visible : Visibility.Collapsed;

    public CornerRadius IconCorner(double size) => new(size * 0.225);

    private static Color ParseColor(string hex)
    {
        var rgb = hex is { Length: 7 } && hex[0] == '#' &&
                  uint.TryParse(hex.AsSpan(1), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var value)
            ? value : 0x0A84FFu;
        return Color.FromArgb(255, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);
    }

    public SolidColorBrush ColorBrush(string hex) => new(ParseColor(hex));

    public SolidColorBrush PreviewBrush(bool useCustomColor, string hex) =>
        ColorBrush(useCustomColor ? hex : "#0A84FF");

    private double WindowX(StageState state) => state == StageState.Collapsed
        ? Stage.ActualWidth + StowedOvershoot
        : Stage.ActualWidth - StageWindow.Width - ExpandedMargin;

    private void Stage_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        Stage.Clip = new RectangleGeometry { Rect = new Windows.Foundation.Rect(0, 0, e.NewSize.Width, e.NewSize.Height) };
        _slide?.Stop();
        PlaceBesideWindow(WindowX(_state));
    }

    private void Play_Click(object sender, RoutedEventArgs e)
    {
        _state = _state == StageState.Collapsed ? StageState.Expanded : StageState.Collapsed;
        ApplyState();
        Slide(WindowX(_state));
    }

    private void Pin_Click(object sender, RoutedEventArgs e)
    {
        if (_state == StageState.Collapsed) return;
        _state = _state == StageState.Pinned ? StageState.Expanded : StageState.Pinned;
        ApplyState();
        // Pinning changes the tab width while the window stays put.
        PlaceBesideWindow(WindowX(_state));
    }

    private double PinWidth => _state == StageState.Pinned ? PinExtendedWidth : PinPeekWidth;

    private void PlaceBesideWindow(double windowX)
    {
        StageWindowShift.X = windowX;
        StagePinShift.X = windowX - PinWidth;
        StageOutlineShift.X = windowX - OutlineInset;
    }

    // Same semantics as SPEC §2: the indicator hides while expanded, the pin only
    // exists beside an expanded window, and collapsing always releases the pin.
    private void ApplyState()
    {
        bool collapsed = _state == StageState.Collapsed;
        bool pinned = _state == StageState.Pinned;
        // The visible state label is gone; screen readers still hear the state.
        AutomationProperties.SetHelpText(Stage,
            Strings.Get(collapsed ? "StateCollapsed" : pinned ? "StatePinned" : "StateExpanded"));
        PlayLabel.Text = Strings.Get(collapsed ? "PlayExpand" : "PlayCollapse");
        PinButton.IsEnabled = !collapsed;
        PinLabel.Text = Strings.Get(pinned ? "Unpin" : "KeepOpen");
        PinButtonGlyph.Glyph = pinned ? "" : "";
        StageIconHost.Opacity = collapsed ? 1 : 0;
        StagePin.Opacity = collapsed ? 0 : 1;
        StagePin.Width = PinWidth;
        StagePinFill.Opacity = pinned ? 1 : 0;
        StagePinGlyph.Visibility = pinned ? Visibility.Visible : Visibility.Collapsed;
        StageOutline.Opacity = pinned ? 1 : 0;
    }

    private void Slide(double target)
    {
        _slide?.Stop();
        double from = StageWindowShift.X;
        // The local value is the destination: a stopped storyboard (page switch,
        // resize) falls back to it instead of the pre-animation position.
        PlaceBesideWindow(target);
        int milliseconds = (int)ViewModel.SlideDurationMs;
        if (milliseconds <= 0) return;

        var duration = new Duration(TimeSpan.FromMilliseconds(milliseconds));
        var easing = Easing(ViewModel.AnimationStyle);
        _slide = new Storyboard();
        AddSlide(_slide, StageWindowShift, from, target, duration, easing);
        AddSlide(_slide, StagePinShift, from - PinWidth, target - PinWidth, duration, easing);
        AddSlide(_slide, StageOutlineShift, from - OutlineInset, target - OutlineInset, duration, easing);
        _slide.Begin();
    }

    private static void AddSlide(Storyboard storyboard, TranslateTransform transform, double from, double to,
                                 Duration duration, EasingFunctionBase? easing)
    {
        // Fall back to the local value when done instead of holding the last
        // frame, so a later pin can move the tab without stopping the slide.
        var animation = new DoubleAnimation
        {
            From = from, To = to, Duration = duration, EasingFunction = easing, FillBehavior = FillBehavior.Stop,
        };
        Storyboard.SetTarget(animation, transform);
        Storyboard.SetTargetProperty(animation, nameof(TranslateTransform.X));
        storyboard.Children.Add(animation);
    }

    // Preview approximations of the eight curves, like macOS previewAnimation.
    // The real window path stays with Native.
    private static EasingFunctionBase? Easing(string style) => style switch
    {
        "linear" => null,
        "easeIn" => new CubicEase { EasingMode = EasingMode.EaseIn },
        "easeOut" => new CubicEase { EasingMode = EasingMode.EaseOut },
        "systemDefault" => new QuadraticEase { EasingMode = EasingMode.EaseOut },
        "smoothSpring" => new CircleEase { EasingMode = EasingMode.EaseOut },
        "snappy" => new BackEase { EasingMode = EasingMode.EaseOut, Amplitude = 0.1 },
        "notchDrop" => new BackEase { EasingMode = EasingMode.EaseOut, Amplitude = 0.25 },
        _ => new CubicEase { EasingMode = EasingMode.EaseInOut },
    };

    private void ColorFlyout_Opening(object sender, object e) =>
        CustomColorPicker.Color = ParseColor(ViewModel.IndicatorCustomColor);

    private void PresetColor_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string hex })
            CustomColorPicker.Color = ParseColor(hex);
    }

    private void CancelColor_Click(object sender, RoutedEventArgs e) => ColorFlyout.Hide();

    private void ConfirmColor_Click(object sender, RoutedEventArgs e)
    {
        // Only ColorPicker's valid Color is committed. Its incomplete Hex/RGB
        // text remains local to the control and cannot poison the saved config.
        var color = CustomColorPicker.Color;
        ViewModel.IndicatorCustomColor = $"#{color.R:X2}{color.G:X2}{color.B:X2}";
        ViewModel.IndicatorUsesCustomColor = true;
        ColorFlyout.Hide();
    }

    private void ResetInteraction_Click(object sender, RoutedEventArgs e) => ViewModel.ResetInteraction();

    // Starts collapsed: the presets above cover the common case.
    private void AdvancedToggle_Click(object sender, RoutedEventArgs e)
    {
        var expand = AdvancedPanel.Visibility == Visibility.Collapsed;
        AdvancedPanel.Visibility = expand ? Visibility.Visible : Visibility.Collapsed;
        AdvancedHint.Visibility = expand ? Visibility.Collapsed : Visibility.Visible;
        AdvancedChevronRotation.Angle = expand ? 90 : 0;
    }

    private void SettingRow_SizeChanged(object sender, SizeChangedEventArgs e) => SettingRowLayout.Apply(sender, e);
}
