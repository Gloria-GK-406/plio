using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Paste.Tests;

internal static partial class Program
{
    private static int count;

    [STAThread]
    private static int Main(string[] args)
    {
        if (args is ["--image-recipient", var imageDesktop])
        {
            PrivateDesktop.Verify(imageDesktop, empty: false);
            return RunImageRecipient();
        }
        if (args is ["--verify-drop", var receivingDesktop, var path])
        {
            PrivateDesktop.Verify(receivingDesktop, empty: false);
            var files = Clipboard.GetFileDropList().Cast<string>();
            return files.SequenceEqual([path]) && Clipboard.ContainsData("com.paste.app.self-origin") ? 0 : 1;
        }
        if (args is ["--verify-sample", var target, var expected])
        {
            PrivateDesktop.Verify(target, empty: false);
            var editor = new System.Windows.Controls.TextBox { AcceptsReturn = true };
            editor.Paste();
            return editor.Text == expected && Clipboard.ContainsData("com.paste.app.self-origin") ? 0 : 1;
        }
        if (args is ["--snip-fixture", var snipDesktop])
        {
            PrivateDesktop.Verify(snipDesktop, empty: false);
            return RunSnipFixture();
        }
        if (args is ["--write-sample", var desktop, var sample])
        {
            PrivateDesktop.Verify(desktop, empty: false);
            using var sender = new Hotkeys();
            var formats = new Dictionary<uint, byte[]> { [ClipboardFormats.Unicode] = ClipboardFormats.Text(sample) };
            if (sample == "PRIVATE") formats[ClipboardFormats.Exclude] = [1, 0, 0, 0];
            ClipboardFormats.Write(sender.Handle, Native.GetClipboardSequenceNumber(), formats);
            Thread.Sleep(300);
            return 0;
        }
        var bundle = Array.IndexOf(args, "--bundle");
        if (args is ["--hosted-webview", ..])
        {
            if (!PrivateDesktop.HostedRunner || bundle < 0) throw new InvalidOperationException("Hosted bundle required");
            try { HostedWebChecks(args[bundle + 1], args); return 0; }
            catch (Exception e) { Console.Error.WriteLine(e); return 1; }
        }
        if (args is not ["--isolated", _, _, ..])
        {
            // WebView2's browser process must see the same desktop as its parent HWND.
            // Keep WPF in a separate process so the launcher can still switch stations.
            if (PrivateDesktop.HostedRunner && bundle >= 0)
            {
                var start = new ProcessStartInfo(Environment.ProcessPath!)
                {
                    UseShellExecute = false,
                    ArgumentList = { "--hosted-webview" }
                };
                foreach (var arg in args) start.ArgumentList.Add(arg);
                using var web = Process.Start(start) ?? throw new InvalidOperationException("Cannot start WebView2 checks");
                if (!web.WaitForExit(180_000))
                {
                    web.Kill(entireProcessTree: true);
                    throw new TimeoutException("Hosted WebView2 checks did not exit");
                }
                if (web.ExitCode != 0) return web.ExitCode;
            }
            return PrivateDesktop.Launch(args);
        }
        PrivateDesktop.Verify(args[1], empty: false);
        using var log = new StreamWriter(args[2]) { AutoFlush = true };
        Console.SetOut(log);
        Console.SetError(log);
        try
        {
            PrivateDesktop.Verify(args[1]);
            using var session = new Scratch();
            // Keep export retention and all child processes away from the
            // interactive user's temporary image exports.
            Environment.SetEnvironmentVariable("TEMP", session.Path);
            Environment.SetEnvironmentVariable("TMP", session.Path);
            try { Run(args[3..]); }
            finally { PrivateDesktop.Clear(); }
            Console.WriteLine($"PASS  {count} Windows checks");
            return 0;
        }
        catch (Exception e)
        {
            Console.Error.WriteLine(e);
            return 1;
        }
    }

    private static void Run(string[] args)
    {
        if (args.Contains("--history-profile") || args.Contains("--paste-profile") || args.Contains("--preview-profile") ||
            args.Contains("--preview-ui") || args.Contains("--stack-ui") ||
            args.Contains("--editor-ui") || args.Contains("--resize-ui")) { DesktopChecks(args); return; }
        using var folder = new Scratch();
        using (var previous = new Engine(Path.Combine(folder.Path, "Paste")))
            Check(App.DefaultDirectory(folder.Path) == Path.Combine(folder.Path, "Plio"),
                "default directory stays Plio even when an old Paste database exists");
        using var engine = new Engine(folder.Path);
        engine.Save(new { link_previews = false });
        using var keys = new Hotkeys();
        ClipboardChecks(engine, keys, folder.Path);
        Console.WriteLine("PASS  isolated Win32 clipboard and Rust bridge");
        HistoryChecks(engine);
        Console.WriteLine("PASS  persistent history, filters, pins and clear");
        ModelChecks(engine);
        Console.WriteLine("PASS  selection, Stack and preferences");
        DesktopChecks(args);
        if (!args.Contains("--motion-frames"))
            Console.WriteLine("PASS  WPF windows, search, preview, Stack and settings");
    }

    private static void Check(bool passed, string name)
    {
        if (!passed) throw new InvalidOperationException("FAIL  " + name);
        count++;
    }

    private sealed class Scratch : IDisposable
    {
        public string Path { get; } = Directory.CreateTempSubdirectory("PasteTest-").FullName;
        public void Dispose()
        {
            // WebView2 can briefly retain its profile during subprocess shutdown.
            for (int attempt = 0; ; attempt++)
            {
                try { Directory.Delete(Path, recursive: true); return; }
                catch (IOException) when (attempt < 30) { Thread.Sleep(100); }
            }
        }
    }

    private static Snapshot Sample(Engine engine, string value, string app = "test.exe") =>
        new(engine.State().ClearGeneration, app, "Test", value, null, [], false, false, null);

    private static byte[] ImageBytes()
    {
        var pixels = new byte[] { 0, 60, 220, 255, 20, 210, 0, 255 };
        var image = BitmapSource.Create(2, 1, 96, 96, PixelFormats.Bgra32, null, pixels, 8);
        return Images.Encode(image, new PngBitmapEncoder());
    }

    private static void ClipboardChecks(Engine engine, Hotkeys keys, string folder)
    {
        Snapshot? WriteRead(Dictionary<uint, byte[]> formats, BitmapSource? bitmap = null)
        {
            var version = ClipboardFormats.Write(keys.Handle, Native.GetClipboardSequenceNumber(), formats, bitmap);
            Check(Native.GetClipboardSequenceNumber() == version, "clipboard version is final");
            try { return ClipboardFormats.Read(version, engine.State(), new("copy.exe", "Copy")); }
            catch (PrivateCopyException) { return null; }
        }

        var text = ClipboardFormats.Text("一次复制 📋");
        var rtf = Encoding.ASCII.GetBytes(@"{\rtf1\ansi\b test}" + "\0");
        var sample = WriteRead(new() { [ClipboardFormats.Unicode] = text, [ClipboardFormats.Rtf] = rtf });
        Check(sample is { Text: "一次复制 📋", RichFormat: "rtf" }, "Unicode + RTF capture");
        var card = engine.Capture(sample!).Card!;
        var detail = engine.Detail(card.Id);
        Check(detail.Rich!.SequenceEqual(rtf), "rich content round-trip");
        Check(engine.Detail(card.Id, omitRich: true) is { Text: "一次复制 📋", Rich: null, RichFormat: null },
            "unformatted request reads Unicode without encoded RTF");
        using var payload = ClipboardPayload.Prepare([detail], plain: false, drag: false);
        Check(WriteRead(payload.Formats()) == null, "self marker");
        using var plain = ClipboardPayload.Prepare([detail], plain: true, drag: false);
        Check(!plain.Formats().ContainsKey(ClipboardFormats.Rtf), "plain text override");
        var html = Encoding.UTF8.GetBytes("<html><body><b>备注</b></body></html>\0");
        var markup = WriteRead(new() { [ClipboardFormats.Unicode] = ClipboardFormats.Text("备注"), [ClipboardFormats.Html] = html });
        Check(markup is { Text: "备注", RichFormat: "html" }, "HTML capture");
        var richHtml = engine.Detail(engine.Capture(markup!).Card!.Id);
        using var htmlOut = ClipboardPayload.Prepare([richHtml], false, false);
        Check(htmlOut.Formats()[ClipboardFormats.Html].SequenceEqual(html), "HTML round trip");
        var link = WriteRead(new() { [ClipboardFormats.Url] = ClipboardFormats.Text("https://example.com/note") });
        Check(engine.Capture(link!).Card?.Kind == "link", "Unicode URL format");
        Check(WriteRead(new() { [ClipboardFormats.Unicode] = text, [ClipboardFormats.IncludeHistory] = new byte[4] }) == null,
              "CanIncludeInClipboardHistory=0");
        Check(WriteRead(new() { [ClipboardFormats.Unicode] = text, [ClipboardFormats.IncludeHistory] = [1, 0, 0, 0] }) != null,
              "CanIncludeInClipboardHistory=1");
        Check(WriteRead(new() { [ClipboardFormats.Unicode] = text, [ClipboardFormats.Transient] = [1] }) == null,
              "transient clipboard");
        Check(WriteRead(new() { [ClipboardFormats.Unicode] = text, [ClipboardFormats.Exclude] = [1] }) == null, "excluded clipboard");
        var file = System.IO.Path.Combine(folder, "样本.txt");
        File.WriteAllText(file, "合成样本");
        var files = WriteRead(new() { [ClipboardFormats.FileDrop] = ClipboardFormats.DropList([file, folder]) });
        Check(files!.Files.SequenceEqual([file, folder]), "HDROP order");
        var fileCard = engine.Capture(files).Card!;
        var fileDetail = engine.Detail(fileCard.Id);
        Check(fileDetail.Files!.All(f => f.Exists), "file probes");
        using var fileText = ClipboardPayload.Prepare([fileDetail], true, false);
        Check(fileText.Text == file + "\r\n" + folder && fileText.Paths.Count == 0, "file path text override");
        var png = ImageBytes();
        FileImageChecks();
        var picture = WriteRead(new() { [ClipboardFormats.Png] = png });
        var imageCard = engine.Capture(picture!).Card!;
        var image = engine.Detail(imageCard.Id);
        Check(image.Width == 2 && image.Height == 1 && File.ReadAllBytes(image.Path!).SequenceEqual(png), "original PNG");
        var dibSample = WriteRead(new(), Images.Decode(png));
        Check(Images.Decode(dibSample!.Data!).PixelWidth == 2, "DIB capture");
        string export;
        using (var drag = ClipboardPayload.Prepare([image], false, true))
        {
            export = drag.Paths.Single();
            Check(export.EndsWith(".png") && !export.StartsWith(folder, StringComparison.OrdinalIgnoreCase), "export location");
            var data = drag.ForDrag();
            Check(data.GetFileDropList().Cast<string>().SequenceEqual([export]) && data.ContainsImage() &&
                  data.GetDataPresent("PNG", false), "drag provides bitmap, PNG and independent file");
            Check(File.ReadAllBytes(export).SequenceEqual(png), "exact drag image bytes");
            File.WriteAllText(export, "destination edit");
            Check(File.ReadAllBytes(image.Path!).SequenceEqual(png), "immutable CAS");
        }
        Check(!File.Exists(export), "cancelled exports removed");
        using (var mixed = ClipboardPayload.Prepare([richHtml, image, fileDetail, detail], false, false))
        {
            var contents = mixed.Formats();
            Check(contents.ContainsKey(ClipboardFormats.FileDrop) && contents.ContainsKey(ClipboardFormats.Unicode),
                "heterogeneous batches expose both formats");
            Check(mixed.Paths.Count == 3 && mixed.Paths[1] == file && mixed.Paths[2] == folder &&
                  File.ReadAllBytes(mixed.Paths[0]).SequenceEqual(png), "mixed file order and image bytes");
            Check(mixed.Text == "备注\r\n一次复制 📋" && !contents.ContainsKey(ClipboardFormats.Rtf), "merged text order");
        }
        var version = Native.GetClipboardSequenceNumber();
        WriteRead(new() { [ClipboardFormats.Unicode] = text });
        try
        {
            ClipboardFormats.Write(keys.Handle, version, payload.Formats());
            throw new Exception("replaced a newer clipboard");
        }
        catch (InvalidOperationException) { }
        engine.Clear();

        void FileImageChecks()
        {
            // WeCom-style file + pixels. The file list and the bitmap belong to
            // one card, even after the producer removes its temporary file.
            var original = Path.Combine(folder, "企业微信.PNG");
            File.WriteAllBytes(original, png);
            var drop = ClipboardFormats.DropList([original]);
            var paired = WriteRead(new() { [ClipboardFormats.FileDrop] = drop, [ClipboardFormats.Png] = png })!;
            var pairedCard = engine.Capture(paired).Card!;
            var pairedDetail = engine.Detail(pairedCard.Id);
            Check(pairedDetail.Files is [{ Exists: true, Image.Format: "png" }], "file and PNG captured together");
            using (var live = ClipboardPayload.Prepare([pairedDetail], false, false))
            {
                Check(live.Paths.SequenceEqual([original]) && live.Formats()[ClipboardFormats.Png].SequenceEqual(png),
                    "readable file and inline PNG");
            }
            using (var locked = File.Open(original, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            using (var restored = ClipboardPayload.Prepare([pairedDetail], false, false))
                Check(restored.Paths.Single() != original && File.ReadAllBytes(restored.Paths.Single()).SequenceEqual(png),
                    "locked original uses cached pixels");

            var pairedDib = WriteRead(new() { [ClipboardFormats.FileDrop] = drop }, Images.Decode(png))!;
            Check(pairedDib.Data != null && Images.Decode(pairedDib.Data).PixelWidth == 2, "file plus DIB captured as PNG");
            var invalidDib = WriteRead(new() { [ClipboardFormats.FileDrop] = drop, [ClipboardFormats.Dib] = new byte[40] });
            Check(invalidDib is { Data: null } && invalidDib.Files.SequenceEqual([original]), "malformed DIB leaves file intact");
            var small = engine.State();
            small = small with { Settings = small.Settings with { MaxItemBytes = Encoding.UTF8.GetByteCount(original) + 1 } };
            var limitedVersion = ClipboardFormats.Write(keys.Handle, Native.GetClipboardSequenceNumber(),
                new Dictionary<uint, byte[]> { [ClipboardFormats.FileDrop] = drop, [ClipboardFormats.Png] = png });
            var limited = ClipboardFormats.Read(limitedVersion, small, new("copy.exe", "Copy"));
            Check(limited is { Data: null } && limited.Files.SequenceEqual([original]), "oversized optional pixels keep the file");
            var batch = WriteRead(new() { [ClipboardFormats.FileDrop] = ClipboardFormats.DropList([original, file]),
                                          [ClipboardFormats.Png] = png });
            Check(batch is { Data: null } && batch.Files.SequenceEqual([original, file]), "no shared pixels assigned to a batch");
            var document = WriteRead(new() { [ClipboardFormats.FileDrop] = ClipboardFormats.DropList([file]),
                                             [ClipboardFormats.Png] = png });
            Check(document is { Data: null }, "document icon is not a file backup");

            File.Delete(original);
            var recovered = engine.Detail(pairedCard.Id);
            Check(recovered.Files is [{ Exists: false, Available: true }], "missing file has a saved image");
            string recoveryPath;
            using (var restored = ClipboardPayload.Prepare([recovered], false, false))
            {
                recoveryPath = restored.Paths.Single();
                Check(Path.GetDirectoryName(recoveryPath) == ClipboardPayload.ExportFolder &&
                      Path.GetExtension(recoveryPath) == ".png" && File.ReadAllBytes(recoveryPath).SequenceEqual(png),
                    "recovered image is an independent PNG");
                var pending = restored.WriteAsync(keys.Handle, Native.GetClipboardSequenceNumber(), () => { });
                Until(() => pending.IsCompleted, "deliver recovered file");
                _ = pending.GetAwaiter().GetResult();
                Check(ClipboardBytes(ClipboardFormats.Png, png.Length).SequenceEqual(png) &&
                      ClipboardBytes(ClipboardFormats.Dib, 40).Length == 40 &&
                      Clipboard.GetFileDropList().Cast<string>().SequenceEqual([recoveryPath]), "PNG, DIB and file list delivered");
                File.WriteAllText(recoveryPath, "destination edit");
            }
            Check(!File.Exists(recoveryPath), "unclaimed recovery export cleaned");
            using (var restored = ClipboardPayload.Prepare([recovered, fileDetail], false, true))
                Check(restored.Paths.Count == 3 && File.ReadAllBytes(restored.Paths[0]).SequenceEqual(png) &&
                      restored.Paths[1] == file && restored.Paths[2] == folder && !restored.ForDrag().ContainsImage(),
                    "mixed recovery preserves file order and never exports a batch as one image");

            var gif = Convert.FromBase64String("R0lGODlhAQABAIAAAAAAAP///yH5BAAKAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7");
            var gifDrop = ClipboardFormats.DropList([Path.Combine(folder, "QQ.gif")]);
            var pairedGif = WriteRead(new() { [ClipboardFormats.FileDrop] = gifDrop, [ClipboardFormats.Gif] = gif,
                                              [ClipboardFormats.Png] = png })!;
            using (var restored = ClipboardPayload.Prepare([engine.Detail(engine.Capture(pairedGif).Card!.Id)], false, false))
                Check(restored.Paths.Single().EndsWith(".gif") && File.ReadAllBytes(restored.Paths.Single()).SequenceEqual(gif) &&
                      restored.Formats()[ClipboardFormats.Gif].SequenceEqual(gif), "GIF beats static preview");
        }
    }

    private static void HistoryChecks(Engine engine)
    {
        var old = Sample(engine, "过期任务");
        var a = engine.Capture(Sample(engine, "甲")).Card!;
        var b = engine.Capture(Sample(engine, "乙")).Card!;
        var again = engine.Capture(Sample(engine, "甲", "second.exe")).Card!;
        Check(a.Id == again.Id && engine.Query(new()).Items.First().SourceAppId == "second.exe", "dedup and bump");
        var group = engine.CreateBoard("工作", "blue", [b.Id, a.Id]);
        var page = engine.Query(new(group.Id), limit: 1);
        Check(page.Items.Single().Id == b.Id && page.NextCursor != null, "pin order");
        Check(engine.Query(new(group.Id), page.NextCursor).Items.Single().Id == a.Id, "cursor");
        engine.Rename(a.Id, "审批记录");
        Check(engine.Query(new(null, true, "审批", ["text"], ["second.exe"])).Items.Single().Id == a.Id, "filtered title");
        Check(engine.Detail(a.Id).Text == "甲", "original body");
        engine.Pause(long.MaxValue);
        Check(engine.Capture(Sample(engine, "ignored")).Ignored == "paused", "pause");
        engine.Pause(null);
        engine.Clear();
        Check(engine.Query(new()).Items.Length == 0 && engine.Query(new(null, true)).Items.Length == 2, "clear preserves pins");
        Check(engine.Capture(old).Card == null, "clear invalidates old snapshots");
        Check(!engine.DeleteBoard(group.Id, false) && engine.DeleteBoard(group.Id, true), "nonempty confirmation");
        Check(engine.Live([a.Id, b.Id]).Length == 0, "last reference removal");
    }
}
