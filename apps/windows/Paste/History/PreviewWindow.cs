using Microsoft.Web.WebView2.Wpf;

namespace Paste;

internal partial class HistoryWindow
{
    private double? previewCenter;
    private double previewHalfWidth;

    private Point PreviewTip()
    {
        previewCenter = null;
        var anchor = VisibleCards.FirstOrDefault(v => v.DataContext is Card card && card.Id == Selection.Focus);
        if (anchor == null || Scroll is not { } strip)
            return PointToScreen(new(ActualWidth / 2, -2));

        // Use the selected card's final lift even if Space arrives during
        // selection or entry. CardFace includes the blue outline.
        var inset = VisualTreeHelper.GetOffset(anchor.CardFace);
        var lift = (double)anchor.Lift.GetAnimationBaseValue(TranslateTransform.YProperty);
        previewHalfWidth = anchor.CardFace.ActualWidth / 2;
        var point = new Point(inset.X + previewHalfWidth, inset.Y + lift);
        previewCenter = anchor.TranslatePoint(point, strip).X + strip.HorizontalOffset;
        return anchor.PointToScreen(point);
    }

    private void FollowPreview(ScrollViewer strip)
    {
        if (ActivePreview is not { } preview || previewCenter is not { } center || !IsPresented) return;
        var x = center - strip.HorizontalOffset;
        if (x + previewHalfWidth <= 0 || x - previewHalfWidth >= strip.ViewportWidth)
            ClosePreview();
        else
            preview.Follow(strip.PointToScreen(new(x, 0)).X);
    }

    private void TogglePreview()
    {
        if (ActivePreview != null) { ClosePreview(); return; }
        var selected = Selected;
        if (selected.Length == 0) return;
        HideSearchOverlays();
        slide.Finish();
        var point = PreviewTip();
        if (previewWindow?.Pane is { } returning && returning.Reopen(selected))
        {
            returning.Follow(point.X);
            return;
        }
        previewWindow?.Pane?.CloseNow();
        if (previewWindow == null)
        {
            previewWindow = new PreviewWindow { Owner = this };
            previewWindow.Closed += (_, _) => previewWindow = null;
        }
        new PreviewPane(previewWindow, Host, selected, ClosePreview, OpenExternal, BeginContentEdit).Present(point);
    }

    private void ClosePreview()
    {
        if (ActivePreview is not { } current) return;
        current.Retire();
        RestorePanelFocus();
        ResumeRefresh();
    }
}

// Creating a new transparent HWND can synchronously wait for WPF's render
// thread. Keep one per history window and detach the entire pane on exit.
internal sealed class PreviewWindow : Window
{
    private bool closing;
    internal PreviewPane? Pane => Content as PreviewPane;

    public PreviewWindow()
    {
        FontFamily = (FontFamily)FindResource("UI");
        ShowActivated = ShowInTaskbar = false;
        Topmost = true;
        WindowStyle = WindowStyle.None;
        ResizeMode = ResizeMode.NoResize;
        SetResourceReference(ForegroundProperty, "Ink");
        AllowsTransparency = true;
        Background = Brushes.Transparent;
        SourceInitialized += (_, _) => Native.ConfigureOverlay(this, true);
        Closing += (_, _) =>
        {
            closing = true;
            Pane?.CloseNow();
        };
    }

    internal void Detach(PreviewPane pane)
    {
        if (Pane != pane) return;
        if (!closing) Hide();
        Content = null;
        Title = "";
    }
}

// All per-selection work, including WebView2, belongs to this short-lived
// tree. A late completion cannot target the next preview in the same HWND.
internal sealed partial class PreviewPane : Grid
{
    private readonly PreviewWindow window;
    private readonly DesktopHost host;
    private readonly Action dismiss;
    private readonly Card[] selection;
    private readonly ContentControl body = new()
    {
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Stretch,
        Focusable = false
    };
    private bool closing, retiring;
    private readonly DockPanel root = new() { Margin = new(0, 0, 0, PreviewGeometry.ArrowHeight) };

    internal bool Active => !closing && !retiring;

    // The editor replaces the bubble, not the margins reserved for its shadow and pointer.
    internal Rect BubbleFrame => new(window.PointToScreen(new(PreviewGeometry.Inset.Left, PreviewGeometry.Inset.Top)),
        new Size(layout.BubbleWidth * layout.Dpi, (layout.BubbleHeight - PreviewGeometry.ArrowHeight) * layout.Dpi));
    internal ImageSource? PreviewBitmap => (body.Content as Image)?.Source;
    internal StyledText? PreviewText { get; private set; }

    public PreviewPane(PreviewWindow window, DesktopHost host, Card[] selection, Action close, Action<Card> open, Action edit)
    {
        this.window = window;
        this.host = host;
        dismiss = close;
        this.selection = selection;
        window.Title = selection.Length > 1 ? $"{selection.Length} 项预览" : selection[0].Title;
        BuildChrome(close, open, edit);
        CreateSurface();
        window.Content = this;
    }

    public bool Reopen(Card[] selected)
    {
        if (closing || !IsVisible || !retiring || !selection.SequenceEqual(selected)) return false;
        retiring = false;
        IsHitTestVisible = true;
        Animate(appearing: true);
        return true;
    }

    private void AfterExpansion()
    {
        var update = pendingContent;
        pendingContent = null;
        update?.Invoke();
        if (webReady && host.Settings.LinkPreviews) RevealWebPage();
    }

    public void CloseNow()
    {
        if (closing) return;
        closing = true;
        StopTransition();
        webTimeout?.Stop();
        pendingContent = null;
        lifetime.Cancel();
        lifetime.Dispose();
        webPage?.Close();
        webPage = null;
        window.Detach(this);
    }

    public void Retire()
    {
        if (retiring || closing) return;
        retiring = true;
        IsHitTestVisible = false;
        if (!Appearance.Motion) { CloseNow(); return; }
        if (webReady && webPage is { IsVisible: true, Content: WebView2 browser })
        {
            _ = RetirePageAsync(browser);
            return;
        }
        Animate(appearing: false);
    }
}
