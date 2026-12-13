using System.Diagnostics;
using System.Text;
using System.Windows;
using System.Windows.Threading;

namespace Paste.Tests;

internal static partial class Program
{
    private static void ProfileHistory(DesktopHost host)
    {
        var frame = new DispatcherFrame();
        var task = MeasureHistoryAsync(host);
        task.GetAwaiter().OnCompleted(() => frame.Continue = false);
        Dispatcher.PushFrame(frame);
        task.GetAwaiter().GetResult();
    }

    private static async Task MeasureHistoryAsync(DesktopHost host)
    {
        var engine = host.Engine;
        const int count = 1600;
        var seed = Sample(engine, "");
        var cards = await Task.Run(() => Enumerable.Range(0, count).Select(i => engine.Capture(seed with
        {
            Text = $"记录 {i:D4} · 文本内容 {new string('x', 120)}",
            SourceAppId = $"sample{i % 32}.exe", SourceAppName = $"样本应用 {i % 32}"
        }).Card!).ToArray());
        var rich = engine.Capture(seed with
        {
            Text = "记录 " + new string('文', 1200), RichFormat = "rtf",
            Data = Encoding.ASCII.GetBytes(@"{\rtf1\ansi{\*\generator " + new string('x', 4 * 1024 * 1024) + ";} record}\0")
        }).Card!;
        Console.WriteLine($"HISTORY seeded {count} plain items, 32 sources and a 4 MiB rich item");
        foreach (var n in new[] { 1, 40, 200, 800 })
        {
            var ids = cards.Take(n).Select(c => c.Id).ToArray();
            await MeasureHistoryAction($"prepare-{n}", async () =>
            {
                using var payload = await host.Delivery.PrepareAsync(ids, true, false, host.State.ClearGeneration);
                Check(payload.Text!.StartsWith("记录 0000") && payload.Text.Contains($"记录 {n - 1:D4}"), "batch content");
            });
        }

        await MeasureHistoryAction("rich-read", async () =>
        {
            var detail = await Task.Run(() => engine.Detail(rich.Id, omitRich: true));
            Check(detail.Text!.Length == 1203 && detail.Rich == null, "full body without formatting data for preview");
        });

        var sources = cards.Take(32).Select(card => card.SourceAppId).ToArray();
        await MeasureHistoryAction("icons-32", async () =>
        {
            var icons = await Task.WhenAll(sources.Select(id => host.Images.LoadAsync(host.Images.Icon(id))));
            Check(icons.All(icon => icon == null), "missing source icons fall back to the type glyph");
        });

        host.ShowPanel();
        var panel = host.Panel!;
        await panel.PageLoad;
        Pump(350);
        panel.Dismiss();
        var faces = new HashSet<CardView>();
        async Task OpenPanel()
        {
            host.ShowPanel();
            await panel.PageLoad;
            panel.UpdateLayout();
            await Dispatcher.Yield(DispatcherPriority.Loaded);
            Check(panel.Deck.Items.Count == 40 && panel.VisibleCards.Any(v => v.DataContext is Card c && c.Id == rich.Id),
                "first history page is mounted");
            faces.UnionWith(panel.VisibleCards);
            panel.Dismiss();
        }
        await MeasureHistoryAction("open", OpenPanel, interval: 320);
        Console.WriteLine($"HISTORY views/6 passes={faces.Count}");
        await MeasureHistoryAction("reopen", OpenPanel);
        host.ShowPanel();
        await panel.PageLoad;
        Pump(350);
        await MeasureHistoryAction("page", () => panel.MoreAsync());
        while (panel.Deck.Items.Count < 1200)
        {
            var prior = panel.Deck.Items.Count;
            await panel.MoreAsync();
            Check(panel.Deck.Items.Count > prior, "next cursor advances");
        }
        Pump(100);
        Console.WriteLine($"HISTORY loaded {panel.Deck.Items.Count} cards, {panel.VisibleCards.Count} mounted");
        await MeasureHistoryAction("refresh-1200", () => { panel.Refresh(); return panel.PageLoad; });
        await MeasureHistoryAction("burst-12", () =>
        {
            for (int i = 0; i < 12; i++) panel.Refresh();
            return panel.PageLoad;
        }, 3);
        await MeasureHistoryAction("shrink-to-40", async () =>
        {
            panel.SearchBox.Text = "记录";
            await panel.PageLoad;
            panel.UpdateLayout();
            Check(panel.Deck.Items.Count == 40, "search reset after deep paging");
        }, 1, warmup: false);
        await MeasureHistoryAction("type-4", async () =>
        {
            foreach (var term in new[] { "记", "记录", "记录 0", "记录 01" }) panel.SearchBox.Text = term;
            await panel.PageLoad;
            panel.UpdateLayout();
            Check(panel.Deck.Items.Count == 40 && panel.FocusedCard!.PreviewText.StartsWith("记录 01"), "latest search wins");
        });
        panel.Dismiss();
        panel.Close();

        var batch = cards.Take(800).Select(card => card.Id).ToArray();
        await MeasureHistoryAction("recency-800", () => Task.Run(() => engine.Pasted(batch)));
        Check(engine.Query(new(), limit: batch.Length).Items.Select(item => item.Id).SequenceEqual(batch),
            "recording a large paste preserves selection order");
    }

    // Include WPF's dispatcher callbacks, not just the time before the first await.
    private static async Task MeasureHistoryAction(string name, Func<Task> action, int samples = 5, bool warmup = true, int interval = 0)
    {
        if (warmup) await action();
        var times = new List<double>();
        var allocations = new List<double>();
        var longest = new List<double>();
        var hooks = Dispatcher.CurrentDispatcher.Hooks;
        var pending = new Dictionary<DispatcherOperation, long>();
        double max = 0;
        void Start(object? _, DispatcherHookEventArgs e) => pending[e.Operation] = Stopwatch.GetTimestamp();
        void Finish(object? _, DispatcherHookEventArgs e)
        {
            if (pending.Remove(e.Operation, out var time))
                max = Math.Max(max, Stopwatch.GetElapsedTime(time).TotalMilliseconds);
        }
        for (int i = 0; i < samples; i++)
        {
            if (interval > 0) await Task.Delay(interval);
            pending.Clear();
            max = 0;
            hooks.OperationStarted += Start;
            hooks.OperationCompleted += Finish;
            try
            {
                var before = GC.GetTotalAllocatedBytes();
                var start = Stopwatch.GetTimestamp();
                var task = action();
                max = Math.Max(max, Stopwatch.GetElapsedTime(start).TotalMilliseconds);
                await task;
                times.Add(Stopwatch.GetElapsedTime(start).TotalMilliseconds);
                allocations.Add((GC.GetTotalAllocatedBytes() - before) / 1024d);
                await Dispatcher.Yield(DispatcherPriority.Background);
                longest.Add(max);
            }
            finally
            {
                hooks.OperationStarted -= Start;
                hooks.OperationCompleted -= Finish;
            }
        }
        double Median(List<double> items) => items.Order().ElementAt(samples / 2);
        Console.WriteLine($"HISTORY {name} n={samples} ms={Median(times):F2} maxUI={Median(longest):F2} allocKiB={Median(allocations):F0}");
    }
}
