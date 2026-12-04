using System.Runtime.InteropServices;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.Input;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Platform;
using Avalonia.Threading;
using Valve.VR;

namespace UtkOverlay.Ui;

/// <summary>
/// Hosts an Avalonia view in an off-screen (headless) window, hands its frames to a SteamVR
/// overlay, and feeds the overlay's laser-pointer events back in as mouse input.
/// Call everything from the thread that set Avalonia up.
/// </summary>
internal sealed class OffscreenPanel
{
    private readonly Window _window;
    private readonly int _width;
    private readonly int _height;
    private byte[] _pixels = [];
    private byte[] _uploaded = [];
    private Point _pointer;
    private int _scrollSamples;

    // SteamVR's smooth scroll deltas are small per event; one wheel notch in Avalonia is ~50 px.
    private const double ScrollScale = 1.0;

    // SteamVR's mouse origin is the bottom-left corner; Avalonia's is the top-left.
    private Point PointerAt(in VREvent_t ev) => new(ev.data.mouse.x, _height - ev.data.mouse.y);

    public OffscreenPanel(Control view, object? dataContext, int width, int height)
    {
        _width = width;
        _height = height;
        _window = new Window
        {
            Width = width,
            Height = height,
            SizeToContent = SizeToContent.Manual,
            Background = Brushes.Transparent,
            TransparencyLevelHint = [WindowTransparencyLevel.Transparent],
            DataContext = dataContext,
            Content = view,
        };
        _window.Show();
    }

    public int Width => _width;
    public int Height => _height;

    /// <summary>Renders the current frame and returns it as straight-alpha RGBA, or null.</summary>
    public byte[]? Render()
    {
        Dispatcher.UIThread.RunJobs();
        using var frame = _window.CaptureRenderedFrame();
        if (frame is null)
            return null;

        var size = frame.PixelSize;
        var stride = size.Width * 4;
        if (_pixels.Length != stride * size.Height)
            _pixels = new byte[stride * size.Height];

        var handle = GCHandle.Alloc(_pixels, GCHandleType.Pinned);
        try
        {
            frame.CopyPixels(new PixelRect(size), handle.AddrOfPinnedObject(), _pixels.Length, stride);
        }
        finally
        {
            handle.Free();
        }

        ToStraightRgba(_pixels, frame.Format == PixelFormat.Bgra8888, frame.AlphaFormat == AlphaFormat.Premul);
        return _pixels;
    }

    /// <summary>
    /// Shows the current frame on the overlay through its GPU texture, unless it is the frame
    /// already there (no point copying the same pixels to the GPU again).
    /// </summary>
    public void Upload(ulong overlay, PanelTexture texture)
    {
        var pixels = Render();
        if (pixels is null || pixels.AsSpan().SequenceEqual(_uploaded))
            return;
        if (_uploaded.Length != pixels.Length)
            _uploaded = new byte[pixels.Length];
        pixels.CopyTo(_uploaded, 0);
        texture.Show(overlay, pixels);
    }

    /// <summary>Makes the next Upload send the frame even if it is the one already sent.</summary>
    public void ForgetUploaded() => _uploaded = [];

    /// <summary>
    /// Sends the current frame as raw pixels, once. For the dashboard tab icon: SteamVR's
    /// dashboard shows thumbnails set this way, but not ones given as a texture.
    /// </summary>
    public void UploadRaw(ulong overlay)
    {
        var pixels = Render();
        if (pixels is null)
            return;
        var handle = GCHandle.Alloc(pixels, GCHandleType.Pinned);
        try
        {
            var error = OpenVR.Overlay.SetOverlayRaw(overlay, handle.AddrOfPinnedObject(), (uint)_width, (uint)_height, 4);
            if (error != EVROverlayError.None)
                Log.Error($"SetOverlayRaw failed: {error}");
        }
        finally
        {
            handle.Free();
        }
    }

    /// <summary>For checking the design without a headset: writes the current frame as PNG.</summary>
    public void SavePng(string path)
    {
        Dispatcher.UIThread.RunJobs();
        using var frame = _window.CaptureRenderedFrame();
        frame?.Save(path, PngBitmapEncoderOptions.Default);
    }

    /// <summary>Lets the overlay take laser-pointer input, in this panel's pixel space.</summary>
    public void EnableInput(ulong overlay)
    {
        OpenVR.Overlay.SetOverlayInputMethod(overlay, VROverlayInputMethod.Mouse);
        var scale = new HmdVector2_t { v0 = _width, v1 = _height };
        OpenVR.Overlay.SetOverlayMouseScale(overlay, ref scale);
        // The thumbstick, while pointing at the panel, scrolls it.
        OpenVR.Overlay.SetOverlayFlag(overlay, VROverlayFlags.SendVRSmoothScrollEvents, true);
    }

    /// <summary>Forwards the overlay's pending mouse events. Returns true if any arrived.</summary>
    public bool PumpInput(ulong overlay)
    {
        var any = false;
        var ev = new VREvent_t();
        var size = (uint)Marshal.SizeOf<VREvent_t>();
        while (OpenVR.Overlay.PollNextOverlayEvent(overlay, ref ev, size))
        {
            switch ((EVREventType)ev.eventType)
            {
                case EVREventType.VREvent_MouseMove:
                    _window.MouseMove(_pointer = PointerAt(ev));
                    any = true;
                    break;
                case EVREventType.VREvent_MouseButtonDown:
                    _window.MouseDown(_pointer = PointerAt(ev), MouseButton.Left);
                    any = true;
                    break;
                case EVREventType.VREvent_MouseButtonUp:
                    _window.MouseUp(_pointer = PointerAt(ev), MouseButton.Left);
                    any = true;
                    break;
                case EVREventType.VREvent_ScrollSmooth:
                    // A few samples in the log, to tune ScrollScale against real controllers.
                    if (_scrollSamples++ < 5)
                        Log.Info($"scroll delta {ev.data.scroll.xdelta:F3}, {ev.data.scroll.ydelta:F3}");
                    // Scroll events carry no position: scroll whatever the laser last pointed at.
                    _window.MouseWheel(_pointer, new Vector(ev.data.scroll.xdelta, ev.data.scroll.ydelta) * ScrollScale);
                    any = true;
                    break;
            }
        }
        return any;
    }

    private static void ToStraightRgba(byte[] pixels, bool bgra, bool premultiplied)
    {
        for (var i = 0; i < pixels.Length; i += 4)
        {
            if (bgra)
                (pixels[i], pixels[i + 2]) = (pixels[i + 2], pixels[i]);
            if (!premultiplied)
                continue;
            var a = pixels[i + 3];
            if (a is 0 or 255)
                continue;
            pixels[i] = (byte)Math.Min(255, pixels[i] * 255 / a);
            pixels[i + 1] = (byte)Math.Min(255, pixels[i + 1] * 255 / a);
            pixels[i + 2] = (byte)Math.Min(255, pixels[i + 2] * 255 / a);
        }
    }
}
