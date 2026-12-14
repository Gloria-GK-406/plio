using System.Security.Cryptography;
using System.Text;

namespace Paste;

public partial class App : Application
{
    private DesktopHost? host;
    private Mutex? instance;
    private EventWaitHandle? signal, settingsSignal;
    private RegisteredWaitHandle? waiter, settingsWaiter;

    internal static string DefaultDirectory(string root)
    {
        var current = Path.Combine(root, "Plio");
        var legacy = Path.Combine(root, "Paste");
        return !Directory.Exists(current) && File.Exists(Path.Combine(legacy, "paste.sqlite3"))
            ? legacy : current;
    }

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        try
        {
            var index = Array.IndexOf(e.Args, "--data-dir");
            if (index >= 0 && (index + 1 >= e.Args.Length || string.IsNullOrWhiteSpace(e.Args[index + 1])))
                throw new ArgumentException("请在 --data-dir 后指定独立数据目录。");
            var folder = Path.TrimEndingDirectorySeparator(Path.GetFullPath(index < 0
                ? DefaultDirectory(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData))
                : e.Args[index + 1]));
            // Keep the same per-profile mutex as older builds sharing this directory.
            var id = "Local\\Paste-" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(folder.ToUpperInvariant())));
            instance = new Mutex(false, id, out var primary);
            signal = new EventWaitHandle(false, EventResetMode.AutoReset, id + "-show");
            settingsSignal = new EventWaitHandle(false, EventResetMode.AutoReset, id + "-settings");
            var settings = e.Args.Contains("--settings");
            var show = e.Args.Contains("--show") || !e.Args.Contains("--background");
            if (!primary)
            {
                if (settings) settingsSignal.Set();
                else if (show) signal.Set();
                Shutdown();
                return;
            }

            Appearance.Apply();
            host = new DesktopHost(new Engine(folder));
            host.Start();
            waiter = ThreadPool.RegisterWaitForSingleObject(signal, (_, _) =>
                Dispatcher.BeginInvoke(() => host?.ShowPanel()), null, Timeout.Infinite, false);
            settingsWaiter = ThreadPool.RegisterWaitForSingleObject(settingsSignal, (_, _) =>
                Dispatcher.BeginInvoke(() => host?.ShowSettings()), null, Timeout.Infinite, false);
            if (settings) host.ShowSettings();
            else if (show) host.ShowPanel();
        }
        catch (Exception error)
        {
            MessageBox.Show("无法启动 Plio。已有历史不会被重置。\n\n" + error.Message,
                "Plio", MessageBoxButton.OK, MessageBoxImage.Error);
            Shutdown(1);
        }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        waiter?.Unregister(null);
        settingsWaiter?.Unregister(null);
        host?.Dispose();
        host = null;
        signal?.Dispose();
        settingsSignal?.Dispose();
        instance?.Dispose();
        base.OnExit(e);
    }
}
