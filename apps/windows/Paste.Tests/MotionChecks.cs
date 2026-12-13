using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace Paste.Tests;

internal static partial class Program
{
    private static void StackMotionChecks(DesktopHost host, StackWindow window, Card color)
    {
        var stack = host.Stack;
        var moving = Appearance.Motion;
        var original = host.Windows;
        Border Face(int index) => (Border)window.Rows.Children[index];
        TranslateTransform Shift(int index) => (TranslateTransform)((TransformGroup)Face(index).RenderTransform).Children[1];
        var first = Face(0);
        host.ShowPanel();
        Check(!host.AutomaticStack && !host.StackKeyConflict && window.Notice.Visibility == Visibility.Collapsed,
            "temporary suspension while history is open is not a registration failure");
        host.Panel!.Dismiss();
        Pump(260);
        var startHeight = window.Height;
        var token = stack.Reserve();
        stack.Resolve(token, color);
        var last = Face(2);
        if (moving) Check(last.HasAnimatedProperties && Math.Abs(window.Height - startHeight) < 1,
            "resolved Stack row enters without a one-frame jump in window height");
        Pump(350);
        Check(window.Height > startHeight && last.Opacity == 1, "Stack grows to fit another row");
        stack.Reverse();
        if (moving)
        {
            window.HoverAt(new(50, 20));
            Check(Shift(0).HasAnimatedProperties && Shift(2).HasAnimatedProperties &&
                  Face(0).Background.HasAnimatedProperties && !window.Remove.IsVisible,
                  "reversal moves both ends with a crossing surface and hides stale hit targets");
        }
        Pump(90);
        stack.Reverse();
        Pump(570);
        Check(Face(0) == first && Face(2) == last && Shift(2).Y == 0 && Panel.GetZIndex(first) == 0,
            "interrupted reversal preserves row views and resets depth");
        var firstToken = stack.Entries[0].Token;
        stack.Remove(firstToken);
        Check(window.Rows.Children.Count == 2 && window.Departures.Children.Count == (moving ? 1 : 0) &&
            !window.Departures.IsHitTestVisible, "retiring row no longer participates in layout or input");
        if (moving)
        {
            window.HoverAt(new(50, 20));
            Check(Shift(0).HasAnimatedProperties && window.UndoScale.HasAnimatedProperties && !window.Remove.IsVisible,
                  "delayed gap closure hides stale remove targets and bounces undo");
        }
        stack.Restore();
        Check(stack.Entries[0].Token == firstToken && window.Departures.Children.Count == 0, "immediate undo removes fading copy");
        Pump(350);
        var expanded = window.ActualHeight;
        stack.Remove(firstToken);
        Pump(370);
        window.HoverAt(new(50, 20));
        Check(window.ActualHeight < expanded - 30 && window.Departures.Children.Count == 0 && window.Remove.IsVisible,
              "Stack closes a gap and makes the new target available");
        window.HoverAt(null);
        stack.Restore();
        Pump(330);
        stack.Remove(token);
        Pump(360);
        Check(window.Rows.Children.Count == 2 && window.Departures.Children.Count == 0 &&
              Math.Abs(window.Height - startHeight) < 1, "removed row released and Stack shrinks");
        stack.Add(Enumerable.Repeat(color, 10).ToArray());
        Pump(520);
        Check(window.Scroll.ScrollableHeight > 0 && Math.Abs(window.Scroll.ScrollableHeight - window.Scroll.VerticalOffset) < 2,
              "Stack follows its tail after a burst");
        var save = host.SaveWindowsAsync(original with { Animations = false, Theme = "dark" });
        Until(() => save.IsCompletedSuccessfully, "disable Stack motion");
        stack.Reverse();
        stack.Remove(stack.Entries[1].Token);
        Check(window.Departures.Children.Count == 0 && Shift(0).Y == 0 && Face(0).Background == Appearance.Resource("StackHead"),
              "visible Stack follows theme and reduced motion");
        save = host.SaveWindowsAsync(original);
        Until(() => save.IsCompletedSuccessfully, "restore Stack appearance");
        Console.WriteLine("PASS  Stack reversal, undo, departure, burst scrolling and reduced motion");
    }

    private static void ArrivalChecks(DesktopHost host)
    {
        var panel = host.Panel!;
        CardView? Face(string id) => panel.VisibleCards.FirstOrDefault(v => v.DataContext is Card c && c.Id == id);
        Card Capture(string text, bool inserted)
        {
            var captured = host.Engine.Capture(Sample(host.Engine, text));
            Check(captured.Inserted == inserted && captured.Card != null, "distinguish new and repeated items");
            var item = captured.Card!;
            panel.Refresh(arrival: item.Id, inserted: captured.Inserted);
            return item;
        }

        Pump(550);
        var previous = panel.FocusedCard!;
        var fresh = Capture("新的评审记录", true);
        // A software-rendered dispatcher can spend most of a short pulse
        // servicing frames before it admits a background test timer. Observe
        // the rendered frames themselves, including the temporary z-order.
        void Observe(Func<bool> condition, string reason)
        {
            if (!Appearance.Motion) return;
            var sampled = false;
            void OnFrame(object? sender, EventArgs args) => sampled |= condition();
            CompositionTarget.Rendering += OnFrame;
            try { Until(() => sampled, reason); }
            finally { CompositionTarget.Rendering -= OnFrame; }
        }
        Observe(() => Face(fresh.Id) is { } view && view.Sheen.Opacity > 0 && view.PulseScale.ScaleX < 1 &&
            Face(previous.Id)?.Displacement.X < 0, "arrival scales, shines and moves its neighbour");
        Until(() => panel.FocusedCard?.Id == fresh.Id && Face(fresh.Id) != null, "new card selected");
        Pump(570);
        Check(Face(fresh.Id)!.Sheen.Opacity == 0 && Face(fresh.Id)!.PulseScale.ScaleX == 1 &&
              Face(previous.Id)!.Displacement.X == 0, "arrival settles");
        UIElement? Row() => panel.Deck.ItemContainerGenerator.ContainerFromIndex(0) as UIElement;
        for (int i = 0; i < 3; i++)
        {
            Capture("周五前完成", i == 0);
            var latest = Capture("新的评审记录", false);
            Observe(() => Face(fresh.Id) is { } view && view.Card.UpdatedAt == latest.UpdatedAt &&
                view.PulseScale.ScaleX < 1 && view.Sheen.Opacity > 0 && Row() is { } row && Panel.GetZIndex(row) > 0,
                "repeat capture pulses and sweeps above its neighbours");
            Until(() => panel.FocusedCard?.UpdatedAt == latest.UpdatedAt && panel.FocusedCard.Id == fresh.Id &&
                panel.Deck.Items.OfType<Card>().Skip(1).First().PreviewText == "周五前完成", "burst moves duplicate to the front");
            Pump(570);
            Check(Row() is { } face && Panel.GetZIndex(face) == 0, "arrival releases temporary z-order");
        }
        panel.Refresh();
        Pump(120);
        Check(Face(fresh.Id)!.Sheen.Opacity == 0 && Face(fresh.Id)!.CardFace.Opacity == 1,
            "routine refresh never replays arrival");
        Console.WriteLine("PASS  live inserts, burst, duplicate and metadata motion");
    }

    private static void MotionChecks(DesktopHost host, Card text, Card color, Pinboard work)
    {
        var panel = host.Panel!;
        var original = host.Windows;
        bool moving = Appearance.Motion;
        void Configure(WindowPreferences preferences)
        {
            var save = host.SaveWindowsAsync(preferences);
            Until(() => save.IsCompleted, "save appearance");
            save.GetAwaiter().GetResult();
            Check(WindowPreferences.Load(host.Engine.DirectoryPath) == preferences, "appearance is profile-local and persistent");
        }
        BoardTab Tab(string? id) => panel.Tabs.Children.OfType<BoardTab>().Single(t => t.BoardId == id);
        void SelectBoard(string? id) => Tab(id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        CardView? Face(string id) => panel.VisibleCards.FirstOrDefault(v => v.DataContext is Card c && c.Id == id);
        void WaitForCard(string id) => Until(() => panel.FocusedCard?.Id == id && Face(id) != null, "realized selection");

        Check(HistoryWindow.SlideDistance(298, 1, false) == 215 &&
              HistoryWindow.SlideDistance(447, 1.5, true) == 42, "slide distance avoids monitor below");
        Check(Motion.Lift.Ease(0) == 0 && Motion.Lift.Ease(1) == 1 && Motion.Lift.Ease(.55) > .85, "spring endpoints");
        Check(panel.ActualHeight == HistoryWindow.PanelHeight && Face(text.Id)?.ActualWidth == panel.Stride,
            "native card stride and panel geometry");
        Pump(320);
        Check(Face(text.Id)?.Outline.Opacity == 1 && Face(color.Id)?.Outline.Opacity == 0,
              "only selected card has outline");
        var initial = Face(text.Id)!;
        var width = Tab(work.Id).ActualWidth;
        panel.Hover(color);
        Until(() => initial.Memberships.Opacity == 0 && Face(color.Id)?.Memberships.Opacity == 1,
              "hover finishes the membership fade", 600);
        Check(panel.Selection.Focus == text.Id && Tab(work.Id).ActualWidth == width,
              "hover expands names without moving tab hit targets or selection");
        panel.Hover(null);
        var originalColor = Face(color.Id)!.Card;
        panel.Refresh();
        Pump(240);
        Check(ReferenceEquals(Face(text.Id), initial), "metadata refresh retains unchanged card view");
        Check(ReferenceEquals(Face(color.Id)!.Card, originalColor), "unchanged swatch retains its data context");

        var tab = Tab(work.Id);
        tab.Drag(false, true);
        Pump(250);
        var drawing = (Border)tab.Content;
        Check(tab.ActualWidth == width && Math.Abs(drawing.RenderTransform.Value.M11 - (moving ? 1.08 : 1)) < .01,
            "drop indication keeps target geometry");
        tab.Drag(false, false);
        tab.Acknowledge();
        Pump(380);
        Check(drawing.RenderTransform.Value.M11 == 1, "drop pulse returns to rest");

        ((Button)panel.Tabs.Children[^1]).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Pump(240);
        Check(panel.Editing && panel.EditIcon.Content is Button && panel.Editor.Opacity == 1, "inline group color editor opens");
        KeyPress(panel, Key.Escape);
        Pump(80);
        Check(!panel.Editing && panel.TabScroll.IsVisible && panel.Boards.Length == 3, "cancel group creation");

        SelectBoard(work.Id);
        Until(() => panel.Deck.Items.Count == 2 && panel.ScopeBoard == work.Id, "enter work board");
        if (moving) Check(panel.Outgoing.Source != null || panel.PageOffset.HasAnimatedProperties, "board transition started");
        SelectBoard(null);
        Until(() => panel.Deck.Items.Count == 6 && panel.ScopeBoard == null, "reverse board switch");
        Pump(360);
        Check(panel.Outgoing.Source == null && panel.Page.Opacity == 1 && panel.PageOffset.X == 0 &&
              Math.Abs(panel.PillPosition.X - Tab(null).TranslatePoint(new(0, 0), panel.Tabs).X) < 1,
              "old board released and active pill reaches correct tab");

        SelectBoard(work.Id);
        Until(() => panel.Deck.Items.Count == 2 && panel.VisibleCards.Count == 2, "settle work board for drag");
        Pump(300);
        var row = panel.Deck.Items.OfType<Card>().ToArray();
        Check(panel.BeginCardDrag() && panel.PreviewReorder(2) == 1, "compute insertion after removing dragged card");
        Pump(320);
        Check(Face(row[0].Id)?.Displacement.X == (moving ? panel.Stride : 0) &&
              Face(row[1].Id)?.Displacement.X == (moving ? -panel.Stride : 0) &&
              panel.Deck.Items.OfType<Card>().SequenceEqual(row), "drag previews slot exchange without changing stored order");
        panel.EndCardDrag();
        Pump(310);
        Check(panel.VisibleCards.All(v => v.Displacement.X == 0 && v.Opacity == 1) &&
              host.Engine.Query(new(work.Id)).Items.Select(c => c.Id).SequenceEqual(row.Select(c => c.Id)),
              "cancel drag restores both cards");
        Check(panel.BeginCardDrag() && panel.PreviewReorder(2) == 1, "begin drag from first slot");
        Pump(310);
        Check(panel.CommitReorder(2), "commit drag to last slot");
        panel.EndCardDrag();
        Until(() => panel.Deck.Items.OfType<Card>().FirstOrDefault()?.Id == row[1].Id, "reload stored drag order");
        Pump(320);
        Check(panel.Selection.Focus == row[0].Id && panel.VisibleCards.All(v => v.Displacement.X == 0),
              "committed drag keeps selection and removes temporary transforms");
        Check(panel.BeginCardDrag() && panel.CommitReorder(0), "drop first without preview delay");
        panel.EndCardDrag();
        Until(() => panel.Deck.Items.OfType<Card>().FirstOrDefault()?.Id == row[0].Id, "restore initial board order");

        panel.Dismiss();
        host.ShowPanel();
        panel.Width = 1446;
        WaitForCard(text.Id);
        Until(() => Face(color.Id) != null, "second card realized");
        if (moving) Check(Face(color.Id)!.Displacement.HasAnimatedProperties, "staggered card reveal scheduled");
        Pump(510);
        Check(panel.PanelBody.Opacity == 1 && panel.Toolbar.Opacity == 1 && panel.ToolbarOffset.Y == 0 &&
              panel.VisibleCards.All(v => v.CardFace.Opacity == 1 && v.Displacement.Y == 0),
              "staggered cards finish at their resting positions");
        KeyPress(panel, Key.Right);
        KeyPress(panel, Key.Left);
        Pump(280);
        Check(panel.Selection.Focus == text.Id && Face(text.Id)!.Lift.Y == (moving ? -4 : 0) &&
              Face(color.Id)!.Lift.Y == 0 && Face(color.Id)!.Outline.Opacity == 0,
              "rapid changes settle on only the final selection");

        host.TogglePanel();
        Check(!panel.IsPresented, "closing panel no longer handles commands");
        Pump(45);
        host.TogglePanel();
        panel.Width = 1446;
        WaitForCard(text.Id);
        Pump(410);
        Check(panel.IsPresented && panel.PanelBody.Opacity == 1 && panel.PanelBody.IsHitTestVisible,
              "reopening cancels the previous exit");
        KeyPress(panel, Key.Space);
        var frame = Application.Current.Windows.OfType<PreviewWindow>().Single();
        var before = frame.Pane!;
        RaiseKey(panel, Key.Escape);
        RaiseKey(panel, Key.Space);
        var after = frame.Pane!;
        Check((before == after) == moving && after.IsHitTestVisible, "same-card reversal resumes a live preview");
        RaiseKey(panel, Key.Escape);
        RaiseKey(panel, Key.Right);
        RaiseKey(panel, Key.Space);
        var switched = frame.Pane!;
        Check(switched != after && frame.Title == color.Title && panel.FocusedCard?.Id == color.Id,
              "changing the selected card replaces a retiring preview");
        var closeCount = 0;
        switched.Unloaded += (_, _) =>
        {
            closeCount++;
            switched.CloseNow(); // An outgoing pane must not hide its replacement.
        };
        RaiseKey(panel, Key.Escape);
        RaiseKey(panel, Key.Left);
        for (int i = 0; i < 8; i++)
        {
            KeyPress(panel, Key.Space);
            KeyPress(panel, Key.Escape);
        }
        KeyPress(panel, Key.Space);
        Pump(350);
        Check(closeCount == 1, "a pending preview close cannot be issued twice");
        Check(Application.Current.Windows.OfType<PreviewWindow>().Count(p => p.IsVisible) == 1, "preview reverses without a ghost window");
        KeyPress(panel, Key.Escape);
        Pump(190);
        Check(!frame.IsVisible && frame.Pane == null && frame.Title == "", "retired previews released");

        Configure(original with { Theme = "dark", Animations = false, Acrylic = 0 });
        var departing = panel.VisibleCards.ToArray();
        host.TogglePanel();
        Check(!panel.IsVisible && !Appearance.Motion, "disabled motion hides immediately");
        Until(() => panel.VisibleCards.Count == 0, "hidden deck releases all mounted cards");
        Check(departing.Length > 0 && departing.All(view => view.DataContext is not Card &&
              view.CardTitle.Text == "" && view.BodyText.Text == "" && view.LinkTitle.Text == "" &&
              view.FileName.Text == "" && view.Hex.Text == "" && view.Caption.Text == "" &&
              view.Photo.Source == null && view.AppIcon.Source == null && view.LinkCover.Source == null &&
              view.LinkIcon.Content == null && view.Swatch.Background == null && view.Header.ToolTip == null &&
              view.AppBadge.ToolTip == null && view.Caption.ToolTip == null && view.Memberships.Children.Count == 0 &&
              System.Windows.Automation.AutomationProperties.GetName(view) == ""), "reusable faces retain no previous content");
        host.ShowPanel();
        panel.Width = 1446;
        WaitForCard(text.Id);
        Check(panel.VisibleCards.Overlaps(departing) && Face(text.Id)!.BodyText.Text == text.PreviewText &&
              Face(text.Id)!.CardTitle.Text == text.Title, "reopen reuses and repopulates the empty views");
        Check(Appearance.Dark && panel.Background == Appearance.Resource("Base") && panel.PanelBody.Opacity == 1 &&
              Face(text.Id)!.CardFace.Opacity == 1 && Face(text.Id)!.Lift.Y == 0,
              "dark opaque fallback and reduced motion");
        Pump(100);
        Picture(panel, "history-dark");
        ReducedSearchChecks(panel);
        SelectBoard(work.Id);
        Until(() => panel.Deck.Items.Count == 2, "reduced motion switch");
        Check(panel.Outgoing.Source == null && panel.PageOffset.X == 0 && panel.Page.Opacity == 1,
            "reduced motion creates no outgoing layer");
        Check(panel.BeginCardDrag() && panel.PreviewReorder(2) == 1 &&
              panel.VisibleCards.All(v => v.Displacement.X == 0), "reduced motion keeps reorder targets stationary");
        panel.EndCardDrag();
        SelectBoard(null);
        Until(() => panel.Deck.Items.Count == 6 && Face(text.Id) != null, "return to history");
        Configure(original with { Theme = "light", Acrylic = 60 });
        Check(!Appearance.Dark && ((SolidColorBrush)Appearance.Resource("Glass")).Color.A == 102,
            "acrylic strength controls overlay tint");
        Configure(original);
        Pump(320);
        Picture(panel, "history");
        Console.WriteLine("PASS  interruption, stagger, stable hover, preview, themes and reduced motion");
    }
}
