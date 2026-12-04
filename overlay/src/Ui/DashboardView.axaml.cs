using Avalonia.Controls;
using Avalonia.Markup.Xaml;

namespace UtkOverlay.Ui;

public sealed partial class DashboardView : UserControl
{
    public DashboardView() => AvaloniaXamlLoader.Load(this);
}
