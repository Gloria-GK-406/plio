using System.IO;
using System.Text;
using System.Windows;
using Microsoft.Web.WebView2.Core;

namespace Paste.Tests;

internal static partial class Program
{
    private static void WebChecks(DesktopHost host)
    {
        try { _ = CoreWebView2Environment.GetAvailableBrowserVersionString(); }
        catch (WebView2RuntimeNotFoundException)
        {
            Console.WriteLine("SKIP  browser preview (no WebView2 runtime installed)");
            return;
        }

        var browser = WebPreview.Create(host.Engine.DirectoryPath);
        browser.CreationProperties.AdditionalBrowserArguments = "--disable-background-networking";
        var target = new System.Windows.Controls.Border { Margin = new Thickness(18, 32, 18, 26) };
        var owner = new Window
        {
            WindowStyle = WindowStyle.None, AllowsTransparency = true,
            Height = 280, Width = 440, Content = target, ShowActivated = false
        };
        owner.Show();
        Pump();
        var window = WebPreview.Attach(owner, target, browser, false);
        bool started = false, exited = false;
        try
        {
            var startup = browser.EnsureCoreWebView2Async();
            Until(() => startup.IsCompleted, "WebView2 initialization", 20000);
            startup.GetAwaiter().GetResult();
            var web = browser.CoreWebView2;
            var environment = web.Environment;
            environment.BrowserProcessExited += (_, _) => exited = true;
            started = true;
            var url = WebPreview.HttpUrl(" https://预览.invalid/使用手册?主题=网页预览#介绍 ")!;
            Check(url.Host.StartsWith("xn--", StringComparison.Ordinal) && url.Fragment.Length > 1 &&
                  Uri.UnescapeDataString(url.PathAndQuery) == "/使用手册?主题=网页预览", "canonical IDN with original path and query");
            bool failed = false, loaded = false;
            WebPreview.Configure(browser, url, _ => failed = true, () => loaded = true);
            Check(web.Profile.IsInPrivateModeEnabled && web.IsMuted && !web.Settings.IsPasswordAutosaveEnabled &&
                  !web.Settings.IsGeneralAutofillEnabled && !web.Settings.AreHostObjectsAllowed &&
                  !web.Settings.IsWebMessageEnabled && !browser.AllowExternalDrop, "private browser preview defaults");

            // Supply all page responses directly inside the test process.
            web.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);
            web.WebResourceRequested += (_, e) =>
            {
                var body = Encoding.UTF8.GetBytes("<!doctype html><title>Paste synthetic</title><p>Preview</p>");
                e.Response = environment.CreateWebResourceResponse(new MemoryStream(body), 200, "OK",
                    "Content-Type: text/html; charset=utf-8");
            };
            bool blocked = false;
            web.NavigationCompleted += (_, e) =>
            {
                if (e.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled) blocked = true;
            };
            web.Navigate(url.AbsoluteUri);
            Until(() => loaded && web.DocumentTitle == "Paste synthetic", "private synthetic page", 10000);
            Check(Native.SetEmptyRegion(window, empty: false), "reveal browser at commit");
            Pump(140);
            Check(browser.IsVisible && window.Owner == owner && !window.AllowsTransparency &&
                  (browser.PointToScreen(new()) - target.PointToScreen(new())).Length < 2 &&
                  Math.Abs(browser.ActualWidth - target.ActualWidth) < 1 && Math.Abs(browser.ActualHeight - target.ActualHeight) < 1,
                "web preview covers only the final preview body");
            window.Hide();
            window.Show();
            Pump();
            Check(browser.IsVisible && web.DocumentTitle == "Paste synthetic", "reversing an exit retains the loaded page");
            blocked = false;
            web.Navigate("https://second.invalid/");
            Until(() => blocked, "browser rejects secondary navigation");
            Check(!failed && web.DocumentTitle == "Paste synthetic", "cancelled navigation keeps preview");
            Console.WriteLine("PASS  isolated WebView2 renders an in-memory page");
        }
        catch (Exception ex)
        {
            Console.WriteLine("Preview test " + ex.Message);
            throw;
        }
        finally
        {
            owner.Close();
            Check(!window.IsVisible, "web surface closes with preview");
            var timeout = Environment.TickCount64 + 10000;
            while (started && !exited && Environment.TickCount64 < timeout) Pump(50);
        }
    }
}
