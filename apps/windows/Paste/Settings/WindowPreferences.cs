using System.Text.Json;

namespace Paste;

// Windows presentation choices stay alongside the profile's window placement.
// They do not alter the shared engine's settings or the Windows user profile.
internal sealed record WindowPreferences(string Theme = "system", int Acrylic = 76, bool Animations = true,
                                         int PanelHeight = HistoryWindow.PanelHeight)
{
    private const string FileName = "appearance.json";

    public static WindowPreferences Load(string directory)
    {
        try
        {
            var prefs = JsonSerializer.Deserialize<WindowPreferences>(File.ReadAllText(Path.Combine(directory, FileName)));
            if (prefs is { Theme: "light" or "dark" or "system", Acrylic: >= 0 and <= 100 }) return prefs;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { }
        return new();
    }

    public async Task SaveAsync(string directory)
    {
        string path = Path.Combine(directory, FileName);
        string stage = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            await File.WriteAllTextAsync(stage, JsonSerializer.Serialize(this));
            File.Move(stage, path, overwrite: true);
        }
        finally { File.Delete(stage); }
    }
}
