namespace Paste;

internal partial class HistoryWindow
{
    // Losing activation alone (Win+Shift+S, Print Screen, Alt+Tab) must not
    // destroy the deck. Only watch mouse buttons while visible and inactive.
    private readonly DispatcherTimer outsideClicks = new(DispatcherPriority.Input)
    {
        Interval = TimeSpan.FromMilliseconds(25)
    };
    private bool outsidePressed;

    private void ConfigureOutsideClick()
    {
        outsideClicks.Tick += (_, _) => CheckOutsidePress();
        Deactivated += (_, _) =>
        {
            if (!IsPresented) return;
            heldOnOpen = ModifierKeys.None;
            UpdateSelection();
            outsidePressed = false;
            outsideClicks.Start();
            CheckOutsidePress();
        };
        Activated += (_, _) =>
        {
            outsideClicks.Stop();
            if (IsPresented) UpdateSelection();
        };
    }

    private void CheckOutsidePress()
    {
        if (!IsPresented || IsActive) { outsideClicks.Stop(); return; }
        var down = Native.Down(1) || Native.Down(2) || Native.Down(4);
        if (outsidePressed == down) return;
        outsidePressed = down;
        if (down) OutsidePress(WindowSurface.UnderPointer(), Native.GetForegroundWindow());
    }

    internal void OutsidePress(nint window, nint foreground)
    {
        if (!IsPresented || Draft != null || dragging || menu?.IsOpen == true || !WindowSurface.IsContent(window, foreground)) return;
        if (BatchOverlay.IsVisible) { CloseBatch(); return; }
        if (modal) return;
        Dismiss(animate: true);
    }
}
