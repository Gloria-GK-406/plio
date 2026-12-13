using System.Windows.Interop;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace Paste;

internal static class WebPreview
{
    public static Uri? HttpUrl(string? raw)
    {
        if (!Uri.TryCreate(raw?.Trim(), UriKind.Absolute, out var url) ||
            url.Scheme is not ("http" or "https") || url.Host.Length == 0 || url.UserInfo.Length != 0)
            return null;
        // Chromium reports international domains in ASCII on NavigationStarting.
        // Keep the original URL for display and delivery, normalize only for navigation.
        if (url.HostNameType != UriHostNameType.Dns || url.Host.All(char.IsAscii)) return url;
        try { return new UriBuilder(url) { Host = url.IdnHost }.Uri; }
        catch (UriFormatException) { return null; }
    }

    public static WebView2 Create(string dataFolder) => new()
    {
        CreationProperties = new CoreWebView2CreationProperties
        {
            UserDataFolder = Path.Combine(dataFolder, "WebPreview"),
            IsInPrivateModeEnabled = true
        },
        Focusable = false
    };

    // WebView2 is a native child HWND. Give it a non-layered owner at the
    // final content bounds, independent of the transparent preview animation.
    public static Window Attach(Window owner, FrameworkElement target, WebView2 browser, bool share, Action? dismiss = null)
    {
        var window = new Window
        {
            Owner = owner, WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize, ShowActivated = false, ShowInTaskbar = false,
            Topmost = true, Background = Appearance.Resource("Surface"), Content = browser
        };
        Native.ConfigureOverlay(window, true);
        if (dismiss != null) DismissOnClick(window, dismiss);
        Align(window, target);
        Appearance.Protect(window, share);
        window.Closed += (_, _) => browser.Dispose();
        // A hidden WebView2 starts with a zero-width viewport. Clip the
        // full-size HWND until commit so the WPF loader underneath stays
        // visible and interactive without projecting it through a VisualBrush.
        if (!Native.SetEmptyRegion(window, empty: true))
        {
            window.Close();
            throw new InvalidOperationException("无法初始化网页预览窗口。");
        }
        window.Show();
        return window;
    }

    // A native WebView2 receives mouse messages outside WPF's routed tree.
    // Eat a left press on the passive owner before it can focus a form or
    // follow a link. Keep wheel input native and ignore drags as on macOS.
    private static void DismissOnClick(Window window, Action dismiss)
    {
        HwndSource.FromHwnd(Native.Handle(window))!.AddHook(OnActivate);
        nint OnActivate(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
        {
            const int mouseActivate = 0x21, leftDown = 0x201, noActivateAndEat = 4;
            if (message != mouseActivate || (lParam.ToInt64() >> 16 & 0xffff) != leftDown) return 0;
            handled = true;
            _ = OnRelease(MousePosition());
            return noActivateAndEat;
        }
        static Point MousePosition()
        {
            var cursor = Forms.Cursor.Position;
            return new(cursor.X, cursor.Y);
        }
        async Task OnRelease(Point origin)
        {
            do
            {
                await Task.Delay(16);
                if (!window.IsVisible) return;
            } while (Native.Down(1));
            if ((origin - MousePosition()).Length <= 5 * VisualTreeHelper.GetDpi(window).DpiScaleX) dismiss();
        }
    }

    public static async Task<ImageSource?> CurrentFrameAsync(WebView2 browser)
    {
        try
        {
            using var stream = new MemoryStream();
            await browser.CoreWebView2.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, stream);
            stream.Position = 0;
            return await Task.Run(() => Images.Decode(stream, 0));
        }
        catch (Exception) { return null; } // Leaving the link summary in place is safe during shutdown.
    }

    internal static void Align(Window window, FrameworkElement target)
    {
        var position = target.PointToScreen(new());
        var point = new System.Drawing.Point((int)Math.Round(position.X), (int)Math.Round(position.Y));
        Native.Position(window, Forms.Screen.FromPoint(point).WorkingArea, VisualTreeHelper.GetDpi(target).DpiScaleX,
            target.ActualWidth, target.ActualHeight, point.Y, point.X);
    }

    public static void Configure(WebView2 browser, Uri url, Action<string> failed, Action loaded)
    {
        browser.AllowExternalDrop = false;
        var web = browser.CoreWebView2;
        web.Settings.AreDefaultContextMenusEnabled = false;
        web.Settings.AreDevToolsEnabled = false;
        web.Settings.AreHostObjectsAllowed = false;
        web.Settings.IsWebMessageEnabled = false;
        web.Settings.IsPasswordAutosaveEnabled = false;
        web.Settings.IsGeneralAutofillEnabled = false;
        web.Settings.AreDefaultScriptDialogsEnabled = false;
        web.Settings.IsZoomControlEnabled = false;
        web.Settings.IsStatusBarEnabled = false;
        web.Settings.IsBuiltInErrorPageEnabled = false;
        // Use the installed engine's versioned Chromium / Edge identity.
        // Do not replace it with the clipboard application's product name.
        web.IsMuted = true;
        web.NewWindowRequested += (_, args) => args.Handled = true;
        web.PermissionRequested += (_, args) => args.State = CoreWebView2PermissionState.Deny;
        web.DownloadStarting += (_, args) => args.Cancel = true;
        web.LaunchingExternalUriScheme += (_, args) => args.Cancel = true;
        // Host-initiated Navigate can also report IsUserInitiated. Track the
        // requested document and its HTTP redirects by navigation ID instead.
        ulong? navigation = null;
        bool shown = false, stopped = false, errorPage = false;
        void ShowDocument(ulong id)
        {
            if (navigation != id || shown || stopped || errorPage) return;
            shown = true;
            loaded();
        }
        void Fail(string message)
        {
            if (stopped) return;
            stopped = true;
            failed(message);
        }
        web.NavigationStarting += (_, args) =>
        {
            if (HttpUrl(args.Uri) is not { } to)
            {
                args.Cancel = true;
                return;
            }
            if (navigation == null && to == url) navigation = args.NavigationId;
            else if (!args.IsRedirected || navigation != args.NavigationId) args.Cancel = true;
        };
        // A slow image, stream or tracker can hold NavigationCompleted for
        // minutes. Reveal the committed page, like WKNavigationDelegate.didCommit.
        web.ContentLoading += (_, args) =>
        {
            if (navigation != args.NavigationId) return;
            errorPage = args.IsErrorPage;
            ShowDocument(args.NavigationId);
        };
        web.DOMContentLoaded += (_, args) => ShowDocument(args.NavigationId);
        web.NavigationCompleted += (_, args) =>
        {
            if (args.NavigationId != navigation) return;
            if (args.IsSuccess && !errorPage) ShowDocument(args.NavigationId);
            else Fail(args.WebErrorStatus switch
            {
                CoreWebView2WebErrorStatus.HostNameNotResolved => "找不到这个网站。",
                CoreWebView2WebErrorStatus.Timeout => "连接超时。",
                CoreWebView2WebErrorStatus.CannotConnect => "无法连接到网站。",
                _ => "请稍后重试，或在浏览器中打开。"
            });
        };
        web.ProcessFailed += (_, args) =>
        {
            if (args.ProcessFailedKind is CoreWebView2ProcessFailedKind.BrowserProcessExited or
                CoreWebView2ProcessFailedKind.RenderProcessExited)
                Fail("网页渲染进程已退出。");
        };
    }
}
