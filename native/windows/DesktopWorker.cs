using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Zvukopis;

internal static class DesktopWorker
{
    private static readonly JsonSerializerOptions Options = new() { DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull };

    private static async Task<string> ReadProgress(StreamReader source, Action<JsonElement> progress)
    {
        string result = "";
        Exception? failed = null;
        while (await source.ReadLineAsync().ConfigureAwait(false) is { } line)
        {
            // Drain the pipe through EOF even if the callback fails.
            if (failed != null || line.Length == 0) continue;
            try
            {
                using var message = JsonDocument.Parse(line);
                if (message.RootElement.TryGetProperty("progress", out var part))
                    progress(part.Clone());
                else result = line;
            }
            catch (Exception error) { failed = error; }
        }
        if (failed != null) throw failed;
        return result;
    }

    internal static async Task<T> RunAsync<T>(string root, object input, CancellationToken cancel = default,
        Action<JsonElement>? progress = null)
    {
        var temp = Directory.CreateTempSubdirectory("zvuk-");
        var info = new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, "zvuk-worker.exe"))
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true,
            RedirectStandardError = true, StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = Encoding.UTF8,
            WorkingDirectory = temp.FullName
        };
        info.Environment["ZVUKOPIS_LIBRARY"] = root;
        info.Environment["TEMP"] = info.Environment["TMP"] = temp.FullName;
        using var process = new Process { StartInfo = info };
        try
        {
            cancel.ThrowIfCancellationRequested();
            if (!process.Start()) throw new IOException("Не удалось запустить обработку.");
            using var registration = cancel.Register(() =>
            {
                try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
                catch (InvalidOperationException) { }
                catch (System.ComponentModel.Win32Exception) { }
            });
            var output = progress == null ? process.StandardOutput.ReadToEndAsync() :
                ReadProgress(process.StandardOutput, progress);
            var errors = process.StandardError.BaseStream.CopyToAsync(Stream.Null);
            await process.StandardInput.WriteAsync(JsonSerializer.Serialize(input, Options)).ConfigureAwait(false);
            process.StandardInput.Close();
            await process.WaitForExitAsync().ConfigureAwait(false);
            await errors.ConfigureAwait(false);
            cancel.ThrowIfCancellationRequested();
            if (process.ExitCode != 0) throw new IOException("Рабочий процесс завершился без результата.");
            using var reply = JsonDocument.Parse(await output.ConfigureAwait(false));
            var value = reply.RootElement;
            if (!value.GetProperty("ok").GetBoolean()) throw new IOException(value.GetProperty("error").GetString());
            return value.GetProperty("value").Deserialize<T>(Options) ?? throw new IOException("Пустой ответ.");
        }
        finally
        {
            try { temp.Delete(true); } catch (IOException) { }
        }
    }
}
