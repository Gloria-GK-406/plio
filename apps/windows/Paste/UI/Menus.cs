using System.Windows.Controls.Primitives;
using System.Windows.Interop;

namespace Paste;

internal static class Menus
{
    public static MenuItem Recording(DesktopHost host)
    {
        if (host.State.Paused) return Appearance.ActionItem("恢复记录", () => host.Pause(null));
        var pause = new MenuItem { Header = "暂停记录" };
        pause.Items.Add(Appearance.ActionItem("15 分钟", () => host.Pause(15)));
        pause.Items.Add(Appearance.ActionItem("1 小时", () => host.Pause(60)));
        pause.Items.Add(Appearance.ActionItem("直到手动恢复", () => host.Pause(0)));
        return pause;
    }

    public static void Open(ContextMenu menu, bool share)
    {
        void Protect(Visual view)
        {
            if (PresentationSource.FromVisual(view) is HwndSource source)
                Native.SetWindowDisplayAffinity(source.Handle, share ? 0u : 0x11);
        }
        menu.Style = (Style)Application.Current.FindResource("PasteMenu");
        menu.Opened += (_, _) => Protect(menu);
        // Passive Stack windows can show a menu without entering WPF's keyboard
        // menu mode. Explicitly dismiss leaf commands in that case too.
        menu.AddHandler(MenuItem.ClickEvent, new RoutedEventHandler((_, e) =>
        {
            if (menu.IsOpen && e.OriginalSource is MenuItem { HasItems: false, StaysOpenOnClick: false })
                menu.IsOpen = false;
        }), handledEventsToo: true);
        // SubmenuOpened fires before the Popup has a native window or a final
        // screen position. Wait for Popup.Opened, including on subsequent opens.
        void OnPopupOpened(object? sender, EventArgs args)
        {
            if (sender is not Popup { Child: { } child, PlacementTarget: MenuItem parent }) return;
            Protect(child);
            if (parent.IsVisible && child.IsVisible && parent.Template.FindName("Arrow", parent) is FrameworkElement arrow)
                arrow.RenderTransform = child.PointToScreen(new()).X < parent.PointToScreen(new()).X
                    ? new ScaleTransform(-1, 1) : Transform.Identity;
            if (SystemParameters.MenuAnimation)
                Motion.From(child, UIElement.OpacityProperty, 0, 1, 90);
        }
        menu.AddHandler(MenuItem.SubmenuOpenedEvent, new RoutedEventHandler((_, e) =>
        {
            if (e.OriginalSource is MenuItem parent && parent.Template.FindName("PART_Popup", parent) is Popup popup)
            {
                popup.Opened -= OnPopupOpened;
                popup.Opened += OnPopupOpened;
            }
        }));
        menu.IsOpen = true;
    }
}
