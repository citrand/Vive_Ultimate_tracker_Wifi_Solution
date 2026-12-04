using Avalonia;
using Avalonia.Markup.Xaml;

namespace UtkOverlay.Ui;

public sealed class App : Application
{
    public override void Initialize() => AvaloniaXamlLoader.Load(this);
}
