using System.Windows.Controls.Primitives;

namespace Paste;

internal partial class StackWindow
{
    private long? hoveredToken;
    private ContextMenu? rowMenu;
    private long lastDragScroll;

    private void ViewportChanged(object sender, SizeChangedEventArgs e)
    {
        Viewport.Clip = new RectangleGeometry(new Rect(e.NewSize), 14, 14);
        Insertion.Width = Math.Max(0, e.NewSize.Width - 12);
        RefreshPointer();
    }

    private void RowsScrolled(object sender, ScrollChangedEventArgs e)
    {
        UpdateTextViewport();
        RefreshPointer();
    }
    private void ListMouseMove(object sender, MouseEventArgs e) => HoverAt(e.GetPosition(Viewport));
    private void ListMouseLeave(object sender, MouseEventArgs e) => HoverAt(null);
    private void RefreshPointer() => HoverAt(Viewport.IsMouseOver ? Mouse.GetPosition(Viewport) : null);

    private void ResetPointer()
    {
        HoverAt(null);
        if (rowMenu != null) rowMenu.IsOpen = false;
        Insertion.Visibility = Visibility.Collapsed;
    }

    // One floating button belongs to the occurrence under the pointer. It
    // takes no width from an image and can't stay attached to a recycled row.
    internal void HoverAt(Point? point)
    {
        if (point is { } p && !closing && !hoverDelay.IsEnabled && dragToken == null && stack.Request == null &&
            rowMenu?.IsOpen != true && !Scroll.IsMouseCaptureWithin && new Rect(Viewport.RenderSize).Contains(p))
        {
            var y = p.Y + Scroll.VerticalOffset;
            foreach (var row in rows.Values)
            {
                var top = VisualTreeHelper.GetOffset(row.Face).Y;
                if (y < top || y >= top + row.Face.ActualHeight) continue;
                if (Math.Abs(row.Offset.Y) > .5) break;
                hoveredToken = row.Entry.Token;
                Canvas.SetLeft(Remove, row.Face.ActualWidth - 26);
                Canvas.SetTop(Remove, top - Scroll.VerticalOffset + 6);
                Remove.Visibility = Visibility.Visible;
                return;
            }
        }
        hoveredToken = null;
        Remove.Visibility = Visibility.Collapsed;
    }

    private void RemoveClick(object sender, RoutedEventArgs e)
    {
        if (hoveredToken is not { } token || stack.Request != null) return;
        HoverAt(null);
        stack.Remove(token);
    }

    private void ShowRowMenu(Row row)
    {
        var token = row.Entry.Token;
        var index = stack.Entries.ToList().IndexOf(row.Entry);
        if (stack.Request != null || index == -1 || Math.Abs(row.Offset.Y) > .5) return;
        ResetPointer();
        var menu = rowMenu = new ContextMenu { PlacementTarget = row.Face, Placement = PlacementMode.MousePoint };
        void Step(string label, int delta)
        {
            var move = Appearance.ActionItem(label, () =>
            {
                int current = stack.Entries.ToList().IndexOf(row.Entry);
                if (current >= 0) stack.Move(token, current + delta);
            });
            move.IsEnabled = index + delta >= 0 && index + delta < stack.Entries.Count;
            menu.Items.Add(move);
        }
        Step("上移", -1);
        Step("下移", 1);
        menu.Items.Add(new Separator());
        menu.Items.Add(Appearance.ActionItem("移除", () => stack.Remove(token)));
        menu.Closed += (_, _) =>
        {
            if (rowMenu == menu) rowMenu = null;
            RefreshPointer();
        };
        Menus.Open(menu, host.Settings.ShowDuringScreenSharing);
    }

    private void RowInput(Row row)
    {
        var entry = row.Entry;
        var face = row.Face;
        Point? origin = null;
        face.PreviewMouseRightButtonUp += (_, e) =>
        {
            ShowRowMenu(row);
            e.Handled = true;
        };
        face.PreviewMouseLeftButtonDown += (_, e) =>
        {
            if (entry.Card == null || stack.Request != null || Math.Abs(row.Offset.Y) > .5) return;
            origin = e.GetPosition(face);
        };
        face.PreviewMouseLeftButtonUp += (_, _) => origin = null;
        face.MouseMove += async (_, e) =>
        {
            if (e.LeftButton != MouseButtonState.Pressed) { origin = null; return; }
            if (origin == null || dragToken != null || stack.Request != null ||
                !HistoryWindow.DragThreshold(origin.Value, e.GetPosition(face))) return;
            origin = null;
            dragToken = entry.Token;
            internalDrop = false;
            StopFollow();
            HoverAt(null);
            try
            {
                using var payload = await host.Delivery.PrepareAsync([entry.Card!.Id], stack.Plain, true, host.State.ClearGeneration);
                if (Mouse.LeftButton != MouseButtonState.Pressed || !IsVisible || closing || stack.Request != null ||
                    !rows.TryGetValue(entry.Token, out var live) || live != row) return;
                Motion.To(face, OpacityProperty, .45, 0);
                var result = DragDrop.DoDragDrop(face, payload.ForDrag(), DragDropEffects.Copy);
                if (result != DragDropEffects.None && !internalDrop)
                {
                    payload.HandedOff();
                    stack.Remove(entry.Token);
                }
            }
            catch (Exception ex) { host.Notice(DesktopHost.Describe(ex)); }
            finally
            {
                dragToken = null;
                Insertion.Visibility = Visibility.Collapsed;
                if (rows.TryGetValue(entry.Token, out var live) && live == row)
                    Motion.To(face, OpacityProperty, stack.Phase == StackPhase.Paused ? .62 : 1, 0);
                RefreshPointer();
            }
        };
    }

    internal (int Index, double Line)? DropPosition(long token, double y)
    {
        if (stack.Request != null || !rows.TryGetValue(token, out var source)) return null;
        int from = Rows.Children.IndexOf(source.Face), index = 0;
        if (from < 0) return null;
        foreach (var entry in stack.Entries)
        {
            if (y + Scroll.VerticalOffset < Center(rows[entry.Token])) break;
            index++;
        }
        if (index > from) index--;
        if (index == from) return null;
        var target = rows[stack.Entries[index].Token].Face;
        var line = VisualTreeHelper.GetOffset(target).Y - Scroll.VerticalOffset;
        line += index > from ? target.ActualHeight + Gap / 2 : -Gap / 2;
        return (index, Math.Clamp(line - 1, 0, Math.Max(0, Viewport.ActualHeight - 2)));
    }

    private void ListDragOver(object sender, DragEventArgs e)
    {
        e.Handled = true;
        e.Effects = DragDropEffects.None;
        if (dragToken is not { } token || stack.Request != null) return;
        var y = e.GetPosition(Viewport).Y;
        if (Environment.TickCount64 - lastDragScroll >= 24)
        {
            var delta = y < 18 ? -12 : y > Viewport.ActualHeight - 18 ? 12 : 0;
            if (delta != 0) Scroll.ScrollToVerticalOffset(Scroll.VerticalOffset + delta);
            lastDragScroll = Environment.TickCount64;
        }
        var target = DropPosition(token, y);
        Insertion.Visibility = target == null ? Visibility.Collapsed : Visibility.Visible;
        if (target != null) Canvas.SetTop(Insertion, target.Value.Line);
        e.Effects = DragDropEffects.Copy;
    }

    private void ListDragLeave(object sender, DragEventArgs e) => Insertion.Visibility = Visibility.Collapsed;

    private void ListDrop(object sender, DragEventArgs e)
    {
        Insertion.Visibility = Visibility.Collapsed;
        e.Handled = true;
        e.Effects = DragDropEffects.None;
        if (dragToken is not { } token || stack.Request != null) return;
        internalDrop = true;
        if (DropPosition(token, e.GetPosition(Viewport).Y) is { } target) stack.Move(token, target.Index);
        e.Effects = DragDropEffects.Copy;
    }
}
