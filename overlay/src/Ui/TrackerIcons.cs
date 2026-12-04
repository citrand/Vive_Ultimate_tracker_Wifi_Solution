using System.Runtime.InteropServices;
using Avalonia;
using Avalonia.Media.Imaging;
using Avalonia.Platform;

namespace UtkOverlay.Ui;

/// <summary>
/// Draws a tracker's status icon the way SteamVR's dashboard does: the driver's icon shape,
/// recoloured by state. Not connected: flat grey. Tracking: filled with a green-to-blue gradient.
/// Connected but not tracking: caution yellow (SteamVR outlines it). Dark details stay dark.
/// </summary>
internal static class TrackerIcons
{
    private static readonly Dictionary<(string, TrackerState), Bitmap?> Cache = new();

    public static Bitmap? Get(string path, TrackerState state)
    {
        if (path.Length == 0)
            return null;
        if (Cache.TryGetValue((path, state), out var icon))
            return icon;
        try
        {
            icon = Tint(new Bitmap(path), state);
        }
        catch (Exception ex)
        {
            Log.Error($"Tracker icon {path}: {ex.Message}");
        }
        Cache[(path, state)] = icon;
        return icon;
    }

    private static Bitmap Tint(Bitmap source, TrackerState state)
    {
        var size = source.PixelSize;
        int width = size.Width, height = size.Height, stride = width * 4;
        var pixels = new byte[stride * height];
        var output = new WriteableBitmap(size, new Vector(96, 96), PixelFormat.Bgra8888, AlphaFormat.Premul);
        using var buffer = output.Lock();
        // Read the source as premultiplied BGRA through the output's own buffer.
        source.CopyPixels(new PixelRect(size), buffer.Address, pixels.Length, stride);
        Marshal.Copy(buffer.Address, pixels, 0, pixels.Length);

        // Brightness of each pixel's straight colour, scaled so the icon's body is 1 and its
        // dark details (rings, the triangle) stay dark.
        var light = new float[width * height];
        var alpha = new float[width * height];
        var brightest = 0f;
        for (var p = 0; p < light.Length; p++)
        {
            var a = pixels[p * 4 + 3];
            alpha[p] = a / 255f;
            if (a == 0)
                continue;
            light[p] = Math.Max(pixels[p * 4], Math.Max(pixels[p * 4 + 1], pixels[p * 4 + 2])) / (float)a;
            if (a > 128)
                brightest = Math.Max(brightest, light[p]);
        }
        for (var p = 0; p < light.Length; p++)
            light[p] = brightest > 0 ? Math.Clamp(light[p] / brightest, 0f, 1f) : 1f;

        for (var y = 0; y < height; y++)
        for (var x = 0; x < width; x++)
        {
            var p = y * width + x;
            var (r, g, b) = Colour(state, y / (float)(height - 1));
            var shade = 0.22f + 0.78f * light[p];
            var a = alpha[p];
            pixels[p * 4] = (byte)(b * shade * a);
            pixels[p * 4 + 1] = (byte)(g * shade * a);
            pixels[p * 4 + 2] = (byte)(r * shade * a);
            pixels[p * 4 + 3] = (byte)(a * 255);
        }
        Marshal.Copy(pixels, 0, buffer.Address, pixels.Length);
        return output;
    }

    // t runs 0..1 from the top of the icon to the bottom: green, then blue, as SteamVR draws it.
    private static (float r, float g, float b) Colour(TrackerState state, float t) => state switch
    {
        TrackerState.Disconnected => (0x55, 0x55, 0x58),
        // SteamVR draws "connected, not tracking" as a gradient outline, which is hard to tell
        // apart in a headset; WinUI's caution yellow says "lost" at a glance.
        TrackerState.Lost => (0xFC, 0xE1, 0x00),
        _ => t < 0.5f
            ? Mix((0x34, 0xD8, 0x8C), (0x33, 0x9C, 0xE0), t * 2)
            : Mix((0x33, 0x9C, 0xE0), (0x40, 0x52, 0xF5), (t - 0.5f) * 2),
    };

    private static (float, float, float) Mix((int r, int g, int b) a, (int r, int g, int b) b, float t) =>
        (a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t);
}
