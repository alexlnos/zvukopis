using System.Runtime.InteropServices;
using System.Text;

namespace Zvukopis;

/// <summary>Owns native handles. Every JSON string is freed by the allocator that created it.</summary>
internal static partial class NativeCore
{
    private const string Library = "zvuk_ffi";

    [LibraryImport(Library, EntryPoint = "zvuk_store_open", StringMarshalling = StringMarshalling.Utf8)]
    internal static partial nint Open(string root);
    [LibraryImport(Library, EntryPoint = "zvuk_store_close")]
    internal static partial void Close(nint store);
    [LibraryImport(Library, EntryPoint = "zvuk_store_library")]
    private static partial nint LibraryJson(nint store);
    [LibraryImport(Library, EntryPoint = "zvuk_store_save", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint Save(nint store, string json);
    [LibraryImport(Library, EntryPoint = "zvuk_string_free")]
    private static partial void Free(nint value);
    [LibraryImport(Library, EntryPoint = "zvuk_core_abi_version")]
    internal static partial uint AbiVersion();
    [LibraryImport(Library, EntryPoint = "zvuk_models", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint Catalog(string root);
    [LibraryImport(Library, EntryPoint = "zvuk_speakers", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint AnalyzeSpeakers(string root, string snapshot);
    [LibraryImport(Library, EntryPoint = "zvuk_install_model", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint InstallModel(string root, string model, nint callback);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate int Progress(ulong bytes, ulong total);

    internal static string Models(string root) => Take(Catalog(root));
    internal static string Speakers(string root, string snapshot) => Take(AnalyzeSpeakers(root, snapshot));
    internal static string Download(string root, string model, Progress progress)
    {
        try { return Take(InstallModel(root, model, Marshal.GetFunctionPointerForDelegate(progress))); }
        finally { GC.KeepAlive(progress); }
    }

    private static string Take(nint value)
    {
        try { return Marshal.PtrToStringUTF8(value) ?? throw new InvalidDataException("Empty core response"); }
        finally { Free(value); }
    }

    [LibraryImport(Library, EntryPoint = "zvuk_transcript_edit", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint TranscriptEdit(string snapshot, string command);
    [LibraryImport(Library, EntryPoint = "zvuk_export", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint ExportText(string snapshot, string options);

    [LibraryImport(Library, EntryPoint = "zvuk_process_file", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint ProcessFile(
        string source,
        string modelPath,
        string language,
        string model,
        string root,
        string id);

    internal static string Edit(string snapshot, string command)
    {
        var value = TranscriptEdit(snapshot, command);
        try { return Marshal.PtrToStringUTF8(value) ?? throw new InvalidDataException("Empty core response"); }
        finally { Free(value); }
    }

    internal static string Export(string snapshot, string options)
    {
        var value = ExportText(snapshot, options);
        try { return Marshal.PtrToStringUTF8(value) ?? throw new InvalidDataException("Empty core response"); }
        finally { Free(value); }
    }

    internal static string Process(
        string source,
        string modelPath,
        string language,
        string model,
        string root,
        string id)
    {
        var value = ProcessFile(source, modelPath, language, model, root, id);
        try { return Marshal.PtrToStringUTF8(value) ?? throw new InvalidDataException("Empty core response"); }
        finally { Free(value); }
    }

    internal static string Read(nint store)
    {
        var value = LibraryJson(store);
        try { return Marshal.PtrToStringUTF8(value) ?? throw new InvalidDataException("Empty core response"); }
        finally { Free(value); }
    }
    internal static string Write(nint store, string json)
    {
        var value = Save(store, json);
        try { return Marshal.PtrToStringUTF8(value) ?? throw new InvalidDataException("Empty core response"); }
        finally { Free(value); }
    }
}

internal sealed class LibraryOpenException(string reason) : IOException(reason)
{
    internal const string Index = "Не удалось прочитать индекс Library.json. Проверьте формат файла или восстановите резервную копию.";
    private const string Denied = "Нет доступа к медиатеке. Проверьте права на папку и файл Library.json.";
    private const string Folder = "Папка медиатеки недоступна. Проверьте путь и подключение диска.";

    // ABI 1 returns a null handle without the underlying I/O error. Probe
    // the same paths read-only, without loading a second copy of the index.
    internal static string Diagnose(string root)
    {
        try
        {
            var models = Path.Combine(root, "Models");
            if (!Directory.Exists(models))
            {
                var driveRoot = Path.GetPathRoot(Path.GetFullPath(root));
                if (!string.IsNullOrEmpty(driveRoot) && Path.IsPathFullyQualified(driveRoot)
                    && !driveRoot.StartsWith(@"\\", StringComparison.Ordinal))
                {
                    var drive = new DriveInfo(driveRoot);
                    if (drive.IsReady && drive.AvailableFreeSpace == 0)
                        return "Недостаточно места для открытия медиатеки. Освободите место на диске.";
                }
                if ((File.GetAttributes(root) & FileAttributes.Directory) == 0 || File.Exists(models)) return Folder;
                return Denied;
            }
            var path = Path.Combine(root, "Library.json");
            if ((File.GetAttributes(path) & FileAttributes.Directory) != 0) return Index;
            using var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            return Index;
        }
        catch (UnauthorizedAccessException) { return Denied; }
        catch (IOException e) when ((e.HResult & 0xffff) == 19)
        {
            return "Медиатека на диске только для чтения. Проверьте возможность записи в папку.";
        }
        catch (Exception) { return Folder; }
    }
}

internal sealed class CoreStore : IDisposable
{
    private nint handle;
    public CoreStore(string root)
    {
        if (NativeCore.AbiVersion() != 1) throw new InvalidOperationException("Incompatible core ABI");
        handle = NativeCore.Open(root);
        if (handle == 0) throw new LibraryOpenException(LibraryOpenException.Diagnose(root));
    }
    public string Read() => NativeCore.Read(handle);
    public string Write(string json) => NativeCore.Write(handle, json);
    public void Dispose()
    {
        if (handle != 0) NativeCore.Close(handle);
        handle = 0;
        GC.SuppressFinalize(this);
    }
    ~CoreStore() { Dispose(); }
}
