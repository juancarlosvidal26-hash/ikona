using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Web.Script.Serialization;

namespace FotoArchivo
{
    public sealed class CatalogJournal
    {
        private readonly List<KeyValuePair<string, string>> roots = new List<KeyValuePair<string, string>>();

        public Dictionary<string, Photo> Photos { get; private set; }

        public CatalogJournal(string[] folders)
        {
            Photos = new Dictionary<string, Photo>(StringComparer.OrdinalIgnoreCase);
            foreach (string folder in folders)
            {
                string path = Path.GetFullPath(folder);
                string prefix = path.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
                    + Path.DirectorySeparatorChar;
                roots.Add(new KeyValuePair<string, string>(prefix, folder));
            }
            roots.Sort((left, right) => right.Key.Length.CompareTo(left.Key.Length));
        }

        public string FindRoot(string path)
        {
            foreach (var root in roots)
            {
                if (path.StartsWith(root.Key, StringComparison.OrdinalIgnoreCase)) return root.Value;
            }
            return null;
        }

        public void Read(string path)
        {
            if (!File.Exists(path)) return;
            var serializer = new JavaScriptSerializer();
            using (var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var reader = new StreamReader(stream))
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                {
                    if (line.Length == 0) continue;
                    try { ApplyRecord(serializer.DeserializeObject(line) as Dictionary<string, object>); }
                    catch (ArgumentException) { }
                    catch (FormatException) { }
                    catch (InvalidCastException) { }
                    catch (OverflowException) { }
                }
            }
        }

        private void ApplyRecord(Dictionary<string, object> entry)
        {
            object value;
            if (entry == null || !entry.TryGetValue("Path", out value)) return;
            var path = value as string;
            if (String.IsNullOrEmpty(path)) return;
            var root = FindRoot(path);
            object previous;
            entry.TryGetValue("PreviousPath", out previous);
            var previousPath = previous as string;
            if (entry.TryGetValue("Removed", out value) && Object.Equals(value, true))
            {
                Photos.Remove(path);
                return;
            }
            if (!entry.ContainsKey("Date") || (root == null && previousPath == null)) return;
            var photo = new Photo
            {
                Name = Path.GetFileName(path),
                Path = path,
                RootFolder = root,
                DateTaken = DateTime.FromBinary(Number(entry, "Date")),
                DateSource = Text(entry, "DateSource"),
                CreatedTicks = Number(entry, "Created"),
                MetadataDate = DateTime.FromBinary(Number(entry, "MetadataDate")),
                OldestDateRead = Number(entry, "OldestDateRead") == 1 || Number(entry, "OldestPhotoDateRead") == 1,
                Location = Text(entry, "Location"),
                VideoLocationRead = Number(entry, "VideoLocationRead") == 1,
                Camera = Text(entry, "Camera"),
                Width = (int)Number(entry, "Width"),
                Height = (int)Number(entry, "Height"),
                Size = Number(entry, "Size"),
                ModifiedTicks = Number(entry, "Modified"),
                Rotation = (int)(Number(entry, "Rotation") % 360),
                Extension = Path.GetExtension(path).ToUpperInvariant()
            };
            if (previousPath != null) Photos.Remove(previousPath);
            if (root != null) Photos[path] = photo;
        }

        private static string Text(Dictionary<string, object> entry, string name)
        {
            object value;
            return entry.TryGetValue(name, out value) ? value as string ?? "" : "";
        }

        private static long Number(Dictionary<string, object> entry, string name)
        {
            object value;
            return entry.TryGetValue(name, out value) ? Convert.ToInt64(value, CultureInfo.InvariantCulture) : 0;
        }
    }

    public sealed class SuggestedPhotoName
    {
        public string CurrentName { get; set; }
        public string ProposedName { get; set; }
        public string Folder { get; set; }
        public string Status { get; set; }
        public string Source { get; set; }
        public string Target { get; set; }
        public Photo Photo { get; set; }
    }

    public sealed class OrganizationNames
    {
        public List<SuggestedPhotoName> Rows { get; private set; }
        public List<SuggestedPhotoName> Changes { get; private set; }

        public static OrganizationNames Build(IEnumerable<Photo> files)
        {
            var result = new OrganizationNames
            {
                Rows = new List<SuggestedPhotoName>(),
                Changes = new List<SuggestedPhotoName>()
            };
            var photos = new List<Photo>();
            var occupiedStems = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var file in files)
            {
                photos.Add(file);
                occupiedStems.Add(Path.Combine(Path.GetDirectoryName(file.Path), Path.GetFileNameWithoutExtension(file.Name)));
            }
            photos.Sort((left, right) =>
            {
                int order = left.DateTaken.CompareTo(right.DateTaken);
                return order != 0 ? order : StringComparer.OrdinalIgnoreCase.Compare(left.Path, right.Path);
            });

            var numbers = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
            foreach (var photo in photos)
            {
                string prefix = photo.DateTaken.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                string folder = Path.GetDirectoryName(photo.Path);
                string group = Path.Combine(folder, prefix);
                string name = photo.Name;
                string target = photo.Path;
                string stem = Path.GetFileNameWithoutExtension(name);
                int existingNumber;
                bool hasDateName = stem.StartsWith(prefix + " ", StringComparison.Ordinal) &&
                    stem.Length >= prefix.Length + 4 &&
                    Int32.TryParse(stem.Substring(prefix.Length + 1), NumberStyles.None, CultureInfo.InvariantCulture, out existingNumber) &&
                    existingNumber > 0;
                if (!hasDateName)
                {
                    int number;
                    numbers.TryGetValue(group, out number);
                    string targetStem;
                    do
                    {
                        number++;
                        string newStem = prefix + " " + number.ToString("D3", CultureInfo.InvariantCulture);
                        targetStem = Path.Combine(folder, newStem);
                        name = newStem + Path.GetExtension(photo.Name);
                        target = Path.Combine(folder, name);
                    }
                    while (occupiedStems.Contains(targetStem) || File.Exists(target) || Directory.Exists(target) ||
                           File.Exists(targetStem + ".AAE") || Directory.Exists(targetStem + ".AAE"));
                    numbers[group] = number;
                    occupiedStems.Add(targetStem);
                }
                var suggestion = new SuggestedPhotoName
                {
                    CurrentName = photo.Name, ProposedName = name, Folder = folder,
                    Source = photo.Path, Target = target, Photo = photo,
                    Status = hasDateName ? "Ya tiene el nombre correcto" : "Pendiente"
                };
                result.Rows.Add(suggestion);
                if (!String.Equals(suggestion.Source, suggestion.Target, StringComparison.Ordinal))
                    result.Changes.Add(suggestion);
            }
            return result;
        }
    }
}
