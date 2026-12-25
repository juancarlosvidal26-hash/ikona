using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace FotoArchivo
{
    public sealed class Photo : INotifyPropertyChanged
    {
        private int rotation;
        private bool isMarked;
        private string placeName;
        private string location;
        public event PropertyChangedEventHandler PropertyChanged;
        private void Notify(string property)
        {
            var changed = PropertyChanged;
            if (changed != null) changed(this, new PropertyChangedEventArgs(property));
        }

        public int Rotation
        {
            get { return rotation; }
            set
            {
                if (rotation == value) return;
                rotation = value;
                Notify("Rotation");
            }
        }

        public string Name { get; set; }
        public bool IsMarked
        {
            get { return isMarked; }
            set
            {
                if (isMarked == value) return;
                isMarked = value;
                Notify("IsMarked");
            }
        }
        public string Path { get; set; }
        public DateTime DateTaken { get; set; }
        public DateTime MetadataDate { get; set; }
        public bool OldestDateRead { get; set; }
        public long CreatedTicks { get; set; }
        public string Location
        {
            get { return location; }
            set
            {
                location = value;
                LocationKey = GetLocationKey(value);
            }
        }
        public string LocationKey { get; private set; }
        public bool VideoLocationRead { get; set; }
        public bool PlaceIsApproximate { get; set; }
        internal string LocalityName
        {
            get
            {
                if (String.IsNullOrEmpty(PlaceName)) return PlaceName;
                int separator = PlaceName.LastIndexOf(PlaceSeparator, StringComparison.Ordinal);
                return separator < 0 ? PlaceName : PlaceName.Substring(separator + PlaceSeparator.Length);
            }
        }
        private const string PlaceSeparator = " · ";
        public string PlaceName
        {
            get { return placeName; }
            set
            {
                if (placeName == value) return;
                placeName = value;
                Notify("PlaceName");
                Notify("DetailLocation");
            }
        }
        public string Camera { get; set; }
        public int Width { get; set; }
        public int Height { get; set; }
        public string DateSource { get; set; }
        public long Size { get; set; }
        public long ModifiedTicks { get; set; }
        public string Extension { get; set; }
        internal Photo CopyForReview()
        {
            var copy = (Photo)MemberwiseClone();
            copy.PropertyChanged = null;
            copy.IsMarked = false;
            return copy;
        }
        public string RootFolder { get; set; }
        public bool IsVideo { get { return Video.IsVideo(Extension); } }
        public string DetailFormat { get { return (Extension ?? "").TrimStart('.').ToUpperInvariant(); } }

        private static readonly string[] SizeUnits = { "B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB" };
        public string DetailSize
        {
            get
            {
                double value = Size;
                int unit = 0;
                while (value >= 1024 && unit < SizeUnits.Length - 1)
                {
                    value /= 1024;
                    unit++;
                }
                return value.ToString(unit == 0 ? "0" : "0.#", CultureInfo.GetCultureInfo("es-ES")) + " " + SizeUnits[unit];
            }
        }
        public string DetailLocation
        {
            get { return PlaceName ?? ""; }
        }

        private static string GetLocationKey(string coordinates)
        {
            if (String.IsNullOrEmpty(coordinates)) return null;
            string[] parts = coordinates.Split(',');
            double lat, lon;
            if (parts.Length != 2 ||
                !Double.TryParse(parts[0], NumberStyles.Float, CultureInfo.InvariantCulture, out lat) ||
                !Double.TryParse(parts[1], NumberStyles.Float, CultureInfo.InvariantCulture, out lon) ||
                Double.IsNaN(lat) || Double.IsNaN(lon) || Math.Abs(lat) > 90 || Math.Abs(lon) > 180) return null;
            return String.Format(CultureInfo.InvariantCulture, "{0:F3},{1:F3}", lat, lon);
        }

        public static string PlaceLabel(string place, string locality)
        {
            if (place == "Ubicación GPS" || place == "Lugar GPS") place = null;
            if (locality == "Localidad pendiente") locality = null;
            if (String.IsNullOrWhiteSpace(place)) return locality;
            if (String.IsNullOrWhiteSpace(locality) || String.Equals(place, locality, StringComparison.OrdinalIgnoreCase)) return place;
            return place + PlaceSeparator + locality;
        }

        public static void ApplyPlaces(IEnumerable<Photo> photos, IDictionary<string, string> names)
        {
            foreach (var photo in photos)
            {
                string label;
                if (photo.LocationKey != null && names.TryGetValue(photo.LocationKey, out label))
                {
                    photo.PlaceName = label;
                    photo.PlaceIsApproximate = false;
                }
            }
        }
    }

    public sealed class GalleryRow
    {
        public int MonthIndex { get; set; }
        public string Heading { get; set; }
        public Photo Photo { get; set; }
        public List<Photo> Tiles { get; set; }
    }

    public sealed class GalleryMonth
    {
        public int Key { get; set; }
        public int YearIndex { get; set; }
        public int RowIndex { get; set; }
        public string Label { get; set; }
    }

    public sealed class GalleryYear
    {
        public int Year { get; set; }
        public int MonthIndex { get; set; }
    }

    public sealed class Timeline
    {
        private static readonly CultureInfo Spanish = CultureInfo.GetCultureInfo("es-ES");
        private readonly Dictionary<string, int> photoRows = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<int, int> monthRows = new Dictionary<int, int>();

        public List<GalleryRow> Rows { get; private set; }
        public List<GalleryMonth> Months { get; private set; }
        public List<GalleryMonth> AvailableMonths { get; private set; }
        public List<string> AvailablePlaces { get; private set; }
        public List<GalleryYear> Years { get; private set; }
        public int PhotoCount { get; private set; }
        public int KindCount { get; private set; }
        public double[] DetailWidths { get; private set; }

        private Timeline()
        {
            Rows = new List<GalleryRow>();
            Months = new List<GalleryMonth>();
            Years = new List<GalleryYear>();
        }

        private static int MonthKey(Photo photo)
        {
            return photo.DateTaken.Year * 12 + photo.DateTaken.Month;
        }

        private static bool Contains(string value, string query)
        {
            return value != null && value.IndexOf(query, StringComparison.OrdinalIgnoreCase) >= 0;
        }

        public static Timeline Build(IEnumerable<Photo> photos, string query, int columns,
            string sortColumn, bool descending, bool showVideos)
        {
            return Build(photos, query, columns, sortColumn, descending, showVideos, 0);
        }

        public static Timeline Build(IEnumerable<Photo> photos, string query, int columns,
            string sortColumn, bool descending, bool showVideos, int monthFilter)
        {
            return Build(photos, query, columns, sortColumn, descending, showVideos, monthFilter, "");
        }

        public static Timeline Build(IEnumerable<Photo> photos, string query, int columns,
            string sortColumn, bool descending, bool showVideos, int monthFilter, string placeFilter)
        {
            var matches = new List<Photo>();
            var availableMonths = new SortedDictionary<int, DateTime>();
            var availablePlaces = new SortedSet<string>(StringComparer.Create(Spanish, true));
            if (!String.IsNullOrEmpty(placeFilter)) availablePlaces.Add(placeFilter);
            int kindCount = 0;
            foreach (var photo in photos)
            {
                if (photo.IsVideo != showVideos) continue;
                kindCount++;
                if (query.Length == 0 || Contains(photo.Name, query) || Contains(photo.Camera, query) ||
                    Contains(photo.DateSource, query) || Contains(photo.PlaceName, query) || Contains(photo.Path, query))
                {
                    int key = MonthKey(photo);
                    if (!availableMonths.ContainsKey(key)) availableMonths.Add(key, photo.DateTaken);
                    if (monthFilter == 0 || monthFilter == key)
                    {
                        if (!String.IsNullOrWhiteSpace(photo.LocalityName)) availablePlaces.Add(photo.LocalityName);
                        if (String.IsNullOrEmpty(placeFilter) ||
                            String.Equals(placeFilter, photo.LocalityName, StringComparison.OrdinalIgnoreCase)) matches.Add(photo);
                    }
                }
            }
            if (monthFilter != 0 && !availableMonths.ContainsKey(monthFilter))
                availableMonths.Add(monthFilter, new DateTime((monthFilter - 1) / 12, (monthFilter - 1) % 12 + 1, 1));
            matches.Sort((left, right) => Compare(left, right, sortColumn, descending));

            var timeline = new Timeline { PhotoCount = matches.Count, KindCount = kindCount };
            timeline.AvailableMonths = new List<GalleryMonth> { new GalleryMonth { Label = "" } };
            foreach (var month in availableMonths.Reverse())
                timeline.AvailableMonths.Add(new GalleryMonth { Key = month.Key,
                    Label = Spanish.TextInfo.ToTitleCase(month.Value.ToString("MMMM yyyy", Spanish)) });
            timeline.AvailablePlaces = availablePlaces.ToList();
            if (columns == 0) timeline.DetailWidths = MeasureDetails(matches);
            GalleryRow row = null;
            int currentMonth = -1;
            foreach (var photo in matches)
            {
                int month = MonthKey(photo);
                if (month != currentMonth)
                {
                    string label = Spanish.TextInfo.ToTitleCase(photo.DateTaken.ToString("MMMM yyyy", Spanish));
                    timeline.monthRows.Add(month, timeline.Rows.Count);
                    int year = photo.DateTaken.Year;
                    if (timeline.Years.Count == 0 || timeline.Years[timeline.Years.Count - 1].Year != year)
                        timeline.Years.Add(new GalleryYear { Year = year, MonthIndex = timeline.Months.Count });
                    timeline.Months.Add(new GalleryMonth
                    {
                        Key = month, Label = label, RowIndex = timeline.Rows.Count, YearIndex = timeline.Years.Count - 1
                    });
                    timeline.Rows.Add(new GalleryRow { MonthIndex = timeline.Months.Count - 1, Heading = label });
                    currentMonth = month;
                    row = null;
                }

                timeline.photoRows.Add(photo.Path, columns == 0 || row == null || row.Tiles.Count == columns
                    ? timeline.Rows.Count : timeline.Rows.Count - 1);
                if (columns == 0)
                    timeline.Rows.Add(new GalleryRow { MonthIndex = timeline.Months.Count - 1, Photo = photo });
                else
                {
                    if (row == null || row.Tiles.Count == columns)
                    {
                        row = new GalleryRow { MonthIndex = timeline.Months.Count - 1, Tiles = new List<Photo>(columns) };
                        timeline.Rows.Add(row);
                    }
                    row.Tiles.Add(photo);
                }
            }
            return timeline;
        }

        private static double[] MeasureDetails(List<Photo> photos)
        {
            var font = new Typeface("Segoe UI");
            GlyphTypeface glyphs;
            font.TryGetGlyphTypeface(out glyphs);
            var characterWidths = new Dictionary<char, double>();
            double name = 0, date = 0, format = 0, size = 0;
            foreach (var photo in photos)
            {
                name = Math.Max(name, MeasureCell(photo.Name, font, glyphs, characterWidths));
                date = Math.Max(date, MeasureCell(photo.DateTaken.ToString("dd/MM/yyyy HH:mm", Spanish), font, glyphs, characterWidths));
                format = Math.Max(format, MeasureCell(photo.DetailFormat, font, glyphs, characterWidths));
                size = Math.Max(size, MeasureCell(photo.DetailSize, font, glyphs, characterWidths));
            }
            return new[] { ColumnWidth(name, "Nombre", font, glyphs, characterWidths), ColumnWidth(date, "Fecha de creación", font, glyphs, characterWidths),
                ColumnWidth(format, "Formato", font, glyphs, characterWidths), ColumnWidth(size, "Tamaño", font, glyphs, characterWidths),
                140d };
        }

        private static double ColumnWidth(double content, string heading, Typeface font, GlyphTypeface glyphs, Dictionary<char, double> characterWidths)
        {
            return Math.Ceiling(Math.Max(content, MeasureCell(heading, font, glyphs, characterWidths)) + 22);
        }

        private static double MeasureCell(string text, Typeface font, GlyphTypeface glyphs, Dictionary<char, double> characterWidths)
        {
            if (String.IsNullOrEmpty(text)) return 0;
            const double fontSize = 12;
            double width = 0;
            if (glyphs != null)
            {
                foreach (char character in text)
                {
                    double advance;
                    if (!characterWidths.TryGetValue(character, out advance))
                    {
                        ushort glyph;
                        if (!glyphs.CharacterToGlyphMap.TryGetValue(character, out glyph))
                        {
                            return new FormattedText(text, Spanish, FlowDirection.LeftToRight,
                                font, fontSize, Brushes.Black, 1).WidthIncludingTrailingWhitespace;
                        }
                        advance = glyphs.AdvanceWidths[glyph];
                        characterWidths.Add(character, advance);
                    }
                    width += advance;
                }
                return width * fontSize;
            }
            return new FormattedText(text, Spanish, FlowDirection.LeftToRight, font, fontSize, Brushes.Black, 1)
                .WidthIncludingTrailingWhitespace;
        }

        private static int Compare(Photo left, Photo right, string sortColumn, bool descending)
        {
            int result = MonthKey(right).CompareTo(MonthKey(left));
            if (result != 0) return result;
            switch (sortColumn)
            {
                case "Name": result = StringComparer.OrdinalIgnoreCase.Compare(left.Name, right.Name); break;
                case "Format": result = StringComparer.OrdinalIgnoreCase.Compare(left.DetailFormat, right.DetailFormat); break;
                case "Location": result = StringComparer.OrdinalIgnoreCase.Compare(left.DetailLocation, right.DetailLocation); break;
                case "Size": result = left.Size.CompareTo(right.Size); break;
                default: result = left.DateTaken.CompareTo(right.DateTaken); break;
            }
            if (result != 0) return descending ? -result : result;
            return StringComparer.OrdinalIgnoreCase.Compare(left.Path, right.Path);
        }

        public int FindRow(Photo photo, int month)
        {
            int index;
            if (photo != null && photoRows.TryGetValue(photo.Path, out index)) return index;
            return monthRows.TryGetValue(month, out index) ? index : 0;
        }

        public bool Contains(string path) { return photoRows.ContainsKey(path); }

        public static ScrollViewer FindScrollViewer(DependencyObject node)
        {
            for (int i = 0; i < VisualTreeHelper.GetChildrenCount(node); i++)
            {
                var child = VisualTreeHelper.GetChild(node, i);
                var viewer = child as ScrollViewer ?? FindScrollViewer(child);
                if (viewer != null) return viewer;
            }
            return null;
        }
    }

    public sealed class ScrollThumbViewport : System.Windows.Data.IMultiValueConverter
    {
        public object Convert(object[] values, Type targetType, object parameter, CultureInfo culture)
        {
            if (!(values[0] is double) || !(values[1] is double) ||
                !(values[2] is double) || !(values[3] is double))
                return DependencyProperty.UnsetValue;

            double viewport = (double)values[0];
            double range = (double)values[1] - (double)values[2];
            double length = (double)values[3];
            if (range <= 0 || length <= 0 || Double.IsNaN(viewport)) return viewport;

            double factor;
            if (!(values[4] is double) || (factor = (double)values[4]) == 1) return viewport;

            double naturalLength = length * viewport / (range + viewport);
            double minimumLength = factor > 1 ? length * 0.14 : 0;
            double thumbLength = Math.Min(length - 1, Math.Max(minimumLength, factor * Math.Max(8, naturalLength)));
            if (thumbLength <= 0) return viewport;
            return range * thumbLength / (length - thumbLength);
        }

        public object[] ConvertBack(object value, Type[] targetTypes, object parameter, CultureInfo culture)
        {
            throw new NotSupportedException();
        }
    }

    public sealed class GalleryTemplates : DataTemplateSelector
    {
        public DataTemplate Heading { get; set; }
        public DataTemplate Details { get; set; }
        public DataTemplate Icons { get; set; }

        public override DataTemplate SelectTemplate(object item, DependencyObject container)
        {
            var row = item as GalleryRow;
            if (row == null) return null;
            if (row.Heading != null) return Heading;
            return row.Photo != null ? Details : Icons;
        }
    }

    public sealed class DuplicateScan
    {
        private readonly CancellationTokenSource cancellation = new CancellationTokenSource();
        private volatile int checkedFiles;
        private volatile int candidateCount;
        private volatile int skippedFiles;

        public Task<List<Photo[]>> Work { get; private set; }
        public int TotalFiles { get; private set; }
        public List<Photo[]> UnconfirmedGroups { get; private set; }
        public int Percent
        {
            get
            {
                int candidates = candidateCount;
                return candidates == 0 ? 0 : (int)(100L * checkedFiles / candidates);
            }
        }
        public int CandidateCount { get { return candidateCount; } }
        public int SkippedFiles { get { return skippedFiles; } }

        public DuplicateScan(IEnumerable<Photo> catalog)
        {
            var snapshot = catalog.ToArray();
            TotalFiles = snapshot.Length;
            Work = Task.Run(() => Compare(snapshot, cancellation.Token), cancellation.Token);
        }

        public void Cancel() { cancellation.Cancel(); }

        private const int SampleBlockSize = 64 * 1024;
        private const long SamplingThreshold = 1024 * 1024;

        private List<Photo[]> Compare(Photo[] photos, CancellationToken token)
        {
            var candidates = photos.GroupBy(photo => photo.Size).Where(group => group.Count() > 1).ToArray();
            candidateCount = candidates.Sum(group => group.Count());
            var results = new List<Photo[]>();
            var buffer = new byte[256 * 1024];
            using (var hash = SHA256.Create())
            {
                foreach (var group in candidates)
                {
                    token.ThrowIfCancellationRequested();
                    if (group.Key < SamplingThreshold)
                    {
                        AddMatches(results, GroupByDigest(group, false, hash, buffer, token));
                        continue;
                    }

                    // A mismatch in either sample rules out exact equality.
                    foreach (var files in GroupByDigest(group, true, hash, buffer, token).Values)
                    {
                        if (files.Count == 1) checkedFiles++;
                        else AddMatches(results, GroupByDigest(files, false, hash, buffer, token));
                    }
                }
            }
            var confirmedPaths = new HashSet<string>(results.SelectMany(group => group)
                .Select(photo => photo.Path), StringComparer.OrdinalIgnoreCase);
            UnconfirmedGroups = candidates.Select(group => group.Where(photo => !confirmedPaths.Contains(photo.Path))
                .Select(photo => photo.CopyForReview()).ToArray())
                .Where(group => group.Length > 0).ToList();
            return results;
        }

        private Dictionary<string, List<Photo>> GroupByDigest(IEnumerable<Photo> photos, bool sample,
            HashAlgorithm hash, byte[] buffer, CancellationToken token)
        {
            var groups = new Dictionary<string, List<Photo>>();
            foreach (var photo in photos)
            {
                token.ThrowIfCancellationRequested();
                string digest;
                try { digest = ReadDigest(photo, sample, hash, buffer, token); }
                catch (IOException) { skippedFiles++; checkedFiles++; continue; }
                catch (UnauthorizedAccessException) { skippedFiles++; checkedFiles++; continue; }

                List<Photo> files;
                if (!groups.TryGetValue(digest, out files))
                    groups.Add(digest, files = new List<Photo>());
                files.Add(photo);
                if (!sample) checkedFiles++;
            }
            return groups;
        }

        private static string ReadDigest(Photo photo, bool sample, HashAlgorithm hash, byte[] buffer,
            CancellationToken token)
        {
            using (var stream = new FileStream(photo.Path, FileMode.Open, FileAccess.Read, FileShare.Read,
                sample ? SampleBlockSize : buffer.Length, sample ? FileOptions.RandomAccess : FileOptions.SequentialScan))
            {
                if (stream.Length != photo.Size ||
                    File.GetLastWriteTimeUtc(photo.Path).Ticks != photo.ModifiedTicks ||
                    (photo.CreatedTicks != 0 && File.GetCreationTimeUtc(photo.Path).Ticks != photo.CreatedTicks))
                    throw new IOException("El archivo cambió desde que se catalogó.");

                hash.Initialize();
                if (sample)
                {
                    HashSampleBlock(stream, hash, buffer);
                    token.ThrowIfCancellationRequested();
                    stream.Seek(-SampleBlockSize, SeekOrigin.End);
                    HashSampleBlock(stream, hash, buffer);
                }
                else
                {
                    int count;
                    while ((count = stream.Read(buffer, 0, buffer.Length)) != 0)
                    {
                        token.ThrowIfCancellationRequested();
                        hash.TransformBlock(buffer, 0, count, buffer, 0);
                    }
                }
                hash.TransformFinalBlock(buffer, 0, 0);
                return Convert.ToBase64String(hash.Hash);
            }
        }

        private static void HashSampleBlock(Stream stream, HashAlgorithm hash, byte[] buffer)
        {
            int read = 0;
            while (read < SampleBlockSize)
            {
                int count = stream.Read(buffer, read, SampleBlockSize - read);
                if (count == 0) throw new EndOfStreamException();
                read += count;
            }
            hash.TransformBlock(buffer, 0, read, buffer, 0);
        }

        private static void AddMatches(List<Photo[]> results, Dictionary<string, List<Photo>> groups)
        {
            foreach (var files in groups.Values)
            {
                if (files.Count < 2) continue;
                results.Add(files.OrderBy(photo => photo.CreatedTicks > 0 ? photo.CreatedTicks : long.MaxValue)
                    .ThenBy(photo => photo.Path, StringComparer.OrdinalIgnoreCase)
                    .Select(photo => photo.CopyForReview()).ToArray());
            }
        }
        public static List<GalleryRow> BuildRows(List<Photo[]> groups, int columns, bool previewOnly)
        {
            var rows = new List<GalleryRow>();
            for (int i = 0; i < groups.Count; i++)
            {
                var files = groups[i];
                string heading = previewOnly
                    ? String.Format("{0:N0} bytes · {1} sin coincidencia confirmada", files[0].Size, files.Length)
                    : String.Format("Grupo {0} · {1} archivos idénticos", i + 1, files.Length);
                rows.Add(new GalleryRow { Heading = heading });
                for (int j = 0; j < files.Length; j += columns)
                    rows.Add(new GalleryRow { Tiles = files.Skip(j).Take(columns).ToList() });
            }
            return rows;
        }

        public static void RemoveRecycled(List<Photo[]> groups, IEnumerable<string> paths, bool keepSingletons)
        {
            var removed = new HashSet<string>(paths, StringComparer.OrdinalIgnoreCase);
            for (int i = groups.Count - 1; i >= 0; i--)
            {
                var remaining = groups[i].Where(photo => !removed.Contains(photo.Path)).ToArray();
                if (remaining.Length < (keepSingletons ? 1 : 2)) groups.RemoveAt(i);
                else groups[i] = remaining;
            }
        }
    }

    public static class Thumbnail
    {
        private static readonly SemaphoreSlim ThumbnailDecoders = new SemaphoreSlim(2);
        private static readonly SemaphoreSlim VideoThumbnailDecoder = new SemaphoreSlim(1);
        private static readonly SemaphoreSlim PreviewDecoder = new SemaphoreSlim(1);
        private static readonly Dictionary<string, BitmapSource> Cache = new Dictionary<string, BitmapSource>();
        private static readonly Queue<string> CacheOrder = new Queue<string>();
        private const int CacheCapacity = 144;
        private static readonly DependencyProperty RequestProperty = DependencyProperty.RegisterAttached(
            "Request", typeof(CancellationTokenSource), typeof(Thumbnail));

        public static readonly DependencyProperty PhotoProperty = DependencyProperty.RegisterAttached(
            "Photo", typeof(Photo), typeof(Thumbnail), new PropertyMetadata(null, OnPhotoChanged));

        public static void SetPhoto(DependencyObject target, Photo photo) { target.SetValue(PhotoProperty, photo); }
        public static Photo GetPhoto(DependencyObject target) { return (Photo)target.GetValue(PhotoProperty); }

        public static bool IsLoading(Image image) { return image.GetValue(RequestProperty) != null; }

        private static void OnPhotoChanged(DependencyObject target, DependencyPropertyChangedEventArgs args)
        {
            var image = (Image)target;
            if (args.OldValue == null)
            {
                if (args.NewValue == null) return;
                image.Loaded += OnLoaded;
                image.Unloaded += OnUnloaded;
            }
            else if (args.NewValue == null)
            {
                image.Loaded -= OnLoaded;
                image.Unloaded -= OnUnloaded;
            }
            Clear(image);
            if (image.IsLoaded && args.NewValue != null) Load(image);
        }

        private static void OnLoaded(object sender, RoutedEventArgs args) { Load((Image)sender); }
        private static void OnUnloaded(object sender, RoutedEventArgs args) { Clear((Image)sender); }

        private static void Clear(Image image)
        {
            var previous = (CancellationTokenSource)image.GetValue(RequestProperty);
            if (previous != null) previous.Cancel();
            image.ClearValue(RequestProperty);
            image.Source = null;
        }

        private static async void Load(Image image)
        {
            var photo = GetPhoto(image);
            if (photo == null || image.GetValue(RequestProperty) != null) return;
            bool enlarged = image.Name == "LargePhoto";
            bool small = !enlarged && image.Name != "Preview";
            bool video = photo.IsVideo;
            var decoders = video ? VideoThumbnailDecoder : (small ? ThumbnailDecoders : PreviewDecoder);
            string path = photo.Path;
            string key = path + "|" + photo.ModifiedTicks + "|" + photo.Size;
            bool portrait = photo.Height > photo.Width;
            BitmapSource bitmap;
            if (small)
            {
                lock (Cache)
                {
                    if (Cache.TryGetValue(key, out bitmap))
                    {
                        image.Source = bitmap;
                        return;
                    }
                }
            }

            var request = new CancellationTokenSource();
            image.SetValue(RequestProperty, request);
            try
            {
                bitmap = await Task.Run(async () =>
                {
                    await decoders.WaitAsync(request.Token).ConfigureAwait(false);
                    try
                    {
                        request.Token.ThrowIfCancellationRequested();
                        var decoded = video ? Video.Thumbnail(path, 240) : DecodeWithFallback(path, portrait, enlarged ? 2400 : (small ? 240 : 720));
                        if (small && !request.IsCancellationRequested)
                        {
                            lock (Cache)
                            {
                                if (!Cache.ContainsKey(key))
                                {
                                    if (Cache.Count == CacheCapacity) Cache.Remove(CacheOrder.Dequeue());
                                    Cache.Add(key, decoded);
                                    CacheOrder.Enqueue(key);
                                }
                            }
                        }
                        return decoded;
                    }
                    finally { decoders.Release(); }
                });
                if (!request.IsCancellationRequested && Object.ReferenceEquals(image.GetValue(RequestProperty), request))
                    image.Source = bitmap;
            }
            catch (Exception) { }
            finally
            {
                if (Object.ReferenceEquals(image.GetValue(RequestProperty), request))
                    image.ClearValue(RequestProperty);
                request.Dispose();
            }
        }

        private static BitmapSource DecodeWithFallback(string path, bool portrait, int size)
        {
            try { return Decode(path, portrait, size); }
            catch (NotSupportedException) { }
            catch (FileFormatException) { }
            catch (System.Runtime.InteropServices.COMException) { }
            return Video.Thumbnail(path, size);
        }

        private static BitmapSource Decode(string path, bool portrait, int size)
        {
            using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                int orientation = 1;
                if (JpegOrientation.Supports(path))
                {
                    int? embedded = null;
                    try { embedded = JpegOrientation.ReadEmbedded(stream); }
                    catch (InvalidDataException) { }
                    catch (EndOfStreamException) { }
                    stream.Position = 0;
                    orientation = embedded ?? PhotoMetadata.ReadXmpOrientation(stream);
                    stream.Position = 0;
                }
                var bitmap = new BitmapImage();
                bitmap.BeginInit();
                bitmap.CacheOption = BitmapCacheOption.OnLoad;
                if (portrait) bitmap.DecodePixelHeight = size;
                else bitmap.DecodePixelWidth = size;
                bitmap.StreamSource = stream;
                bitmap.EndInit();
                bitmap.Freeze();
                switch (orientation)
                {
                    case 2: return Orient(bitmap, new Matrix(-1, 0, 0, 1, 0, 0));
                    case 3: return Orient(bitmap, new Matrix(-1, 0, 0, -1, 0, 0));
                    case 4: return Orient(bitmap, new Matrix(1, 0, 0, -1, 0, 0));
                    case 5: return Orient(bitmap, new Matrix(0, 1, 1, 0, 0, 0));
                    case 6: return Orient(bitmap, new Matrix(0, 1, -1, 0, 0, 0));
                    case 7: return Orient(bitmap, new Matrix(0, -1, -1, 0, 0, 0));
                    case 8: return Orient(bitmap, new Matrix(0, -1, 1, 0, 0, 0));
                    default: return bitmap;
                }
            }
        }

        private static BitmapSource Orient(BitmapSource bitmap, Matrix matrix)
        {
            var oriented = new TransformedBitmap(bitmap, new MatrixTransform(matrix));
            oriented.Freeze();
            return oriented;
        }
    }
}
