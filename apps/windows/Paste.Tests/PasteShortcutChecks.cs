using System.Runtime.InteropServices;
using System.Windows.Input;

namespace Paste.Tests;

internal static partial class Program
{
    private static void PasteShortcutChecks()
    {
        const int shift = 0x10, ctrl = 0x11, v = 0x56, left = 0xA0, right = 0xA1;
        const int alt = 0x12, leftAlt = 0xA4, rightAlt = 0xA5;
        var held = new HashSet<int>();
        bool Down(int key) => key switch
        {
            shift => held.Contains(left) || held.Contains(right),
            alt => held.Contains(leftAlt) || held.Contains(rightAlt),
            _ => held.Contains(key)
        };
        int batches = 0, commands = 0;
        uint Send(PasteShortcut.Input[] inputs)
        {
            batches++;
            foreach (var input in inputs)
            {
                Check(input.Type == 1 && input.Flags is 0 or 2 or 8 or 9 or 10 or 11, "keyboard INPUT flags");
                int key = input.Flags < 8 ? input.Key : input.Scan switch
                {
                    0x2A => left, 0x36 => right, 0x38 => (input.Flags & 1) == 0 ? leftAlt : rightAlt,
                    _ => throw new Exception("Unexpected scan code")
                };
                if (key is leftAlt or rightAlt) Check(held.Contains(ctrl), "no bare Alt tap for the target menu");
                if ((input.Flags & 2) != 0) Check(held.Remove(key), "only release held keys");
                else
                {
                    if (key == v)
                    {
                        Check(held.SetEquals([ctrl]), "target receives Ctrl+V without Shift or Alt");
                        commands++;
                    }
                    Check(held.Add(key), "no duplicate key down");
                }
            }
            return (uint)inputs.Length;
        }

        Check(Marshal.SizeOf<PasteShortcut.Input>() == 40, "x64 INPUT size");
        var plain = new PasteShortcut(ModifierKeys.Shift, Down, Send);
        var regular = new PasteShortcut(ModifierKeys.None, Down, Send);
        foreach (int[] modifiers in new int[][] { [], [ctrl], [left], [right], [ctrl, right], [left, right] })
        {
            held = [.. modifiers];
            batches = commands = 0;
            var ready = plain.WaitForReleaseAsync();
            Check(ready.IsCompletedSuccessfully && ready.Result, "plain history never waits for Shift");
            Check(plain.Send() && batches == 1 && commands == 1 && held.SetEquals(modifiers),
                "single batch pastes once and restores left/right modifiers");
        }
        foreach (int[] modifiers in new int[][] { [leftAlt], [rightAlt], [ctrl, leftAlt], [leftAlt, right],
                     [rightAlt, left], [leftAlt, rightAlt, left, right] })
        {
            held = [.. modifiers];
            batches = commands = 0;
            var mask = ModifierKeys.Alt | (Down(shift) ? ModifierKeys.Shift : ModifierKeys.None);
            var quick = new PasteShortcut(mask, Down, Send);
            var ready = quick.WaitForReleaseAsync();
            Check(ready.IsCompletedSuccessfully && ready.Result, "Alt+digit does not wait for release");
            Check(quick.Send() && batches == 1 && commands == 1 && held.SetEquals(modifiers),
                "quick paste restores only the held sides of Shift and Alt");
        }
        foreach (var key in new[] { leftAlt, 0x5B, 0x5C, v, left })
        {
            held = [key];
            var shortcut = key == left ? regular : plain;
            var wait = shortcut.WaitForReleaseAsync();
            Check(!wait.IsCompleted && !shortcut.Send(), "wait for unsafe chord, including Stack V");
            held.Clear();
            Until(() => wait.IsCompletedSuccessfully && wait.Result, "resume when blocking key released");
        }

        held = [left];
        var fast = plain.WaitForReleaseAsync();
        held.Clear(); // Simulate releasing Shift while the target regains focus.
        Check(fast.IsCompletedSuccessfully && plain.Send() && held.Count == 0, "do not restore a released modifier");
        held.Add(right);
        bool ReleaseDuringBuild(int key)
        {
            if (key == shift) held.Clear();
            return Down(key);
        }
        var releasing = new PasteShortcut(ModifierKeys.Shift, ReleaseDuringBuild, Send);
        batches = 0;
        Check(releasing.Send() && batches == 1 && held.Count == 0, "rebuild after Shift released before SendInput");
        Check(regular.Send() && held.Count == 0, "ordinary paste still works");
        held.Add(leftAlt);
        Check(!plain.Send(), "cancel if Alt pressed during focus restoration");
        held.Clear();
        var blocked = new PasteShortcut(ModifierKeys.Shift, Down, _ => 0);
        Check(!blocked.Send(), "failed input falls back to manual paste");
        int attempts = 0;
        var partial = new PasteShortcut(ModifierKeys.Shift, Down, input => Send(++attempts == 1 ? input[..2] : input));
        commands = 0;
        Check(!partial.Send() && attempts == 2 && commands == 1 && held.Count == 0, "partial input only releases our keys");
        Console.WriteLine("PASS  Ctrl+V, held Alt/Shift, blocked chords and incomplete input (simulated)");
    }
}
