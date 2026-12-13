using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using ShapePath = System.Windows.Shapes.Path;

namespace Paste;

internal sealed partial class PreviewPane
{
    private const double CollapsedScale = .18;
    private static readonly IEasingFunction Expand = new Motion.Spring(.14);
    private static readonly IEasingFunction In = new QuadraticEase { EasingMode = EasingMode.EaseIn };
    private readonly ScaleTransform scaleContent = new();
    private AnimationClock? transition;

    private PreviewGeometry layout;
    private readonly ShapePath face = new() { Name = "PreviewFace" };
    private readonly ShapePath shadow = new() { IsHitTestVisible = false };
    private int windowLeft;
    private double arrowX = double.NaN;

    private void CreateSurface()
    {
        Margin = PreviewGeometry.Inset;
        RenderTransform = scaleContent;
        face.SetResourceReference(ShapePath.FillProperty, "Popover");
        face.SetResourceReference(ShapePath.StrokeProperty, "Line");
        face.StrokeThickness = .75;
        shadow.SetResourceReference(ShapePath.FillProperty, "Base");
        shadow.Effect = new DropShadowEffect { BlurRadius = 13, ShadowDepth = 3, Direction = 270, Opacity = .2 };
        // Canvas keeps the stroke and its shadow out of layout. Moving just
        // the arrow at an edge must not trigger a fresh text or browser layout.
        Children.Add(new Canvas { Children = { shadow, face } });
        Children.Add(root);
    }

    private void SetArrow(double x)
    {
        if (Math.Abs(arrowX - x) < .01) return;
        arrowX = x;
        shadow.Data = face.Data = layout.Outline(x);
        RenderTransformOrigin = new(x / layout.BubbleWidth, 1);
    }

    public void Follow(double center)
    {
        if (closing || retiring) return;
        var (left, arrow) = layout.Horizontal(center);
        SetArrow(arrow);
        if (left == windowLeft) return;
        Native.MovePreview(window, left, layout.Top, webPage, left - windowLeft);
        windowLeft = left;
    }

    public void Present(Point tip)
    {
        var area = Forms.Screen.FromHandle(Native.Handle(window.Owner)).WorkingArea;
        var dpi = VisualTreeHelper.GetDpi(window.Owner).DpiScaleX;
        layout = PreviewGeometry.Create(area, dpi, tip.Y, selection.Length == 1 ? selection[0] : null);
        var (left, arrow) = layout.Horizontal(tip.X);
        windowLeft = left;
        Native.Position(window, area, dpi, layout.Width / dpi, layout.Height / dpi, layout.Top, left);
        SetArrow(arrow);
        Appearance.Protect(window, host.Settings.ShowDuringScreenSharing);
        if (Appearance.Motion)
        {
            Opacity = 0;
            scaleContent.ScaleX = scaleContent.ScaleY = CollapsedScale;
        }
        var ready = DisplaySummary();
        window.Show();
        // Show need not measure replacement content on an existing HWND.
        // Establish the pivot and the fitted image viewport before decoding.
        if (!IsArrangeValid) window.UpdateLayout();
        if (closing) return;
        Animate(appearing: true);
        if (!ready) _ = LoadAsync();
    }

    private void Animate(bool appearing)
    {
        // Sample the presentation values before replacing the animation. This
        // also reverses a partially completed exit without a visible jump.
        StopTransition();
        var to = appearing ? 1 : CollapsedScale;
        var alpha = appearing ? 1 : 0;
        if (!Appearance.Motion || (scaleContent.ScaleX == to && Opacity == alpha))
        {
            scaleContent.ScaleX = scaleContent.ScaleY = to;
            Opacity = alpha;
            FinishTransition();
            return;
        }
        CacheMode ??= new BitmapCache();
        // Keep the base at the current position until the first WPF tick.
        // A second input in the same frame must never see the destination.
        var animation = new DoubleAnimation(to, TimeSpan.FromMilliseconds(appearing ? 280 : 140))
        {
            EasingFunction = appearing ? Expand : In
        };
        var clock = transition = animation.CreateClock();
        clock.Completed += (_, _) =>
        {
            // Run teardown and any browser initialization outside the render pass.
            Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
            {
                if (closing || transition != clock) return;
                StopTransition();
                FinishTransition();
            });
        };
        scaleContent.ApplyAnimationClock(ScaleTransform.ScaleXProperty, clock);
        scaleContent.ApplyAnimationClock(ScaleTransform.ScaleYProperty, clock);
        BeginAnimation(OpacityProperty, new DoubleAnimation(alpha, TimeSpan.FromMilliseconds(appearing ? 100 : 140))
        {
            EasingFunction = appearing ? Motion.Out : In
        });
    }

    private void FinishTransition()
    {
        if (retiring) { CloseNow(); return; }
        CacheMode = null;
        AfterExpansion();
    }

    private void StopTransition()
    {
        if (transition == null) return;
        transition = null;
        var scale = scaleContent.ScaleX;
        var opacity = Opacity;
        scaleContent.ApplyAnimationClock(ScaleTransform.ScaleXProperty, null);
        scaleContent.ApplyAnimationClock(ScaleTransform.ScaleYProperty, null);
        BeginAnimation(OpacityProperty, null);
        scaleContent.ScaleX = scaleContent.ScaleY = scale;
        Opacity = opacity;
    }
}
