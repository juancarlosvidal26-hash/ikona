using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Compression;

namespace FotoArchivo
{
    public sealed class OfflineLocalities
    {
        private const double Radians = Math.PI / 180;
        private const double MaximumDistance = 15.0 / 6371;
        private static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;
        private readonly Dictionary<int, List<Locality>> bands = new Dictionary<int, List<Locality>>();
        private readonly Dictionary<string, string> cache = new Dictionary<string, string>(StringComparer.Ordinal);

        private sealed class Locality
        {
            public string Name;
            public double X, Y, Z;
        }

        public OfflineLocalities(string path)
        {
            using (var file = File.OpenRead(path))
            using (var gzip = new GZipStream(file, CompressionMode.Decompress))
            using (var reader = new StreamReader(gzip))
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                {
                    var fields = line.Split('\t');
                    double latitude, longitude;
                    if (fields.Length != 3 || !TryCoordinate(fields[1], fields[2], out latitude, out longitude))
                        continue;

                    var locality = new Locality { Name = fields[0] };
                    ToUnitVector(latitude, longitude, out locality.X, out locality.Y, out locality.Z);
                    int band = (int)Math.Floor(latitude);
                    List<Locality> places;
                    if (!bands.TryGetValue(band, out places))
                    {
                        places = new List<Locality>();
                        bands.Add(band, places);
                    }
                    places.Add(locality);
                }
            }
        }

        public void ApplyToCatalog(IEnumerable<Photo> photos)
        {
            foreach (var photo in photos) Apply(photo);
        }

        public void Apply(Photo photo)
        {
            if (photo.LocationKey == null || !String.IsNullOrEmpty(photo.PlaceName)) return;
            string name;
            if (!cache.TryGetValue(photo.LocationKey, out name))
            {
                var parts = photo.LocationKey.Split(',');
                double latitude, longitude;
                name = TryCoordinate(parts[0], parts[1], out latitude, out longitude)
                    ? FindNearest(latitude, longitude) : null;
                cache.Add(photo.LocationKey, name);
            }

            if (name == null) return;
            photo.PlaceName = name;
            photo.PlaceIsApproximate = true;
        }

        private string FindNearest(double latitude, double longitude)
        {
            double x, y, z;
            ToUnitVector(latitude, longitude, out x, out y, out z);
            int center = (int)Math.Floor(latitude);
            double best = Math.Cos(MaximumDistance);
            string nearest = null;
            // Fifteen kilometers spans less than one degree of latitude.
            for (int band = center - 1; band <= center + 1; band++)
            {
                List<Locality> places;
                if (!bands.TryGetValue(band, out places)) continue;
                foreach (var place in places)
                {
                    double proximity = x * place.X + y * place.Y + z * place.Z;
                    if (proximity <= best) continue;
                    best = proximity;
                    nearest = place.Name;
                }
            }
            return nearest;
        }

        private static bool TryCoordinate(string lat, string lon, out double latitude, out double longitude)
        {
            longitude = 0;
            return Double.TryParse(lat, NumberStyles.Float, Invariant, out latitude) &&
                Double.TryParse(lon, NumberStyles.Float, Invariant, out longitude) &&
                Math.Abs(latitude) <= 90 && Math.Abs(longitude) <= 180;
        }

        private static void ToUnitVector(double latitude, double longitude, out double x, out double y, out double z)
        {
            double lat = latitude * Radians;
            double lon = longitude * Radians;
            x = Math.Cos(lat) * Math.Cos(lon);
            y = Math.Cos(lat) * Math.Sin(lon);
            z = Math.Sin(lat);
        }
    }
}
