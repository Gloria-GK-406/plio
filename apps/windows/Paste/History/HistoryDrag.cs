using System.Windows.Controls.Primitives;

namespace Paste;

internal partial class HistoryWindow
{
    private Point down;
    private CardView? pressed;
    private bool collapseOnUp, acceptedInside;
    private Card[] moving = [];
    private Pinboard? movingBoard;
    private CardView? dropMark;
    private readonly Dictionary<string, double> reorderOffsets = [];
    private int previewBoundary = -1, previewDestination;
    private long lastEdgeScroll;

    internal bool IsDragging(Card card) => dragging && moving.Any(c => c.Id == card.Id);

    private void CardDown(object sender, MouseButtonEventArgs e)
    {
        if (!ready || Editing || modal || Ancestor<CardView>(e.OriginalSource) is not { } view) return;
        var card = view.Card;
        if (e.ChangedButton == MouseButton.Right)
        {
            e.Handled = true;
            CardMenu(view, card);
            return;
        }
        if (e.ChangedButton != MouseButton.Left) return;
        e.Handled = true;
        scrollMotion.Stop();
        wheelTarget = null;
        down = e.GetPosition(Deck);
        pressed = view;
        var keys = Keyboard.Modifiers;
        var doubleClick = e.ClickCount == 2;
        var plain = doubleClick && IsPlain(keys);
        collapseOnUp = keys == ModifierKeys.None && Selection.Multiple && Selection.Contains(card.Id);
        // A modified first click can extend a range. A plain-text double-click
        // always targets the clicked card, just like the macOS deck.
        if (plain) Selection.Single(card.Id);
        else if (keys.HasFlag(ModifierKeys.Shift)) Selection.Extend(card.Id, cards);
        else if (keys.HasFlag(ModifierKeys.Control)) Selection.Toggle(card.Id);
        else if (!collapseOnUp) Selection.Single(card.Id);
        UpdateSelection();
        if (doubleClick) { pressed = null; Deliver(plain); }
        else Deck.CaptureMouse();
    }

    private void CardUp(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Left) return;
        if (Deck.IsMouseCaptured) Deck.ReleaseMouseCapture();
        if (collapseOnUp && pressed?.DataContext is Card card)
        {
            Selection.Single(card.Id);
            UpdateSelection();
        }
        pressed = null;
    }

    internal static bool DragThreshold(Point a, Point b) =>
        Math.Abs(a.X - b.X) >= SystemParameters.MinimumHorizontalDragDistance ||
        Math.Abs(a.Y - b.Y) >= SystemParameters.MinimumVerticalDragDistance;

    private async void CardMove(object sender, MouseEventArgs e)
    {
        if (pressed == null || e.LeftButton != MouseButtonState.Pressed || dragging ||
            !DragThreshold(e.GetPosition(Deck), down)) return;
        var origin = pressed;
        pressed = null;
        Deck.ReleaseMouseCapture();
        if (origin.DataContext is not Card card || !Selection.Contains(card.Id)) return;
        if (!BeginCardDrag()) return;
        var ids = moving.Select(c => c.Id).ToArray();
        var opened = session;
        try
        {
            using var payload = await Host.Delivery.PrepareAsync(ids, false, true, Host.State.ClearGeneration);
            if (opened != session || Mouse.LeftButton != MouseButtonState.Pressed || !IsVisible) return;
            var result = DragDrop.DoDragDrop(origin, payload.ForDrag(), DragDropEffects.Copy);
            if (result != DragDropEffects.None && !acceptedInside)
            {
                payload.HandedOff();
                Dismiss();
            }
        }
        catch (Exception error) { Host.Notice(DesktopHost.Describe(error)); }
        finally { EndCardDrag(); }
    }

    internal bool BeginCardDrag()
    {
        if (dragging || !IsPresented) return false;
        moving = Selected;
        if (moving.Length == 0) return false;
        dragging = true;
        acceptedInside = false;
        hover = null;
        UpdateSelection();
        HideSearchOverlays();
        return true;
    }

    internal void EndCardDrag()
    {
        HideDropMark();
        ShowBoardDestination(null);
        moving = [];
        dragging = false;
        if (IsPresented) UpdateSelection();
        ResumeRefresh();
    }

    private BoardTab? destinationTab;

    private void ShowBoardDestination(BoardTab? target)
    {
        if (target == destinationTab && movingBoard == null) return;
        destinationTab = target;
        var from = movingBoard == null ? -1 : boardTabs.FindIndex(item => item.BoardId == movingBoard.Id);
        var to = target == null ? -1 : boardTabs.IndexOf(target);
        for (int i = 0; i < boardTabs.Count; i++)
        {
            var tab = boardTabs[i];
            tab.Drag(i == from, i == to && moving.Length != 0);
            double shift = 0;
            if (Appearance.Motion && from >= 0 && to >= 0 && from != to)
            {
                if (i == from)
                {
                    var start = tab.TranslatePoint(new(0, 0), Tabs).X;
                    var end = target!.TranslatePoint(new(0, 0), Tabs).X;
                    shift = end - start + (to > from ? target.ActualWidth - tab.ActualWidth : 0);
                }
                else if (i > from && i <= to) shift = -boardTabs[from].ActualWidth - 6;
                else if (i < from && i >= to) shift = boardTabs[from].ActualWidth + 6;
            }
            Motion.To(tab.Offset, TranslateTransform.XProperty, shift, 240, Motion.Lift);
        }
    }

    private void ConnectBoardDrag(BoardTab tab, Pinboard group)
    {
        var origin = new Point();
        tab.PreviewMouseLeftButtonDown += (_, e) => origin = e.GetPosition(tab);
        tab.PreviewMouseMove += (_, e) =>
        {
            if (!tab.IsMouseCaptured || dragging || e.LeftButton != MouseButtonState.Pressed ||
                !DragThreshold(e.GetPosition(tab), origin)) return;
            tab.ReleaseMouseCapture();
            dragging = true;
            movingBoard = group;
            ShowBoardDestination(null);
            UpdateSelection();
            try
            {
                DragDrop.DoDragDrop(tab, new DataObject("Paste.Pinboard", "move"), DragDropEffects.Move);
            }
            finally
            {
                ShowBoardDestination(null);
                movingBoard = null;
                tab.Drag(false, false);
                dragging = false;
                if (IsPresented) UpdateSelection();
                ResumeRefresh();
            }
        };
        tab.AllowDrop = true;
        tab.DragOver += (_, e) =>
        {
            if (previewBoundary >= 0) HideDropMark();
            e.Handled = true;
            e.Effects = moving.Length > 0 ? DragDropEffects.Copy :
                movingBoard != null && movingBoard.Id != group.Id ? DragDropEffects.Move : DragDropEffects.None;
            ShowBoardDestination(e.Effects != DragDropEffects.None ? tab : null);
        };
        tab.DragLeave += (_, _) =>
        {
            if (destinationTab == tab) ShowBoardDestination(null);
        };
        tab.Drop += (_, e) =>
        {
            ShowBoardDestination(null);
            e.Handled = true;
            e.Effects = DragDropEffects.None;
            if (moving.Length > 0)
            {
                acceptedInside = true;
                e.Effects = DragDropEffects.Copy;
                tab.Acknowledge();
                ChangePins(moving, [group.Id], []);
            }
            else if (movingBoard is { } source && source.Id != group.Id)
            {
                var order = Boards.Select(b => b.Id).ToList();
                int to = order.IndexOf(group.Id);
                order.Remove(source.Id);
                order.Insert(to, source.Id);
                e.Effects = DragDropEffects.Move;
                Change(() => Host.Engine.ReorderBoards([.. order]));
            }
        };
    }

    // Use the fixed, untransformed slots for hit testing. The faces can then
    // cross the pointer without changing the proposed insertion boundary.
    private int Boundary(double x) => Math.Clamp(
        (int)Math.Floor((x + (Scroll?.HorizontalOffset ?? 0)) / Stride + .5), 0, cards.Count);

    internal int PreviewReorder(int boundary)
    {
        if (boundary == previewBoundary) return previewDestination;
        previewBoundary = boundary;
        var ids = moving.Select(c => c.Id).ToArray();
        var group = ids.ToHashSet();
        previewDestination = cards.Take(boundary).Count(c => !group.Contains(c.Id));
        if (!Appearance.Motion) return previewDestination;

        // Apply exactly the same removal and insertion order as move_items in
        // paste-core, without mutating the query, selection or stored board.
        var order = cards.Where(c => !group.Contains(c.Id)).Select(c => c.Id).ToList();
        order.InsertRange(previewDestination, ids);
        var next = order.Select((id, i) => (id, i)).ToDictionary(item => item.id, item => item.i);
        reorderOffsets.Clear();
        for (int i = 0; i < cards.Count; i++)
        {
            var id = cards[i].Id;
            if (next[id] != i) reorderOffsets[id] = (next[id] - i) * Stride;
        }
        foreach (var view in VisibleCards)
            if (view.DataContext is Card card) ApplyDragPreview(view, card.Id);
        return previewDestination;
    }

    internal void ApplyDragPreview(CardView view, string id)
    {
        if (previewBoundary < 0) return;
        Motion.To(view.Displacement, TranslateTransform.XProperty, reorderOffsets.GetValueOrDefault(id), 260, Motion.Lift);
    }

    private void DragOverDeck(object sender, DragEventArgs e)
    {
        e.Handled = true;
        e.Effects = DragDropEffects.None;
        if (moving.Length == 0 || searching || board == null) return;
        var point = e.GetPosition(Deck);
        if (Scroll is { } scroll && Environment.TickCount64 > lastEdgeScroll + 30)
        {
            lastEdgeScroll = Environment.TickCount64;
            if (point.X < 40) scroll.ScrollToHorizontalOffset(scroll.HorizontalOffset - 28);
            if (point.X > Deck.ActualWidth - 40) scroll.ScrollToHorizontalOffset(scroll.HorizontalOffset + 28);
        }
        var boundary = Boundary(point.X);
        if (boundary == previewBoundary && dropMark?.IsVisible != false)
        {
            e.Effects = DragDropEffects.Copy;
            return;
        }
        var destination = PreviewReorder(boundary);
        dropMark?.IndicateDrop(null);
        dropMark = null;
        // Retain an insertion caret when motion is off, or the dragged
        // placeholder has been recycled while auto-scrolling a long board.
        if (!Appearance.Motion || !VisibleCards.Any(v => v.DataContext is Card c && c.Id == moving[0].Id))
        {
            var receivers = cards.Where(c => !IsDragging(c)).ToArray();
            bool after = destination == receivers.Length;
            if (receivers.Length > 0)
            {
                string id = receivers[after ? destination - 1 : destination].Id;
                dropMark = VisibleCards.FirstOrDefault(v => v.DataContext is Card c && c.Id == id);
                dropMark?.IndicateDrop(after);
            }
        }
        e.Effects = DragDropEffects.Copy;
    }

    private void DragLeftDeck(object sender, DragEventArgs e)
    {
        if (!new Rect(Deck.RenderSize).Contains(e.GetPosition(Deck))) HideDropMark();
    }

    private void HideDropMark()
    {
        dropMark?.IndicateDrop(null);
        dropMark = null;
        previewBoundary = -1;
        if (reorderOffsets.Count == 0) return;
        foreach (var view in VisibleCards)
            if (view.DataContext is Card c && reorderOffsets.ContainsKey(c.Id))
                Motion.To(view.Displacement, TranslateTransform.XProperty, 0, 260, Motion.Lift);
        reorderOffsets.Clear();
    }

    private void DropOnDeck(object sender, DragEventArgs e)
    {
        e.Handled = true;
        e.Effects = CommitReorder(Boundary(e.GetPosition(Deck).X)) ? DragDropEffects.Copy : DragDropEffects.None;
    }

    internal bool CommitReorder(int boundary)
    {
        if (moving.Length == 0 || searching || board == null || modal || !IsPresented) return false;
        var ids = moving.Select(c => c.Id).ToArray();
        int destination = PreviewReorder(boundary);
        var group = board;
        acceptedInside = true;
        Change(() => Host.Engine.Batch(ids, new { action = "move", pinboard_id = group, to_index = destination }));
        return true;
    }
}
