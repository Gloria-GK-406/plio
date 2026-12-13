namespace Paste;

internal partial class HistoryWindow
{
    private readonly List<BoardTab> boardTabs = [];
    private FilterToken[] suggestions = [];
    private int highlighted = -1;
    private string? priorSuggestion;
    private readonly FrameMotion tabScrollMotion = new();

    private Button BarTool(string glyph, string hint, Action action)
    {
        var button = Appearance.Tool("", hint, action, true);
        button.Content = Appearance.Glyph(glyph, 20);
        button.Margin = new(4, 0, 4, 0);
        button.Height = button.Width = button.MinWidth = 28;
        var scale = new ScaleTransform();
        button.RenderTransformOrigin = new(.5, .5);
        button.RenderTransform = scale;
        button.MouseEnter += (_, _) => Motion.Scale(scale, Appearance.Motion ? 1.06 : 1, 160, Motion.Snappy);
        button.MouseLeave += (_, _) => Motion.Scale(scale, 1, 160, Motion.Snappy);
        return button;
    }

    private void BuildTabs()
    {
        boardTabs.Clear();
        Tabs.Children.Clear();
        SearchBoards.Children.Clear();
        SearchRow.MaxWidth = 636 + 16 + 28 + Math.Min(180, Boards.Length * 36);
        Tabs.Children.Add(BarTool("search", "搜索   Ctrl+F", () => BeginSearch()));
        var home = new BoardTab(null);
        home.Click += (_, _) => SwitchBoard(null);
        Tabs.Children.Add(home);
        foreach (var group in Boards)
        {
            var tab = new BoardTab(group);
            tab.Click += (_, _) => SwitchBoard(group.Id);
            tab.PreviewMouseRightButtonUp += (_, e) => { e.Handled = true; BoardMenu(tab, group); };
            ConnectBoardDrag(tab, group);
            HighlightGroupOnHover(tab, group);
            Tabs.Children.Add(tab);
            boardTabs.Add(tab);

            var token = new FilterToken("board", group.Id, group.Name);
            var pivot = new BoardTab(group, compact: true);
            pivot.Click += (_, _) => ToggleFilter(token);
            HighlightGroupOnHover(pivot, group);
            SearchBoards.Children.Add(pivot);
        }
        Tabs.Children.Add(BarTool("plus", "新建分组", () => EditGroup(null, [])));
        EmphasizeBoards();
        // Measure once after the new labels have been laid out, never on hover.
        Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
        {
            if (IsPresented && home.IsLoaded) SelectTab(false);
        });
    }

    private void SelectTab(bool animate)
    {
        if (searching) EmphasizeBoards();
        if (searching || Editing) return;
        var current = Tabs.Children.OfType<BoardTab>().FirstOrDefault(b => b.BoardId == board);
        if (current == null || current.ActualWidth <= 0) return;

        var x = current.TranslatePoint(new(0, 0), Tabs).X;
        var width = current.ActualWidth;
        var oldWidth = Pill.ActualWidth * PillScale.ScaleX;
        int duration = animate && oldWidth > 0 ? 280 : 0;
        Pill.Background = current.Fill;
        Pill.BorderBrush = current.Stroke;
        Pill.Width = width;
        Motion.From(PillScale, ScaleTransform.ScaleXProperty, oldWidth / width, 1, duration, Motion.Lift);
        Motion.To(PillPosition, TranslateTransform.XProperty, x, duration, Motion.Lift);

        var from = TabScroll.HorizontalOffset;
        var to = board == null ? 0 : Math.Clamp(x + width / 2 - TabScroll.ViewportWidth / 2, 0, TabScroll.ScrollableWidth);
        tabScrollMotion.Stop();
        if (Math.Abs(from - to) > 1)
            tabScrollMotion.Run(duration, t => TabScroll.ScrollToHorizontalOffset(from + (to - from) * Motion.Lift.Ease(t)));
    }

    private void HighlightGroupOnHover(Button button, Pinboard group)
    {
        button.MouseEnter += (_, _) => { HoverBoard = group.Id; UpdateSelection(); };
        button.MouseLeave += (_, _) =>
        {
            if (HoverBoard != group.Id) return;
            HoverBoard = null;
            UpdateSelection();
        };
    }

    private void EmphasizeBoards()
    {
        var active = MembershipCard is { } id ? cards.FirstOrDefault(c => c.Id == id) : null;
        if (searching)
        {
            foreach (var pivot in SearchBoards.Children.OfType<BoardTab>())
                pivot.HighlightShortcut(pivot.BoardId == filters.Board, active?.PinboardIds.Contains(pivot.BoardId!) == true);
        }
        foreach (var tab in boardTabs)
        {
            bool lit = active?.PinboardIds.Contains(tab.BoardId!) == true;
            tab.Highlight(lit, lit && hover != null && board != tab.BoardId);
        }
    }

    private static void EnterControl(FrameworkElement element, double start, int ms)
    {
        if (!Appearance.Motion) return;
        var scale = new ScaleTransform();
        element.RenderTransformOrigin = new(.5, .5);
        element.RenderTransform = scale;
        Motion.From(scale, ScaleTransform.ScaleXProperty, start, 1, ms, Motion.Snappy);
        Motion.From(scale, ScaleTransform.ScaleYProperty, start, 1, ms, Motion.Snappy);
        Motion.From(element, OpacityProperty, 0, 1, ms);
    }

    private void SetSearch(bool active)
    {
        bool changed = active != searching && IsPresented;
        searching = active;
        HideSearchOverlays();
        TabScroll.Visibility = active ? Visibility.Hidden : Visibility.Visible;
        if (active) switchDirection = 0;
        Motion.To(SearchRow, OpacityProperty, active ? 1 : 0, 0);
        if (changed && !active) EnterControl(TabScroll, .92, 220);
        if (changed && active) EnterControl(SearchGlass, .92, 220);
        SearchRow.IsHitTestVisible = active;
        if (!active)
        {
            SetBrowsingResults(false);
            SetQueryEmpty();
            Candidates.Children.Clear();
            filters.Clear();
            Tokens.Children.Clear();
            suggestions = [];
            highlighted = -1;
            priorSuggestion = null;
            sources = [];
        }
        UpdateClearButton();
    }

    private void BeginSearch()
    {
        if (!searching)
        {
            SetSearch(true);
            Refresh(reset: true);
        }
        FocusSearch();
        UpdateSuggestions();
    }

    private void SwitchBoard(string? next)
    {
        int Index(string? id) => Array.FindIndex(Boards, b => b.Id == id);
        switchDirection = searching ? 0 : Math.Sign(Index(next) - Index(board));
        board = next;
        HoverBoard = null;
        SetSearch(false);
        SelectTab(true);
        FocusSearch();
        Refresh(reset: true);
    }

    private void StepBoard(int delta, bool wrap)
    {
        var index = Array.FindIndex(Boards, group => group.Id == board) + 1;
        var count = Boards.Length + 1;
        var to = wrap ? (index + delta + count) % count : Math.Clamp(index + delta, 0, count - 1);
        SwitchBoard(to == 0 ? null : Boards[to - 1].Id);
    }

    private void QueryChanged(object sender, TextChangedEventArgs e)
    {
        if (!IsLoaded || suppressQuery || Editing) return;
        if (!searching) SetSearch(true);
        FilterPicker.IsOpen = false;
        UpdateClearButton();
        UpdateSuggestions();
        Refresh(reset: true, debounce: true);
    }

    private void KeyReleased(object sender, KeyEventArgs e)
    {
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        heldOnOpen &= Keyboard.Modifiers;
        if (!IsPresented || Editing) return;
        if (key is Key.LeftAlt or Key.RightAlt) e.Handled = true;
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt or Key.LeftShift or Key.RightShift
            or Key.LWin or Key.RWin) UpdateSelection();
    }

    private void KeyPressed(object sender, KeyEventArgs e)
    {
        if (FocusDraft()) { e.Handled = true; return; }
        if (BatchOverlay.IsVisible)
        {
            if (e.Key == Key.Escape) { e.Handled = true; CloseBatch(); }
            else if (e.Key == Key.Enter && e.OriginalSource is not Button)
            {
                e.Handled = true;
                if (batchDefault?.IsEnabled == true) batchDefault.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            }
            return;
        }
        if (!IsPresented || e.Key == Key.ImeProcessed || composing || modal) return;
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        var keys = Keyboard.Modifiers;
        heldOnOpen &= keys;
        if (Editing)
        {
            if (key is Key.Enter or Key.Escape || key == Key.Tab && nameEdit?.View != null)
            {
                e.Handled = true;
                FinishEdit(key != Key.Escape);
            }
            return;
        }
        if (key == Key.E && keys == ModifierKeys.Control)
        {
            e.Handled = true;
            if (!e.IsRepeat) BeginContentEdit();
            return;
        }
        if (ActivePreview != null)
        {
            e.Handled = true;
            if (key == Key.Escape || (key == Key.Space && !e.IsRepeat)) ClosePreview();
            else if (key == Key.Enter) Deliver(IsPlain(keys));
            else if (key == Key.C && keys == ModifierKeys.Control) Deliver(copy: true);
            return;
        }
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftAlt or Key.RightAlt or Key.LeftShift or Key.RightShift
            or Key.LWin or Key.RWin)
        {
            if (key is Key.LeftAlt or Key.RightAlt) e.Handled = true;
            UpdateSelection();
            return;
        }
        var (quick, plain) = Host.Settings.Shortcuts(keys);
        if (key is >= Key.D1 and <= Key.D9 && quick)
        {
            e.Handled = true;
            Deliver(plain && keys != Preferences.Modifier(Host.Settings.QuickPasteModifier),
                slotIndex: key - Key.D1, quickKeys: keys);
            return;
        }
        var typingQuery = searching && !browsingResults;
        e.Handled = true;
        if (key == Key.Escape)
        {
            if (FilterPicker.IsOpen) FilterPicker.IsOpen = false;
            else if (Selection.Multiple) { Selection.Single(Selection.Focus); UpdateSelection(true); }
            else if (searching) SwitchBoard(board);
            else Dismiss(animate: true);
        }
        else if (key == Key.F && keys == ModifierKeys.Control) BeginSearch();
        else if (key == Key.Tab && (keys & ModifierKeys.Control) != 0)
            StepBoard(keys.HasFlag(ModifierKeys.Shift) ? -1 : 1, true);
        else if (key is Key.OemOpenBrackets or Key.OemCloseBrackets && keys == ModifierKeys.Control)
            StepBoard(key == Key.OemOpenBrackets ? -1 : 1, false);
        else if (key == Key.A && keys == ModifierKeys.Control && !typingQuery)
        {
            if (ready) { Selection.All(cards); UpdateSelection(); }
        }
        else if (key == Key.C && keys == ModifierKeys.Control &&
                 (!typingQuery || Selection.Multiple && SearchBox.SelectionLength == 0))
            Deliver(copy: true);
        else if (key == Key.Back && typingQuery && SearchBox.Text.Length == 0 && filters.Tokens.Count > 0)
        { filters.Pop(); RenderTokens(); }
        else if (typingQuery && ShowingSuggestions && key is Key.Up or Key.Down)
        {
            highlighted = (highlighted + (key == Key.Down ? 1 : highlighted < 0 ? 0 : -1) + suggestions.Length) % suggestions.Length;
            HighlightSuggestion();
        }
        else if (typingQuery && ShowingSuggestions && (key == Key.Tab || key == Key.Enter && highlighted >= 0 && !IsPlain(keys)))
            ToggleFilter(suggestions[Math.Max(0, highlighted)], true);
        else if (key == Key.Enter) Deliver(IsPlain(keys));
        else if (key == Key.Space && (!typingQuery || keys == ModifierKeys.Control))
        {
            if (!e.IsRepeat) TogglePreview();
        }
        else if (key == Key.F2 && !Selection.Multiple && FocusedCard != null) RenameCard(FocusedCard);
        else if (key is Key.Delete or Key.Back && !typingQuery)
            RemoveSelected(false);
        else if (key is Key.Left or Key.Right && (!typingQuery || keys.HasFlag(ModifierKeys.Alt)))
            StepCard(key == Key.Left ? -1 : 1, keys.HasFlag(ModifierKeys.Shift));
        else if (key is Key.Up or Key.Down && searching) StepCard(key == Key.Up ? -1 : 1, false);
        else if (key is Key.Home or Key.End && !typingQuery && ready && cards.Count > 0)
        {
            Selection.Single(key == Key.Home ? cards[0].Id : cards[^1].Id);
            UpdateSelection(true);
        }
        else if (key == Key.Apps && FocusedCard is { } selected) CardMenu(Deck, selected);
        else
        {
            // Let WPF/IME process the original key in the field, preserving
            // keyboard layout, dead keys and the user's existing filters.
            if (browsingResults && keys is ModifierKeys.None or ModifierKeys.Shift &&
                key is >= Key.A and <= Key.Z or >= Key.D0 and <= Key.D9 or >= Key.NumPad0 and <= Key.Divide
                    or >= Key.Oem1 and <= Key.Oem102 or Key.DeadCharProcessed)
                BeginSearch();
            e.Handled = false;
        }
    }

    private bool IsPlain(ModifierKeys keys)
    {
        var plain = Preferences.Modifier(Host.Settings.PlainTextKey);
        return (keys & plain) == plain;
    }

    private void StepCard(int delta, bool extend)
    {
        if (!ready || cards.Count == 0) return;
        hover = null;
        var next = FocusedCard is { } current ? cards[Math.Clamp(cards.IndexOf(current) + delta, 0, cards.Count - 1)] :
            delta > 0 ? cards[0] : cards[^1];
        if (extend) Selection.Extend(next.Id, cards);
        else Selection.Single(next.Id);
        HideSearchOverlays();
        UpdateSelection(true);
    }
}
