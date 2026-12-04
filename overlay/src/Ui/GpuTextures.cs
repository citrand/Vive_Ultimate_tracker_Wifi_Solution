using Valve.VR;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace UtkOverlay.Ui;

/// <summary>
/// A D3D11 device on the GPU SteamVR renders with. Overlays are handed a texture on it
/// (SetOverlayTexture) instead of raw pixels: SetOverlayRaw rebuilt the overlay's texture on
/// every call and the panel blinked while it did, which hover animations made constant.
/// </summary>
internal sealed class GpuTextures : IDisposable
{
    private readonly ID3D11Device _device;
    private readonly ID3D11DeviceContext _context;

    public GpuTextures()
    {
        // Same adapter as the compositor, or SteamVR cannot read our textures.
        var adapterIndex = 0;
        OpenVR.System.GetDXGIOutputInfo(ref adapterIndex);

        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        factory.EnumAdapters1((uint)Math.Max(adapterIndex, 0), out var adapter).CheckError();
        using (adapter)
        {
            D3D11.D3D11CreateDevice(adapter, DriverType.Unknown, DeviceCreationFlags.BgraSupport,
                [FeatureLevel.Level_11_0], out _device!, out _context!).CheckError();
            Log.Info($"Overlay textures on GPU {adapterIndex}: {adapter.Description1.Description}");
        }
    }

    public PanelTexture Create(int width, int height) => new(_device, _context, width, height);

    public void Dispose()
    {
        _context.Dispose();
        _device.Dispose();
    }
}

/// <summary>One overlay's texture: rewritten in place each frame, never recreated.</summary>
internal sealed class PanelTexture : IDisposable
{
    private readonly ID3D11DeviceContext _context;
    private readonly ID3D11Texture2D _texture;
    private readonly int _width;

    public PanelTexture(ID3D11Device device, ID3D11DeviceContext context, int width, int height)
    {
        _context = context;
        _width = width;
        _texture = device.CreateTexture2D(new Texture2DDescription
        {
            Width = (uint)width,
            Height = (uint)height,
            MipLevels = 1,
            ArraySize = 1,
            Format = Format.R8G8B8A8_UNorm,
            SampleDescription = new SampleDescription(1, 0),
            Usage = ResourceUsage.Default,
            BindFlags = BindFlags.ShaderResource,
        });
    }

    /// <summary>Copies straight-alpha RGBA pixels in and points the overlay at the texture.</summary>
    public void Show(ulong overlay, byte[] rgba)
    {
        _context.UpdateSubresource(rgba, _texture, 0, (uint)(_width * 4), 0);
        _context.Flush();

        var texture = new Texture_t
        {
            handle = _texture.NativePointer,
            eType = ETextureType.DirectX,
            eColorSpace = EColorSpace.Auto,
        };
        var error = OpenVR.Overlay.SetOverlayTexture(overlay, ref texture);
        if (error != EVROverlayError.None)
            Log.Error($"SetOverlayTexture failed: {error}");
    }

    public void Dispose() => _texture.Dispose();
}
