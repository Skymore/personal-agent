using System.ComponentModel;
using System.Drawing;
using System.Runtime.InteropServices;

namespace PersonalAgent;

// Both windows belong to the WinUI dispatcher thread. Keep the subclass delegate
// rooted until both HWNDs have been detached.
sealed class Desktop : IDisposable
{
    const int ExStyle = -20;
    const int Layered = 0x80000, Tool = 0x80, NoActivate = 0x08000000, Transparent = 0x20;
    const uint Popup = 0x80000000;
    const uint Paint = 0xF, EraseBackground = 0x14, HitTest = 0x84, Hotkey = 0x312;
    const uint CtrlAltNoRepeat = 0x4003;
    const uint ExcludeFromCapture = 0x11;
    readonly nint main;
    readonly nint panel;
    readonly Subclass callback;
    readonly Action<char> invoke;
    readonly HashSet<char> registered = [];
    readonly nint darkBrush = CreateSolidBrush(0x251D17);
    readonly nint lightBrush = CreateSolidBrush(0xF8F6F2);
    bool dark = true;
    nint font;
    int fontSize;
    uint dpi;
    string text = "";
    bool visible;

    public double Scale => GetDpiForWindow(main) / 96d;
    public Tray Tray { get; }
    public bool HasShortcut(char key) => registered.Contains(key);
    public bool CanRestore => HasShortcut('H');
    public bool ExclusionRequested { get; }
    public string MissingKeys { get; }

    public Desktop(nint window, Action<char> invoke)
    {
        this.invoke = invoke;
        main = window;
        Tray = new Tray(window, invoke);
        callback = WindowProc;
        double scale = Scale;
        int width = Math.Min((int)(760 * scale), GetSystemMetrics(0) - 40);
        int height = (int)(156 * scale);
        panel = CreateWindowExW(Layered | Tool | NoActivate, "STATIC", "", Popup,
            (GetSystemMetrics(0) - width) / 2, GetSystemMetrics(1) - height - (int)(92 * scale),
            width, height, 0, 0, 0, 0);
        if (panel == 0 || !SetWindowSubclass(panel, callback, 1, 0) || !SetWindowSubclass(main, callback, 1, 0))
            throw new Win32Exception();
        const string keys = "HRPMBNLV";
        foreach (var key in keys)
            if (RegisterHotKey(main, key, CtrlAltNoRepeat, key)) registered.Add(key);
        MissingKeys = string.Join(", ", keys.Where(key => !registered.Contains(key)));
        ExclusionRequested = SetWindowDisplayAffinity(panel, ExcludeFromCapture) &
                             SetWindowDisplayAffinity(main, ExcludeFromCapture);
    }

    public void Style(bool clickThrough, int opacity, int points, bool dark)
    {
        this.dark = dark;
        SetWindowLongPtrW(panel, ExStyle, Layered | Tool | NoActivate | (clickThrough ? Transparent : 0));
        SetLayeredWindowAttributes(panel, 0, (byte)(opacity * 255 / 100), 2);
        if (fontSize != points) dpi = 0;
        fontSize = points;
        SizePanel();
        InvalidateRect(panel, 0, false);
    }

    public static Rectangle Fit(Rectangle previous, Rectangle work, int width, int height)
    {
        width = Math.Min(width, work.Width);
        height = Math.Min(height, work.Height);
        if (!work.IntersectsWith(previous))
            return new Rectangle(work.Left + (work.Width - width) / 2, work.Bottom - height, width, height);
        int top = previous.Top + previous.Height / 2 >= work.Top + work.Height / 2
            ? previous.Bottom - height : previous.Top;
        return new Rectangle(Math.Clamp(previous.Left, work.Left, work.Right - width),
            Math.Clamp(top, work.Top, work.Bottom - height), width, height);
    }

    void SizePanel()
    {
        var info = new MonitorInfo { Size = (uint)Marshal.SizeOf<MonitorInfo>() };
        if (!GetMonitorInfoW(MonitorFromWindow(panel, 2), ref info) || !GetWindowRect(panel, out var previous)) return;
        var work = info.Work.Bounds;
        uint scale = GetDpiForWindow(panel);
        if (dpi != scale || font == 0)
        {
            if (font != 0) DeleteObject(font);
            dpi = scale;
            font = CreateFontW(-(int)(fontSize * dpi / 96), 0, 0, 0, 500,
                0, 0, 0, 1, 0, 0, 5, 0, "Microsoft YaHei UI");
        }
        int width = Math.Min((int)(760 * dpi / 96), work.Width);
        var area = new Rect { Right = width - 36 };
        var dc = GetDC(panel);
        var old = SelectObject(dc, font);
        DrawTextW(dc, text, -1, ref area, 0xC10); // DT_CALCRECT with the same wrapping as paint.
        SelectObject(dc, old);
        ReleaseDC(panel, dc);
        int height = Math.Max((int)(156 * dpi / 96), area.Bottom + 22);
        var frame = Fit(previous.Bounds, work, width, height);
        if (frame != previous.Bounds) SetWindowPos(panel, 0, frame.X, frame.Y, frame.Width, frame.Height, 0x14);
    }

    public void Update(bool show, string value)
    {
        bool changed = value != text;
        text = value;
        if (show && (changed || !visible))
        {
            SizePanel();
            InvalidateRect(panel, 0, false);
        }
        if (visible == show) return;
        visible = show;
        if (show) SetWindowPos(panel, -1, 0, 0, 0, 0, 0x53); // Topmost, show without activation.
        else ShowWindow(panel, 0);
    }

    nint WindowProc(nint hwnd, uint message, nuint wParam, nint lParam, nuint id, nuint data)
    {
        if (hwnd == main && Tray.Handle(message, lParam)) return 0;
        if (hwnd == main && message == Hotkey && registered.Contains((char)wParam))
        {
            invoke((char)wParam);
            return 0;
        }
        if (hwnd == panel)
        {
            if (message is 0x7E or 0x232 && fontSize > 0) SizePanel(); // display change or end of drag
            if (message == HitTest) return 2; // HTCAPTION lets the user drag the entire panel.
            if (message == EraseBackground) return 1;
            if (message == Paint)
            {
                var dc = BeginPaint(hwnd, out var paint);
                GetClientRect(hwnd, out var rect);
                FillRect(dc, ref rect, dark ? darkBrush : lightBrush);
                SetTextColor(dc, dark ? 0xF8F6F2u : 0x251D17u);
                SetBkMode(dc, 1);
                var old = SelectObject(dc, font);
                rect.Left += 18; rect.Top += 12; rect.Right -= 18; rect.Bottom -= 10;
                DrawTextW(dc, text, -1, ref rect, 0x810); // Wrap, preserving ampersands in captions.
                SelectObject(dc, old);
                EndPaint(hwnd, ref paint);
                return 0;
            }
        }
        return DefSubclassProc(hwnd, message, wParam, lParam);
    }

    public void Dispose()
    {
        Tray.Dispose();
        foreach (var key in registered) UnregisterHotKey(main, key);
        RemoveWindowSubclass(main, callback, 1);
        RemoveWindowSubclass(panel, callback, 1);
        DestroyWindow(panel);
        DeleteObject(font);
        DeleteObject(darkBrush);
        DeleteObject(lightBrush);
    }

    delegate nint Subclass(nint hwnd, uint message, nuint wParam, nint lParam, nuint id, nuint data);
    [StructLayout(LayoutKind.Sequential)] struct Rect
    {
        public int Left, Top, Right, Bottom;
        public readonly Rectangle Bounds => Rectangle.FromLTRB(Left, Top, Right, Bottom);
    }
    [StructLayout(LayoutKind.Sequential)] struct MonitorInfo { public uint Size; public Rect Display, Work; public uint Flags; }
    [DllImport("user32.dll")] static extern nint MonitorFromWindow(nint hwnd, uint flags);
    [DllImport("user32.dll", ExactSpelling = true)] static extern bool GetMonitorInfoW(nint monitor, ref MonitorInfo info);
    [DllImport("user32.dll")] static extern bool GetWindowRect(nint hwnd, out Rect rect);
    [DllImport("user32.dll")] static extern nint GetDC(nint hwnd);
    [DllImport("user32.dll")] static extern int ReleaseDC(nint hwnd, nint dc);
    [StructLayout(LayoutKind.Sequential, Size = 72)] struct PaintStruct { public nint DC; }
    [DllImport("comctl32.dll")] static extern bool SetWindowSubclass(nint hwnd, Subclass proc, nuint id, nuint data);
    [DllImport("comctl32.dll")] static extern bool RemoveWindowSubclass(nint hwnd, Subclass proc, nuint id);
    [DllImport("comctl32.dll")] static extern nint DefSubclassProc(nint hwnd, uint msg, nuint wp, nint lp);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    static extern nint CreateWindowExW(int ex, string cls, string title, uint style, int x, int y, int w, int h,
        nint parent, nint menu, nint instance, nint param);
    [DllImport("user32.dll")] static extern bool DestroyWindow(nint hwnd);
    [DllImport("user32.dll")] static extern bool RegisterHotKey(nint hwnd, int id, uint flags, uint key);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(nint hwnd, int id);
    [DllImport("user32.dll")] static extern bool SetWindowDisplayAffinity(nint hwnd, uint affinity);
    [DllImport("user32.dll")] static extern bool SetWindowPos(nint h, nint next, int x, int y, int w, int height, uint flags);
    [DllImport("user32.dll")] static extern bool ShowWindow(nint hwnd, int mode);
    [DllImport("user32.dll")] static extern nint SetWindowLongPtrW(nint hwnd, int index, nint value);
    [DllImport("user32.dll")] static extern bool SetLayeredWindowAttributes(nint hwnd, uint key, byte opacity, uint flags);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(nint hwnd);
    [DllImport("user32.dll")] static extern bool InvalidateRect(nint hwnd, nint rect, bool erase);
    [DllImport("user32.dll")] static extern nint BeginPaint(nint hwnd, out PaintStruct paint);
    [DllImport("user32.dll")] static extern bool EndPaint(nint hwnd, ref PaintStruct paint);
    [DllImport("user32.dll")] static extern bool GetClientRect(nint hwnd, out Rect rect);
    [DllImport("user32.dll")] static extern int FillRect(nint dc, ref Rect rect, nint brush);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern int DrawTextW(nint dc, string text, int length, ref Rect rect, uint flags);
    [DllImport("gdi32.dll")] static extern nint CreateSolidBrush(uint color);
    [DllImport("gdi32.dll")] static extern uint SetTextColor(nint dc, uint color);
    [DllImport("gdi32.dll")] static extern int SetBkMode(nint dc, int mode);
    [DllImport("gdi32.dll")] static extern nint SelectObject(nint dc, nint handle);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(nint handle);
    [DllImport("gdi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    static extern nint CreateFontW(int height, int width, int angle, int orientation, int weight, uint italic, uint underline,
        uint strikeout, uint charset, uint precision, uint clip, uint quality, uint pitch, string name);
}
