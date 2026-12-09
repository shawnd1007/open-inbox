using System.Security.Cryptography;
using System.Text;
using System.Windows;
using System.Windows.Media;

namespace OpenInbox.Windows;

internal enum AccountSwatch { Blue, Orange, Green, Purple, Rose, Teal, Amber, Slate }

internal static class AccountColors
{
    public static IReadOnlyList<AccountSwatch> Swatches { get; } = Enum.GetValues<AccountSwatch>();

    private static readonly (uint Light, uint Dark)[] Tones =
    [
        (0x1767B1, 0x78BAFF), (0xA54414, 0xFDB57F), (0x1C784B, 0x70DA9C), (0x7044A6, 0xC4A5FF),
        (0xB52F59, 0xFF9BB9), (0x087181, 0x6DDBE1), (0x805B00, 0xF9D67D), (0x526077, 0xA8B6D1)
    ];

    private static readonly Brush[] LightSwatches = Tones.Select(tone => MakeBrush(tone.Light)).ToArray();
    private static readonly Brush[] DarkSwatches = Tones.Select(tone => MakeBrush(tone.Dark)).ToArray();

    public static Brush SwatchBrush(AccountSwatch swatch, bool dark) =>
        (dark ? DarkSwatches : LightSwatches)[(int)swatch];

    public static AccountSwatch? Selected(string accountId, IReadOnlyDictionary<string, string> choices) =>
        choices.TryGetValue(PreferenceKey(accountId), out var raw) && Enum.TryParse<AccountSwatch>(raw, true, out var swatch)
            && Enum.IsDefined(swatch) ? swatch : null;

    public static void SetChoice(string accountId, AccountSwatch? swatch, Dictionary<string, string> choices)
    {
        string key = PreferenceKey(accountId);
        if (swatch is { } selected)
            choices[key] = selected.ToString().ToLowerInvariant();
        else
            choices.Remove(key);
    }

    public static AccountSwatch Resolve(string accountId, IEnumerable<string> accountIds, IReadOnlyDictionary<string, string> choices)
    {
        if (Selected(accountId, choices) is { } choice)
            return choice;

        var accounts = accountIds.Distinct(StringComparer.Ordinal).OrderBy(id => id, StringComparer.Ordinal)
            .Select(id => (Id: id, Swatch: Selected(id, choices))).ToArray();
        var used = accounts.Select(account => account.Swatch).OfType<AccountSwatch>().ToHashSet();
        foreach (var (id, swatch) in accounts.Where(account => account.Swatch is null))
        {
            var start = StartingIndex(id);
            var available = Enumerable.Range(0, Swatches.Count)
                .Select(offset => Swatches[(start + offset) % Swatches.Count])
                .FirstOrDefault(swatch => !used.Contains(swatch), Swatches[start]);
            if (id == accountId)
                return available;
            used.Add(available);
        }
        return Swatches[StartingIndex(accountId)];
    }

    public static Brush BadgeBackground(Brush accent, bool solid = true)
    {
        if (solid || accent is not SolidColorBrush foreground ||
            Application.Current.TryFindResource("SurfaceBrush") is not SolidColorBrush background)
            return accent;

        static byte Mix(byte tint, byte surface) => (byte)Math.Round(tint * 0.14 + surface * 0.86);
        var tint = foreground.Color;
        var surface = background.Color;
        return MakeBrush(Color.FromRgb(Mix(tint.R, surface.R), Mix(tint.G, surface.G), Mix(tint.B, surface.B)));
    }

    public static Brush BadgeForeground(Brush background, string? preferredText = null)
    {
        if (background is not SolidColorBrush solid)
            return (Brush)Application.Current.FindResource("TextBrush");

        double luminance = Luminance(solid.Color);
        if (ColorFromHex(preferredText) is { } requested)
        {
            double text = Luminance(requested);
            if ((Math.Max(luminance, text) + 0.05) / (Math.Min(luminance, text) + 0.05) >= 4.5)
                return MakeBrush(requested);
        }
        return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05) ? Brushes.Black : Brushes.White;
    }

    public static Brush? BrushFromHex(string? value) => ColorFromHex(value) is { } color ? MakeBrush(color) : null;

    public static SolidColorBrush MakeBrush(uint rgb) => MakeBrush(Color.FromRgb((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));

    private static SolidColorBrush MakeBrush(Color color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }

    private static Color? ColorFromHex(string? value) => value is { Length: 7 } && value[0] == '#' &&
        uint.TryParse(value.AsSpan(1), System.Globalization.NumberStyles.AllowHexSpecifier, null, out uint rgb)
        ? Color.FromRgb((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb) : null;

    private static double Luminance(Color color)
    {
        static double Channel(byte value)
        {
            double channel = value / 255.0;
            return channel <= 0.04045 ? channel / 12.92 : Math.Pow((channel + 0.055) / 1.055, 2.4);
        }
        return 0.2126 * Channel(color.R) + 0.7152 * Channel(color.G) + 0.0722 * Channel(color.B);
    }

    private static byte[] Hash(string accountId) => SHA256.HashData(Encoding.UTF8.GetBytes(accountId));
    private static string PreferenceKey(string accountId) => Convert.ToBase64String(Hash(accountId));
    private static int StartingIndex(string accountId) => Hash(accountId)[0] % Swatches.Count;
}
