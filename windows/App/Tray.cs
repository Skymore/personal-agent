using System.Runtime.InteropServices;

namespace PersonalAgent;

readonly record struct TrayState(bool Recording, bool Paused, bool Muted, bool Captions, bool Screen, bool Hidden)
{
    public string Status => !Recording ? "就绪" : (Paused ? "已暂停" : "录音中") +
        (Muted ? " · 麦克风已关闭" : "") + (Screen ? " · 录屏" : "");
}

sealed class Tray(nint window, Action<char> invoke) : IDisposable
{
    const uint Callback = 0x8000 + 41;
    readonly uint taskbarCreated = RegisterWindowMessageW("TaskbarCreated");
    readonly nint idle = WaveIcon(0xFF147D80);
    readonly nint recording = WaveIcon(0xFFCF343C);
    readonly nint paused = WaveIcon(0xFFAD6713);
    bool visible;
    bool requested;
    TrayState state;

    public bool IconsReady => idle != 0 && recording != 0 && paused != 0;

    public void Update(bool show, TrayState next)
    {
        if (show == requested && state == next) return;
        requested = show;
        state = next;
        Sync();
    }

    void Sync()
    {
        var icon = new IconData
        {
            Size = (uint)Marshal.SizeOf<IconData>(), Window = window, Id = 1, Message = Callback,
            Flags = 0x87, // NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP
            Icon = state.Paused ? paused : state.Recording ? recording : idle,
            Tip = "Personal Agent · " + state.Status, Version = 4
        };
        if (!requested)
        {
            if (visible) Shell_NotifyIconW(2, ref icon);
            visible = false;
        }
        else if (visible) Shell_NotifyIconW(1, ref icon);
        else if (Shell_NotifyIconW(0, ref icon))
        {
            visible = true;
            Shell_NotifyIconW(4, ref icon); // NIM_SETVERSION
        }
    }

    public bool Handle(uint message, nint lParam)
    {
        if (message == taskbarCreated && taskbarCreated != 0)
        {
            visible = false;
            if (requested) Sync();
        }
        if (message != Callback) return false;
        switch ((ushort)lParam)
        {
            case 0x400: // NIN_SELECT
            case 0x401: // NIN_KEYSELECT
                invoke('O');
                break;
            case 0x7B: // WM_CONTEXTMENU
                Menu();
                break;
        }
        return true;
    }

    void Menu()
    {
        var menu = CreatePopupMenu();
        if (menu == 0) return;
        try
        {
            AppendMenuW(menu, 1, 0, "Personal Agent · " + state.Status);
            AppendMenuW(menu, 0, 'O', "打开记录库");
            AppendMenuW(menu, 0, 'R', state.Recording ? "停止录音" : "开始录音");
            if (state.Recording)
            {
                AppendMenuW(menu, 0, 'P', state.Paused ? "继续" : "暂停");
                AppendMenuW(menu, 0, 'M', state.Muted ? "打开麦克风" : "关闭麦克风");
                AppendMenuW(menu, 0, 'B', "标记重点");
                AppendMenuW(menu, 0, 'N', "记笔记…");
                AppendMenuW(menu, 0, 'L', state.Captions ? "隐藏字幕" : "显示字幕");
                AppendMenuW(menu, state.Paused ? 1u : 0u, 'V', state.Screen ? "停止录屏" : "选择录屏范围…");
            }
            AppendMenuW(menu, 0x800, 0, null);
            AppendMenuW(menu, 0, 'H', state.Hidden ? "恢复窗口" : "隐藏窗口");
            AppendMenuW(menu, 0, 'Q', state.Recording ? "停止录音并退出" : "退出");
            GetCursorPos(out var point);
            SetForegroundWindow(window);
            uint selected = TrackPopupMenuEx(menu, 0x102, point.X, point.Y, window, 0);
            PostMessageW(window, 0, 0, 0);
            if (selected != 0) invoke((char)selected);
        }
        finally { DestroyMenu(menu); }
    }

    public void Dispose()
    {
        Update(false, state);
        DestroyIcon(idle);
        DestroyIcon(recording);
        DestroyIcon(paused);
    }

    static nint WaveIcon(uint color)
    {
        int[] heights = [3, 7, 10, 6, 3];
        var mask = new byte[128];
        var pixels = new uint[32 * 32];
        for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++)
        {
            int dx = x * 2 - 31, dy = y * 2 - 31;
            if (dx * dx + dy * dy > 31 * 31)
            {
                mask[y * 4 + x / 8] |= (byte)(0x80 >> (x % 8));
                continue;
            }
            int bar = (x - 5) / 5;
            bool wave = x >= 5 && x < 28 && (x - 5) % 5 < 3 && Math.Abs(dy) < heights[bar] * 2;
            pixels[y * 32 + x] = wave ? 0xFFFFFFFF : color;
        }
        return CreateIcon(GetModuleHandleW(null), 32, 32, 1, 32, mask, pixels);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct IconData
    {
        public uint Size;
        public nint Window;
        public uint Id, Flags, Message;
        public nint Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Tip;
        public uint State, Mask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Info;
        public uint Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string InfoTitle;
        public uint InfoFlags;
        public Guid Guid;
        public nint BalloonIcon;
    }

    [StructLayout(LayoutKind.Sequential)] struct Point { public int X, Y; }
    [DllImport("shell32.dll", ExactSpelling = true)] static extern bool Shell_NotifyIconW(uint message, ref IconData data);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] static extern nint GetModuleHandleW(string? name);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] static extern uint RegisterWindowMessageW(string name);
    [DllImport("user32.dll")] static extern nint CreateIcon(nint instance, int w, int h, byte planes, byte bits, byte[] mask, uint[] pixels);
    [DllImport("user32.dll")] static extern bool DestroyIcon(nint icon);
    [DllImport("user32.dll")] static extern nint CreatePopupMenu();
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] static extern bool AppendMenuW(nint menu, uint flags, nuint id, string? text);
    [DllImport("user32.dll")] static extern uint TrackPopupMenuEx(nint menu, uint flags, int x, int y, nint owner, nint options);
    [DllImport("user32.dll")] static extern bool DestroyMenu(nint menu);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(nint window);
    [DllImport("user32.dll", ExactSpelling = true)] static extern bool PostMessageW(nint window, uint message, nuint wp, nint lp);
}
