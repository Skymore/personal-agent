using PersonalAgent.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly DispatcherTimer meterClock = new() { Interval = TimeSpan.FromMilliseconds(100) };
    readonly StackPanel meters = new() { Orientation = Orientation.Horizontal, Spacing = 14, Visibility = Visibility.Collapsed };
    readonly ProgressBar microphoneLevel = new();
    readonly ProgressBar systemLevel = new();

    Grid StatusRow()
    {
        var row = new Grid { ColumnSpacing = 10 };
        row.ColumnDefinitions.Add(new());
        row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        row.Children.Add(status);
        Grid.SetColumn(meters, 1);
        row.Children.Add(meters);
        foreach (var bar in new[] { microphoneLevel, systemLevel })
        {
            bar.Width = 50;
            bar.Maximum = 6;
            bar.VerticalAlignment = VerticalAlignment.Center;
            var label = new TextBlock { FontSize = 12, VerticalAlignment = VerticalAlignment.Center };
            interfaceChanged += () =>
            {
                label.Text = bar == microphoneLevel ? Ui.T("麦克风", "Microphone") : Ui.T("系统", "System");
                AutomationProperties.SetName(bar, label.Text + Ui.T("音量", " level"));
            };
            var pair = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            pair.Children.Add(label);
            pair.Children.Add(bar);
            meters.Children.Add(pair);
        }
        meterClock.Tick += (_, _) => UpdateMeters();
        return row;
    }

    void UpdateMeters()
    {
        meters.Visibility = capture == null || stopping ? Visibility.Collapsed : Visibility.Visible;
        if (capture == null || stopping || hidden || !capture.TryLevels(out var mic, out var system)) return;
        UpdateLevel(microphoneLevel, mic, capture.Paused ? Ui.T("已暂停", "Paused") : capture.Muted ? Ui.T("已关闭", "Off") : null);
        UpdateLevel(systemLevel, system, capture.Paused ? Ui.T("已暂停", "Paused") : null);
    }

    static void UpdateLevel(ProgressBar bar, int? level, string? state)
    {
        var text = state ?? (level switch { null => Ui.T("等待音频数据", "Waiting for audio"), 0 => Ui.T("静音", "Silent"), _ => Ui.T($"音量 {level} / 6", $"Level {level} of 6") });
        if (AutomationProperties.GetHelpText(bar) == text) return;
        bar.Value = level ?? 0;
        bar.Opacity = level == null ? .4 : 1;
        AutomationProperties.SetHelpText(bar, text);
        ToolTipService.SetToolTip(bar, text);
    }
}
