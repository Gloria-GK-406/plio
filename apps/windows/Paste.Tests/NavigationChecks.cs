using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Input;

namespace Paste.Tests;

internal static partial class Program
{
    [DllImport("user32")] private static extern nint SendMessageW(nint hwnd, uint message, nint w, nint l);
    [DllImport("user32")] private static extern bool GetKeyboardState([Out] byte[] state);
    [DllImport("user32")] private static extern bool SetKeyboardState(byte[] state);

    // Modify only this isolated UI thread's key state, then route a WPF key
    // event to this specific window. Never inject keyboard events into Windows.
    private static void WithModifier(Window panel, Key modifier, Key main) =>
        WithKeys(panel, () => RaiseKey(panel, main), modifier);

    private static void WithKeys(Window panel, Action action, params Key[] modifiers)
    {
        PrivateDesktop.Verify(PrivateDesktop.Desktop, empty: false);
        var before = new byte[256];
        if (!GetKeyboardState(before)) throw new Exception("No isolated keyboard state");
        var pressed = before.ToArray();
        foreach (var key in modifiers)
        {
            pressed[KeyInterop.VirtualKeyFromKey(key)] = 0x80;
            pressed[key switch
            {
                Key.LeftCtrl or Key.RightCtrl => 0x11, Key.LeftAlt or Key.RightAlt => 0x12, _ => 0x10
            }] = 0x80;
        }
        if (!SetKeyboardState(pressed)) throw new Exception("Cannot change test thread key state");
        try
        {
            RaiseKey(panel, modifiers[^1]);
            action();
        }
        finally
        {
            SetKeyboardState(before);
            if (panel.IsVisible)
                panel.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(panel)!,
                    Environment.TickCount, modifiers[^1]) { RoutedEvent = Keyboard.PreviewKeyUpEvent });
        }
        Pump();
    }

    private static void BadgeChecks(HistoryWindow panel)
    {
        var views = panel.VisibleCards.OrderBy(v => panel.Deck.Items.IndexOf(v.Card)).ToArray();
        var image = views.Single(v => v.Card.Kind == "image");
        var file = views.Single(v => v.Card.Kind == "files");
        WithKeys(panel, () =>
        {
            Pump(190);
            Check(views.Select((view, index) => view.Slot.Opacity == 1 && view.ShortcutLabel.Text == (index + 1).ToString() &&
                view.PlainIcon.Visibility == Visibility.Collapsed && view.Slot.ActualWidth == 20).All(v => v),
                "Alt shows number-only round badges");
            Check(views[0].Slot.Background == Appearance.Resource("Ring") && views[1].Slot.Background == Appearance.Resource("SelectedTab"),
                "only selected card has the accent badge");
            Picture(panel, "alt");
        }, Key.LeftAlt);
        WithKeys(panel, () =>
        {
            Pump(180);
            Check(file.Caption.Text == "纯文本路径" && image.Slot.Opacity == 0 &&
                views.Where(v => v != image).All(v => v.PlainIcon.IsVisible && v.ShortcutLabel.Visibility == Visibility.Collapsed),
                "Shift shows text symbol and plain file path except on images");
            Picture(panel, "shift");
        }, Key.RightShift);
        WithKeys(panel, () =>
        {
            Pump(190);
            Check(views.Where(v => v != image).All(v => v.PlainIcon.IsVisible && v.ShortcutLabel.IsVisible &&
                v.Slot.ActualWidth is > 30 and < 44) && image.Slot.ActualWidth == 20 && !image.PlainIcon.IsVisible,
                "Alt+Shift merges badges and leaves image number-only");
            Picture(panel, "alt-shift");
        }, Key.RightAlt, Key.LeftShift);
        Pump(150);
        Check(views.All(v => v.Slot.Opacity == 0) && file.Caption.Text == "本地文件",
            "releasing modifiers fades the badge and restores the file summary");
        Console.WriteLine("PASS  Alt and Shift badges, image exclusion, merged hint and file summary");
    }

    private static void NavigationChecks(DesktopHost host)
    {
        var engine = host.Engine;
        var panel = host.Panel!;
        for (int i = 0; i < 85; i++) engine.Capture(Sample(engine, $"条目 {i:00}"));
        host.ShowPanel();
        Until(() => panel.FocusedCard?.PreviewText == "条目 84", "initial page");
        Check(panel.Deck.Items.Count == 40 && panel.VisibleCards.Count < 40, "virtualized first page");
        KeyPress(panel, Key.End);
        Until(() => panel.Deck.Items.Count >= 80, "load second page");
        Check(panel.FocusedCard?.PreviewText == "条目 45", "loading a page preserves focus");
        KeyPress(panel, Key.End);
        Until(() => panel.Deck.Items.Count >= 85, "load last page");
        var loaded = panel.Deck.Items.OfType<Card>().ToList();
        Check(loaded.Count == loaded.DistinctBy(c => c.Id).Count(), "cursor pages contain no repeated IDs");
        KeyPress(panel, Key.Home);
        WithModifier(panel, Key.LeftShift, Key.Right);
        Check(panel.Selection.Count == 2 && panel.FocusedCard?.PreviewText == "条目 83", "Shift range");
        var ordered = panel.Selection.Ids;
        ExternalCopy("range preserved");
        Until(() => panel.Deck.Items.OfType<Card>().First().PreviewText == "range preserved", "new head during range");
        Check(panel.Selection.Ids.SequenceEqual(ordered), "arrival keeps range selection order");
        KeyPress(panel, Key.Escape);
        Check(panel.IsVisible && panel.Selection.Count == 1, "escape collapses range");
        WithModifier(panel, Key.LeftCtrl, Key.A);
        Check(panel.Selection.Count == panel.Deck.Items.Count, "Ctrl+A selects loaded cards");
        KeyPress(panel, Key.Escape);
        var hwnd = Native.Handle(panel);
        SendMessageW(hwnd, 0x010D, 0, 0);
        KeyPress(panel, Key.Enter);
        Check(panel.IsVisible && !host.Delivery.Busy, "IME enter does not paste");
        SendMessageW(hwnd, 0x010E, 0, 0);
        panel.SearchBox.Text = "text";
        Until(() => panel.ShowingSuggestions, "type token matches English alias");
        KeyPress(panel, Key.Tab);
        panel.SearchBox.Text = "Test";
        Until(() => panel.ShowingSuggestions, "source token after type token");
        Check(panel.Candidates.Children[0] is FrameworkElement { Tag: FilterToken { Id: "test.exe" } },
              "direct application name precedes matches within a longer executable");
        KeyPress(panel, Key.Tab);
        panel.SearchBox.Text = "条目 80";
        Until(() => panel.Tokens.Children.Count == 2 && panel.Deck.Items.Count == 1 &&
              panel.FocusedCard?.PreviewText == "条目 80", "two tokens followed by immediate Chinese query");
        panel.SearchBox.Clear();
        KeyPress(panel, Key.Back);
        Check(panel.Tokens.Children.Count == 1, "Backspace pops one filter");
        KeyPress(panel, Key.Escape);
        Until(() => panel.Deck.Items.Count == 40 && panel.FocusedCard?.PreviewText == "range preserved",
              "Escape returns to the first page");
        string slot = panel.Deck.Items.OfType<Card>().ElementAt(8).PreviewText;
        WithModifier(panel, Key.LeftCtrl, Key.D9);
        Until(() => !panel.IsVisible, "Ctrl+9 delivers ninth card");
        AssertExternalPaste(slot);
        Console.WriteLine("PASS  WPF paging, multiple selection, IME boundaries, tokens and quick paste");
    }
}
