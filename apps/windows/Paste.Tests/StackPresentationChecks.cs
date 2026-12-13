using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Paste.Tests;

internal static partial class Program
{
    private static void StackPresentationChecks(DesktopHost host, StackWindow window, Card text, Card color)
    {
        var stack = host.Stack;
        var original = host.Windows;
        var mode = host.Settings.PasteMode;
        var items = host.Engine.Query(new()).Items;
        var document = items.Single(c => c.Kind == "files");
        var picture = host.Engine.Capture(Sample(host.Engine, "") with { Data = LargePreviewImage(720, 405) }).Card!;
        var link = items.Single(c => c.Kind == "link");
        Border Face(int i) => (Border)window.Rows.Children[i];
        void Change(Task task, string name)
        {
            Until(() => task.IsCompleted, name);
            task.GetAwaiter().GetResult();
            Pump();
        }

        Change(host.SaveWindowsAsync(original with { Animations = false, Theme = "light" }), "Stack light theme");
        host.ToggleStack();
        Pump();
        Check(Math.Abs(window.ActualWidth - 316) < 1 && Math.Abs(window.ActualHeight - 104) < 1 &&
              Math.Abs(window.Viewport.ActualWidth - 296) < 1 && window.Empty.IsVisible &&
              window.Empty.Text == "按 Ctrl+C 开始收集", "Stack compact empty geometry");
        Check(window.Logo.Source is BitmapSource { PixelWidth: >= 64 } && window.Logo.ActualWidth == 20 &&
              window.TitleBar.ActualHeight == 52 && !window.Undo.IsHitTestVisible,
              "Stack high resolution mark, title and hidden undo");
        Picture(window, "stack-empty");
        stack.Pause();
        Pump();
        Check(window.Resume.IsVisible && window.Empty.Text.Contains("暂停") && !window.Manual.IsVisible,
              "paused empty state and resume affordance");
        Click(window.Resume);
        Check(stack.Running && !window.Resume.IsVisible, "resume from header");
        // History keeps Ctrl+V available to the search field, even in the private desktop.
        host.ShowPanel();
        var shortText = host.Engine.Capture(Sample(host.Engine, "周五下午三点，过一下新版设计。")).Card!;
        stack.Add([shortText, color, document, link, picture]);
        Until(() => Face(4).Child is Grid { Background: ImageBrush } &&
              Face(3).Child is StackLink { Revision: >= 0 }, "Stack thumbnail and link loaded");
        var web = (StackLink)Face(3).Child;
        web.Update("Windows 开发者中心", null);
        Pump(180);
        Check(Face(0).Child is TextBlock { FontSize: 14, TextWrapping: TextWrapping.Wrap } &&
              Face(0).Background == Appearance.Resource("StackHead") && Face(1).Background == Appearance.Resource("StackRow") &&
              Face(0).CornerRadius == new CornerRadius(13) && Face(0).Padding == new Thickness(12, 11, 32, 11) &&
              Face(0).Margin.Top == 0 && Face(1).Margin.Top == 7, "Stack native spacing, plain body, and highlighted head");
        Check(FindVisual<Border>(Face(1).Child) is { Width: 24, Height: 24, Background: SolidColorBrush swatch } &&
              swatch.Color == color.Metadata.Color!.Swatch, "Stack color swatch");
        Check(Face(2).Child is StackAttachment file && file.Headline.Text == "设计规范.pdf" &&
              file.Icon.ActualWidth == 26 && ((StackPanel)file.Children[1]).Children.OfType<TextBlock>().Last().Text == "PDF" &&
              Face(3).Child is StackLink site && site.Headline.Text.Length > 0 && site.Icon.ActualWidth == 26,
              "Stack document and site title, icon, and metadata");
        Check(Face(4).Child is Grid { Height: 99, Clip: RectangleGeometry { RadiusX: 11 } } tile &&
              Math.Abs(tile.ActualWidth - 284) < 1 && tile.Background is ImageBrush
                  { Stretch: Stretch.UniformToFill, AlignmentX: AlignmentX.Center, AlignmentY: AlignmentY.Center } &&
              Face(4).Padding == new Thickness(6), "Stack full-bleed cropped photo");
        Picture(window, "stack-light");
        Change(host.SaveWindowsAsync(original with { Animations = false, Theme = "dark" }), "Stack dark theme");
        Check(Face(0).Background == Appearance.Resource("StackHead") && Face(1).Background == Appearance.Resource("StackRow"),
              "theme change refreshes visible Stack surfaces");
        Picture(window, "stack-mixed");

        var first = stack.Entries[0].Token;
        var second = stack.Entries[1].Token;
        window.HoverAt(new(60, 12));
        Check(window.Remove.IsVisible && Math.Abs(Canvas.GetLeft(window.Remove) - 270) < 1 &&
              Canvas.GetTop(window.Remove) == 6, "Stack floating remove button stays inside row");
        window.UpdateLayout();
        Picture(window, "stack-hover");
        window.HoverAt(new(60, Face(0).ActualHeight + 3));
        Check(!window.Remove.IsVisible, "no remove target between rows");
        window.HoverAt(new(60, 12));
        Click(window.Remove);
        Pump();
        Check(stack.Entries[0].Token == second && window.Undo.IsEnabled && window.Undo.Opacity == 1, "remove by occurrence");
        Click(window.Undo);
        Pump();
        Check(stack.Entries[0].Token == first && !window.Undo.IsEnabled, "undo from header restores position");
        Check(window.DropPosition(first, 5) == null && window.DropPosition(second, 4) is { Index: 0, Line: 0 } &&
              window.DropPosition(first, VisualTreeHelper.GetOffset(Face(1)).Y + Face(1).ActualHeight - 1) is { Index: 1 },
              "drop positions use row midpoints and exclude source");
        Face(0).RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Right)
            { RoutedEvent = UIElement.PreviewMouseRightButtonUpEvent });
        Pump(160);
        var menu = PresentationSource.CurrentSources.OfType<HwndSource>()
            .Select(s => FindVisual<ContextMenu>(s.RootVisual))
            .Single(m => m?.PlacementTarget == Face(0) && m.IsOpen)!;
        Check(!Command(menu, "上移").IsEnabled && Command(menu, "移除").IsEnabled && !window.Remove.IsVisible,
              "Stack row menu reflects available directions");
        Picture(menu, "stack-row-menu");
        MenuKey(Command(menu, "下移"), Key.Enter);
        Check(stack.Entries[1].Token == first && stack.Entries[0].Token == second, "move row via context menu");
        stack.Pause();
        Pump();
        Check(window.Resume.IsVisible && !window.Manual.IsVisible && Face(0).Opacity == .62 &&
              Face(0).Background == Appearance.Resource("StackRow"), "pause dims all rows and removes head highlight");
        Picture(window, "stack-paused");
        Click(window.Resume);
        stack.End();
        host.Panel!.Dismiss();

        Change(host.SaveAsync(new { paste_mode = "copy_to_clipboard" }), "Stack copy-only mode");
        stack.Add([shortText, text]);
        Pump();
        Check(window.Manual.IsVisible && window.Manual.ActualHeight == 36 && !window.Next.IsVisible &&
              window.CopyHead.IsEnabled && !window.Feedback.IsVisible, "manual controls stay on one line");
        Click(window.CopyHead);
        Until(() => stack.Advance && window.Next.IsVisible, "first manual copy enables advance");
        Pump();
        Picture(window, "stack-manual");
        var version = Native.GetClipboardSequenceNumber();
        Check(window.CopyHead.IsEnabled && !stack.CanSend && !stack.CanSendAll, "manual repeat does not intercept Ctrl+V");
        Click(window.CopyHead);
        Until(() => stack.Request == null && Native.GetClipboardSequenceNumber() != version, "repeat manual head copy");
        Check(stack.Entries.Count == 2 && Clipboard.GetText() == shortText.PreviewText, "repeat keeps the same head");
        Click(window.Next);
        Check(stack.Entries.Count == 1 && stack.Entries[0].Card == text && !window.Next.IsVisible, "advance exactly once");
        Click(window.CopyHead);
        Until(() => stack.Advance && window.Next.IsVisible, "last manual copy");
        Click(window.Next);
        Pump();
        Check(window.Empty.Text == "已发送" && window.Undo.IsEnabled && !window.Manual.IsVisible,
              "completion message and undo without footer");
        Picture(window, "stack-complete");
        Click(window.Undo);
        Check(stack.Running && stack.Entries.Single().Card == text, "undo completion");
        stack.End();

        const string lines = "中文段落\r\n\r\nMixed 👩‍💻 text\n尾行\n";
        var offsets = StackText.BreakLines(lines, window.FontFamily.Source, 252, CancellationToken.None);
        var sample = new StackText(lines, offsets);
        Check(FindVisual<TextBlock>(sample)?.Text == lines.Replace("\r\n", "\n") &&
              offsets.Length == 5, "virtual text preserves empty lines, CRLF and emoji");
        var body = string.Concat(Enumerable.Repeat("设计评审记录：确认颜色、图标、行距和交互动效。\n", 100)) + "记录结束";
        var longCard = host.Engine.Capture(Sample(host.Engine, body)).Card!;
        Check(longCard.PreviewText.Length < body.Length, "long Stack sample requires a detail read");
        stack.Add([shortText, color]);
        Pump();
        stack.Add([longCard]);
        Until(() => Face(2).Child is StackText && Face(2).ActualHeight > 353,
              "Stack long text expands beyond summary inside one document");
        Pump(160);
        var top = VisualTreeHelper.GetOffset(Face(2)).Y;
        var bar = FindVisual<ScrollBar>(window.Scroll, "PART_VerticalScrollBar");
        Check(Math.Abs(window.Viewport.ActualHeight - 353) < 1 && Math.Abs(Face(2).ActualWidth - 296) < 1 &&
              bar is { IsVisible: true } && FindVisual<Thumb>(bar) is { ActualHeight: > 0 } &&
              Math.Abs(window.Scroll.VerticalOffset - top) < 1 && Face(2).RenderTransformOrigin.Y < .1,
              "oversize append anchors at first line, with overlay scrolling at full width");
        Picture(window, "stack-long");
        window.Scroll.ScrollToEnd();
        Pump();
        Check(window.Scroll.VerticalOffset > top + 353 &&
              Math.Abs(window.Scroll.VerticalOffset - window.Scroll.ScrollableHeight) < 1 &&
              FindVisual<TextBlock>(Face(2))?.Text.EndsWith("记录结束") == true,
              "single scrollbar reaches the end of long text");
        stack.End();
        Change(host.SaveAsync(new { paste_mode = mode }), "restore Stack paste mode");
        Change(host.SaveWindowsAsync(original), "restore Windows preferences");
        stack.Add([shortText, text]);
        Pump(250);
        Click(window.CloseButton);
        Check(stack.Phase == StackPhase.Closed && (!window.IsVisible || !window.IsHitTestVisible),
              "closing Stack disarms immediately");
        stack.Add([color]);
        Pump(310);
        Check(window.IsVisible && window.IsHitTestVisible && window.Opacity == 1 && window.Rows.Children.Count == 1 &&
              window.Scroll.VerticalOffset == 0 && window.Departures.Children.Count == 0, "reopening supersedes pending exit");
        Click(window.CloseButton);
        Until(() => !window.IsVisible && window.Rows.Children.Count == 0, "Stack closes and releases its rows");
        Console.WriteLine("PASS  Stack states, mixed content, hover, reorder, manual copy, long text and interrupted close");
    }

    private static void ProfileStack(DesktopHost host, StackWindow window)
    {
        var stack = host.Stack;
        var body = string.Concat(Enumerable.Repeat("一段很长的文字，需要在队列里保持滚动顺畅。", 6000)) + "最后一行";
        var longCard = host.Engine.Capture(Sample(host.Engine, body)).Card!;
        var color = host.Engine.Capture(Sample(host.Engine, "#697BF5")).Card!;
        stack.Add([color, color, color, color]);
        Pump(320);
        void SampleFrames(string name, Action action, int duration)
        {
            var watch = Stopwatch.StartNew();
            var frames = new List<double>();
            TimeSpan? prior = null;
            void Frame(object? sender, EventArgs args)
            {
                var time = ((RenderingEventArgs)args).RenderingTime;
                if (prior == time) return;
                frames.Add(watch.Elapsed.TotalMilliseconds);
                prior = time;
            }
            CompositionTarget.Rendering += Frame;
            try
            {
                action();
                var elapsed = watch.Elapsed.TotalMilliseconds;
                Pump(duration);
                var gaps = frames.Zip(frames.Prepend(0d), (a, b) => a - b).ToArray();
                Console.WriteLine($"PROFILE Stack {name} sync={elapsed:F2} ms, frames={frames.Count}, " +
                    $"largest gap={gaps.DefaultIfEmpty().Max():F2} ms, gaps over 25ms={gaps.Count(n => n > 25)}");
            }
            finally { CompositionTarget.Rendering -= Frame; }
        }
        SampleFrames("add", () => stack.Add([color]), 360);
        SampleFrames("reverse", stack.Reverse, 580);
        SampleFrames("remove", () => stack.Remove(stack.Entries[0].Token), 370);
        SampleFrames("long", () => stack.Add([longCard]), 630);
        Until(() => window.Scroll.ScrollableHeight > 10000, "background layout of a six-figure text sample", 15000);
        Check(window.Scroll.VerticalOffset < 300,
              "long text first lines remain in view during motion");
        SampleFrames("end", window.Scroll.ScrollToEnd, 280);
        var last = (Border)window.Rows.Children[^1];
        Check(FindVisual<TextBlock>(last)?.Text.EndsWith("最后一行") == true, "large virtual row reaches final text");
        SampleFrames("remove long", () =>
        {
            stack.Remove(stack.Entries[^1].Token);
            if (Appearance.Motion)
                Check(last.RenderTransformOrigin.Y > .9, "scrolled long row shrinks around the visible tail");
        }, 400);
        stack.Add([longCard]);
        stack.End();
        stack.Add([color]);
        Pump(280);
        Check(window.Rows.Children.Count == 1 && window.Scroll.ScrollableHeight == 0 &&
              FindVisual<TextBlock>(window.Rows)?.Text == color.PreviewText, "retired layout never repopulates a new session");
        stack.End();
    }
}
