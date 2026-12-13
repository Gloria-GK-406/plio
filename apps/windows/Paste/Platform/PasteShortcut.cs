using System.Runtime.InteropServices;

namespace Paste;

internal readonly struct PasteShortcut(ModifierKeys gesture, Func<int, bool> down, Func<PasteShortcut.Input[], uint> send)
{
    private const ushort Shift = 0x10, Control = 0x11, Alt = 0x12, V = 0x56, LeftWin = 0x5B, RightWin = 0x5C;
    private const ushort LeftShift = 0xA0, RightShift = 0xA1, LeftAlt = 0xA4, RightAlt = 0xA5;
    private const uint Extended = 1, KeyUp = 2, ScanCode = 8;

    // INPUT includes a union whose largest member on x64 is MOUSEINPUT.
    [StructLayout(LayoutKind.Explicit, Size = 40)]
    internal struct Input
    {
        [FieldOffset(0)] public uint Type;
        [FieldOffset(8)] public ushort Key;
        [FieldOffset(10)] public ushort Scan;
        [FieldOffset(12)] public uint Flags;
    }

    [DllImport("user32")] private static extern uint SendInput(uint count, [In] Input[] input, int size);

    public PasteShortcut(ModifierKeys gesture) : this(gesture, Native.Down,
        events => SendInput((uint)events.Length, events, Marshal.SizeOf<Input>())) { }

    // Only neutralize modifiers belonging to the initiating gesture. In
    // particular, a newly pressed Alt or the Stack hotkey must not slip through.
    private bool Blocked => ((gesture & ModifierKeys.Shift) == 0 && down(Shift)) ||
        ((gesture & ModifierKeys.Alt) == 0 && down(Alt)) || down(LeftWin) || down(RightWin) || down(V);

    public async Task<bool> WaitForReleaseAsync()
    {
        var deadline = Environment.TickCount64 + 1800;
        while (Blocked)
        {
            if (Environment.TickCount64 >= deadline) return false;
            await Task.Delay(10);
        }
        return true;
    }

    private static Input Key(ushort key, bool up = false) => new() { Type = 1, Key = key, Flags = up ? KeyUp : 0 };
    private static Input PhysicalKey(ushort scan, bool up, bool extended = false) =>
        new() { Type = 1, Scan = scan, Flags = ScanCode | (up ? KeyUp : 0) | (extended ? Extended : 0) };

    private readonly record struct Held(bool Ctrl, bool LShift, bool RShift, bool LAlt, bool RAlt)
    {
        public bool HasShift => LShift || RShift;
        public bool HasAlt => LAlt || RAlt;
    }

    private Held Modifiers() => new(down(Control), down(LeftShift), down(RightShift), down(LeftAlt), down(RightAlt));

    private static Input[] PasteInputs(Held held)
    {
        // Keep Ctrl down across both Alt transitions so the target never
        // receives a bare Alt tap (menu activation). Right Alt is extended.
        const ushort leftScan = 0x2A, rightScan = 0x36, altScan = 0x38;
        var events = new List<Input>(12);
        if (held.HasAlt && !held.Ctrl) events.Add(Key(Control));
        if (held.LAlt) events.Add(PhysicalKey(altScan, true));
        if (held.RAlt) events.Add(PhysicalKey(altScan, true, extended: true));
        if (held.LShift) events.Add(PhysicalKey(leftScan, true));
        if (held.RShift) events.Add(PhysicalKey(rightScan, true));
        if (!held.HasAlt && !held.Ctrl) events.Add(Key(Control));
        events.Add(Key(V));
        events.Add(Key(V, true));
        if (!held.HasAlt && !held.Ctrl) events.Add(Key(Control, true));
        if (held.RShift) events.Add(PhysicalKey(rightScan, false));
        if (held.LShift) events.Add(PhysicalKey(leftScan, false));
        if (held.RAlt) events.Add(PhysicalKey(altScan, false, extended: true));
        if (held.LAlt) events.Add(PhysicalKey(altScan, false));
        if (held.HasAlt && !held.Ctrl) events.Add(Key(Control, true));
        return [.. events];
    }

    public bool Send()
    {
        // Sample after focus restoration and recheck immediately before SendInput.
        // Rebuild once if the user released a modifier while we built the batch.
        for (int attempt = 0; attempt < 2; attempt++)
        {
            var held = Modifiers();
            var events = PasteInputs(held);
            if (Blocked) return false;
            if (down(Shift) != held.HasShift || down(Alt) != held.HasAlt || Modifiers() != held) continue;

            var sent = (int)send(events);
            if (sent == events.Length) return true;
            // Never repeat the command on partial input. Release only keys we pressed.
            if (sent > 0)
            {
                var releases = events.Skip(sent).Where(e => e.Flags == KeyUp &&
                    events.Take(sent).Any(p => p.Key == e.Key)).ToArray();
                if (releases.Length != 0) send(releases);
            }
            return false;
        }
        return false;
    }
}
