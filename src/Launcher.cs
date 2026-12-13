using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Windows.Forms;

internal static class Launcher
{
    [STAThread]
    private static int Main(string[] args)
    {
        bool restore = args.Length == 1 && args[0] == "--restore";
        if (args.Length != 0 && !restore)
        {
            ShowError("Неизвестный параметр запуска.");
            return 1;
        }

        string staging = null;
        try
        {
            // Keep elevated scripts and binaries inside a Windows-protected directory.
            string programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            // Child paths below are limited to the bundled files.
            staging = Path.Combine(programFiles, "HappBridge-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(staging);
            Unpack(staging);

            string shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            string script = Path.Combine(staging, @"src\HappBridge.ps1");
            var start = new ProcessStartInfo(shell)
            {
                Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"" +
                    (restore ? " -Restore" : ""),
                WorkingDirectory = staging,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using (Process app = Process.Start(start))
            {
                app.WaitForExit();
                if (app.ExitCode != 0)
                    ShowError("Приложение завершилось с кодом " + app.ExitCode + ".");
                return app.ExitCode;
            }
        }
        catch (Exception failure)
        {
            ShowError("Не удалось запустить Happ Bridge. " + failure.Message);
            return 1;
        }
        finally
        {
            if (staging != null)
                CleanUp(staging);
        }
    }

    private static readonly string[] BundledFiles =
    {
        "HappGuard.exe", "engine/sing-box.exe", "engine/libcronet.dll", "engine/LICENSE",
        "src/HappBridge.ps1", "src/Tunnel.json", "src/HappBridge.ico"
    };

    private static void Unpack(string staging)
    {
        using (Stream resource = Assembly.GetExecutingAssembly().GetManifestResourceStream("HappBridge.payload"))
        using (var payload = new ZipArchive(resource, ZipArchiveMode.Read))
        {
            foreach (string name in BundledFiles)
            {
                ZipArchiveEntry entry = payload.GetEntry(name);
                if (entry == null)
                    throw new InvalidDataException("В сборке отсутствует " + name + ".");
                string destination = Path.Combine(staging, name);
                Directory.CreateDirectory(Path.GetDirectoryName(destination));
                using (Stream input = entry.Open())
                using (var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write))
                    input.CopyTo(output);
            }
        }
    }

    private static void CleanUp(string staging)
    {
        foreach (string name in BundledFiles)
            TryCleanup(() => File.Delete(Path.Combine(staging, name)));
        foreach (string folder in new[] { "engine", "src", "" })
            TryCleanup(() => Directory.Delete(Path.Combine(staging, folder)));
    }

    private static void TryCleanup(Action action)
    {
        try { action(); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static void ShowError(string message)
    {
        MessageBox.Show(message, "Happ Bridge", MessageBoxButtons.OK, MessageBoxIcon.Error);
    }
}
