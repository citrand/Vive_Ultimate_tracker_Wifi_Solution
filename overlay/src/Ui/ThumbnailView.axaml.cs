using Avalonia.Controls;
using Avalonia.Markup.Xaml;

namespace UtkOverlay.Ui;

public sealed partial class ThumbnailView : UserControl
{
    public ThumbnailView() => AvaloniaXamlLoader.Load(this);
}
