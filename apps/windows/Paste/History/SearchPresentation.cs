using System.Windows.Automation;
using System.Windows.Controls.Primitives;
using System.Windows.Documents;
using System.Windows.Interop;

namespace Paste;

internal partial class HistoryWindow
{
    private bool allApps;
    private readonly List<ToggleButton> filterOptions = [];
    internal bool ShowingSuggestions
    {
        get => Suggestions.Visibility == Visibility.Visible;
        private set => Suggestions.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ConfigureSearch()
    {
        SearchIcon.Content = Appearance.Glyph("search", 16, "Muted");
        SearchBox.GotKeyboardFocus += (_, _) => SetBrowsingResults(false);
        FilterButton.Content = Appearance.Glyph("filter", 16, "Muted");
        ReturnHistory.Content = Appearance.Glyph("history", 17);
        var clear = new Border { Width = 15, Height = 15, CornerRadius = new(8), Child = Appearance.Glyph("close", 12, "Surface") };
        clear.SetResourceReference(Border.BackgroundProperty, "Muted");
        ClearSearch.Content = clear;
        SearchRow.SizeChanged += (_, _) => ShortcutScroll.MaxWidth = Math.Clamp(SearchRow.ActualWidth - 264, 0, 180);
        SearchBorder.SizeChanged += (_, _) =>
        {
            // Keep at least 120 DIPs for the caret, composition and query after the buttons and chips.
            TokenScroll.MaxWidth = Math.Clamp(SearchBorder.ActualWidth - 220, 0, 300);
            PositionSuggestions();
        };
        Toolbar.SizeChanged += (_, _) => PositionSuggestions();
        FilterPicker.CustomPopupPlacementCallback = (popup, target, _) =>
        {
            // The callback uses device coordinates on scaled displays.
            var scale = target.Width / Math.Max(1, FilterButton.ActualWidth);
            var origin = FilterButton.TranslatePoint(new(), this).X * scale;
            var left = Math.Clamp(origin + (target.Width - popup.Width) / 2, 0, Math.Max(0, ActualWidth * scale - popup.Width));
            return [new CustomPopupPlacement(new Point(left - origin, -popup.Height - 5 * scale), PopupPrimaryAxis.Horizontal)];
        };
        FilterSurface.Loaded += (_, _) => PositionPointer();
        FilterPicker.Opened += (_, _) =>
        {
            if (PresentationSource.FromVisual(FilterSurface) is HwndSource popup)
                Native.SetWindowDisplayAffinity(popup.Handle, Host.Settings.ShowDuringScreenSharing ? 0u : 0x11);
            FilterButton.Content = Appearance.Glyph("filter", 16, "Primary");
            PositionPointer();
            Motion.From(FilterSurface, OpacityProperty, 0, 1, 130);
        };
        FilterPicker.Closed += (_, _) =>
        {
            FilterButton.Content = Appearance.Glyph("filter", 16, "Muted");
            FilterSections.Children.Clear();
            filterOptions.Clear();
        };
    }

    private void PositionPointer()
    {
        if (!FilterPicker.IsOpen || !FilterSurface.IsLoaded || FilterSurface.ActualWidth < 72) return;
        var center = FilterButton.PointToScreen(new(FilterButton.ActualWidth / 2, 0));
        var x = FilterSurface.PointFromScreen(center).X;
        FilterPointer.RenderTransform = new TranslateTransform(Math.Clamp(x, 36, FilterSurface.ActualWidth - 36)
            - FilterSurface.ActualWidth / 2, 0);
    }

    private void HideSearchOverlays()
    {
        ShowingSuggestions = false;
        FilterPicker.IsOpen = false;
    }

    private void UpdateClearButton() => ClearSearch.Visibility =
        SearchBox.Text.Length > 0 || filters.Tokens.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

    private void ClearSearchClick(object sender, RoutedEventArgs e)
    {
        filters.Clear();
        SetQueryEmpty();
        RenderTokens();
    }

    private void SetQueryEmpty()
    {
        suppressQuery = true;
        SearchBox.Clear();
        suppressQuery = false;
    }

    private void ToggleFilter(FilterToken token, bool fromSuggestion = false)
    {
        filters.Toggle(token);
        if (fromSuggestion) SetQueryEmpty();
        RenderTokens();
    }

    private void RenderTokens()
    {
        Tokens.Children.Clear();
        foreach (var token in filters.Tokens)
        {
            var chip = Appearance.Tool("", $"移除{token.Label}筛选 {token.Name}", () => ToggleFilter(token));
            var content = new StackPanel { Orientation = Orientation.Horizontal };
            content.Children.Add(FilterIcon(token, 13));
            content.Children.Add(new TextBlock
            {
                Text = token.Name, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center,
                MaxWidth = 138, Margin = new(4, 0, 4, 0)
            });
            content.Children.Add(Appearance.Glyph("close", 11, "Primary"));
            chip.Content = content;
            chip.Height = 22;
            chip.Margin = new(0, 0, 4, 0);
            chip.FontSize = 12;
            chip.Padding = new(7, 0, 6, 0);
            chip.SetResourceReference(BackgroundProperty, "PaleBlue");
            chip.SetResourceReference(ForegroundProperty, "Primary");
            Tokens.Children.Add(chip);
            if (token == filters.Tokens[^1]) EnterControl(chip, .94, 150);
        }
        TokenScroll.ScrollToRightEnd();
        if (FilterPicker.IsOpen) UpdateFilterChecks();
        UpdateClearButton();
        SelectTab(false);
        RestorePanelFocus();
        UpdateSuggestions();
        Refresh(reset: true);
    }

    private FrameworkElement FilterIcon(FilterToken token, int size)
    {
        if (token.Category == "board" && Boards.FirstOrDefault(b => b.Id == token.Id) is { } board)
            return Appearance.Dot(board.Color, 12);
        if (token.Category == "app")
        {
            var icon = new Border { Width = size, Height = size, Child = Appearance.Glyph("app", size, null) };
            LoadAppIcon(icon, token.Id);
            return icon;
        }
        var key = token.Id switch
        {
            "image" => "pic", "files" => "file", "link" => "link", "color" => "palette", _ => "doc"
        };
        return Appearance.Glyph(key, size, null);
    }

    private async void LoadAppIcon(Border icon, string id)
    {
        var bitmap = await Host.Images.LoadAsync(Host.Images.Icon(id));
        if (bitmap != null) icon.Child = new Image { Source = bitmap, Stretch = Stretch.Uniform };
    }

    private ToggleButton Option(FilterToken? token, string? term = null)
    {
        var name = token?.Name ?? "更多";
        bool suggestion = term != null;
        var button = new ToggleButton { Style = (Style)FindResource("SearchOption"), Tag = token, ToolTip = name };
        AutomationProperties.SetName(button, token == null ? "更多应用" : $"{token.Label} {name}");
        var row = new DockPanel();
        var icon = token == null ? Appearance.Glyph("expand", 14, null) : FilterIcon(token, suggestion ? 16 : 14);
        icon.Margin = new(0, 0, suggestion ? 9 : 6, 0);
        row.Children.Add(icon);
        var title = new TextBlock { TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        if (suggestion)
        {
            button.Height = 32;
            button.Background = Brushes.Transparent;
            button.Padding = new(9, 0, 9, 0);
            var start = token!.Match(term!) ?? -1;
            if (start >= 0)
            {
                title.Inlines.Add(new Run(name[..start]));
                title.Inlines.Add(new Run(name.Substring(start, term!.Length)) { FontWeight = FontWeights.SemiBold });
                title.Inlines.Add(new Run(name[(start + term.Length)..]));
            }
            else title.Text = name;
            button.Click += (_, _) => ToggleFilter(token, true);
        }
        else
        {
            title.Text = name;
            if (token != null)
            {
                filterOptions.Add(button);
                button.Click += (_, _) => ToggleFilter(token);
            }
            else button.Click += (_, _) => { allApps = true; BuildFilterPicker(); };
        }
        row.Children.Add(title);
        button.Content = row;
        return button;
    }

    private void FilterClick(object sender, RoutedEventArgs e)
    {
        if (FilterPicker.IsOpen) { FilterPicker.IsOpen = false; return; }
        ShowingSuggestions = false;
        allApps = false;
        FilterSurface.Width = Math.Clamp(ActualWidth - 28, 260, 440);
        var anchor = FilterButton.PointToScreen(new());
        var area = Forms.Screen.FromPoint(new((int)anchor.X, (int)anchor.Y)).WorkingArea;
        var room = (anchor.Y - area.Top) / VisualTreeHelper.GetDpi(FilterButton).DpiScaleY;
        // Leave space for the pointer, shadow, outer padding and button gap.
        FilterScroll.MaxHeight = Math.Clamp(room - 54, 80, 380);
        BuildFilterPicker();
        FilterScroll.ScrollToTop();
        FilterPicker.IsOpen = true;
    }

    private void BuildFilterPicker()
    {
        filterOptions.Clear();
        FilterSections.Children.Clear();
        void Section(IEnumerable<FilterToken> entries, bool more = false)
        {
            var items = entries.ToArray();
            if (items.Length == 0) return;
            var label = new TextBlock
            {
                Text = items[0].Label, FontSize = 12, FontWeight = FontWeights.SemiBold,
                Margin = new(1, FilterSections.Children.Count == 0 ? 0 : 18, 0, 8)
            };
            label.SetResourceReference(ForegroundProperty, "Muted");
            FilterSections.Children.Add(label);
            var grid = new UniformGrid { Columns = 3, Margin = new(-3, -4, -3, -4) };
            for (int i = 0; i < items.Length + (more ? 1 : 0); ++i)
            {
                var button = Option(items.ElementAtOrDefault(i));
                button.Margin = new(3, 4, 3, 4);
                grid.Children.Add(button);
            }
            FilterSections.Children.Add(grid);
        }
        Section(Filters.Kinds);
        var apps = Filters.Apps(sources).ToArray();
        bool showMore = !allApps && apps.Length > 8;
        Section(showMore ? apps.Take(8) : apps, showMore);
        Section(Filters.Groups(Boards));
        UpdateFilterChecks();
    }

    private void UpdateFilterChecks()
    {
        foreach (var button in filterOptions)
            button.IsChecked = filters.Contains((FilterToken)button.Tag);
    }

    private void PositionSuggestions()
    {
        if (!ShowingSuggestions || !IsLoaded) return;
        var left = SearchBorder.TranslatePoint(new(), PanelBody).X;
        Canvas.SetLeft(Suggestions, Math.Clamp(left, 14, Math.Max(14, PanelBody.ActualWidth - Suggestions.Width - 14)));
    }

    private void UpdateSuggestions()
    {
        if (!searching || browsingResults || !IsPresented || Editing || Draft != null || composing || menu?.IsOpen == true || ActivePreview != null || FilterPicker.IsOpen)
        {
            ShowingSuggestions = false;
            return;
        }
        var text = SearchBox.Text.Trim();
        var found = filters.Suggestions(text, Boards, sources);
        if (text != priorSuggestion || !found.SequenceEqual(suggestions))
        {
            highlighted = -1;
            priorSuggestion = text;
            suggestions = found;
            Candidates.Children.Clear();
            foreach (var token in found)
            {
                var button = Option(token, text);
                if (Candidates.Children.Count != 0) button.Margin = new(0, 2, 0, 0);
                Candidates.Children.Add(button);
            }
            SuggestionScroll.ScrollToTop();
            HighlightSuggestion();
        }
        if (found.Length == 0) { ShowingSuggestions = false; return; }
        Suggestions.Width = found.All(t => t.Category == "board")
            ? Math.Clamp(found.Max(t => t.Name.Length) * 13 + 64, 120, 268) : 268;
        ShowingSuggestions = true;
        PositionSuggestions();
    }

    private void HighlightSuggestion()
    {
        for (int i = 0; i < Candidates.Children.Count; ++i)
        {
            var button = (ToggleButton)Candidates.Children[i];
            button.IsChecked = i == highlighted;
            var title = (TextBlock)((DockPanel)button.Content).Children[1];
            foreach (var span in title.Inlines)
            {
                if (i == highlighted || title.Inlines.Count == 1 || span.FontWeight == FontWeights.SemiBold)
                    span.ClearValue(TextElement.ForegroundProperty);
                else span.SetResourceReference(TextElement.ForegroundProperty, "Muted");
            }
            if (i == highlighted) button.BringIntoView();
        }
    }
}
