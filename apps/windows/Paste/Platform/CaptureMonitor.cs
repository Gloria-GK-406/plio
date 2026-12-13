using System.ComponentModel;
using System.Diagnostics;

namespace Paste;

internal record Source(string Id, string Name, string? Executable = null)
{
    public static uint ProcessId(nint window)
    {
        Native.GetWindowThreadProcessId(window, out var pid);
        return pid;
    }

    public static Source? Resolve(uint pid)
    {
        if (pid == 0) return null;
        try
        {
            using var process = Process.GetProcessById((int)pid);
            var name = process.ProcessName;
            string? path = null;
            try { path = process.MainModule?.FileName; }
            catch (Exception ex) when (ex is Win32Exception or InvalidOperationException) { }
            return new(Path.GetFileName(path)?.ToLowerInvariant() ?? name.ToLowerInvariant() + ".exe", name, path);
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or Win32Exception) { return null; }
    }
}

// WM_CLIPBOARDUPDATE supplies a version, not a snapshot. Read it promptly on a
// worker, but serialize commits and Stack callbacks in notification order.
internal sealed class CaptureMonitor(Engine engine, Func<MonitorState> state, StackSession stack)
{
    private Task tail = Task.CompletedTask;
    private long epoch, queuedBytes;
    private int pending;
    private uint observed = Native.GetClipboardSequenceNumber();
    public bool CaughtUp => pending == 0 && observed == Native.GetClipboardSequenceNumber();
    public event Action<Card, Source, bool>? Captured;

    public void Invalidate()
    {
        Interlocked.Increment(ref epoch);
        observed = Native.GetClipboardSequenceNumber();
    }

    public void OwnWrite(uint version) => observed = version;

    public void Changed()
    {
        var version = Native.GetClipboardSequenceNumber();
        if (version == observed) return;
        observed = version;
        var policy = state();
        if (policy.Paused) return;

        var owner = Source.ProcessId(Native.GetClipboardOwner());
        var foreground = Source.ProcessId(Native.GetForegroundWindow());
        if (owner == Environment.ProcessId) return;
        if (pending >= 32 || queuedBytes >= 64L * 1024 * 1024)
        {
            stack.Pause("队列繁忙，部分内容未能加入");
            return;
        }
        var token = epoch;
        var reservation = stack.Reserve();
        pending++;
        var read = Task.Run(() => ReadAsync(version, policy, owner, foreground, token));
        tail = CommitAsync(tail, read, token, reservation);
    }

    private async Task<(Snapshot?, Source?)> ReadAsync(uint version, MonitorState policy, uint owner,
                                                       uint foreground, long token)
    {
        var source = Source.Resolve(owner);
        var front = foreground == owner ? source : Source.Resolve(foreground);
        bool Ignored(Source? s) => s != null && policy.Settings.IgnoredApps.Contains(s.Id, StringComparer.OrdinalIgnoreCase);
        if (Ignored(source) || Ignored(front)) throw new PrivateCopyException();
        source ??= front ?? new Source("unknown", "未知应用");
        for (int attempt = 0; ; attempt++)
        {
            if (token != Interlocked.Read(ref epoch) || version != Native.GetClipboardSequenceNumber())
                return default;
            try
            {
                var snapshot = ClipboardFormats.Read(version, policy, source);
                return (snapshot, source);
            }
            catch (ClipboardBusyException) when (attempt < 8) { await Task.Delay(12 + attempt * 4); }
        }
    }

    private async Task CommitAsync(Task previous, Task<(Snapshot?, Source?)> read, long token, long reservation)
    {
        long buffered = 0;
        try
        {
            var (sample, source) = await read;
            if (token != epoch || sample == null || source == null)
            {
                stack.Resolve(reservation, null, "未能加入此项，请检查队列");
                return;
            }
            buffered = (sample.Data?.LongLength ?? 0) + 2L * (sample.Text?.Length ?? 0) +
                       2L * sample.Files.Sum(f => f.Length);
            queuedBytes += buffered;
            if (queuedBytes > 64L * 1024 * 1024 && queuedBytes > buffered)
            {
                stack.Resolve(reservation, null, "队列繁忙，部分内容未能加入", true);
                return;
            }
            await previous;
            if (token != epoch || state().Paused) return;
            var result = await Task.Run(() => engine.Capture(sample));
            if (token != epoch) return;
            if (result.Inserted && result.Card is { } inserted) stack.InvalidatePreviousCopies(inserted.Id);
            stack.Resolve(reservation, result.Card, result.Card == null ? "未能加入此项" : null,
                result.Ignored is "sensitive" or "ignored_app" or "paused");
            if (result.Card is { } card) Captured?.Invoke(card, source, result.Inserted);
        }
        catch (PrivateCopyException)
        {
            stack.Resolve(reservation, null, "已忽略此次复制，队列已暂停", true);
        }
        catch (Exception ex)
        {
            if (token == epoch)
            {
                Trace.WriteLine($"Capture failed ({ex.GetType().Name})");
                stack.Resolve(reservation, null, "未能加入此项");
            }
        }
        finally
        {
            if (token != epoch) stack.Resolve(reservation, null);
            queuedBytes -= buffered;
            // Even an ignored or failed read must preserve the chain of pending captures.
            await previous;
            pending--;
        }
    }
}
