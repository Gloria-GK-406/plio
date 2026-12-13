using System.Drawing;
using System.Windows.Media.Animation;

namespace Paste;

internal partial class HistoryWindow
{
    internal const int PanelHeight = 298;
    internal Rectangle RestingFrame => restingFrame;
    private readonly FrameMotion slide = new(), scrollMotion = new();
    private readonly KeySpline enterCurve = new(.16, 1, .3, 1), exitCurve = new(.4, 0, 1, 1);
    private Rectangle restingFrame;
    private int slideDistance, verticalOffset;
    private bool leaving, revealCards;

    internal static int SlideDistance(int height, double scale, bool displayBelow) =>
        (int)Math.Round(displayBelow ? 28 * scale : height * .72);

    private bool PrepareSlide()
    {
        slide.Stop();
        var old = restingFrame;
        var mouse = Forms.Cursor.Position;
        var screen = Forms.Screen.FromPoint(mouse);
        var area = screen.WorkingArea;
        var scale = Native.Scale(mouse);
        var bounds = screen.Bounds;
        displayBelow = Forms.Screen.AllScreens.Any(other => other.Bounds.Top >= bounds.Bottom &&
            other.Bounds.Left < bounds.Right && other.Bounds.Right > bounds.Left);
        var height = ClampHeight(savedHeight, bounds.Height / scale);
        CardLayout = new(height - VerticalInsets);
        restingFrame = Native.Position(this, area, scale, area.Width / scale - 20, height);
        slideDistance = SlideDistance(restingFrame.Height, scale, displayBelow);
        bool interrupting = leaving && old == restingFrame && Appearance.Motion;
        leaving = false;
        PanelBody.IsHitTestVisible = true;
        revealCards = Appearance.Motion && !interrupting;
        if (!interrupting)
        {
            verticalOffset = revealCards ? slideDistance : 0;
            PanelBody.Opacity = revealCards ? .85 : 1;
        }
        MovePanel(verticalOffset);
        return interrupting;
    }

    private void MovePanel(int offset)
    {
        verticalOffset = offset;
        // Move the whole non-layered HWND. Translating only the WPF tree would
        // leave the native Desktop Acrylic rectangle at its final position.
        const int keepSizeAndOrder = 0x0001 | 0x0004 | 0x0010;
        Native.SetWindowPos(Native.Handle(this), 0, restingFrame.X, restingFrame.Y + offset, 0, 0, keepSizeAndOrder);
    }

    private void ShowSlide(bool interrupting)
    {
        Host.PanelResized(this);
        if (!interrupting)
        {
            Motion.From(Toolbar, OpacityProperty, 0, 1, 260, Motion.Snappy, 16);
            Motion.From(ToolbarOffset, TranslateTransform.YProperty, 10, 0, 260, Motion.Snappy, 16);
        }
        AnimateSlide(0, 1, 220, enterCurve);
    }

    private void HideSlide(bool animate)
    {
        PanelBody.IsHitTestVisible = false;
        revealCards = false;
        void Finish()
        {
            Hide();
            leaving = false;
            PanelBody.Opacity = 1;
            cards.Clear();
        }
        if (animate && Appearance.Motion) AnimateSlide(slideDistance, 0, 160, exitCurve, Finish);
        else { slide.Stop(); Finish(); }
    }

    private void AnimateSlide(int destination, double opacity, int ms, KeySpline curve, Action? complete = null)
    {
        var from = verticalOffset;
        var initial = PanelBody.Opacity;
        slide.Run(ms, fraction =>
        {
            var t = curve.GetSplineProgress(fraction);
            var offset = (int)Math.Round(from + (destination - from) * t);
            if (offset != verticalOffset) MovePanel(offset);
            PanelBody.Opacity = initial + (opacity - initial) * t;
        }, complete);
    }
}
