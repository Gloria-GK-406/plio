using ScreenRect = System.Drawing.Rectangle;

namespace Paste;

internal readonly record struct DeckCardLayout(int Side)
{
    internal bool Compact => Side < 208;
    internal int Header => Side switch { < 208 => 40, < 248 => 48, < 288 => 54, _ => 60 };
    internal int Icon => Compact ? 24 : Header;
    internal double Font => Side switch { < 208 => 12.5, < 248 => 13, < 288 => 14, _ => 15 };
    internal int LinkIcon => (int)Math.Round(Side * .18, MidpointRounding.AwayFromZero);
}

internal partial class HistoryWindow
{
    private const int VerticalInsets = 76;
    private int savedHeight;
    private bool displayBelow;
    private sealed record ResizeSession(double MouseY, int Height, double Dpi, double ScreenHeight,
                                        ScreenRect Frame, string? Anchor)
    {
        internal bool Dragged { get; set; }
        internal int Index { get; set; } = -1;
    }
    private ResizeSession? resize;
    internal DeckCardLayout CardLayout { get; private set; } = new(PanelHeight - VerticalInsets);
    internal Task HeightSave { get; private set; } = Task.CompletedTask;

    internal static int ClampHeight(double proposed, double screenHeight) =>
        (int)Math.Max(236, Math.Min(Math.Min(396, Math.Floor(screenHeight * .6)),
            Math.Round(proposed, MidpointRounding.AwayFromZero)));

    private void ResizeDown(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        if (modal || Editing || Draft != null || dragging || !IsPresented) return;
        slide.Finish();
        BeginResize(ResizeGrip.PointToScreen(e.GetPosition(ResizeGrip)).Y, e.ClickCount == 2);
        if (resize != null && !ResizeGrip.CaptureMouse()) CancelResize();
    }

    private void ResizeMove(object sender, MouseEventArgs e)
    {
        if (resize == null || e.LeftButton != MouseButtonState.Pressed) return;
        e.Handled = true;
        ResizeAt(ResizeGrip.PointToScreen(e.GetPosition(ResizeGrip)).Y, false);
    }

    private void ResizeUp(object sender, MouseButtonEventArgs e)
    {
        if (resize == null) return;
        e.Handled = true;
        ResizeAt(ResizeGrip.PointToScreen(e.GetPosition(ResizeGrip)).Y, true);
    }

    private void ResizeLost(object sender, MouseEventArgs e) => resize = null;

    private void CancelResize()
    {
        resize = null;
        if (ResizeGrip.IsMouseCaptured) ResizeGrip.ReleaseMouseCapture();
    }

    internal void BeginResize(double mouseY, bool reset)
    {
        CancelResize();
        scrollMotion.Stop();
        wheelTarget = null;
        var dpi = VisualTreeHelper.GetDpi(this).DpiScaleX;
        var screen = Forms.Screen.FromHandle(Native.Handle(this));
        var origin = PointToScreen(new());
        var bounds = new ScreenRect((int)Math.Round(origin.X), (int)Math.Round(origin.Y),
            (int)Math.Round(ActualWidth * dpi), (int)Math.Round(ActualHeight * dpi));
        resize = new(mouseY, CardLayout.Side + VerticalInsets, dpi, screen.Bounds.Height / dpi, bounds, ResizeAnchor());
        if (reset)
        {
            UpdateHeight(resize, PanelHeight, true);
            CancelResize();
        }
    }

    private string? ResizeAnchor()
    {
        if (Scroll is not { } scroll || cards.Count == 0) return null;
        var left = scroll.HorizontalOffset;
        var right = left + scroll.ViewportWidth;
        int selected = FocusedCard is { } focus ? cards.IndexOf(focus) : -1;
        if (selected >= 0 && selected * Stride + 7 < right && (selected + 1) * Stride - 7 > left)
            return Selection.Focus;
        var nearest = (int)Math.Floor((left + right) / (2 * Stride));
        return cards[Math.Clamp(nearest, 0, cards.Count - 1)].Id;
    }

    internal void ResizeAt(double mouseY, bool finished)
    {
        if (resize is not { } drag || !IsPresented) return;
        // Use the original pointer in physical pixels: moving the window's
        // top edge or clamping a drag must not change the next delta.
        if (!finished && mouseY != drag.MouseY) drag.Dragged = true;
        if (drag.Dragged) UpdateHeight(drag, drag.Height + (drag.MouseY - mouseY) / drag.Dpi, finished);
        if (finished) CancelResize();
    }

    private void UpdateHeight(ResizeSession drag, double proposed, bool finished)
    {
        int height = ClampHeight(proposed, drag.ScreenHeight);
        var layout = new DeckCardLayout(height - VerticalInsets);
        if (layout != CardLayout)
        {
            CardLayout = layout;
            // The virtualizing strip remembers offscreen container sizes.
            // None of those measurements apply to the new square side.
            ((System.Windows.Controls.Primitives.IContainItemStorage)Deck).Clear();
            int pixels = (int)Math.Round(height * drag.Dpi);
            restingFrame = new(drag.Frame.X, drag.Frame.Bottom - pixels, drag.Frame.Width, pixels);
            slideDistance = SlideDistance(pixels, drag.Dpi, displayBelow);
            foreach (var view in VisibleCards) view.ResizeCard(layout);
            const int keepOrder = 0x0004 | 0x0010; // SWP_NOZORDER | SWP_NOACTIVATE
            Native.SetWindowPos(Native.Handle(this), 0, restingFrame.X, restingFrame.Y,
                restingFrame.Width, restingFrame.Height, keepOrder);
            if (drag.Anchor != null && Scroll is { } strip)
            {
                var index = drag.Index;
                if (index < 0 || index >= cards.Count || cards[index].Id != drag.Anchor)
                    drag.Index = index = cards.FirstOrDefault(c => c.Id == drag.Anchor) is { } card ? cards.IndexOf(card) : -1;
                if (index >= 0) strip.ScrollToHorizontalOffset(Math.Max(0, (index + .5) * Stride - strip.ViewportWidth / 2));
            }
            Host.PanelResized(this);
        }
        if (finished)
        {
            savedHeight = height;
            HeightSave = Host.SavePanelHeightAsync(height);
        }
    }
}
