// [INPUT]: a setting row Grid (label stack + one control host)
// [OUTPUT]: SettingRowLayout.Apply, the SizeChanged handler that places the control beside or under the label
// [POS]: used by EdgePage and SystemPage rows; owns control widths and ToggleSwitch sizing for those rows
// [PROTOCOL]: Update this header on change, then check Windows/Settings/README.md

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Ledge.Settings.Views;

// A settings row is a Grid with two children: the label stack and the control
// host. Wide rows put the control on the right (the grouped macOS Form layout);
// narrow rows move it under the label. The decision uses the row's own width,
// not the window width, so a row reflows the same wherever it is placed.
internal static class SettingRowLayout
{
    private const double HorizontalMinWidth = 520;
    private const double ControlWidth = 260;
    // ToggleSwitch reserves 154 px for its on/off text and pins the switch to
    // the left of that box, so a right-aligned switch floated mid-row. Neither
    // MinWidth = 0 in the implicit style nor as a local value shrank the box
    // (Windows VM, 2026-11-25); an explicit width does. 42 = the 40 px track
    // plus its stroke, which a 40 px width clipped.
    private const double ToggleSwitchWidth = 42;

    public static void Apply(object sender, SizeChangedEventArgs e)
    {
        if (sender is not Grid row || row.Children.Count != 2 ||
            row.Children[1] is not FrameworkElement controls)
        {
            return;
        }

        bool horizontal = e.NewSize.Width >= HorizontalMinWidth;
        Grid.SetColumn(controls, horizontal ? 1 : 0);
        Grid.SetRow(controls, horizontal ? 0 : 1);
        // Only stretching hosts (sliders) take the fixed column width; switches,
        // buttons and combo boxes keep their own size, right-aligned.
        bool stretches = controls.HorizontalAlignment == HorizontalAlignment.Stretch;
        controls.Width = horizontal && stretches ? ControlWidth : double.NaN;
        if (controls is ToggleSwitch toggle) toggle.Width = ToggleSwitchWidth;
        controls.Margin = new Thickness(0, horizontal ? 0 : 8, 0, 0);
        row.ColumnSpacing = horizontal ? 24 : 0;
    }
}
