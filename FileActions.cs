using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

namespace FotoArchivo
{
    public static class JpegOrientation
    {
        public static bool Supports(string path)
        {
            string extension = Path.GetExtension(path);
            return String.Equals(extension, ".jpg", StringComparison.OrdinalIgnoreCase) ||
                String.Equals(extension, ".jpeg", StringComparison.OrdinalIgnoreCase);
        }

        public static int Read(Stream stream)
        {
            return ReadEmbedded(stream) ?? 1;
        }

        internal static int? ReadEmbedded(Stream stream)
        {
            long offset;
            bool littleEndian, hasExif;
            int orientation = Find(stream, out offset, out littleEndian, out hasExif);
            return offset >= 0 ? (int?)orientation : null;
        }

        public static void Rotate(string path, int clockwiseDegrees, long expectedSize, long expectedWriteTicks)
        {
            if (!Supports(path)) throw new NotSupportedException("El giro en el original está disponible para JPEG.");
            string temporary = Path.Combine(Path.GetDirectoryName(path), ".ikona-" + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                using (var original = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
                {
                    if (original.Length != expectedSize || File.GetLastWriteTimeUtc(path).Ticks != expectedWriteTicks)
                        throw new IOException("El archivo cambió desde que se seleccionó.");
                    long offset;
                    bool littleEndian, hasExif;
                    int orientation = Find(original, out offset, out littleEndian, out hasExif);
                    if (hasExif && offset < 0)
                        throw new NotSupportedException("El JPEG tiene metadatos EXIF sin un campo de orientación editable.");
                    if (offset < 0)
                    {
                        original.Position = 0;
                        orientation = PhotoMetadata.ReadXmpOrientation(original);
                    }
                    int[] next = { 0, 6, 7, 8, 5, 2, 3, 4, 1 };
                    for (int turns = ((clockwiseDegrees % 360) + 360) % 360 / 90; turns > 0; turns--)
                        orientation = next[orientation];

                    original.Position = 0;
                    using (var output = File.Open(temporary, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None))
                    {
                        if (offset >= 0)
                        {
                            original.CopyTo(output);
                            output.Position = offset;
                            output.WriteByte((byte)(littleEndian ? orientation : 0));
                            output.WriteByte((byte)(littleEndian ? 0 : orientation));
                        }
                        else
                        {
                            output.WriteByte((byte)original.ReadByte());
                            output.WriteByte((byte)original.ReadByte());
                            byte[] exif = { 255, 225, 0, 34, 69, 120, 105, 102, 0, 0, 73, 73, 42, 0,
                                8, 0, 0, 0, 1, 0, 18, 1, 3, 0, 1, 0, 0, 0, (byte)orientation, 0, 0, 0, 0, 0, 0, 0 };
                            output.Write(exif, 0, exif.Length);
                            original.CopyTo(output);
                        }
                        output.Flush(true);
                        output.Position = 0;
                        if (Read(output) != orientation) throw new IOException("No se pudo verificar el giro.");
                    }
                    File.SetCreationTimeUtc(temporary, File.GetCreationTimeUtc(path));
                    if (File.GetLastWriteTimeUtc(path).Ticks != expectedWriteTicks)
                        throw new IOException("El original cambió antes de sustituirlo.");
                    File.Replace(temporary, path, null);
                }
            }
            finally
            {
                if (File.Exists(temporary)) File.Delete(temporary);
            }
        }

        private static int Find(Stream stream, out long offset, out bool littleEndian, out bool hasExif)
        {
            offset = -1;
            littleEndian = true;
            hasExif = false;
            if (stream.ReadByte() != 255 || stream.ReadByte() != 216) throw new InvalidDataException("JPEG inválido.");
            while (stream.Position < stream.Length)
            {
                if (stream.ReadByte() != 255) throw new InvalidDataException("Cabecera JPEG inválida.");
                int marker;
                do { marker = stream.ReadByte(); } while (marker == 255);
                if (marker == 218 || marker == 217) return 1;
                int high = stream.ReadByte(), low = stream.ReadByte();
                int length = (high << 8) | low;
                long start = stream.Position;
                if (high < 0 || low < 0 || length < 2 || start + length - 2 > stream.Length)
                    throw new InvalidDataException("Segmento JPEG inválido.");
                if (marker == 225 && length >= 16)
                {
                    byte[] data = new byte[length - 2];
                    int read = 0;
                    while (read < data.Length)
                    {
                        int count = stream.Read(data, read, data.Length - read);
                        if (count == 0) throw new EndOfStreamException();
                        read += count;
                    }
                    if (data[0] == 69 && data[1] == 120 && data[2] == 105 && data[3] == 102 && data[4] == 0 && data[5] == 0)
                    {
                        hasExif = true;
                        littleEndian = data[6] == 73 && data[7] == 73;
                        if (!littleEndian && !(data[6] == 77 && data[7] == 77))
                            throw new InvalidDataException("Orden de bytes EXIF inválido.");
                        if (Number(data, 8, 2, littleEndian) != 42) throw new InvalidDataException("EXIF inválido.");
                        long directory = 6 + Number(data, 10, 4, littleEndian);
                        if (directory < 14 || directory > data.Length - 2) throw new InvalidDataException("Directorio EXIF inválido.");
                        int entries = (int)Number(data, (int)directory, 2, littleEndian);
                        if (directory + 2 + entries * 12 > data.Length) throw new InvalidDataException("Directorio EXIF incompleto.");
                        for (int i = 0, position = (int)directory + 2; i < entries; i++, position += 12)
                        {
                            if (Number(data, position, 2, littleEndian) != 274) continue;
                            if (Number(data, position + 2, 2, littleEndian) != 3 ||
                                Number(data, position + 4, 4, littleEndian) != 1)
                                throw new InvalidDataException("Orientación EXIF inválida.");
                            int value = (int)Number(data, position + 8, 2, littleEndian);
                            if (value < 1 || value > 8) throw new InvalidDataException("Orientación EXIF fuera de rango.");
                            offset = start + position + 8;
                            return value;
                        }
                        return 1;
                    }
                }
                stream.Position = start + length - 2;
            }
            throw new InvalidDataException("JPEG incompleto.");
        }

        private static long Number(byte[] data, int position, int size, bool littleEndian)
        {
            long value = 0;
            for (int i = 0; i < size; i++)
                value = (value << 8) | data[position + (littleEndian ? size - i - 1 : i)];
            return value;
        }
    }

    public static class FileActions
    {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int SHParseDisplayName(string name, IntPtr context, out IntPtr itemId,
            uint attributesIn, out uint attributesOut);

        [DllImport("shell32.dll", ExactSpelling = true)]
        private static extern int SHOpenFolderAndSelectItems(IntPtr itemId, uint count, IntPtr children, uint flags);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int SHCreateItemFromParsingName(string path, IntPtr context, ref Guid interfaceId,
            [MarshalAs(UnmanagedType.Interface)] out IShellItem item);

        [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItem { }

        [ComImport, Guid("947AAB5F-0A5C-4C13-B4D6-4BF7836FC9F8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IFileOperation
        {
            void Advise(IntPtr sink, out uint cookie);
            void Unadvise(uint cookie);
            void SetOperationFlags(uint flags);
            void SetProgressMessage([MarshalAs(UnmanagedType.LPWStr)] string message);
            void SetProgressDialog(IntPtr dialog);
            void SetProperties(IntPtr properties);
            void SetOwnerWindow(IntPtr window);
            void ApplyPropertiesToItem(IShellItem item);
            void ApplyPropertiesToItems(IntPtr items);
            void RenameItem(IShellItem item, [MarshalAs(UnmanagedType.LPWStr)] string name, IntPtr sink);
            void RenameItems(IntPtr items, [MarshalAs(UnmanagedType.LPWStr)] string name);
            void MoveItem(IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name, IntPtr sink);
            void MoveItems(IntPtr items, IShellItem destination);
            void CopyItem(IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name, IntPtr sink);
            void CopyItems(IntPtr items, IShellItem destination);
            void DeleteItem(IShellItem item, IntPtr sink);
            void DeleteItems(IntPtr items);
            void NewItem(IShellItem destination, uint attributes, [MarshalAs(UnmanagedType.LPWStr)] string name,
                [MarshalAs(UnmanagedType.LPWStr)] string template, IntPtr sink);
            void PerformOperations();
            void GetAnyOperationsAborted([MarshalAs(UnmanagedType.Bool)] out bool aborted);
        }

        public static void Reveal(string path)
        {
            IntPtr itemId;
            uint attributes;
            Marshal.ThrowExceptionForHR(SHParseDisplayName(path, IntPtr.Zero, out itemId, 0, out attributes));
            try { Marshal.ThrowExceptionForHR(SHOpenFolderAndSelectItems(itemId, 0, IntPtr.Zero, 0)); }
            finally { Marshal.FreeCoTaskMem(itemId); }
        }

        public static bool Recycle(string path, IntPtr owner)
        {
            return Recycle(new[] { path }, owner);
        }

        public static bool Recycle(string[] paths, IntPtr owner)
        {
            if (paths.Length == 0) return true;
            IFileOperation operation = null;
            var items = new List<IShellItem>(paths.Length);
            try
            {
                var type = Type.GetTypeFromCLSID(new Guid("3AD05575-8857-4850-9277-11B85BDB8E09"), true);
                operation = (IFileOperation)Activator.CreateInstance(type);
                const uint recycleOnDelete = 0x00080000;
                const uint addUndoRecord = 0x20000000;
                const uint noConnectedElements = 0x00002000;
                operation.SetOwnerWindow(owner);
                operation.SetOperationFlags(recycleOnDelete | addUndoRecord | noConnectedElements);
                var shellItemId = typeof(IShellItem).GUID;
                foreach (string path in paths)
                {
                    IShellItem item;
                    Marshal.ThrowExceptionForHR(SHCreateItemFromParsingName(path, IntPtr.Zero, ref shellItemId, out item));
                    items.Add(item);
                    operation.DeleteItem(item, IntPtr.Zero);
                }
                operation.PerformOperations();
                bool aborted;
                operation.GetAnyOperationsAborted(out aborted);
                return !aborted;
            }
            finally
            {
                if (operation != null) Marshal.ReleaseComObject(operation);
                foreach (var item in items) Marshal.ReleaseComObject(item);
            }
        }
    }

    public static class LibraryFolders
    {
        public const string MacMetadataFolder = "Metadatos de macOS";

        public static IEnumerable<FileInfo> Scan(string folder, string[] configuredRoots, List<string> failures)
        {
            string root = FullDirectory(folder);
            var protectedRoots = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string configured in configuredRoots) protectedRoots.Add(FullDirectory(configured));
            var pending = new Stack<string>();
            pending.Push(root);
            while (pending.Count != 0)
            {
                string path = pending.Pop();
                if (!CanInspect(path))
                {
                    failures.Add(path);
                    continue;
                }

                FileSystemInfo[] entries;
                try { entries = new DirectoryInfo(path).GetFileSystemInfos(); }
                catch (IOException) { failures.Add(path); continue; }
                catch (UnauthorizedAccessException) { failures.Add(path); continue; }

                foreach (FileSystemInfo entry in entries)
                {
                    if ((entry.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                    var file = entry as FileInfo;
                    if (file != null) yield return file;
                    else if (!protectedRoots.Contains(FullDirectory(entry.FullName)) &&
                        !(String.Equals(path, root, StringComparison.OrdinalIgnoreCase) &&
                          String.Equals(entry.Name, MacMetadataFolder, StringComparison.OrdinalIgnoreCase)))
                        pending.Push(entry.FullName);
                }
            }
        }

        public static bool IsMacMetadata(FileInfo file)
        {
            bool appleDouble = file.Name.StartsWith("._", StringComparison.Ordinal);
            if (!appleDouble && !String.Equals(file.Name, ".DS_Store", StringComparison.OrdinalIgnoreCase)) return false;
            try
            {
                using (var stream = new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (var reader = new BinaryReader(stream))
                {
                    uint signature = reader.ReadUInt32();
                    if (appleDouble) return signature == 0x07160500 && reader.ReadUInt32() == 0x00000200;
                    return signature == 0x01000000 && reader.ReadUInt32() == 0x31647542;
                }
            }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }

        public static int RemoveEmpty(string[] scope, string[] configuredRoots, CancellationToken cancellation)
        {
            var protectedRoots = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string folder in configuredRoots) protectedRoots.Add(FullDirectory(folder));
            int removed = 0;
            foreach (string folder in scope)
            {
                if (cancellation.IsCancellationRequested) break;
                string root = FullDirectory(folder);
                if (!CanInspect(root)) continue;
                string prefix = root.EndsWith(Path.DirectorySeparatorChar.ToString(), StringComparison.Ordinal)
                    ? root : root + Path.DirectorySeparatorChar;
                var parents = new Stack<string>();
                var descendants = new List<string>();
                parents.Push(root);
                while (parents.Count != 0 && !cancellation.IsCancellationRequested)
                {
                    string parent = parents.Pop();
                    string[] children;
                    try { children = Directory.GetDirectories(parent); }
                    catch (IOException) { continue; }
                    catch (UnauthorizedAccessException) { continue; }
                    foreach (string child in children)
                    {
                        string path = FullDirectory(child);
                        if (!path.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) ||
                            protectedRoots.Contains(path) || !CanInspect(path)) continue;
                        descendants.Add(path);
                        parents.Push(path);
                    }
                }

                for (int i = descendants.Count - 1; i >= 0 && !cancellation.IsCancellationRequested; i--)
                {
                    string path = descendants[i];
                    if (!CanInspectPath(path, root, prefix)) continue;
                    try
                    {
                        using (var items = Directory.EnumerateFileSystemEntries(path).GetEnumerator())
                            if (items.MoveNext()) continue;
                        DeleteEmptyDirectory(path);
                        removed++;
                    }
                    catch (IOException) { }
                    catch (UnauthorizedAccessException) { }
                }
            }
            return removed;
        }

        private static void DeleteEmptyDirectory(string path)
        {
            var attributes = File.GetAttributes(path);
            if ((attributes & FileAttributes.ReadOnly) == 0)
            {
                Directory.Delete(path, false);
                return;
            }

            File.SetAttributes(path, attributes & ~FileAttributes.ReadOnly);
            try { Directory.Delete(path, false); }
            catch
            {
                if (CanInspect(path)) File.SetAttributes(path, attributes);
                throw;
            }
        }

        private static string FullDirectory(string path)
        {
            string full = Path.GetFullPath(path);
            return full.Length == Path.GetPathRoot(full).Length ? full : full.TrimEnd(Path.DirectorySeparatorChar);
        }

        private static bool CanInspectPath(string path, string root, string prefix)
        {
            while (path != null && path.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) &&
                !String.Equals(path, root, StringComparison.OrdinalIgnoreCase))
            {
                if (!CanInspect(path)) return false;
                path = Path.GetDirectoryName(path);
            }
            return String.Equals(path, root, StringComparison.OrdinalIgnoreCase) && CanInspect(root);
        }

        private static bool CanInspect(string path)
        {
            try
            {
                var attributes = File.GetAttributes(path);
                return (attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.System)) ==
                    FileAttributes.Directory;
            }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }
    }
}
