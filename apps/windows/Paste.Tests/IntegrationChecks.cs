using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Paste.Tests;

internal static partial class Program
{
    private static void ExternalCopy(string text)
    {
        using var source = PrivateDesktop.Start(Environment.ProcessPath!, "--write-sample", PrivateDesktop.Desktop, text);
        Until(() => source.HasExited, "copy source exit", 10000);
        Check(source.ExitCode == 0, "copy source succeeded");
    }

    private static void CaptureChecks(DesktopHost host)
    {
        var engine = host.Engine;
        var count = engine.Stats().ItemCount;
        host.ToggleStack();
        Check(host.Stack.Ready == 0, "does not collect previous clipboard");
        ExternalCopy("Stack sample A");
        Until(() => host.Stack.Ready == 1, "external capture");
        var original = host.Stack.Entries[0].Card!;
        Check(original.SourceAppId == "paste.tests.exe", "actual clipboard owner");
        ExternalCopy("Stack sample B");
        ExternalCopy("Stack sample A");
        Until(() => host.Stack.Ready == 3, "capture duplicate copies");
        Check(host.Stack.Entries[2].Card?.Id == original.Id && engine.Stats().ItemCount == count + 2, "capture dedup");
        host.SendStack(false, true);
        Until(() => host.Stack.Advance, "manual Stack copy");
        AssertExternalPaste("Stack sample A");
        Pump();
        Check(host.Stack.Entries.Count == 3 && engine.Stats().ItemCount == count + 2, "self-write not collected");
        host.Stack.Confirm();
        host.SendStack(true, true);
        Until(() => host.Stack.Advance, "manual Stack batch");
        AssertExternalPaste("Stack sample B\r\nStack sample A");
        host.Stack.Confirm();
        Check(host.Stack.Phase == StackPhase.Completed, "manual completion");
        host.Stack.Restore();
        ExternalCopy("PRIVATE");
        Until(() => host.Stack.Phase == StackPhase.Paused, "privacy pauses collecting queue");
        Check(engine.Stats().ItemCount == count + 2, "privacy opt-out enforced");
        host.Stack.End();
        host.Pause(0);
        Until(() => host.State.Paused, "pause persisted");
        ExternalCopy("not recorded");
        host.Pause(null);
        Until(() => !host.State.Paused, "resume");
        Check(engine.Stats().ItemCount == count + 2, "resume ignores paused clipboard");
        host.ShowPanel();
        var panel = host.Panel!;
        Until(() => panel.Deck.Items.Count > 0, "open populated history");
        ArrivalChecks(host);
        int notifications = 0;
        host.HistoryChanged += () => notifications++;
        void CheckArrival(string expected)
        {
            try { Until(() => panel.FocusedCard?.PreviewText == expected, "follow copy " + expected); }
            catch
            {
                var fromEngine = engine.Query(new()).Items.FirstOrDefault();
                var first = panel.Deck.Items.OfType<Card>().FirstOrDefault();
                Console.Error.WriteLine($"Notifications {notifications}, paused {host.State.Paused}, visible {panel.IsVisible}, " +
                    $"engine {fromEngine?.PreviewText}, first {first?.PreviewText}, focus {panel.FocusedCard?.PreviewText}, " +
                    $"selected {panel.Selection.Count}, version {Native.GetClipboardSequenceNumber()}, query '{panel.SearchBox.Text}'");
                throw;
            }
        }
        ExternalCopy("arriving");
        CheckArrival("arriving");
        KeyPress(panel, Key.Space);
        Check(Application.Current.Windows.OfType<PreviewWindow>().Any(p => p.IsVisible), "preview open for arrival");
        ExternalCopy("deferred");
        Until(() => engine.Query(new()).Items.FirstOrDefault()?.PreviewText == "deferred", "arrival stored during preview");
        Check(panel.FocusedCard?.PreviewText == "arriving", "preview defers selection");
        KeyPress(panel, Key.Escape);
        Until(() => panel.IsVisible && !Application.Current.Windows.OfType<PreviewWindow>().Any(p => p.IsVisible), "returned from preview");
        CheckArrival("deferred");
        var save = host.SaveAsync(new { paste_mode = "copy_to_clipboard" });
        Until(() => save.IsCompletedSuccessfully, "copy-only preference");
        KeyPress(panel, Key.Enter);
        Until(() => !panel.IsVisible, "copy dismisses panel");
        AssertExternalPaste("deferred");
        Console.WriteLine("PASS  external clipboard updates, source attribution, pause and manual delivery");
    }

    private static void AssertExternalPaste(string expected)
    {
        using var target = PrivateDesktop.Start(Environment.ProcessPath!, "--verify-sample", PrivateDesktop.Desktop, expected);
        Until(() => target.HasExited, "paste target exit", 10000);
        Check(target.ExitCode == 0, "separate editor pasted self-marked " + expected);
    }

    private static void DeliveryChecks(DesktopHost host, Card document, string file)
    {
        var version = Native.GetClipboardSequenceNumber();
        var cancelled = host.Delivery.SendAsync([document.Id], false, true, default, () => false, () => { });
        Until(() => cancelled.IsCompleted, "cancelled paste finishes");
        Check(cancelled.IsCanceled && Native.GetClipboardSequenceNumber() == version, "stale operation never writes");

        var automatic = host.SaveAsync(new { paste_mode = "paste_to_active_app" });
        Until(() => automatic.IsCompletedSuccessfully, "restore automatic mode");
        host.AddToStack([document]);
        File.Move(file, file + ".tmp");
        host.SendStack(false);
        Until(() => host.Stack.Retry != null, "missing file retry offered");
        Check(host.Stack.Ready == 1 && host.Stack.Notice?.Contains("找不到文件") == true &&
              Native.GetClipboardSequenceNumber() == version, "missing file preserves clipboard and queue");
        File.Move(file + ".tmp", file);
        host.SendStack(false, manual: true, retry: true);
        Until(() => host.Stack.Advance, "file retry waits for confirmation");
        using var target = PrivateDesktop.Start(Environment.ProcessPath!, "--verify-drop", PrivateDesktop.Desktop, file);
        Until(() => target.HasExited, "external drop target exit", 10000);
        Check(target.ExitCode == 0, "external file recipient sees original file reference");
        host.Stack.Confirm();
        Check(host.Stack.Phase == StackPhase.Completed, "file retry dequeued once");
        host.Stack.End();

        // An invalid destination must fall back to the clipboard without any
        // injected input. Use no active window on the isolated desktop.
        var fallback = host.Delivery.SendAsync([document.Id], true, false, default, () => true, () => { });
        Until(() => fallback.IsCompleted, "unknown paste target finishes");
        Check(fallback.Result == DeliveryResult.Manual, "unknown destination uses manual delivery");
        AssertExternalPaste(file);
        var manual = host.SaveAsync(new { paste_mode = "copy_to_clipboard" });
        Until(() => manual.IsCompletedSuccessfully, "restore copy-only setting");
        host.ShowPanel();
        var panel = host.Panel!;
        panel.SearchBox.Text = "文件";
        Until(() => panel.ShowingSuggestions, "file type suggestion");
        KeyPress(panel, Key.Tab);
        Until(() => panel.FocusedCard?.Id == document.Id && panel.Deck.Items.Count == 1, "file-only search before quick paste");
        WithKeys(panel, () => RaiseKey(panel, Key.D1), Key.LeftAlt, Key.LeftShift);
        Until(() => !panel.IsVisible && !host.Delivery.Busy, "Alt+Shift+1 delivers first file as text");
        AssertExternalPaste(file);
        Console.WriteLine("PASS  cancellation, missing files, external HDROP, focus fallback and Alt+Shift delivery");
    }

    private static void PlainPasteChecks(DesktopHost host)
    {
        PasteShortcutChecks();
        ClipboardBitmapChecks();
        var engine = host.Engine;
        var copy = host.SaveAsync(new { paste_mode = "copy_to_clipboard", plain_text_key = "shift" });
        Until(() => copy.IsCompletedSuccessfully, "use isolated clipboard for gestures");
        const string body = "仅文本目标 📋";
        const string other = "另一个选择";
        var image = engine.Capture(Sample(engine, "") with { Data = LargePreviewImage(3840, 2160) }).Card!;
        var card = engine.Capture(Sample(engine, body) with
        {
            RichFormat = "html", Data = Encoding.UTF8.GetBytes($"<b>{body}</b>\0")
        }).Card!;
        // A range paste would try to resolve this missing file and fail.
        engine.Capture(Sample(engine, "") with { Files = [Path.Combine(engine.DirectoryPath, "missing.txt")] });
        var anchor = engine.Capture(Sample(engine, other)).Card!;

        HistoryWindow Open()
        {
            host.ShowPanel();
            var window = host.Panel!;
            Until(() => window.FocusedCard?.Id == anchor.Id && window.VisibleCards.Any(v => v.Card.Id == card.Id),
                "target and anchor ready");
            return window;
        }

        void Received(string expected, bool rich = false)
        {
            Until(() => !host.Panel!.IsVisible && !host.Delivery.Busy, "gesture finishes");
            Check(Clipboard.ContainsData(DataFormats.Html) == rich, "requested HTML format");
            AssertExternalPaste(expected);
        }

        var panel = Open();
        WithKeys(panel, () =>
        {
            var view = panel.VisibleCards.Single(v => v.Card.Id == card.Id);
            for (int count = 1; count <= 2; count++)
            {
                foreach (var routed in new[] { Mouse.PreviewMouseDownEvent, Mouse.PreviewMouseUpEvent })
                {
                    var e = new MouseButtonEventArgs(Mouse.PrimaryDevice, Environment.TickCount, MouseButton.Left)
                        { RoutedEvent = routed };
                    // WPF's mouse device normally fills this read-only event property.
                    typeof(MouseButtonEventArgs).GetProperty(nameof(e.ClickCount))!.SetValue(e, count);
                    view.RaiseEvent(e);
                }
                Check(count == 1 ? panel.Selection.Count == 3 : panel.Selection.Ids.SequenceEqual([card.Id]),
                    "Shift click extends the range, double-click targets just one card");
            }
        }, Key.LeftShift);
        Received(body);

        Open().Selection.Single(card.Id);
        WithModifier(panel, Key.RightShift, Key.Enter);
        Received(body);
        Open().Selection.Toggle(card.Id);
        WithModifier(panel, Key.LeftShift, Key.Enter);
        Received(other + "\r\n" + body);
        Open().Selection.Single(card.Id);
        KeyPress(panel, Key.Enter);
        Received(body, rich: true);
        var alwaysPlain = host.SaveAsync(new { always_paste_plain_text = true });
        Until(() => alwaysPlain.IsCompletedSuccessfully, "enable always paste plain");
        Open().Selection.Single(card.Id);
        KeyPress(panel, Key.Enter);
        Received(body);
        var restore = host.SaveAsync(new { always_paste_plain_text = false });
        Until(() => restore.IsCompletedSuccessfully, "restore default formatting");
        var slot = Open().Deck.Items.OfType<Card>().ToList().FindIndex(c => c.Id == image.Id);
        Check(slot is > 0 and < 9, "older image in quick paste range");
        WithModifier(panel, Key.LeftAlt, Key.D1 + slot);
        Until(() => !panel.IsVisible && !host.Delivery.Busy, "Alt+digit copies the chosen historical image");
        var receive = ImageRecipientChecks();
        Until(() => receive.IsCompleted, "private editor receives image", 15000);
        receive.GetAwaiter().GetResult();
        Open();
        const string arrival = "最新顺序中的第一张卡片";
        WithKeys(panel, () =>
        {
            panel.Refresh();
            RaiseKey(panel, Key.D1);
            var first = engine.Capture(Sample(engine, arrival)).Card!;
            panel.Refresh(arrival: first.Id);
            panel.Refresh();
        }, Key.LeftAlt);
        Received(other); // Resolve the visible slot before a concurrent insertion changes the order.
        Console.WriteLine("PASS  Shift+double-click, Shift+Enter, multi-select and formatted Enter in a separate editor");
    }

    private static void ClearChecks(DesktopHost host)
    {
        var engine = host.Engine;
        var cards = engine.Query(new()).Items;
        host.AddToStack(cards[..2]);
        host.Stack.Remove(host.Stack.Entries[0].Token);
        var original = host.State.ClearGeneration;
        var countBefore = engine.Stats().ItemCount;
        var pinned = engine.Boards().Select(board => (board.Id, board.ItemCount)).ToArray();
        bool guarded = false;
        var cancel = host.ClearAsync(message =>
        {
            host.ShowPanel();
            host.ToggleStack();
            guarded = message.Contains("Plio Stack") && host.Clearing && host.Stack.Running &&
                host.Panel?.IsVisible != true && !host.AutomaticStack;
            return false;
        });
        Check(cancel.IsCompletedSuccessfully && guarded && host.Stack.CanUndo && !host.Clearing &&
            engine.Stats().ItemCount == countBefore && host.State.ClearGeneration == original, "cancel clear retains all state");
        var clear = host.ClearAsync(_ => true);
        Until(() => clear.IsCompletedSuccessfully, "clear history finishes");
        Check(host.Stack.Phase == StackPhase.Closed && !host.Stack.CanUndo && host.State.ClearGeneration > original,
            "confirmed clear revokes queue and undo");
        Check(engine.Query(new()).Items.Length == 0 &&
              engine.Boards().Select(board => (board.Id, board.ItemCount)).SequenceEqual(pinned), "clear keeps all groups");
        ExternalCopy("after clear");
        Until(() => engine.Query(new()).Items.SingleOrDefault()?.PreviewText == "after clear", "capture resumes after clear");
        Console.WriteLine("PASS  clear cancellation, re-entry guard, pin retention and fresh capture");
    }

    private static byte[] OcrImage()
    {
        var visual = new DrawingVisual();
        using (var draw = visual.RenderOpen())
        {
            draw.DrawRectangle(Brushes.White, null, new Rect(0, 0, 1200, 320));
            var words = new FormattedText("JUNIPER 7916", CultureInfo.GetCultureInfo("en-US"), FlowDirection.LeftToRight,
                new Typeface("Segoe UI"), 92, Brushes.Black, 1);
            var chinese = new FormattedText("审批记录 预算", CultureInfo.GetCultureInfo("zh-CN"), FlowDirection.LeftToRight,
                new Typeface("Microsoft YaHei UI"), 84, Brushes.Black, 1);
            draw.DrawText(words, new Point(60, 30));
            draw.DrawText(chinese, new Point(60, 160));
        }
        var bitmap = new RenderTargetBitmap(1200, 320, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(visual);
        return Images.Encode(bitmap, new PngBitmapEncoder());
    }

    private static void OcrChecks(DesktopHost host)
    {
        var engine = host.Engine;
        var langs = ImageTextWorker.Recognizers().Select(l => l.RecognizerLanguage.LanguageTag).ToArray();
        if (langs.Length == 0) { Console.WriteLine("SKIP  local OCR (no recognizer installed)"); return; }
        Console.WriteLine("OCR   " + string.Join(", ", langs));
        var card = engine.Capture(Sample(engine, "") with { Data = OcrImage() }).Card!;
        Check(engine.NextOcr() == null, "OCR off by default");
        var on = host.SaveAsync(new { image_text_search = true });
        Until(() => on.IsCompletedSuccessfully, "enable OCR");
        var english = new SearchFilter(null, true, "JUNIPER", ["image"], ["test.exe"]);
        var chinese = new SearchFilter(null, true, "审批", ["image"]);
        if (langs.Any(lang => lang.StartsWith("en")))
            Until(() => engine.Query(english).Items.Any(c => c.Id == card.Id), "English OCR match", 25000);
        if (langs.Any(lang => lang.StartsWith("zh")))
            Until(() => engine.Query(chinese).Items.Any(c => c.Id == card.Id), "Chinese OCR match", 25000);
        var off = host.SaveAsync(new { image_text_search = false });
        Until(() => off.IsCompletedSuccessfully, "disable OCR");
        Check(engine.Query(english).Items.Length == 0 && engine.Query(chinese).Items.Length == 0 &&
              File.Exists(engine.Detail(card.Id).Path), "turn off drops only index");
        Console.WriteLine("PASS  Windows OCR and search index removal");
    }

    private delegate bool Visit(nint handle, nint data);
    [DllImport("user32")] private static extern bool EnumThreadWindows(uint tid, Visit callback, nint data);
    [DllImport("user32", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextW(nint window, StringBuilder name, int length);

    private static string[] WindowsOf(PrivateDesktop.Child process)
    {
        if (process.HasExited) throw new InvalidOperationException($"Packaged app exited with {process.ExitCode:X8}");
        var windows = new List<string>();
        // The non-interactive desktop is itself hidden, so IsWindowVisible
        // reports false even for a WPF window with IsVisible == true. Check
        // WS_VISIBLE on the application's own HWND instead of its ancestors.
        EnumThreadWindows(process.ThreadId, (handle, _) =>
        {
            var name = new StringBuilder(256);
            if (GetWindowTextW(handle, name, name.Capacity) > 0)
                windows.Add(((Native.GetWindowLongPtrW(handle, -16) & 0x10000000) != 0 ? "" : "hidden ") + name);
            return true;
        }, 0);
        return [.. windows];
    }

    [DllImport("user32")] private static extern bool PostMessageW(nint hwnd, uint message, nint w, nint l);

    private static void BundlePreview(PrivateDesktop.Child app, PreviewSite site, string data)
    {
        if (!WebViewAvailable("packaged preview")) return;
        nint panel = 0;
        EnumThreadWindows(app.ThreadId, (window, _) =>
        {
            var title = new StringBuilder(100);
            GetWindowTextW(window, title, title.Capacity);
            if (title.ToString() == "Plio · 剪贴板历史") panel = window;
            return panel == 0;
        }, 0);
        Check(panel != 0, "packaged history belongs to the test child");
        Pump(600);
        void KeyPair(int vk)
        {
            Check(PostMessageW(panel, 0x100, vk, 1) && PostMessageW(panel, 0x101, vk, unchecked((int)0xc0000001)),
                "deliver key pair to test package");
        }
        KeyPair(0x20);
        Until(() => WindowsOf(app).Contains("链接"), "packaged link bubble visible");
        try
        {
            Until(() => site.Requested.Task.IsCompleted || app.HasExited,
                "packaged WebView2 loads redirected page", PreviewSite.TimeoutMs);
        }
        catch (InvalidOperationException)
        {
            Console.WriteLine($"WEB   packaged browser profile created={Directory.Exists(Path.Combine(data, "WebPreview"))}");
            throw;
        }
        Check(!app.HasExited && site.Requested.Task.IsCompletedSuccessfully,
            "packaged app remains running and requests the redirected page resource");
        site.Finish.TrySetResult();
        Pump(250);
        KeyPair(0x1b);
        Until(() => !WindowsOf(app).Contains("链接"), "packaged preview dismissed");
        Console.WriteLine("PASS  Space previews a link in the packaged app");
    }

    private enum BundleMode { Full, ClipboardOnly, PreviewOnly }

    private static void BundleChecks(string executable, BundleMode mode)
    {
        using var dir = new Scratch();
        var isolatedExe = Path.Combine(Directory.CreateDirectory(Path.Combine(dir.Path, "独立程序 x64")).FullName, "Plio.exe");
        File.Copy(executable, isolatedExe);
        var data = Path.Combine(dir.Path, "本地数据 Profile");
        var database = Path.Combine(data, "paste.sqlite3");
        // This smoke test verifies navigation, not the WPF animation clock on a hidden desktop.
        Directory.CreateDirectory(data);
        var save = new WindowPreferences(Animations: false).SaveAsync(data);
        Until(() => save.IsCompleted, "packaged preview preferences ready");
        save.GetAwaiter().GetResult();
        PrivateDesktop.Child Launch(string option)
        {
            var variables = new[] { "PATH", "DOTNET_ROOT", "DOTNET_ROOT_X64" }.ToDictionary(key => key, Environment.GetEnvironmentVariable);
            try
            {
                // No SDK, Cargo, or MinGW directories in the packaged process's search path.
                Environment.SetEnvironmentVariable("PATH", Environment.SystemDirectory);
                Environment.SetEnvironmentVariable("DOTNET_ROOT", null);
                Environment.SetEnvironmentVariable("DOTNET_ROOT_X64", null);
                if (mode == BundleMode.PreviewOnly) return PrivateDesktop.StartHostedPreview(isolatedExe, data);
                return PrivateDesktop.Start(isolatedExe, option, "--data-dir", data);
            }
            finally
            {
                foreach (var (key, value) in variables) Environment.SetEnvironmentVariable(key, value);
            }
        }
        using var site = new PreviewSite();
        if (mode == BundleMode.PreviewOnly)
        {
            using var seed = new Engine(data);
            Check(seed.Capture(Sample(seed, site.Url)).Card?.Kind == "link", "seed packaged preview link");
            var state = seed.Pause(long.MaxValue);
            Check(state.Paused && state.Settings.LinkPreviews, "pause collection before launching preview");
        }
        using var process = Launch(mode == BundleMode.PreviewOnly ? "--show" : "--background");
        try
        {
            if (mode == BundleMode.PreviewOnly)
            {
                Until(() => WindowsOf(process).Contains("Plio · 剪贴板历史"), "packaged preview history", 25000);
                BundlePreview(process, site, data);
                return;
            }
            using var sender = new Hotkeys();
            Until(() => process.HasExited || File.Exists(database) && new FileInfo(database).Length > 0,
                "packaged app opens the database", 25000);
            Check(!process.HasExited, "packaged process started");
            using var engine = new Engine(data);
            Until(() => engine.State().Settings.IgnoredAppsInitialized, "packaged preferences ready", 10000);
            Check(engine.State().Settings.LinkPreviews, "packaged profile enables link previews");
            Pump(800);
            var values = new Dictionary<uint, byte[]> { [ClipboardFormats.Unicode] = ClipboardFormats.Text("打包检查 OK") };
            ClipboardFormats.Write(sender.Handle, Native.GetClipboardSequenceNumber(), values);
            Until(() => engine.Query(new()).Items.Any(item => item.PreviewText == "打包检查 OK"),
                "packaged process received WM_CLIPBOARDUPDATE", 12000);
            Check(!process.HasExited, "packaged app remains running");
            Check(!WindowsOf(process).Contains("Plio · 剪贴板历史"), "background launch stays hidden");
            values[ClipboardFormats.Unicode] = ClipboardFormats.Text(site.Url);
            ClipboardFormats.Write(sender.Handle, Native.GetClipboardSequenceNumber(), values);
            Until(() => engine.Query(new()).Items.FirstOrDefault()?.PreviewText == site.Url, "packaged app receives test URL");
            foreach (var (option, title) in new[] { ("--show", "Plio · 剪贴板历史"), ("--settings", "Plio 设置") })
            {
                using var request = Launch(option);
                Until(() => request.HasExited, "second launch exits", 12000);
                Check(request.ExitCode == 0 && !process.HasExited, "single instance remains");
                try { Until(() => WindowsOf(process).Contains(title), "packaged window " + title, 12000); }
                catch
                {
                    Console.WriteLine("Package windows " + string.Join(" | ", WindowsOf(process)));
                    throw;
                }
                if (option == "--show" && mode == BundleMode.Full) BundlePreview(process, site, data);
            }
            Check(WindowsOf(process).Contains("hidden Plio · 剪贴板历史"), "opening settings dismisses history");
            Console.WriteLine("PASS  packaged capture, single instance, history and settings activation");
        }
        finally
        {
            if (!process.HasExited) process.Kill();
            process.WaitForExit();
        }
    }
}
