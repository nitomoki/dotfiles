// 左 Alt を単独で押すと IME オフ、右 Alt を単独で押すと IME オン（Mac の英数／かなキー相当）。
// Alt を他のキーやクリックと組み合わせたときは、普段どおりの Alt として振る舞う。
// JIS キーボードの無変換は IME オフ、変換は IME オンにする（こちらは押した時点で切り替える）。
// ただし Windows 標準の IME トグル Alt+` は無効にする。
//
// Windows 標準の .NET Framework 4 の csc.exe（C# 5 まで）でビルドする前提なので、
// 文字列補間や out var など C# 6 以降の構文は使わない。
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

static class AltIme
{
    const int WH_KEYBOARD_LL = 13;
    const int WH_MOUSE_LL = 14;
    const int WM_KEYDOWN = 0x0100;
    const int WM_KEYUP = 0x0101;
    const int WM_SYSKEYDOWN = 0x0104;
    const int WM_SYSKEYUP = 0x0105;
    const int WM_LBUTTONDOWN = 0x0201;
    const int WM_RBUTTONDOWN = 0x0204;
    const int WM_MBUTTONDOWN = 0x0207;
    const int WM_MOUSEWHEEL = 0x020A;
    const int WM_XBUTTONDOWN = 0x020B;
    const int WM_MOUSEHWHEEL = 0x020E;

    const uint VK_SHIFT = 0x10;
    const uint VK_CONTROL = 0x11;
    const uint VK_MENU = 0x12;
    const uint VK_LWIN = 0x5B;
    const uint VK_RWIN = 0x5C;
    const uint VK_LMENU = 0xA4;
    const uint VK_RMENU = 0xA5;
    // Windows 標準の IME トグル Alt+` は、日本語環境の US 配列レイアウトがフックより前の
    // 段階で VK_KANJI に変換している（フックに ` の VK_OEM_3 は届かない）。
    // Alt を押していないときの VK_KANJI は止めない。
    const uint VK_KANJI = 0x19;
    // 無変換・変換。キーボードレイアウトを US にしていると仮想キーが割り当てられない
    // ことがあるので、JIS キーボードのスキャンコードでも見分ける。
    const uint VK_CONVERT = 0x1C;
    const uint VK_NONCONVERT = 0x1D;
    const uint SC_CONVERT = 0x79;
    const uint SC_NONCONVERT = 0x7B;
    // IME の状態を「切り替える」のではなく「決める」キー。何度送っても同じ状態になる。
    // Microsoft IME が WezTerm 上でこれに従うことは確認済み。
    const byte VK_IME_ON = 0x16;
    const byte VK_IME_OFF = 0x1A;
    // Alt 単独押しでアプリのメニューが開くのを防ぐため、Alt の押下中に挟む何もしないキー。
    // どのキーにも割り当てられていない 0xE8 を使う（AutoHotkey の既定のマスク用キーと同じ）。
    const byte VK_MASK = 0xE8;

    const uint LLKHF_EXTENDED = 0x01;
    const uint KEYEVENTF_EXTENDEDKEY = 0x01;
    const uint KEYEVENTF_KEYUP = 0x02;

    // 自分で送ったキーをフックで見分ける目印。他のプログラムが送ったキーと区別するため、
    // LLKHF_INJECTED フラグではなく dwExtraInfo で見る。
    static readonly UIntPtr Marker = (UIntPtr)0x414C5449u;

    [StructLayout(LayoutKind.Sequential)]
    struct KBDLLHOOKSTRUCT
    {
        public uint vkCode;
        public uint scanCode;
        public uint flags;
        public uint time;
        public UIntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct MSG
    {
        public IntPtr hwnd;
        public uint message;
        public IntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public int ptX;
        public int ptY;
    }

    delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr SetWindowsHookEx(int idHook, HookProc fn, IntPtr hMod, uint threadId);
    [DllImport("user32.dll")]
    static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern int GetMessage(out MSG msg, IntPtr hwnd, uint min, uint max);
    [DllImport("user32.dll")]
    static extern short GetAsyncKeyState(int vk);
    [DllImport("user32.dll")]
    static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extraInfo);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr GetModuleHandle(string name);

    // GC に回収されるとフックが呼べなくなるので、デリゲートを static に持っておく。
    static HookProc keyProc = KeyProc;
    static HookProc mouseProc = MouseProc;

    static bool[] held = new bool[256];
    // 単独押しの候補になっている Alt（VK_LMENU / VK_RMENU）。候補が無ければ 0。
    static uint pending;
    // 握りつぶした Alt+` の VK_KANJI を離すイベントも、アプリに届かないように握りつぶす。
    static bool blockedKanji;

    // 無変換・変換なら送る IME キーを、それ以外なら 0 を返す。
    static byte ImeKeyFor(KBDLLHOOKSTRUCT k)
    {
        bool extended = (k.flags & LLKHF_EXTENDED) != 0;
        if (k.vkCode == VK_NONCONVERT || (!extended && k.scanCode == SC_NONCONVERT))
            return VK_IME_OFF;
        if (k.vkCode == VK_CONVERT || (!extended && k.scanCode == SC_CONVERT))
            return VK_IME_ON;
        return 0;
    }

    static bool IsDown(uint vk)
    {
        return (GetAsyncKeyState((int)vk) & 0x8000) != 0;
    }

    static IntPtr KeyProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode < 0)
            return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);

        KBDLLHOOKSTRUCT k = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
        if (k.dwExtraInfo == Marker || k.vkCode > 0xFF)
            return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);

        int msg = (int)wParam;
        bool isAlt = k.vkCode == VK_LMENU || k.vkCode == VK_RMENU;
        byte imeKey = ImeKeyFor(k);

        if (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN)
        {
            bool fresh = !held[k.vkCode];
            held[k.vkCode] = true;
            if (k.vkCode == VK_KANJI && (held[VK_LMENU] || held[VK_RMENU]))
            {
                pending = 0;
                // Alt と ` だけを押した形でアプリに届くと、VK_KANJI を握りつぶしたぶん
                // Alt の単独押しに見えてメニューが開く。マスク用キーを挟んで防ぐ。
                keybd_event(VK_MASK, 0, 0, Marker);
                keybd_event(VK_MASK, 0, KEYEVENTF_KEYUP, Marker);
                blockedKanji = true;
                return (IntPtr)1;
            }
            if (imeKey != 0)
            {
                pending = 0;
                // 本来の無変換・変換（カタカナ変換や再変換）はアプリに届けない。
                // キーリピートでは送り直さない。
                if (fresh)
                {
                    keybd_event(imeKey, 0, 0, Marker);
                    keybd_event(imeKey, 0, KEYEVENTF_KEYUP, Marker);
                }
                return (IntPtr)1;
            }
            if (!isAlt)
            {
                pending = 0;
            }
            else if (fresh)
            {
                // LL フックの中の GetAsyncKeyState は今のイベントを反映する前の状態を返す。
                // VK_MENU が押下中なら、それはもう片方の Alt。
                bool otherModifier = IsDown(VK_SHIFT) || IsDown(VK_CONTROL) || IsDown(VK_MENU)
                    || IsDown(VK_LWIN) || IsDown(VK_RWIN);
                pending = otherModifier ? 0 : k.vkCode;
            }
            // Alt のキーリピートでは pending をそのままにする。
        }
        else if (msg == WM_KEYUP || msg == WM_SYSKEYUP)
        {
            held[k.vkCode] = false;
            if (k.vkCode == VK_KANJI && blockedKanji)
            {
                blockedKanji = false;
                return (IntPtr)1;
            }
            if (imeKey != 0)
                return (IntPtr)1;
            if (isAlt && pending == k.vkCode)
            {
                pending = 0;
                // マスク用キーは Alt を離す前に届かないとメニューを防げない。フックの中で
                // SendInput しても今処理中の Alt 解放のほうが先に届くので、本物の解放は
                // 握りつぶし、マスク用キー → Alt 解放 → IME キーの順に送り直す。
                keybd_event(VK_MASK, 0, 0, Marker);
                keybd_event(VK_MASK, 0, KEYEVENTF_KEYUP, Marker);
                uint ext = (k.flags & LLKHF_EXTENDED) != 0 ? KEYEVENTF_EXTENDEDKEY : 0;
                keybd_event((byte)k.vkCode, (byte)k.scanCode, KEYEVENTF_KEYUP | ext, Marker);
                byte ime = k.vkCode == VK_LMENU ? VK_IME_OFF : VK_IME_ON;
                keybd_event(ime, 0, 0, Marker);
                keybd_event(ime, 0, KEYEVENTF_KEYUP, Marker);
                return (IntPtr)1;
            }
        }
        return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
    }

    // Alt+クリックや Alt+ホイール（ウィンドウ移動など）では切り替えない。
    static IntPtr MouseProc(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0)
        {
            int msg = (int)wParam;
            if (msg == WM_LBUTTONDOWN || msg == WM_RBUTTONDOWN || msg == WM_MBUTTONDOWN
                || msg == WM_XBUTTONDOWN || msg == WM_MOUSEWHEEL || msg == WM_MOUSEHWHEEL)
                pending = 0;
        }
        return CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
    }

    static int Main()
    {
        bool created;
        using (Mutex mutex = new Mutex(true, @"Local\alt-ime", out created))
        {
            if (!created)
                return 0;

            IntPtr hMod = GetModuleHandle(Process.GetCurrentProcess().MainModule.ModuleName);
            if (SetWindowsHookEx(WH_KEYBOARD_LL, keyProc, hMod, 0) == IntPtr.Zero)
                return Marshal.GetLastWin32Error();
            if (SetWindowsHookEx(WH_MOUSE_LL, mouseProc, hMod, 0) == IntPtr.Zero)
                return Marshal.GetLastWin32Error();

            // LL フックは、登録したスレッドがメッセージループを回していないと呼ばれない。
            MSG m;
            while (GetMessage(out m, IntPtr.Zero, 0, 0) > 0) { }
            return 0;
        }
    }
}
