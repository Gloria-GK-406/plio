using System.Windows.Media.Animation;

namespace Paste;

internal partial class StackWindow
{
    private readonly Dictionary<long, Border> outgoing = [];
    private readonly FrameMotion followTail = new(), resizeMotion = new();
    private double targetHeight;
    private bool closing;
    private readonly FrameMotion dismissal = new();
    private readonly DispatcherTimer hoverDelay = new(DispatcherPriority.Loaded);
    private readonly KeySpline scrollCurve = new(.22, .67, .26, 1);
    private StackEntry[] previous = [];
    private long reversal;

    // Keep the sampled AppKit reversal curve. Each row crosses the center of
    // the viewport at the same time, even when their text heights differ.
    private static readonly (double Time, double Travel)[] ReversalCurve =
    [
        (0, 0), (.04, .08), (.078, .235), (.114, .383), (.148, .5), (.206, .642),
        (.246, .768), (.292, .83), (.346, .914), (.394, .943), (.442, .97),
        (.482, .988), (.558, .999), (.66, 1.004), (.79, 1.003), (1, 1)
    ];

    private static double Center(Row row) => VisualTreeHelper.GetOffset(row.Face).Y + row.Face.ActualHeight / 2;
    private bool InViewport(double y, Row row) =>
        y + row.Face.ActualHeight / 2 > 0 && y - row.Face.ActualHeight / 2 < Scroll.ViewportHeight;

    private void RoundFrame()
    {
        const double radius = 26;
        Clip = new RectangleGeometry(new Rect(RenderSize), radius, radius);
        Native.RoundWindow(this, radius);
    }

    // A user close and the completed queue fade out. Clearing history
    // dismisses the window synchronously, even if an exit is in progress.
    public void Dismiss(bool animated)
    {
        if (!IsVisible) return;
        if (!animated || !Appearance.Motion) { Hide(); return; }
        closing = true;
        ResetPointer();
        foreach (var row in rows.Values) row.Reading?.Cancel();
        IsHitTestVisible = false;
        resizeMotion.Stop();
        followTail.Stop();
        var top = FrameOffset.Y;
        FrameOffset.BeginAnimation(TranslateTransform.YProperty, null);
        dismissal.Run(120, t =>
        {
            FrameOffset.Y = top + (-4 - top) * Motion.Out.Ease(t);
            Opacity = 1 - t * t;
        }, Hide);
    }

    private void CancelDismissal()
    {
        dismissal.Stop();
        closing = false;
        IsHitTestVisible = true;
        Opacity = 1;
        FrameOffset.Y = 0;
    }

    public void RefreshAppearance()
    {
        Appearance.Backdrop(this);
        if (!Appearance.Motion)
        {
            if (closing) Hide();
            else StopMotion();
        }
    }

    private void StopMotion()
    {
        CancelDismissal();
        hoverDelay.Stop();
        followTail.Stop();
        outgoing.Clear();
        Departures.Children.Clear();
        if (IsVisible) resizeMotion.Finish();
        else resizeMotion.Stop();
        Frame.BeginAnimation(OpacityProperty, null);
        FrameOffset.BeginAnimation(TranslateTransform.YProperty, null);
        Motion.Scale(UndoScale, 1, 0, Motion.Out);
        Undo.BeginAnimation(OpacityProperty, null);
        Empty.BeginAnimation(OpacityProperty, null);
        if (!IsVisible) { previous = []; return; }
        foreach (var row in rows.Values)
        {
            row.Face.SetResourceReference(Border.BackgroundProperty, SurfaceKey(row));
            row.Face.BeginAnimation(OpacityProperty, null);
            row.Face.BeginAnimation(Panel.ZIndexProperty, null);
            row.Offset.BeginAnimation(TranslateTransform.YProperty, null);
            Motion.Scale(row.Scale, 1, 0, Motion.Out);
        }
    }

    private void FollowTail(double offset, bool appended)
    {
        var target = Math.Max(0, Rows.ActualHeight - Viewport.MaxHeight);
        if (appended && stack.Entries.LastOrDefault() is { } last && rows.TryGetValue(last.Token, out var tail) &&
            tail.Face.ActualHeight > Viewport.MaxHeight)
            target = VisualTreeHelper.GetOffset(tail.Face).Y;
        if (target <= offset || !Appearance.Motion) { Scroll.ScrollToVerticalOffset(target); return; }
        followTail.Run(202, t => Scroll.ScrollToVerticalOffset(offset + (target - offset) * scrollCurve.GetSplineProgress(t)));
    }

    private void ResizeTo(double target, double scale, bool closingGap)
    {
        if (resizeMotion.Running && targetHeight == target) return;
        resizeMotion.Stop();
        var start = Height;
        if (start == target) return;
        targetHeight = target;
        bool delayed = closingGap && target < start;
        int wait = delayed ? 99 : 0;
        int ms = delayed ? 195 : 190;
        // Window.Height updates the HWND immediately. Set only the size for
        // this frame, never the final size before a WPF animation's first tick.
        resizeMotion.Run(ms + wait, t =>
        {
            var progress = Math.Clamp((t * (ms + wait) - wait) / ms, 0, 1);
            double height = Math.Round((start + (target - start) * Motion.Out.Ease(progress)) * scale) / scale;
            if (height != Height) Height = height;
        });
    }

    private static void PlayScale(ScaleTransform scale, DoubleAnimationUsingKeyFrames animation)
    {
        animation.FillBehavior = FillBehavior.Stop;
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, animation);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, animation);
    }

    private static void Enter(Row row, bool scrolling, double alpha)
    {
        row.Face.Opacity = alpha;
        if (row.Entry.Pending)
        {
            // A normal copy usually resolves before the placeholder is visible.
            Motion.From(row.Face, OpacityProperty, 0, alpha, 80, Motion.Out, 120);
            return;
        }
        if (row.Entry.Card == null) return;
        int delay = scrolling ? 36 : 0;
        PlayScale(row.Scale, new DoubleAnimationUsingKeyFrames
        {
            KeyFrames =
            {
                new DiscreteDoubleKeyFrame(.81, TimeSpan.Zero),
                new DiscreteDoubleKeyFrame(.81, TimeSpan.FromMilliseconds(delay)),
                new SplineDoubleKeyFrame(1.016, TimeSpan.FromMilliseconds(delay + 145), new KeySpline(.18, .8, .31, 1)),
                new EasingDoubleKeyFrame(.996, TimeSpan.FromMilliseconds(delay + 222), Motion.Out),
                new EasingDoubleKeyFrame(1, TimeSpan.FromMilliseconds(delay + 278), Motion.Smooth)
            }
        });
        Motion.From(row.Face, OpacityProperty, 0, alpha, 145, Motion.Out, delay);
    }

    private void BounceUndo() => PlayScale(UndoScale, new DoubleAnimationUsingKeyFrames
    {
        KeyFrames =
        {
            new EasingDoubleKeyFrame(1.25, TimeSpan.FromMilliseconds(174), Motion.Smooth),
            new EasingDoubleKeyFrame(.93, TimeSpan.FromMilliseconds(388), Motion.Smooth),
            new EasingDoubleKeyFrame(1, TimeSpan.FromMilliseconds(568), Motion.Smooth)
        }
    });

    // Retire the actual row in a non-interactive layer at its old screen
    // position. A quick undo removes it by occurrence token before re-entry.
    private void Retire(Row row)
    {
        var face = row.Face;
        var location = VisualTreeHelper.GetOffset(face);
        var top = location.Y + row.Offset.Y - Scroll.VerticalOffset;
        face.Width = face.ActualWidth;
        face.Height = face.ActualHeight;
        Rows.Children.Remove(face);
        row.Offset.BeginAnimation(TranslateTransform.YProperty, null);
        if (face.Height > Viewport.ActualHeight)
        {
            var visibleTop = Math.Max(0, -top);
            var visibleBottom = Math.Min(face.Height, Viewport.ActualHeight - top);
            face.RenderTransformOrigin = new(.5, (visibleTop + visibleBottom) / (2 * face.Height));
        }
        Canvas.SetLeft(face, location.X - face.Margin.Left);
        Canvas.SetTop(face, top - face.Margin.Top);
        Departures.Children.Add(face);
        outgoing[row.Entry.Token] = face;
        var fade = new DoubleAnimationUsingKeyFrames
        {
            FillBehavior = FillBehavior.Stop,
            KeyFrames =
            {
                new DiscreteDoubleKeyFrame(face.Opacity, TimeSpan.Zero),
                new SplineDoubleKeyFrame(0, TimeSpan.FromMilliseconds(145), new KeySpline(.3, .13, .56, 1))
            }
        };
        fade.Completed += (_, _) =>
        {
            if (outgoing.GetValueOrDefault(row.Entry.Token) != face) return;
            outgoing.Remove(row.Entry.Token);
            Departures.Children.Remove(face);
        };
        face.Opacity = 0;
        face.BeginAnimation(OpacityProperty, fade);
        var start = row.Scale.ScaleX;
        PlayScale(row.Scale, new DoubleAnimationUsingKeyFrames
        {
            KeyFrames =
            {
                new DiscreteDoubleKeyFrame(start, TimeSpan.Zero),
                new LinearDoubleKeyFrame(start + (.78 - start) * (.036 / .22), TimeSpan.FromMilliseconds(36)),
                new SplineDoubleKeyFrame(.78, TimeSpan.FromMilliseconds(145), new KeySpline(.3, .13, .56, 1))
            }
        });
    }

    private string SurfaceKey(Row row) =>
        stack.Running && stack.Entries.FirstOrDefault()?.Token == row.Entry.Token ? "StackHead" : "StackRow";

    private void CrossingSurface(Row row)
    {
        // Briefly make crossing rows opaque so two titles never show through one another.
        var brush = ((SolidColorBrush)Appearance.Resource(SurfaceKey(row))).Clone();
        var solid = ((SolidColorBrush)Appearance.Resource("Surface")).Color;
        var fill = new ColorAnimationUsingKeyFrames
        {
            FillBehavior = FillBehavior.Stop,
            KeyFrames =
            {
                new LinearColorKeyFrame(brush.Color, TimeSpan.Zero),
                new LinearColorKeyFrame(solid, TimeSpan.FromMilliseconds(20)),
                new LinearColorKeyFrame(solid, TimeSpan.FromMilliseconds(210)),
                new LinearColorKeyFrame(brush.Color, TimeSpan.FromMilliseconds(500))
            }
        };
        row.Face.Background = brush;
        fill.Completed += (_, _) =>
        {
            if (row.Face.Background == brush)
                row.Face.SetResourceReference(Border.BackgroundProperty, SurfaceKey(row));
        };
        brush.BeginAnimation(SolidColorBrush.ColorProperty, fill);
    }

    private void Reflow(Dictionary<long, double> prior, bool reverse, bool closingGap, double oldOffset)
    {
        double offset = Math.Min(Scroll.ScrollableHeight, oldOffset);
        double middle = Scroll.ViewportHeight / 2;
        bool shifting = false;
        for (int i = 0; i < stack.Entries.Count; i++)
        {
            var row = rows[stack.Entries[i].Token];
            if (!prior.TryGetValue(row.Entry.Token, out var from)) continue;
            double to = Center(row) - offset;
            if (!InViewport(from, row) && !InViewport(to, row)) continue;
            if (reverse)
            {
                shifting = true;
                CrossingSurface(row);
                var move = new DoubleAnimationUsingKeyFrames { FillBehavior = FillBehavior.Stop };
                foreach (var (time, travel) in ReversalCurve)
                {
                    double y = travel <= .5 ? from + (middle - from) * 2 * travel - to : (middle - to) * 2 * (1 - travel);
                    move.KeyFrames.Add(new LinearDoubleKeyFrame(y, TimeSpan.FromMilliseconds(500 * time)));
                }
                row.Offset.BeginAnimation(TranslateTransform.YProperty, move);
                row.Face.BeginAnimation(Panel.ZIndexProperty, new Int32Animation(i + 1, i + 1, TimeSpan.FromMilliseconds(500))
                    { FillBehavior = FillBehavior.Stop });
            }
            else if (Math.Abs(from - to) >= .5 || row.Offset.HasAnimatedProperties)
            {
                shifting = true;
                row.Face.BeginAnimation(Panel.ZIndexProperty, null);
                Motion.From(row.Offset, TranslateTransform.YProperty, from - to, 0, closingGap ? 195 : 210,
                    Motion.Out, closingGap ? 99 : 0);
            }
        }
        if (shifting || closingGap)
        {
            HoverAt(null);
            hoverDelay.Stop();
            hoverDelay.Interval = TimeSpan.FromMilliseconds(reverse ? 520 : closingGap ? 314 : 230);
            hoverDelay.Start();
        }
    }
}
