using System.Windows.Automation;
using System.Windows.Controls.Primitives;

namespace Paste;

internal static class Retention
{
    public record Stop(int Days, double Position, string Label);

    public static readonly Stop[] Stops = CreateStops().ToArray();

    private static IEnumerable<Stop> CreateStops()
    {
        var units = new[] { (1, 6, "天"), (7, 4, "周"), (30, 11, "个月"), (365, 1, "年") };
        for (int section = 0; section < units.Length; section++)
        {
            var (days, count, unit) = units[section];
            for (int i = 0; i < count; i++)
                yield return new((i + 1) * days, section + (double)i / count, $"{i + 1} {unit}");
        }
        yield return new(366, 4, "永久");
    }

    public static object Policy(int days) => days == 366 ? "Forever" :
        new Dictionary<string, object> { ["CustomDays"] = new { days } };

    public static StackPanel Control(int days, Action<int> save)
    {
        var stop = Stops.Last(s => s.Days <= days);
        var track = new StackPanel { Margin = new(0, 10, 0, 10) };
        var header = new DockPanel { Margin = new(0, 0, 0, 4) };
        var readout = new TextBlock
        {
            Text = stop.Label,
            Foreground = Appearance.Resource("Primary"),
            FontWeight = FontWeights.SemiBold,
            HorizontalAlignment = HorizontalAlignment.Right
        };
        DockPanel.SetDock(readout, Dock.Right);
        header.Children.Add(readout);
        header.Children.Add(new TextBlock { Text = "保留时长", FontWeight = FontWeights.Medium });
        track.Children.Add(header);
        var slider = new Slider
        {
            Minimum = 0,
            Maximum = 4,
            Ticks = new DoubleCollection(Stops.Select(s => s.Position)),
            IsSnapToTickEnabled = true,
            IsMoveToPointEnabled = true,
            Value = stop.Position,
            Height = 26
        };
        AutomationProperties.SetName(slider, "保留时长");
        track.Children.Add(slider);
        var labels = new Grid { Margin = new(1, 0, 1, 0) };
        var marks = new[] { "天", "周", "月", "年", "永久" };
        for (var i = 0; i < marks.Length; i++)
        {
            labels.ColumnDefinitions.Add(new ColumnDefinition { Width = new(i is 0 or 4 ? .5 : 1, GridUnitType.Star) });
            var mark = new TextBlock
            {
                Text = marks[i],
                Foreground = Appearance.Resource("Muted"),
                FontSize = 12,
                HorizontalAlignment = i == 0 ? HorizontalAlignment.Left : i == 4 ? HorizontalAlignment.Right : HorizontalAlignment.Center
            };
            Grid.SetColumn(mark, i);
            labels.Children.Add(mark);
        }
        track.Children.Add(labels);
        var draft = stop;
        bool dragging = false;
        void Commit()
        {
            dragging = false;
            labels.Opacity = 1;
            if (draft == stop) return;
            stop = draft;
            save(stop.Days);
        }
        slider.PreviewMouseLeftButtonDown += (_, _) => { dragging = true; labels.Opacity = .35; };
        slider.AddHandler(UIElement.MouseLeftButtonUpEvent, new MouseButtonEventHandler((_, _) => Commit()), true);
        slider.LostMouseCapture += (_, _) => { if (dragging) Commit(); };
        slider.ValueChanged += (_, _) =>
        {
            draft = Stops.MinBy(s => Math.Abs(s.Position - slider.Value))!;
            readout.Text = draft.Label;
            if (!dragging) Commit();
        };
        slider.PreviewKeyDown += (_, e) =>
        {
            if (e.Key is not (Key.Left or Key.Down or Key.Right or Key.Up)) return;
            var next = Array.IndexOf(Stops, draft) + (e.Key is Key.Right or Key.Up ? 1 : -1);
            slider.Value = Stops[Math.Clamp(next, 0, Stops.Length - 1)].Position;
            e.Handled = true;
        };
        return track;
    }
}
