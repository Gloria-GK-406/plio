using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace Paste.Tests;

internal static partial class Program
{
    [DllImport("user32")] private static extern int GetWindowRgnBox(nint window, out System.Drawing.Rectangle bounds);

    private static bool WebViewportClipped(WebView2 browser) =>
        GetWindowRgnBox(Native.Handle(Window.GetWindow(browser)!), out _) == 1; // NULLREGION

    // A real navigation, including a redirect and a subresource that does not
    // finish until the test releases it. No external website or user session.
    private sealed class PreviewSite : IDisposable
    {
        // Allow a cold WebView2 start and the app's own 20-second navigation timeout.
        public const int TimeoutMs = 30_000;
        private readonly TcpListener server = new(IPAddress.Loopback, 0);
        private readonly CancellationTokenSource stop = new();
        public readonly TaskCompletionSource Finish = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Requested = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Break = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public string Url { get; }
        public string Broken => Url.Replace("/start", "/broken");
        public PreviewSite()
        {
            server.Start();
            Url = $"http://127.0.0.1:{((IPEndPoint)server.LocalEndpoint).Port}/start";
            _ = Serve(stop.Token);
        }
        private async Task Serve(CancellationToken cancel)
        {
            try
            {
                while (!cancel.IsCancellationRequested)
                    _ = Respond(await server.AcceptTcpClientAsync(cancel), cancel);
            }
            catch (Exception) when (cancel.IsCancellationRequested) { }
        }
        private async Task Respond(TcpClient client, CancellationToken cancel)
        {
            using (client)
            try
            {
                using var stream = client.GetStream();
                using var reader = new StreamReader(stream, Encoding.ASCII, false, 1024, true);
                var path = (await reader.ReadLineAsync(cancel))?.Split(' ').ElementAtOrDefault(1);
                while (await reader.ReadLineAsync(cancel) is { Length: > 0 }) { }
                if (path is "/start" or "/page" or "/slow" or "/broken")
                    Console.WriteLine($"WEB   local preview request {path}");
                if (path == "/slow")
                {
                    Requested.TrySetResult();
                    await Finish.Task.WaitAsync(cancel);
                }
                if (path == "/broken")
                {
                    await Break.Task.WaitAsync(cancel);
                    return; // real transport error, not a server-supplied error document
                }
                var status = path == "/start" ? "302 Found\r\nLocation: /page" : "200 OK";
                var content = path == "/page"
                    ? """
                    <!doctype html><meta charset=utf-8><title>Paste Web</title>
                    <script>const initialWidth = innerWidth</script>
                    <style>
                    body {margin:0;background:#faf9f5;color:#173d39;font:16px/1.7 "Microsoft YaHei",sans-serif}
                    header {padding:20px 40px;background:#184946;color:white;font-weight:bold}
                    main {max-width:580px;margin:44px auto;padding:0 40px;min-height:1100px}
                    h1 {font-size:34px;margin:10px 0 16px} small {color:#486d6a;letter-spacing:0.1em}
                    p {color:#405553} hr {border:0;border-top:1px solid #ccd6d3;margin:32px 0}
                    </style>
                    <header>Paste　 /　 使用手册</header><main>
                    <small>剪贴板历史　 /　 01</small><h1>预览剪贴板内容</h1>
                    <p>选择一张卡片，按空格键展开预览。在网页上滚动可以继续阅读。</p>
                    <hr><h2>浏览其他卡片</h2>
                    <p>横向滚动历史列表时，预览会跟随选中的卡片移动。按 Esc 返回历史列表。</p>
                    <img src=/slow hidden></main>
                    """
                    : "";
                var response = $"HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n{content}";
                await stream.WriteAsync(Encoding.UTF8.GetBytes(response), cancel);
            }
            catch (IOException) { }
            catch (OperationCanceledException) { }
        }
        public void Dispose()
        {
            stop.Cancel();
            server.Stop();
            stop.Dispose();
        }
    }

    private static BitmapSource CapturePage(CoreWebView2 page)
    {
        using var stream = new MemoryStream();
        var capture = page.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, stream);
        Until(() => capture.IsCompleted, "paint the test page");
        capture.GetAwaiter().GetResult();
        var bitmap = Images.Decode(stream.ToArray());
        var pixels = new FormatConvertedBitmap(bitmap, PixelFormats.Bgra32, null, 0);
        byte[] color = new byte[4];
        pixels.CopyPixels(new Int32Rect(10, 10, 1, 1), color, 4, 0);
        Check(Math.Abs(color[2] - 24) < 3 && Math.Abs(color[1] - 73) < 3 && Math.Abs(color[0] - 70) < 3,
            $"redirected document painted before last resource ({Convert.ToHexString(color)})");
        return bitmap;
    }

    private static void LinkPreviewChecks(DesktopHost host)
    {
        if (!WebViewAvailable("link preview")) return;
        using var site = new PreviewSite();
        var engine = host.Engine;
        var link = engine.Capture(Sample(engine, site.Url)).Card!;
        var broken = engine.Capture(Sample(engine, site.Broken)).Card!;
        engine.Capture(Sample(engine, "阅读清单"));
        engine.Capture(Sample(engine, "周五下午三点开会"));
        Check(link.Kind == "link", "link preview recognizes URL");
        void SetPreviews(bool enabled)
        {
            var saved = host.SaveAsync(new { link_previews = enabled });
            Until(() => saved.IsCompletedSuccessfully && host.Settings.LinkPreviews == enabled, "save website preference");
        }
        SetPreviews(true);
        host.ShowPanel();
        var panel = host.Panel!;
        panel.Width = 1190;
        Until(() => panel.VisibleCards.Any(v => v.Card.Id == link.Id), "web card ready");
        Pump(380);
        PreviewWindow Open(Card item)
        {
            panel.Selection.Single(item.Id);
            panel.Hover(null);
            Pump(230);
            RaiseKey(panel, Key.Space);
            return Application.Current.Windows.OfType<PreviewWindow>().Single();
        }
        static WebView2? Browser(PreviewWindow popup) =>
            popup.OwnedWindows.OfType<Window>().Select(w => FindVisual<WebView2>(w)).FirstOrDefault();
        bool exited = false;
        CoreWebView2Environment? environment = null;
        void WaitForBrowser()
        {
            var timeout = Environment.TickCount64 + 10000;
            while (environment != null && !exited && Environment.TickCount64 < timeout) Pump(50);
            environment = null;
            exited = false;
        }
        void Close(PreviewWindow popup)
        {
            RaiseKey(panel, Key.Escape);
            Until(() => !popup.IsVisible, "close active link preview");
            Check(popup.Content == null && popup.Title == "" && popup.OwnedWindows.Count == 0,
                "the reusable window releases the link, title and browser host");
            WaitForBrowser();
        }
        try
        {
            var preview = Open(link);
            var loading = FindVisual<Border>(preview, "PreviewWebLoading");
            Check(loading != null && FindVisual<ScrollViewer>(preview) == null,
                "the first link frame shows only a loading indicator, without a summary");
            Until(() => Browser(preview)?.CoreWebView2?.DocumentTitle == "Paste Web", "redirected page", PreviewSite.TimeoutMs);
            var web = Browser(preview)!;
            var core = web.CoreWebView2;
            environment = core.Environment;
            environment.BrowserProcessExited += (_, _) => exited = true;
            Until(() => site.Requested.Task.IsCompleted && web.IsVisible && web.ActualWidth > 300,
                "show document while resource still pending", PreviewSite.TimeoutMs);
            Pump(240);
            Check(!WebViewportClipped(web) && !loading!.IsLoaded && FindVisual<Border>(preview, "PreviewWebLoading") == null,
                "committed document removes the loading indicator before late resources finish");
            var width = core.ExecuteScriptAsync("initialWidth === innerWidth && innerWidth > 300");
            Until(() => width.IsCompleted, "query first document layout");
            Check(width.GetAwaiter().GetResult() == "true", "document starts at its full preview width");
            Check(core.Profile.IsInPrivateModeEnabled && core.Settings.UserAgent.Contains("Chrome/") &&
                  core.Settings.UserAgent.Contains("Edg/"), "private preview keeps a versioned browser identity");
            var button = FindVisual<Button>(preview, "OpenExternal")!;
            Check((string)button.Content == LinkDisplay.BrowserTitle("http"), "button follows default HTTP browser");
            Console.WriteLine($"WEB   {button.Content}, {web.ActualWidth} x {web.ActualHeight}");
            var snapshot = CapturePage(core);
            var strip = (ScrollViewer)panel.Deck.Template.FindName("CardScroll", panel.Deck);
            // At a screen edge only the arrow follows the card. Center the
            // travel interval so this test exercises movement of both HWNDs.
            const double travel = 85;
            var work = System.Windows.Forms.Screen.FromHandle(Native.Handle(panel)).WorkingArea;
            var dpi = VisualTreeHelper.GetDpi(panel).DpiScaleX;
            var center = work.Left + work.Width / 2d;
            var offset = Math.Max(0, Math.Round(strip.HorizontalOffset + (CheckTip(panel, preview).X - center) / dpi - travel / 2));
            strip.ScrollToHorizontalOffset(offset);
            Until(() => Math.Abs(strip.HorizontalOffset - offset) <= .5, "position link away from screen edges");
            PreviewScene(panel, preview, "preview-web", snapshot, web);
            var start = CheckTip(panel, preview);
            var initial = web.PointToScreen(new());
            var relative = initial - preview.PointToScreen(new());
            strip.ScrollToHorizontalOffset(offset + travel);
            Until(() => Math.Abs(strip.HorizontalOffset - offset - travel) <= .5, "horizontal scroll with live web view");
            var moved = CheckTip(panel, preview);
            var current = web.PointToScreen(new());
            Check((current - initial).Length > 20 && ((current - initial) - (moved - start)).Length < 2 &&
                  (current - preview.PointToScreen(new()) - relative).Length < 2,
                $"web page and pointer follow the card together (page {initial} -> {current}, tip {start} -> {moved}, work area {work})");
            if (Appearance.Motion)
            {
                RaiseKey(panel, Key.Escape);
                RaiseKey(panel, Key.Space);
                Until(() => web.IsVisible, "reopen live web page");
                Check(web.CoreWebView2 == core && (web.PointToScreen(new()) - current).Length < 2,
                    "reverse without reloading or moving the page");
            }
            site.Finish.TrySetResult();
            var scroll = core.ExecuteScriptAsync("window.scrollTo(0, 240); window.scrollY");
            Until(() => scroll.IsCompleted, "scroll in web preview");
            Check(scroll.GetAwaiter().GetResult() == "240", "preview retains full scrollable web document");
            Pump(140);
            var hwnd = Native.Handle(Window.GetWindow(web)!);
            Check(SendMessageW(hwnd, 0x21, hwnd, 0x02010001) == 4, "passive web preview consumes the left press");
            if (Appearance.Motion)
            {
                Until(() => !preview.IsVisible || ((Grid)preview.Content).CacheMode != null, "preview click retires");
                var exit = FindVisual<Image>(preview, "PreviewWebFrame");
                if (exit?.Source is BitmapSource frame)
                {
                    var bytes = new byte[4];
                    new FormatConvertedBitmap(frame, PixelFormats.Bgra32, null, 0)
                        .CopyPixels(new Int32Rect(10, 10, 1, 1), bytes, 4, 0);
                    Check(bytes[2] > 230 && bytes[1] > 230 && bytes[0] > 230,
                        "exit uses current scroll position instead of the old page header");
                    Console.WriteLine("WEB   retained the scrolled viewport for the exit animation");
                    Picture(preview, "preview-web-closing");
                }
                else Console.WriteLine("WEB   capture missed budget, retiring with link summary");
            }
            Until(() => !preview.IsVisible, "passive click closes webpage preview");
            Check(preview.Content == null && preview.OwnedWindows.Count == 0,
                "passive dismissal releases the web viewport and its window");
            WaitForBrowser();
            preview = Open(broken);
            Until(() => Browser(preview)?.CoreWebView2 != null, "start broken page", PreviewSite.TimeoutMs);
            environment = Browser(preview)!.CoreWebView2.Environment;
            environment.BrowserProcessExited += (_, _) => exited = true;
            loading = FindVisual<Border>(preview, "PreviewWebLoading")!;
            Check(loading is { IsHitTestVisible: false, ActualWidth: > 80 and < 220, ActualHeight: > 24 and < 80 } &&
                  FindVisual<TextBlock>(loading)?.Text == "正在加载 127.0.0.1…" &&
                  FindVisual<ScrollViewer>(preview) == null && Browser(preview) is { ActualWidth: > 300 } waiting &&
                  WebViewportClipped(waiting),
                "slow link keeps one compact loader visible with no browser or summary covering it");
            var pane = preview.Pane!;
            var midpoint = loading.TranslatePoint(new(loading.ActualWidth / 2, loading.ActualHeight / 2), pane);
            var y = (pane.ActualHeight - PreviewGeometry.ArrowHeight + PreviewGeometry.Header - PreviewGeometry.Footer) / 2;
            Check(Math.Abs(midpoint.X - pane.ActualWidth / 2) < 1 && Math.Abs(midpoint.Y - y) < 1,
                "loader is centered in the viewport, excluding the toolbar, footer and pointer");
            var spin = FindVisual<Image>(loading)?.RenderTransform as RotateTransform;
            if (Appearance.Motion)
            {
                var angle = spin!.Angle;
                Until(() => spin.Angle != angle, "small loading spinner advances");
                var pending = Browser(preview);
                RaiseKey(panel, Key.Escape);
                RaiseKey(panel, Key.Space);
                Until(() => pane.Active && pane.CacheMode == null, "reverse dismissal of a pending web preview");
                Check(loading.IsLoaded && Browser(preview) == pending && WebViewportClipped(pending!),
                    "reopening a pending preview keeps one loader and one in-flight page");
            }
            else Check(spin == null, "loading requires no motion");
            PreviewScene(panel, preview, "preview-web-loading");
            site.Break.TrySetResult();
            Until(() => FindVisual<TextBlock>(preview, "PreviewMessage")?.Text.StartsWith("无法加载网页预览") == true &&
                Browser(preview) == null, "failed page falls back to a readable link", 10000);
            Check(FindVisual<Button>(preview, "OpenExternal")!.IsEnabled, "browser action remains available");
            Until(() => !loading.IsLoaded && spin?.HasAnimatedProperties != true, "failure stops the loading animation");
            PreviewScene(panel, preview, "preview-web-fallback");
            Close(preview);
            var original = host.Windows;
            var reduced = host.SaveWindowsAsync(original with { Animations = false, Theme = "light" });
            Until(() => reduced.IsCompletedSuccessfully, "disable motion for a light link preview");
            preview = Open(link);
            loading = FindVisual<Border>(preview, "PreviewWebLoading")!;
            Check(loading != null && FindVisual<Image>(loading) == null &&
                  FindVisual<TextBlock>(loading)?.Text == "正在加载 127.0.0.1…",
                "reduced motion shows a static status with the same domain");
            PreviewScene(panel, preview, "preview-web-loading-reduced");
            Close(preview);
            var restored = host.SaveWindowsAsync(original);
            Until(() => restored.IsCompletedSuccessfully, "restore link preview appearance");
            SetPreviews(false);
            preview = Open(link);
            Until(() => FindVisual<TextBlock>(preview, "PreviewMessage")?.Text.Contains("已关闭") == true,
                "disabled previews show an explanation");
            Check(Browser(preview) == null && FindVisual<Border>(preview, "PreviewWebLoading") == null &&
                  FindVisual<Button>(preview, "OpenExternal")!.IsEnabled,
                "privacy setting does not launch a browser, preserves explicit open action");
            Close(preview);
        }
        finally
        {
            panel.Dismiss();
            WaitForBrowser();
        }
        Console.WriteLine("PASS  web pixels, redirects, slow and failed loads, tracking, privacy and browser action");
    }
}
