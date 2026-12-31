using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;

namespace Zvukopis;

// Windows may decline a Recycle Bin operation (policy, quotas, offline
// drives). A temporary NTFS hard link keeps the original recoverable until
// the shell positively identifies an item in the Recycle Bin.
internal static class RecycleOriginal
{
    internal static bool Supported(string file)
    {
        try
        {
            if (!Path.IsPathFullyQualified(file) || file.StartsWith(@"\\") || !File.Exists(file)) return false;
            var drive = new DriveInfo(Path.GetPathRoot(file)!);
            if (drive.DriveType != DriveType.Fixed || drive.DriveFormat != "NTFS") return false;
            for (FileSystemInfo? info = new FileInfo(file); info != null;
                info = info is FileInfo f ? f.Directory : ((DirectoryInfo)info).Parent)
                if ((info.Attributes & FileAttributes.ReparsePoint) != 0) return false;
            return true;
        }
        catch { return false; }
    }

    internal static Task MoveAsync(string file, FileIdentity expected)
    {
        var result = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try { Move(file, expected); result.TrySetResult(); }
            catch (Exception error) { result.TrySetException(error); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return result.Task;
    }

    private static void Move(string file, FileIdentity expected)
    {
        if (!Supported(file)) throw new IOException(Ui.T("Для этого файла безопасная Корзина недоступна."));
        string guard = Path.Combine(Path.GetDirectoryName(file)!, $".zv-restore-{Guid.NewGuid():N}{Path.GetExtension(file)}");
        if (!CreateHardLinkW(guard, file, 0))
            throw new IOException(Ui.T("Не удалось сохранить возможность восстановления оригинала."));
        bool moved = false;
        try
        {
            var shellType = Type.GetTypeFromCLSID(new Guid("3AD05575-8857-4850-9277-11B85BDB8E09"), true)!;
            var operation = (IFileOperation)Activator.CreateInstance(shellType)!;
            nint item = 0;
            try
            {
                var iid = new Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE");
                Marshal.ThrowExceptionForHR(SHCreateItemFromParsingName(file, 0, ref iid, out item));
                var sink = new RecycleSink(file, guard, expected);
                const uint recycleOnDelete = 0x80000, earlyFailure = 0x100000, noConnectedFiles = 0x2000;
                const uint silent = 0x4, noErrorDialogs = 0x400, noConfirmation = 0x10, allowUndo = 0x40;
                operation.SetOperationFlags(recycleOnDelete | earlyFailure | noConnectedFiles |
                    silent | noErrorDialogs | noConfirmation | allowUndo);
                operation.DeleteItem(item, sink);
                operation.PerformOperations();
                operation.GetAnyOperationsAborted(out var aborted);
                moved = !aborted && sink.Recycled && !File.Exists(file);
                if (!moved) throw new IOException();
            }
            finally
            {
                if (item != 0) Marshal.Release(item);
                Marshal.FinalReleaseComObject(operation);
            }
        }
        catch (Exception)
        {
            throw new IOException(Ui.T("Оригинал не удалось переместить в Корзину. Проверьте права и свободное место."));
        }
        finally
        {
            if (moved || SameFile(file, guard)) File.Delete(guard);
            else
            {
                // Never overwrite a different file created at the old path.
                try { File.Move(guard, file); }
                catch (Exception) { throw new IOException(Ui.T("Резервная ссылка на оригинал сохранена.") + "\n" + guard); }
            }
        }
    }

    private static bool SameFile(string file, string guard, FileIdentity? expected = null)
    {
        try
        {
            const FileShare share = FileShare.Read | FileShare.Delete;
            using var a = File.OpenHandle(file, FileMode.Open, FileAccess.Read, share);
            using var b = File.OpenHandle(guard, FileMode.Open, FileAccess.Read, share);
            return GetFileInformationByHandle(a, out var x) && GetFileInformationByHandle(b, out var y) &&
                x.Volume == y.Volume && x.IndexHigh == y.IndexHigh && x.IndexLow == y.IndexLow &&
                (expected == null || (expected.Volume == x.Volume &&
                    expected.Inode == ((ulong)x.IndexHigh << 32 | x.IndexLow)));
        }
        catch { return false; }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct FileInformation
    {
        public uint Attributes, CreationLow, CreationHigh, AccessLow, AccessHigh, WriteLow, WriteHigh;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateHardLinkW(string newName, string existing, nint security);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInformation info);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int SHCreateItemFromParsingName(string path, nint context, ref Guid iid, out nint item);

    // Slots are in the native IFileOperation order. Only the declared
    // operations with parameters are called from this adapter.
    [ComImport, Guid("947AAB5F-0A5C-4C13-B4D6-4BF7836FC9F8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IFileOperation
    {
        void Advise();
        void Unadvise();
        void SetOperationFlags(uint flags);
        void SetProgressMessage();
        void SetProgressDialog();
        void SetProperties();
        void SetOwnerWindow();
        void ApplyPropertiesToItem();
        void ApplyPropertiesToItems();
        void RenameItem();
        void RenameItems();
        void MoveItem();
        void MoveItems();
        void CopyItem();
        void CopyItems();
        void DeleteItem(nint item, [MarshalAs(UnmanagedType.Interface)] IFileOperationProgressSink sink);
        void DeleteItems();
        void NewItem();
        void PerformOperations();
        void GetAnyOperationsAborted([MarshalAs(UnmanagedType.Bool)] out bool aborted);
    }

    [ComVisible(true), Guid("04B0F1A7-9490-44BC-96E1-4296A31252E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IFileOperationProgressSink
    {
        [PreserveSig] int StartOperations();
        [PreserveSig] int FinishOperations(int result);
        [PreserveSig] int PreRenameItem(uint flags, nint item, nint name);
        [PreserveSig] int PostRenameItem(uint flags, nint item, nint name, int result, nint created);
        [PreserveSig] int PreMoveItem(uint flags, nint item, nint folder, nint name);
        [PreserveSig] int PostMoveItem(uint flags, nint item, nint folder, nint name, int result, nint created);
        [PreserveSig] int PreCopyItem(uint flags, nint item, nint folder, nint name);
        [PreserveSig] int PostCopyItem(uint flags, nint item, nint folder, nint name, int result, nint created);
        [PreserveSig] int PreDeleteItem(uint flags, nint item);
        [PreserveSig] int PostDeleteItem(uint flags, nint item, int result, nint created);
        [PreserveSig] int PreNewItem(uint flags, nint folder, nint name);
        [PreserveSig] int PostNewItem(uint flags, nint folder, nint name, nint template, uint attributes, int result, nint created);
        [PreserveSig] int UpdateProgress(uint total, uint completed);
        [PreserveSig] int ResetTimer();
        [PreserveSig] int PauseTimer();
        [PreserveSig] int ResumeTimer();
    }

    [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
    private sealed class RecycleSink(string file, string guard, FileIdentity expected) : IFileOperationProgressSink
    {
        internal bool Recycled;
        private const int Abort = unchecked((int)0x80004004);
        public int StartOperations() => 0;
        public int FinishOperations(int result) => 0;
        public int PreRenameItem(uint flags, nint item, nint name) => Abort;
        public int PostRenameItem(uint flags, nint item, nint name, int result, nint created) => 0;
        public int PreMoveItem(uint flags, nint item, nint folder, nint name) => Abort;
        public int PostMoveItem(uint flags, nint item, nint folder, nint name, int result, nint created) => 0;
        public int PreCopyItem(uint flags, nint item, nint folder, nint name) => Abort;
        public int PostCopyItem(uint flags, nint item, nint folder, nint name, int result, nint created) => 0;
        public int PreDeleteItem(uint flags, nint item) => (flags & 0x80) != 0 && SameFile(file, guard, expected) ? 0 : Abort;
        public int PostDeleteItem(uint flags, nint item, int result, nint created)
        {
            // Per IFileOperationProgressSink, NULL indicates a permanent
            // deletion. In that case the hard link must be restored.
            Recycled = result >= 0 && created != 0;
            return 0;
        }
        public int PreNewItem(uint flags, nint folder, nint name) => Abort;
        public int PostNewItem(uint flags, nint folder, nint name, nint template, uint attributes, int result, nint created) => 0;
        public int UpdateProgress(uint total, uint completed) => 0;
        public int ResetTimer() => 0;
        public int PauseTimer() => 0;
        public int ResumeTimer() => 0;
    }
}
