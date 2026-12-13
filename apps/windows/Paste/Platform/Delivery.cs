using System.Diagnostics;

namespace Paste;

internal enum DeliveryResult { Sent, Copied, Manual, TargetChanged, FocusTimeout, ShortcutHeld, InputFailed }

internal sealed class Delivery(Engine engine, Hotkeys keys, CaptureMonitor monitor, Func<MonitorState> state)
{
    public bool Busy { get; private set; }
    public event Action? Finished;
    public event Action? Pasted;

    internal async Task CopyColorAsync(string value, CancellationToken cancellation)
    {
        var formats = new Dictionary<uint, byte[]>
        {
            [ClipboardFormats.Origin] = [1, 0, 0, 0],
            [ClipboardFormats.Unicode] = ClipboardFormats.Text(value)
        };
        var version = Native.GetClipboardSequenceNumber();
        using var prepared = new ClipboardFormats.PreparedWrite(formats);
        var written = await prepared.WriteAsync(keys.Handle, version, cancellation.ThrowIfCancellationRequested);
        monitor.OwnWrite(written);
    }

    internal async Task<ClipboardPayload> PrepareAsync(string[] ids, bool plain, bool drag, long generation)
    {
        return await Task.Run(() =>
        {
            // Only a single formatted item can contribute RTF or HTML.
            var omitRich = plain || ids.Length > 1;
            var items = ids.Select(id => engine.Detail(id, omitRich)).ToArray();
            var payload = ClipboardPayload.Prepare(items, plain, drag);
            try
            {
                var live = engine.Live(ids).ToHashSet();
                if (ids.Any(id => !live.Contains(id)) || engine.State().ClearGeneration != generation)
                    throw new InvalidOperationException("此项已失效。");
                return payload;
            }
            catch { payload.Dispose(); throw; }
        });
    }

    // A slow editor can have its own foreground window back before it has
    // restored keyboard focus. Never extend the wait for an unrelated window.
    internal static async Task<PasteFocus> WaitForFocusAsync(Func<PasteFocus> inspect, Func<bool> valid)
    {
        var started = Environment.TickCount64;
        while (valid())
        {
            var focus = inspect();
            if (focus is not (PasteFocus.Switching or PasteFocus.Restoring)) return focus;
            var budget = focus == PasteFocus.Restoring ? 600 : 150;
            if (Environment.TickCount64 - started >= budget) return focus;
            await Task.Delay(8);
        }
        return PasteFocus.Changed;
    }

    // Dismiss is only supplied for a history operation. Stack never activates its
    // window, and must keep the same focused control throughout the entire send.
    public async Task<DeliveryResult> SendAsync(string[] ids, bool plain, bool copyOnly, PasteTarget target,
                                                Func<bool> current, Action? dismiss = null, ModifierKeys quickKeys = ModifierKeys.None)
    {
        if (Busy) throw new InvalidOperationException("正在准备上一条内容。");
        var stack = dismiss == null;
        var initial = state();
        var modifiers = quickKeys;
        if (plain) modifiers |= Preferences.Modifier(initial.Settings.PlainTextKey);
        var shortcut = new PasteShortcut(stack ? ModifierKeys.None : modifiers);
        var version = Native.GetClipboardSequenceNumber();
        Busy = true;
        try
        {
            if (stack && !monitor.CaughtUp) throw new InvalidOperationException("正在收集，请稍后重试。");
            using var payload = await PrepareAsync(ids, plain || initial.Settings.AlwaysPastePlainText, false, initial.ClearGeneration);
            copyOnly |= state().Settings.CopyOnly;
            if (stack && !copyOnly && !await shortcut.WaitForReleaseAsync())
                throw new InvalidOperationException("请松开快捷键后重试。");
            bool Valid()
            {
                var latest = state();
                return current() && initial.ClearGeneration == latest.ClearGeneration && (!stack || !latest.Paused) &&
                    initial.Settings.AlwaysPastePlainText == latest.Settings.AlwaysPastePlainText &&
                    (copyOnly || !latest.Settings.CopyOnly);
            }
            void ValidateWrite()
            {
                if (!Valid()) throw new OperationCanceledException();
                if (stack && !copyOnly && !target.StillFocused)
                    throw new InvalidOperationException("输入位置已改变，请重试。");
            }

            var written = await payload.WriteAsync(keys.Handle, version, ValidateWrite);
            payload.HandedOff();
            monitor.OwnWrite(written);
            dismiss?.Invoke();
            if (copyOnly) return DeliveryResult.Copied;
            void CheckClipboard()
            {
                if (Native.GetClipboardSequenceNumber() != written)
                    throw new InvalidOperationException("剪贴板已更改，请重试。");
            }
            if (!stack)
            {
                if (!await shortcut.WaitForReleaseAsync()) return DeliveryResult.ShortcutHeld;
                var focus = await WaitForFocusAsync(target.Inspect, () => { CheckClipboard(); return Valid(); });
                if (focus == PasteFocus.Unavailable) return DeliveryResult.Manual;
                if (focus == PasteFocus.Changed) return DeliveryResult.TargetChanged;
                if (focus != PasteFocus.Ready) return DeliveryResult.FocusTimeout;
            }
            CheckClipboard();
            if (!target.StillFocused || !Valid()) return DeliveryResult.TargetChanged;
            // Let the injected Ctrl+V reach the target, not our own Stack hotkey.
            keys.Remove(Gesture.Next);
            if (!shortcut.Send()) return DeliveryResult.InputFailed;
            await Task.Delay(35);
            try { await Task.Run(() => engine.Pasted(ids)); }
            catch (Exception ex) { Trace.WriteLine($"Could not update recency ({ex.GetType().Name})"); }
            Pasted?.Invoke();
            return DeliveryResult.Sent;
        }
        finally
        {
            Busy = false;
            Finished?.Invoke();
        }
    }
}
