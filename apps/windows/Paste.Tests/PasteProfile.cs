using System.Diagnostics;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;

namespace Paste.Tests;

internal static partial class Program
{
    // Run on the private desktop. Only the key state and shortcut are simulated.
    private static void ProfilePaste(DesktopHost host)
    {
        var frame = new DispatcherFrame();
        var task = MeasurePasteAsync(host);
        task.GetAwaiter().OnCompleted(() => frame.Continue = false);
        Dispatcher.PushFrame(frame);
        task.GetAwaiter().GetResult();
    }

    private static async Task MeasurePasteAsync(DesktopHost host)
    {
        const int samples = 15;
        using var keys = new Hotkeys();
        var editor = new TextBox { AcceptsReturn = true };
        var engine = host.Engine;
        var generation = engine.State().ClearGeneration;
        var rtf = Encoding.ASCII.GetBytes(@"{\rtf1\ansi{\*\generator " + new string('a', 2 * 1024 * 1024) + ";} paste}\0");
        foreach (var rich in new[] { false, true })
        {
            var text = rich ? "paste" : "中文粘贴 📋";
            var sample = Sample(engine, text);
            if (rich) sample = sample with { RichFormat = "rtf", Data = rtf };
            var id = engine.Capture(sample).Card!.Id;
            var timings = new List<(bool Plain, double Prepare, double Write, double Read, double Total)>();
            for (int i = -3; i < samples; i++)
            foreach (var plain in new[] { false, true })
            {
                editor.Clear();
                var version = Native.GetClipboardSequenceNumber();
                var start = Stopwatch.GetTimestamp();
                using var payload = await host.Delivery.PrepareAsync([id], plain, false, generation);
                var prepared = Stopwatch.GetTimestamp();
                await payload.WriteAsync(keys.Handle, version, () => { });
                var written = Stopwatch.GetTimestamp();
                editor.Paste();
                var received = Stopwatch.GetTimestamp();
                Check(editor.Text == text && Clipboard.ContainsData(DataFormats.Rtf) == (rich && !plain),
                    "profile editor receives requested content and format");
                if (i >= 0) timings.Add((plain, Ms(start, prepared), Ms(prepared, written), Ms(written, received), Ms(start, received)));
            }
            foreach (var group in timings.GroupBy(t => t.Plain))
                Console.WriteLine($"PASTE rich={rich} plain={group.Key} n={group.Count()} median ms " +
                    $"prepare={Median(group.Select(t => t.Prepare)):F2} write={Median(group.Select(t => t.Write)):F2} " +
                    $"read={Median(group.Select(t => t.Read)):F2} total={Median(group.Select(t => t.Total)):F2}");
        }

        foreach (var hold in new[] { 0, 250, 600 })
        {
            var watch = Stopwatch.StartNew();
            bool Down(int vk) => vk is 0x10 or 0xA0 && watch.ElapsedMilliseconds < hold;
            var shortcut = new PasteShortcut(ModifierKeys.Shift, Down, _ => throw new InvalidOperationException());
            var ready = await shortcut.WaitForReleaseAsync();
            Console.WriteLine($"PASTE simulated Shift={hold} ms, release wait={watch.Elapsed.TotalMilliseconds:F2} ms, ready={ready}");
        }
        foreach (var hold in new[] { 250, 600, 2000 })
        {
            var watch = Stopwatch.StartNew();
            bool Down(int vk) => vk is 0x12 or 0xA4 && watch.ElapsedMilliseconds < hold;
            var shortcut = new PasteShortcut(ModifierKeys.Alt, Down, _ => throw new InvalidOperationException());
            var ready = await shortcut.WaitForReleaseAsync();
            Console.WriteLine($"PASTE simulated Alt={hold} ms, release wait={watch.Elapsed.TotalMilliseconds:F2} ms, ready={ready}");
        }
        await MeasureImagePasteAsync(host, keys);

        static double Ms(long start, long end) => Stopwatch.GetElapsedTime(start, end).TotalMilliseconds;
        static double Median(IEnumerable<double> times) => times.Order().ElementAt(samples / 2);
    }

    private static async Task MeasureImagePasteAsync(DesktopHost host, Hotkeys keys)
    {
        const int width = 3840, height = 2160;
        var engine = host.Engine;
        var generation = engine.State().ClearGeneration;
        var bytes = LargePreviewImage(width, height);
        var card = engine.Capture(Sample(engine, "") with { Data = bytes }).Card!;
        for (int i = 0; i < 6; i++) engine.Capture(Sample(engine, $"later entry {i}"));
        var timings = new List<(double Prepare, double Write, double Total, long Allocated)>();
        for (int i = -2; i < 7; i++)
        {
            var version = Native.GetClipboardSequenceNumber();
            var allocated = GC.GetTotalAllocatedBytes();
            var start = Stopwatch.GetTimestamp();
            using var payload = await host.Delivery.PrepareAsync([card.Id], false, false, generation);
            var prepared = Stopwatch.GetTimestamp();
            var written = await payload.WriteAsync(keys.Handle, version, () => { });
            var end = Stopwatch.GetTimestamp();
            var used = GC.GetTotalAllocatedBytes() - allocated;
            Check(Clipboard.ContainsImage() && payload.Formats()[ClipboardFormats.Png].SequenceEqual(bytes) &&
                written == Native.GetClipboardSequenceNumber(), "older 4K history item exposes PNG and bitmap");
            if (i >= 0) timings.Add((Ms(start, prepared), Ms(prepared, end), Ms(start, end), used));
        }
        Console.WriteLine($"IMAGE 4K n={timings.Count} median ms prepare={Median(timings.Select(t => t.Prepare)):F2} " +
            $"write={Median(timings.Select(t => t.Write)):F2} total={Median(timings.Select(t => t.Total)):F2} " +
            $"managed={Median(timings.Select(t => t.Allocated / 1048576d)):F1} MiB");
        static double Ms(long start, long end) => Stopwatch.GetElapsedTime(start, end).TotalMilliseconds;
        double Median(IEnumerable<double> times) => times.Order().ElementAt(timings.Count / 2);
    }
}
