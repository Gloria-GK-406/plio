using System.Windows.Automation;
using System.Windows.Media.Animation;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace Paste;

internal sealed partial class PreviewPane
{
    private Window? webPage;
    private DispatcherTimer? webTimeout;
    private bool webReady, webFailed;
    private Detail? linkDetail;
    private int pageExit;

    private async Task LoadLinkAsync(CancellationToken token)
    {
        var result = await Task.Run(() =>
        {
            var item = host.Engine.Detail(selection[0].Id);
            token.ThrowIfCancellationRequested();
            var url = WebPreview.HttpUrl(item.Text);
            return (item, url, title: url == null ? "" : LinkDisplay.BrowserTitle(url.Scheme));
        }, token);
        WhenExpanded(() =>
        {
            linkDetail = result.item;
            PreviewText = new(result.item.Text ?? "", []);
            metadata.Text = result.item.Text;
            if (result.url == null || linkAction == null)
            {
                ShowLinkSummary("该地址不支持网页预览。");
                return;
            }
            linkAction.ToolTip = linkAction.Content = result.title;
            AutomationProperties.SetName(linkAction, result.title);
            if (!host.Settings.LinkPreviews)
            {
                ShowLinkSummary("已关闭链接预览，可在隐私设置中开启。");
                return;
            }
            // The preference may have changed while the details were read.
            if (body.Content is ScrollViewer) ShowLinkLoading();
            _ = ShowWebPageAsync(result.url);
        });
    }

    private void ShowLinkLoading()
    {
        var name = LinkDisplay.Domain(selection[0].Metadata.Domain);
        var status = new StackPanel { MaxWidth = 280 };
        if (Appearance.Motion) status.Children.Add(LoadingSpinner());
        status.Children.Add(new TextBlock
        {
            Text = name.Length == 0 ? "正在加载网页…" : $"正在加载 {name}…",
            FontSize = 12, Foreground = Appearance.Resource("Muted"),
            TextAlignment = TextAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis
        });
        body.Content = new Border
        {
            Name = "PreviewWebLoading", IsHitTestVisible = false,
            Background = Appearance.Resource("Popover"), BorderBrush = Appearance.Resource("Line"),
            BorderThickness = new(1), CornerRadius = new(10), Padding = new(14, 10, 14, 10),
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            Child = status
        };
    }

    private static Image LoadingSpinner()
    {
        // Rotate a single vector drawing without relaying out the text or viewport.
        var spokes = new DrawingGroup();
        using (var draw = spokes.Open())
        {
            var pen = new Pen(Appearance.Resource("Muted"), 1.6)
            {
                StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round
            };
            for (int i = 0; i < 12; i++)
            {
                draw.PushTransform(new RotateTransform(i * 30, 8, 8));
                draw.PushOpacity(.18 + .82 * i / 11);
                draw.DrawLine(pen, new(8, 1), new(8, 4));
                draw.Pop();
                draw.Pop();
            }
        }
        spokes.Freeze();
        var rotation = new RotateTransform();
        var spinner = new Image
        {
            Source = new DrawingImage(spokes), Width = 16, Height = 16, Margin = new(0, 0, 0, 8),
            HorizontalAlignment = HorizontalAlignment.Center, RenderTransformOrigin = new(.5, .5),
            RenderTransform = rotation
        };
        var turn = new DoubleAnimation(0, 360, TimeSpan.FromSeconds(1)) { RepeatBehavior = RepeatBehavior.Forever };
        Timeline.SetDesiredFrameRate(turn, 12);
        spinner.Loaded += (_, _) => rotation.BeginAnimation(RotateTransform.AngleProperty, turn);
        spinner.Unloaded += (_, _) => rotation.BeginAnimation(RotateTransform.AngleProperty, null);
        return spinner;
    }

    private void ShowLinkSummary(string? message = null)
    {
        var card = selection[0];
        var name = LinkDisplay.Domain(card.Metadata.Domain);
        var info = new StackPanel { Margin = new(12) };
        var header = new StackPanel { Orientation = Orientation.Horizontal };
        header.Children.Add(LinkDisplay.Icon(host, linkDetail?.FaviconBlobHash ?? card.Metadata.FaviconBlobHash, 24));
        header.Children.Add(new TextBlock
        {
            Text = name, Foreground = Appearance.Resource("Muted"), FontSize = 12.5,
            VerticalAlignment = VerticalAlignment.Center, Margin = new(8, 0, 0, 0)
        });
        info.Children.Add(header);
        var title = linkDetail?.Title ?? card.Metadata.Title;
        if (!string.IsNullOrWhiteSpace(title))
            info.Children.Add(new TextBlock
            {
                Text = title, FontSize = 16, FontWeight = FontWeights.SemiBold, Margin = new(0, 12, 0, 0),
                TextWrapping = TextWrapping.Wrap, TextTrimming = TextTrimming.CharacterEllipsis, MaxHeight = 66
            });
        if (message != null)
            info.Children.Add(new TextBlock
            {
                Name = "PreviewMessage", Text = message, TextWrapping = TextWrapping.Wrap, FontSize = 12.5,
                Margin = new(0, 12, 0, 0), Foreground = Appearance.Resource("Muted")
            });
        info.Children.Add(new TextBlock
        {
            Text = linkDetail?.Text ?? card.PreviewText, TextWrapping = TextWrapping.Wrap,
            Margin = new(0, 12, 0, 0), FontSize = 12.5, FontFamily = new("Consolas"),
            Foreground = Appearance.Resource("Muted")
        });
        body.Content = new ScrollViewer
        {
            Content = info, Focusable = false, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        };
    }

    private async Task ShowWebPageAsync(Uri url)
    {
        try
        {
            var browser = WebPreview.Create(host.Engine.DirectoryPath);
            webPage = WebPreview.Attach(window, body, browser, host.Settings.ShowDuringScreenSharing, dismiss);
            webTimeout = new DispatcherTimer { Interval = TimeSpan.FromSeconds(20) };
            webTimeout.Tick += (_, _) => WebFailure("连接超时。");
            webTimeout.Start();
            await browser.EnsureCoreWebView2Async();
            WhenExpanded(() => Navigate(browser, url));
        }
        catch (WebView2RuntimeNotFoundException) { WebFailure("未安装 Microsoft Edge WebView2 运行时。"); }
        catch (Exception) { WebFailure("浏览器初始化失败。"); }
    }

    private void Navigate(WebView2 browser, Uri url)
    {
        if (webFailed || closing) return;
        if (!host.Settings.LinkPreviews) { WebFailure("已关闭链接预览。"); return; }
        try
        {
            WebPreview.Configure(browser, url, WebFailure, () =>
            {
                if (closing || webFailed || webPage == null) return;
                if (!host.Settings.LinkPreviews) { WebFailure("已关闭链接预览。"); return; }
                webTimeout?.Stop();
                WhenExpanded(RevealWebPage);
            });
            browser.CoreWebView2.Navigate(url.AbsoluteUri);
        }
        catch (Exception) { WebFailure("无法打开这个网页。"); }
    }

    private void RevealWebPage()
    {
        if (webPage == null || closing || retiring || webFailed) return;
        if (!webReady)
        {
            if (!Native.SetEmptyRegion(webPage, empty: false)) { WebFailure("无法显示网页。"); return; }
            webReady = true;
        }
        else if (!webPage.IsVisible)
        {
            WebPreview.Align(webPage, body);
            webPage.Show();
        }
        body.Content = null;
    }

    private async Task RetirePageAsync(WebView2 browser)
    {
        // The native HWND can't be scaled by WPF. Take just the current
        // viewport, including the scroll offset, into memory for the exit.
        // A slow or closing renderer must never block input or a new preview.
        var request = ++pageExit;
        var token = lifetime.Token;
        ImageSource? snapshot = null;
        try
        {
            snapshot = await WebPreview.CurrentFrameAsync(browser).WaitAsync(TimeSpan.FromMilliseconds(55), token);
        }
        catch (TimeoutException) { }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
        if (closing || !retiring || request != pageExit) return;
        if (webReady)
        {
            if (snapshot != null)
                body.Content = new Image { Name = "PreviewWebFrame", Source = snapshot, Stretch = Stretch.Fill };
            else
                ShowLinkSummary();
            // Let WPF compose the frame underneath the HWND before hiding it.
            await Dispatcher.Yield(DispatcherPriority.Loaded);
            if (closing || !retiring || request != pageExit) return;
        }
        webPage?.Hide();
        Animate(appearing: false);
    }

    internal void ApplySettings()
    {
        var share = host.Settings.ShowDuringScreenSharing;
        Appearance.Protect(window, share);
        if (webPage == null) return;
        Appearance.Protect(webPage, share);
        if (!host.Settings.LinkPreviews) WebFailure("已关闭链接预览。");
    }

    private void WebFailure(string message)
    {
        if (closing || webFailed) return;
        webTimeout?.Stop();
        webFailed = true;
        webReady = false;
        webPage?.Hide();
        WhenExpanded(() => ShowLinkSummary($"无法加载网页预览：{message}"));
        // Never destroy a WebView2 inside its own navigation callback.
        Dispatcher.BeginInvoke(() =>
        {
            if (closing || webPage == null) return;
            webPage.Close();
            webPage = null;
        });
    }
}
