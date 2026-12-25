using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Media.Imaging;
using System.Xml;

namespace FotoArchivo
{
    public static class PhotoMetadata
    {
        private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;
        private static readonly string[] Extensions = { ".heic", ".heif", ".dng", ".webp", ".avif", ".heics", ".heifs", ".hif", ".jxl",
            ".ico", ".jxr", ".wdp", ".hdp", ".jfif", ".jpe", ".dib",
            ".arw", ".cr2", ".cr3", ".crw", ".nef", ".nrw", ".orf", ".pef", ".raf", ".rw2", ".sr2", ".srf" };
        private static readonly HashSet<string> Supported = new HashSet<string>(Extensions, StringComparer.OrdinalIgnoreCase);
        private const string Exif = "/ifd/{ushort=34665}";
        private const string Gps = "/ifd/{ushort=34853}";
        private static readonly string[] ExifDateQueries = {
            Exif + "/{ushort=36867}", Exif + "/{ushort=36868}", "/ifd/{ushort=306}",
            "/app1/ifd/exif/{ushort=36867}", "/app1/ifd/exif/{ushort=36868}",
            "/app1/ifd/{ushort=306}", Gps + "/{ushort=29}", "/app1/ifd/gps/{ushort=29}"
        };
        private static readonly string[] XmpDateQueries = {
            "/exif:DateTimeOriginal", "/exif:DateTimeDigitized", "/tiff:DateTime",
            "/xmp:CreateDate", "/xmp:ModifyDate", "/xmp:MetadataDate", "/photoshop:DateCreated",
            "/exif:GPSDateStamp", "/exif:GPSTimeStamp", "/MicrosoftPhoto:DateAcquired"
        };
        private static readonly string[] XmpRoots = { "/xmp", "/ifd/xmp" };
        private static readonly string[] IptcRoots = {
            "/app13/irb/8bimiptc/iptc/", "/ifd/iptc/", "/ifd/irb/8bimiptc/iptc/"
        };
        private static readonly string[] ExifDateFormats = { "yyyy:MM:dd HH:mm:ss", "yyyy:MM:dd" };

        public static string[] WindowsImageExtensions { get { return (string[])Extensions.Clone(); } }

        public static bool UsesWindowsDecoder(string extension)
        {
            return Supported.Contains(extension);
        }

        public static DateTime ReadAaeDate(FileInfo file)
        {
            var settings = new XmlReaderSettings { DtdProcessing = DtdProcessing.Ignore, XmlResolver = null,
                MaxCharactersInDocument = 32 * 1024 * 1024, IgnoreWhitespace = true };
            try
            {
                using (var stream = new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (var reader = XmlReader.Create(stream, settings))
                {
                    if (reader.MoveToContent() != XmlNodeType.Element || reader.Name != "plist")
                        return file.LastWriteTime;
                    if (!reader.ReadToDescendant("dict")) return file.LastWriteTime;
                    while (reader.Read() && reader.Depth > 1)
                    {
                        if (reader.NodeType != XmlNodeType.Element || reader.Depth != 2 || reader.Name != "key")
                            continue;
                        if (reader.ReadElementContentAsString() != "adjustmentTimestamp" ||
                            reader.NodeType != XmlNodeType.Element || reader.Name != "date") continue;
                        DateTimeOffset adjustment;
                        if (DateTimeOffset.TryParse(reader.ReadElementContentAsString(), Invariant,
                            DateTimeStyles.AssumeUniversal, out adjustment)) return adjustment.LocalDateTime;
                        break;
                    }
                }
            }
            catch (XmlException) { }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return file.LastWriteTime;
        }

        public static Photo ReadWindowsImage(FileInfo file)
        {
            var photo = new Photo
            {
                Name = file.Name,
                Path = file.FullName,
                Size = file.Length,
                ModifiedTicks = file.LastWriteTimeUtc.Ticks,
                Extension = file.Extension.ToUpperInvariant(),
                Camera = "",
                Location = "",
                RootFolder = ""
            };
            try
            {
                using (var stream = new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                {
                    var frame = BitmapDecoder.Create(stream, BitmapCreateOptions.DelayCreation, BitmapCacheOption.OnDemand).Frames[0];
                    photo.Width = frame.PixelWidth;
                    photo.Height = frame.PixelHeight;
                    var metadata = frame.Metadata as BitmapMetadata;
                    if (metadata != null) ReadExif(photo, metadata);
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            catch (NotSupportedException) { }
            catch (COMException) { }
            catch (ArgumentException) { }
            catch (FormatException) { }
            return photo;
        }

        public static Photo RefreshCachedDate(Photo cached, FileInfo file)
        {
            return ApplyFileDate(new Photo
            {
                Name = cached.Name, Path = cached.Path, Extension = cached.Extension, Size = cached.Size,
                ModifiedTicks = cached.ModifiedTicks, DateTaken = cached.MetadataDate, Rotation = cached.Rotation,
                Camera = cached.Camera, Width = cached.Width, Height = cached.Height, Location = cached.Location,
                VideoLocationRead = cached.VideoLocationRead, PlaceName = cached.PlaceName,
                PlaceIsApproximate = cached.PlaceIsApproximate, RootFolder = cached.RootFolder
            }, file);
        }

        public static bool IsPlaceholderCreationDate(DateTime date)
        {
            return date == new DateTime(1980, 1, 1);
        }

        public static Photo ApplyFileDate(Photo photo, FileInfo file)
        {
            DateTime metadata = photo.DateTaken;
            DateTime creation = file.CreationTime;
            photo.MetadataDate = metadata;
            photo.CreatedTicks = file.CreationTimeUtc.Ticks;

            photo.OldestDateRead = true;
            photo.DateSource = photo.IsVideo ? "Captura (metadatos)" : "Metadatos de la foto";
            if (file.CreationTimeUtc.Year > 1601 && !IsPlaceholderCreationDate(creation) &&
                (photo.DateTaken == DateTime.MinValue || creation < photo.DateTaken))
            {
                photo.DateTaken = creation;
                photo.DateSource = "Creación del archivo";
            }
            if ((file.LastWriteTimeUtc.Year > 1601 && file.LastWriteTime < photo.DateTaken) ||
                photo.DateTaken == DateTime.MinValue)
            {
                photo.DateTaken = file.LastWriteTime;
                photo.DateSource = "Modificación del archivo";
            }
            return photo;
        }

        private static void ReadExif(Photo photo, BitmapMetadata metadata)
        {
            DateTime date;
            foreach (string query in ExifDateQueries)
            {
                if (DateTime.TryParseExact(Text(metadata, query), ExifDateFormats,
                    Invariant, DateTimeStyles.None, out date))
                    photo.DateTaken = Earliest(photo.DateTaken, date);
            }
            foreach (string root in XmpRoots)
            {
                foreach (string query in XmpDateQueries)
                {
                    var value = Text(metadata, root + query);
                    if (value.Length >= 10 && DateTime.TryParse(value, Invariant, DateTimeStyles.None, out date))
                        photo.DateTaken = Earliest(photo.DateTaken, date);
                }
            }
            foreach (string root in IptcRoots)
            {
                if (DateTime.TryParseExact(Text(metadata, root + "date created"), "yyyyMMdd",
                    Invariant, DateTimeStyles.None, out date))
                {
                    TimeSpan time;
                    string clock = Text(metadata, root + "time created");
                    if (clock.Length >= 6 && TimeSpan.TryParseExact(clock.Substring(0, 6), @"hh\mm\ss", Invariant, out time))
                        date = date.Add(time);
                    photo.DateTaken = Earliest(photo.DateTaken, date);
                }
            }
            if (DateTime.TryParse(Text(metadata, "/[*]tEXt/Creation Time"), Invariant, DateTimeStyles.None, out date))
                photo.DateTaken = Earliest(photo.DateTaken, date);
            if (TryWindowsCaptureDate(metadata, out date))
                photo.DateTaken = Earliest(photo.DateTaken, date);

            var make = Text(metadata, "/ifd/{ushort=271}");
            var model = Text(metadata, "/ifd/{ushort=272}");
            photo.Camera = (make + " " + model).Trim();
            double latitude, longitude;
            if (TryCoordinate(metadata, 1, 2, "N", "S", 90, out latitude) &&
                TryCoordinate(metadata, 3, 4, "E", "W", 180, out longitude))
                photo.Location = String.Format(Invariant, "{0:F5},{1:F5}", latitude, longitude);
        }

        public static DateTime Earliest(DateTime current, DateTime candidate)
        {
            return candidate != DateTime.MinValue && (current == DateTime.MinValue || candidate < current)
                ? candidate : current;
        }

        private static bool TryWindowsCaptureDate(BitmapMetadata metadata, out DateTime date)
        {
            date = DateTime.MinValue;
            try
            {
                return DateTime.TryParse(metadata.DateTaken, CultureInfo.CurrentCulture, DateTimeStyles.None, out date);
            }
            catch (NotSupportedException) { return false; }
            catch (COMException) { return false; }
            catch (ArgumentException) { return false; }
        }

        internal static int ReadXmpOrientation(Stream stream)
        {
            try
            {
                var decoder = BitmapDecoder.Create(stream, BitmapCreateOptions.DelayCreation, BitmapCacheOption.None);
                var metadata = decoder.Frames[0].Metadata as BitmapMetadata;
                if (metadata != null)
                {
                    int orientation;
                    var value = Value(metadata, "/xmp/tiff:Orientation");
                    if (Int32.TryParse(Convert.ToString(value, Invariant), NumberStyles.Integer, Invariant, out orientation) &&
                        orientation >= 1 && orientation <= 8)
                        return orientation;
                }
            }
            catch (NotSupportedException) { }
            catch (COMException) { }
            catch (FileFormatException) { }
            catch (ArgumentException) { }
            return 1;
        }

        private static string Text(BitmapMetadata metadata, string query)
        {
            return (Value(metadata, query) as string ?? "").Trim(' ', '\0');
        }

        private static object Value(BitmapMetadata metadata, string query)
        {
            try { return metadata.GetQuery(query); }
            catch (NotSupportedException) { return null; }
            catch (ArgumentException) { return null; }
            catch (COMException) { return null; }
        }

        private static bool TryCoordinate(BitmapMetadata metadata, int referenceTag, int valueTag,
            string positive, string negative, int limit, out double coordinate)
        {
            coordinate = 0;
            var reference = Text(metadata, Gps + "/{ushort=" + referenceTag + "}");
            var parts = Value(metadata, Gps + "/{ushort=" + valueTag + "}") as ulong[];
            if ((reference != positive && reference != negative) || parts == null || parts.Length != 3) return false;
            double scale = 1;
            foreach (ulong part in parts)
            {
                uint numerator = (uint)part;
                uint denominator = (uint)(part >> 32);
                if (denominator == 0) return false;
                coordinate += (double)numerator / denominator / scale;
                scale *= 60;
            }
            if (coordinate > limit) return false;
            if (reference == negative) coordinate = -coordinate;
            return true;
        }
    }
}
