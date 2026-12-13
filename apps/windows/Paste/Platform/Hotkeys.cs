using System.Windows.Interop;

namespace Paste;

internal readonly record struct Shortcut(ModifierKeys Modifiers, Key Key)
{
    internal const string PasteAll = "Ctrl+Alt+Shift+V";

    public static Shortcut Parse(string value)
    {
        var parts = value.Split('+', StringSplitOptions.TrimEntries);
        ModifierKeys modifiers = 0;
        foreach (var part in parts[..^1])
        {
            var key = part.ToLowerInvariant() switch
            {
                "ctrl" => ModifierKeys.Control,
                "alt" => ModifierKeys.Alt,
                "shift" => ModifierKeys.Shift,
                "win" => ModifierKeys.Windows,
                _ => throw new ArgumentException("无法识别快捷键。")
            };
            if ((modifiers & key) != 0) throw new ArgumentException("请勿重复使用修饰键。");
            modifiers |= key;
        }
        Key? main = parts[^1] switch
        {
            [var digit] when char.IsAsciiDigit(digit) => Key.D0 + (digit - '0'),
            var key when Enum.TryParse<Key>(key, true, out var parsed) => parsed,
            _ => null
        };
        return FromKeys(modifiers, main ?? Key.None);
    }

    public static Shortcut FromKeys(ModifierKeys modifiers, Key key)
    {
        if ((modifiers & (ModifierKeys.Control | ModifierKeys.Alt | ModifierKeys.Windows)) == 0 ||
            key is not (>= Key.A and <= Key.Z or >= Key.D0 and <= Key.D9 or >= Key.F1 and <= Key.F24
                        or Key.Space or Key.Enter or Key.Tab))
            throw new ArgumentException("请使用 Ctrl、Alt 或 Win 搭配字母、数字、功能键、空格、Tab 或回车。");
        if (modifiers == ModifierKeys.Control && key is Key.C or Key.V or Key.X)
            throw new ArgumentException("请保留系统的复制、粘贴和剪切快捷键。");
        return new(modifiers, key);
    }

    public override string ToString()
    {
        var names = new List<string>();
        if (Modifiers.HasFlag(ModifierKeys.Control)) names.Add("Ctrl");
        if (Modifiers.HasFlag(ModifierKeys.Alt)) names.Add("Alt");
        if (Modifiers.HasFlag(ModifierKeys.Shift)) names.Add("Shift");
        if (Modifiers.HasFlag(ModifierKeys.Windows)) names.Add("Win");
        names.Add(Key is >= Key.D0 and <= Key.D9 ? (Key - Key.D0).ToString() : Key.ToString());
        return string.Join('+', names);
    }
}

internal enum Gesture { History, Stack, Next, All }

internal sealed class Hotkeys : IDisposable
{
    private readonly HwndSource source;
    private readonly Dictionary<Gesture, (int Id, Shortcut Key)> active = [];
    private int nextId;
    public nint Handle => source.Handle;
    public bool Has(Gesture action) => active.ContainsKey(action);
    public string? Binding(Gesture action) => active.TryGetValue(action, out var registered)
        ? registered.Key.ToString() : null;
    public event Action<Gesture>? Invoked;
    public event Action? ClipboardChanged;

    public Hotkeys()
    {
        source = new HwndSource(new HwndSourceParameters("Paste.Events")
        {
            ParentWindow = -3,
            WindowStyle = 0,
            Width = 0,
            Height = 0
        });
        source.AddHook(Receive);
        if (!Native.AddClipboardFormatListener(Handle))
            throw new InvalidOperationException("无法监听系统剪贴板。");
    }

    public bool Register(Gesture action, Shortcut key)
    {
        if (active.TryGetValue(action, out var existing) && existing.Key == key) return true;
        var id = nextId = nextId % 0xBFFF + 1;
        while (active.Values.Any(v => v.Id == id)) id = nextId = nextId % 0xBFFF + 1;
        // WPF ModifierKeys uses the same bit positions as MOD_*. MOD_NOREPEAT
        // prevents a held V from draining the queue.
        if (!Native.RegisterHotKey(Handle, id, (uint)key.Modifiers | 0x4000, (uint)KeyInterop.VirtualKeyFromKey(key.Key)))
            return false;
        Remove(action);
        active.Add(action, (id, key));
        return true;
    }

    public void Remove(Gesture action)
    {
        if (active.Remove(action, out var value)) Native.UnregisterHotKey(Handle, value.Id);
    }

    private nint Receive(nint hwnd, int message, nint w, nint l, ref bool handled)
    {
        if (message == 0x031D) // WM_CLIPBOARDUPDATE
            ClipboardChanged?.Invoke();
        if (message == 0x0312) // WM_HOTKEY
        {
            foreach (var (action, item) in active)
            {
                if (item.Id != (int)w) continue;
                handled = true;
                Invoked?.Invoke(action);
                break;
            }
        }
        return 0;
    }

    public void Dispose()
    {
        foreach (var action in active.Keys.ToArray()) Remove(action);
        Native.RemoveClipboardFormatListener(Handle);
        source.Dispose();
    }
}
