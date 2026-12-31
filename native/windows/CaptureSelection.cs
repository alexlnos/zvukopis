using System.Globalization;
using System.Runtime.InteropServices;

namespace Zvukopis;

internal static class CaptureSelection
{
    // The system picker localizes "Display 1". DXGI exposes "\\.\DISPLAY1"
    // and the monitor's friendly name can be empty (e.g. virtual adapters).
    internal static bool Matches(string? label, string? friendly, string? device)
    {
        if (string.IsNullOrWhiteSpace(label) || string.IsNullOrEmpty(device)) return false;
        if (label == friendly || string.Equals(label, device, StringComparison.OrdinalIgnoreCase)) return true;
        const string prefix = @"\\.\DISPLAY";
        if (!device.StartsWith(prefix,StringComparison.OrdinalIgnoreCase)) return false;
        var index = device[prefix.Length..];
        if (!int.TryParse(index,NumberStyles.None,CultureInfo.InvariantCulture,out var n) || n < 1) return false;
        return new[] { "Дисплей ", "Экран ", "Монитор ", "Display ", "Screen ", "Monitor ", "DISPLAY" }
            .Any(value => string.Equals(label, value+index, StringComparison.OrdinalIgnoreCase));
    }

    [StructLayout(LayoutKind.Explicit, Size = 220)]
    private struct DisplayMode
    {
        // DEVMODEW fields for EnumDisplaySettingsW, in physical pixels.
        [FieldOffset(68)] public ushort Size;
        [FieldOffset(172)] public uint Width;
        [FieldOffset(176)] public uint Height;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern bool EnumDisplaySettingsW(string device, int mode, ref DisplayMode current);

    internal static bool SameSize(string device, int width, int height)
    {
        var current = new DisplayMode { Size = (ushort)Marshal.SizeOf<DisplayMode>() };
        return EnumDisplaySettingsW(device, -1, ref current) && current.Width == width && current.Height == height;
    }
}
