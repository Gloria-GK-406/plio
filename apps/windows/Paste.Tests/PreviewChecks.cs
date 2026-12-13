using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Paste.Tests;

internal static partial class Program
{
    private static byte[] LargePreviewImage(int width, int height)
    {
        var pixels = new int[width * height];
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
                pixels[y * width + x] = (x * 255 / width << 16) | (y * 255 / height << 8) | ((x / 64 ^ y / 64) % 2 * 127 + 96);
        return Images.Encode(BitmapSource.Create(width, height, 96, 96, PixelFormats.Bgr32, null, pixels, width * 4),
            new PngBitmapEncoder());
    }

    private static void PreviewChecks(DesktopHost host)
    {
        var engine = host.Engine;
        var singleLine = string.Concat(Enumerable.Repeat("一段很长的文字，需要在预览中换行。", 7000)) + "预览结束";
        string boundary = new string('人', 767) + "👩‍💻" + new string('文', 780);
        var chunks = PreviewPane.TextBlocks(boundary);
        Check(chunks.Length >= 2 && chunks[0].EndsWith("👩‍💻") && string.Concat(chunks) == boundary,
            "long preview preserves grapheme clusters");
        var lines = "标题\r\n\r\n" + new string('行', 730) + "\r\n" + new string('字', 90);
        Check(string.Join("\r\n", PreviewPane.TextBlocks(lines)) == lines, "preserve paragraph and empty line boundaries");
        Check(PreviewPane.DecodeWidth(3000, 9000, 1200, 600) == 200 &&
              PreviewPane.DecodeWidth(3840, 2160, 960, 650) == 960 &&
              PreviewPane.DecodeWidth(240, 180, 1200, 600) == 240, "preview decoding fits both axes without upscaling");

        for (int i = 1; i <= 6; i++) engine.Capture(Sample(engine, $"归档资料 {i}"));
        using var local = new Scratch();
        var currentFile = Path.Combine(local.Path, "摘录.txt");
        File.WriteAllText(currentFile, "test");
        var swatch = engine.Capture(Sample(engine, "#4B6FE8")).Card!;
        var document = engine.Capture(Sample(engine, "") with
        {
            Files = [currentFile, Path.Combine(local.Path, "已移走.txt")]
        }).Card!;
        var picture = engine.Capture(Sample(engine, "") with { Data = LargePreviewImage(3840, 2160) }).Card!;
        var large = engine.Capture(Sample(engine, singleLine)).Card!;
        var shortText = engine.Capture(Sample(engine, "设计评审\r\n\r\n周五下午三点，我们在会议室一起过一下新版设计。")).Card!;
        GeometryChecks(picture, shortText);
        host.ShowPanel();
        var panel = host.Panel!;
        panel.Width = 1190;
        Until(() => panel.FocusedCard?.Id == shortText.Id && panel.VisibleCards.Any(c => c.Card.Id == picture.Id),
            "preview sample cards ready");
        Pump(400);

        static PreviewWindow Current() => Application.Current.Windows.OfType<PreviewWindow>().Single();
        int resizes = 0;
        HwndSource? watched = null;
        nint WatchSize(nint hwnd, int msg, nint w, nint l, ref bool handled)
        {
            if (msg == 5) resizes++;
            return 0;
        }
        PreviewWindow Open(Card card)
        {
            panel.Selection.Single(card.Id);
            panel.Hover(null);
            // A new card can require different bounds. Only monitor resizing
            // after placement, throughout each animation and detail load.
            watched?.RemoveHook(WatchSize);
            RaiseKey(panel, Key.Space);
            var view = Current();
            var source = (HwndSource)PresentationSource.FromVisual(view)!;
            Check(watched == null || watched == source, "reuse the same native preview window across different cards");
            watched = source;
            watched.AddHook(WatchSize);
            return view;
        }
        void ClosePreview()
        {
            RaiseKey(panel, Key.Escape);
            Until(() => !Current().IsVisible, "preview retires", 1000);
            Check(Current().Content == null && Current().Title == "" && Current().OwnedWindows.Count == 0 &&
                  FindVisual<PreviewPane>(Current()) == null,
                "the hidden window retains no card or web content");
        }

        var preview = Open(shortText);
        var surface = (Grid)preview.Content;
        var transform = (ScaleTransform)surface.RenderTransform;
        var origin = preview.PointToScreen(new());
        Check((Native.GetWindowLongPtrW(Native.Handle(preview), -20) & 0x08000000) != 0,
            "preview does not activate");
        if (Appearance.Motion)
        {
            // Background test timers can be starved on a software renderer.
            // Stop the dispatcher at the first frame that meets the condition.
            void AtFrame(Func<bool> condition, string reason)
            {
                var frame = new DispatcherFrame();
                var deadline = new DispatcherTimer(DispatcherPriority.Normal) { Interval = TimeSpan.FromSeconds(1) };
                deadline.Tick += (_, _) => frame.Continue = false;
                void OnFrame(object? sender, EventArgs e)
                {
                    if (condition()) frame.Continue = false;
                }
                CompositionTarget.Rendering += OnFrame;
                deadline.Start();
                try { Dispatcher.PushFrame(frame); }
                finally
                {
                    deadline.Stop();
                    CompositionTarget.Rendering -= OnFrame;
                }
                Check(condition(), reason);
            }
            AtFrame(() => transform.ScaleX is > .45 and < 1, "intermediate opening frame");
            Check(transform.ScaleX is > .18 and < 1 && transform.ScaleX == transform.ScaleY &&
                  surface.CacheMode is BitmapCache, "surface zooms uniformly at fixed window size");
            var pivot = new Point(surface.ActualWidth * surface.RenderTransformOrigin.X, surface.ActualHeight);
            var fixedTip = surface.PointToScreen(pivot);
            CheckTip(panel, preview);
            var card = panel.VisibleCards.Single(c => c.Card.Id == shortText.Id);
            Check(Math.Abs(fixedTip.X - card.PointToScreen(new(card.ActualWidth / 2, 0)).X) < 2,
                "preview scales from the selected card");
            Picture(preview, "preview-opening");
            var beforeExit = transform.ScaleX;
            var opacity = surface.Opacity;
            RaiseKey(panel, Key.Escape);
            Check(transform.ScaleX == beforeExit && surface.Opacity == opacity, "no jump before first exit tick");
            AtFrame(() => transform.ScaleX > .18 && transform.ScaleX < beforeExit - .03, "intermediate closing frame");
            var midExit = transform.ScaleX;
            opacity = surface.Opacity;
            RaiseKey(panel, Key.Space);
            Check(transform.ScaleX == midExit && surface.Opacity == opacity, "no jump before first reopening tick");
            AtFrame(() => transform.ScaleX > midExit && transform.ScaleX < 1, "intermediate reopening frame");
            Check(ReferenceEquals(Current(), preview) && transform.ScaleX >= midExit - .01 &&
                  (fixedTip - surface.PointToScreen(pivot)).Length < 1, "reverse without changing pivot");
        }
        Until(() => surface.CacheMode == null && transform.ScaleX == 1 && surface.Opacity == 1, "sharp preview restored");
        Check(preview.PointToScreen(new()) == origin, "outer preview window stays put");
        if (Appearance.Motion)
        {
            RaiseKey(panel, Key.Escape);
            RaiseKey(panel, Key.Space);
            Check(preview == Current() && surface.Opacity == 1 && transform.ScaleX == 1 &&
                  surface.CacheMode == null, "reversing within one frame keeps the settled preview");
        }
        Picture(preview, "preview-text");
        PreviewScene(panel, preview, "preview-card");
        ClosePreview();

        preview = Open(large);
        Until(() => FindVisual<ItemsControl>(preview) != null, "long text first frame");
        var content = FindVisual<ItemsControl>(preview)!;
        Until(() => content.Items.Count > 100, "full long text available");
        Pump(80);
        var list = FindVisual<VirtualizingStackPanel>(content)!;
        var scroll = FindVisual<ScrollViewer>(content)!;
        Check(string.Concat(content.Items.Cast<string>()) == singleLine && list.Children.Count < 10 &&
              scroll.ScrollableHeight > 0, "long text stays complete and only visible blocks are realized");
        Picture(preview, "preview-long");
        scroll.ScrollToEnd();
        Until(() => content.ItemContainerGenerator.ContainerFromIndex(content.Items.Count - 1) != null,
            "scroll to last text block");
        Check(list.Children.Count < 10 && ((string)content.Items[^1]).EndsWith("预览结束"), "last line and recycling");
        ClosePreview();

        preview = Open(picture);
        Until(() => FindVisual<Image>(preview) != null, "image first frame");
        var image = FindVisual<Image>(preview)!;
        Until(() => image.Source is BitmapSource { PixelWidth: > 480 } && ((Grid)preview.Content).CacheMode == null,
            "large preview upgrades from thumbnail to fitted image");
        var bitmap = (BitmapSource)image.Source;
        var dpi = VisualTreeHelper.GetDpi(preview).DpiScaleX;
        Check(bitmap.PixelWidth <= image.ActualWidth * dpi + 2 && bitmap.PixelHeight <= image.ActualHeight * dpi + 2,
            "4K bitmap matches actual preview pixels");
        Picture(preview, "preview-image");
        ScrollPreview(panel, preview);
        Check(resizes == 0, "no WM_SIZE while opening, reversing, loading or dismissing previews");

        Open(picture);
        RaiseKey(panel, Key.Escape);
        preview = Open(shortText);
        Pump(350);
        Check(preview == Current() && FindVisual<Image>(preview) == null &&
              FindVisual<ItemsControl>(preview)!.Items.Cast<string>().Single() == shortText.PreviewText,
            "late decoded image cannot overwrite replacement selection");
        ClosePreview();

        preview = Open(document);
        Until(() => FindVisual<TextBlock>(preview, "FileStatus") != null, "file detail rows ready");
        var files = FindVisual<ItemsControl>(preview)!;
        var present = FindVisual<TextBlock>(files.ItemContainerGenerator.ContainerFromIndex(0), "FileStatus");
        var missing = FindVisual<TextBlock>(files.ItemContainerGenerator.ContainerFromIndex(1), "FileStatus");
        Check(present?.Text == "存在" && missing?.Text == "已失效" &&
              FindVisual<Button>(preview, "OpenExternal")!.IsEnabled, "file status per item and Explorer action");
        Picture(preview, "preview-files");
        ClosePreview();

        preview = Open(swatch);
        Until(() => ((Grid)preview.Content).CacheMode == null, "swatch ready");
        var values = FindVisual<WrapPanel>(preview)!.Children.OfType<Button>().ToArray();
        Check(values.Length == 3 && values[0].Content.Equals("#4B6FE8"), "HEX, RGB and HSL actions");
        Picture(preview, "preview-swatch");
        Click(values[1]);
        Until(() => Clipboard.GetText() == (string)values[1].Content, "copy selected color format");
        Check(Clipboard.ContainsData("com.paste.app.self-origin") && preview.IsVisible,
              "copy does not recapture the color or dismiss the preview");
        ClosePreview();

        var original = host.Windows;
        var disabled = host.SaveWindowsAsync(original with { Animations = false, Theme = "dark" });
        Until(() => disabled.IsCompletedSuccessfully, "disable preview motion");
        panel.Selection.Single(shortText.Id);
        panel.Selection.Toggle(large.Id);
        RaiseKey(panel, Key.Space);
        preview = Current();
        var merged = FindVisual<ItemsControl>(preview);
        Check(merged != null, "reused window shows merged text immediately without motion");
        Check(((Grid)preview.Content).CacheMode == null && ((Grid)preview.Content).Opacity == 1 &&
              ((Grid)preview.Content).RenderTransform.Value.IsIdentity, "reduced motion opens immediately");
        Until(() => merged!.Items.Count > 100, "merged text complete");
        Check((string)merged!.Items[0] == shortText.PreviewText,
            "merged preview retains selection order");
        Pump();
        Picture(preview, "preview-merged-dark");
        RaiseKey(panel, Key.Escape);
        Check(!preview.IsVisible, "reduced motion closes immediately");
        watched?.RemoveHook(WatchSize);
        var restored = host.SaveWindowsAsync(original);
        Until(() => restored.IsCompletedSuccessfully, "restore after reduced preview");
        panel.Selection.Single(picture.Id);
        RaiseKey(panel, Key.Space);
        var previous = preview.Pane!;
        Check(previous.Active, "an image is opening before the history panel closes");
        panel.Dismiss();
        Check(!preview.IsVisible && preview.Content == null && preview.Title.Length == 0,
            "closing history cancels the preview and clears the hidden window");
        host.ShowPanel();
        Until(() => panel.FocusedCard != null && panel.VisibleCards.Count > 0, "history restored without its old preview");
        Check(!preview.IsVisible, "reopening the owner does not restore the old image");
        panel.Selection.Single(shortText.Id);
        RaiseKey(panel, Key.Space);
        var replacement = Current().Pane;
        previous.CloseNow();
        Pump(350);
        Check(preview == Current() && replacement != previous && replacement is { Active: true } &&
              preview.IsVisible && FindVisual<ItemsControl>(preview)?.Items.Cast<string>().Single() == shortText.PreviewText,
            "late work from a previous session cannot affect the new preview");
        panel.Dismiss();
        Console.WriteLine("PASS  fixed preview window, reversal, long text virtualization, fitted image and reduced motion");
    }

    // Optional timing run. Use real WPF layout and key handling but no screen
    // captures during the sample. Rendering callbacks are not physical GPU frames.
    private static void ProfilePreview(DesktopHost host)
    {
        var engine = host.Engine;
        var color = engine.Capture(Sample(engine, "#697BF5")).Card!;
        var image = engine.Capture(Sample(engine, "") with { Data = LargePreviewImage(3840, 2160) }).Card!;
        var longText = engine.Capture(Sample(engine, string.Concat(Enumerable.Repeat("一段很长的文字，需要在预览中换行。", 7000)))).Card!;
        var text = engine.Capture(Sample(engine, "预览演示\r\n\r\n周五下午三点，我们在会议室一起过一下新版设计。")).Card!;
        host.ShowPanel();
        var panel = host.Panel!;
        Until(() => panel.VisibleCards.Count >= 4 && panel.FocusedCard?.Id == text.Id, "preview timing samples ready");
        Pump(500);
        Console.WriteLine($"PROFILE scale={VisualTreeHelper.GetDpi(panel).DpiScaleX} software={RenderOptions.ProcessRenderMode} acrylicSupported={Appearance.SupportsAcrylic}");
        foreach (var (name, card) in new[] { ("text", text), ("color", color), ("4K", image), ("long", longText) })
        {
            panel.Selection.Single(card.Id);
            panel.Hover(null);
            Pump(240);
            for (int i = 0; i < 4; i++)
            {
                var clock = new Stopwatch();
                int sizes = 0, layout = 0;
                var frames = new List<double>();
                var steps = new List<double>();
                ScaleTransform? scale = null;
                double lastScale = 0;
                TimeSpan last = TimeSpan.MinValue;
                void Frame(object? sender, EventArgs e)
                {
                    var now = ((RenderingEventArgs)e).RenderingTime;
                    if (now == last) return;
                    last = now;
                    var time = clock.Elapsed.TotalMilliseconds;
                    frames.Add(time);
                    if (scale == null || lastScale == scale.ScaleX) return;
                    lastScale = scale.ScaleX;
                    steps.Add(time);
                }
                nint Track(nint hwnd, int msg, nint w, nint l, ref bool handled)
                {
                    if (msg == 5) sizes++; // WM_SIZE after initial window placement
                    return 0;
                }
                void Report(string action, double input)
                {
                    var gaps = frames.Zip(frames.Prepend(0d), (end, start) => end - start).ToArray();
                    var gap = gaps.DefaultIfEmpty().Max();
                    var end = frames.Count == 0 ? 0 : frames[Array.IndexOf(gaps, gap)];
                    var movingGap = steps.Zip(steps.Prepend(0d), (right, left) => right - left).DefaultIfEmpty().Max();
                    Console.WriteLine($"PROFILE {name} {i} {action} sync={input:F2} first={frames.FirstOrDefault():F2} " +
                        $"gap={gap:F2} stalls={gaps.Count(g => g > 25)} frames={frames.Count} sizes={sizes} layouts={layout} " +
                        $"gapAt={end - gap:F2} steps={steps.Count} movingGap={movingGap:F2}");
                    sizes = layout = 0;
                    frames.Clear();
                    steps.Clear();
                }
                CompositionTarget.Rendering += Frame;
                try
                {
                    clock.Restart();
                    RaiseKey(panel, Key.Space);
                    var input = clock.Elapsed.TotalMilliseconds;
                    var popup = Application.Current.Windows.OfType<PreviewWindow>().Single();
                    scale = (ScaleTransform)((Grid)popup.Content).RenderTransform;
                    lastScale = scale.ScaleX;
                    var source = (HwndSource)PresentationSource.FromVisual(popup)!;
                    source.AddHook(Track);
                    void OnLayout(object? sender, EventArgs args) => layout++;
                    popup.LayoutUpdated += OnLayout;
                    Pump(350);
                    Report("show", input);
                    Check(popup.IsVisible, "profile preview shown");
                    clock.Restart();
                    RaiseKey(panel, Key.Escape);
                    input = clock.Elapsed.TotalMilliseconds;
                    Pump(215);
                    Report("hide", input);
                    Check(!popup.IsVisible, "profile preview hidden");
                    source.RemoveHook(Track);
                    popup.LayoutUpdated -= OnLayout;
                }
                finally { CompositionTarget.Rendering -= Frame; }
            }
        }
        panel.Dismiss();
        panel.Close();
    }
}
