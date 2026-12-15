using PersonalAgent.Core;
using System.Runtime.InteropServices;

namespace PersonalAgent;

readonly record struct TrayState(bool Recording, bool Paused, bool Muted, bool Captions, bool Screen, bool Hidden)
{
    public string Status => !Recording ? Ui.T("就绪", "Ready") : (Paused ? Ui.T("已暂停", "Paused") : Ui.T("录音中", "Recording")) +
        (Muted ? Ui.T(" · 麦克风已关闭", " · Microphone muted") : "") + (Screen ? Ui.T(" · 录屏", " · Screen recording") : "");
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
    bool english;
    TrayState state;

    public bool IconsReady => idle != 0 && recording != 0 && paused != 0;

    public void Update(bool show, TrayState next)
    {
        if (show == requested && state == next && english == Ui.English) return;
        english = Ui.English;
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
            AppendMenuW(menu, 0, 'O', Ui.T("打开记录库", "Open Library"));
            AppendMenuW(menu, 0, 'R', state.Recording ? Ui.T("停止录音", "Stop Recording") : Ui.T("开始录音", "Record"));
            if (state.Recording)
            {
                AppendMenuW(menu, 0, 'P', state.Paused ? Ui.T("继续", "Resume") : Ui.T("暂停", "Pause"));
                AppendMenuW(menu, 0, 'M', state.Muted ? Ui.T("打开麦克风", "Unmute Microphone") : Ui.T("关闭麦克风", "Mute Mic"));
                AppendMenuW(menu, 0, 'B', Ui.T("标记重点", "Bookmark"));
                AppendMenuW(menu, 0, 'N', Ui.T("记笔记…", "Add Note…"));
                AppendMenuW(menu, 0, 'L', state.Captions ? Ui.T("隐藏字幕", "Hide Captions") : Ui.T("显示字幕", "Show Captions"));
                AppendMenuW(menu, state.Paused ? 1u : 0u, 'V', state.Screen ? Ui.T("停止录屏", "Stop Video") : Ui.T("选择录屏范围…", "Choose Screen or Window…"));
            }
            AppendMenuW(menu, 0x800, 0, null);
            AppendMenuW(menu, 0, 'H', state.Hidden ? Ui.T("恢复窗口", "Show Windows") : Ui.T("隐藏窗口", "Hide Windows"));
            AppendMenuW(menu, 0, 'Q', state.Recording ? Ui.T("停止录音并退出", "Stop Recording and Quit") : Ui.T("退出", "Quit"));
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
