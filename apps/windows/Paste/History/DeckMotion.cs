using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;

namespace Paste;

internal partial class HistoryWindow
{
    internal double Stride
    {
        get
        {
            // WPF rounds each item, not the whole strip. Even half a pixel
            // per card adds up in a long history at fractional DPI.
            var dpi = VisualTreeHelper.GetDpi(this).DpiScaleX;
            return Math.Round((CardLayout.Side + 14) * dpi) / dpi;
        }
    }
    private readonly Dictionary<string, bool> captures = [];
    private readonly Dictionary<string, CardTransition> transitions = [];
    private long mountedAt;
    private double? wheelTarget;
    private int switchDirection, pageVersion;

    private void ResetPageMotion()
    {
        switchDirection = 0;
        pageVersion++;
        Outgoing.Source = null;
        Motion.To(Page, OpacityProperty, 1, 0);
        Motion.To(PageOffset, TranslateTransform.XProperty, 0, 0);
        Motion.To(Outgoing, OpacityProperty, 0, 0);
        Motion.To(OutgoingOffset, TranslateTransform.XProperty, 0, 0);
    }

    private void SwitchPage()
    {
        var direction = switchDirection;
        switchDirection = 0;
        if (direction == 0 || !Appearance.Motion || !Page.IsArrangeValid ||
            Page.ActualWidth < 1 || Page.ActualHeight < 1) return;

        // The outgoing image is purely visual. It cannot take focus or deliver
        // a card from the previous board and lives only for the crossfade.
        var dpi = VisualTreeHelper.GetDpi(Page);
        var frame = new RenderTargetBitmap((int)Math.Ceiling(Page.ActualWidth * dpi.DpiScaleX),
            (int)Math.Ceiling(Page.ActualHeight * dpi.DpiScaleY), dpi.PixelsPerInchX, dpi.PixelsPerInchY, PixelFormats.Pbgra32);
        frame.Render(Page);
        var version = ++pageVersion;
        Outgoing.Source = frame;
        var fade = new DoubleAnimation(1, 0, TimeSpan.FromMilliseconds(165)) { EasingFunction = Motion.Out, FillBehavior = FillBehavior.Stop };
        fade.Completed += (_, _) =>
        {
            if (version != pageVersion) return;
            Outgoing.Source = null;
            Outgoing.BeginAnimation(OpacityProperty, null);
        };
        Outgoing.Opacity = 0;
        Outgoing.BeginAnimation(OpacityProperty, fade);
        Motion.From(OutgoingOffset, TranslateTransform.XProperty, 0, -24 * direction, 260, Motion.Snappy);
        Motion.From(PageOffset, TranslateTransform.XProperty, 36 * direction, 0, 260, Motion.Lift);
        Motion.From(Page, OpacityProperty, 0, 1, 245, Motion.Snappy);
    }

    private readonly record struct CardTransition(int Index, double? Offset, bool Reveal, bool Arrival, bool? Inserted);

    // Keep stable data contexts during metadata, membership and arrival updates.
    // The virtualized strip can then move the old faces without losing their
    // loaded thumbnails, in-flight animations or keyboard selection.
    private void UpdateCards(CardPage page, bool reset)
    {
        transitions.Clear();
        var old = cards.Select((c, i) => (c.Id, i)).ToDictionary(p => p.Id, p => p.i);
        var retained = page.Items.Select(c => c.Id).ToHashSet();
        var previous = new Dictionary<string, double>();
        if (!reset && Appearance.Motion)
        {
            foreach (var view in VisibleCards)
                if (view.DataContext is Card c && old.TryGetValue(c.Id, out int index))
                    previous[c.Id] = index * Stride + view.Displacement.X;
        }
        // Reset the selection and paging on a new query, but keep any shared
        // containers. A collection reset would flash all decoded thumbnails.
        if (cards.Count > 0 && !retained.Overlaps(old.Keys)) cards.Clear();
        else for (int i = cards.Count - 1; i >= 0; --i)
            if (!retained.Contains(cards[i].Id)) cards.RemoveAt(i);

        for (int i = 0; i < page.Items.Length; i++)
        {
            var card = page.Items[i];
            if (!old.ContainsKey(card.Id)) { cards.Insert(i, card); continue; }
            if (cards[i].Id != card.Id)
            {
                int source = i + 1;
                while (cards[source].Id != card.Id) source++;
                cards.Move(source, i);
            }
            var existing = cards[i];
            if (!existing.PinboardIds.SequenceEqual(card.PinboardIds) ||
                existing with { PinboardIds = card.PinboardIds } != card) cards[i] = card;
        }

        // File availability changes independently of the database record.
        foreach (var view in VisibleCards)
            if (view.DataContext is Card { Kind: "files" } file && retained.Contains(file.Id))
                view.ProbeFiles(file);

        if (Appearance.Motion)
        {
            mountedAt = Environment.TickCount64;
            for (int i = 0; i < cards.Count; i++)
            {
                string id = cards[i].Id;
                bool? inserted = captures.TryGetValue(id, out var fresh) && !page.TitleOnlyHitIds.Contains(id) ? fresh : null;
                var reveal = revealCards && i * Stride < ActualWidth;
                // An exact zero after a drag means the preview already reached
                // the committed slot. Cancel any previous translation there.
                double? offset = previous.TryGetValue(id, out double x) && old[id] != i ? x - i * Stride : null;
                if (reveal || inserted != null || offset != null)
                    transitions[id] = new(i, offset, reveal, captures.Count > 0, inserted);
            }
        }
        captures.Clear();
        revealCards = false;
    }

    internal void ApplyTransition(CardView view, string id)
    {
        if (!transitions.Remove(id, out var motion) || !Appearance.Motion || !IsPresented) return;
        // A virtualized row scrolled in later should not replay a stale arrival.
        if (Environment.TickCount64 - mountedAt > 340) return;
        if (motion.Offset is double offset) view.Reflow(offset, motion.Arrival);
        if (motion.Inserted is bool inserted) view.Arrive(!inserted);
        else if (motion.Reveal) view.Reveal(motion.Index);
    }

    private void ScrollTo(double to, int duration)
    {
        if (Scroll is not { } scroll) return;
        double x = scroll.HorizontalOffset;
        to = Math.Clamp(to, 0, scroll.ScrollableWidth);
        wheelTarget = to;
        if (Math.Abs(to - x) < 1 || !Appearance.Motion) duration = 0;
        scrollMotion.Run(duration, t => scroll.ScrollToHorizontalOffset(x + (to - x) * Motion.Out.Ease(t)),
            () => wheelTarget = null);
    }

    private void RevealFocus(Card card)
    {
        scrollMotion.Stop();
        wheelTarget = null;
        int index = cards.IndexOf(card);
        if (Scroll is not { } scroll || scroll.ViewportWidth < 1 || scroll.ExtentWidth < (index + 1) * Stride - 2)
        {
            Deck.ScrollIntoView(card);
            return;
        }
        var left = index * Stride;
        if (left < scroll.HorizontalOffset || left + Stride > scroll.HorizontalOffset + scroll.ViewportWidth)
            ScrollTo(left - (scroll.ViewportWidth - Stride) / 2, 200);
    }
}
