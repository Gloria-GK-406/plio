namespace Paste;

internal sealed class Toast : Window
{
    private readonly TextBlock label = new()
    {
        FontSize = 14,
        FontWeight = FontWeights.Medium,
        TextAlignment = TextAlignment.Center,
        TextWrapping = TextWrapping.Wrap,
        MaxWidth = 400,
        Padding = new(18, 12, 18, 12)
    };
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromSeconds(2.6) };

    public Toast()
    {
        Title = "Paste";
        WindowStyle = WindowStyle.None;
        ResizeMode = ResizeMode.NoResize;
        ShowActivated = ShowInTaskbar = false;
        Topmost = true;
        Content = label;
        FontFamily = (FontFamily)FindResource("UI");
        SetResourceReference(ForegroundProperty, "Ink");
        SourceInitialized += (_, _) => Appearance.Overlay(this, true);
        timer.Tick += (_, _) => { timer.Stop(); Hide(); };
    }

    public void Present(string message, HistoryWindow? panel)
    {
        timer.Stop();
        label.Text = message;
        label.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        Position(panel);
        Show();
        timer.Start();
    }

    internal void Position(HistoryWindow? panel)
    {
        var frame = panel is { IsPresented: true } ? panel.RestingFrame : System.Drawing.Rectangle.Empty;
        var mouse = Forms.Cursor.Position;
        var point = frame.IsEmpty ? mouse : frame.Location;
        var area = Forms.Screen.FromPoint(point).WorkingArea;
        var scale = Native.Scale(point);
        var height = label.DesiredSize.Height + 4;
        Native.Position(this, area, scale, Math.Max(170, label.DesiredSize.Width + 12), height,
            frame.IsEmpty ? area.Top + area.Height * .15 : Math.Max(area.Top + 12 * scale, frame.Top - (height + 12) * scale));
    }
}
