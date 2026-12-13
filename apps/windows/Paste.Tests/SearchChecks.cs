using System.Collections.Specialized;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;

namespace Paste.Tests;

internal static partial class Program
{
    private static void Click(ButtonBase button)
        => button.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, button));

    private static void SearchOverflowChecks(DesktopHost host)
    {
        for (int i = 0; i < 12; i++)
            host.Engine.Capture(Sample(host.Engine, $"示例记录 {i}", $"source{i}.exe") with { SourceAppName = $"示例工具 {i}" });
        host.ShowPanel();
        var panel = host.Panel!;
        panel.Width = 660;
        Until(() => panel.FocusedCard != null && panel.Deck.Items.Count >= 12, "loaded history before compact search");
        Pump(390);
        Click((Button)panel.Tabs.Children[0]);
        panel.SearchBox.Text = "示例";
        panel.SearchBox.CaretIndex = 2;
        Until(() => panel.ShowingSuggestions && panel.Candidates.Children.Count == 8, "eight suggestion limit");
        Pump(200);
        KeyPress(panel, Key.Up);
        Until(() => panel.SuggestionScroll.VerticalOffset > 0, "keyboard wrap scrolls to eighth suggestion");
        Check(((ToggleButton)panel.Candidates.Children[^1]).IsChecked == true &&
            panel.Suggestions.ActualHeight <= 207, "highlighted row in capped popover");
        Click(panel.FilterButton);
        Until(() => panel.FilterPicker.IsOpen && panel.FilterSections.Children.Count == 6, "compact filter picker");
        var apps = (UniformGrid)panel.FilterSections.Children[3];
        Check(apps.Children.Count == 9 && ((ToggleButton)apps.Children[^1]).Tag == null, "eight apps followed by More");
        Click((ToggleButton)apps.Children[^1]);
        Pump(220);
        apps = (UniformGrid)panel.FilterSections.Children[3];
        Check(apps.Children.Count >= 12 && panel.FilterScroll.ScrollableHeight > 0,
            "expanded applications remain scrollable in a height-limited picker");
        var filterLeft = panel.FilterRoot.PointToScreen(new()).X;
        var panelLeft = panel.PointToScreen(new()).X;
        var right = panel.PointToScreen(new(panel.ActualWidth, 0)).X;
        Check(filterLeft >= panelLeft - 2 && panel.FilterRoot.PointToScreen(new(panel.FilterRoot.ActualWidth, 0)).X <= right + 2,
            "picker stays within compact panel width");
        foreach (var app in apps.Children.OfType<ToggleButton>().Take(4)) Click(app);
        Pump(250);
        KeyPress(panel, Key.Escape);
        Check(!panel.FilterPicker.IsOpen && panel.SearchBox.Text == "示例" && panel.Tokens.Children.Count == 4 &&
            panel.SearchBox.ActualWidth >= 119 && panel.TokenScroll.HorizontalOffset > 0,
            "scroll long chip list without squeezing the query");
        Picture(panel, "search-compact");
        panel.Dismiss();
        Console.WriteLine("PASS  narrow panel, eight suggestions, More applications and scrolling tokens");
    }

    private static void ReducedSearchChecks(HistoryWindow panel)
    {
        Click((Button)panel.Tabs.Children[0]);
        panel.SearchBox.Text = "记";
        panel.SearchBox.CaretIndex = 1;
        Until(() => panel.ShowingSuggestions && panel.Candidates.Children.Count > 0, "dark theme application suggestion");
        Pump(150);
        Check(panel.SearchGlass.Opacity == 1 && !panel.SearchGlass.HasAnimatedProperties &&
            panel.Suggestions.Opacity == 1 && !panel.Suggestions.HasAnimatedProperties,
            "reduced motion avoids scaling and fading the search UI");
        Picture(panel, "suggestions-dark");
        Click(panel.FilterButton);
        Until(() => panel.FilterPicker.IsOpen && panel.FilterSections.Children.Count == 6, "dark filter sections");
        var types = (UniformGrid)panel.FilterSections.Children[1];
        Click((ToggleButton)types.Children[0]);
        Pump(160);
        Check(!panel.ShowingSuggestions && panel.FilterPicker.IsOpen && panel.SearchBox.Text == "记" &&
            panel.FilterSurface.Opacity == 1 && !panel.FilterSurface.HasAnimatedProperties,
            "filter toggle keeps query with no animation or competing suggestion window");
        Picture(panel.FilterRoot, "filters-dark");
        KeyPress(panel, Key.Escape);
        Click(panel.ReturnHistory);
        Until(() => panel.TabScroll.IsVisible && panel.Deck.Items.Count == 6, "return after dark theme search");
        Pump(160);
        WithKeys(panel, () => Check(panel.VisibleCards.All(v => v.Slot.Opacity == 1 && !v.Slot.HasAnimatedProperties),
            "reduced motion badges show without animations"), Key.LeftAlt);
        Check(panel.VisibleCards.All(v => v.Slot.Opacity == 0), "reduced motion shortcut release");
    }

    private static void SearchChecks(HistoryWindow panel)
    {
        var image = panel.VisibleCards.Single(view => view.Card.Kind == "image");
        Until(() => image.Photo.Source != null && image.Photo.Opacity == 1, "loaded thumbnail before search");
        var bitmap = image.Photo.Source;
        var original = image.Card;
        int resets = 0, frames = 0;
        bool flashed = false;
        void Changed(object? sender, NotifyCollectionChangedEventArgs args)
        {
            if (args.Action == NotifyCollectionChangedAction.Reset) ++resets;
        }
        void Rendered(object? sender, EventArgs args)
        {
            frames++;
            if (image.Photo.Source != bitmap || image.Photo.Opacity < .999 || image.CardFace.Opacity < .999 ||
                panel.Page.Opacity < .999 || panel.PanelBody.Opacity < .999 || !image.IsLoaded) flashed = true;
        }
        var collection = (INotifyCollectionChanged)panel.Deck.Items;
        collection.CollectionChanged += Changed;
        CompositionTarget.Rendering += Rendered;
        try
        {
            for (int i = 0; i < 2; ++i)
            {
                Click((Button)panel.Tabs.Children[0]);
                Pump(220);
                Check(panel.SearchRow.Opacity == 1 && panel.ReturnHistory.TranslatePoint(new(), panel.PanelBody).X >
                    panel.SearchBorder.TranslatePoint(new(panel.SearchBorder.ActualWidth, 0), panel.PanelBody).X,
                    "history shortcut on right of search capsule");
                var caret = panel.SearchBox.GetRectFromCharacterIndex(0);
                Check(panel.SearchBox.CaretIndex == 0 && caret.X is >= 0 and < 3 &&
                    Math.Abs(caret.Y + caret.Height / 2 - panel.SearchBox.ActualHeight / 2) < 2,
                    "empty search caret starts at centered input origin");
                if (i == 0) { Click(panel.ReturnHistory); Pump(220); }
            }
        }
        finally
        {
            collection.CollectionChanged -= Changed;
            CompositionTarget.Rendering -= Rendered;
        }
        Check(frames > 0 && !flashed && resets == 0 && ReferenceEquals(image.Card, original),
              "opening and closing search keeps the same realized image and never clears the deck");
        Picture(panel, "search-empty");
        Click(panel.FilterButton);
        Until(() => panel.FilterPicker.IsOpen && panel.FilterSurface.IsLoaded && panel.FilterSections.Children.Count == 6,
            "type, application and group filter sections");
        Pump(220);
        Picture(panel.FilterRoot, "filters");
        Check(panel.FilterSections.Children.OfType<TextBlock>().Select(t => t.Text).SequenceEqual(["类型", "应用", "分组"]) &&
              panel.FilterSections.Children.OfType<UniformGrid>().All(g => g.Columns == 3), "three-column grouped picker");
        var types = (UniformGrid)panel.FilterSections.Children[1];
        Click((ToggleButton)types.Children[0]);
        Click((ToggleButton)types.Children[1]);
        Until(() => panel.Tokens.Children.Count == 2 && panel.Deck.Items.Count == 3, "combine image and text filters");
        Check(panel.FilterPicker.IsOpen && types.Children.OfType<ToggleButton>().Count(b => b.IsChecked == true) == 2,
            "choosing filters keeps picker open with synchronized checks");
        Pump(200);
        Picture(panel.FilterRoot, "filters-selected");
        KeyPress(panel, Key.Escape);
        Check(!panel.FilterPicker.IsOpen && panel.SearchRow.IsHitTestVisible && panel.Tokens.Children.Count == 2,
            "Escape closes only the filter picker");
        Click(panel.ClearSearch);
        Until(() => panel.Tokens.Children.Count == 0 && panel.Deck.Items.Count == 6, "clear filters without leaving search");
        panel.SearchBox.Text = "Q";
        panel.SearchBox.CaretIndex = panel.SearchBox.Text.Length;
        Until(() => panel.ShowingSuggestions, "application suggestion");
        Pump(220);
        var origin = panel.Suggestions.TranslatePoint(new(), panel.PanelBody);
        Check(origin.Y > panel.SearchBorder.TranslatePoint(new(0, panel.SearchBorder.ActualHeight), panel.PanelBody).Y &&
              Math.Abs(origin.X - panel.SearchBorder.TranslatePoint(new(), panel.PanelBody).X) < 2,
              "in-panel suggestions align below leading edge of capsule");
        Check(panel.Candidates.Children[0] is ToggleButton { Tag: FilterToken { Name: "QQ" } },
            "application name and icon shown without a category suffix");
        Picture(panel, "suggestions");
        KeyPress(panel, Key.Down);
        Check(((ToggleButton)panel.Candidates.Children[0]).IsChecked == true, "Down highlights a suggestion");
        Picture(panel, "suggestions-selected");
        Click((ToggleButton)panel.Candidates.Children[0]);
        Until(() => panel.SearchBox.Text.Length == 0 && panel.Tokens.Children.Count == 1 && !panel.ShowingSuggestions,
            "suggestion commits as a token and clears text");
        Click(panel.ReturnHistory);
        Until(() => panel.TabScroll.IsVisible && panel.Deck.Items.Count == 6 && panel.FocusedCard != null, "search returns to history");
        Pump(250);
        Click(panel.More);
        Until(() => panel.ActiveMenu?.IsOpen == true, "open more menu");
        var menu = panel.ActiveMenu!;
        Pump(250);
        Picture(menu, "more");
        var ui = (FontFamily)panel.FindResource("UI");
        Check(menu.FontFamily.Equals(ui) && menu.Items.OfType<MenuItem>().All(i => i.FontFamily.Equals(ui)),
            "More menu and shortcuts use text font instead of placement target's symbol font");
        menu.IsOpen = false;
        Pump(140);
        Console.WriteLine("PASS  stable search, caret, picker, inline suggestions, chips and Chinese menu typography");
    }
}
