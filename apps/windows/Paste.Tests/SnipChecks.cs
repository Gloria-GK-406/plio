using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Paste.Tests;

internal static partial class Program
{
    private const int RepeatSnip = 0x8003;
    private const string DocumentTitle = "Paste sample document", SelectorTitle = "Paste snip selector";

    // A real second process on our private station. It only renders its own
    // synthetic document and owns the resulting PNG on the test clipboard.
    private static int RunSnipFixture()
    {
        using var sender = new Hotkeys();
        var content = new Border
        {
            Background = new LinearGradientBrush(Color.FromRgb(65, 83, 182), Color.FromRgb(131, 100, 213), 28),
            Padding = new Thickness(44),
            Child = new StackPanel
            {
                VerticalAlignment = VerticalAlignment.Center,
                Children =
                {
                    new TextBlock { Text = "周五    15:00 – 16:00", Foreground = Brushes.White, FontSize = 24 },
                    new TextBlock { Text = "产品设计评审", Foreground = Brushes.White, FontSize = 48, FontWeight = FontWeights.Bold }
                }
            }
        };
        var document = new Window { Title = DocumentTitle, Content = content, Width = 500, Height = 300 };
        document.Closed += (_, _) => Dispatcher.CurrentDispatcher.BeginInvokeShutdown(DispatcherPriority.Background);
        document.Show();
        var selector = new Window
        {
            Title = SelectorTitle, WindowStyle = WindowStyle.None, Topmost = true, ShowInTaskbar = false,
            ResizeMode = ResizeMode.NoResize, Left = 0, Top = 0, Width = SystemParameters.PrimaryScreenWidth,
            Height = SystemParameters.PrimaryScreenHeight, Background = Brushes.Black, Opacity = .3
        };
        void SendImage()
        {
            var frame = new RenderTargetBitmap((int)content.ActualWidth, (int)content.ActualHeight, 96, 96, PixelFormats.Pbgra32);
            frame.Render(content);
            var formats = new Dictionary<uint, byte[]> { [ClipboardFormats.Png] = Images.Encode(frame, new PngBitmapEncoder()) };
            ClipboardFormats.Write(sender.Handle, Native.GetClipboardSequenceNumber(), formats);
        }
        selector.Closed += (_, _) => SendImage();
        HwndSource.FromHwnd(Native.Handle(document))!.AddHook((nint hwnd, int msg, nint w, nint l, ref bool handled) =>
        {
            if (msg == RepeatSnip)
            {
                SendImage();
                handled = true;
            }
            return 0;
        });
        selector.Show();
        Dispatcher.Run();
        return 0;
    }

    private static (nint Selector, nint Document) FindSnipWindows(PrivateDesktop.Child source)
    {
        nint selector = 0, document = 0;
        Until(() =>
        {
            EnumThreadWindows(source.ThreadId, (handle, _) =>
            {
                if ((Native.GetWindowLongPtrW(handle, -16) & 0x10000000) == 0) return true;
                var name = new StringBuilder(128);
                GetWindowTextW(handle, name, name.Capacity);
                if (name.ToString() == SelectorTitle) selector = handle;
                if (name.ToString() == DocumentTitle) document = handle;
                return true;
            }, 0);
            return selector != 0 && document != 0;
        }, "external selector and application windows", 10000);
        return (selector, document);
    }

    private static void SnipChecks(DesktopHost host)
    {
        host.ShowPanel();
        var panel = host.Panel!;
        panel.Width = 1446;
        Until(() => panel.FocusedCard != null && panel.VisibleCards.Count > 0, "open panel before clipping");
        Pump(520);
        var previous = panel.FocusedCard!.Id;
        using var source = PrivateDesktop.Start(Environment.ProcessPath!, "--snip-fixture", PrivateDesktop.Desktop);
        var (selector, document) = FindSnipWindows(source);
        // The private station has no hardware mouse. Route the same activation
        // message and both possible press targets to the mounted WPF panel.
        if (panel.IsActive) SendMessageW(Native.Handle(panel), 0x0006, 0, selector); // WA_INACTIVE
        Pump(280);
        Check(!panel.IsActive && panel.IsPresented && panel.FocusedCard?.Id == previous,
            "deactivation alone leaves the deck and selection intact");
        Check(!WindowSurface.IsContent(selector, selector) && !WindowSurface.IsContent(document, selector) &&
              WindowSurface.IsContent(document, document), "selector, transparent hit-through and regular application distinguished");
        panel.OutsidePress(selector, selector);
        panel.OutsidePress(document, selector);
        Pump(220);
        Check(panel.IsPresented, "press and drag on the snipping overlay keeps panel open");

        bool sheen = false, scale = false, shifted = false, hidden = false;
        CardView? Image() => panel.VisibleCards.FirstOrDefault(v => v.DataContext is Card
            { Kind: "image", SourceAppId: "paste.tests.exe" });
        void Observe(object? sender, EventArgs args)
        {
            hidden |= !panel.IsPresented || panel.PanelBody.Opacity < .999;
            if (Image() is not { } view) return;
            sheen |= view.Sheen.Opacity > 0;
            scale |= view.PulseScale.ScaleX < 1 && view.Displacement.Y > 0;
            shifted |= panel.VisibleCards.Any(v => v.DataContext is Card card && card.Id == previous && v.Displacement.X < 0);
        }
        CompositionTarget.Rendering += Observe;
        try
        {
            SendMessageW(selector, 0x0010, 0, 0); // WM_CLOSE commits this region to the isolated clipboard.
            Until(() => panel.FocusedCard is { Kind: "image", SourceAppId: "paste.tests.exe" } &&
                Image()?.Photo.Source != null, "external capture follows into the existing panel");
            Pump(640);
        }
        finally { CompositionTarget.Rendering -= Observe; }
        var image = Image()!;
        Check(!hidden && (!Appearance.Motion || sheen && scale && shifted), "screen clip scales, shines and shifts adjacent cards without exit");
        Check(image.Sheen.Opacity == 0 && image.Displacement.Y == 0 && image.PulseScale.ScaleX == 1 &&
              image.CardFace.Opacity == 1 && panel.Deck.Items.IndexOf(image.Card) == 0,
              "captured thumbnail and neighbours settle in history");
        Picture(panel, "screenshot-arrival");
        int notifications = 0;
        void Copied() => notifications++;
        host.HistoryChanged += Copied;
        try
        {
            var entryCount = host.Engine.Stats().ItemCount;
            var original = image.Card;
            var bitmap = image.Photo.Source;
            bool pulsed = false, faded = false;
            void Repeated(object? sender, EventArgs args)
            {
                if (Image() is not { } current) return;
                pulsed |= current.Sheen.Opacity > 0 && current.PulseScale.ScaleX < 1;
                faded |= current.Photo.Opacity < .999 || current.Photo.Source != bitmap;
            }
            CompositionTarget.Rendering += Repeated;
            try
            {
                SendMessageW(document, RepeatSnip, 0, 0);
                Until(() => notifications == 1 && Image()?.Card.UpdatedAt > original.UpdatedAt, "second region capture processed");
                Pump(580);
            }
            finally { CompositionTarget.Rendering -= Repeated; }
            Check(!faded && (pulsed || !Appearance.Motion) && host.Engine.Stats().ItemCount == entryCount &&
                  panel.FocusedCard?.Id == original.Id, "repeat screenshot pulses without fading or duplicating the bitmap");

            panel.SearchBox.Text = "演示";
            Until(() => panel.Deck.Items.Count == 1 && panel.FocusedCard?.Kind == "text", "filtered result during screenshot");
            var match = panel.FocusedCard!.Id;
            SendMessageW(document, RepeatSnip, 0, 0);
            Until(() => notifications == 2, "nonmatching screenshot received during search");
            Pump(240);
            Check(panel.IsPresented && panel.FocusedCard?.Id == match && panel.SearchBox.Text == "演示" &&
                panel.Deck.Items.Count == 1, "unmatched screenshot preserves search and selection");
            panel.OutsidePress(document, document);
            Until(() => !panel.IsVisible, "normal outside click dismisses after screenshot");
            SendMessageW(document, RepeatSnip, 0, 0);
            Until(() => notifications == 3, "image captured after dismissal");
            Pump(240);
            Check(!panel.IsVisible, "late clipboard notification never reopens the deck");
        }
        finally { host.HistoryChanged -= Copied; }
        SendMessageW(document, 0x0010, 0, 0);
        Until(() => source.HasExited, "fixture exits");
        Check(source.ExitCode == 0, "snip child completed");
        Console.WriteLine("PASS  activation loss, external clipping overlay, image arrival motion and normal outside dismissal");
    }
}
