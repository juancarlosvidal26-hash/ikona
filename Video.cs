using System;
using System.Collections.Generic;
using System.IO;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media.Imaging;

namespace FotoArchivo
{
    public static class Video
    {
        private static readonly HashSet<string> Extensions = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            ".mp4", ".mov", ".m4v", ".avi", ".wmv", ".mkv", ".webm", ".3gp", ".mpg", ".mpeg", ".mts", ".m2ts",
            ".3g2", ".qt", ".mpv", ".mpe", ".m1v", ".m2v", ".ts", ".m2t", ".vob", ".asf",
            ".ogv", ".flv", ".f4v", ".divx", ".mod", ".tod", ".mxf", ".rmvb"
        };

        public static string[] SupportedExtensions
        {
            get
            {
                var extensions = new string[Extensions.Count];
                Extensions.CopyTo(extensions);
                return extensions;
            }
        }

        public static bool IsVideo(string extension) { return Extensions.Contains(extension); }

        private static bool HasQuickTimeHeaders(string path)
        {
            string extension = Path.GetExtension(path).ToLowerInvariant();
            return extension == ".mp4" || extension == ".mov" || extension == ".m4v" || extension == ".3gp" ||
                extension == ".3g2" || extension == ".qt" || extension == ".f4v";
        }

        public static DateTime ReadDate(string path)
        {
            if (!HasQuickTimeHeaders(path)) return DateTime.MinValue;
            try
            {
                using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (var reader = new BinaryReader(stream))
                {
                    long containerEnd, headerEnd;
                    if (!FindAtom(reader, stream.Length, "moov", out containerEnd)) return DateTime.MinValue;
                    if (!FindAtom(reader, containerEnd, "mvhd", out headerEnd) || headerEnd - stream.Position < 8)
                        return DateTime.MinValue;
                    byte version = reader.ReadByte();
                    stream.Position += 3;
                    if (version > 1 || (version == 1 && headerEnd - stream.Position < 8)) return DateTime.MinValue;
                    ulong seconds = version == 1 ? ReadUInt64(reader) : ReadUInt32(reader);
                    var epoch = new DateTime(1904, 1, 1, 0, 0, 0, DateTimeKind.Utc);
                    if (seconds > (ulong)(DateTime.UtcNow.AddDays(1) - epoch).TotalSeconds) return DateTime.MinValue;
                    DateTime date = epoch.AddSeconds(seconds).ToLocalTime();
                    return date.Year >= 1970 ? date : DateTime.MinValue;
                }
            }
            catch (IOException) { return DateTime.MinValue; }
            catch (UnauthorizedAccessException) { return DateTime.MinValue; }
        }

        private static readonly Regex IsoLocation = new Regex(
            @"\A([+-]\d{2}(?:\.\d+)?)([+-]\d{3}(?:\.\d+)?)(?:[+-]\d+(?:\.\d+)?)?/?\z",
            RegexOptions.CultureInvariant);

        public static bool SupportsLocation(string path) { return HasQuickTimeHeaders(path); }

        public static string ReadLocation(string path)
        {
            if (!HasQuickTimeHeaders(path)) return "";
            try
            {
                using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (var reader = new BinaryReader(stream))
                {
                    long movieEnd, userEnd, locationEnd;
                    if (!FindAtom(reader, stream.Length, "moov", out movieEnd)) return "";
                    long movieStart = stream.Position;
                    string location = ReadLocationMetadata(reader, movieEnd);
                    if (location != "") return location;

                    stream.Position = movieStart;
                    if (!FindAtom(reader, movieEnd, "udta", out userEnd)) return "";
                    long userStart = stream.Position;
                    location = ReadLocationMetadata(reader, userEnd);
                    if (location != "") return location;

                    stream.Position = userStart;
                    if (!FindAtom(reader, userEnd, "©xyz", out locationEnd) || locationEnd - stream.Position < 4)
                        return "";
                    int length = (reader.ReadByte() << 8) | reader.ReadByte();
                    stream.Position += 2; // language
                    return length <= locationEnd - stream.Position && length <= 128
                        ? ParseLocation(Encoding.ASCII.GetString(reader.ReadBytes(length))) : "";
                }
            }
            catch (IOException) { return ""; }
            catch (UnauthorizedAccessException) { return ""; }
        }

        private static string ReadLocationMetadata(BinaryReader reader, long parentEnd)
        {
            long metaEnd, keysEnd, listEnd, itemEnd, dataEnd;
            if (!FindAtom(reader, parentEnd, "meta", out metaEnd)) return "";
            var stream = reader.BaseStream;
            long metaStart = stream.Position;
            if (!FindAtom(reader, metaEnd, "keys", out keysEnd))
            {
                // ISO base media meta is a full box, whereas QuickTime meta can start directly with child atoms.
                if (metaEnd - metaStart < 4) return "";
                metaStart += 4;
                stream.Position = metaStart;
                if (!FindAtom(reader, metaEnd, "keys", out keysEnd)) return "";
            }
            if (keysEnd - stream.Position < 8) return "";
            stream.Position += 4; // version and flags
            uint count = ReadUInt32(reader);
            if (count > (keysEnd - stream.Position) / 8) return "";
            const string locationKey = "com.apple.quicktime.location.ISO6709";
            for (uint index = 1; index <= count; index++)
            {
                long start = stream.Position;
                if (keysEnd - start < 8) return "";
                uint size = ReadUInt32(reader);
                uint kind = ReadUInt32(reader);
                if (size < 8 || size > keysEnd - start) return "";
                if (kind == 0x6D647461 && size == locationKey.Length + 8 &&
                    Encoding.ASCII.GetString(reader.ReadBytes(locationKey.Length)) == locationKey)
                {
                    stream.Position = metaStart;
                    if (!FindAtom(reader, metaEnd, "ilst", out listEnd) ||
                        !FindAtom(reader, listEnd, index, out itemEnd) ||
                        !FindAtom(reader, itemEnd, "data", out dataEnd) || dataEnd - stream.Position < 8)
                        return "";
                    stream.Position += 8; // data type and locale
                    int length = (int)Math.Min(129, dataEnd - stream.Position);
                    return length <= 128 ? ParseLocation(Encoding.UTF8.GetString(reader.ReadBytes(length))) : "";
                }
                stream.Position = start + size;
            }
            return "";
        }

        private static string ParseLocation(string text)
        {
            var match = IsoLocation.Match(text.Trim(' ', '\0', '\r', '\n'));
            if (!match.Success) return "";
            var culture = CultureInfo.InvariantCulture;
            double latitude, longitude;
            if (!Double.TryParse(match.Groups[1].Value, NumberStyles.Float, culture, out latitude) ||
                !Double.TryParse(match.Groups[2].Value, NumberStyles.Float, culture, out longitude) ||
                Math.Abs(latitude) > 90 || Math.Abs(longitude) > 180) return "";
            return String.Format(culture, "{0:F5},{1:F5}", latitude, longitude);
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PropertyKey
        {
            public Guid Format;
            public uint Id;
        }

        [StructLayout(LayoutKind.Explicit, Size = 24)]
        private struct PropertyValue
        {
            [FieldOffset(0)] public ushort Type;
            [FieldOffset(8)] public long FileTime;
        }

        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IPropertyStore
        {
            [PreserveSig] int GetCount(out uint count);
            [PreserveSig] int GetAt(uint index, out PropertyKey key);
            [PreserveSig] int GetValue(ref PropertyKey key, out PropertyValue value);
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int SHGetPropertyStoreFromParsingName(string path, IntPtr context,
            uint flags, ref Guid interfaceId, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore store);

        [DllImport("ole32.dll")]
        private static extern int PropVariantClear(ref PropertyValue value);

        public static DateTime ReadWindowsMediaDate(string path)
        {
            var id = typeof(IPropertyStore).GUID;
            IPropertyStore store;
            const uint handlerOnly = 1;
            if (SHGetPropertyStoreFromParsingName(path, IntPtr.Zero, handlerOnly, ref id, out store) < 0 ||
                store == null) return DateTime.MinValue;

            var key = new PropertyKey { Format = new Guid("2E4B640D-5019-46D8-8881-55414CC5CAA0"), Id = 100 };
            var value = new PropertyValue();
            try
            {
                const ushort fileTimeType = 64;
                if (store.GetValue(ref key, out value) < 0 || value.Type != fileTimeType || value.FileTime <= 0)
                    return DateTime.MinValue;
                DateTime date = DateTime.FromFileTime(value.FileTime);
                return date.Year > 1601 ? date : DateTime.MinValue;
            }
            catch (ArgumentOutOfRangeException) { return DateTime.MinValue; }
            finally
            {
                PropVariantClear(ref value);
                Marshal.ReleaseComObject(store);
            }
        }

        public static int PlaybackRotation(string path, int naturalWidth, int naturalHeight)
        {
            if (!HasQuickTimeHeaders(path)) return 0;
            try
            {
                using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (var reader = new BinaryReader(stream))
                {
                    long movieEnd, trackEnd;
                    if (!FindAtom(reader, stream.Length, "moov", out movieEnd)) return 0;
                    while (FindAtom(reader, movieEnd, "trak", out trackEnd))
                    {
                        long trackStart = stream.Position;
                        long mediaEnd, handlerEnd, headerEnd;
                        if (FindAtom(reader, trackEnd, "mdia", out mediaEnd) &&
                            FindAtom(reader, mediaEnd, "hdlr", out handlerEnd) && handlerEnd - stream.Position >= 12)
                        {
                            stream.Position += 8;
                            if (ReadUInt32(reader) == 0x76696465) // vide
                            {
                                stream.Position = trackStart;
                                if (FindAtom(reader, trackEnd, "tkhd", out headerEnd))
                                    return ReadTrackRotation(reader, headerEnd, naturalWidth, naturalHeight);
                            }
                        }
                        stream.Position = trackEnd;
                    }
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return 0;
        }

        private static int ReadTrackRotation(BinaryReader reader, long end, int naturalWidth, int naturalHeight)
        {
            var stream = reader.BaseStream;
            long start = stream.Position;
            if (start >= end) return 0;
            byte version = reader.ReadByte();
            if (version > 1) return 0;
            long matrixStart = start + (version == 0 ? 40 : 52);
            if (end - matrixStart < 44) return 0;
            stream.Position = matrixStart;
            int a = unchecked((int)ReadUInt32(reader));
            int b = unchecked((int)ReadUInt32(reader));
            if (a == 0 && b == 0) return 0;
            int rotation = ((int)Math.Round(Math.Atan2(b, a) * 2 / Math.PI) * 90 + 360) % 360;
            if (rotation == 90 || rotation == 270)
            {
                stream.Position = matrixStart + 36;
                uint trackWidth = ReadUInt32(reader);
                uint trackHeight = ReadUInt32(reader);
                if (trackWidth != trackHeight && naturalWidth != naturalHeight &&
                    (trackWidth > trackHeight) == (naturalHeight > naturalWidth)) return 0;
            }
            return rotation;
        }

        private static bool FindAtom(BinaryReader reader, long limit, string name, out long atomEnd)
        {
            uint code = ((uint)name[0] << 24) | ((uint)name[1] << 16) | ((uint)name[2] << 8) | name[3];
            return FindAtom(reader, limit, code, out atomEnd);
        }

        private static bool FindAtom(BinaryReader reader, long limit, uint code, out long atomEnd)
        {
            atomEnd = 0;
            var stream = reader.BaseStream;
            while (limit - stream.Position >= 8)
            {
                long start = stream.Position;
                ulong size = ReadUInt32(reader);
                uint kind = ReadUInt32(reader);
                if (size == 1)
                {
                    if (limit - stream.Position < 8) return false;
                    size = ReadUInt64(reader);
                }
                else if (size == 0) size = (ulong)(limit - start);
                if (size > (ulong)(limit - start) || size < (ulong)(stream.Position - start)) return false;
                long end = start + (long)size;
                if (kind == code)
                {
                    atomEnd = end;
                    return true;
                }
                stream.Position = end;
            }
            return false;
        }

        private static uint ReadUInt32(BinaryReader reader)
        {
            return ((uint)reader.ReadByte() << 24) | ((uint)reader.ReadByte() << 16) |
                ((uint)reader.ReadByte() << 8) | reader.ReadByte();
        }

        private static ulong ReadUInt64(BinaryReader reader)
        {
            return ((ulong)ReadUInt32(reader) << 32) | ReadUInt32(reader);
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct Size
        {
            public int Width;
            public int Height;
        }

        [ComImport, Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItemImageFactory
        {
            [PreserveSig]
            int GetImage(Size size, uint flags, out IntPtr bitmap);
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int SHCreateItemFromParsingName(string path, IntPtr context,
            ref Guid interfaceId, [MarshalAs(UnmanagedType.Interface)] out IShellItemImageFactory item);

        [DllImport("gdi32.dll")]
        private static extern bool DeleteObject(IntPtr handle);

        public static BitmapSource Thumbnail(string path, int size)
        {
            var id = typeof(IShellItemImageFactory).GUID;
            IShellItemImageFactory item;
            if (SHCreateItemFromParsingName(path, IntPtr.Zero, ref id, out item) < 0 || item == null) return null;
            IntPtr handle = IntPtr.Zero;
            try
            {
                const uint thumbnailOnly = 0x8;
                if (item.GetImage(new Size { Width = size, Height = size }, thumbnailOnly, out handle) < 0 ||
                    handle == IntPtr.Zero) return null;
                var thumbnail = Imaging.CreateBitmapSourceFromHBitmap(handle, IntPtr.Zero, Int32Rect.Empty,
                    BitmapSizeOptions.FromEmptyOptions());
                thumbnail.Freeze();
                return thumbnail;
            }
            finally
            {
                if (handle != IntPtr.Zero) DeleteObject(handle);
                Marshal.ReleaseComObject(item);
            }
        }
    }
}
