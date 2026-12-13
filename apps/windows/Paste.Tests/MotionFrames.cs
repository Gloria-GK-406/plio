using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Paste.Tests;

internal static partial class Program
{
    // Optional visual regression evidence. Only paint the synthetic WPF trees
    // on the private test desktop. Never capture the screen or another HWND.
    private static void CaptureMotion(DesktopHost host, string folder, Pinboard work, Card color)
    {
        PrivateDesktop.Verify(PrivateDesktop.Desktop, empty: false);
        var panel = host.Panel!;
        var start = Stopwatch.StartNew();
        var writes = new List<Task>();
        var trace = new StringBuilder();
        var frames = new List<(string Name, double At)>();
        var matte = new SolidColorBrush(Color.FromRgb(174, 195, 218));
        var top = panel.PointToScreen(new()).Y;
        var scale = VisualTreeHelper.GetDpi(panel).DpiScaleY;
        Directory.CreateDirectory(folder);

        void Draw(DrawingContext draw, FrameworkElement view)
        {
            var p = view.PointToScreen(new());
            double x = view is StackWindow ? 691 : (p.X - panel.PointToScreen(new()).X) / scale + 31;
            double y = view is StackWindow ? 28 : 376 + (p.Y - top) / scale;
            var bounds = new Rect(Math.Round(x), Math.Round(y), view.ActualWidth, view.ActualHeight);
            var layer = new RenderTargetBitmap((int)bounds.Width, (int)bounds.Height, 96, 96, PixelFormats.Pbgra32);
            view.UpdateLayout();
            layer.Render(view);
            draw.PushClip(new RectangleGeometry(bounds, 8, 8));
            draw.DrawImage(layer, bounds);
            draw.Pop();
            trace.Append($" {view.GetType().Name} {bounds}");
        }

        void Frame()
        {
            double at = start.Elapsed.TotalSeconds;
            string name = $"frame-{frames.Count:D4}.png";
            var visual = new DrawingVisual();
            using (var draw = visual.RenderOpen())
            {
                draw.DrawRectangle(matte, null, new Rect(0, 0, 1024, 700));
                if (panel.IsVisible)
                {
                    Draw(draw, panel);
                    if (panel.FilterPicker.IsOpen && panel.FilterRoot.IsLoaded) Draw(draw, panel.FilterRoot);
                    foreach (var preview in Application.Current.Windows.OfType<PreviewWindow>().Where(p => p.IsVisible))
                        Draw(draw, preview);
                }
                foreach (var stack in Application.Current.Windows.OfType<StackWindow>().Where(s => s.IsVisible))
                    Draw(draw, stack);
            }
            var bitmap = new RenderTargetBitmap(1024, 700, 96, 96, PixelFormats.Pbgra32);
            bitmap.Render(visual);
            bitmap.Freeze();
            frames.Add((name, at));
            trace.AppendLine($" t={at:F4}");
            writes.Add(Task.Run(() => File.WriteAllBytes(Path.Combine(folder, name), Images.Encode(bitmap, new PngBitmapEncoder()))));
        }

        void Record(int duration, int hold)
        {
            var end = start.ElapsedMilliseconds + duration;
            // RenderTargetBitmap can see uncommitted base values between a
            // routed input event and WPF's next clock tick. Start at that tick.
            var first = new DispatcherFrame();
            void Ready(object? sender, EventArgs args) => first.Continue = false;
            var timeout = new DispatcherTimer(TimeSpan.FromMilliseconds(60), DispatcherPriority.Render,
                Ready, Dispatcher.CurrentDispatcher);
            CompositionTarget.Rendering += Ready;
            try { Dispatcher.PushFrame(first); }
            finally { CompositionTarget.Rendering -= Ready; timeout.Stop(); }
            while (start.ElapsedMilliseconds < end)
            {
                var next = start.ElapsedMilliseconds + 20;
                var loop = new DispatcherFrame();
                var timer = new DispatcherTimer(DispatcherPriority.Render);
                timer.Tick += (_, _) => { timer.Stop(); loop.Continue = false; };
                Frame();
                timer.Interval = TimeSpan.FromMilliseconds(Math.Max(1, next - start.ElapsedMilliseconds));
                timer.Start();
                Dispatcher.PushFrame(loop);
            }
            Frame();
            Pump(hold);
        }

        void KeyEvent(Key key) => RaiseKey(panel, key);
        void Board(string? id) => panel.Tabs.Children.OfType<BoardTab>().Single(b => b.BoardId == id)
            .RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        void Open()
        {
            host.ShowPanel();
            panel.Width = 962;
            panel.UpdateLayout();
        }

        panel.Dismiss();
        Pump(100);
        start.Restart();
        Frame();
        Pump(180);
        Open();
        Record(540, 400);
        KeyEvent(Key.Right);
        Record(290, 180);
        KeyEvent(Key.Space);
        Record(380, 400);
        KeyEvent(Key.Escape);
        Record(230, 120);
        Board(work.Id);
        Record(380, 240);
        Check(panel.BeginCardDrag(), "start sample board drag");
        panel.PreviewReorder(2);
        Record(330, 180);
        panel.EndCardDrag();
        Record(330, 210);
        Board(null);
        Record(380, 200);
        WithKeys(panel, () => Record(200, 400), Key.LeftAlt);
        WithKeys(panel, () => Record(200, 400), Key.LeftShift);
        WithKeys(panel, () => Record(200, 460), Key.LeftAlt, Key.LeftShift);
        Record(180, 140);

        Click((Button)panel.Tabs.Children[0]);
        Record(320, 230);
        Click(panel.FilterButton);
        Record(240, 520);
        var types = (System.Windows.Controls.Primitives.UniformGrid)panel.FilterSections.Children[1];
        Click((System.Windows.Controls.Primitives.ToggleButton)types.Children[0]);
        Record(320, 350);
        KeyEvent(Key.Escape);
        panel.SearchBox.Text = "Q";
        panel.SearchBox.CaretIndex = 1;
        Record(270, 430);
        KeyEvent(Key.Down);
        Record(130, 360);
        KeyEvent(Key.Enter);
        Record(310, 480);
        Click(panel.ReturnHistory);
        Record(290, 340);
        using (var clip = PrivateDesktop.Start(Environment.ProcessPath!, "--snip-fixture", PrivateDesktop.Desktop))
        {
            var (selector, document) = FindSnipWindows(clip);
            if (panel.IsActive) SendMessageW(Native.Handle(panel), 0x0006, 0, selector);
            panel.OutsidePress(selector, selector);
            SendMessageW(selector, 0x0010, 0, 0);
            Record(760, 320);
            Check(panel.FocusedCard?.Kind == "image", "record actual clipboard image arriving");
            SendMessageW(document, RepeatSnip, 0, 0);
            Record(700, 350);
            SendMessageW(document, 0x0010, 0, 0);
            Until(() => clip.HasExited, "sample capture completed");
        }
        var added = host.Engine.Capture(Sample(host.Engine, "设计评审记录已更新，请查收。"));
        panel.Refresh(arrival: added.Card!.Id, inserted: added.Inserted);
        Record(570, 280);
        var repeated = host.Engine.Capture(Sample(host.Engine, color.PreviewText) with { SourceAppName = color.SourceAppName });
        panel.Refresh(arrival: repeated.Card!.Id, inserted: repeated.Inserted);
        Record(570, 310);
        panel.SearchBox.Text = "评审";
        panel.SearchBox.CaretIndex = panel.SearchBox.Text.Length;
        Record(300, 350);
        KeyEvent(Key.Escape);
        Record(320, 220);
        host.Stack.Add([color]);
        Record(260, 150);
        host.Stack.Add([added.Card!]);
        Record(330, 170);
        host.Stack.Add([host.Engine.Query(new(work.Id)).Items.First()]);
        Record(340, 240);
        host.Stack.Reverse();
        Record(520, 180);
        host.Stack.Remove(host.Stack.Entries[0].Token);
        Record(410, 210);
        host.Stack.Restore();
        Record(390, 270);
        host.Stack.End();
        host.TogglePanel();
        Record(240, 180);
        var dark = host.SaveWindowsAsync(host.Windows with { Theme = "dark" });
        Until(() => dark.IsCompletedSuccessfully, "dark sample");
        Open();
        Record(550, 320);
        KeyEvent(Key.Right);
        Record(300, 240);
        host.TogglePanel();
        Record(260, 100);
        Task.WaitAll([.. writes]);
        var list = new StringBuilder("ffconcat version 1.0\n");
        for (int i = 0; i < frames.Count; i++)
        {
            var duration = i + 1 < frames.Count ? frames[i + 1].At - frames[i].At : .3;
            list.AppendLine($"file {frames[i].Name}").AppendLine("duration " + duration.ToString("F5", CultureInfo.InvariantCulture));
        }
        list.AppendLine($"file {frames[^1].Name}");
        File.WriteAllText(Path.Combine(folder, "trace.txt"), trace.ToString());
        File.WriteAllText(Path.Combine(folder, "frames.ffconcat"), list.ToString());
        Console.WriteLine($"PASS  {frames.Count} timed WPF motion frames");
    }
}
