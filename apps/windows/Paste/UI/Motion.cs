using System.Diagnostics;
using System.Windows.Media.Animation;

namespace Paste;

// Each property has a single destination (its base value). A new gesture takes
// over at the current presentation value, without stacking clocks or holding
// a completed animation over the next layout pass.
internal static class Motion
{
    public static readonly IEasingFunction Out = new CubicEase { EasingMode = EasingMode.EaseOut };
    public static readonly IEasingFunction Smooth = new SineEase { EasingMode = EasingMode.EaseInOut };
    public static readonly IEasingFunction Snappy = new Spring(0);
    public static readonly IEasingFunction Lift = new Spring(.12);
    public static readonly IEasingFunction Drop = new Spring(.22);
    public static readonly IEasingFunction Pulse = new Spring(.34);

    // Damped step response. Normalize the endpoint so a clock can be interrupted
    // or removed at its duration without a one-frame jump.
    internal sealed class Spring(double bounce) : IEasingFunction
    {
        private readonly double damping = 1 - bounce;
        private double Response(double fraction)
        {
            double t = 2 * Math.PI * fraction;
            if (damping == 1) return 1 - (1 + t) * Math.Exp(-t);
            var frequency = Math.Sqrt(1 - damping * damping);
            return 1 - Math.Exp(-damping * t) *
                (Math.Cos(frequency * t) + damping / frequency * Math.Sin(frequency * t));
        }

        public double Ease(double normalizedTime) => Response(normalizedTime) / Response(1);
    }

    public static void To<T>(T target, DependencyProperty property, double end, int ms, IEasingFunction? ease = null)
        where T : DependencyObject, IAnimatable
    {
        if (ms > 0 && Appearance.Motion && (double)target.GetAnimationBaseValue(property) == end) return;
        From(target, property, (double)target.GetValue(property), end, ms, ease);
    }

    public static void From<T>(T target, DependencyProperty property, double start, double end,
                               int ms, IEasingFunction? ease = null, int delay = 0)
        where T : DependencyObject, IAnimatable
    {
        target.SetValue(property, end);
        if (ms <= 0 || start == end || !Appearance.Motion)
        {
            target.BeginAnimation(property, null);
            return;
        }

        var time = TimeSpan.FromMilliseconds(ms);
        if (delay > 0)
        {
            var wait = TimeSpan.FromMilliseconds(delay);
            target.BeginAnimation(property, new DoubleAnimationUsingKeyFrames
            {
                FillBehavior = FillBehavior.Stop,
                KeyFrames =
                {
                    new DiscreteDoubleKeyFrame(start, TimeSpan.Zero),
                    new DiscreteDoubleKeyFrame(start, wait),
                    new EasingDoubleKeyFrame(end, wait + time, ease ?? Out)
                }
            });
        }
        else
        {
            target.BeginAnimation(property, new DoubleAnimation(start, end, time)
            {
                EasingFunction = ease ?? Out,
                FillBehavior = FillBehavior.Stop
            });
        }
    }

    public static void Scale(ScaleTransform scale, double end, int ms, IEasingFunction ease)
    {
        To(scale, ScaleTransform.ScaleXProperty, end, ms, ease);
        To(scale, ScaleTransform.ScaleYProperty, end, ms, ease);
    }

    public static void Bounce(ScaleTransform scale, double trough, int attack, int release, IEasingFunction ease)
    {
        if (!Appearance.Motion) return;
        var animation = new DoubleAnimationUsingKeyFrames
        {
            FillBehavior = FillBehavior.Stop,
            KeyFrames =
            {
                new EasingDoubleKeyFrame(trough, TimeSpan.FromMilliseconds(attack), Smooth),
                new EasingDoubleKeyFrame(1, TimeSpan.FromMilliseconds(attack + release), ease)
            }
        };
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, animation);
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, animation);
    }
}

// Native HWND placement and ScrollViewer offsets are not animatable WPF
// properties. Sample only while moving, once per rendered frame. The deadline
// also finishes an exit when Windows suspends rendering on a hidden desktop.
internal sealed class FrameMotion
{
    private readonly DispatcherTimer deadline = new(DispatcherPriority.Render);
    private Action<double>? draw;
    private Action? completed;
    private long start;
    private int duration;
    public bool Running => draw != null;

    public FrameMotion() => deadline.Tick += (_, _) => Finish();

    public void Run(int ms, Action<double> update, Action? done = null)
    {
        Stop();
        if (ms <= 0 || !Appearance.Motion)
        {
            update(1);
            done?.Invoke();
            return;
        }
        draw = update;
        completed = done;
        duration = ms;
        start = Stopwatch.GetTimestamp();
        CompositionTarget.Rendering += Render;
        deadline.Interval = TimeSpan.FromMilliseconds(ms + 24);
        deadline.Start();
        update(0);
    }

    private void Render(object? sender, EventArgs e)
    {
        double progress = Stopwatch.GetElapsedTime(start).TotalMilliseconds / duration;
        if (progress >= 1 || !Appearance.Motion) Finish();
        else draw?.Invoke(progress);
    }

    public void Finish()
    {
        var last = draw;
        var callback = completed;
        Stop();
        last?.Invoke(1);
        callback?.Invoke();
    }

    public void Stop()
    {
        if (!Running) return;
        CompositionTarget.Rendering -= Render;
        deadline.Stop();
        draw = null;
        completed = null;
    }
}
