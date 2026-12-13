using System.Text;
using System.Text.Json;
using System.Windows.Controls.Primitives;

namespace Paste;

internal partial class StackWindow : Window
{
    private sealed record Position(string Display, int Left, int Top);
    private sealed record Row(StackEntry Entry, Border Face, ScaleTransform Scale, TranslateTransform Offset)
    {
        public CancellationTokenSource? Reading { get; set; }
    }
    private const double Header = 52, Inset = 10, Gap = 7, MaxListHeight = 353;
    private Position? anchor;
    private readonly DesktopHost host;
    private readonly StackSession stack;
    private readonly Dictionary<long, Row> rows = [];
    private readonly string location;
    private System.Drawing.Point? moveOrigin;
    private System.Drawing.Point start;
    private long? dragToken;
    private bool internalDrop;
    private int layoutRequest;

    public StackWindow(DesktopHost host)
    {
        this.host = host;
        stack = host.Stack;
        location = Path.Combine(host.Engine.DirectoryPath, "stack-position.json");
        InitializeComponent();
        Logo.Source = Appearance.Logo;
        hoverDelay.Tick += (_, _) => { hoverDelay.Stop(); RefreshPointer(); };
        Scroll.AddHandler(Thumb.DragStartedEvent, new DragStartedEventHandler((_, _) => StopFollow()), true);
        Scroll.AddHandler(UIElement.ManipulationStartingEvent, new EventHandler<ManipulationStartingEventArgs>((_, _) => StopFollow()), true);
        linkUpdates.Tick += (_, _) => RefreshLinks();
        SourceInitialized += (_, _) => Appearance.Overlay(this, true);
        SizeChanged += (_, _) => RoundFrame();
        DpiChanged += (_, _) => Dispatcher.BeginInvoke(DispatcherPriority.Loaded, RoundFrame);
        IsVisibleChanged += (_, _) =>
        {
            if (IsVisible) return;
            StopMotion();
            moveOrigin = null;
            ResetPointer();
            linkUpdates.Stop();
            links.Clear();
            foreach (var row in rows.Values) row.Reading?.Cancel();
            rows.Clear();
            Rows.Children.Clear();
            layoutRequest++;
        };
    }

    public void Render()
    {
        if (stack.Phase == StackPhase.Closed) return;
        var appearing = !IsVisible || closing;
        if (closing) CancelDismissal();
        var changed = !previous.SequenceEqual(stack.Entries);
        var moving = changed && !appearing && Appearance.Motion;
        var reverse = reversal != stack.Reversal;
        reversal = stack.Reversal;
        var savedOffset = appearing ? 0 : Scroll.VerticalOffset;
        var pinned = savedOffset > 0 && savedOffset >= Scroll.ScrollableHeight - 1;
        var prior = moving ? rows.Values.ToDictionary(r => r.Entry.Token, r => Center(r) + r.Offset.Y - savedOffset) : null;
        bool closingGap = false;
        if (changed)
        {
            followTail.Stop();
            HoverAt(null);
        }
        var tail = stack.Entries.LastOrDefault();
        var follow = !appearing && previous.Length > 0 && tail != null &&
            (stack.Entries.Count > previous.Length && previous.Select(e => e.Token)
                .SequenceEqual(stack.Entries.Take(previous.Length).Select(e => e.Token)) ||
             rows.TryGetValue(tail.Token, out var last) && last.Entry.Pending && tail.Card != null);
        var allTokens = stack.Entries.Select(e => e.Token).ToHashSet();
        foreach (var id in rows.Keys.Where(k => !allTokens.Contains(k)).ToArray())
        {
            var removed = rows[id];
            removed.Reading?.Cancel();
            links.Remove(id);
            if (moving && stack.CanUndo && InViewport(prior![id], removed))
            {
                Retire(removed);
                closingGap = true;
            }
            else Rows.Children.Remove(removed.Face);
            rows.Remove(id);
        }
        int index = 0;
        foreach (var entry in stack.Entries)
        {
            bool added = false;
            if (!rows.TryGetValue(entry.Token, out var row) || row.Entry != entry)
            {
                added = true;
                if (row != null)
                {
                    row.Reading?.Cancel();
                    links.Remove(entry.Token);
                    Rows.Children.Remove(row.Face);
                }
                if (outgoing.Remove(entry.Token, out var leaving)) Departures.Children.Remove(leaving);
                rows[entry.Token] = row = MakeRow(entry);
                Rows.Children.Insert(index, row.Face);
                if (entry.Card is { Kind: "text" } card && card.Metadata.Characters > card.PreviewText.EnumerateRunes().Count())
                    _ = LoadFullTextAsync(row);
            }
            else if (!ReferenceEquals(Rows.Children[index], row.Face))
            {
                Rows.Children.Remove(row.Face);
                Rows.Children.Insert(index, row.Face);
            }
            row.Face.Margin = new(0, index == 0 ? 0 : Gap, 0, 0);
            var head = index == 0 && stack.Running;
            row.Face.SetResourceReference(Border.BackgroundProperty, head ? "StackHead" : "StackRow");
            if (SystemParameters.HighContrast)
            {
                row.Face.BorderThickness = new(head ? 2 : 1);
                row.Face.BorderBrush = head ? SystemColors.HighlightBrush : SystemColors.WindowTextBrush;
            }
            else row.Face.BorderThickness = new(0);
            var alpha = stack.Phase == StackPhase.Paused ? .62 : 1;
            if (added && moving) Enter(row, follow && Scroll.ScrollableHeight > 0, alpha);
            else Motion.To(row.Face, OpacityProperty, alpha, added ? 0 : 120);
            index++;
        }
        if (changed) previous = [.. stack.Entries];
        UpdateControls(closingGap, appearing);
        Resize(closingGap);
        Appearance.Protect(this, host.Settings.ShowDuringScreenSharing);
        if (appearing)
        {
            Motion.From(FrameOffset, TranslateTransform.YProperty, -5, 0, 200);
            Motion.From(Frame, OpacityProperty, 0, 1, 160);
            Show();
        }
        if (!changed) { RefreshPointer(); return; }
        linkUpdates.IsEnabled = links.Count > 0;
        if (links.Count > 0) RefreshLinks();
        var layout = ++layoutRequest;
        if (prior != null)
        {
            UpdateLayout();
            Reflow(prior, reverse, closingGap, savedOffset);
        }
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            if (layout != layoutRequest || !IsVisible) return;
            UpdateTextViewport();
            if (follow || pinned) FollowTail(savedOffset, follow);
            else Scroll.ScrollToVerticalOffset(savedOffset);
            RefreshPointer();
        });
    }

    private void UpdateControls(bool closingGap, bool appearing)
    {
        var paused = stack.Phase == StackPhase.Paused;
        var busy = stack.Request != null;
        var empty = stack.Entries.Count == 0;
        var reason = !stack.Running ? null : host.Settings.CopyOnly ? "已设置为仅复制" :
            stack.Advance ? "请手动粘贴" : host.StackKeyConflict ? "无法接管 Ctrl+V，请手动粘贴" : null;

        if (stack.CanUndo && !Undo.IsEnabled && closingGap) BounceUndo();
        Undo.IsEnabled = Undo.IsHitTestVisible = stack.CanUndo;
        Motion.To(Undo, OpacityProperty, stack.CanUndo ? 1 : 0, appearing ? 0 : 250);
        Resume.Visibility = paused ? Visibility.Visible : Visibility.Collapsed;
        Resume.IsEnabled = !host.State.Paused;
        Resume.ToolTip = stack.Notice ?? "继续收集与粘贴";
        Options.IsEnabled = !busy && stack.Open;
        Empty.Text = stack.Phase switch
        {
            StackPhase.Completed => "已发送",
            StackPhase.Paused => stack.Notice ?? "已暂停收集和粘贴",
            _ => stack.Notice ?? "按 Ctrl+C 开始收集"
        };
        if (empty && Empty.Visibility != Visibility.Visible && closingGap)
            Motion.From(Empty, OpacityProperty, 0, 1, 120, Motion.Out, 99);
        Empty.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        Notice.Text = stack.Notice;
        Notice.ToolTip = stack.Notice;
        Feedback.Visibility = Notice.Visibility = !empty && stack.Notice != null ? Visibility.Visible : Visibility.Collapsed;
        Retry.Visibility = stack.Retry != null && !busy ? Visibility.Visible : Visibility.Collapsed;
        Manual.Visibility = !empty && reason != null ? Visibility.Visible : Visibility.Collapsed;
        ManualReason.Text = reason;
        ManualReason.ToolTip = reason;
        CopyHead.IsEnabled = stack.CanCopyHead && !busy;
        Next.Visibility = stack.Advance ? Visibility.Visible : Visibility.Collapsed;
        Next.IsEnabled = !busy;
    }

    private void Resize(bool closingGap = false, bool immediate = false)
    {
        if (!IsVisible && File.Exists(location))
        {
            try { anchor = JsonSerializer.Deserialize<Position>(File.ReadAllText(location)); }
            catch (Exception ex) when (ex is JsonException or IOException or UnauthorizedAccessException) { }
        }
        var display = IsVisible ? Forms.Screen.FromHandle(Native.Handle(this)) :
            Forms.Screen.AllScreens.FirstOrDefault(s => s.DeviceName == anchor?.Display) ?? Forms.Screen.FromPoint(Forms.Cursor.Position);
        var area = display.WorkingArea;
        var scale = Native.Scale(new(area.Left + 1, area.Top + 1));
        var saved = anchor?.Display == display.DeviceName;
        var current = IsVisible ? PointToScreen(new()) : default;
        double x = saved ? area.Left + anchor!.Left : area.Right - (Width + 20) * scale;
        double y = saved ? area.Top + anchor!.Top : area.Top + 20 * scale;
        if (moveOrigin != null || immediate) (x, y) = (current.X, current.Y);

        // Measure the document at its final width, independent of a running
        // window resize. Scrollbar visibility must never rewrap the rows.
        var space = new Size(Width - 2 * Inset, double.PositiveInfinity);
        Footer.Measure(space);
        Rows.Measure(space);
        var chrome = Header + Inset + Footer.DesiredSize.Height;
        Viewport.MaxHeight = Math.Max(Viewport.MinHeight, Math.Min(MaxListHeight, area.Height / scale - chrome));
        var content = Math.Clamp(Rows.DesiredSize.Height, Viewport.MinHeight, Viewport.MaxHeight);
        var height = Math.Ceiling((chrome + content) * scale - .001) / scale;
        if (IsVisible && !immediate && Appearance.Motion && moveOrigin == null &&
            Math.Abs(current.X - x) <= 1 && Math.Abs(current.Y - y) <= 1 && y + height * scale <= area.Bottom)
        {
            ResizeTo(height, scale, closingGap);
            return;
        }
        resizeMotion.Stop();
        Native.Position(this, area, scale, Width, height, y, x);
    }

    private void StopFollow(object sender, MouseWheelEventArgs e) => StopFollow();

    private void StopFollow()
    {
        layoutRequest++;
        followTail.Stop();
    }
    private void Restore(object sender, RoutedEventArgs e) => stack.Restore();
    private void CloseStack(object sender, RoutedEventArgs e) => host.DismissStack();
    private void ContinueStack(object sender, RoutedEventArgs e) => host.ToggleStack();
    private void OpenSettings(object sender, RoutedEventArgs e) => host.ShowSettings();
    private void CopyClick(object sender, RoutedEventArgs e) => host.SendStack(false, manual: true);
    private void RetryClick(object sender, RoutedEventArgs e) => host.SendStack(false, retry: true);
    private void AdvanceClick(object sender, RoutedEventArgs e) => stack.Confirm();

    private void OptionsClick(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu { Placement = PlacementMode.Bottom, PlacementTarget = Options };
        if (host.AutomaticStack && stack.CanSend)
            menu.Items.Add(Appearance.ActionItem("复制队首", () => host.SendStack(false, manual: true)));
        var manual = Manual.IsVisible;
        var batch = Appearance.ActionItem(manual ? "全部复制" : "全部粘贴",
            () => host.SendStack(true, manual), host.HasPasteAll ? Shortcut.PasteAll : "");
        batch.IsEnabled = manual ? stack.CanCopyAll : host.AutomaticStack && stack.CanSendAll;
        menu.Items.Add(batch);
        var reverse = Appearance.ActionItem("反转顺序", stack.Reverse);
        reverse.IsEnabled = rows.Count > 1;
        menu.Items.Add(reverse);
        menu.Items.Add(new Separator());
        var plain = Appearance.ActionItem("以纯文本粘贴", stack.TogglePlain);
        plain.IsCheckable = true;
        plain.IsChecked = stack.Plain;
        menu.Items.Add(plain);
        menu.Items.Add(new Separator());
        menu.Items.Add(Appearance.ActionItem(stack.Running ? "暂停收集与粘贴" : "继续收集与粘贴", host.ToggleStack, host.StackKeys));
        Menus.Open(menu, host.Settings.ShowDuringScreenSharing);
    }

    private void BeginMove(object sender, MouseButtonEventArgs e)
    {
        resizeMotion.Stop();
        var origin = PointToScreen(new(0, 0));
        start = new((int)origin.X, (int)origin.Y);
        moveOrigin = Forms.Cursor.Position;
        TitleBar.CaptureMouse();
        e.Handled = true;
    }

    private void Moving(object sender, MouseEventArgs e)
    {
        if (moveOrigin is not { } from || e.LeftButton != MouseButtonState.Pressed) return;
        var point = Forms.Cursor.Position;
        Native.SetWindowPos(Native.Handle(this), -1, start.X + point.X - from.X, start.Y + point.Y - from.Y, 0, 0, 0x11);
    }

    private void EndMove(object sender, MouseButtonEventArgs e)
    {
        if (moveOrigin == null) return;
        moveOrigin = null;
        TitleBar.ReleaseMouseCapture();
        Resize(immediate: true);
        var screen = Forms.Screen.FromHandle(Native.Handle(this));
        var point = PointToScreen(new(0, 0));
        anchor = new Position(screen.DeviceName, (int)point.X - screen.WorkingArea.X, (int)point.Y - screen.WorkingArea.Y);
        try { File.WriteAllText(location, JsonSerializer.Serialize(anchor)); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { host.Notice("未能保存浮窗位置。"); }
    }
}
