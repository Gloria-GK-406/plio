using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace Paste.Tests;

internal static partial class Program
{
    private static void MousePress(UIElement source, MouseButton button = MouseButton.Left)
    {
        foreach (var routed in new[] { Mouse.PreviewMouseDownEvent, Mouse.PreviewMouseUpEvent })
            source.RaiseEvent(new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, button)
                { RoutedEvent = routed });
        Pump(45);
    }

    private static void SearchFocusChecks()
    {
        using var folder = new Scratch();
        var engine = new Engine(folder.Path);
        engine.Save(new { link_previews = false });
        using var host = new DesktopHost(engine);
        var second = engine.Capture(Sample(engine, "检索 目标")).Card!;
        var first = engine.Capture(Sample(engine, "检索 内容")).Card!;
        engine.Capture(Sample(engine, "无关文字"));
        var board = engine.CreateBoard("资料分组", "blue", [second.Id]);
        host.ShowPanel();
        var panel = host.Panel!;
        panel.Width = 900;
        Until(() => panel.VisibleCards.Count == 3, "search focus samples displayed");
        Pump(370);
        WithModifier(panel, Key.LeftCtrl, Key.F);
        panel.SearchBox.Text = "text";
        Until(() => panel.ShowingSuggestions, "type suggestion appeared");
        KeyPress(panel, Key.Tab);
        Until(() => panel.Tokens.Children.Count == 1 && panel.SearchBox.Text == "", "type filter applied");
        panel.SearchBox.Text = "检索";
        Until(() => panel.Deck.Items.Count == 2 && panel.FocusedCard?.Id == first.Id, "query selects first result");
        panel.SearchBox.SelectAll();
        bool SpaceHandled()
        {
            var input = new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(panel)!,
                Environment.TickCount, Key.Space) { RoutedEvent = Keyboard.PreviewKeyDownEvent };
            panel.RaiseEvent(input);
            Pump(80);
            return input.Handled;
        }
        Check(!SpaceHandled() && panel.SearchBox.IsKeyboardFocusWithin, "Space types inside the active nonempty query");
        MousePress(panel.VisibleCards.Single(c => c.Card.Id == second.Id).BodyText);
        Check(panel.FocusedCard?.Id == second.Id && panel.PanelBody.IsKeyboardFocused &&
              panel.SearchBox.SelectionLength == 0 && !panel.ShowingSuggestions &&
              panel.SearchGlass.BorderBrush == Brushes.Transparent, "manual card click switches input from query to strip");
        if (evidence != null) { Pump(200); Picture(panel, "search-browse"); }
        // Exercise the real HWND route. Raising PreviewKeyDown alone would
        // miss a WM_CHAR leaking through to the previously focused TextBox.
        var hwnd = Native.Handle(panel);
        Check(PostMessageW(hwnd, 0x100, 0x20, 1) &&
              PostMessageW(hwnd, 0x101, 0x20, unchecked((int)0xc0000001)), "post Space to the isolated panel");
        Until(() => panel.OwnedWindows.OfType<PreviewWindow>().Any(p => p.IsVisible), "Space on a clicked result opens preview");
        var preview = panel.OwnedWindows.OfType<PreviewWindow>().Single();
        Until(() => preview.Pane?.PreviewText?.Text == second.PreviewText, "preview belongs to clicked result");
        Check(SpaceHandled(), "second Space closes the preview");
        Until(() => !preview.IsVisible, "preview closed while search remains");
        Check(panel.SearchBox.Text == "检索" && panel.Tokens.Children.Count == 1 && panel.PanelBody.IsKeyboardFocused,
            "preview preserves tokens and does not steal search focus on close");
        KeyPress(panel, Key.Left);
        Check(panel.FocusedCard?.Id == first.Id, "Left navigates search results after a click");
        MousePress(panel.SearchBorder);
        Check(panel.SearchBox.IsKeyboardFocusWithin && !SpaceHandled() &&
            panel.SearchGlass.BorderBrush == Appearance.Resource("SearchRing"), "clicking the capsule restores text entry");
        WithModifier(panel, Key.LeftCtrl, Key.Space);
        Until(() => preview.IsVisible, "Ctrl+Space previews from the focused field");
        MousePress(panel.PanelBody);
        Until(() => !preview.IsVisible, "blank area closes preview");
        Check(panel.PanelBody.IsKeyboardFocused && panel.SearchBox.Text == "检索",
            "dismissing a preview outside the capsule leaves focus on the results");
        MousePress(panel.SearchBorder);
        MousePress(panel.PanelBody);
        Check(!panel.SearchBox.IsKeyboardFocusWithin && SpaceHandled(), "blank space leaves search and enables preview");
        KeyPress(panel, Key.Escape);
        Until(() => !preview.IsVisible, "Esc dismisses the preview only");
        MousePress(panel.SearchBorder);
        MousePress(panel.ResizeGrip);
        Check(panel.PanelBody.IsKeyboardFocused && panel.SearchBox.Text == "检索",
            "panel resize strip also leaves the query intact and unfocused");
        MousePress(panel.SearchBorder);
        var shortcut = (Button)panel.SearchBoards.Children[0];
        MousePress(shortcut);
        Click(shortcut);
        Until(() => panel.Deck.Items.Count == 1 && panel.FocusedCard?.Id == second.Id, "board shortcut narrows results");
        Check(panel.PanelBody.IsKeyboardFocused && panel.Tokens.Children.Count == 2 && SpaceHandled(),
            "a board shortcut outside the capsule does not refocus the query");
        KeyPress(panel, Key.Escape);
        Until(() => !preview.IsVisible, "board result preview closed");
        Click(shortcut);
        Until(() => panel.Deck.Items.Count == 2 && panel.Tokens.Children.Count == 1, "board shortcut removed");
        WithModifier(panel, Key.LeftCtrl, Key.F);
        Check(panel.SearchBox.IsKeyboardFocusWithin && panel.SearchBox.CaretIndex == 2 &&
              panel.SearchBox.SelectionLength == 0, "Ctrl+F resumes at the end without overwriting the query");
        Check(!SpaceHandled(), "Space in the focused field is text");
        panel.SearchBox.SelectedText = " ";
        MousePress(panel.PanelBody);
        KeyPress(panel, Key.A);
        Check(panel.SearchBox.Text == "检索 " && panel.SearchBox.CaretIndex == 3 &&
              panel.SearchBox.IsKeyboardFocusWithin, "printable keys resume typing without dropping the existing query");
        MousePress(panel.PanelBody);
        Check(PostMessageW(hwnd, 0x102, '文', 1), "send composed character to the results");
        Until(() => panel.SearchBox.IsKeyboardFocusWithin && panel.SearchBox.Text == "检索 文",
            "direct character input resumes the query and appends exactly once");
        panel.SearchBox.Text = "检索";
        Until(() => panel.PageLoad.IsCompletedSuccessfully && panel.Deck.Items.Count == 2, "search settled after typing");
        SendMessageW(Native.Handle(panel), 0x010D, 0, 0);
        Check(!SpaceHandled() && !preview.IsVisible, "IME candidate space is never a preview");
        SendMessageW(Native.Handle(panel), 0x010E, 0, 0);
        MousePress(panel.VisibleCards.Single(c => c.Card.Id == second.Id), MouseButton.Right);
        Until(() => panel.ActiveMenu?.IsOpen == true, "right click search result");
        var menu = panel.ActiveMenu!;
        Check(!menu.Items.OfType<MenuItem>().Any(i => i.Header as string == "删除") &&
            Command(menu, "彻底删除…") != null, "global search removal scope");
        MenuKey(Command(menu, "彻底删除…"), Key.Enter);
        Until(() => panel.BatchOverlay.IsVisible, "global permanent deletion always requires confirmation");
        KeyPress(panel, Key.Escape);
        Check(panel.PanelBody.IsKeyboardFocused && panel.FocusedCard?.Id == second.Id &&
              engine.Detail(second.Id).Text == second.PreviewText, "cancel preserves selected result and its contents");
        MousePress(panel.VisibleCards.Single(c => c.Card.Id == second.Id), MouseButton.Right);
        Until(() => panel.ActiveMenu?.IsOpen == true, "reopen context menu after cancellation");
        menu = panel.ActiveMenu!;
        MenuKey(Command(menu, "编辑"), Key.Enter);
        Until(() => panel.Draft?.TextField.IsReadOnly == false, "context menu opened edit on selected search result");
        var draft = panel.Draft!;
        Check(StyledText.Read(draft.TextField.Document).Text == second.PreviewText, "context edit target");
        draft.TextField.SelectAll();
        draft.TextField.Selection.Text = "已改为别的文字";
        WithModifier(draft, Key.LeftCtrl, Key.S);
        Until(() => panel.Draft == null && panel.Deck.Items.Count == 1, "updated result drops out of query");
        Check(panel.SearchBox.Text == "检索" && panel.FocusedCard == null && panel.SearchBox.IsKeyboardFocusWithin,
            "edited search miss leaves query intact, with no accidental paste target");
        KeyPress(panel, Key.Down);
        Check(panel.FocusedCard?.Id == first.Id, "keyboard can explicitly reselect the next result");
        panel.SearchBox.Text = "Test";
        Until(() => panel.ShowingSuggestions, "text filter suggestions before leaving input");
        MousePress(panel.PanelBody);
        panel.Refresh();
        Until(() => panel.PageLoad.IsCompletedSuccessfully, "metadata refresh after leaving input");
        Check(!panel.ShowingSuggestions && panel.PanelBody.IsKeyboardFocused, "refresh cannot reopen suggestions after focus leaves");
        KeyPress(panel, Key.Escape);
        Until(() => panel.TabScroll.IsVisible && panel.Deck.Items.Count == 3, "exit search");
        Check(panel.SearchBox.IsKeyboardFocusWithin, "ordinary browsing still supports type-to-search");
        Until(() => panel.VisibleCards.Any(c => c.Card.Id == second.Id), "pinned card back in history");
        MousePress(panel.VisibleCards.Single(c => c.Card.Id == second.Id), MouseButton.Right);
        Until(() => panel.ActiveMenu?.IsOpen == true, "open history menu for pinned card");
        menu = panel.ActiveMenu!;
        Picture(menu, "history-delete");
        MenuKey(Command(menu, "删除"), Key.Enter);
        Until(() => panel.Deck.Items.Count == 2, "delete removes the history entry");
        var pinned = engine.Query(new(board.Id)).Items.Single();
        Check(pinned.Id == second.Id && !pinned.InHistory && engine.Detail(pinned.Id).Text == "已改为别的文字",
            "history delete keeps the pinned card and its edited contents");
        panel.Dismiss();
        panel.Close();
        Console.WriteLine("PASS  search field and selected-card keyboard routing, Space, IME and filtered edit focus");
    }
}
