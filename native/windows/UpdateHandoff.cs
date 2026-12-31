using System.Diagnostics;
using System.Globalization;
using Microsoft.UI.Xaml;

namespace Zvukopis;

/// The signed setup executable doubles as the out-of-process update monitor.
internal static class UpdateHandoff
{
    private const string Prefix = @"Local\ru.zvukopis.windows.";
    private const string Probe = "--zv-update=";
    internal static bool RolledBack => Environment.GetCommandLineArgs().Contains("--zv-rollback");

    internal static async Task Install(string library, string version, Func<bool> canClose)
    {
        var install = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Programs", "Zvukopis");
        var live = Path.Combine(install, "app");
        var updates = Path.Combine(library, "Updates");
        var package = Path.Combine(updates, $"Zvukopis-{version}-windows-x64.exe");
        if (!Version.TryParse(version, out var parsed) || parsed.Revision >= 0 ||
            parsed.Build < 0 || parsed.ToString() != version ||
            !string.Equals(Path.TrimEndingDirectorySeparator(AppContext.BaseDirectory), live,
                StringComparison.OrdinalIgnoreCase) || !File.Exists(Path.Combine(live, ".zvukopis")) ||
            new[] { install, live, updates, package }.Any(path =>
                File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint)))
            throw new InvalidOperationException();

        // Prevent replacement between the worker's pinned signature, target,
        // version, size and SHA-256 checks and CreateProcess on this exact file.
        using var pinned = File.Open(package, FileMode.Open, FileAccess.Read, FileShare.Read);
        var verified = await DesktopWorker.RunAsync<string>(library, new
        {
            action = "install_update", confirmed = true, version
        });
        if (!string.Equals(Path.GetFullPath(verified), Path.GetFullPath(package), StringComparison.OrdinalIgnoreCase)
            || !canClose()) throw new InvalidOperationException();

        var pid = Environment.ProcessId.ToString(CultureInfo.InvariantCulture);
        using var ready = new EventWaitHandle(false, EventResetMode.ManualReset,
            Prefix + "setup." + pid, out var freshReady);
        using var commit = new EventWaitHandle(false, EventResetMode.ManualReset,
            Prefix + "commit." + pid, out var freshCommit);
        if (!freshReady || !freshCommit) throw new InvalidOperationException();

        using var setup = Process.Start(new ProcessStartInfo(package)
        {
            UseShellExecute = false, WorkingDirectory = install,
            ArgumentList = { "/S", "/ZVUPDATE=" + pid }
        }) ?? throw new IOException();
        var clock = Stopwatch.StartNew();
        while (!ready.WaitOne(0))
        {
            if (setup.HasExited || clock.Elapsed >= TimeSpan.FromSeconds(60))
                throw new IOException();
            await Task.Delay(100);
        }

        // Check again after asynchronous verification and initialization.
        // A canceled close must not authorize a later, unrelated exit.
        if (!canClose() || App.RootWindow is not { } window || setup.HasExited)
            throw new InvalidOperationException();
        var closed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        void Confirm(object? sender, WindowEventArgs args)
        {
            commit.Set();
            closed.TrySetResult();
        }
        window.Closed += Confirm;
        try
        {
            window.CloseForUpdate();
            await closed.Task.WaitAsync(TimeSpan.FromSeconds(10));
        }
        finally { window.Closed -= Confirm; }
    }

    internal static void NotifyReady()
    {
        var arg = Environment.GetCommandLineArgs().FirstOrDefault(s => s.StartsWith(Probe, StringComparison.Ordinal));
        if (arg == null || !uint.TryParse(arg.AsSpan(Probe.Length), NumberStyles.None, CultureInfo.InvariantCulture,
            out var pid)) return;
        if (!EventWaitHandle.TryOpenExisting(Prefix + "launch." + pid.ToString(CultureInfo.InvariantCulture),
            out var receipt)) return;
        App.Trace("update-ready");
        using (receipt) receipt.Set();
    }
}
