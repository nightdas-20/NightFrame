<# : NightFrame.bat - NightFrame Game Performance Suite by NiGhTDaS (batch launcher, PowerShell sees this block as a comment)
@echo off
setlocal
title NightFrame launcher
set "NF_SELF=%~f0"
for /f "tokens=4 delims=[]. " %%v in ('ver') do set "NF_WINMAJOR=%%v"
if "%NF_WINMAJOR%"=="" set "NF_WINMAJOR=10"
if %NF_WINMAJOR% LSS 10 (
  echo NightFrame needs Windows 10 or Windows 11.
  pause
  exit /b
)
fltmc >nul 2>&1
if errorlevel 1 (
  echo Requesting administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath $env:NF_SELF -Verb RunAs"
  exit /b
)
echo Starting NightFrame...
start "" powershell -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -Command "iex ([IO.File]::ReadAllText($env:NF_SELF,[Text.Encoding]::UTF8))"
exit /b
#>

# ============================================================================
#  NightFrame - Game Performance Suite  |  created by NiGhTDaS
#  Windows 10 / 11 gaming & streaming optimizer (WinForms GUI)
#  - Scans hardware, Windows settings and running processes
#  - Recommends tweaks that fit THIS machine, applies the ones you tick
#  - Every registry / service / power-plan change is journaled to JSON
#    in %ProgramData%\NightFrame\Backups and can be undone with "Restore all"
# ============================================================================
$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
} catch { exit 1 }
[System.Windows.Forms.Application]::EnableVisualStyles()

try {
Add-Type -Namespace NightFrameNative -Name User32 -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true)]
public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, int[] pvParam, uint fWinIni);
[DllImport("user32.dll", EntryPoint = "SystemParametersInfo", SetLastError = true)]
public static extern bool SystemParametersInfo2(uint uiAction, uint uiParam, IntPtr pvParam, uint fWinIni);
'@
} catch {}

# Standby-list purge (same call as ISLC / RAMMap "Empty Standby List")
try {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace NightFrameNative {
public static class Mem {
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TokPriv { public int Count; public long Luid; public int Attr; }
    [DllImport("ntdll.dll")] static extern int NtSetSystemInformation(int cls, ref int info, int len);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr h, int acc, out IntPtr tok);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValue(string sys, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr tok, bool dis, ref TokPriv np, int len, IntPtr prev, IntPtr rl);
    static void Enable(string name) {
        IntPtr tok;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) return;
        TokPriv tp = new TokPriv(); tp.Count = 1; tp.Attr = 2;
        if (LookupPrivilegeValue(null, name, out tp.Luid)) AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
        CloseHandle(tok);
    }
    // 4 = purge standby list, 5 = purge low-priority standby list
    public static int Purge(int cmd) {
        Enable("SeProfileSingleProcessPrivilege"); Enable("SeIncreaseQuotaPrivilege");
        int c = cmd; return NtSetSystemInformation(80, ref c, 4);
    }
}
}
'@
} catch {}

# Live monitor control (custom-drawn HUD, samples per-core load through ntdll - no WMI, language independent)
$script:LiveOk = $false
try {
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -IgnoreWarnings -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Windows.Forms;
using System.Runtime.InteropServices;
using System.Diagnostics;

namespace NightFrameUI {
public class LiveMonitor : Control {
    // ------------------------------------------------------------------ native
    [StructLayout(LayoutKind.Sequential)]
    struct SPPI { public long Idle; public long Kernel; public long User; public long Dpc; public long Intr; public int IntrCount; }
    [DllImport("ntdll.dll")] static extern int NtQuerySystemInformation(int cls, [Out] SPPI[] buf, int len, out int ret);
    [DllImport("ntdll.dll", EntryPoint = "NtQuerySystemInformation")] static extern int NtQueryPtr(int cls, IntPtr buf, int len, out int ret);
    [StructLayout(LayoutKind.Sequential)]
    class MEMSTAT { public uint Length = 64; public uint Load; public ulong TotalPhys; public ulong AvailPhys; public ulong TotalPage; public ulong AvailPage; public ulong TotalVirt; public ulong AvailVirt; public ulong AvailExt; }
    [DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx([In, Out] MEMSTAT m);
    [DllImport("kernel32.dll")] static extern ulong GetTickCount64();
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct TokPriv { public int Count; public long Luid; public int Attr; }
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("advapi32.dll")] static extern bool OpenProcessToken(IntPtr h, int acc, out IntPtr tok);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValue(string sys, string name, out long luid);
    [DllImport("advapi32.dll")] static extern bool AdjustTokenPrivileges(IntPtr tok, bool dis, ref TokPriv np, int len, IntPtr prev, IntPtr rl);

    // ------------------------------------------------------------- public api
    public int PThreads = 0;            // >0: logical CPUs [0..PThreads) form group A (P-cores / CCD0)
    public string GroupA = "P-CORES";
    public string GroupB = "E-CORES";
    public bool Smt = true;             // 2 threads per core in group A
    public bool GroupBSmt = false;
    public string CpuName = "";
    public double Gpu = -1;             // 0..100, set from PowerShell
    public int ClockMHz = 0;
    public int GamePid = 0;
    public string GameName = "";
    public bool Animate = true;

    // ------------------------------------------------------------------ state
    const int HIST = 120, CHIST = 36;
    int n;
    SPPI[] prev, curS;
    double[] coreT, coreD;
    float[,] coreH; int coreHead;
    float[] cpuH = new float[HIST], ramH = new float[HIST], gpuH = new float[HIST]; int head, samples;
    double cpuT, cpuD, ramT, ramD, gpuD;
    double totalGB, usedGB, standbyGB = -1, freeGB = -1, modGB = -1, availGB;
    double gameCpu = -1, gameRamGB; string gamePrio = ""; long gameMask; long lastGameTicks; DateTime lastGameAt; int lastPid;
    int peakCore = -1; double peakVal;
    Timer tick; DateTime lastSample = DateTime.MinValue; float phase;
    Bitmap bg; Size bgSize;
    bool memListOk = true;

    static readonly Color BG = Color.FromArgb(6, 8, 14), CY = Color.FromArgb(0, 229, 255), MG = Color.FromArgb(255, 43, 214),
        VI = Color.FromArgb(124, 77, 255), RD = Color.FromArgb(255, 59, 92), AM = Color.FromArgb(255, 194, 58), LM = Color.FromArgb(57, 255, 136),
        TX = Color.FromArgb(215, 249, 255), DM = Color.FromArgb(92, 122, 138), PN = Color.FromArgb(11, 16, 26);

    public LiveMonitor() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = BG;
        n = Environment.ProcessorCount; if (n > 64) n = 64;
        prev = new SPPI[n]; curS = new SPPI[n];
        coreT = new double[n]; coreD = new double[n]; coreH = new float[n, CHIST];
        EnablePriv("SeProfileSingleProcessPrivilege");
        try { int r; NtQuerySystemInformation(8, prev, Marshal.SizeOf(typeof(SPPI)) * n, out r); } catch { }
        try { Sample(); } catch { }
        tick = new Timer(); tick.Interval = 50; tick.Tick += OnTick; tick.Start();
    }
    protected override void Dispose(bool disposing) { if (disposing) { tick.Stop(); tick.Dispose(); if (bg != null) bg.Dispose(); } base.Dispose(disposing); }

    static void EnablePriv(string name) {
        try {
            IntPtr tok; if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) return;
            TokPriv tp = new TokPriv(); tp.Count = 1; tp.Attr = 2;
            if (LookupPrivilegeValue(null, name, out tp.Luid)) AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
            CloseHandle(tok);
        } catch { }
    }

    public double CpuTotal { get { return cpuT; } }
    public double PeakCore { get { return peakVal; } }

    // ---------------------------------------------------------------- sampling
    void Sample() {
        lastSample = DateTime.Now;
        int r;
        if (NtQuerySystemInformation(8, curS, Marshal.SizeOf(typeof(SPPI)) * n, out r) == 0) {
            double sum = 0; peakVal = 0; peakCore = -1;
            for (int i = 0; i < n; i++) {
                long idle = curS[i].Idle - prev[i].Idle;
                long tot = (curS[i].Kernel - prev[i].Kernel) + (curS[i].User - prev[i].User);
                double u = tot > 0 ? 1.0 - (double)idle / tot : 0; if (u < 0) u = 0; if (u > 1) u = 1;
                coreT[i] = u; sum += u; coreH[i, coreHead] = (float)u;
                if (u > peakVal) { peakVal = u; peakCore = i; }
            }
            coreHead = (coreHead + 1) % CHIST;
            cpuT = sum / n;
            SPPI[] t = prev; prev = curS; curS = t;
        }
        MEMSTAT m = new MEMSTAT();
        if (GlobalMemoryStatusEx(m)) {
            totalGB = m.TotalPhys / 1073741824.0; availGB = m.AvailPhys / 1073741824.0; usedGB = totalGB - availGB;
            ramT = totalGB > 0 ? usedGB / totalGB : 0;
        }
        if (memListOk) {
            IntPtr buf = Marshal.AllocHGlobal(512);
            try {
                if (NtQueryPtr(80, buf, 512, out r) == 0) {
                    int p = IntPtr.Size; double pg = 4096.0 / 1073741824.0;
                    long zero = Marshal.ReadIntPtr(buf, 0).ToInt64(), free = Marshal.ReadIntPtr(buf, p).ToInt64(), mod = Marshal.ReadIntPtr(buf, 2 * p).ToInt64();
                    long sb = 0; for (int k = 0; k < 8; k++) sb += Marshal.ReadIntPtr(buf, (5 + k) * p).ToInt64();
                    freeGB = (zero + free) * pg; modGB = mod * pg; standbyGB = sb * pg;
                } else memListOk = false;
            } catch { memListOk = false; } finally { Marshal.FreeHGlobal(buf); }
        }
        SampleGame();
        cpuH[head] = (float)cpuT; ramH[head] = (float)ramT; gpuH[head] = (float)(Gpu < 0 ? 0 : Gpu / 100.0);
        head = (head + 1) % HIST; if (samples < HIST) samples++;
    }

    void SampleGame() {
        if (GamePid <= 0) { gameCpu = -1; lastPid = 0; return; }
        try {
            using (Process p = Process.GetProcessById(GamePid)) {
                long t = p.TotalProcessorTime.Ticks; DateTime now = DateTime.Now;
                if (lastPid == GamePid) {
                    double dt = (now - lastGameAt).Ticks;
                    if (dt > 0) gameCpu = (t - lastGameTicks) / dt / n;
                }
                lastPid = GamePid; lastGameTicks = t; lastGameAt = now;
                gameRamGB = p.WorkingSet64 / 1073741824.0;
                try { gamePrio = p.PriorityClass.ToString(); } catch { gamePrio = "?"; }
                try { gameMask = p.ProcessorAffinity.ToInt64(); } catch { gameMask = 0; }
            }
        } catch { GamePid = 0; gameCpu = -1; lastPid = 0; }
    }

    void OnTick(object s, EventArgs e) {
        bool sampled = false;
        if ((DateTime.Now - lastSample).TotalMilliseconds >= 1000) { try { Sample(); } catch { lastSample = DateTime.Now; } sampled = true; }
        bool active = Form.ActiveForm != null && Animate;
        double k = active ? 0.22 : 1.0;
        for (int i = 0; i < n; i++) coreD[i] += (coreT[i] - coreD[i]) * k;
        cpuD += (cpuT - cpuD) * k; ramD += (ramT - ramD) * k;
        double g = Gpu < 0 ? 0 : Gpu / 100.0; gpuD += (g - gpuD) * k;
        phase += 0.05f; if (phase > 1000f) phase = 0;
        if (Visible && Width > 50 && (active || sampled)) Invalidate();
    }

    // ------------------------------------------------------------- helpers
    static Color A(Color c, int a) { return Color.FromArgb(Math.Max(0, Math.Min(255, a)), c.R, c.G, c.B); }
    static Color Lerp(Color a, Color b, double t) { if (t < 0) t = 0; if (t > 1) t = 1; return Color.FromArgb((int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t)); }
    static Color Heat(double p) {
        if (p < 0.55) return Lerp(CY, VI, p / 0.55);
        if (p < 0.8) return Lerp(VI, MG, (p - 0.55) / 0.25);
        return Lerp(MG, RD, (p - 0.8) / 0.2);
    }
    static GraphicsPath Chamfer(RectangleF r, float c) {
        GraphicsPath gp = new GraphicsPath();
        gp.AddLines(new PointF[] {
            new PointF(r.Left + c, r.Top), new PointF(r.Right - c, r.Top), new PointF(r.Right, r.Top + c), new PointF(r.Right, r.Bottom - c),
            new PointF(r.Right - c, r.Bottom), new PointF(r.Left + c, r.Bottom), new PointF(r.Left, r.Bottom - c), new PointF(r.Left, r.Top + c) });
        gp.CloseFigure(); return gp;
    }
    void Frame(Graphics g, RectangleF r, string label, Color c) {
        using (GraphicsPath gp = Chamfer(r, 10)) {
            using (SolidBrush b = new SolidBrush(A(PN, 215))) g.FillPath(b, gp);
            using (Pen p = new Pen(A(c, 70), 1f)) g.DrawPath(p, gp);
        }
        using (Pen p = new Pen(A(c, 220), 2f)) {
            g.DrawLine(p, r.Left, r.Top + 10, r.Left, r.Top + 24); g.DrawLine(p, r.Left + 10, r.Top, r.Left + 34, r.Top);
            g.DrawLine(p, r.Right, r.Bottom - 10, r.Right, r.Bottom - 24); g.DrawLine(p, r.Right - 10, r.Bottom, r.Right - 34, r.Bottom);
        }
        if (!string.IsNullOrEmpty(label)) {
            using (Font f = new Font("Consolas", 8f, FontStyle.Bold))
            using (SolidBrush b = new SolidBrush(A(c, 230))) g.DrawString(label, f, b, r.Left + 14, r.Top + 5);
        }
    }
    static void DT(Graphics g, string s, Font f, Color c, float x, float y) { using (SolidBrush b = new SolidBrush(c)) g.DrawString(s, f, b, x, y); }
    static void TextC(Graphics g, string s, Font f, Color c, float cx, float y) {
        SizeF sz = g.MeasureString(s, f); using (SolidBrush b = new SolidBrush(c)) g.DrawString(s, f, b, cx - sz.Width / 2, y);
    }
    static void TextR(Graphics g, string s, Font f, Color c, float rx, float y) {
        SizeF sz = g.MeasureString(s, f); using (SolidBrush b = new SolidBrush(c)) g.DrawString(s, f, b, rx - sz.Width, y);
    }

    void BuildBg(Size s) {
        if (bg != null) bg.Dispose();
        bg = new Bitmap(Math.Max(1, s.Width), Math.Max(1, s.Height)); bgSize = s;
        using (Graphics g = Graphics.FromImage(bg)) {
            g.Clear(BG);
            using (Pen p = new Pen(A(CY, 9))) {
                for (int x = 0; x < s.Width; x += 24) g.DrawLine(p, x, 0, x, s.Height);
                for (int y = 0; y < s.Height; y += 24) g.DrawLine(p, 0, y, s.Width, y);
            }
            using (SolidBrush b = new SolidBrush(A(CY, 26)))
                for (int x = 0; x < s.Width; x += 96) for (int y = 0; y < s.Height; y += 96) g.FillRectangle(b, x - 1, y - 1, 3, 3);
            Rectangle top = new Rectangle(0, 0, s.Width, Math.Max(1, s.Height / 2));
            using (LinearGradientBrush lb = new LinearGradientBrush(top, A(VI, 28), A(BG, 0), 90f)) g.FillRectangle(lb, top);
        }
    }

    // -------------------------------------------------------------- painting
    protected override void OnPaint(PaintEventArgs e) { Render(e.Graphics, ClientSize); }

    // test hook: fills the panel with fake data (used only for previews)
    public void Demo(int seed, int threads) {
        if (threads > 0) { n = threads; prev = new SPPI[n]; curS = new SPPI[n]; coreT = new double[n]; coreD = new double[n]; coreH = new float[n, CHIST]; }
        Random rnd = new Random(seed);
        for (int i = 0; i < n; i++) { coreT[i] = coreD[i] = Math.Pow(rnd.NextDouble(), 1.6); for (int s = 0; s < CHIST; s++) coreH[i, s] = (float)(coreD[i] * (0.6 + 0.4 * rnd.NextDouble())); }
        coreT[0] = coreD[0] = 0.98; peakCore = 0; peakVal = 0.98;
        double sum = 0; for (int i = 0; i < n; i++) sum += coreD[i]; cpuT = cpuD = sum / n;
        totalGB = 32; usedGB = 14.6; availGB = 17.4; ramT = ramD = usedGB / totalGB; standbyGB = 12.1; freeGB = 5.3; modGB = 0.4;
        Gpu = 87; gpuD = 0.87; ClockMHz = 5700;
        for (int s = 0; s < HIST; s++) { cpuH[s] = (float)(0.25 + 0.2 * Math.Sin(s / 7.0) + 0.1 * rnd.NextDouble()); ramH[s] = (float)(0.44 + 0.02 * Math.Sin(s / 15.0)); gpuH[s] = (float)(0.8 + 0.12 * Math.Sin(s / 5.0)); }
        head = 0; samples = HIST; GamePid = 1; gameCpu = 0.231; gameRamGB = 6.42; gamePrio = "High"; gameMask = 0xFFFF; GameName = "FiveM_b3258_GTAProcess";
        phase = 3.3f;
    }

    public void Render(Graphics g, Size cs) {
        int w = cs.Width, h = cs.Height;
        if (w < 200 || h < 200) { g.Clear(BG); return; }
        if (bg == null || bgSize != cs) BuildBg(cs);
        g.DrawImageUnscaled(bg, 0, 0);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;

        // sweeping scan band
        float sy = (float)((phase * 40) % (h + 160)) - 80;
        RectangleF band = new RectangleF(0, sy, w, 80);
        using (LinearGradientBrush lb = new LinearGradientBrush(new RectangleF(0, sy - 1, w, 82), A(CY, 0), A(CY, 14), 90f)) g.FillRectangle(lb, band);

        float pad = 12;
        // header
        using (Font ft = new Font("Bahnschrift", 15f, FontStyle.Bold))
        using (Font fs = new Font("Consolas", 9f)) {
            DT(g, "NIGHTFRAME", ft, CY, pad, pad - 2);
            SizeF tw = g.MeasureString("NIGHTFRAME", ft);
            DT(g, "//  LIVE TELEMETRY", fs, DM, pad + tw.Width + 4, pad + 6);
            bool blink = ((int)(phase * 2)) % 2 == 0;
            ulong up = 0; try { up = GetTickCount64() / 1000; } catch { }
            string right = string.Format("UPTIME {0}d {1:00}h {2:00}m    {3:HH:mm:ss}", up / 86400, (up / 3600) % 24, (up / 60) % 60, DateTime.Now);
            TextR(g, right, fs, TX, w - pad, pad + 6);
            SizeF rw = g.MeasureString(right, fs);
            using (SolidBrush b = new SolidBrush(blink ? RD : A(RD, 70))) g.FillEllipse(b, w - pad - rw.Width - 62, pad + 9, 9, 9);
            DT(g, "LIVE", fs, blink ? RD : A(RD, 120), w - pad - rw.Width - 50, pad + 6);
        }
        float hy = pad + 34;
        using (LinearGradientBrush lb = new LinearGradientBrush(new RectangleF(pad, hy, w - 2 * pad, 2), CY, A(MG, 0), 0f)) g.FillRectangle(lb, pad, hy, w - 2 * pad, 2);

        float top = hy + 12;
        float stripH = 40;
        float bottom = h - pad - stripH - 10;
        float lw = Math.Max(250, Math.Min(380, w * 0.28f));

        // ------------------------------------------------ left: gauges
        RectangleF L = new RectangleF(pad, top, lw, bottom - top);
        Frame(g, L, "SYSTEM LOAD", CY);
        float d1 = Math.Min(lw - 110, (L.Height - 70) * 0.52f);
        float cx = L.Left + lw / 2, cy1 = L.Top + 26 + d1 / 2 + 8;
        string clock = ClockMHz > 0 ? (ClockMHz / 1000.0).ToString("0.00") + " GHz" : "CPU";
        Gauge(g, cx, cy1, d1, cpuD, ((int)Math.Round(cpuD * 100)).ToString(), "%", "CPU  " + clock, CY, MG, true);
        float d2 = Math.Min((lw - 100) / 2, L.Bottom - (cy1 + d1 / 2) - 84);
        if (d2 > 50) {
            float cy2 = cy1 + d1 / 2 + 34 + d2 / 2;
            Gauge(g, L.Left + lw * 0.27f, cy2, d2, ramD, ((int)Math.Round(ramD * 100)).ToString(), "%", string.Format("RAM {0:0.0}G", usedGB), VI, MG, false);
            Gauge(g, L.Left + lw * 0.73f, cy2, d2, gpuD, Gpu < 0 ? "--" : ((int)Math.Round(gpuD * 100)).ToString(), Gpu < 0 ? "" : "%", "GPU 3D", LM, CY, false);
            float ty = cy2 + d2 / 2 + 22;
            using (Font f = new Font("Consolas", 8.5f, FontStyle.Bold)) {
                if (peakCore >= 0) {
                    bool bound = peakVal >= 0.95 && cpuT < 0.6;
                    string s = bound ? "!  ONE CORE MAXED - THREAD-BOUND" : "PEAK CORE  " + CoreLabel(peakCore) + "  " + (int)Math.Round(peakVal * 100) + "%";
                    TextC(g, s, f, bound ? AM : DM, cx, ty);
                }
            }
        }

        // ------------------------------------------------ right
        float rx = L.Right + 14, rw2 = w - pad - rx;
        float gridH = (bottom - top) * 0.56f;
        RectangleF G = new RectangleF(rx, top, rw2, gridH);
        string gl = "CORE MATRIX  //  " + (CpuName.Length > 0 ? CpuName.ToUpper() + "  //  " : "") + n + " THREADS";
        Frame(g, G, gl, CY);
        DrawCores(g, new RectangleF(G.Left + 12, G.Top + 24, G.Width - 24, G.Height - 34));

        float chartTop = G.Bottom + 10, barH = 74;
        float chartH = bottom - chartTop - barH - 10;
        if (chartH > 60) {
            float cw = (rw2 - 10) / 2;
            RectangleF C1 = new RectangleF(rx, chartTop, cw, chartH), C2 = new RectangleF(rx + cw + 10, chartTop, cw, chartH);
            Frame(g, C1, "CPU / GPU  //  120 s", CY);
            Chart(g, C1, cpuH, CY, Gpu >= 0 ? gpuH : null, LM);
            Frame(g, C2, "MEMORY  //  120 s", VI);
            Chart(g, C2, ramH, VI, null, LM);
        }
        RectangleF M = new RectangleF(rx, bottom - barH, rw2, barH);
        Frame(g, M, "MEMORY MAP", MG);
        MemBar(g, new RectangleF(M.Left + 14, M.Top + 24, M.Width - 28, M.Height - 30));

        // ------------------------------------------------ target strip
        RectangleF T = new RectangleF(pad, h - pad - stripH, w - 2 * pad, stripH);
        Target(g, T);
    }

    string CoreLabel(int i) {
        if (PThreads > 0 && PThreads < n) {
            if (i < PThreads) return Smt ? string.Format("{0}{1}.{2}", GroupA.Substring(0, 1), i / 2, i % 2) : GroupA.Substring(0, 1) + i;
            int j = i - PThreads; return GroupBSmt ? string.Format("{0}{1}.{2}", GroupB.Substring(0, 1), j / 2, j % 2) : GroupB.Substring(0, 1) + j;
        }
        return Smt ? string.Format("C{0}.{1}", i / 2, i % 2) : "C" + i;
    }

    void Gauge(Graphics g, float cx, float cy, float d, double v, string big, string unit, string sub, Color c1, Color c2, bool main) {
        if (d < 30) return;
        float r = d / 2, pw = Math.Max(5, d * 0.075f);
        RectangleF rc = new RectangleF(cx - r, cy - r, d, d);
        float sweep = (float)(Math.Max(0, Math.Min(1, v)) * 270);
        using (SolidBrush b = new SolidBrush(PN)) g.FillEllipse(b, cx - r + pw, cy - r + pw, d - 2 * pw, d - 2 * pw);
        using (Pen p = new Pen(A(Color.White, 16), pw)) g.DrawArc(p, rc, 135, 270);
        if (sweep > 0.5f) {
            using (Pen p = new Pen(A(c1, 34), pw * 2.4f)) { p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; g.DrawArc(p, rc, 135, sweep); }
            using (LinearGradientBrush lb = new LinearGradientBrush(new RectangleF(rc.X - 1, rc.Y - 1, rc.Width + 2, rc.Height + 2), c1, c2, 45f))
            using (Pen p = new Pen(lb, pw)) { p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; g.DrawArc(p, rc, 135, sweep); }
            double a = (135 + sweep) * Math.PI / 180;
            float ex = cx + (float)(Math.Cos(a) * r), ey = cy + (float)(Math.Sin(a) * r);
            using (SolidBrush b = new SolidBrush(A(Color.White, 230))) g.FillEllipse(b, ex - pw * 0.32f, ey - pw * 0.32f, pw * 0.64f, pw * 0.64f);
        }
        // ticks
        int ticks = main ? 40 : 24;
        for (int i = 0; i <= ticks; i++) {
            double t = (double)i / ticks; double a = (135 + t * 270) * Math.PI / 180;
            float r1 = r + pw * 0.9f, r2 = r1 + (i % 5 == 0 ? pw * 0.9f : pw * 0.45f);
            using (Pen p = new Pen(t <= v ? A(Heat(t), 220) : A(DM, 60), i % 5 == 0 ? 1.6f : 1f))
                g.DrawLine(p, cx + (float)(Math.Cos(a) * r1), cy + (float)(Math.Sin(a) * r1), cx + (float)(Math.Cos(a) * r2), cy + (float)(Math.Sin(a) * r2));
        }
        // spinning segments
        float rr = r + pw * 2.4f; float sp = (phase * (main ? 40 : -55)) % 360;
        using (Pen p = new Pen(A(c1, 70), 1.2f))
            for (int k = 0; k < 6; k++) g.DrawArc(p, cx - rr, cy - rr, rr * 2, rr * 2, sp + k * 60, 28);
        // inner ring
        float ir = r - pw * 1.6f;
        using (Pen p = new Pen(A(c1, 40), 1f)) { p.DashStyle = DashStyle.Dot; g.DrawEllipse(p, cx - ir, cy - ir, ir * 2, ir * 2); }
        // text
        using (Font fb = new Font("Bahnschrift", Math.Max(9f, d * (main ? 0.2f : 0.22f)), FontStyle.Bold))
        using (Font fu = new Font("Bahnschrift", Math.Max(7f, d * 0.075f)))
        using (Font fsub = new Font("Consolas", Math.Max(7f, main ? 9f : 7.5f), FontStyle.Bold)) {
            SizeF sb = g.MeasureString(big, fb), su = g.MeasureString(unit, fu);
            float tx = cx - (sb.Width + su.Width * 0.8f) / 2, ty = cy - sb.Height * 0.62f;
            DT(g, big, fb, TX, tx, ty);
            DT(g, unit, fu, A(c1, 230), tx + sb.Width - su.Width * 0.15f, ty + sb.Height - su.Height * 1.25f);
            TextC(g, sub, fsub, A(c1, 230), cx, cy + sb.Height * 0.42f);
        }
    }

    void DrawCores(Graphics g, RectangleF area) {
        bool split = PThreads > 0 && PThreads < n;
        int[] starts = split ? new int[] { 0, PThreads } : new int[] { 0 };
        int[] counts = split ? new int[] { PThreads, n - PThreads } : new int[] { n };
        string[] names = split ? new string[] { GroupA, GroupB } : new string[] { "CORES" };
        int totalRows = 0; int[] perRow = new int[starts.Length];
        for (int k = 0; k < starts.Length; k++) {
            perRow[k] = Math.Min(counts[k], 16);
            totalRows += (counts[k] + perRow[k] - 1) / perRow[k];
        }
        float headH = 18, gap = 5;
        float tileH = (area.Height - starts.Length * headH - (totalRows - 1) * gap - (starts.Length - 1) * 6) / totalRows;
        if (tileH < 18) tileH = 18;
        float y = area.Top;
        bool pinned = gameMask != 0 && GamePid > 0 && (n >= 64 || gameMask != ((1L << n) - 1));
        using (Font fh = new Font("Consolas", 8f, FontStyle.Bold))
        using (Font fl = new Font("Consolas", 7f))
        using (Font fp = new Font("Bahnschrift", Math.Max(7f, Math.Min(11f, tileH * 0.16f)), FontStyle.Bold)) {
            for (int k = 0; k < starts.Length; k++) {
                double avg = 0; for (int i = 0; i < counts[k]; i++) avg += coreD[starts[k] + i]; avg /= Math.Max(1, counts[k]);
                DT(g, string.Format("{0}  x{1}", names[k], counts[k]), fh, k == 0 ? CY : VI, area.Left, y);
                TextR(g, "AVG " + (int)Math.Round(avg * 100) + "%", fh, DM, area.Right, y);
                if (pinned && k == 0) { using (Font f2 = new Font("Consolas", 8f, FontStyle.Bold)) DT(g, "<>  " + (GameName.Length > 0 ? GameName : "GAME") + " PINNED", f2, AM, area.Left + 150, y); }
                y += headH;
                int pr = perRow[k]; float tw = (area.Width - (pr - 1) * gap) / pr; if (tw > 120) tw = 120;
                float rowW = pr * tw + (pr - 1) * gap, x0 = area.Left + (area.Width - rowW) / 2;
                for (int i = 0; i < counts[k]; i++) {
                    int idx = starts[k] + i, row = i / pr, col = i % pr;
                    RectangleF t = new RectangleF(x0 + col * (tw + gap), y + row * (tileH + gap), tw, tileH);
                    Tile(g, t, idx, fl, fp, pinned && ((gameMask >> idx) & 1) == 1);
                }
                y += ((counts[k] + pr - 1) / pr) * (tileH + gap) - gap + 6;
            }
        }
    }

    void Tile(Graphics g, RectangleF t, int idx, Font fl, Font fp, bool pin) {
        double v = coreD[idx]; Color c = Heat(v);
        using (GraphicsPath gp = Chamfer(t, Math.Min(6, t.Width / 5))) {
            using (SolidBrush b = new SolidBrush(A(Color.Black, 120))) g.FillPath(b, gp);
            float fh = (float)(v * (t.Height - 2));
            if (fh > 1) {
                RectangleF fr = new RectangleF(t.Left + 1, t.Bottom - 1 - fh, t.Width - 2, fh);
                Region old = g.Clip; g.SetClip(gp, CombineMode.Intersect);
                using (LinearGradientBrush lb = new LinearGradientBrush(new RectangleF(fr.X, fr.Y - 1, fr.Width, fr.Height + 2), A(c, 220), A(c, 40), 90f)) g.FillRectangle(lb, fr);
                using (Pen p = new Pen(A(Color.White, 150), 1f)) g.DrawLine(p, fr.Left, fr.Top, fr.Right, fr.Top);
                // per-core history
                PointF[] pts = new PointF[CHIST];
                for (int s = 0; s < CHIST; s++) {
                    float hv = coreH[idx, (coreHead + s) % CHIST];
                    pts[s] = new PointF(t.Left + 2 + (t.Width - 4) * s / (CHIST - 1), t.Bottom - 2 - hv * (t.Height - 6));
                }
                using (Pen p = new Pen(A(TX, 70), 1f)) g.DrawLines(p, pts);
                g.Clip = old;
            } else {
                PointF[] pts = new PointF[CHIST];
                for (int s = 0; s < CHIST; s++) {
                    float hv = coreH[idx, (coreHead + s) % CHIST];
                    pts[s] = new PointF(t.Left + 2 + (t.Width - 4) * s / (CHIST - 1), t.Bottom - 2 - hv * (t.Height - 6));
                }
                using (Pen p = new Pen(A(TX, 50), 1f)) g.DrawLines(p, pts);
            }
            using (Pen p = new Pen(v >= 0.85 ? A(RD, 230) : A(c, 110), v >= 0.85 ? 1.6f : 1f)) g.DrawPath(p, gp);
        }
        if (t.Width >= 26) DT(g, CoreLabel(idx), fl, A(TX, 150), t.Left + 2, t.Top + 2);
        if (t.Height >= 36) TextC(g, ((int)Math.Round(v * 100)).ToString(), fp, TX, t.Left + t.Width / 2, t.Bottom - fp.Height - 3);
        if (pin) {
            float px = t.Right - 7, py = t.Top + 6;
            using (SolidBrush b = new SolidBrush(AM)) g.FillPolygon(b, new PointF[] { new PointF(px, py - 3.5f), new PointF(px + 3.5f, py), new PointF(px, py + 3.5f), new PointF(px - 3.5f, py) });
        }
    }

    void Chart(Graphics g, RectangleF fr, float[] data, Color c, float[] data2, Color c2) {
        RectangleF r = new RectangleF(fr.Left + 12, fr.Top + 24, fr.Width - 24, fr.Height - 32);
        using (Pen p = new Pen(A(CY, 22), 1f)) {
            p.DashStyle = DashStyle.Dash;
            for (int q = 1; q < 4; q++) { float y = r.Top + r.Height * q / 4; g.DrawLine(p, r.Left, y, r.Right, y); }
        }
        float step = r.Width / (HIST - 1);
        float off = (head % 10) * step;
        using (Pen p = new Pen(A(CY, 14), 1f)) for (float x = r.Right - off; x > r.Left; x -= step * 10) g.DrawLine(p, x, r.Top, x, r.Bottom);
        Series(g, r, data, c, true);
        if (data2 != null) Series(g, r, data2, c2, false);
        // stats
        double now = data[(head + HIST - 1) % HIST], mx = 0, sum = 0; int cnt = Math.Max(1, samples);
        for (int s = 0; s < samples; s++) { double v = data[(head + HIST - 1 - s) % HIST]; sum += v; if (v > mx) mx = v; }
        using (Font f = new Font("Consolas", 8f, FontStyle.Bold)) {
            string st = string.Format("NOW {0}%   AVG {1}%   MAX {2}%", (int)Math.Round(now * 100), (int)Math.Round(sum / cnt * 100), (int)Math.Round(mx * 100));
            TextR(g, st, f, A(c, 230), fr.Right - 12, fr.Top + 5);
            if (data2 != null) TextR(g, "GPU " + (int)Math.Round(data2[(head + HIST - 1) % HIST] * 100) + "%", f, A(c2, 230), fr.Right - 12, fr.Bottom - 18);
        }
    }

    void Series(Graphics g, RectangleF r, float[] data, Color c, bool fill) {
        if (samples < 2) return;
        int cnt = samples; PointF[] pts = new PointF[cnt];
        float step = r.Width / (HIST - 1);
        for (int s = 0; s < cnt; s++) {
            int i = (head - cnt + s + HIST * 2) % HIST;
            float x = r.Right - (cnt - 1 - s) * step;
            pts[s] = new PointF(x, r.Bottom - data[i] * r.Height);
        }
        if (fill) {
            using (GraphicsPath gp = new GraphicsPath()) {
                gp.AddLines(pts); gp.AddLine(pts[cnt - 1].X, r.Bottom, pts[0].X, r.Bottom); gp.CloseFigure();
                using (LinearGradientBrush lb = new LinearGradientBrush(new RectangleF(r.X, r.Y - 1, r.Width, r.Height + 2), A(c, 110), A(c, 0), 90f)) g.FillPath(lb, gp);
            }
            using (Pen p = new Pen(A(c, 60), 4f)) g.DrawLines(p, pts);
        }
        using (Pen p = new Pen(c, 1.6f)) g.DrawLines(p, pts);
        PointF e = pts[cnt - 1];
        using (SolidBrush b = new SolidBrush(c)) g.FillEllipse(b, e.X - 3, e.Y - 3, 6, 6);
    }

    void MemBar(Graphics g, RectangleF r) {
        float bh = Math.Min(16, r.Height - 20);
        RectangleF bar = new RectangleF(r.Left, r.Top, r.Width, bh);
        using (SolidBrush b = new SolidBrush(A(Color.White, 10))) g.FillRectangle(b, bar);
        double tot = Math.Max(0.1, totalGB);
        double inUse = usedGB - (modGB > 0 ? modGB : 0);
        double[] vals; Color[] cols; string[] names;
        if (standbyGB >= 0) {
            vals = new double[] { inUse, Math.Max(0, modGB), standbyGB, Math.Max(0, freeGB) };
            cols = new Color[] { MG, AM, VI, CY }; names = new string[] { "IN USE", "MODIFIED", "STANDBY CACHE", "FREE" };
        } else {
            vals = new double[] { usedGB, availGB }; cols = new Color[] { MG, CY }; names = new string[] { "IN USE", "AVAILABLE" };
        }
        float x = bar.Left;
        for (int i = 0; i < vals.Length; i++) {
            float sw = (float)(vals[i] / tot * bar.Width); if (x + sw > bar.Right) sw = bar.Right - x;
            if (sw > 0.5f) {
                using (LinearGradientBrush lb = new LinearGradientBrush(new RectangleF(x, bar.Top - 1, sw + 1, bar.Height + 2), A(cols[i], 230), A(cols[i], 120), 90f)) g.FillRectangle(lb, x, bar.Top, sw, bar.Height);
                using (Pen p = new Pen(BG, 2f)) g.DrawLine(p, x + sw, bar.Top, x + sw, bar.Bottom);
            }
            x += sw;
        }
        using (Pen p = new Pen(A(CY, 60))) g.DrawRectangle(p, bar.X, bar.Y, bar.Width, bar.Height);
        using (Font f = new Font("Consolas", 8f, FontStyle.Bold)) {
            float lx = r.Left, ly = bar.Bottom + 5;
            for (int i = 0; i < vals.Length; i++) {
                using (SolidBrush b = new SolidBrush(cols[i])) g.FillRectangle(b, lx, ly + 3, 8, 8);
                string s = string.Format("{0} {1:0.0} GB", names[i], vals[i]);
                DT(g, s, f, TX, lx + 12, ly); lx += g.MeasureString(s, f).Width + 28;
            }
            TextR(g, string.Format("{0:0.0} / {1:0.0} GB", usedGB, totalGB), f, DM, r.Right, ly);
        }
    }

    void Target(Graphics g, RectangleF T) {
        bool has = GamePid > 0 && gameCpu >= 0;
        Color c = has ? AM : DM;
        Frame(g, T, null, c);
        using (Font fb = new Font("Bahnschrift", 11f, FontStyle.Bold))
        using (Font fs = new Font("Consolas", 9f, FontStyle.Bold)) {
            float x = T.Left + 16, y = T.Top + (T.Height - fb.Height) / 2;
            int ch = ((int)(phase * 3)) % 3;
            DT(g, "TARGET " + new string('>', ch + 1).PadRight(3), fs, c, x, y + 2); x += 92;
            if (!has) { DT(g, "NO GAME LOCKED  -  start FiveM, NightFrame locks on automatically", fs, DM, x, y + 2); return; }
            DT(g, GameName.ToUpper(), fb, TX, x, y); x += g.MeasureString(GameName.ToUpper(), fb).Width + 24;
            string cores = "ALL";
            if (gameMask != 0 && (n >= 64 || gameMask != ((1L << n) - 1))) {
                int lo = -1, hi = -1, cnt = 0;
                for (int i = 0; i < n; i++) if (((gameMask >> i) & 1) == 1) { if (lo < 0) lo = i; hi = i; cnt++; }
                cores = cnt == hi - lo + 1 ? string.Format("{0}-{1}", lo, hi) : cnt + " SELECTED";
            }
            string[] k = { "CPU", "RAM", "PRIORITY", "CORES" };
            string[] v = { string.Format("{0:0.0}%", gameCpu * 100), string.Format("{0:0.00} GB", gameRamGB), gamePrio.ToUpper(), cores };
            for (int i = 0; i < k.Length; i++) {
                DT(g, k[i], fs, DM, x, y + 2); x += g.MeasureString(k[i], fs).Width + 2;
                DT(g, v[i], fs, i == 2 && gamePrio != "High" && gamePrio != "RealTime" ? AM : CY, x, y + 2); x += g.MeasureString(v[i], fs).Width + 22;
            }
        }
    }
}
}
'@
$script:LiveOk = $true
} catch { $script:LiveErr = $_.Exception.Message }

# Minimal UI controls: sidebar, cards, switches, rounded buttons (falls back to plain WinForms if this fails)
$script:UiOk = $false
try {
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -IgnoreWarnings -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace NightFrameUI {

public static class Pal {
    public static Color Bg = Color.FromArgb(15, 17, 21);
    public static Color Side = Color.FromArgb(19, 21, 26);
    public static Color Surface = Color.FromArgb(24, 27, 33);
    public static Color Surface2 = Color.FromArgb(32, 36, 44);
    public static Color Border = Color.FromArgb(42, 47, 57);
    public static Color Text = Color.FromArgb(236, 238, 241);
    public static Color Dim = Color.FromArgb(139, 146, 158);
    public static Color Accent = Color.FromArgb(56, 189, 248);

    public static Color Blend(Color a, Color b, double t) {
        if (t < 0) t = 0; if (t > 1) t = 1;
        return Color.FromArgb((int)(a.A + (b.A - a.A) * t), (int)(a.R + (b.R - a.R) * t), (int)(a.G + (b.G - a.G) * t), (int)(a.B + (b.B - a.B) * t));
    }
    public static Color Alpha(Color c, int a) { return Color.FromArgb(Math.Max(0, Math.Min(255, a)), c.R, c.G, c.B); }
    public static bool IsLight(Color c) { return (c.R * 299 + c.G * 587 + c.B * 114) / 1000 > 150; }
    public static GraphicsPath Round(RectangleF r, float rad) {
        GraphicsPath p = new GraphicsPath();
        float d = Math.Min(rad * 2, Math.Min(r.Width, r.Height));
        if (d < 1) { p.AddRectangle(r); return p; }
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
    public static Font Glyph(float size) {
        string[] names = { "Segoe Fluent Icons", "Segoe MDL2 Assets" };
        foreach (string n in names) {
            try { using (FontFamily ff = new FontFamily(n)) { return new Font(n, size); } } catch { }
        }
        return new Font("Segoe UI Symbol", size);
    }
    public static void Prep(Graphics g) {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;
    }
}

// Small animation helper: one shared timer, values ease towards their targets
public class Anim {
    double v, target; Timer t; Control owner; public double Speed = 0.22;
    public Anim(Control c, double start) { owner = c; v = start; target = start; t = new Timer(); t.Interval = 15; t.Tick += Step; }
    public double Value { get { return v; } }
    public void To(double x) { target = x; if (Math.Abs(target - v) > 0.001) t.Start(); }
    public void Snap(double x) { v = x; target = x; t.Stop(); owner.Invalidate(); }
    void Step(object s, EventArgs e) {
        v += (target - v) * Speed;
        if (Math.Abs(target - v) < 0.004) { v = target; t.Stop(); }
        if (!owner.IsDisposed) owner.Invalidate();
    }
    public void Dispose() { t.Stop(); t.Dispose(); }
}

public static class Theme {
    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int val, int size);
    [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)] static extern int SetWindowTheme(IntPtr h, string app, string id);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, IntPtr l);

    public static void DarkTitle(Form f) {
        EventHandler go = delegate {
            try {
                int on = 1;
                if (DwmSetWindowAttribute(f.Handle, 20, ref on, 4) != 0) DwmSetWindowAttribute(f.Handle, 19, ref on, 4);
                int cap = Pal.Bg.R | (Pal.Bg.G << 8) | (Pal.Bg.B << 16);
                DwmSetWindowAttribute(f.Handle, 35, ref cap, 4);
                int round = 2; DwmSetWindowAttribute(f.Handle, 33, ref round, 4);
            } catch { }
        };
        if (f.IsHandleCreated) go(f, EventArgs.Empty); else f.HandleCreated += go;
    }
    public static void DoubleBuffer(Control c) {
        try {
            PropertyInfo p = typeof(Control).GetProperty("DoubleBuffered", BindingFlags.Instance | BindingFlags.NonPublic);
            if (p != null) p.SetValue(c, true, null);
        } catch { }
    }
    // Dark scrollbars (Windows 10 1809+) and a dark column header for list views
    public static void DarkScroll(Control c) {
        EventHandler go = delegate {
            try {
                SetWindowTheme(c.Handle, "DarkMode_Explorer", null);
                ListView lv = c as ListView;
                if (lv != null) {
                    IntPtr hdr = SendMessage(lv.Handle, 0x101F, IntPtr.Zero, IntPtr.Zero);
                    if (hdr != IntPtr.Zero) SetWindowTheme(hdr, "DarkMode_ItemsView", null);
                }
            } catch { }
        };
        if (c.IsHandleCreated) go(c, EventArgs.Empty); else c.HandleCreated += go;
    }
}

// Rounded flat button with a soft hover fade
public class NFButton : Button {
    Anim hover; bool down;
    public int Radius = 8;
    public bool Accent;
    public NFButton() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.SupportsTransparentBackColor, true);
        FlatStyle = FlatStyle.Flat; FlatAppearance.BorderSize = 0;
        BackColor = Pal.Surface2; ForeColor = Pal.Text; Cursor = Cursors.Hand;
        Font = new Font("Segoe UI Semibold", 9.75f);
        hover = new Anim(this, 0);
    }
    protected override void OnMouseEnter(EventArgs e) { hover.To(1); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover.To(0); down = false; base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { down = true; Invalidate(); base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    public override Size GetPreferredSize(Size proposed) {
        Size t = TextRenderer.MeasureText(Text, Font);
        return new Size(t.Width + Padding.Horizontal + 28, Math.Max(36, t.Height + 16));
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; Pal.Prep(g);
        Color parent = Parent != null ? Parent.BackColor : Pal.Bg;
        g.Clear(parent);
        Color baseC = BackColor;
        Color c = Pal.Blend(baseC, Pal.IsLight(baseC) ? Color.White : Pal.Blend(baseC, Color.White, 0.5), hover.Value * 0.25);
        if (down) c = Pal.Blend(c, Color.Black, 0.15);
        if (!Enabled) c = Pal.Blend(baseC, parent, 0.55);
        RectangleF r = new RectangleF(0.5f, 0.5f, Width - 1.5f, Height - 1.5f);
        using (GraphicsPath p = Pal.Round(r, Radius)) {
            using (SolidBrush b = new SolidBrush(c)) g.FillPath(b, p);
            if (!Pal.IsLight(baseC)) using (Pen pen = new Pen(Pal.Alpha(Pal.Blend(Pal.Border, Pal.Accent, hover.Value * 0.6), 255), 1f)) g.DrawPath(pen, p);
        }
        Color fc = ForeColor;
        if (Pal.IsLight(baseC) && fc == Pal.Text) fc = Color.FromArgb(12, 14, 18);
        if (!Enabled) fc = Pal.Dim;
        TextRenderer.DrawText(g, Text, Font, ClientRectangle, fc, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
    }
}

// iOS-style switch (still a CheckBox: Checked / CheckedChanged work as before)
public class NFToggle : CheckBox {
    Anim knob;
    public Color OnColor = Pal.Accent;
    public string SubText = "";
    public NFToggle() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        Cursor = Cursors.Hand; ForeColor = Pal.Text; Font = new Font("Segoe UI", 10f);
        knob = new Anim(this, 0); AutoSize = false;
    }
    protected override void OnCheckedChanged(EventArgs e) { knob.To(Checked ? 1 : 0); base.OnCheckedChanged(e); }
    protected override void OnCreateControl() { knob.Snap(Checked ? 1 : 0); base.OnCreateControl(); }
    public override Size GetPreferredSize(Size proposed) {
        Size t = TextRenderer.MeasureText(Text, Font);
        int w = t.Width;
        int h = Math.Max(28, t.Height + 4);
        if (SubText.Length > 0) {
            using (Font f = new Font("Segoe UI", 8.5f)) { Size s = TextRenderer.MeasureText(SubText, f); w = Math.Max(w, s.Width); h = t.Height + s.Height + 6; }
        }
        return new Size(w + 58, h);
    }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; Pal.Prep(g);
        g.Clear(Parent != null ? Parent.BackColor : Pal.Bg);
        float k = (float)knob.Value;
        RectangleF tr = new RectangleF(1, (Height - 24) / 2f, 44, 24);
        using (GraphicsPath p = Pal.Round(tr, 12)) {
            using (SolidBrush b = new SolidBrush(Pal.Blend(Pal.Surface2, OnColor, k))) g.FillPath(b, p);
            using (Pen pen = new Pen(Pal.Blend(Pal.Border, OnColor, k))) g.DrawPath(pen, p);
        }
        float kx = tr.X + 3 + k * 20;
        using (SolidBrush b = new SolidBrush(Pal.Blend(Pal.Dim, Color.White, k))) g.FillEllipse(b, kx, tr.Y + 3, 18, 18);
        Rectangle txt = new Rectangle(56, 0, Width - 56, Height);
        if (SubText.Length > 0) {
            Size t = TextRenderer.MeasureText(Text, Font);
            TextRenderer.DrawText(g, Text, Font, new Point(56, Height / 2 - t.Height + 1), Enabled ? ForeColor : Pal.Dim, TextFormatFlags.NoPrefix);
            using (Font f = new Font("Segoe UI", 8.5f))
                TextRenderer.DrawText(g, SubText, f, new Point(56, Height / 2 + 1), Pal.Dim, TextFormatFlags.NoPrefix);
        } else {
            TextRenderer.DrawText(g, Text, Font, txt, Enabled ? ForeColor : Pal.Dim, TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }
    }
}

// Big action card: icon, title, one-line description. Still a Button (Click works).
public class NFCard : Button {
    Anim hover; bool down;
    public string Title = "", Sub = "", Glyph = "\uE945", Badge = "";
    public Color Tint = Pal.Accent;
    public bool Big;
    public NFCard() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat; FlatAppearance.BorderSize = 0; Cursor = Cursors.Hand;
        hover = new Anim(this, 0); hover.Speed = 0.18;
    }
    protected override void OnMouseEnter(EventArgs e) { hover.To(1); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover.To(0); down = false; base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { down = true; Invalidate(); base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; Pal.Prep(g);
        g.Clear(Parent != null ? Parent.BackColor : Pal.Bg);
        float h = (float)hover.Value;
        float lift = down ? 0 : h * 2f;
        RectangleF r = new RectangleF(1, 3 - lift, Width - 3, Height - 5);
        float rad = Big ? 16 : 12;
        using (GraphicsPath p = Pal.Round(r, rad)) {
            if (Big) {
                using (LinearGradientBrush lb = new LinearGradientBrush(r, Pal.Blend(Pal.Surface, Tint, 0.16 + h * 0.06), Pal.Surface, 35f)) g.FillPath(lb, p);
            } else {
                using (SolidBrush b = new SolidBrush(Pal.Blend(Pal.Surface, Pal.Surface2, h))) g.FillPath(b, p);
            }
            using (Pen pen = new Pen(Pal.Blend(Pal.Border, Tint, Big ? 0.35 + h * 0.5 : h * 0.7), Big ? 1.4f : 1f)) g.DrawPath(pen, p);
        }
        float ic = Big ? 52 : 40;
        float pad = Big ? 22 : 16;
        RectangleF icr = new RectangleF(r.X + pad, r.Y + (Big ? pad : (r.Height - ic) / 2), ic, ic);
        using (GraphicsPath p = Pal.Round(icr, ic / 3.2f)) using (SolidBrush b = new SolidBrush(Pal.Alpha(Tint, Big ? 255 : 40))) g.FillPath(b, p);
        using (Font gf = Pal.Glyph(Big ? 20 : 15))
            TextRenderer.DrawText(g, Glyph, gf, Rectangle.Round(icr), Big ? Color.FromArgb(10, 12, 16) : Tint, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding);
        using (Font ft = new Font("Segoe UI Semibold", Big ? 15f : 11f))
        using (Font fs = new Font("Segoe UI", Big ? 10f : 9f)) {
            if (Big) {
                float ty = icr.Bottom + 14;
                TextRenderer.DrawText(g, Title, ft, new Point((int)(r.X + pad), (int)ty), Pal.Text, TextFormatFlags.NoPrefix);
                Rectangle sr = new Rectangle((int)(r.X + pad), (int)(ty + ft.Height + 6), (int)(r.Width - pad * 2), (int)(r.Bottom - ty - ft.Height - 10));
                TextRenderer.DrawText(g, Sub, fs, sr, Pal.Dim, TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                // arrow
                using (Font af = Pal.Glyph(12))
                    TextRenderer.DrawText(g, "\uE72A", af, new Point((int)(r.Right - pad - 16 + h * 4), (int)(r.Y + pad + 16)), Pal.Alpha(Tint, 120 + (int)(h * 135)), TextFormatFlags.NoPadding);
            } else {
                int tx = (int)(icr.Right + 14);
                int w = (int)(r.Right - tx - 10);
                Size ts = TextRenderer.MeasureText(Title, ft);
                Size ss = TextRenderer.MeasureText(g, Sub, fs, new Size(w, 200), TextFormatFlags.WordBreak);
                int top = (int)(r.Y + (r.Height - ts.Height - ss.Height - 2) / 2);
                TextRenderer.DrawText(g, Title, ft, new Rectangle(tx, top, w, ts.Height), Pal.Text, TextFormatFlags.NoPrefix | TextFormatFlags.EndEllipsis);
                TextRenderer.DrawText(g, Sub, fs, new Rectangle(tx, top + ts.Height + 2, w, ss.Height), Pal.Dim, TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
            }
            if (Badge.Length > 0) {
                Size bs = TextRenderer.MeasureText(Badge, fs);
                RectangleF br = new RectangleF(r.Right - bs.Width - pad - 10, r.Y + pad - 2, bs.Width + 12, bs.Height + 4);
                if (Big) br.X -= 26;
                using (GraphicsPath p = Pal.Round(br, br.Height / 2)) using (SolidBrush b = new SolidBrush(Pal.Alpha(Tint, 46))) g.FillPath(b, p);
                TextRenderer.DrawText(g, Badge, fs, Rectangle.Round(br), Tint, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            }
        }
    }
}

// Thin labelled meter with eased value
public class NFStat : Control {
    Anim val;
    public string Label = "CPU";
    public Color Tint = Pal.Accent;
    public NFStat() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        val = new Anim(this, 0); val.Speed = 0.12; Size = new Size(200, 52); Font = new Font("Segoe UI", 9.5f);
    }
    public double Value { get { return val.Value; } set { val.To(Math.Max(0, Math.Min(100, value)) / 100.0); } }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; Pal.Prep(g);
        g.Clear(Parent != null ? Parent.BackColor : Pal.Bg);
        double v = val.Value;
        TextRenderer.DrawText(g, Label, Font, new Point(0, 2), Pal.Dim, TextFormatFlags.NoPrefix);
        using (Font fb = new Font("Segoe UI Semibold", 11f)) {
            string s = ((int)Math.Round(v * 100)) + "%";
            Size sz = TextRenderer.MeasureText(s, fb);
            TextRenderer.DrawText(g, s, fb, new Point(Width - sz.Width + 4, 0), Pal.Text, TextFormatFlags.NoPrefix);
        }
        RectangleF tr = new RectangleF(0, Height - 10, Width - 1, 6);
        using (GraphicsPath p = Pal.Round(tr, 3)) using (SolidBrush b = new SolidBrush(Pal.Surface2)) g.FillPath(b, p);
        if (v > 0.005) {
            RectangleF fr = new RectangleF(0, tr.Y, (float)(tr.Width * v), tr.Height);
            Color c = v > 0.9 ? Color.FromArgb(248, 113, 113) : v > 0.75 ? Color.FromArgb(251, 191, 36) : Tint;
            using (GraphicsPath p = Pal.Round(fr, 3)) using (SolidBrush b = new SolidBrush(c)) g.FillPath(b, p);
        }
    }
}

// Sidebar navigation with a sliding selection pill. Footer controls can be docked inside it.
public class NFNav : Panel {
    public class Item { public string Glyph, Text; public Item(string g, string t) { Glyph = g; Text = t; } }
    public List<Item> Items = new List<Item>();
    public Image Logo;
    public string Title = "NightFrame", Sub = "";
    int sel = 0, hot = -1;
    Anim pill;
    public event EventHandler SelectedChanged;
    const int Top0 = 96, RowH = 44;
    public NFNav() {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        BackColor = Pal.Side; Width = 220; Font = new Font("Segoe UI", 10.5f); Cursor = Cursors.Default;
        pill = new Anim(this, 0); pill.Speed = 0.25;
    }
    public void Add(string glyph, string text) { Items.Add(new Item(glyph, text)); Invalidate(); }
    public int SelectedIndex {
        get { return sel; }
        set { if (value < 0 || value >= Items.Count || value == sel) return; sel = value; pill.To(value); if (SelectedChanged != null) SelectedChanged(this, EventArgs.Empty); }
    }
    int HitRow(Point p) { if (p.Y < Top0) return -1; int i = (p.Y - Top0) / RowH; return (i >= 0 && i < Items.Count && p.X > 8 && p.X < Width - 8) ? i : -1; }
    protected override void OnMouseMove(MouseEventArgs e) { int h = HitRow(e.Location); if (h != hot) { hot = h; Cursor = h >= 0 ? Cursors.Hand : Cursors.Default; Invalidate(); } base.OnMouseMove(e); }
    protected override void OnMouseLeave(EventArgs e) { hot = -1; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseClick(MouseEventArgs e) { int h = HitRow(e.Location); if (h >= 0) SelectedIndex = h; base.OnMouseClick(e); }
    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics; Pal.Prep(g);
        g.Clear(BackColor);
        using (Pen p = new Pen(Pal.Border)) g.DrawLine(p, Width - 1, 0, Width - 1, Height);
        if (Logo != null) g.DrawImage(Logo, new Rectangle(20, 24, 40, 40));
        using (Font ft = new Font("Segoe UI Semibold", 14f)) TextRenderer.DrawText(g, Title, ft, new Point(68, 22), Pal.Text, TextFormatFlags.NoPrefix);
        using (Font fs = new Font("Segoe UI", 8.5f)) TextRenderer.DrawText(g, Sub, fs, new Point(70, 48), Pal.Dim, TextFormatFlags.NoPrefix);
        float py = Top0 + (float)pill.Value * RowH;
        RectangleF pr = new RectangleF(12, py + 3, Width - 25, RowH - 6);
        using (GraphicsPath p = Pal.Round(pr, 10)) using (SolidBrush b = new SolidBrush(Pal.Surface2)) g.FillPath(b, p);
        using (GraphicsPath p = Pal.Round(new RectangleF(12, py + 13, 4, RowH - 26), 2)) using (SolidBrush b = new SolidBrush(Pal.Accent)) g.FillPath(b, p);
        using (Font gf = Pal.Glyph(13)) {
            for (int i = 0; i < Items.Count; i++) {
                int y = Top0 + i * RowH;
                bool on = i == sel;
                if (i == hot && !on) using (GraphicsPath p = Pal.Round(new RectangleF(12, y + 3, Width - 25, RowH - 6), 10)) using (SolidBrush b = new SolidBrush(Pal.Alpha(Pal.Surface2, 120))) g.FillPath(b, p);
                Color c = on ? Pal.Text : (i == hot ? Pal.Text : Pal.Dim);
                TextRenderer.DrawText(g, Items[i].Glyph, gf, new Rectangle(28, y, 24, RowH), on ? Pal.Accent : c, TextFormatFlags.VerticalCenter | TextFormatFlags.HorizontalCenter | TextFormatFlags.NoPadding);
                TextRenderer.DrawText(g, Items[i].Text, Font, new Rectangle(62, y, Width - 70, RowH), c, TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            }
        }
    }
}
}
'@
$script:UiOk = $true
} catch { $script:UiErr = $_.Exception.Message }

# ---------------------------------------------------------------- state ----
$script:AppVer    = '3.1'
$script:AutoLock  = $false
$script:Locked    = @{}
$script:Author    = 'NiGhTDaS'
$script:AppName   = 'NightFrame  |  Game Performance Suite  v' + $script:AppVer + '  by ' + $script:Author
$script:AppDir    = Join-Path $env:ProgramData 'NightFrame'
$script:LegacyBackupDir = Join-Path $env:ProgramData 'GameTuner\Backups'
$script:BackupDir = Join-Path $script:AppDir 'Backups'
$script:LogFile   = Join-Path $script:AppDir ('NightFrame_{0:yyyyMMdd}.log' -f (Get-Date))
New-Item -ItemType Directory -Path $script:BackupDir -Force | Out-Null
$script:Journal   = New-Object System.Collections.ArrayList
$script:LogBox    = $null
$script:StatusLbl = $null
$script:Snap      = $null
$script:Scan      = @()
$script:Busy      = $false
$script:FirstScan = $true
$script:NeedReboot = $false
$script:PinFiveM  = $true

# ------------------------------------------------------------- helpers ----
function Show-Msg([string]$Text, [string]$Buttons = 'OK', [string]$Icon = 'Information') {
    return [System.Windows.Forms.MessageBox]::Show($Text, 'NightFrame', $Buttons, $Icon)
}

function Write-Log([string]$Msg) {
    $line = '[{0:HH:mm:ss}] {1}' -f (Get-Date), $Msg
    try { Add-Content -Path $script:LogFile -Value $line -Encoding UTF8 } catch {}
    if ($script:LogBox) { $script:LogBox.AppendText($line + "`r`n") }
}

function Set-Status([string]$Text) {
    if ($script:StatusLbl) { $script:StatusLbl.Text = $Text }
    [System.Windows.Forms.Application]::DoEvents()
}

function Get-RegValue([string]$Path, [string]$Name, $Default = $null) {
    try { return (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop).$Name }
    catch { return $Default }
}

function Get-Guid([string]$Text) {
    return ([regex]'[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}').Match($Text).Value
}

# Journaled registry write: remembers the old value so it can be restored
function Set-Reg([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord') {
    try {
        $existed = $false; $old = $null; $oldType = $null
        if (Test-Path -LiteralPath $Path) {
            $key = Get-Item -LiteralPath $Path
            if ($key.GetValueNames() -contains $Name) {
                $existed = $true
                $old     = $key.GetValue($Name, $null, 'DoNotExpandEnvironmentNames')
                $oldType = $key.GetValueKind($Name).ToString()
            }
        } else {
            New-Item -Path $Path -Force | Out-Null
        }
        [void]$script:Journal.Add([pscustomobject]@{
            Kind = 'Reg'; Path = $Path; Name = $Name; Existed = $existed; Old = $old; OldType = $oldType })
        New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $Type -Force -ErrorAction Stop | Out-Null
    } catch {
        Write-Log ("  ! {0}\{1}: {2}" -f $Path, $Name, $_.Exception.Message)
    }
}

# Journaled registry delete (Restore all puts the value back)
function Remove-RegJ([string]$Path, [string]$Name) {
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $false }
        $key = Get-Item -LiteralPath $Path
        if ($key.GetValueNames() -notcontains $Name) { return $false }
        $old = $key.GetValue($Name, $null, 'DoNotExpandEnvironmentNames')
        $oldType = $key.GetValueKind($Name).ToString()
        [void]$script:Journal.Add([pscustomobject]@{ Kind = 'Reg'; Path = $Path; Name = $Name; Existed = $true; Old = $old; OldType = $oldType })
        Remove-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop
        return $true
    } catch { Write-Log ("  ! remove {0}\{1}: {2}" -f $Path, $Name, $_.Exception.Message); return $false }
}

# Power plan values (language independent: reads the hex AC / DC index lines of powercfg /qh)
$script:PwrSub = '54533251-82be-4824-96c1-47b60b740d00'   # Processor power management
$script:Pwr = @{
    BoostMode = 'be337238-0d82-4146-a960-4f3749d470c7'    # 0 off 1 on 2 aggressive ...
    EPP       = '36687f9e-e3a5-4dbf-b1dc-15eb381c6863'    # energy/performance preference 0..100 (0 = performance)
    IncPol    = '465e1f50-b610-473a-ab58-00d1077dc418'    # increase policy 2 = rocket
    IdleOff   = '5d76a2ca-e8c0-402f-a133-2158492d58ad'    # processor idle disable
    Sched     = '93b8b6dc-0698-4d1c-9ee4-0644e900c85d'    # hybrid: long thread policy (2 = prefer P-cores)
    SchedShort= 'bae08b81-2d5e-4688-ad6a-13243356654b'    # hybrid: short thread policy
    MinState  = '893dee8e-2bef-41e0-89c6-b55d0929964c'
}
function Get-PowerAC([string]$Setting, [string]$Scheme = 'SCHEME_CURRENT', [string]$Sub = $script:PwrSub) {
    foreach ($q in '/qh', '/q') {
        $o = (powercfg $q $Scheme $Sub $Setting 2>&1) | Out-String
        $m = [regex]::Matches($o, '0x[0-9a-fA-F]{8}')
        if ($m.Count -ge 2) { return [Convert]::ToInt32($m[$m.Count - 2].Value, 16) }
    }
    return $null
}
function Set-PowerAC([string]$Setting, [int]$Value, [string]$Label, [string]$Sub = $script:PwrSub) {
    $scheme = Get-Guid ((powercfg /getactivescheme 2>&1) | Out-String)
    $old = Get-PowerAC $Setting $scheme $Sub
    if ($null -eq $old) { Write-Log "  - $Label not available on this PC/Windows - skipped"; return }
    if ($old -eq $Value) { Write-Log "  - $Label already $Value"; return }
    powercfg -setacvalueindex $scheme $Sub $Setting $Value 2>&1 | Out-Null
    [void]$script:Journal.Add([pscustomobject]@{ Kind = 'PowerVal'; Scheme = $scheme; Sub = $Sub; Setting = $Setting; Old = $old })
    Write-Log "  - $Label $old -> $Value"
}

function Disable-Svc([string]$Name) {
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    if (-not (Test-Path -LiteralPath $key)) { Write-Log "  - Service $Name not present, skipped"; return }
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    $running = [bool]($svc -and $svc.Status -eq 'Running')
    [void]$script:Journal.Add([pscustomobject]@{ Kind = 'SvcRun'; Name = $Name; WasRunning = $running })
    Set-Reg $key 'Start' 4
    if ($running) { Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue }
    Write-Log "  - Service $Name disabled"
}

function Get-SvcState([string]$Name) {
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $s) { return 'Not present' }
    $st = [int](Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" 'Start' 3)
    $map = @{ 0 = 'Boot'; 1 = 'System'; 2 = 'Auto'; 3 = 'Manual'; 4 = 'Disabled' }
    return ('{0} / {1}' -f $s.Status, $map[$st])
}

function Save-Journal {
    if ($script:Journal.Count -eq 0) { return $null }
    $file = Join-Path $script:BackupDir ('backup_{0:yyyyMMdd_HHmmss_fff}.json' -f (Get-Date))
    $data = foreach ($j in $script:Journal) {
        $o = $j.PSObject.Copy()
        if ($o.PSObject.Properties['Old'] -and $o.Old -is [byte[]]) { $o.Old = [int[]]$o.Old }
        $o
    }
    ConvertTo-Json -InputObject @($data) -Depth 5 | Set-Content -Path $file -Encoding UTF8
    $script:Journal.Clear()
    return $file
}

function Invoke-RestoreAll {
    $files = @(@($script:BackupDir, $script:LegacyBackupDir) | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-ChildItem -Path $_ -Filter 'backup_*.json' -ErrorAction SilentlyContinue } | Sort-Object Name -Descending)
    if ($files.Count -eq 0) { [void](Show-Msg 'No NightFrame backups found - nothing to restore.'); return }
    $r = Show-Msg ("Undo ALL changes made by NightFrame ({0} backup set(s))?`n`nSettings will return to what they were before tuning." -f $files.Count) 'YesNo' 'Question'
    if ($r -ne 'Yes') { return }
    $doneDir = Join-Path $script:BackupDir 'restored'
    New-Item -ItemType Directory -Path $doneDir -Force | Out-Null
    foreach ($f in $files) {
        Write-Log "RESTORE: $($f.Name)"
        Set-Status "Restoring $($f.Name)..."
        $items = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8)
        if ($items -isnot [array]) { $items = @($items) }
        [array]::Reverse($items)
        foreach ($it in $items) {
            try {
                switch ($it.Kind) {
                    'Reg' {
                        if ($it.Existed) {
                            $val = $it.Old
                            switch ($it.OldType) {
                                'Binary'      { $val = [byte[]]@($it.Old) }
                                'MultiString' { $val = [string[]]@($it.Old) }
                                'DWord'       { $val = [int]$it.Old }
                                'QWord'       { $val = [long]$it.Old }
                            }
                            if (-not (Test-Path -LiteralPath $it.Path)) { New-Item -Path $it.Path -Force | Out-Null }
                            New-ItemProperty -LiteralPath $it.Path -Name $it.Name -Value $val -PropertyType $it.OldType -Force -ErrorAction Stop | Out-Null
                        } else {
                            Remove-ItemProperty -LiteralPath $it.Path -Name $it.Name -ErrorAction SilentlyContinue
                        }
                    }
                    'Power' {
                        if ($it.Old) { powercfg -setactive $it.Old 2>&1 | Out-Null }
                        if ($it.New) { powercfg -delete $it.New 2>&1 | Out-Null }
                        Write-Log "  - Power plan restored"
                    }
                    'SvcRun' {
                        if ($it.WasRunning) { Start-Service -Name $it.Name -ErrorAction SilentlyContinue }
                    }
                    'PowerVal' {
                        powercfg -setacvalueindex $it.Scheme $it.Sub $it.Setting ([int]$it.Old) 2>&1 | Out-Null
                        $act = Get-Guid ((powercfg /getactivescheme 2>&1) | Out-String)
                        if ($act -eq $it.Scheme) { powercfg -setactive $act 2>&1 | Out-Null }
                        Write-Log "  - Power setting $($it.Setting) back to $($it.Old)"
                    }
                    'MMAgent' {
                        if ($it.Old) { try { Enable-MMAgent -MemoryCompression -ErrorAction Stop; Write-Log '  - Memory compression back ON (after restart)' } catch {} }
                    }
                    'Move' {
                        if ((Test-Path -LiteralPath $it.To) -and -not (Test-Path -LiteralPath $it.From)) {
                            Move-Item -LiteralPath $it.To -Destination $it.From -Force
                            Write-Log "  - Moved back $($it.From)"
                        }
                    }
                    'NewFile' {
                        if (Test-Path -LiteralPath $it.Path) { Remove-Item -LiteralPath $it.Path -Force -ErrorAction SilentlyContinue; Write-Log "  - Removed $($it.Path)" }
                    }
                    'NicAdv' {
                        try { Set-NetAdapterAdvancedProperty -Name $it.Adapter -RegistryKeyword $it.Keyword -RegistryValue $it.Old -ErrorAction Stop; Write-Log "  - $($it.Adapter) $($it.Keyword) back to $($it.Old)" } catch {}
                    }
                    'Bcd' {
                        bcdedit /set $it.Name $it.Old 2>&1 | Out-Null
                        Write-Log "  - bcdedit $($it.Name) back to $($it.Old)"
                    }
                    'MpExcl' {
                        try { Remove-MpPreference -ExclusionPath $it.Path -ErrorAction Stop; Write-Log "  - Defender exclusion removed: $($it.Path)" } catch {}
                    }
                    'File' {
                        if ($it.Backup -and (Test-Path -LiteralPath $it.Backup)) {
                            Copy-Item -LiteralPath $it.Backup -Destination $it.Path -Force
                            Write-Log "  - Restored $($it.Path)"
                        }
                    }
                }
            } catch { Write-Log ("  ! {0}" -f $_.Exception.Message) }
        }
        Move-Item -LiteralPath $f.FullName -Destination $doneDir -Force
    }
    Write-Log 'Restore finished.'
    Invoke-Scan
    $r = Show-Msg "Restore finished. Restart now so every setting is fully reverted?" 'YesNo' 'Question'
    if ($r -eq 'Yes') { Restart-Computer -Force }
}

# -------------------------------------------------------- detection ----
$script:SysProcs = @('System','Registry','smss','csrss','wininit','winlogon','services','lsass','svchost','dwm',
    'fontdrvhost','Memory Compression','MsMpEng','NisSrv','SecurityHealthService','SecurityHealthSystray','audiodg',
    'spoolsv','sihost','ctfmon','explorer','SearchIndexer','SearchHost','SearchApp','SearchUI','RuntimeBroker',
    'StartMenuExperienceHost','ShellExperienceHost','TextInputHost','taskhostw','conhost','dllhost','WmiPrvSE',
    'powershell','pwsh','Idle','LsaIso','SgrmBroker','WUDFHost','dasHost','smartscreen','SystemSettings',
    'ApplicationFrameHost','nvcontainer','NVDisplay.Container','atiesrxx','atieclxx','igfxEM','Secure System',
    'MoUsoCoreWorker','TiWorker','TrustedInstaller','cmd','Taskmgr','LockApp','YourPhone','PhoneExperienceHost',
    'GameBar','GameBarFTServer','gamingservices','gamingservicesnet','vmmem','vmcompute','MsMpEngCP')
$script:StreamRx   = '^(obs64|obs32|obs|Streamlabs OBS|Streamlabs Desktop|XSplit\..*|TwitchStudio|PRISMLiveStudio|vMix.*|NVIDIA Broadcast|nvbroadcast|Discord|StreamDeck|VTube Studio|VSeeFace|Voicemod.*)$'
$script:BrowserRx  = '^(chrome|msedge|firefox|opera|opera_gx|brave|vivaldi|iexplore|msedgewebview2)$'
$script:BgRx       = '^(OneDrive|Dropbox|GoogleDriveFS|Teams|ms-teams|Zoom|Slack|Spotify|Skype|AdobeIPCBroker|CCXProcess|Creative Cloud|EpicGamesLauncher|EpicWebHelper|steam|steamwebhelper|steamservice|Battle\.net|Agent|RiotClientServices|RiotClientUx|RiotClientUxRender|EADesktop|EABackgroundService|Origin|UbisoftConnect|upc|GalaxyClient|iCUE|LGHUB|lghub_agent|ArmouryCrate.*|SynapseService|RazerCentral.*|MSIAfterburner|RTSS|wallpaper32|wallpaper64|webwallpaper32|LINE|Telegram|WhatsApp|Messenger)$'
$script:FpsRx    = '^(VALORANT-Win64-Shipping|cs2|csgo|r5apex|r5apex_dx12|FortniteClient-Win64-Shipping|TslGame|RainbowSix|RainbowSix_Vulkan|Overwatch|cod|ModernWarfare|BlackOps.*|bf2042|bf6|DeltaForceClient-Win64-Shipping|Marvel-Win64-Shipping|Discovery|EscapeFromTarkov|HuntGame|Splitgate.*|XDefiant|Paladins|Warzone.*|PUBG.*|crossfire|PointBlank|Blackshot)$'
$script:FiveMRx  = '^(FiveM_(b\d+_)?GTAProcess|RedM_(b\d+_)?(GTA|RDR)Process|GTA5|GTA5_Enhanced|PlayGTAV|ragemp_v|altv-client)$'
$script:RacingRx = '^(acs|AssettoCorsa.*|AC2-Win64-Shipping|ACC|ForzaHorizon5|ForzaHorizon4|forza_gaming.*|ForzaMotorsport|F1_2\d|F1_\d\d|iRacingSim64DX11|BeamNG.*|NFSUnbound|NFSHeat|dirtrally2|WRC|rFactor2|AMS2AVX|AMS2|LMU|Le Mans Ultimate|TheCrewMotorfest|RaceRoom.*|TrackMania|Trackmania|CarX.*)$'
$script:GameNameRx = '^(GTA5|GTA5_Enhanced|PlayGTAV|League of Legends|dota2|RobloxPlayerBeta|Minecraft\.Windows|eldenring|RocketLeague|destiny2|GenshinImpact|YuanShen|StarRail|ZenlessZoneZero|FC2\d|eFootball|RDR2|Cyberpunk2077|witcher3|DeadByDaylight-Win64-Shipping|PathOfExile.*|Warframe\.x64|MonsterHunter.*|Palworld-Win64-Shipping|ROBLOX)$'
$script:GamePathRx = '\\steamapps\\common\\|\\Epic Games\\|\\Riot Games\\|\\Battle\.net\\|\\Blizzard|\\Ubisoft Game Launcher\\games\\|\\EA Games\\|\\Origin Games\\|\\GOG Galaxy\\Games\\|\\XboxGames\\|\\Garena\\|\\Games\\'
$script:NotGameRx  = 'Launcher|CrashHandler|CrashReport|AntiCheat|EasyAntiCheat|BEService|BattlEye|Updater|webhelper|steamservice|^vgc$|^vgtray$|RiotClient|Helper|Installer|Setup|Redist|vc_redist|dxsetup|Overlay'

function Get-ProcCategory([string]$Name, [string]$Path, [double]$Gpu) {
    if ($script:SysProcs -contains $Name) { return 'System' }
    if ($Name -match $script:StreamRx)    { return 'Streaming' }
    if ($Name -match $script:BrowserRx)   { return 'Browser' }
    if ($Name -match $script:BgRx)        { return 'Background' }
    if ($Name -notmatch $script:NotGameRx) {
        if ($Name -match $script:GameNameRx -or $Name -match $script:FpsRx -or $Name -match $script:FiveMRx -or $Name -match $script:RacingRx) { return 'Game' }
        if ($Path -and $Path -match $script:GamePathRx)      { return 'Game' }
        if ($Gpu -ge 15)                                     { return 'Game?' }
    }
    return 'App'
}

function Get-GpuByPid {
    $g = @{}
    try {
        Get-CimInstance -ClassName Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -ErrorAction Stop |
            Where-Object { $_.Name -like '*engtype_3D*' } | ForEach-Object {
                if ($_.Name -match '^pid_(\d+)_') {
                    $id = [int]$Matches[1]
                    $g[$id] = [double]$g[$id] + [double]$_.UtilizationPercentage
                }
            }
    } catch {}
    return $g
}

function Get-GpuTotal {
    $g = Get-GpuByPid
    $sum = 0.0
    foreach ($v in $g.Values) { $sum += [double]$v }
    return [math]::Min(100, [math]::Round($sum))
}

function Get-ProcessScan {
    $cores = [Environment]::ProcessorCount
    $null = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction SilentlyContinue
    $null = Get-GpuByPid
    Start-Sleep -Milliseconds 800
    $gpu   = Get-GpuByPid
    $perf  = @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction SilentlyContinue)
    $procs = @{}
    foreach ($p in Get-Process) { $procs[$p.Id] = $p }
    $list = foreach ($pp in $perf) {
        $id = [int]$pp.IDProcess
        if ($id -le 4) { continue }
        $p = $procs[$id]
        if (-not $p) { continue }
        $path = $null; try { $path = $p.Path } catch {}
        $g    = [math]::Round([double]$gpu[$id], 1)
        $cat  = Get-ProcCategory $p.ProcessName $path $g
        if ($cat -eq 'System') { continue }
        $ram = [math]::Round([double]$pp.WorkingSetPrivate / 1MB)
        $cpu = [math]::Round([double]$pp.PercentProcessorTime / $cores, 1)
        if ($cat -eq 'App' -and $ram -lt 40 -and $cpu -lt 0.5 -and $g -lt 1) { continue }
        $prio = ''; try { $prio = [string]$p.PriorityClass } catch {}
        [pscustomobject]@{ Name = $p.ProcessName; Id = $id; Category = $cat; CPU = $cpu; GPU = $g; RAM = $ram; Priority = $prio; Path = $path }
    }
    $order = @{ 'Game' = 0; 'Game?' = 1; 'Streaming' = 2; 'Browser' = 3; 'Background' = 4; 'App' = 5 }
    return @($list | Sort-Object @{ e = { $order[$_.Category] } }, @{ e = { $_.CPU + $_.GPU + ($_.RAM / 500) }; Descending = $true })
}

function Get-SystemSnapshot {
    $s   = [ordered]@{}
    $os  = Get-CimInstance Win32_OperatingSystem
    $cs  = Get-CimInstance Win32_ComputerSystem
    $cpus = @(Get-CimInstance Win32_Processor)
    $cv  = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

    $s.OSName  = $os.Caption
    $s.Build   = [int]$os.BuildNumber
    $s.UBR     = Get-RegValue $cv 'UBR' 0
    $s.Release = Get-RegValue $cv 'DisplayVersion' (Get-RegValue $cv 'ReleaseId' '')
    $s.IsWin10 = ($s.Build -lt 22000)
    $s.Uptime  = (Get-Date) - $os.LastBootUpTime

    $s.CPU      = ($cpus[0].Name -replace '\s+', ' ').Trim()
    $s.Cores    = ($cpus | Measure-Object NumberOfCores -Sum).Sum
    $s.Threads  = ($cpus | Measure-Object NumberOfLogicalProcessors -Sum).Sum
    $s.CpuMHz   = $cpus[0].MaxClockSpeed
    $s.CpuLoad  = [math]::Round(($cpus | Measure-Object LoadPercentage -Average).Average)

    $mods = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue)
    $s.RamGB = [math]::Round((($mods | Measure-Object Capacity -Sum).Sum) / 1GB)
    if (-not $s.RamGB) { $s.RamGB = [math]::Round($cs.TotalPhysicalMemory / 1GB) }
    $s.RamModules = $mods.Count
    $s.RamSpeed = ($mods | ForEach-Object { if ($_.ConfiguredClockSpeed) { $_.ConfiguredClockSpeed } else { $_.Speed } } | Measure-Object -Maximum).Maximum
    $typeMap = @{ 20 = 'DDR'; 21 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 34 = 'DDR5'; 35 = 'LPDDR5' }
    $s.RamType = if ($mods.Count) { $typeMap[[int]$mods[0].SMBIOSMemoryType] } else { $null }
    $s.RamUsedPct = [math]::Round((1 - $os.FreePhysicalMemory / $os.TotalVisibleMemorySize) * 100)
    $s.PagefileAuto = [bool]$cs.AutomaticManagedPagefile
    $s.PagefileMB = (@(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue) | Measure-Object AllocatedBaseSize -Sum).Sum

    # VRAM from the display class key (WMI AdapterRAM caps at 4 GB)
    $vram = @{}
    Get-ChildItem 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue
        if ($p -and $p.DriverDesc) {
            $m = $p.'HardwareInformation.qwMemorySize'
            if ($null -eq $m) { $m = $p.'HardwareInformation.MemorySize' }
            if ($m -is [byte[]]) { if ($m.Length -ge 8) { $m = [BitConverter]::ToUInt64($m, 0) } else { $m = [BitConverter]::ToUInt32($m, 0) } }
            if ($m) { $vram[[string]$p.DriverDesc] = [math]::Round([double]$m / 1GB, 1) }
        }
    }
    $s.GPUs = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Basic Display|Remote|Virtual|Parsec|Meta|Mirage|DisplayLink|Citrix|Hyper-V' } | ForEach-Object {
        $n = [string]$_.Name
        $vendor = if ($n -match 'NVIDIA|GeForce|Quadro|RTX|GTX') { 'NVIDIA' } elseif ($n -match 'AMD|Radeon') { 'AMD' } elseif ($n -match 'Intel') { 'Intel' } else { 'Other' }
        $vr = if ($vram.ContainsKey($n)) { $vram[$n] } elseif ($_.AdapterRAM) { [math]::Round([double]$_.AdapterRAM / 1GB, 1) } else { 0 }
        [pscustomobject]@{
            Name = $n; Vendor = $vendor; VRAM = $vr; Driver = $_.DriverVersion; DriverDate = $_.DriverDate
            Res = ('{0}x{1}' -f $_.CurrentHorizontalResolution, $_.CurrentVerticalResolution)
            Hz = [int]$_.CurrentRefreshRate; MaxHz = [int]$_.MaxRefreshRate
        }
    })
    $s.MainGPU = $s.GPUs | Where-Object { $_.Vendor -in 'NVIDIA', 'AMD' } | Select-Object -First 1
    if (-not $s.MainGPU) { $s.MainGPU = $s.GPUs | Select-Object -First 1 }

    $bat = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
    $s.IsLaptop  = [bool]$bat.Count
    $s.OnBattery = [bool]($bat | Where-Object { $_.BatteryStatus -eq 1 })
    $dGpu = @($s.GPUs | Where-Object { $_.Vendor -eq 'NVIDIA' -or ($_.Vendor -eq 'AMD' -and $_.Name -match 'RX|Pro|FirePro|R9|R7') -or ($_.Vendor -eq 'Intel' -and $_.Name -match 'Arc') })
    $iGpu = @($s.GPUs | Where-Object { ($_.Vendor -eq 'Intel' -and $_.Name -notmatch 'Arc') -or ($_.Vendor -eq 'AMD' -and $_.Name -notmatch 'RX|Pro|FirePro|R9|R7') })
    $s.HybridGfx = ($dGpu.Count -ge 1 -and $iGpu.Count -ge 1)
    $s.VBS = $false
    try {
        $dg = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop
        $s.VBS = ($dg.VirtualizationBasedSecurityStatus -eq 2)
    } catch {}

    $ld = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $env:SystemDrive)
    $s.FreeGB  = [math]::Round($ld.FreeSpace / 1GB, 1)
    $s.TotalGB = [math]::Round($ld.Size / 1GB)
    $s.FreePct = [math]::Round($ld.FreeSpace / $ld.Size * 100)
    $s.SysDiskType = 'Unknown'; $s.SysSSD = $null
    try {
        $dn = (Get-Partition -DriveLetter $env:SystemDrive.Substring(0, 1) -ErrorAction Stop).DiskNumber
        $pd = Get-PhysicalDisk -ErrorAction Stop | Where-Object { [string]$_.DeviceId -eq [string]$dn } | Select-Object -First 1
        if ($pd) {
            $s.SysSSD = ([string]$pd.MediaType -eq 'SSD' -or [string]$pd.BusType -eq 'NVMe')
            $s.SysDiskType = if ([string]$pd.BusType -eq 'NVMe') { 'NVMe SSD' } elseif ($s.SysSSD) { 'SATA SSD' } elseif ([string]$pd.MediaType -eq 'HDD') { 'HDD' } else { [string]$pd.MediaType }
        }
    } catch {}

    $ap = (powercfg /getactivescheme 2>&1) | Out-String
    $s.PowerGuid = Get-Guid $ap
    $s.PowerName = if ($ap -match '\((.+)\)') { $Matches[1] } else { $s.PowerGuid }
    $s.StartupCount = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue).Count

    # PC class: scales every recommendation (entry / mid-range / high-end)
    $score = 0
    if ($s.Threads -ge 16) { $score += 3 } elseif ($s.Threads -ge 8) { $score += 2 } elseif ($s.Threads -ge 6) { $score += 1 }
    if ($s.RamGB -ge 32) { $score += 3 } elseif ($s.RamGB -ge 16) { $score += 2 } elseif ($s.RamGB -ge 12) { $score += 1 }
    $vr = if ($s.MainGPU) { [double]$s.MainGPU.VRAM } else { 0 }
    if ($vr -ge 10) { $score += 3 } elseif ($vr -ge 6) { $score += 2 } elseif ($vr -ge 4) { $score += 1 }
    if ($s.SysSSD) { $score += 1 }
    $s.TierScore = $score
    $s.Tier = if ($score -ge 9) { 'High-end' } elseif ($score -ge 5) { 'Mid-range' } else { 'Entry' }
    return [pscustomobject]$s
}


function Get-UsbInputKeys {
    $out = @()
    foreach ($dev in Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Enum\USB' -ErrorAction SilentlyContinue) {
        foreach ($inst in Get-ChildItem -LiteralPath $dev.PSPath -ErrorAction SilentlyContinue) {
            $svc = (Get-ItemProperty -LiteralPath $inst.PSPath -Name Service -ErrorAction SilentlyContinue).Service
            if ($svc -in 'HidUsb', 'usbccgp') {
                $out += ('HKLM:\SYSTEM\CurrentControlSet\Enum\USB\{0}\{1}\Device Parameters' -f $dev.PSChildName, $inst.PSChildName)
            }
        }
    }
    return $out
}

# ------------------------------------------------------------ combat ----
# Network adapter latency settings. Standard NDIS keywords (*InterruptModeration, *EEE) plus the vendor ones
# Realtek / Intel use for power saving. Only keywords the adapter actually has are touched.
$script:NicTargets = [ordered]@{
    '*InterruptModeration' = '0'   # deliver packets at once instead of batching them
    '*EEE'                 = '0'   # Energy Efficient Ethernet: link naps between packets
    'EEELinkAdvertisement' = '0'   # Intel EEE
    'GreenEthernet'        = '0'   # Realtek
    'PowerSavingMode'      = '0'   # Realtek
    'ULPMode'              = '0'   # Intel Ultra Low Power
}

function Get-WiredAdapters {
    try { return @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' -and $_.PhysicalMediaType -eq '802.3' }) } catch { return @() }
}
function Get-WifiUp {
    try { return [bool](Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' -and $_.PhysicalMediaType -match '802\.11' }) } catch { return $false }
}
function Get-NicPending {
    $todo = @()
    foreach ($a in Get-WiredAdapters) {
        foreach ($k in $script:NicTargets.Keys) {
            $p = Get-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword $k -ErrorAction SilentlyContinue
            if (-not $p) { continue }
            $cur = [string](@($p.RegistryValue) -join ',')
            $todo += [pscustomobject]@{ Adapter = $a.Name; Keyword = $k; Display = $p.DisplayName; Old = $cur; New = $script:NicTargets[$k]; Done = ($cur -eq $script:NicTargets[$k]) }
        }
        # Fixes for common "network tweak" mistakes: jumbo frames on an internet link, a fake MAC, tiny receive buffers
        $jp = Get-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword '*JumboPacket' -ErrorAction SilentlyContinue
        if ($jp) { $cur = [string](@($jp.RegistryValue) -join ','); $todo += [pscustomobject]@{ Adapter = $a.Name; Keyword = '*JumboPacket'; Display = $jp.DisplayName; Old = $cur; New = '1514'; Done = ([int]('0' + ($cur -replace '\D', '')) -le 1514) } }
        $rb = Get-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword '*ReceiveBuffers' -ErrorAction SilentlyContinue
        if ($rb) { $cur = [string](@($rb.RegistryValue) -join ','); $todo += [pscustomobject]@{ Adapter = $a.Name; Keyword = '*ReceiveBuffers'; Display = $rb.DisplayName; Old = $cur; New = '512'; Done = ([int]('0' + ($cur -replace '\D', '')) -ge 256) } }
        $na = Get-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword 'NetworkAddress' -ErrorAction SilentlyContinue
        if ($na) { $cur = [string](@($na.RegistryValue) -join ''); $todo += [pscustomobject]@{ Adapter = $a.Name; Keyword = 'NetworkAddress'; Display = $na.DisplayName; Old = $cur; New = ''; Done = (-not $cur -or $cur -match '^[0-9A-Fa-f]{12}$') } }
    }
    return $todo
}

function Get-BcdValue([string]$Name) {
    try {
        $o = (bcdedit /enum '{current}' 2>&1) | Out-String
        $m = [regex]::Match($o, '(?mi)^\s*' + [regex]::Escape($Name) + '\s+(\S+)')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch {}
    return $null
}

# Fast ping test: many short pings, reports average, jitter and loss
function Test-NetQuality([string]$Target, [int]$Count = 25) {
    $ping = New-Object System.Net.NetworkInformation.Ping
    $rt = @(); $lost = 0
    for ($i = 0; $i -lt $Count; $i++) {
        try {
            $r = $ping.Send($Target, 1000)
            if ($r.Status -eq 'Success') { $rt += [int]$r.RoundtripTime } else { $lost++ }
        } catch { $lost++ }
        Start-Sleep -Milliseconds 60
        [Windows.Forms.Application]::DoEvents()
    }
    $avg = if ($rt.Count) { [math]::Round(($rt | Measure-Object -Average).Average, 1) } else { $null }
    $jit = 0.0
    if ($rt.Count -ge 2) { $d = 0.0; for ($i = 1; $i -lt $rt.Count; $i++) { $d += [math]::Abs($rt[$i] - $rt[$i - 1]) }; $jit = [math]::Round($d / ($rt.Count - 1), 1) }
    $mx = if ($rt.Count) { ($rt | Measure-Object -Maximum).Maximum } else { $null }
    return [pscustomobject]@{ Target = $Target; Avg = $avg; Jitter = $jit; Max = $mx; Loss = [math]::Round($lost * 100.0 / $Count) }
}

function Get-NetReport {
    $L = New-Object System.Collections.Generic.List[string]
    $wired = @(Get-WiredAdapters); $wifi = Get-WifiUp
    $L.Add('=== CONNECTION ===')
    if ($wired.Count) { $L.Add('[OK] Wired: ' + (($wired | ForEach-Object { '{0} ({1})' -f $_.Name, $_.LinkSpeed }) -join ', ')) }
    elseif ($wifi) { $L.Add('[!] Wi-Fi only - a LAN cable is the single biggest fix for ping spikes in fights') }
    else { $L.Add('[i] No active adapter found') }
    $gw = $null
    try { $gw = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop | Sort-Object RouteMetric | Select-Object -First 1).NextHop } catch {}
    $res = @()
    if ($gw -and $gw -ne '0.0.0.0') { $res += Test-NetQuality $gw }
    $res += Test-NetQuality '1.1.1.1'
    $L.Add('')
    $L.Add('=== PING TEST (25 pings each) ===')
    foreach ($r in $res) {
        $name = if ($r.Target -eq $gw) { "Router  $($r.Target)" } else { "Internet $($r.Target)" }
        if ($null -eq $r.Avg) { $L.Add("[!] $name : no reply"); continue }
        $tag = if ($r.Loss -gt 0 -or $r.Jitter -ge 10) { '[!]' } elseif ($r.Jitter -ge 4) { '[i]' } else { '[OK]' }
        $L.Add(('{0} {1} : avg {2} ms, jitter {3} ms, worst {4} ms, loss {5}%' -f $tag, $name, $r.Avg, $r.Jitter, $r.Max, $r.Loss))
    }
    $rtr = $res | Where-Object { $_.Target -eq $gw } | Select-Object -First 1
    if ($rtr -and ($rtr.Jitter -ge 3 -or $rtr.Loss -gt 0)) { $L.Add('[!] Jitter already inside your home network (PC -> router): use a cable, check the router / Wi-Fi.') }
    $L.Add('[i] Jitter = how much the ping jumps. In fights, a steady 40 ms beats a jumpy 20 ms. FiveM server ping: F8 > cl_drawperf true')
    return [pscustomobject]@{ Text = ($L -join "`r`n"); Results = $res; Wired = [bool]$wired.Count; Wifi = $wifi }
}

# Combat readiness: every PC-side factor that decides who wins a fight, checked and scored
function Get-CombatReport {
    $S = $script:Snap
    $L = New-Object System.Collections.Generic.List[string]
    $pass = 0; $total = 0
    function Item([bool]$Ok, [string]$Good, [string]$Bad) { $script:cTotal++; if ($Ok) { $script:cPass++; $L.Add('[OK] ' + $Good) } else { $L.Add('[!] ' + $Bad) } }
    $script:cPass = 0; $script:cTotal = 0
    $L.Add('=== NIGHTFRAME COMBAT CHECK ===')
    $L.Add('[i] Damage, health and crits are decided by the server - no legit tool changes them (one that does is a cheat = ban).')
    $L.Add('[i] What wins fights from your PC: SEE first (FPS + clear picture), REACT first (input lag), HITS REGISTER (steady ping).')

    $L.Add(''); $L.Add('=== SEE FIRST ===')
    $g = if ($S) { $S.MainGPU } else { $null }
    if ($g -and $g.Hz) { Item ($g.Hz -ge 120 -or $g.Hz -ge $g.MaxHz) ("Display runs at $($g.Hz) Hz") ("Display at $($g.Hz) Hz but supports $($g.MaxHz) Hz - Display settings > Advanced display") }
    if ($g -and $g.DriverDate) { $age = ((Get-Date) - $g.DriverDate).Days; Item ($age -le 180) "GPU driver is $age days old" "GPU driver is $age days old - update it" }
    if (Test-Path -LiteralPath $script:FiveMSettings) {
        $x = [IO.File]::ReadAllText($script:FiveMSettings)
        $gq = Get-XmlValue $x 'GrassQuality'; $mb = Get-XmlValue $x 'MotionBlurStrength'; $dof = Get-XmlValue $x 'DoF'; $pf = Get-XmlValue $x 'PostFX'; $vs = Get-XmlValue $x 'VSync'
        if ($null -ne $gq) { Item ($gq -eq '0') 'FiveM grass at Normal (players cannot hide in it)' "FiveM grass quality $gq - set Normal so grass stops hiding players" }
        if ($null -ne $mb) { Item ([double]$mb -eq 0) 'Motion blur off' 'Motion blur on - turn it off (blurs targets while turning)' }
        if ($null -ne $dof) { Item ($dof -eq 'false') 'Depth of field off' 'Depth of field on - turn it off (blurs distant players)' }
        if ($null -ne $pf) { Item ([int]$pf -le 1) "Post FX $pf (less bloom / haze)" "Post FX $pf - Normal/High removes bloom and haze around targets" }
        if ($null -ne $vs) { Item ($vs -eq '0') 'V-Sync off' 'V-Sync on - adds input lag, turn it off and cap FPS instead' }
    }

    $L.Add(''); $L.Add('=== REACT FIRST ===')
    $pp = (powercfg /getactivescheme 2>&1) | Out-String
    Item ($pp -match 'NightFrame|GameTuner|Ultimate|High performance') 'High-performance power plan active' 'Balanced power plan - apply the NightFrame power plan (Tweaks)'
    Item ((Get-RegValue 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 1) -eq 0) 'Game Bar background recording off' 'Game Bar background recording on - costs frames'
    Item ((Get-RegValue 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '1') -eq '0') 'Mouse acceleration off (same flick = same distance)' 'Mouse acceleration on - aim changes with flick speed'
    $uk = @(Get-UsbInputKeys); $uo = @($uk | Where-Object { (Get-RegValue $_ 'EnhancedPowerManagementEnabled' 1) -eq 0 }).Count
    if ($uk.Count) { Item ($uo -eq $uk.Count) "USB power saving off on all $($uk.Count) input devices" "USB power saving still on for $($uk.Count - $uo) of $($uk.Count) input devices" }
    $hp = Get-BcdValue 'useplatformclock'
    Item (-not ($hp -match '^(?i)yes|on|true$')) 'HPET not forced (normal Windows timer)' 'HPET forced in boot settings - adds latency (Tweaks: HPET fix)'
    $gp = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $script:FiveMGameRx } | Select-Object -First 1)
    if ($gp.Count) { $pc = ''; try { $pc = [string]$gp[0].PriorityClass } catch {}; Item ($pc -in 'High', 'AboveNormal') "FiveM priority $pc" "FiveM priority $pc - press Auto-boost detected" }
    $ovRx = '^(Medal|MedalEncoder|Overwolf|DisplayFusion|RTSS|MSIAfterburner|GameOverlayUI)$'
    $ovRun = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $ovRx } | Select-Object -ExpandProperty ProcessName -Unique)
    Item (-not $ovRun.Count) 'No hooking overlay apps running' ('Overlay apps running: ' + ($ovRun -join ', ') + ' - each adds frame time')

    $L.Add(''); $L.Add('=== HITS REGISTER (network) ===')
    $nr = Get-NetReport
    Item $nr.Wired 'Wired LAN connection' 'Not on LAN cable - Wi-Fi spikes make hits not register'
    $nic = @(Get-NicPending)
    if ($nic.Count) { $nd = @($nic | Where-Object { $_.Done }).Count; Item ($nd -eq $nic.Count) 'LAN adapter low-latency settings applied' "LAN adapter: $($nic.Count - $nd) power-saving / batching settings still on (Tweaks: Network adapter)" }
    $nag = $false
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces' -ErrorAction SilentlyContinue | ForEach-Object { if ((Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue).TcpAckFrequency -eq 1) { $nag = $true } }
    Item $nag 'Nagle off (small game packets sent at once)' 'Nagle on - small packets wait to be bundled'
    $inet = $nr.Results | Where-Object { $_.Target -eq '1.1.1.1' } | Select-Object -First 1
    if ($inet -and $null -ne $inet.Avg) { Item ($inet.Loss -eq 0 -and $inet.Jitter -lt 5) ("Internet: jitter $($inet.Jitter) ms, loss $($inet.Loss)%") ("Internet: jitter $($inet.Jitter) ms, loss $($inet.Loss)% - unstable, hits may not register") }

    $score = if ($script:cTotal) { [math]::Round($script:cPass * 100.0 / $script:cTotal) } else { 0 }
    $rank = if ($score -ge 90) { 'S' } elseif ($score -ge 75) { 'A' } elseif ($score -ge 60) { 'B' } else { 'C' }
    $head = ('=== COMBAT READY: {0}%  (rank {1})  -  {2} of {3} checks passed ===' -f $score, $rank, $script:cPass, $script:cTotal)
    $L.Insert(1, $head)
    $L.Add(''); $L.Add('=== MELEE / BAT SERVERS (ตีไม้) ===')
    $L.Add('[i] FiveM docs: a hit is detected by the ATTACKER''s game and sent to the server (weaponDamageEvent).')
    $L.Add('[i] So YOUR swing lands if it connects on YOUR screen and reaches the server in time. Crit chance and damage = server scripts.')
    if ($inet -and $null -ne $inet.Avg) {
        $ok = ($inet.Loss -eq 0 -and $inet.Jitter -lt 5)
        $L.Add($(if ($ok) { "[OK] Network steady enough for melee (jitter $($inet.Jitter) ms, loss $($inet.Loss)%)" } else { "[!] Jitter $($inet.Jitter) ms / loss $($inet.Loss)% - swings that land on your screen can arrive late or not at all" }))
    }
    $L.Add('[TIP] Melee is close range: the target on your screen is (your ping + their ping) old. Low, STEADY ping = you hit where they really are.')
    $L.Add('[TIP] Flat frame time beats peak FPS: cap FPS where it never drops in a crowd (F8: cl_drawperf true and watch it in a fight).')
    $L.Add('[TIP] Hold Aim while fighting to lock on to the target - swings track the locked player (GTA melee lock-on).')
    $L.Add('[TIP] Fight where fewer players stand: crowds drop FPS and add network load right when you swing.')
    $L.Add(''); $L.Add('=== YOUR SKILL SIDE (free wins) ===')
    $L.Add('[TIP] Crosshair at head height while moving; pre-aim corners - saves the time of a flick')
    $L.Add('[TIP] Headphones + FiveM Audio Output = Headphones: you hear where they are before you see them')
    $L.Add('[TIP] AMD: Radeon Image Sharpening ~80% in Adrenalin makes far players clearer at almost no FPS cost')
    $L.Add('[TIP] FPS cap a little below refresh (237 on 240 Hz with FreeSync) keeps frame time flat in fights')
    $L.Add(''); $L.Add($nr.Text)
    return ($L -join "`r`n")
}

# ------------------------------------------------------- cpu & ram ----
function Get-MemCounters {
    $m = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction SilentlyContinue
    if (-not $m) { return $null }
    $sb = [double]$m.StandbyCacheCoreBytes + [double]$m.StandbyCacheNormalPriorityBytes + [double]$m.StandbyCacheReserveBytes
    return [pscustomobject]@{
        AvailMB = [int]$m.AvailableMBytes; FreeMB = [int]([double]$m.FreeAndZeroPageListBytes / 1MB); StandbyMB = [int]($sb / 1MB)
        ModifiedMB = [int]([double]$m.ModifiedPageListBytes / 1MB)
        CommitGB = [math]::Round([double]$m.CommittedBytes / 1GB, 1); CommitLimitGB = [math]::Round([double]$m.CommitLimit / 1GB, 1)
    }
}

# Empties the standby cache (files Windows keeps "just in case"). Game memory is not touched.
function Invoke-RamClean([string]$Why = 'manual') {
    $a = Get-MemCounters
    $rc = -1
    try { $rc = [NightFrameNative.Mem]::Purge(4) } catch {}
    Start-Sleep -Milliseconds 300
    $b = Get-MemCounters
    if ($rc -ne 0) { Write-Log ('! RAM clean failed (status 0x{0:X}) - run NightFrame as administrator' -f $rc); return $null }
    $freed = if ($a -and $b) { [math]::Max(0, $b.FreeMB - $a.FreeMB) } else { 0 }
    Write-Log ('RAM clean ({0}): standby {1} -> {2} MB, free {3} -> {4} MB' -f $Why, $a.StandbyMB, $b.StandbyMB, $a.FreeMB, $b.FreeMB)
    $script:LastRamClean = Get-Date
    return [pscustomobject]@{ Freed = $freed; Before = $a; After = $b }
}

function Get-MicrocodeRev {
    try {
        $b = Get-RegValue 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' 'Update Revision' $null
        if ($b -is [byte[]] -and $b.Length -ge 8) { $r = [BitConverter]::ToUInt32($b, 4); if (-not $r) { $r = [BitConverter]::ToUInt32($b, 0) }; return [int64]$r }
    } catch {}
    return $null
}

function Get-CpuRamReport {
    $S = $script:Snap
    if (-not $S) { $S = Get-SystemSnapshot; $script:Snap = $S }
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add('NightFrame CPU & RAM check  -  ' + (Get-Date -Format 'yyyy-MM-dd HH:mm'))
    $L.Add('')
    $L.Add('=== CPU ===')
    $L.Add(('[i] {0}  -  {1} cores / {2} threads' -f $S.CPU, $S.Cores, $S.Threads))
    $mask = Get-PCoreMask
    if ($mask) { $L.Add(('[i] {0} (mask 0x{1:X} = {2} threads)' -f $script:CoreMaskLabel, $mask, [Convert]::ToString($mask, 2).Replace('0', '').Length)) }
    try {
        $pi = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop
        $eff = [math]::Round([double]$pi.ProcessorFrequency * [double]$pi.PercentProcessorPerformance / 100)
        $L.Add(('[i] Running now at about {0} MHz ({1}% of the {2} MHz base clock)' -f $eff, $pi.PercentProcessorPerformance, $pi.ProcessorFrequency))
    } catch {}
    $boost = Get-PowerAC $script:Pwr.BoostMode; $epp = Get-PowerAC $script:Pwr.EPP; $minS = Get-PowerAC $script:Pwr.MinState
    $idle = Get-PowerAC $script:Pwr.IdleOff; $park = Get-PowerAC '0cc5b647-c1df-4637-891a-dec35c318583'
    $L.Add(('[i] Power plan: {0}' -f $S.PowerName))
    if ($null -ne $boost) { $L.Add($(if ($boost -eq 2) { '[OK] Boost mode Aggressive' } else { "[!] Boost mode $boost (2 = Aggressive is best for games) - Tweaks: CPU full boost" })) }
    if ($null -ne $epp)   { $L.Add($(if ($epp -eq 0) { '[OK] Energy performance preference 0 (clocks go to max at once)' } else { "[!] Energy performance preference $epp (0 = fastest ramp-up) - Tweaks: CPU full boost" })) }
    if ($null -ne $minS)  { $L.Add($(if ($minS -eq 100) { '[OK] Minimum processor state 100%' } else { "[i] Minimum processor state $minS% - the NightFrame power plan sets 100%" })) }
    if ($null -ne $park)  { $L.Add($(if ($park -eq 100) { '[OK] Core parking off (all cores always ready)' } else { "[i] Core parking allowed ($park% min cores) - the NightFrame power plan turns it off" })) }
    if ($idle -eq 1) { $L.Add('[!] CPU idle states are DISABLED in the power plan: hotter CPU, less boost headroom (i9 / Ryzen boost LOWER when hot). Check old tweaks can fix it') }
    $wp = [int](Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 2)
    $L.Add($(if ($wp -eq 0x26) { '[OK] Foreground boost 0x26 (the game window gets longer CPU time slices)' } else { ('[i] Win32PrioritySeparation 0x{0:X} - Tweaks: Boost the foreground app sets 0x26' -f $wp) }))
    if ($S.CPU -match 'i[579]-1[34]\d{3}') {
        $mc = Get-MicrocodeRev
        if ($mc) {
            if ($mc -lt 0x12B) { $L.Add(('[!] Intel 13th/14th gen microcode 0x{0:X}: older than 0x12B. Update the BIOS - newer microcode fixes the voltage bug that makes these CPUs unstable (random FiveM crashes / "out of video memory")' -f $mc)) }
            else { $L.Add(('[OK] Intel microcode 0x{0:X} (has the 13th/14th gen voltage fix)' -f $mc)) }
        } else { $L.Add('[TIP] Intel 13th/14th gen: keep the BIOS up to date (microcode 0x12B or newer fixes the voltage bug behind random crashes)') }
        $L.Add('[TIP] Intel 13th/14th gen BIOS: use the Intel Default / Performance power profile, not unlimited "MCE" - same FPS in FiveM, much cooler and stable')
    }
    if ($S.VBS) { $L.Add('[i] Memory Integrity / VBS is ON (Windows security). It costs a few % FPS in some games; NightFrame leaves security settings alone') }
    $fx = @(Get-FiveMGameProcs)
    foreach ($p in $fx) {
        $aff = 0; $pr = '?'
        try { $aff = [int64]$p.ProcessorAffinity; $pr = [string]$p.PriorityClass } catch {}
        $t = ('[i] {0}: priority {1}, CPU mask 0x{2:X}' -f $p.ProcessName, $pr, $aff)
        if ($mask -and $aff -ne $mask) { $t += ' - not pinned yet: Running processes > Auto-boost detected' }
        $L.Add($t)
    }
    $L.Add('')

    $L.Add('=== RAM ===')
    $mods = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue)
    $L.Add(('[i] {0} GB {1} in {2} stick(s)' -f $S.RamGB, $S.RamType, $mods.Count))
    foreach ($m in $mods) {
        $L.Add(('    {0,-14} {1,3} GB  {2} MT/s (rated {3})  {4} {5}' -f $m.DeviceLocator, [math]::Round([double]$m.Capacity / 1GB), $m.ConfiguredClockSpeed, $m.Speed, ([string]$m.Manufacturer).Trim(), ([string]$m.PartNumber).Trim()))
    }
    if ($mods.Count -eq 1) { $L.Add('[!] Only ONE RAM stick = single channel: about half the memory bandwidth. FiveM 1% lows suffer a lot - use 2 sticks') }
    elseif ($mods.Count -eq 3) { $L.Add('[!] 3 sticks: part of the RAM runs in single channel. Use 2 or 4 identical sticks') }
    $cfg = [int]($mods | Measure-Object ConfiguredClockSpeed -Minimum).Minimum
    $rated = 0
    foreach ($m in $mods) {
        foreach ($x in [regex]::Matches([string]$m.PartNumber, '(?<!\d)(\d{4})(?!\d)')) { $v = [int]$x.Value; if ($v -ge 2400 -and $v -le 9000 -and $v -gt $rated) { $rated = $v } }
        if ([int]$m.Speed -gt $rated) { $rated = [int]$m.Speed }
    }
    $jedec = @(2133, 2400, 2666, 2933, 3200, 4000, 4400, 4800, 5200, 5600)
    if ($cfg -and $rated -gt $cfg + 100) { $L.Add(('[!] RAM runs at {0} MT/s but the sticks are rated {1}: turn on XMP (Intel) / EXPO (AMD) in the BIOS - one of the biggest free FPS gains in FiveM' -f $cfg, $rated)) }
    elseif ($cfg -and $jedec -contains $cfg) { $L.Add(('[i] RAM at {0} MT/s (a standard speed). If the box says faster, enable XMP / EXPO in the BIOS' -f $cfg)) }
    elseif ($cfg) { $L.Add(('[OK] RAM at {0} MT/s (XMP / EXPO looks on)' -f $cfg)) }
    $mc = Get-MemCounters
    if ($mc) {
        $L.Add(('[i] Available {0:N0} MB  |  standby cache {1:N0} MB  |  truly free {2:N0} MB  |  modified {3:N0} MB' -f $mc.AvailMB, $mc.StandbyMB, $mc.FreeMB, $mc.ModifiedMB))
        $L.Add(('[i] Committed {0} GB of {1} GB (RAM + page file)' -f $mc.CommitGB, $mc.CommitLimitGB))
        if ($mc.CommitLimitGB -gt 0 -and $mc.CommitGB / $mc.CommitLimitGB -ge 0.85) { $L.Add('[!] Commit charge above 85% - close apps or let Windows manage the page file, or FiveM can crash with out-of-memory') }
        if ($mc.FreeMB -lt 1024 -and $mc.StandbyMB -gt 2048) { $L.Add('[TIP] Little truly-free RAM but a big standby cache: "Clean RAM now" (or Auto-clean while gaming) can remove stutter when FiveM loads new areas') }
    }
    if (-not $S.PagefileAuto -and [int]$S.PagefileMB -le 0) { $L.Add('[!] NO page file - FiveM / GTA V crash with out-of-memory. Tweaks: RAM: make sure a page file exists') }
    else { $L.Add(('[OK] Page file {0} ({1} MB now)' -f $(if ($S.PagefileAuto) { 'system managed' } else { 'manual' }), $S.PagefileMB)) }
    try {
        $mm = Get-MMAgent -ErrorAction Stop
        $L.Add(('[i] Memory compression {0}{1}' -f $(if ($mm.MemoryCompression) { 'ON' } else { 'OFF' }), $(if ($mm.MemoryCompression -and $S.RamGB -ge 32) { ' - with 32 GB+ you can turn it off (Tweaks)' } elseif (-not $mm.MemoryCompression -and $S.RamGB -lt 32) { ' - with under 32 GB keep it ON' } else { '' })))
    } catch {}
    $top = @($script:Scan | Sort-Object RAM -Descending | Select-Object -First 8)
    if ($top.Count) { $L.Add('[i] Biggest RAM users: ' + (($top | ForEach-Object { '{0} {1} MB' -f $_.Name, $_.RAM }) -join ', ')) }
    $L.Add('')
    $L.Add('[TIP] Tweaks tab, CPU / RAM items: CPU full boost, Ultimate power plan, Foreground boost, Page file, Memory compression (32 GB+), Fast Startup off')
    $L.Add('[TIP] FiveM core lock: Auto-boost detected pins FiveM to the P-cores (same mask 0xFFFF as the FiveM_Pro.bat style scripts, but done once, no loop)')
    return ($L -join "`r`n")
}

# ------------------------------------------------- old tweak audit ----
# Scans for values left by popular "boost FPS" .reg / .bat packs and says which ones do something.
# BAD = makes things worse and can be fixed here; NOEFFECT = Windows never reads it (harmless clutter).
function Get-OldTweakAudit {
    $F = New-Object System.Collections.Generic.List[object]
    function Add-F($Lvl, $Text, $Fix = $null, $FixText = '') { $F.Add([pscustomobject]@{ Level = $Lvl; Text = $Text; Fix = $Fix; FixText = $FixText }) }
    $mm = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
    # --- harmful
    $ms = [string](Get-RegValue 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '1'); $t1 = [string](Get-RegValue 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' '6'); $t2 = [string](Get-RegValue 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' '10')
    if ($ms -eq '2' -or ($ms -eq '1' -and ($t1 -ne '6' -or $t2 -ne '10'))) {
        Add-F 'BAD' ("Mouse acceleration is boosted (MouseSpeed $ms, thresholds $t1/$t2 - e.g. 'Extreme' / 'Pool Aim' mouse modes). Aim speed changes with how fast you move = inconsistent aim") {
            Set-Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '0' 'String'; Set-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' '0' 'String'; Set-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' '0' 'String'
            try { [void][NightFrameNative.User32]::SystemParametersInfo(0x0004, 0, [int[]](0, 0, 0), 3) } catch {} } 'mouse acceleration OFF (1:1)'
    }
    $mq = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\mouclass\Parameters' 'MouseDataQueueSize' $null
    $kq = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters' 'KeyboardDataQueueSize' $null
    if (($null -ne $mq -and [int]$mq -lt 50) -or ($null -ne $kq -and [int]$kq -lt 50)) {
        Add-F 'BAD' ("Mouse / keyboard buffer shrunk (MouseDataQueueSize $mq, KeyboardDataQueueSize $kq). Does not cut input lag; can drop movement with a 1000+ Hz mouse") {
            Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\mouclass\Parameters' 'MouseDataQueueSize' 100; Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters' 'KeyboardDataQueueSize' 100 } 'back to 100 (Windows default)'
    }
    foreach ($n in 'SecondLevelDataCache', 'ThirdLevelDataCache') {
        $k = Get-Item -LiteralPath $mm -ErrorAction SilentlyContinue
        if ($k -and $k.GetValueNames() -contains $n -and $k.GetValueKind($n).ToString() -ne 'DWord') {
            $nn = $n; Add-F 'BAD' "$n is written as binary FF FF... (wrong type, the kernel expects a size in KB). Windows detects the cache itself" { [void](Remove-RegJ $mm $nn) }.GetNewClosure() 'remove the value'
        }
    }
    foreach ($n in 'LargePageMinimum', 'LargePageDrivers') {
        if ($null -ne (Get-RegValue $mm $n $null)) { $nn = $n; Add-F 'BAD' "$n set to a number (memory-management value with the wrong format) - leftover from a RAM pack" { [void](Remove-RegJ $mm $nn) }.GetNewClosure() 'remove the value' }
    }
    $ifs = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\*'
    foreach ($n in 'UseLargePages', 'FineGrainedMemoryQuota') {
        if ($null -ne (Get-RegValue $ifs $n $null)) { $nn = $n; Add-F 'BAD' "Image File Execution Options\* $n - forces a memory option on EVERY program. Not a real FPS setting" { [void](Remove-RegJ $ifs $nn) }.GetNewClosure() 'remove the value' }
    }
    if ((Get-PowerAC $script:Pwr.IdleOff) -eq 1) {
        Add-F 'BAD' 'CPU idle states disabled in the power plan: CPU stays hot even at desktop, less boost headroom (lower clocks in fights), higher voltage on Intel 13th/14th gen' { Set-PowerAC $script:Pwr.IdleOff 0 'Processor idle disable (0 = idle allowed)'; $a = Get-Guid ((powercfg /getactivescheme 2>&1) | Out-String); powercfg -setactive $a 2>&1 | Out-Null } 'allow CPU idle again'
    }
    try {
        foreach ($t in @(Get-NicPending | Where-Object { -not $_.Done -and $_.Keyword -in '*JumboPacket', '*ReceiveBuffers', 'NetworkAddress' })) {
            $msg = switch ($t.Keyword) {
                '*JumboPacket'   { "Network $($t.Adapter): Jumbo Frame $($t.Old) - the internet uses 1500 bytes, jumbo packets get split or dropped on the way to the server" }
                '*ReceiveBuffers' { "Network $($t.Adapter): Receive Buffers $($t.Old) - too small, packets are dropped when many players are around (rubber-banding)" }
                'NetworkAddress' { "Network $($t.Adapter): Network Address = '$($t.Old)' - this field is the MAC address, not DNS. A wrong value can break the connection" }
            }
            $tt = $t
            Add-F 'BAD' $msg { Invoke-NicFix $tt }.GetNewClosure() $(if ($t.New -eq '') { 'clear it (use the real MAC)' } else { "set $($t.New)" })
        }
    } catch {}
    if (-not (Get-CimInstance Win32_ComputerSystem).AutomaticManagedPagefile -and -not (Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
        Add-F 'BAD' 'Page file is OFF - FiveM / GTA V crash with out-of-memory errors' { Set-Reg $mm 'PagingFiles' ([string[]]@('?:\pagefile.sys')) 'MultiString'; $script:AuditReboot = $true } 'system managed page file (restart)'
    }
    # --- info / real
    $dp = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0000' 'DisableDynamicPstate' $null
    if ($null -ne $dp) {
        if ($script:Snap -and $script:Snap.MainGPU -and $script:Snap.MainGPU.Vendor -eq 'NVIDIA') { Add-F 'INFO' "DisableDynamicPstate=$dp (Force P-State 0): real on NVIDIA - GPU always at full clock, more heat / power" }
        else { Add-F 'NOEFFECT' "DisableDynamicPstate=$dp (Force P-State 0) is an NVIDIA-only value - no effect on your $(if ($script:Snap -and $script:Snap.MainGPU) { $script:Snap.MainGPU.Name } else { 'GPU' })" }
    }
    # Leftovers of "FPS boost" apps that switch security off (NEXR8 and similar ask you to disable Defender / OS mitigations)
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        if ($mp.AMServiceEnabled -and [string]$mp.AMRunningMode -eq 'Normal' -and -not $mp.RealTimeProtectionEnabled) {
            Add-F 'BAD' 'Windows Defender real-time protection is OFF (some FPS-boost apps tell you to switch it off). It costs almost no FPS in games and is your only antivirus' { Set-MpPreference -DisableRealtimeMonitoring $false -ErrorAction Stop } 'turn real-time protection back on (if it stays off: Windows Security > Virus & threat protection)'
        }
    } catch {}
    $fso = Get-RegValue $mm 'FeatureSettingsOverride' $null; $fsm = Get-RegValue $mm 'FeatureSettingsOverrideMask' $null
    if ($null -ne $fso -and ([int]$fso -band 3) -eq 3) {
        Add-F 'BAD' "CPU security mitigations (Spectre / Meltdown) are switched OFF (FeatureSettingsOverride=$fso) - 'Disable OS Mitigations' in tweak apps. Gain in games is tiny, the risk is real" { [void](Remove-RegJ $mm 'FeatureSettingsOverride'); [void](Remove-RegJ $mm 'FeatureSettingsOverrideMask'); $script:AuditReboot = $true } 'turn the mitigations back on (restart)'
    }
    $sp = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
    if ($null -ne (Get-RegValue $sp 'NoLazyMode' $null) -or $null -ne (Get-RegValue $sp 'LazyModeTimeout' $null)) {
        Add-F 'NOEFFECT' 'MMCSS NoLazyMode / LazyModeTimeout set (the "Lazy Mode" option in NEXR8-style apps): undocumented, no measured gain - harmless'
    }
    if ((Get-RegValue $mm 'DisablePagingExecutive' 0) -eq 1) { Add-F 'INFO' 'DisablePagingExecutive=1: keeps Windows kernel code in RAM. Harmless with 16 GB+, no measurable FPS change' }

    # Policy-based QoS (gpedit) made for FiveM: the program name must match the real game process exactly
    $qroot = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\QoS'
    if (Test-Path -LiteralPath $qroot) {
        $run = @(Get-FiveMGameProcs | ForEach-Object { $_.ProcessName + '.exe' })
        foreach ($q in @(Get-ChildItem -LiteralPath $qroot -ErrorAction SilentlyContinue)) {
            $app = [string]$q.GetValue('Application Name', '')
            if ($app -notmatch 'FiveM|GTA') { continue }
            $dscp = [string]$q.GetValue('DSCP Value', '')
            if ($run.Count -and ($run -notcontains $app)) {
                Add-F 'NOEFFECT' ("QoS policy '{0}' is set for {1}, but FiveM is running as {2} - the policy never matches. In gpedit change the program name to {2} (QoS only helps if your router uses DSCP)" -f $q.PSChildName, $app, $run[0])
            } else {
                Add-F 'INFO' ("QoS policy '{0}': {1}, DSCP {2}. Works only when the name matches the FiveM_bXXXX_GTAProcess.exe in Task Manager (changes with the server's game build) and your router honours DSCP" -f $q.PSChildName, $app, $dscp)
            }
        }
    }
    if ((Get-RegValue 'HKCU:\Control Panel\Desktop' 'AutoEndTasks' '0') -eq '1') { Add-F 'INFO' 'AutoEndTasks=1: Windows closes apps without asking at shutdown - unsaved work is lost. No FPS effect' }
    if ((Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching' 'SearchOrderConfig' 1) -eq 0) { Add-F 'INFO' 'Windows Update driver install is off (SearchOrderConfig 0): fine - Windows will not swap your AMD / NVIDIA driver, update it yourself' }
    if ((Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel' 'GlobalTimerResolutionRequests' 0) -eq 1) {
        Add-F $(if ($script:Snap -and $script:Snap.Build -ge 22000) { 'OK' } else { 'NOEFFECT' }) $(if ($script:Snap -and $script:Snap.Build -ge 22000) { 'GlobalTimerResolutionRequests=1: real on Windows 11 (precise game timer)' } else { 'GlobalTimerResolutionRequests=1: only Windows 11 reads it - no effect on Windows 10' })
    }
    $sr = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' 'SystemResponsiveness' $null
    if ($null -ne $sr -and [int]$sr -lt 10) { Add-F 'OK' "SystemResponsiveness=${sr}: works, but Windows rounds anything below 10 up to 10 - same as NightFrame's value" }
    # --- placebo (Windows never reads these names)
    $placebo = @(
        @('HKLM:\SYSTEM\CurrentControlSet\Control', 'CPUPolicy,MaxPerformance,IORate,ThreadQuantum,BoostPolicy,GroupPriorityBias,NdisPacketQueueDepth,NoWaitNetIO,PreemptiveMultiTasking,IRQThrottleRatio,ProcessorPStatePolicy,IdleTimeAction,DMABurstMode,LocalLoadHigh,KeyBoostTime,OptimizePerformance,DisableBackgroundInput,CPUSave,PreemptiveYield,MinDelay,DisableInputTimeout,DisableHooksTimeout,DisableFullScreenSync,DisableDelayIPC,EsbScheduler,PageAlignedIo,SoundBuffer,EnhancedKeyboardBuffer,IsClientAlwaysFastPath,IsServerAlwaysFastPath,IsClientAlwaysFastResponse,ClientFastPath,ServerFastPath,SystemResponsiveness'),
        @('HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl', 'AVX2PriorityBoost,Win32TimeSlice'),
        @('HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager', 'AVXTimeout,AVX2Timeout,AVX512Timeout,AVXIsvlax,AVX2Threshold,AVX2FrequencyThreshold,AVX2DynamicIdlePowerPolicy,AVX2PriorityBoost,AVX2IdleFrequencyScaling,AVX2ThreadConcurrencyLimit,AVXUseLegacyROPEnabled,AVXContextSwitchDisable,AVXCPULoadRatio,ProcessorIdleDisable'),
        @($mm, 'ISRTimeout,DPCQueueDepth,DisableMemoryMirroring,SystemCacheWsSize'),
        @('HKLM:\SYSTEM\CurrentControlSet\Services\intelppm\Parameters', 'PerfBoostMode'),
        @('HKCU:\Control Panel\Desktop', 'IsClientAlwaysFirstResponse,IsServerAlwaysFirstResponse,ClientFastPath,ServerFastPath,UseDoubleClickTimer,MouseDuration,MouseThreshold1,MouseThreshold2'),
        @('HKCU:\Software\Microsoft\Avalon.Graphics', 'GPURenderAheadLimit'),
        @('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile', 'GPURenderAheadLimit'),
        @('HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters', 'TcpAckFrequency,TCPNoDelay,TcpDelAckTicks'),
        @('HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces', 'TcpAckFrequency,TCPNoDelay,TCPDelAckTicks'),
        @('HKLM:\SYSTEM\CurrentControlSet\Services\HidUsb\Parameters', 'ForceIdle,IdleUsbSelectiveSuspend,SelectiveSuspendEnabled')
    )
    $pc = 0; $where = @()
    foreach ($e in $placebo) {
        $k = Get-Item -LiteralPath $e[0] -ErrorAction SilentlyContinue
        if (-not $k) { continue }
        $names = @($k.GetValueNames())
        $hit = @($e[1].Split(',') | Where-Object { $names -contains $_ })
        if ($hit.Count) { $pc += $hit.Count; $where += ('{0} ({1})' -f ($e[0] -replace '^HK(LM|CU):\\', '').Split('\')[-1], $hit.Count) }
    }
    $cp = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'; $gp = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers\Power'
    $lat = 0
    foreach ($kp in $cp, $gp) { $k = Get-Item -LiteralPath $kp -ErrorAction SilentlyContinue; if ($k) { $lat += @($k.GetValueNames() | Where-Object { $_ -match 'Latency' -and [string](Get-RegValue $kp $_ '') -eq '1' }).Count } }
    if ($pc) { Add-F 'NOEFFECT' ("{0} made-up values found that Windows never reads (from 'SV1' / 'BOOSTFPS' style packs): {1}. Harmless, they just do nothing" -f $pc, ($where -join ', ')) }
    if ($lat) { Add-F 'NOEFFECT' "$lat '...Latency...' power values set to 1 (Control\Power, GraphicsDrivers\Power): undocumented, no measurable effect" }
    return $F
}

function Invoke-NicFix($t) {
    if ($t.New -eq '') { Reset-NetAdapterAdvancedProperty -Name $t.Adapter -RegistryKeyword $t.Keyword -NoRestart -ErrorAction Stop }
    else { Set-NetAdapterAdvancedProperty -Name $t.Adapter -RegistryKeyword $t.Keyword -RegistryValue $t.New -NoRestart -ErrorAction Stop }
    [void]$script:Journal.Add([pscustomobject]@{ Kind = 'NicAdv'; Adapter = $t.Adapter; Keyword = $t.Keyword; Old = $t.Old })
    $script:NicTouched = $true
}

function Show-OldTweakAudit {
    Set-Status 'Checking for leftovers of old tweak packs...'
    $form.Cursor = 'WaitCursor'
    $F = @(); try { $F = @(Get-OldTweakAudit) } catch { Write-Log ('! Audit error: ' + $_.Exception.Message) }
    $form.Cursor = 'Default'
    $bad = @($F | Where-Object { $_.Level -eq 'BAD' })
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add('NightFrame - old tweak pack check')
    $L.Add('Looks for values left by .reg / .bat "boost FPS" packs and tells you which ones really do something.')
    $L.Add('')
    $L.Add(('=== MAKES THINGS WORSE ({0}) ===' -f $bad.Count))
    if (-not $bad.Count) { $L.Add('[OK] Nothing harmful found') }
    foreach ($x in $bad) { $L.Add('[!] ' + $x.Text); $L.Add('    -> fix: ' + $x.FixText) }
    $L.Add('')
    $L.Add('=== DO NOTHING (placebo) ===')
    $np = @($F | Where-Object { $_.Level -eq 'NOEFFECT' })
    if (-not $np.Count) { $L.Add('[OK] none found') }
    foreach ($x in $np) { $L.Add('[i] ' + $x.Text) }
    $L.Add('')
    $L.Add('=== REAL / GOOD TO KNOW ===')
    foreach ($x in @($F | Where-Object { $_.Level -in 'OK', 'INFO' })) { $L.Add($(if ($x.Level -eq 'OK') { '[OK] ' } else { '[i] ' }) + $x.Text) }
    $L.Add('[TIP] Real tweaks from those packs are already in NightFrame (Tweaks tab): power plan, Game DVR off, HAGS, FSO, Nagle, MMCSS / GPU priority, Power Throttling, background apps, keyboard repeat, Sticky Keys, USB power saving')
    $L.Add('[TIP] Launch options like -threads 24, +fps_max, +mat_queue_mode, +cl_updaterate, +rate, -useMinimumFPS are from other games (Source engine / GTA IV) - FiveM ignores them')
    $L.Add('[TIP] Deleting C:\Windows\Prefetch (Cleanup in some packs) makes programs START slower for days - NightFrame''s Cleanup never touches it')
    $L.Add('[TIP] Deleting FiveM.app\data\cache before every launch makes every server re-download / re-cache = longer loading and more stutter. Clear it only after updates or when textures break')
    $txt = $L -join "`r`n"
    Show-NFReport 'Old tweak pack check' $txt
    if (-not $bad.Count) { Set-Status 'Old tweak check: nothing harmful found.'; return }
    $r = Show-Msg ("Fix the {0} harmful item(s) now?`n`n{1}`n`nA backup is saved first - Restore all undoes it." -f $bad.Count, (($bad | ForEach-Object { ' - ' + $_.FixText }) -join "`n")) 'YesNo' 'Question'
    if ($r -ne 'Yes') { return }
    Write-Log '===== OLD TWEAK FIX ====='
    $script:NicTouched = $false; $script:AuditReboot = $false
    foreach ($x in $bad) {
        try { & $x.Fix; Write-Log ('  - fixed: ' + $x.FixText + '  [' + ($x.Text -split ':')[0] + ']') } catch { Write-Log ('  ! ' + $_.Exception.Message) }
    }
    if ($script:NicTouched) { foreach ($a in Get-WiredAdapters) { try { Restart-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction Stop } catch {} } }
    $f = Save-Journal; if ($f) { Write-Log "Backup saved: $f" }
    Invoke-Scan
    [void](Show-Msg ('Fixed. Restart Windows so the mouse / keyboard buffer and memory values take effect.{0}' -f $(if ($script:NicTouched) { "`n`nThe network adapter was restarted (2-5 s offline)." } else { '' })))
}

# ---------------------------------------------------------- services ----
# Curated list: only services that are safe to change on a gaming PC. N = service-name regex (language
# independent), D = display-name regex for vendor services. T = target startup, R = recommended.
# Core Windows, audio, network, security and fan-control services are never listed.
$script:SvcCatalog = @(
    @{ N = '^DiagTrack$'; T = 'Disabled'; R = $true; G = 'Telemetry'; W = 'Sends usage / diagnostic data to Microsoft in the background'; B = 'Nothing you use' }
    @{ N = '^dmwappushservice$'; T = 'Disabled'; R = $true; G = 'Telemetry'; W = 'Routes WAP push messages for telemetry / device management'; B = 'Nothing on a home PC' }
    @{ D = '^AMD User Experience Program'; T = 'Disabled'; R = $true; G = 'Telemetry'; W = 'Uploads AMD usage data'; B = 'Nothing - driver, Adrenalin and FreeSync keep working' }
    @{ N = '^MapsBroker$'; T = 'Disabled'; R = $true; G = 'Windows extras'; W = 'Offline maps for the Maps app (starts at boot)'; B = 'Offline maps in the Windows Maps app' }
    @{ N = '^TrkWks$'; T = 'Manual'; R = $true; G = 'Windows extras'; W = 'Tracks moved shortcut targets across network drives'; B = 'Nothing on a home PC' }
    @{ N = '^PcaSvc$'; T = 'Manual'; R = $true; G = 'Windows extras'; W = 'Watches every program you start for old-Windows compatibility issues'; B = 'The "this program may not have installed correctly" pop-up' }
    @{ N = '^edgeupdate$'; T = 'Manual'; R = $true; G = 'Updaters'; W = 'Microsoft Edge updater (runs at boot)'; B = 'Nothing - Edge still updates when you open it' }
    @{ N = '^(GoogleUpdaterService|GoogleUpdaterInternalService|gupdate$)'; T = 'Manual'; R = $true; G = 'Updaters'; W = 'Google / Chrome updater (runs at boot)'; B = 'Nothing - Chrome still updates when you open it' }
    @{ D = '^LGHUB Updater Service$'; T = 'Manual'; R = $true; G = 'Updaters'; W = 'Logitech G HUB updater'; B = 'G HUB checks for updates only when opened' }
    @{ D = '^ASUS Update Service|^AsusUpdateCheck$'; T = 'Manual'; R = $true; G = 'Updaters'; W = 'ASUS software update checks'; B = 'ASUS apps update only when opened' }
    @{ D = '^ROG Live Service$|^AsusROGLSLService'; T = 'Manual'; R = $true; G = 'Vendor'; W = 'ASUS ROG Live / ROG loader background service'; B = 'Live wallpapers / news feed in Armoury Crate' }
    @{ D = '^Armoury Crate Service$'; T = 'Manual'; R = $false; G = 'Vendor'; W = 'Armoury Crate backend (known for background CPU use)'; B = 'Armoury Crate app until you start it; fan control keeps working (AsusFanControlService is left alone)' }
    @{ D = '^ASUS AURA SYNC lighting service$'; T = 'Manual'; R = $false; G = 'Vendor'; W = 'RGB lighting control for ASUS / Aura devices'; B = 'RGB effects - lights stay on the last / BIOS colour' }
    @{ D = '^SONiX DDR Light Control'; T = 'Manual'; R = $false; G = 'Vendor'; W = 'RGB lighting for RAM sticks'; B = 'RAM RGB effects' }
    @{ D = '^AMD Crash Defender'; T = 'Manual'; R = $false; G = 'Vendor'; W = 'Collects AMD driver crash reports'; B = 'Automatic AMD crash reports' }
    @{ N = '^CDPSvc$'; T = 'Manual'; R = $false; G = 'Windows extras'; W = 'Connected Devices Platform (phone link, nearby sharing)'; B = 'Phone Link / Nearby sharing / cross-device clipboard' }
    @{ N = '^iphlpsvc$'; T = 'Manual'; R = $false; G = 'Windows extras'; W = 'IPv6 transition tunnels (Teredo, 6to4, IP-HTTPS)'; B = 'IPv6 tunnelling - most home connections do not use it' }
    @{ N = '^LanmanServer$'; T = 'Manual'; R = $false; G = 'Windows extras'; W = 'Shares this PC''s files / printers on the network'; B = 'Other devices opening shared folders on THIS PC' }
    @{ N = '^WSearch$'; T = 'Manual'; R = $false; G = 'Windows extras'; W = 'Indexes files for Start menu search'; B = 'Start menu file search gets slower (apps search still works)' }
    # Fix: AMD External Events is needed for FreeSync / fullscreen games - re-enable it when someone disabled it
    @{ D = '^AMD External Events Utility$'; T = 'Automatic'; R = $true; G = 'Fix'; Fix = $true; W = 'AMD driver helper - FreeSync and fullscreen games depend on it'; B = 'Nothing - turning it back ON restores FreeSync behaviour' }
)
$script:SvcProtected = '^(AsusFanControlService|Audiosrv|AudioEndpointBuilder|RtkAudioUniversalService|DtsApo4Service|Dnscache|Dhcp|mpssvc|BFE|WinDefend|wscsvc|EventLog|RpcSs|RpcEptMapper|DcomLaunch|LSM|Power|PlugPlay|ProfSvc|Schedule|nsi|netprofm|NlaSvc|Winmgmt|CryptSvc|SamSs|BrokerInfrastructure|UserManager|CoreMessagingRegistrar|StateRepository|AppXSvc|vgc|vgk|BEService|BEDaisy|EasyAntiCheat|EasyAntiCheat_EOS|FACEIT|FACEITService|ESEADriver2|TPM|KeyIso)$'
$script:StartMap = @{ 'Automatic' = 2; 'Manual' = 3; 'Disabled' = 4 }

function Get-ServiceRows {
    $all = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue)
    $cores = [Environment]::ProcessorCount
    $null = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 600
    $perf = @{}
    foreach ($p in @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction SilentlyContinue)) {
        $perf[[int]$p.IDProcess] = @([math]::Round([double]$p.PercentProcessorTime / $cores, 1), [math]::Round([double]$p.WorkingSetPrivate / 1MB))
    }
    $perPid = @{}
    foreach ($s in $all) { if ($s.ProcessId) { $perPid[[int]$s.ProcessId] = 1 + [int]$perPid[[int]$s.ProcessId] } }
    $rows = @(); $seen = @{}
    foreach ($e in $script:SvcCatalog) {
        $hits = @($all | Where-Object { ($e.N -and $_.Name -match $e.N) -or ($e.D -and $_.DisplayName -match $e.D) })
        foreach ($s in $hits) {
            if ($seen[$s.Name] -or $s.Name -match $script:SvcProtected) { continue }
            $seen[$s.Name] = $true
            $start = [int](Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.Name)" 'Start' 3)
            $mode = switch ($start) { 2 { if ($s.DelayedAutoStart) { 'Automatic (Delayed)' } else { 'Automatic' } } 3 { 'Manual' } 4 { 'Disabled' } default { [string]$start } }
            $cpu = ''; $ram = ''
            if ($s.State -eq 'Running' -and $s.ProcessId -and $perf.ContainsKey([int]$s.ProcessId)) {
                $pr = $perf[[int]$s.ProcessId]
                if ($perPid[[int]$s.ProcessId] -gt 1) { $cpu = 'shared'; $ram = 'shared' } else { $cpu = [string]$pr[0]; $ram = [string]$pr[1] }
            }
            $done = ($start -eq $script:StartMap[$e.T])
            $rows += [pscustomobject]@{
                Name = $s.Name; Display = $s.DisplayName; State = [string]$s.State; Mode = $mode; Start = $start
                Target = $e.T; Rec = [bool]$e.R; Group = $e.G; What = $e.W; Breaks = $e.B; Fix = [bool]$e.Fix
                Cpu = $cpu; Ram = $ram; Done = $done
            }
        }
    }
    $order = @{ 'Fix' = 0; 'Telemetry' = 1; 'Updaters' = 2; 'Vendor' = 3; 'Windows extras' = 4 }
    return @($rows | Sort-Object @{ e = { $order[$_.Group] } }, @{ e = { -not $_.Rec } }, Display)
}

function Set-SvcStart([string]$Name, [string]$Target) {
    if ($Name -match $script:SvcProtected) { Write-Log "  ! $Name is protected - skipped"; return }
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    if (-not (Test-Path -LiteralPath $key)) { Write-Log "  - $Name not present"; return }
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    $running = [bool]($svc -and $svc.Status -eq 'Running')
    [void]$script:Journal.Add([pscustomobject]@{ Kind = 'SvcRun'; Name = $Name; WasRunning = $running })
    Set-Reg $key 'Start' $script:StartMap[$Target]
    if ($Target -eq 'Automatic') {
        try { Start-Service -Name $Name -ErrorAction Stop } catch {}
        Write-Log "  - $Name -> Automatic (started)"
    } else {
        if ($running) { Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue }
        Write-Log ("  - {0} -> {1}{2}" -f $Name, $Target, $(if ($running) { ' (stopped now)' } else { '' }))
    }
}

# ------------------------------------------------------------ tweaks ----
$script:Tweaks = New-Object System.Collections.ArrayList
function Add-Tweak([hashtable]$h) { [void]$script:Tweaks.Add([pscustomobject]$h) }

Add-Tweak @{
    Id = 'RestorePoint'; Title = 'Create a System Restore point first'; Reboot = $false
    Check = { param($S) 'Safety net' }
    Rec   = { param($S, $P) @{ On = $true; Why = 'Extra safety on top of NightFrame''s own undo backup' } }
    Apply = {
        Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' 'SystemRestorePointCreationFrequency' 0
        try { Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop } catch {}
        Checkpoint-Computer -Description ('NightFrame {0:yyyy-MM-dd HH:mm}' -f (Get-Date)) -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
        Write-Log '  - Restore point created'
    }
}
Add-Tweak @{
    Id = 'PowerPlan'; Title = 'Ultimate Performance power plan (CPU 100%, no core parking, no USB/PCIe power saving)'; Reboot = $false
    Check = { param($S) "Active: $($S.PowerName)" }
    Rec   = { param($S, $P)
        if ($S.IsLaptop) { @{ On = $true; Why = 'Laptop: applies to AC power only - keep the charger plugged in while gaming' } }
        else { @{ On = $true; Why = 'Keeps clocks up and removes power-saving latency (frame-time spikes)' } } }
    Apply = {
        $old = Get-Guid ((powercfg /getactivescheme 2>&1) | Out-String)
        $new = Get-Guid ((powercfg -duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 2>&1) | Out-String)
        if (-not $new) { $new = Get-Guid ((powercfg -duplicatescheme 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c 2>&1) | Out-String) }
        if (-not $new) { throw 'Could not create a power plan' }
        powercfg -changename $new 'NightFrame Performance' 'Created by NightFrame (NiGhTDaS)' 2>&1 | Out-Null
        $pairs = @(
            @('SUB_PROCESSOR', 'PROCTHROTTLEMIN', '100'),
            @('SUB_PROCESSOR', 'PROCTHROTTLEMAX', '100'),
            @('SUB_PROCESSOR', 'CPMINCORES', '100'),
            @('SUB_PCIEXPRESS', 'ASPM', '0'),
            @('2a737441-1930-4402-8d77-b2bebba308a3', '48e6b7a6-50f5-4782-a5d4-53bb8f07e226', '0'),
            @('SUB_DISK', 'DISKIDLE', '0')
        )
        foreach ($x in $pairs) { powercfg -setacvalueindex $new $x[0] $x[1] $x[2] 2>&1 | Out-Null }
        powercfg -setactive $new 2>&1 | Out-Null
        [void]$script:Journal.Add([pscustomobject]@{ Kind = 'Power'; Old = $old; New = $new })
        Write-Log "  - Power plan 'NightFrame Performance' active"
    }
}
Add-Tweak @{
    Id = 'CpuBoost'; Title = 'CPU: full boost and instant ramp-up (Boost mode Aggressive, EPP 0, Intel hybrid: P-cores first)'; Reboot = $false
    Check = { param($S)
        $b = Get-PowerAC $script:Pwr.BoostMode; $e = Get-PowerAC $script:Pwr.EPP
        $bn = @{ 0 = 'Off'; 1 = 'On'; 2 = 'Aggressive'; 3 = 'Efficient'; 4 = 'Efficient aggr.'; 5 = 'Aggr. (guaranteed)'; 6 = 'Eff. aggr. (guar.)' }
        'Boost {0} / EPP {1}' -f $(if ($null -eq $b) { '?' } else { $bn[[int]$b] }), $(if ($null -eq $e) { '?' } else { $e }) }
    Rec   = { param($S, $P)
        if ($S.IsLaptop) { @{ On = $true; Why = 'Plugged-in only (AC). Clocks jump to max at once instead of easing up - steadier 1% lows' } }
        else { @{ On = $true; Why = 'Clocks jump to full boost the moment the game needs it (no ramp-up delay = fewer frame-time spikes). Applies to the active power plan' } } }
    Apply = {
        Set-PowerAC $script:Pwr.BoostMode 2 'Processor boost mode (2 = Aggressive)'
        Set-PowerAC $script:Pwr.EPP 0 'Energy performance preference (0 = max performance)'
        Set-PowerAC $script:Pwr.IncPol 2 'Performance increase policy (2 = Rocket)'
        if ($script:Snap -and $script:Snap.CPU -match 'Intel' -and (Get-PCoreMask)) {
            Set-PowerAC $script:Pwr.Sched 2 'Hybrid scheduling, long threads (2 = prefer P-cores)'
            Set-PowerAC $script:Pwr.SchedShort 2 'Hybrid scheduling, short threads (2 = prefer P-cores)'
        }
        $a = Get-Guid ((powercfg /getactivescheme 2>&1) | Out-String); powercfg -setactive $a 2>&1 | Out-Null
    }
}
Add-Tweak @{
    Id = 'GameMode'; Title = 'Enable Windows Game Mode'; Reboot = $false
    Check = { param($S) if ((Get-RegValue 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1) -eq 0) { 'Off' } else { 'On' } }
    Rec   = { param($S, $P) @{ On = $true; Why = 'Gives the game priority and pauses Windows Update activity while playing' } }
    Apply = {
        Set-Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1
        Set-Reg 'HKCU:\Software\Microsoft\GameBar' 'AllowAutoGameMode' 1
    }
}
Add-Tweak @{
    Id = 'GameDVR'; Title = 'Disable Xbox Game Bar background recording (Game DVR)'; Reboot = $false
    Check = { param($S) if ((Get-RegValue 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 1) -eq 0) { 'Off' } else { 'On (costs FPS)' } }
    Rec   = { param($S, $P) @{ On = $true; Why = 'Background capture eats GPU/encoder time; record with OBS / ShadowPlay instead' } }
    Apply = {
        Set-Reg 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 0
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0
    }
}
Add-Tweak @{
    Id = 'HAGS'; Title = 'Hardware-accelerated GPU scheduling (HAGS)'; Reboot = $true
    Check = { param($S) switch ([int](Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode' 0)) { 2 { 'On' } 1 { 'Off' } default { 'Default (off)' } } }
    Rec   = { param($S, $P)
        $v = if ($S.MainGPU) { $S.MainGPU.Vendor } else { '' }
        if ($S.Build -lt 19041) { @{ On = $false; Why = 'Needs Windows 10 2004 or newer - update Windows first' } }
        elseif ($v -in 'NVIDIA', 'AMD' -or ($S.MainGPU -and $S.MainGPU.Name -match 'Arc')) { @{ On = $true; Why = "Supported on $v GPUs; lowers CPU overhead and input latency" } }
        else { @{ On = $false; Why = 'Integrated/unknown GPU - usually unsupported or no gain' } } }
    Apply = { Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode' 2 }
}
Add-Tweak @{
    Id = 'MMCSS'; Title = 'Multimedia scheduler: games get GPU/CPU priority, no network throttling'; Reboot = $true
    Check = { param($S)
        $v = [int](Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' 'SystemResponsiveness' 20)
        $g = [string](Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games' 'Scheduling Category' '')
        'SystemResponsiveness=' + $v + $(if ($g -ne 'High') { ' (games task default)' } elseif ($v -lt 10) { ' (= 10 to Windows)' } else { '' }) }
    Rec   = { param($S, $P) @{ On = $true; Why = 'Reserves less CPU for background work, raises game task priority. 0 and 10 are the same: Windows treats anything below 10 as 10' } }
    Apply = {
        $mm = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
        Set-Reg $mm 'SystemResponsiveness' 10
        Set-Reg $mm 'NetworkThrottlingIndex' -1
        $g = "$mm\Tasks\Games"
        Set-Reg $g 'GPU Priority' 8
        Set-Reg $g 'Priority' 6
        Set-Reg $g 'Scheduling Category' 'High' 'String'
        Set-Reg $g 'SFIO Priority' 'High' 'String'
        Set-Reg $g 'Clock Rate' 10000
        Set-Reg $g 'Background Only' 'False' 'String'
        Set-Reg $g 'Affinity' 0
    }
}
Add-Tweak @{
    Id = 'Win32Prio'; Title = 'Boost the foreground app (Win32PrioritySeparation = 0x26)'; Reboot = $true
    Check = { param($S) '0x{0:X}' -f [int](Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 2) }
    Rec   = { param($S, $P) @{ On = $true; Why = 'Longer, variable CPU time slices for the window you are playing in' } }
    Apply = { Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 38 }
}
Add-Tweak @{
    Id = 'PowerThrottling'; Title = 'Disable Power Throttling'; Reboot = $true
    Check = { param($S) if ((Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling' 'PowerThrottlingOff' 0) -eq 1) { 'Disabled' } else { 'Enabled' } }
    Rec   = { param($S, $P)
        if ($S.IsLaptop) { @{ On = $false; Why = 'Laptop: hurts battery life - only if you always game plugged in' } }
        else { @{ On = $true; Why = 'Stops Windows from parking background apps (OBS, Discord) on slow clocks' } } }
    Apply = { Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling' 'PowerThrottlingOff' 1 }
}
Add-Tweak @{
    Id = 'Nagle'; Title = 'Disable Nagle algorithm on active network adapters (lower ping jitter)'; Reboot = $true
    Check = { param($S)
        $on = $false
        Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces' -ErrorAction SilentlyContinue | ForEach-Object {
            if ((Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue).TcpAckFrequency -eq 1) { $on = $true } }
        if ($on) { 'Disabled' } else { 'Default' } }
    Rec   = { param($S, $P) if ($P -ne 'Streaming') { @{ On = $true; Why = 'Sends small game packets immediately (online games)' } } else { @{ On = $false; Why = 'Little effect on stream upload' } } }
    Apply = {
        $base = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
        $n = 0
        foreach ($k in Get-ChildItem $base -ErrorAction SilentlyContinue) {
            $p  = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            $ip = @(@($p.DhcpIPAddress) + @($p.IPAddress) | Where-Object { $_ -and $_ -ne '0.0.0.0' })
            if ($ip.Count) {
                $path = "$base\$($k.PSChildName)"
                Set-Reg $path 'TcpAckFrequency' 1
                Set-Reg $path 'TCPNoDelay' 1
                Set-Reg $path 'TcpDelAckTicks' 0
                $n++
            }
        }
        Write-Log "  - Applied to $n adapter(s)"
    }
}
Add-Tweak @{
    Id = 'BackgroundApps'; Title = 'Stop Store (UWP) apps from running in the background'; Reboot = $false
    Check = { param($S) if ((Get-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 0) -eq 1) { 'Blocked' } else { 'Allowed' } }
    Rec   = { param($S, $P) if ($S.RamGB -le 16) { @{ On = $true; Why = "$($S.RamGB) GB RAM - frees memory and CPU wakeups" } } else { @{ On = $false; Why = 'Plenty of RAM - small gain' } } }
    Apply = {
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'BackgroundAppGlobalToggle' 0
    }
}
Add-Tweak @{
    Id = 'PageFile'; Title = 'RAM: make sure a page file exists (system managed) - FiveM / GTA crash without one'; Reboot = $true
    Check = { param($S) if ($S.PagefileAuto) { 'System managed' } elseif ([int]$S.PagefileMB -gt 0) { "Manual $($S.PagefileMB) MB" } else { 'NONE (crash risk)' } }
    Rec   = { param($S, $P)
        if (-not $S.PagefileAuto -and [int]$S.PagefileMB -le 0) { @{ On = $true; Why = 'No page file: games that reserve a lot of memory (FiveM, GTA V) crash with out-of-memory even with free RAM' } }
        elseif (-not $S.PagefileAuto -and [int]$S.PagefileMB -lt 4096) { @{ On = $true; Why = "Manual page file of only $($S.PagefileMB) MB - too small for FiveM + Discord + browser" } }
        else { @{ On = $false; Why = 'Page file is fine. Disabling it never adds FPS - it only causes crashes' } } }
    Apply = {
        Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' 'PagingFiles' ([string[]]@('?:\pagefile.sys')) 'MultiString'
        try { $cs = Get-CimInstance Win32_ComputerSystem; Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $true } -ErrorAction Stop } catch {}
        Write-Log '  - Page file: system managed (after restart)'
    }
}
Add-Tweak @{
    Id = 'MemCompress'; Title = 'RAM: turn off memory compression (32 GB+ RAM)'; Reboot = $true
    Check = { param($S) try { if ((Get-MMAgent -ErrorAction Stop).MemoryCompression) { 'On' } else { 'Off' } } catch { 'Unknown (SysMain off?)' } }
    Rec   = { param($S, $P)
        if ($S.RamGB -ge 32) { @{ On = $true; Why = "$($S.RamGB) GB RAM: Windows no longer spends CPU time compressing / decompressing memory while you play" } }
        else { @{ On = $false; Why = "$($S.RamGB) GB RAM: keep it ON - compression is what stops stutter when FiveM + Discord + browser fill the RAM" } } }
    Apply = {
        $was = $true; try { $was = [bool](Get-MMAgent -ErrorAction Stop).MemoryCompression } catch {}
        Disable-MMAgent -MemoryCompression -ErrorAction Stop
        [void]$script:Journal.Add([pscustomobject]@{ Kind = 'MMAgent'; Old = $was })
        Write-Log '  - Memory compression OFF (after restart)'
    }
}
Add-Tweak @{
    Id = 'FSO'; Title = 'Disable Fullscreen Optimizations globally'; Reboot = $true
    Check = { param($S) if ((Get-RegValue 'HKCU:\System\GameConfigStore' 'GameDVR_FSEBehaviorMode' 0) -eq 2) { 'Disabled' } else { 'Default' } }
    Rec   = { param($S, $P) @{ On = $false; Why = 'Test per game: helps some older DX9/DX11 titles, can break alt-tab/overlays. Per-game option in Processes tab' } }
    Apply = {
        $k = 'HKCU:\System\GameConfigStore'
        Set-Reg $k 'GameDVR_FSEBehaviorMode' 2
        Set-Reg $k 'GameDVR_HonorUserFSEBehaviorMode' 1
        Set-Reg $k 'GameDVR_FSEBehavior' 2
        Set-Reg $k 'GameDVR_DXGIHonorFSEWindowsCompatible' 1
    }
}
Add-Tweak @{
    Id = 'MouseAccel'; Title = 'Disable mouse acceleration (Enhance pointer precision)'; Reboot = $false
    Check = { param($S) if ((Get-RegValue 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '1') -eq '0') { 'Off' } else { 'On' } }
    Rec   = { param($S, $P) if ($P -ne 'Streaming') { @{ On = $true; Why = 'Consistent aim in FPS games (raw mouse movement)' } } else { @{ On = $false; Why = 'Personal preference - recommended for FPS games' } } }
    Apply = {
        Set-Reg 'HKCU:\Control Panel\Mouse' 'MouseSpeed' '0' 'String'
        Set-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold1' '0' 'String'
        Set-Reg 'HKCU:\Control Panel\Mouse' 'MouseThreshold2' '0' 'String'
        try { [void][NightFrameNative.User32]::SystemParametersInfo(0x0004, 0, [int[]](0, 0, 0), 3) } catch {}
    }
}
Add-Tweak @{
    Id = 'UsbPower'; Title = 'Input lag: no USB power saving on mouse / keyboard / headset'; Reboot = $true
    Check = { param($S)
        $k = @(Get-UsbInputKeys)
        $n = @($k | Where-Object { (Get-RegValue $_ 'EnhancedPowerManagementEnabled' 1) -eq 0 }).Count
        '{0} of {1} devices off' -f $n, $k.Count }
    Rec   = { param($S, $P) @{ On = $true; Why = 'Stops Windows from idling USB input devices (wake-up delay, missed first click)' } }
    Apply = {
        $k = @(Get-UsbInputKeys)
        foreach ($path in $k) {
            Set-Reg $path 'EnhancedPowerManagementEnabled' 0
            Set-Reg $path 'AllowIdleIrpInD3' 0
        }
        Write-Log ('  - Applied to {0} USB input device(s)' -f $k.Count)
    }
}
Add-Tweak @{
    Id = 'Keyboard'; Title = 'Input lag: fastest keyboard repeat (shortest delay, max rate)'; Reboot = $false
    Check = { param($S) 'Delay {0} / Speed {1}' -f (Get-RegValue 'HKCU:\Control Panel\Keyboard' 'KeyboardDelay' '1'), (Get-RegValue 'HKCU:\Control Panel\Keyboard' 'KeyboardSpeed' '31') }
    Rec   = { param($S, $P) if ($P -ne 'Streaming') { @{ On = $true; Why = 'Held keys repeat sooner and faster (movement, chat, menus)' } } else { @{ On = $false; Why = 'Little effect for streaming only' } } }
    Apply = {
        Set-Reg 'HKCU:\Control Panel\Keyboard' 'KeyboardDelay' '0' 'String'
        Set-Reg 'HKCU:\Control Panel\Keyboard' 'KeyboardSpeed' '31' 'String'
        try {
            [void][NightFrameNative.User32]::SystemParametersInfo(0x0017, 0, $null, 3)
            [void][NightFrameNative.User32]::SystemParametersInfo(0x000B, 31, $null, 3)
        } catch {}
    }
}
Add-Tweak @{
    Id = 'AccessKeys'; Title = 'Input lag: turn off Sticky / Filter / Toggle Keys shortcuts and pop-ups'; Reboot = $true
    Check = { param($S)
        $a = 'HKCU:\Control Panel\Accessibility'
        if ((Get-RegValue "$a\StickyKeys" 'Flags' '') -eq '506' -and (Get-RegValue "$a\Keyboard Response" 'Flags' '') -eq '122' -and (Get-RegValue "$a\ToggleKeys" 'Flags' '') -eq '58') { 'Pop-ups off' } else { 'Default' } }
    Rec   = { param($S, $P) if ($P -ne 'Streaming') { @{ On = $true; Why = 'Pressing Shift 5x or holding it no longer pops up a window / delays keys mid-game' } } else { @{ On = $false; Why = 'Only matters while gaming' } } }
    Apply = {
        $a = 'HKCU:\Control Panel\Accessibility'
        Set-Reg "$a\StickyKeys" 'Flags' '506' 'String'
        Set-Reg "$a\Keyboard Response" 'Flags' '122' 'String'
        Set-Reg "$a\ToggleKeys" 'Flags' '58' 'String'
    }
}
Add-Tweak @{
    Id = 'InputQueue'; Title = 'Input: mouse / keyboard buffer back to Windows default (undo "DataQueueSize" tweaks)'; Reboot = $true
    Check = { param($S)
        $m = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\mouclass\Parameters' 'MouseDataQueueSize' $null
        $k = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters' 'KeyboardDataQueueSize' $null
        if ($null -eq $m -and $null -eq $k) { 'Default (100)' } else { 'Mouse {0} / Keyboard {1}' -f $(if ($null -eq $m) { 100 } else { $m }), $(if ($null -eq $k) { 100 } else { $k }) } }
    Rec   = { param($S, $P)
        $m = [int](Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\mouclass\Parameters' 'MouseDataQueueSize' 100)
        $k = [int](Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters' 'KeyboardDataQueueSize' 100)
        if ($m -lt 50 -or $k -lt 50) { @{ On = $true; Why = 'A tweak pack made the input buffer tiny. It does NOT lower input lag - it can drop mouse movement at 1000+ Hz polling (aim skips)' } }
        else { @{ On = $false; Why = 'Already fine - nothing to fix' } } }
    Apply = {
        Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\mouclass\Parameters' 'MouseDataQueueSize' 100
        Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\kbdclass\Parameters' 'KeyboardDataQueueSize' 100
    }
}
Add-Tweak @{
    Id = 'MouseSens'; Title = 'Mouse 1:1: Windows pointer speed 6/11 (no scaling)'; Reboot = $false
    Check = { param($S) 'Pointer speed ' + (Get-RegValue 'HKCU:\Control Panel\Mouse' 'MouseSensitivity' '10') + ' (10 = 1:1)' }
    Rec   = { param($S, $P) @{ On = $false; Why = 'For games without raw input. Changes desktop cursor speed - set sensitivity in-game/mouse DPI instead' } }
    Apply = {
        Set-Reg 'HKCU:\Control Panel\Mouse' 'MouseSensitivity' '10' 'String'
        try { [void][NightFrameNative.User32]::SystemParametersInfo2(0x0071, 0, [IntPtr]10, 3) } catch {}
    }
}
Add-Tweak @{
    Id = 'Toasts'; Title = 'Turn off Windows pop-up notifications'; Reboot = $false
    Check = { param($S) if ((Get-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PushNotifications' 'ToastEnabled' 1) -eq 0) { 'Off' } else { 'On' } }
    Rec   = { param($S, $P) @{ On = $false; Why = 'No toast can steal focus or minimise a fullscreen game. You also miss normal notifications' } }
    Apply = { Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PushNotifications' 'ToastEnabled' 0 }
}
Add-Tweak @{
    Id = 'NicLatency'; Title = 'Network adapter: low-latency mode (no interrupt batching / power saving; fixes jumbo frames, fake MAC, tiny buffers)'; Reboot = $false
    Check = { param($S)
        $w = @(Get-WiredAdapters)
        if (-not $w.Count) { if (Get-WifiUp) { return 'Wi-Fi only (use a LAN cable)' } else { return 'No wired adapter' } }
        $t = @(Get-NicPending)
        if (-not $t.Count) { return 'No adjustable settings' }
        '{0} of {1} set' -f @($t | Where-Object { $_.Done }).Count, $t.Count }
    Rec   = { param($S, $P)
        $t = @(Get-NicPending)
        if (-not $t.Count) { @{ On = $false; Why = 'Needs a wired LAN adapter with these settings' } }
        else { @{ On = $true; Why = 'Packets go out at once, link never naps between packets - steadier ping in fights (connection drops 2-5 s while applying)' } } }
    Apply = {
        $todo = @(Get-NicPending | Where-Object { -not $_.Done })
        $names = @()
        foreach ($t in $todo) {
            try {
                if ($t.New -eq '') { Reset-NetAdapterAdvancedProperty -Name $t.Adapter -RegistryKeyword $t.Keyword -NoRestart -ErrorAction Stop }
                else { Set-NetAdapterAdvancedProperty -Name $t.Adapter -RegistryKeyword $t.Keyword -RegistryValue $t.New -NoRestart -ErrorAction Stop }
                [void]$script:Journal.Add([pscustomobject]@{ Kind = 'NicAdv'; Adapter = $t.Adapter; Keyword = $t.Keyword; Old = $t.Old })
                Write-Log ("  - {0}: {1} {2} -> {3}" -f $t.Adapter, $t.Display, $t.Old, $(if ($t.New -eq '') { '(not set)' } else { $t.New }))
                $names += $t.Adapter
            } catch { Write-Log ("  ! {0} {1}: {2}" -f $t.Adapter, $t.Keyword, $_.Exception.Message) }
        }
        foreach ($n in ($names | Select-Object -Unique)) { try { Restart-NetAdapter -Name $n -Confirm:$false -ErrorAction Stop; Write-Log "  - $n restarted" } catch {} }
    }
}
Add-Tweak @{
    Id = 'Hpet'; Title = 'HPET fix: remove a forced platform clock from the boot settings (bcdedit)'; Reboot = $true
    Check = { param($S) $v = Get-BcdValue 'useplatformclock'; if ($v -match '^(?i)yes|on|true$') { 'Forced ON (adds latency)' } else { 'Not forced (good)' } }
    Rec   = { param($S, $P) $v = Get-BcdValue 'useplatformclock'; if ($v -match '^(?i)yes|on|true$') { @{ On = $true; Why = 'Some "FPS tweaks" force HPET - it makes every timer call slower; Windows default is better' } } else { @{ On = $false; Why = 'Already Windows default - nothing to fix' } } }
    Apply = {
        $v = Get-BcdValue 'useplatformclock'
        if ($v -match '^(?i)yes|on|true$') {
            bcdedit /deletevalue useplatformclock 2>&1 | Out-Null
            [void]$script:Journal.Add([pscustomobject]@{ Kind = 'Bcd'; Name = 'useplatformclock'; Old = 'yes' })
            Write-Log '  - bcdedit: useplatformclock removed (Windows default timer)'
        } else { Write-Log '  - HPET not forced - nothing to do' }
    }
}
Add-Tweak @{
    Id = 'Timer'; Title = 'Precise timer for games (GlobalTimerResolutionRequests) - Windows 11'; Reboot = $true
    Check = { param($S) if ((Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel' 'GlobalTimerResolutionRequests' 0) -eq 1) { 'On' } else { 'Windows default' } }
    Rec   = { param($S, $P)
        if ($S.Build -ge 22000) { @{ On = $true; Why = 'Windows 11 relaxes the 1 ms timer a game asks for when its window is not in focus / covered - this keeps it precise (steadier frame pacing)' } }
        else { @{ On = $false; Why = 'No effect on Windows 10 - only Windows 11 reads this value' } } }
    Apply = { Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\kernel' 'GlobalTimerResolutionRequests' 1 }
}
Add-Tweak @{
    Id = 'FastStartup'; Title = 'Turn off Fast Startup (shut down = real fresh start)'; Reboot = $false
    Check = { param($S) if ((Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' 'HiberbootEnabled' 1) -eq 0) { 'Off' } else { 'On' } }
    Rec   = { param($S, $P) @{ On = $true; Why = 'With Fast Startup, Shut down keeps the old kernel + drivers (RAM / driver leftovers build up over days). Off = every boot is clean' } }
    Apply = { Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' 'HiberbootEnabled' 0 }
}
Add-Tweak @{
    Id = 'VisualFX'; Title = 'Visual effects: best performance (keeps smooth fonts)'; Reboot = $true
    Check = { param($S) switch ([int](Get-RegValue 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting' 0)) { 2 { 'Best performance' } 3 { 'Custom' } default { 'Windows default' } } }
    Rec   = { param($S, $P) if ($S.Tier -eq 'Entry' -or $S.RamGB -le 8 -or $S.Threads -le 4) { @{ On = $true; Why = 'Entry-level PC - animations cost real resources' } } else { @{ On = $false; Why = 'Strong machine - only cosmetic gain' } } }
    Apply = {
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting' 3
        Set-Reg 'HKCU:\Control Panel\Desktop' 'UserPreferencesMask' ([byte[]](0x90, 0x12, 0x03, 0x80, 0x10, 0x00, 0x00, 0x00)) 'Binary'
        Set-Reg 'HKCU:\Control Panel\Desktop' 'FontSmoothing' '2' 'String'
        Set-Reg 'HKCU:\Control Panel\Desktop\WindowMetrics' 'MinAnimate' '0' 'String'
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarAnimations' 0
        Set-Reg 'HKCU:\Software\Microsoft\Windows\DWM' 'EnableAeroPeek' 0
    }
}
Add-Tweak @{
    Id = 'SysMain'; Title = 'Disable SysMain (Superfetch) - SSD systems only'; Reboot = $false
    Check = { param($S) Get-SvcState 'SysMain' }
    Rec   = { param($S, $P)
        if ($S.SysSSD -eq $true) { @{ On = $true; Why = "$($S.SysDiskType) - prefetching gives no benefit, causes background disk/CPU use" } }
        elseif ($S.SysSSD -eq $false) { @{ On = $false; Why = 'HDD system drive - SysMain actually helps here, keep it' } }
        else { @{ On = $false; Why = 'Drive type unknown - left alone' } } }
    Apply = { Disable-Svc 'SysMain' }
}
Add-Tweak @{
    Id = 'WSearch'; Title = 'Disable Windows Search indexing'; Reboot = $false
    Check = { param($S) Get-SvcState 'WSearch' }
    Rec   = { param($S, $P) if ($S.SysSSD -eq $false) { @{ On = $true; Why = 'HDD - indexing causes heavy disk activity and stutter' } } else { @{ On = $false; Why = 'On SSD the impact is small; Start menu file search gets slower if disabled' } } }
    Apply = { Disable-Svc 'WSearch' }
}
Add-Tweak @{
    Id = 'Telemetry'; Title = 'Disable telemetry service (DiagTrack)'; Reboot = $false
    Check = { param($S) Get-SvcState 'DiagTrack' }
    Rec   = { param($S, $P) @{ On = $false; Why = 'Optional - small background CPU/network saving' } }
    Apply = { Disable-Svc 'DiagTrack' }
}
Add-Tweak @{
    Id = 'Cleanup'; Title = 'Clean temp files and flush DNS cache'; Reboot = $false
    Check = { param($S) ('Free {0} GB ({1}%)' -f $S.FreeGB, $S.FreePct) }
    Rec   = { param($S, $P) if ($S.FreePct -lt 20) { @{ On = $true; Why = "Only $($S.FreePct)% free on $($env:SystemDrive)" } } else { @{ On = $true; Why = 'Quick housekeeping, safe' } } }
    Apply = {
        $drv = $env:SystemDrive.Substring(0, 1)
        $before = (Get-PSDrive $drv).Free
        foreach ($d in @($env:TEMP, "$env:windir\Temp")) {
            Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
        }
        ipconfig /flushdns 2>&1 | Out-Null
        $after = (Get-PSDrive $drv).Free
        Write-Log ('  - Freed {0:N0} MB' -f [math]::Max(0, ($after - $before) / 1MB))
    }
}

# ---------------------------------------------------------- analysis ----
function Get-EncoderAdvice($S) {
    $v = if ($S.MainGPU) { $S.MainGPU.Vendor } else { '' }
    switch ($v) {
        'NVIDIA' { return 'NVIDIA NVENC (H.264; AV1 on RTX 40/50 if your platform accepts it)' }
        'AMD'    { return 'AMD hardware encoder (AMF / "AMD HW H.264")' }
        'Intel'  { return 'Intel QuickSync (QSV H.264)' }
        default  { return 'x264 with preset "veryfast" (no hardware encoder found)' }
    }
}

function Format-SystemInfo($S) {
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add('=== SYSTEM ===')
    $L.Add(('OS        : {0} {1} (build {2}.{3})' -f $S.OSName, $S.Release, $S.Build, $S.UBR))
    $L.Add(('Machine   : {0}    Uptime {1}d {2}h' -f $(if ($S.IsLaptop) { $(if ($S.OnBattery) { 'Laptop (ON BATTERY)' } else { 'Laptop (plugged in)' }) } else { 'Desktop' }), $S.Uptime.Days, $S.Uptime.Hours))
    $L.Add(('PC class  : {0}   (score {1}/10)' -f $S.Tier, $S.TierScore))
    $L.Add('')
    $L.Add('=== CPU ===')
    $L.Add(('Model     : {0}' -f $S.CPU))
    $L.Add(('Cores     : {0} cores / {1} threads   base {2} MHz   load {3}%' -f $S.Cores, $S.Threads, $S.CpuMHz, $S.CpuLoad))
    $L.Add('')
    $L.Add('=== MEMORY ===')
    $L.Add(('Installed : {0} GB  ({1} module(s), {2} {3} MHz)   used {4}%' -f $S.RamGB, $S.RamModules, $S.RamType, $S.RamSpeed, $S.RamUsedPct))
    $L.Add(('Pagefile  : {0}, {1} MB' -f $(if ($S.PagefileAuto) { 'System managed' } else { 'Manual' }), $S.PagefileMB))
    $L.Add('')
    $L.Add('=== GPU / DISPLAY ===')
    $i = 1
    foreach ($g in $S.GPUs) {
        $dd = ''; if ($g.DriverDate) { $dd = '{0:yyyy-MM-dd}' -f $g.DriverDate }
        $L.Add(('[{0}] {1}  {2} GB VRAM' -f $i, $g.Name, $g.VRAM))
        $L.Add(('    Driver {0} ({1})' -f $g.Driver, $dd))
        if ($g.Hz -gt 0) { $L.Add(('    Display {0} @ {1} Hz' -f $g.Res, $g.Hz)) }
        $i++
    }
    $L.Add('')
    $L.Add('=== STORAGE ===')
    $L.Add(('{0}        : {1}   free {2} GB of {3} GB ({4}%)' -f $env:SystemDrive, $S.SysDiskType, $S.FreeGB, $S.TotalGB, $S.FreePct))
    $L.Add('')
    $L.Add('=== CURRENT SETTINGS ===')
    $L.Add(('Power plan: {0}' -f $S.PowerName))
    foreach ($t in $script:Tweaks) {
        if ($t.Id -in 'GameMode', 'GameDVR', 'HAGS', 'SysMain', 'PowerThrottling') {
            $st = ''; try { $st = [string](& $t.Check $S) } catch {}
            $L.Add(('{0,-10}: {1}' -f $t.Id, $st))
        }
    }
    $L.Add(('Startup   : {0} programs launch with Windows' -f $S.StartupCount))
    return ($L -join "`r`n")
}

function Get-Analysis($S, $Scan, [string]$P) {
    $L = New-Object System.Collections.Generic.List[string]
    $games    = @($Scan | Where-Object { $_.Category -eq 'Game' })
    $maybe    = @($Scan | Where-Object { $_.Category -eq 'Game?' })
    $streams  = @($Scan | Where-Object { $_.Category -eq 'Streaming' })
    $browsers = @($Scan | Where-Object { $_.Category -eq 'Browser' })
    $bg       = @($Scan | Where-Object { $_.Category -eq 'Background' })
    $gpuTot   = Get-GpuTotal

    $L.Add("=== WHAT IS RUNNING NOW ===")
    foreach ($g in $games) {
        $L.Add(('[GAME]   {0} (PID {1})  CPU {2}%  GPU {3}%  RAM {4} MB  priority {5}' -f $g.Name, $g.Id, $g.CPU, $g.GPU, $g.RAM, $g.Priority))
    }
    foreach ($g in $maybe) {
        $L.Add(('[GAME?]  {0} (PID {1}) is using {2}% GPU - probably a game' -f $g.Name, $g.Id, $g.GPU))
    }
    if (-not $games -and -not $maybe) {
        $L.Add('[i] No game detected. Start your game, alt-tab here and press "Rescan"')
        $L.Add('    so NightFrame can measure it and tune for it.')
    }
    foreach ($sp in $streams) {
        $L.Add(('[STREAM] {0} (PID {1})  CPU {2}%  GPU {3}%  RAM {4} MB' -f $sp.Name, $sp.Id, $sp.CPU, $sp.GPU, $sp.RAM))
    }
    $L.Add('')

    $L.Add('=== BOTTLENECK CHECK ===')
    $L.Add(('CPU {0}%   GPU(3D) {1}%   RAM {2}% used' -f $S.CpuLoad, $gpuTot, $S.RamUsedPct))
    if ($games -or $maybe) {
        if ($gpuTot -ge 90) {
            $L.Add('[!] GPU-bound: the graphics card is maxed out.')
            $L.Add('    -> Lower resolution scale / shadows / volumetrics, or enable DLSS / FSR / XeSS.')
        } elseif ($S.CpuLoad -ge 85) {
            $L.Add('[!] CPU-bound: the processor is the limit.')
            $L.Add('    -> Lower view distance / crowd / physics, close background apps, cap FPS a bit below your average.')
        } elseif ($gpuTot -lt 60 -and $S.CpuLoad -lt 60) {
            $L.Add('[i] Neither CPU nor GPU is maxed: likely an FPS cap / V-Sync, or one CPU thread is the limit.')
        } else {
            $L.Add('[OK] Load looks balanced.')
        }
    }
    if ($S.RamUsedPct -ge 80) { $L.Add(('[!] RAM is {0}% full - expect stutter. Close apps listed below.' -f $S.RamUsedPct)) }
    $bRam = ($browsers | Measure-Object RAM -Sum).Sum
    if ($bRam -ge 1500) { $L.Add(('[!] Browsers are using {0:N0} MB RAM - close them while gaming.' -f $bRam)) }
    $heavy = @($bg + $browsers | Sort-Object RAM -Descending | Select-Object -First 5)
    if ($heavy.Count) {
        $L.Add('[i] Heaviest background apps: ' + (($heavy | ForEach-Object { '{0} ({1} MB)' -f $_.Name, $_.RAM }) -join ', '))
    }
    $L.Add('')

    $all = @($games + $maybe)
    $isFps    = [bool]($all | Where-Object { $_.Name -match $script:FpsRx })
    $isFiveM  = [bool]($all | Where-Object { $_.Name -match $script:FiveMRx })
    $isRacing = [bool]($all | Where-Object { $_.Name -match $script:RacingRx })
    $maxHz = ($S.GPUs | Measure-Object Hz -Maximum).Maximum
    $vend = if ($S.MainGPU) { $S.MainGPU.Vendor } else { '' }
    $L.Add('=== HIGH-FPS / LOW-LATENCY TIPS ===')
    if ($maxHz -ge 120) { $L.Add(('[i] Monitor runs at {0} Hz - aim for FPS at or above {0} in competitive games.' -f $maxHz)) }
    if ($vend -eq 'AMD') {
        $L.Add('[TIP] AMD Adrenalin > Gaming > Graphics: Radeon Anti-Lag ON, Radeon Chill OFF, Radeon Boost OFF, FreeSync ON.')
        $L.Add('[TIP] BIOS: enable Smart Access Memory / Resizable BAR (a few % more FPS on Radeon).')
    } elseif ($vend -eq 'NVIDIA') {
        $L.Add('[TIP] Use NVIDIA Reflex (On + Boost) in-game; Control Panel: Power management = Prefer maximum performance, G-SYNC ON.')
    }
    $L.Add('[TIP] Fullscreen (exclusive) = lowest input lag; switch to Borderless if the game crashes on Alt+Tab or with overlays.')
    if ($isFps) {
        $L.Add('[FPS] Competitive shooter detected:')
        $L.Add('      -> Low shadows / effects / post-processing, keep textures to your VRAM, motion blur OFF.')
        $L.Add('      -> With FreeSync/G-SYNC cap FPS ~3 below refresh; without it, run uncapped for lowest latency.')
        $L.Add('      -> Mouse acceleration OFF (Tweaks tab), use the in-game low-latency option (Anti-Lag 2 / Reflex).')
    }
    if ($isFiveM) {
        $L.Add('[FiveM] FiveM / GTA V detected - press "Optimize for FiveM" (top right) for the full FiveM setup:')
        $L.Add('      -> FiveM is mostly CPU-bound in busy areas: lower Population Density/Variety and Extended Distance Scaling.')
        $L.Add('      -> Preset COMPETITIVE for most PCs, EXTREME for entry-level PCs or pure PvP.')
        $L.Add('      -> Grass Quality and Shadow Quality = Normal/High, not Ultra; MSAA OFF (use FXAA).')
        $L.Add('      -> In-game: Mouse Input Method = Raw Input, Audio Output = Headphones.')
        $L.Add('      -> Extended Texture Budget: keep default unless textures fail to load. Turn off Discord / GPU overlays.')
        $L.Add('      -> Stutter after server/game updates: Optimize for FiveM > Clear FiveM cache (game files are kept).')
        $L.Add('      -> Fewer heavy server mods / graphics packs = much more stable frametime.')
    }
    $rsFound = @()
    try { $rsFound = @(Find-ReShade) } catch {}
    $curWinOv = $null
    try { if (Test-Path -LiteralPath $script:FiveMSettings) { $curWinOv = Get-XmlValue ([IO.File]::ReadAllText($script:FiveMSettings)) 'Windowed' } } catch {}
    foreach ($h in $rsFound) {
        if ($h.Loaded) {
            $L.Add('[i] ' + (Get-ReShadeLabel $h) + ' is loaded by FiveM from ' + $h.Folder)
            if ($curWinOv -eq '0') { $L.Add('[i] ReShade + Fullscreen: if it crashes at d3d11/dxgi on Alt+Tab, try Borderless') }
        } else {
            $L.Add('[i] Leftover ' + (Get-ReShadeLabel $h) + ' in the GTA V folder ' + $h.Folder + ' - FiveM does not load it (single-player GTA V only).')
        }
    }
    try {
        $fxOv = Get-FiveMClientFacts
        if ($null -ne $curWinOv -and $fxOv.ScreenType) {
            $names = @{ '0' = 'Fullscreen'; '1' = 'Windowed'; '2' = 'Borderless' }
            $t = ('[i] Screen type: gta5_settings.xml Windowed={0} ({1}), fivem.cfg profile_vidScreenType={2} ({3})' -f $curWinOv, $names[$curWinOv], $fxOv.ScreenType, $names[$fxOv.ScreenType])
            if ($curWinOv -ne $fxOv.ScreenType) { $t += ' - they differ: the mode the game opens in shows which file it uses' }
            $L.Add($t)
        }
    } catch {}
    $dr = $null
    try { $dr = Get-FiveMDrift } catch {}
    if ($dr -and $dr.Diff.Count) {
        $L.Add(('[i] Changed in-game since the NightFrame {0} preset ({1}): ' -f $dr.Preset, $dr.Time) + (($dr.Diff | ForEach-Object { '{0} {1} -> {2}' -f $_.Name, $_.Set, $_.Now }) -join ', '))
    } elseif ($dr) {
        $L.Add(('[OK] FiveM settings still match the NightFrame {0} preset ({1}).' -f $dr.Preset, $dr.Time))
    }
    if ($isRacing) {
        $L.Add('[RACE] Racing game detected:')
        $L.Add('      -> Steady frametime matters more than peak FPS: set an FPS cap you can hold everywhere (e.g. 3 below refresh).')
        $L.Add('      -> Lower Mirrors, Crowd and Reflections first - big FPS gain, small visual loss.')
        $L.Add('      -> Wheel users: keep the wheel software, but close other RGB/peripheral apps.')
    }
    $L.Add('')
    $L.Add('=== INPUT LATENCY (mouse / keyboard) ===')
    $periph = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(LGHUB|lghub_agent|lghub_system_tray|iCUE|Razer.*|SynapseService|SteelSeriesGG.*|SteelSeriesEngine.*|Wootility.*|HyperX.*|ROG.*Armoury.*|ArmouryCrate.*)$' } | Select-Object -ExpandProperty ProcessName -Unique)
    if ($periph.Count) { $L.Add('[TIP] Mouse/keyboard software running (' + ($periph -join ', ') + '): set polling rate to 1000 Hz or higher there.') }
    else { $L.Add('[TIP] Set mouse and keyboard polling rate to 1000 Hz or higher in their own software.') }
    $L.Add('[TIP] Plug mouse/keyboard straight into the rear motherboard USB ports, not a hub or front panel.')
    $L.Add('[TIP] Enable "Raw input" in game and set sensitivity in-game / with mouse DPI, not in Windows.')
    $L.Add('[TIP] Biggest input-lag win: high FPS + Fullscreen + Anti-Lag/Reflex + FPS cap ~3 below refresh with FreeSync/G-SYNC.')
    $L.Add('[i] Tweaks tab: "Input lag" items (USB power saving, keyboard repeat, Sticky/Filter Keys) are recommended.')
    if ($S.CPU -match 'i[579]-1[34]\d{3}') {
        $L.Add('[!] Intel 13th/14th gen CPU: keep the BIOS updated with Intel''s latest microcode (fixes the known instability issue).')
    }
    $L.Add('')

    $L.Add('=== HARDWARE & WINDOWS ===')
    try {
        $sv = @{}
        foreach ($n in @('wuauserv', 'SecurityHealthService')) { $sv[$n] = [int](Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Services\$n" 'Start' 3) }
        $aee = @(Get-CimInstance Win32_Service -Filter "DisplayName='AMD External Events Utility'" -ErrorAction SilentlyContinue)
        if ($aee.Count -and $aee[0].StartMode -eq 'Disabled') { $L.Add('[!] AMD External Events Utility is DISABLED - FreeSync and fullscreen games can misbehave. Services tab > re-enable it.') }
        if ($sv['wuauserv'] -eq 4) { $L.Add('[!] Windows Update service is disabled - no security fixes. NightFrame does not change it; turn it back on in services.msc when you can.') }
        if ($sv['SecurityHealthService'] -eq 4) { $L.Add('[!] Windows Security Service is disabled - Windows Security cannot report problems.') }
    } catch {}
    $L.Add('[i] Services tab: background services that can be set to Manual / Disabled, with their CPU and RAM use.')
    if ($S.Build -ge 22000) { $L.Add('[OK] Windows 11 - every tweak is supported (hybrid CPUs are handled by Thread Director).') }
    elseif ($S.Build -lt 19041) { $L.Add('[!] Old Windows 10 build - update to 22H2 for HAGS and the newest scheduler fixes.') }
    else { $L.Add('[OK] Windows 10 - every tweak is supported.') }
    $L.Add(('[i] PC class: {0} (score {1}/10) - recommendations and the FiveM preset are scaled to it.' -f $S.Tier, $S.TierScore))
    if ($S.OnBattery) { $L.Add('[!] Running on battery - plug in the charger: Windows limits CPU and GPU on battery.') }
    if ($S.HybridGfx) { $L.Add('[TIP] Two GPUs found: use "High-perf GPU" (Processes tab) on games so they never run on the integrated GPU.') }
    if ($S.Tier -eq 'Entry') {
        $L.Add('[TIP] Entry-level PC: use FSR / resolution scale 75-85%, close every background app, FiveM preset EXTREME.')
    }
    if ($S.VBS) { $L.Add('[i] Memory Integrity / VBS is on. It is a security feature that can cost a few % FPS in some games - NightFrame leaves it on.') }
    if ($S.IsLaptop -and -not $S.OnBattery -and -not $S.HybridGfx) {
        $L.Add('[i] Laptop: always game on the charger, and use "High-perf GPU" (Processes tab) so games run on the dedicated GPU.')
    }
    foreach ($g in $S.GPUs) {
        if ($g.Hz -gt 0 -and $g.Hz -le 60 -and $g.MaxHz -gt 75) {
            $L.Add(('[!] Display runs at {0} Hz but the adapter reports up to {1} Hz - check Display settings > Advanced display.' -f $g.Hz, $g.MaxHz))
        }
    }
    if ($S.MainGPU -and $S.MainGPU.DriverDate) {
        $age = ((Get-Date) - $S.MainGPU.DriverDate).Days
        if ($age -gt 180) { $L.Add(('[!] GPU driver is {0} days old - install the latest {1} driver.' -f $age, $S.MainGPU.Vendor)) }
        else { $L.Add('[OK] GPU driver is recent.') }
    }
    if ($S.RamModules -eq 1) { $L.Add('[!] Only 1 RAM module = single-channel. A matching second stick (dual-channel) can raise FPS noticeably.') }
    if (($S.RamType -eq 'DDR4' -and $S.RamSpeed -and $S.RamSpeed -le 2666) -or ($S.RamType -eq 'DDR5' -and $S.RamSpeed -and $S.RamSpeed -le 4800)) {
        $L.Add(('[TIP] RAM runs at {0} MHz - if your kit is rated higher, enable XMP/EXPO/DOCP in BIOS.' -f $S.RamSpeed))
    }
    if ($S.RamGB -lt 16) { $L.Add(('[i] {0} GB RAM - 16 GB is the comfortable minimum for gaming + streaming.' -f $S.RamGB)) }
    if (-not $S.PagefileAuto -and $S.PagefileMB -lt 2048) { $L.Add('[!] Pagefile is small/disabled - set it back to "System managed" to avoid crashes.') }
    if ($S.SysSSD -eq $false) { $L.Add('[!] Windows is on an HDD - moving Windows and games to an SSD is the biggest upgrade for load times and stutter.') }
    if ($S.FreePct -lt 15) { $L.Add(('[!] Only {0}% free on {1} - keep at least 15-20% free.' -f $S.FreePct, $env:SystemDrive)) }
    if ($S.StartupCount -gt 10) { $L.Add(('[TIP] {0} startup programs - disable unneeded ones ("Startup apps" button).' -f $S.StartupCount)) }
    if ($S.Uptime.TotalDays -gt 3) { $L.Add(('[TIP] PC has been up {0} days - a restart clears leaks and pending updates.' -f $S.Uptime.Days)) }
    if ($S.MainGPU -and $S.MainGPU.VRAM -gt 0 -and $S.MainGPU.VRAM -lt 6) { $L.Add(('[i] {0} GB VRAM - keep texture quality at Medium to avoid stutter.' -f $S.MainGPU.VRAM)) }

    if ($P -ne 'Gaming') {
        $L.Add('')
        $L.Add('=== STREAMING SETUP (OBS / Streamlabs) ===')
        $L.Add('[TIP] Encoder: ' + (Get-EncoderAdvice $S))
        if ($S.Threads -le 6) { $L.Add(('[!] {0} CPU threads - do NOT use x264 while gaming; use the hardware encoder above.' -f $S.Threads)) }
        $L.Add('[TIP] Run OBS as administrator (it then gets GPU priority over the game).')
        $L.Add('[TIP] OBS > Settings > Advanced > Process priority: "Above normal".')
        $L.Add('[TIP] Bitrate: follow your platform''s recommendation and stay under ~70% of your upload speed.')
        $L.Add('[TIP] Cap game FPS slightly below your monitor/stream rate so the GPU keeps headroom for encoding.')
        if (-not $streams) { $L.Add('[i] No streaming app is running right now - start OBS and Rescan to tune it.') }
    }
    return ($L -join "`r`n")
}

# --------------------------------------------------------------- help ----
$script:HelpHtml = @'
<!DOCTYPE html>
<html><head><meta charset="utf-8"><meta http-equiv="X-UA-Compatible" content="IE=edge">
<style>
  html,body{margin:0;padding:0;background:#16181d;color:#e8eaee;font-family:"Leelawadee UI","Segoe UI",Tahoma,sans-serif;font-size:14px;line-height:1.6}
  .wrap{max-width:980px;margin:0 auto;padding:22px 26px 40px}
  .hero{background:linear-gradient(135deg,#1f2a44 0%,#11131a 70%);border:1px solid #2a3350;border-radius:14px;padding:22px 26px;margin-bottom:22px}
  .hero table{border:0;margin:0}.hero td{border:0;padding:0;vertical-align:middle}
  .brand{font-family:"Segoe UI Black","Segoe UI",sans-serif;font-size:30px;letter-spacing:3px;color:#00b4ff;line-height:1.1}
  .tag{color:#9aa3b5;font-size:13px;letter-spacing:2px}
  .tag b{color:#ff8c28}
  h2{font-family:"Segoe UI Semibold","Leelawadee UI",sans-serif;color:#00b4ff;font-size:19px;margin:30px 0 10px;padding-bottom:6px;border-bottom:1px solid #2a2f3a}
  h2 .n{display:inline-block;background:#00b4ff;color:#0b0d12;border-radius:6px;padding:0 9px;margin-right:10px;font-size:15px}
  h3{color:#ffb469;font-size:15px;margin:18px 0 6px}
  .card{background:#20232b;border:1px solid #2c313d;border-radius:10px;padding:14px 18px;margin:10px 0}
  .steps td{vertical-align:top;border:0;padding:6px 10px 6px 0}
  .num{display:inline-block;width:30px;height:30px;line-height:30px;text-align:center;border-radius:50%;background:#ff8c28;color:#111;font-weight:bold}
  table.t{width:100%;border-collapse:collapse;margin:8px 0}
  table.t th{background:#262a33;color:#9fd8ff;text-align:left;padding:8px 10px;font-weight:600;border-bottom:2px solid #00b4ff}
  table.t td{padding:7px 10px;border-bottom:1px solid #2a2f3a;vertical-align:top}
  table.t tr:hover td{background:#1d2027}
  .b{display:inline-block;border-radius:5px;padding:0 7px;font-size:12px;font-weight:bold;letter-spacing:.5px}
  .bg{background:#1f4d33;color:#62e08c}.bb{background:#173a52;color:#7cd0ff}.bo{background:#55331a;color:#ffb469}.bx{background:#3a3d46;color:#c3c8d2}.br{background:#5a1f24;color:#ff8a8a}
  .key{display:inline-block;background:#2b303b;border:1px solid #444b59;border-bottom-width:3px;border-radius:5px;padding:0 7px;font-family:Consolas,monospace;font-size:12px;color:#fff}
  .tip{border-left:4px solid #00b4ff;background:#18222e;padding:10px 14px;border-radius:0 8px 8px 0;margin:10px 0}
  .warn{border-left:4px solid #ff8c28;background:#2a2017;padding:10px 14px;border-radius:0 8px 8px 0;margin:10px 0}
  .fivem{background:linear-gradient(135deg,#3a2414 0%,#1a1410 80%);border:1px solid #6b3f1c;border-radius:12px;padding:16px 20px;margin:12px 0}
  .fivem .title{font-family:"Segoe UI Black",sans-serif;color:#ff8c28;font-size:18px;letter-spacing:1px}
  code{font-family:Consolas,monospace;background:#262a33;color:#ffd28c;padding:1px 6px;border-radius:4px;font-size:12.5px}
  ul{margin:6px 0 6px 20px;padding:0}li{margin:3px 0}
  .muted{color:#8a93a6;font-size:12.5px}
  .foot{margin-top:34px;padding-top:14px;border-top:1px solid #2a2f3a;color:#8a93a6;font-size:12.5px;text-align:center}
</style></head><body><div class="wrap">

<div class="hero"><table><tr>
<td style="padding-right:18px">
<svg width="72" height="72" viewBox="0 0 100 100">
 <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#22283a"/><stop offset="1" stop-color="#08090e"/></linearGradient></defs>
 <rect x="0" y="0" width="100" height="100" rx="24" fill="url(#g)"/>
 <circle cx="50" cy="50" r="29" fill="none" stroke="#00beff" stroke-width="7.5"/>
 <g stroke="#00beff" stroke-width="7.5"><line x1="50" y1="10" x2="50" y2="33"/><line x1="50" y1="90" x2="50" y2="67"/><line x1="10" y1="50" x2="33" y2="50"/><line x1="90" y1="50" x2="67" y2="50"/></g>
 <polygon points="50,38 62,50 50,62 38,50" fill="#ff8c28"/>
</svg></td>
<td><div class="brand">NIGHTFRAME</div>
<div class="tag">GAME PERFORMANCE SUITE &nbsp;|&nbsp; v{{VER}} &nbsp;|&nbsp; CREATED BY <b>{{AUTHOR}}</b></div>
<div style="margin-top:8px;color:#c3c8d2">ปรับจูน Windows 10 / 11 ให้เล่นเกมลื่น เฟรมสูง input lag ต่ำ ทุกสเปก ทุกเครื่อง พร้อมโหมดเฉพาะ FiveM ทุกการเปลี่ยนแปลงคืนค่าได้ 100%</div></td>
</tr></table></div>

<h2><span class="n">1</span>เริ่มต้นใน 60 วินาที</h2>
<div class="card"><table class="steps">
<tr><td><span class="num">1</span></td><td><b>เปิดเกม</b> (และ OBS ถ้าจะสตรีม) ค้างไว้ แล้ว <span class="key">Alt</span>+<span class="key">Tab</span> กลับมาที่ NightFrame กด <b>Rescan</b></td></tr>
<tr><td><span class="num">2</span></td><td>เลือก <b>Profile</b>: <span class="b bb">Gaming</span> หรือ <span class="b bo">Gaming + Streaming</span> (ถ้าเจอ OBS โปรแกรมเลือกให้เอง)</td></tr>
<tr><td><span class="num">3</span></td><td>เล่น FiveM กด <span class="b bo">Optimize for FiveM</span> &nbsp;·&nbsp; เกมอื่นกด <span class="b bb">One-click optimize</span> แล้ว <b>รีสตาร์ทเครื่อง 1 ครั้ง</b></td></tr>
</table></div>
<div class="tip"><b>ทุกครั้งที่เล่น:</b> เปิดเกม → แท็บ <b>Running processes</b> → กด <b>Auto-boost detected</b> (priority และการล็อกคอร์จะหายเมื่อปิดเกม) หรือกด <b>Make priority permanent</b> ครั้งเดียวจบ</div>

<h2><span class="n">2</span>ปุ่มหลักด้านบน</h2>
<table class="t">
<tr><th style="width:190px">ปุ่ม</th><th>ทำอะไร</th></tr>
<tr><td><b>Profile</b></td><td><span class="b bb">Gaming</span> เน้นเกมล้วน &nbsp; <span class="b bo">Gaming + Streaming</span> ให้ OBS ได้ priority สูงกว่าเกมเล็กน้อย สตรีมไม่เฟรมตก</td></tr>
<tr><td><b>Rescan</b></td><td>สแกนเครื่องและโปรแกรมที่รันอยู่ใหม่ วัด CPU / GPU / RAM จริง</td></tr>
<tr><td><b>One-click optimize</b></td><td>ทำทุกรายการที่แนะนำสำหรับเครื่องนี้ + boost เกมและ OBS ที่เปิดอยู่</td></tr>
<tr><td><b>Optimize for FiveM</b></td><td>ชุดปรับจูนเต็มรูปแบบสำหรับ FiveM (ดูหัวข้อ 3)</td></tr>
<tr><td><b>Restore all</b></td><td>คืนค่าทุกอย่างที่ NightFrame เคยเปลี่ยน รวมไฟล์กราฟิก FiveM</td></tr>
</table>

<h2><span class="n">3</span>Optimize for FiveM</h2>
<div class="fivem"><div class="title">ภาพลื่น · เฟรมนิ่ง · ตีมันไม่มีสะดุด</div>
เขียนค่ากราฟิกลง <code>%APPDATA%\CitizenFX\gta5_settings.xml</code> โดยสำรองไฟล์เดิมไว้ทุกครั้ง ทุก preset ตั้ง <b>Screen mode</b> ตามที่เลือก (Fullscreen = input lag ต่ำสุด · Borderless = เสถียรที่สุด · ค่าเริ่มต้นในหน้าต่างคือโหมดที่คุณใช้อยู่) และแก้ <code>profile_vidScreenType</code> ใน <code>fivem.cfg</code> ให้ตรงกันด้วย (ถ้าไม่มีบรรทัดนี้จะไม่เพิ่มเอง · แท็บ Overview แสดงค่าจากทั้งสองไฟล์ให้เทียบได้), <b>ปิด V-Sync</b>, <b>refresh rate เต็มจอ</b> และ <b>texture สูงตาม VRAM</b> (texture ไม่กิน FPS แต่ทำให้มองเห็นคู่ต่อสู้ชัด)</div>
<table class="t">
<tr><th style="width:150px">Preset</th><th>เหมาะกับ</th><th>สิ่งที่ปรับ</th></tr>
<tr><td><span class="b bg">STAR (DARUMA)</span></td><td>ค่าเริ่มต้นตั้งแต่ v2.9 · PvP / ตีกัน</td><td>ค่าจากไฟล์โปร Setting STAR: เงา น้ำ shader สะท้อนแสง ต่ำกว่าค่าต่ำสุดในเกม, ระยะมองเห็นและคน/รถต่ำสุด, texture ชัดตาม VRAM, PostFX Very High · ปรับเฉพาะรีเฟรชเรตจอ / โหมดจอ / VRAM ให้ตรงเครื่องคุณ</td></tr>
<tr><td><span class="b br">EXTREME</span></td><td>PvP ล้วน, เครื่องสเปกต่ำ (เลือกให้อัตโนมัติถ้าเป็นเครื่อง Entry)</td><td>ไม่มีหญ้า, เงา/เอฟเฟกต์ต่ำสุด, ระยะมองเห็นและคน/รถน้อยสุด, shader ต่ำ</td></tr>
<tr><td><span class="b bb">COMPETITIVE</span></td><td>เครื่องส่วนใหญ่ (แนะนำ)</td><td>เฟรมสูงมาก มองเห็นชัดตอนตี ไม่มีหญ้าบังตัว ภาพยังไม่แบน</td></tr>
<tr><td><span class="b bx">BALANCED</span></td><td>RP, ขับรถชมเมือง, สตรีม</td><td>เฟรมสูงแต่ภาพยังสวย เงาและแสงระดับ High</td></tr>
</table>
<h3>ตัวเลือกอื่นในหน้าต่าง FiveM</h3>
<ul>
<li><b>Windows gaming tweaks</b> — ทำทุกรายการที่แนะนำ รวมชุดลด input lag</li>
<li><b>Clear FiveM cache</b> — ใช้เฉพาะเมื่อเริ่มกระตุกหรือ texture หายหลังอัปเดต (การล้าง cache บ่อยๆ ไม่ได้เพิ่ม FPS) · เก็บไฟล์เกมไว้ ไม่ต้องโหลดใหม่</li>
<li><b>High priority</b> — FiveM เปิดด้วย priority สูงทุกครั้ง</li>
<li><b>Fastest cores</b> — Intel รุ่น 12–14 บน Windows 10: ล็อกเกมไว้ที่ P-core · AMD Ryzen 9 X3D: ล็อกไว้ที่ CCD ที่มี 3D V-Cache</li>
<li><b>High-performance GPU</b> — ติ๊กให้เองเฉพาะเครื่องที่มีการ์ดจอ 2 ตัว (การ์ดในตัว CPU + การ์ดแยก) · เครื่องที่มีการ์ดจอตัวเดียวจะปิดตัวเลือกนี้และข้ามไป เพราะไม่มีอะไรให้เลือก</li>
<li><b>Low-VRAM texture fix</b> — การ์ดจอ 4 GB หรือน้อยกว่า: จำกัด texture รถไว้ที่ 512 ด้วยค่าทางการของ FiveM (<code>str_maxVehicleTextureRes</code>) ลดอาการ texture หาย</li>
<li><b>Keep my in-game tweaks</b> — ติ๊กให้เองเมื่อค่าในไฟล์ต่างจาก preset · ค่าที่คุณปรับเองในเกม (เช่น Screen mode, Aniso, FXAA, MSAA, Texture) จะ<b>ไม่ถูกแตะ</b> แก้เฉพาะค่าที่ยังไม่ได้ปรับ · ถ้า NightFrame ยังไม่เคยเขียน preset มาก่อน ทุกค่าที่ต่างจาก preset นับเป็นของคุณ · เอาติ๊กออกเมื่ออยากใช้ preset เต็มๆ</li>
<li><b>Temporarily disable ReShade</b> (ไม่ติ๊กไว้ก่อน) — แสดงชื่อ เวอร์ชัน และ preset ของ ReShade ที่ FiveM โหลดจากโฟลเดอร์ <code>FiveM.app\plugins</code> · ติ๊กแล้วไฟล์จะถูกย้ายไป <code>C:\ProgramData\NightFrame\Backups\ReShade_&lt;วันเวลา&gt;</code> (ไม่ลบ) · Restore all ย้ายกลับ · ใช้ทดสอบว่า crash ที่ <code>d3d11.dll</code> / <code>dxgi.dll</code> มาจาก ReShade ไหม · ไม่แตะ mod อื่น</li>
<li><b>ReShade ในโฟลเดอร์ GTA V</b> — FiveM ไม่โหลดไฟล์นี้ (ใช้กับ GTA V โหมดเนื้อเรื่องเท่านั้น) โปรแกรมแค่แจ้งว่าเป็นไฟล์ค้าง ไม่ย้ายให้</li>
<li><b>Defender exclusion</b> (ไม่ติ๊กไว้ก่อน) — ให้ Windows Defender ข้ามโฟลเดอร์ cache ของ FiveM ลดอาการสะดุดตอนโหลดของ แลกกับการป้องกันที่ลดลงเล็กน้อย</li>
<li><b>Close background apps</b> — ปิดเบราว์เซอร์และ launcher อื่น (ถามก่อน, ไม่ปิด Steam / Discord / OBS)</li>
</ul>
<p>ถ้าเครื่องเป็น <span class="b bg">High-end</span> แล้วเลือก EXTREME จะมีบรรทัด [i] บอกว่า COMPETITIVE ภาพชัดกว่าแต่ FPS ใกล้เคียงกัน · ถ้าใช้ ReShade กับ Fullscreen จะมีบรรทัด [i] เดียว: ถ้าล่มที่ d3d11/dxgi ตอน Alt+Tab ให้ลอง Borderless (ReShade + Fullscreen ใช้ได้ปกติถ้าไดรเวอร์ใหม่และปิด overlay แล้ว)</p>
<p>เมื่อทำเสร็จ จะมีหน้าต่าง <b>FiveM checklist</b> ที่คำนวณจากเครื่องคุณ: Screen Type ที่เลือก, ค่า Extended Texture Budget ตาม VRAM, ค่าล็อก FPS ตาม Hz ของจอ, การตั้งค่าในไดรเวอร์ NVIDIA / AMD / Intel, overlay ที่กำลังเปิดอยู่ และค่าใน FiveM client (Update channel, <code>cl_draw*</code>, <code>nui_enableDevtools</code>) และเตือนให้ตั้ง Anti-Lag / FreeSync ใน Adrenalin ใหม่หลังอัปเดตไดรเวอร์หรือ Factory Reset กด <b>Copy to clipboard</b> เพื่อเก็บไว้ได้</p>
<h3>ปุ่ม Crash check</h3>
<p>อยู่ในหน้าต่าง Optimize for FiveM · <b>อ่านอย่างเดียว ไม่แก้ไฟล์</b> · อ่าน crash ล่าสุดใน <code>FiveM.app\crashes</code> และ log ล่าสุดใน <code>FiveM.app\logs</code> แล้วสรุปว่าล่มที่ module ไหน + offset (เช่น <code>d3d11.dll+199EEF</code>), ภายใน 30 วินาทีก่อนล่มมี <code>Changing video mode</code> (สลับโหมดจอ) ไหม, มี <code>Loaded graphics mod</code> (เช่น ReShade) ไหม และวันนี้ล่มไปกี่ครั้ง แล้วแนะนำวิธีแก้ตามที่เจอ · ถ้าไม่มี crash จะขึ้นว่า <b>No FiveM crash found</b></p>
<h3>ตรวจค่าที่ถูกเปลี่ยน</h3>
<p>หลังเขียน preset โปรแกรมบันทึกค่าไว้ที่ <code>Backups\fivem_preset_last.json</code> ทุกครั้งที่ Rescan จะเทียบกับไฟล์จริง แล้วแสดงในแท็บ Overview เป็นข้อมูล [i] ว่าปรับในเกมแล้ว เช่น <code>ShadowQuality 1 -&gt; 2</code> (ไม่ใช่คำเตือน) · ครั้งต่อไปถ้าติ๊ก Keep my in-game tweaks ค่าพวกนี้จะไม่ถูกเขียนทับ</p>
<ul>
</ul>
<div class="tip"><b>ตั้งค่าในเกมสำหรับสาย PvP</b> (Esc → Settings)
<ul>
<li>Keyboard / Mouse → <b>Mouse Input Method: Raw Input</b> (เล็งแม่น ไม่มี acceleration)</li>
<li>Audio → <b>Output: Headphones</b> (ได้ยินทิศทางเสียงฝีเท้าและปืนชัด)</li>
<li>Display → <b>Motion Blur: Off</b></li>
<li>Advanced → <b>Extended Texture Budget</b>: ปล่อยค่าเดิมไว้ เพิ่มเฉพาะเมื่อ texture โหลดไม่ขึ้น (ค่าสูงเกินทำให้หน่วยความจำตึงและกระตุก)</li>
<li>Advanced → <b>High Detail Streaming While Flying: Off</b></li>
<li>ปิด overlay ที่ฝังตัวเข้าเกมระหว่างเล่น: Steam, Discord, Medal, Overwolf, DisplayFusion (Compatibility → เพิ่ม <code>FiveM_bXXXX_GTAProcess.exe</code> → Disable Application Hooks), MSI Afterburner / RTSS, Radeon Software, NVIDIA · checklist บอกวิธีปิดเฉพาะตัวที่กำลังเปิดอยู่</li>
<li>Update channel <b>canary</b> เสถียรน้อยกว่า Release ถ้าล่มบ่อยให้เปลี่ยนที่ FiveM Settings → Game → Update Channel (NightFrame ไม่แก้ให้)</li>
<li>เปิด <code>cl_draw*</code> หลายตัวพร้อมกันกิน CPU เล็กน้อย ใช้แค่ <code>cl_drawFPS</code> ก็พอ · ปิด <code>nui_enableDevtools</code> ได้ถ้าไม่ได้ทำ resource</li>
<li>หลังอัปเดตไดรเวอร์การ์ดจอหรือ Factory Reset ให้ตั้ง Anti-Lag และ FreeSync ใน Adrenalin ใหม่ (Factory Reset ล้างค่าพวกนี้)</li>
<li>กด <span class="key">F8</span> แล้วพิมพ์ <code>cl_drawperf true</code> เพื่อดู FPS, ping, packet loss และโหลด CPU/GPU · <code>resmon true</code> ดูว่าสคริปต์ไหนของเซิร์ฟเวอร์กิน CPU</li>
</ul></div>
<div class="warn">NightFrame ปรับเฉพาะประสิทธิภาพเครื่องและค่ากราฟิกปกติของเกม <b>ไม่แตะไฟล์เกม ไม่ใช่โปรแกรมโกง</b> จึงไม่มีความเสี่ยงโดนแบน ความ "ตายยาก" มาจากเฟรมนิ่ง input lag ต่ำ และมองเห็นคู่ต่อสู้ชัดขึ้น</div>

<h2><span class="n">&#9876;</span>Combat Edge (v2.5)</h2>
<div class="fivem"><div class="title">เห็นก่อน · กดก่อน · กระสุนเข้าเป้า</div>
ดาเมจ เลือด และคริติคอล <b>เซิร์ฟเวอร์เป็นคนคำนวณ</b> ไม่มีโปรแกรมปรับเครื่องที่ถูกกติกาตัวไหนเปลี่ยนได้ (ตัวที่ทำได้คือโปรแกรมโกง = โดนแบน) สิ่งที่ทำให้ชนะการปะทะจากฝั่งเครื่องคุณมีสามเรื่อง: <b>เห็นก่อน</b> (FPS สูง ภาพชัด ไม่มีหญ้า/เบลอบัง) <b>กดก่อน</b> (input lag ต่ำ) และ <b>กระสุนเข้าเป้า</b> (ping นิ่ง ไม่กระตุก)</div>
<table class="t">
<tr><th style="width:210px">ฟีเจอร์</th><th>ทำอะไร</th></tr>
<tr><td><span class="b bo">Combat check</span></td><td>ปุ่มสีส้มในแท็บ Overview (และในหน้าต่าง FiveM) · ตรวจ 15 จุดที่ตัดสินการปะทะ แล้วให้คะแนน % พร้อมแรงก์ S / A / B / C · บอกทุกข้อที่ยังไม่ผ่านว่าต้องแก้ตรงไหน</td></tr>
<tr><td><b>Ping test</b></td><td>ยิง ping 25 ครั้งไปที่เราเตอร์และอินเทอร์เน็ต วัด ping เฉลี่ย, <b>jitter</b> (ping กระโดดแค่ไหน), ค่าแย่สุด และ packet loss · ถ้า jitter เกิดตั้งแต่ในบ้าน จะบอกว่าเป็นที่ Wi-Fi/เราเตอร์</td></tr>
<tr><td><b>Network adapter: low-latency</b><br><span class="muted">(Tweaks)</span></td><td>เฉพาะสาย LAN: ปิด Interrupt Moderation (ส่งแพ็กเก็ตทันที ไม่รอรวม), ปิด Energy-Efficient / Green Ethernet และโหมดประหยัดไฟของการ์ดแลน · แก้เฉพาะค่าที่การ์ดมีจริง · เน็ตหลุด 2–5 วินาทีตอนกด · Restore all คืนค่าเดิม</td></tr>
<tr><td><b>HPET fix</b> <span class="muted">(Tweaks)</span></td><td>ถ้าเคยมี "โปรแกรมเพิ่ม FPS" บังคับ HPET ไว้ใน boot (<code>bcdedit useplatformclock</code>) จะลบออกให้กลับเป็นค่าปกติของ Windows ซึ่งเร็วกว่า · ถ้าไม่ได้บังคับไว้ จะไม่ทำอะไร</td></tr>
</table>
<div class="tip"><b>ฝั่งฝีมือ (ฟรี):</b> เล็งระดับหัวตลอดตอนเดิน · pre-aim มุมก่อนโผล่ · ใส่หูฟังและตั้ง Audio Output = Headphones · ตั้ง First Person FOV สุด · AMD: Radeon Image Sharpening ~80% ทำให้คนไกลชัดขึ้น · ล็อก FPS ต่ำกว่า Hz จอ 3 ให้เฟรมนิ่งตอนยิงกัน</div>
<h3>เซิร์ฟตีไม้ (melee)</h3>
<p>เอกสารทางการของ FiveM ระบุว่าการโดนถูก<b>ตัดสินบนเครื่องของคนที่ตี</b> แล้วส่งไปที่เซิร์ฟเวอร์ (<code>weaponDamageEvent</code>) ส่วนโอกาสคริและดาเมจมาจากสคริปต์ของเซิร์ฟเวอร์ ดังนั้นจากฝั่งเครื่องเรา:</p>
<ul>
<li><b>เราตีโดนง่ายขึ้น</b> เมื่อภาพบนจอเรานิ่งและตรงกับตำแหน่งจริงของอีกฝ่าย = FPS นิ่ง (ไม่ใช่แค่สูง) + ping ต่ำและไม่กระโดด + ไม่มี packet loss</li>
<li>ศัตรูที่เราเห็นคือตำแหน่งเมื่อ (ping เรา + ping เขา) ที่แล้ว ระยะประชิดจึงไวต่อ jitter มาก · Combat check มีหมวด <b>MELEE</b> บอกว่าเน็ตนิ่งพอไหม</li>
<li>กด Aim ค้างเพื่อล็อกเป้าก่อนเหวี่ยง · เลี่ยงตีกลางฝูงคน (FPS ตกตอนจะตีพอดี)</li>
</ul>
<div class="warn">NightFrame <b>ไม่ปิดระบบความปลอดภัยของ Windows</b> (Defender, Memory Integrity, Spectre mitigations) และไม่ใช้ tweak ที่ไม่มีผลจริงอย่าง disabledynamictick — เพราะเสี่ยงโดยได้ผลไม่คุ้ม</div>

<h2><span class="n">&#9881;</span>แท็บ Services (v2.6)</h2>
<p>ปิด service เบื้องหลังที่ไม่จำเป็นต่อการเล่นเกม เพื่อลดงาน CPU, RAM และการตื่นเครื่องเบื้องหลัง · แสดงว่าแต่ละตัว<b>กิน CPU / RAM เท่าไรตอนนี้</b> · ทุกตัวคืนค่าได้ด้วย Restore all</p>
<table class="t">
<tr><th style="width:150px">กลุ่ม</th><th>ตัวอย่าง</th><th>ตั้งเป็น</th></tr>
<tr><td><span class="b bo">Fix</span></td><td>AMD External Events Utility ถ้าถูกปิดไว้ — FreeSync และเกม fullscreen ต้องใช้</td><td>เปิดกลับเป็น Automatic</td></tr>
<tr><td><span class="b bb">Telemetry</span></td><td>Connected User Experiences and Telemetry, AMD User Experience Program</td><td>Disabled</td></tr>
<tr><td><span class="b bb">Updaters</span></td><td>Edge / Google / ASUS / G HUB updater ที่รันตอนเปิดเครื่อง</td><td>Manual (ยังอัปเดตตอนเปิดโปรแกรม)</td></tr>
<tr><td><span class="b bx">Vendor</span> (เลือกเอง)</td><td>Armoury Crate, AURA RGB, SONiX RAM RGB, ROG Live, AMD Crash Defender</td><td>Manual</td></tr>
<tr><td><span class="b bx">Windows extras</span></td><td>Maps, Link Tracking, Program Compatibility · (เลือกเอง) Phone Link, IP Helper, แชร์ไฟล์, Windows Search</td><td>Manual / Disabled</td></tr>
</table>
<ul>
<li><b>Manual</b> = ไม่เริ่มตอนเปิดเครื่อง แต่โปรแกรมที่ต้องใช้ยังสั่งให้เริ่มได้ · <b>Disabled</b> = ปิดสนิท</li>
<li>คอลัมน์ <b>What stops working</b> บอกว่าปิดแล้วอะไรจะไม่ทำงาน (เอาเมาส์ชี้ค้างเพื่ออ่านเต็ม) · ตัวสีเทาคือเลือกเองตามการใช้งาน</li>
<li><b>ไม่แตะเด็ดขาด:</b> พัดลม (AsusFanControlService), เสียง, เน็ต, Firewall / Defender, Windows Update และ service หลักของ Windows</li>
<li>ผลที่ได้จริง: service ส่วนใหญ่ตอนว่างกิน CPU น้อยมาก ตัวที่กินจริงคือโปรแกรมของผู้ผลิต (Armoury Crate, RGB) และ updater — ดูตัวเลขในคอลัมน์ CPU % / RAM MB ก่อนตัดสินใจ</li>
</ul>

<h2><span class="n">&#9889;</span>Valorant / PUBG (v3.1)</h2>
<p>ปุ่มใหญ่ตรงกลางหน้า Home กดครั้งเดียว แล้วอ่านรายงานที่ขึ้นมา</p>
<ul>
<li><b>ทำอะไรให้:</b> แก้ค่าเสียจากโปรแกรมเพิ่ม FPS เก่า · ใช้ tweak ที่แนะนำทั้งหมด (Windows, CPU, RAM, เมาส์, เน็ต) · ให้ VALORANT และ PUBG เปิดด้วย priority สูงทุกครั้ง · บังคับใช้การ์ดจอแรง · ปิด fullscreen optimizations ของสองเกมนี้ (ได้ Fullscreen แท้ หน่วงน้อยกว่า)</li>
<li><b>ปลอดภัยกับ anti-cheat:</b> ไม่แตะไฟล์เกม ไม่เข้าไปยุ่งกับเกมที่เปิดอยู่ (ไม่ตั้ง priority / ไม่ล็อกคอร์ตอนเล่น) ใช้วิธีของ Windows ที่เกมอ่านเองตอนเปิด · service ของ Vanguard (vgc, vgk), BattlEye, EasyAntiCheat, FACEIT ถูกล็อกไว้ ปิดจากหน้า Services ไม่ได้</li>
<li><b>เช็ก Vanguard:</b> บอกว่า TPM 2.0, Secure Boot, VBS เปิดอยู่ไหม — NightFrame ไม่ปิดของพวกนี้ ถ้าปิดอยู่ VALORANT บน Windows 11 จะเปิดไม่ได้ (VAN 9001 / 9003) ให้เปิดใน BIOS</li>
<li><b>ตั้งในเกมเอง:</b> รายงานบอกค่าที่ควรตั้งใน VALORANT และ PUBG (Fullscreen, Reflex หรือ Anti-Lag 2, V-Sync ปิด, จำกัด FPS ต่ำกว่า Hz นิดหน่อยถ้าใช้ FreeSync) โปรแกรมไม่เขียนทับค่ากราฟิกในเกมให้</li>
<li><b>คืนค่า:</b> Restore all คืนทุกอย่างที่ปุ่มนี้ทำ</li>
</ul>

<h2><span class="n">&#9673;</span>หน้าตาใหม่ v3.0+</h2>
<ul>
<li><b>เมนูด้านซ้าย:</b> Home · Live monitor · Tweaks · Services · Apps · PC check · Log · Help</li>
<li><b>Home:</b> ปุ่มใหญ่ 3 ปุ่ม — <b>ONE-CLICK FiveM</b> (ปรับทุกอย่างสำหรับ FiveM แล้วเปิดเกมให้), <b>Valorant / PUBG</b> และ <b>Optimize this PC</b> (ปรับสำหรับทุกเกม) · ทางลัด CPU &amp; RAM, Old tweaks, Clean RAM, FiveM options · สวิตช์ล็อก FiveM / ล้างแรมอัตโนมัติ · ค่า CPU RAM GPU สด</li>
<li><b>ด้านล่างเมนูซ้าย:</b> เลือกโปรไฟล์ (Gaming / Gaming + Streaming), Rescan และ <b>Restore all</b> (คืนค่าทุกอย่าง)</li>
<li>ปุ่มเดิมทุกปุ่มยังอยู่ แค่ย้ายที่: Combat check / Ping test อยู่ในหน้า PC check</li>
</ul>

<h2><span class="n">&#9733;</span>STAR (DARUMA) preset (v2.9)</h2>
<p>ค่าจากโฟลเดอร์ <b>Setting STAR</b> ถูกใส่ไว้ในโปรแกรมแล้ว เลือกได้ใน <b>Optimize for FiveM</b> และเป็นค่าเริ่มต้นของ ONE-TAP</p>
<ul>
<li><b>กราฟิก STAR:</b> เงา น้ำ shader สะท้อนแสง SSAO ต่ำกว่าค่าต่ำสุดในเมนูเกม, ระยะมองเห็นและคน/รถต่ำสุด, texture ชัดตาม VRAM, PostFX Very High · รีเฟรชเรต / โหมดจอ / texture ปรับตามเครื่องคุณ</li>
<li><b>FiveM client options:</b> in-process NUI GPU, AMD Anti-Lag (การ์ด AMD), ปิด NUI devtools — เขียนเฉพาะบรรทัดเหล่านี้ใน fivem.cfg ปุ่มลัด / ความไวเมาส์ไม่ถูกแตะ</li>
<li><b>STAR camera</b> (ไม่ติ๊กไว้): มุมกล้องใกล้ตอนเดิน ไกลตอนขับรถ</li>
<li>ถ้าอยากได้กราฟิก STAR ครบทุกค่า ให้เอาติ๊ก <b>Keep my in-game tweaks</b> ออก ไม่งั้นค่าที่คุณปรับเองในเกมจะถูกเก็บไว้</li>
</ul>

<h2><span class="n">&#9673;</span>Live monitor + ONE-TAP FiveM BOOST (v2.8)</h2>
<p>แท็บแรกของโปรแกรม แสดงการทำงานของเครื่องแบบสดทุกวินาที</p>
<table class="t">
<tr><th style="width:200px">ส่วน</th><th>ดูอะไรได้</th></tr>
<tr><td>SYSTEM LOAD</td><td>วงแหวน CPU % พร้อมความเร็วจริง (GHz) · RAM % · GPU % · บรรทัดล่างบอก core ที่ทำงานหนักสุด ถ้าขึ้น <b>ONE CORE MAXED</b> แปลว่าเกมติดที่ CPU คอร์เดียว (FiveM เป็นแบบนี้บ่อย) ให้ลดจำนวนคน / ระยะมองเห็น</td></tr>
<tr><td>CORE MATRIX</td><td>ทุก thread แยกกลุ่ม P-cores / E-cores (Intel) หรือ CCD (AMD X3D) · แท่งสูง = ทำงานหนัก สีฟ้า → ม่วง → ชมพู → แดง · เส้นในแท่งคือประวัติ 36 วินาที · จุดสีเหลืองคือ core ที่ล็อกให้เกมอยู่</td></tr>
<tr><td>CPU / GPU · MEMORY</td><td>กราฟย้อนหลัง 2 นาที พร้อม NOW / AVG / MAX</td></tr>
<tr><td>MEMORY MAP</td><td>แรมที่ใช้อยู่ · Modified · Standby cache · ว่างจริง</td></tr>
<tr><td>TARGET</td><td>เกมที่กำลังเล่น (FiveM ก่อน) ใช้ CPU / RAM เท่าไร, priority, core ที่ล็อก</td></tr>
</table>
<p><b>&gt;&gt; ONE-TAP FiveM BOOST &lt;&lt;</b> กดครั้งเดียวทำครบ: แก้ค่าเสียจาก tweak pack เก่า → ทุก tweak ที่ Recommended (Windows / CPU / RAM / input / network) → preset กราฟิก FiveM (เก็บค่าที่คุณปรับเองไว้) → priority สูง + ล็อก core + การ์ดจอ → เปิด <b>Auto-lock FiveM</b> และ <b>Auto-clean RAM</b> · ถ้า FiveM เปิดอยู่จะข้ามขั้น preset กราฟิก (กดอีกครั้งตอนปิดเกม) · อยากเลือกเองทีละข้อใช้ปุ่ม Optimize for FiveM ด้านบน</p>
<div class="tip">Auto-lock / Auto-clean ทำงานเมื่อ NightFrame เปิดอยู่ (ย่อหน้าต่างไว้ได้) · ตอนเล่นเกมหน้าจอ monitor จะอัปเดตแค่วินาทีละครั้งเพื่อไม่กิน CPU · ปิดแอนิเมชันได้ที่ช่อง Animations</div>

<h2><span class="n">&#9889;</span>CPU &amp; RAM (v2.7)</h2>
<p>ปุ่ม <b>CPU &amp; RAM check</b> (แท็บ Overview) ตรวจเครื่องแล้วบอกว่าตรงไหนยังไม่เต็มที่ ส่วนรายการปรับจริงอยู่ในแท็บ Tweaks</p>
<table class="t">
<tr><th style="width:230px">รายการ</th><th>ทำอะไร</th></tr>
<tr><td><span class="b bg">CPU</span> full boost</td><td>Boost mode = Aggressive, EPP = 0, Rocket ramp-up — สัญญาณนาฬิกาขึ้นสุดทันทีที่เกมต้องการ เฟรมตกน้อยลง · Intel P/E-core: ให้งานไป P-core ก่อน</td></tr>
<tr><td><span class="b bg">CPU</span> check</td><td>บอกความเร็ว CPU ตอนนี้, ค่าใน power plan, สถานะล็อกคอร์ FiveM · Intel 13/14th gen: ตรวจ microcode (ต้อง 0x12B ขึ้นไป แก้บั๊กไฟเลี้ยงที่ทำให้เกมเด้ง)</td></tr>
<tr><td><span class="b bb">RAM</span> check</td><td>ความเร็วแรมเทียบกับที่แรมรองรับ (เตือนให้เปิด XMP / EXPO), จำนวนแถว (dual channel), standby cache, commit, page file</td></tr>
<tr><td><span class="b bb">RAM</span> Clean RAM now</td><td>ล้าง standby cache แบบเดียวกับ ISLC — ไม่แตะหน่วยความจำของเกม · ติ๊ก <b>Auto-clean RAM while gaming</b> ให้ล้างเองเมื่อเกมเปิดอยู่และแรมว่างจริงเหลือ &lt; 1 GB (ต้องเปิด NightFrame ค้างไว้)</td></tr>
<tr><td><span class="b bb">RAM</span> Page file · Memory compression</td><td>บังคับให้มี page file (ไม่มีแล้ว FiveM crash) · ปิด memory compression เฉพาะเครื่องแรม 32 GB ขึ้นไป</td></tr>
<tr><td>Fast Startup off · Timer (Win11)</td><td>ปิดเครื่องแล้วเปิดใหม่สะอาดจริง · Windows 11: ให้เกมได้ timer ละเอียดตลอด</td></tr>
</table>
<h3>ปุ่ม Check old tweak packs (แท็บ Tweaks)</h3>
<p>ตรวจค่าที่ไฟล์ .reg / .bat "BOOST FPS" ต่างๆ ทิ้งไว้ในเครื่อง แล้วแยกเป็น 3 กลุ่ม:</p>
<ul>
<li><span class="b br">ทำให้แย่ลง</span> แก้ให้ได้ทันที (มี backup): เร่งเมาส์ (Extreme / Pool Aim), buffer เมาส์ / คีย์บอร์ดเล็กเกินไป, Jumbo Frame, ช่อง Network Address ใส่ 8.8.8.8 (ช่องนี้คือ MAC ไม่ใช่ DNS), Receive Buffers ต่ำ, ค่า memory ผิดรูปแบบ, ปิด CPU idle</li>
<li><span class="b bx">ไม่มีผล</span> ค่าที่ Windows ไม่เคยอ่าน เช่น CPUPolicy, AVX2PriorityBoost, IORate, ThreadQuantum — ไม่อันตราย แค่ไม่ได้อะไร</li>
<li><span class="b bg">ของจริง</span> ค่าที่ได้ผลจริง ซึ่ง NightFrame มีให้ในแท็บ Tweaks อยู่แล้ว</li>
</ul>
<div class="warn">ค่า launch FiveM อย่าง <b>-threads 24, +fps_max, +mat_queue_mode, +cl_updaterate, +rate</b> มาจากเกมอื่น (Source engine) FiveM ไม่อ่าน · การลบ <b>FiveM.app\data\cache</b> ทุกครั้งก่อนเข้าเกมทำให้โหลดนานและกระตุกกว่าเดิม · การลบ <b>Windows\Prefetch</b> ทำให้โปรแกรมเปิดช้าลง</div>

<h2><span class="n">4</span>ทุก Windows · ทุกสเปก</h2>
<p>ตอน Rescan โปรแกรมให้คะแนนเครื่องจาก CPU, RAM, การ์ดจอ และ SSD แล้วปรับคำแนะนำทั้งหมดตามระดับเครื่อง</p>
<table class="t">
<tr><th style="width:150px">PC class</th><th>สิ่งที่โปรแกรมปรับให้</th></tr>
<tr><td><span class="b br">Entry</span></td><td>ปิด visual effects, ปิดแอปเบื้องหลัง, FiveM preset EXTREME, แนะนำ FSR / resolution scale</td></tr>
<tr><td><span class="b bo">Mid-range</span></td><td>ชุดแนะนำมาตรฐาน, FiveM preset COMPETITIVE</td></tr>
<tr><td><span class="b bg">High-end</span></td><td>เน้น input lag และเฟรมนิ่ง (1% low), FiveM preset COMPETITIVE</td></tr>
</table>
<ul>
<li><b>FiveM for GTAV Enhanced</b> (early access) — preset กราฟิกใช้กับ FiveM ตัวปกติ (Legacy) เท่านั้น ถ้าตรวจพบ Enhanced โปรแกรมจะแจ้งให้ตั้งในเกมตาม checklist แทน</li>
<li><b>Windows 10 และ 11</b> รองรับทุกรายการ (Windows 11 จัดการ CPU แบบ P/E-core เอง จึงไม่ล็อกคอร์ให้)</li>
<li><b>โน้ตบุ๊ก</b> — power plan ใช้เฉพาะตอนเสียบสาย, เตือนเมื่อใช้แบตเตอรี่, บังคับเกมใช้การ์ดจอแยก</li>
<li><b>NVIDIA / AMD / Intel</b> — คำแนะนำ driver และ encoder สำหรับสตรีมตามยี่ห้อ</li>
<li><b>HDD</b> — เปิด SysMain ไว้และปิด Search indexing แทน · <b>SSD</b> — ปิด SysMain</li>
</ul>

<h2><span class="n">5</span>แท็บต่างๆ</h2>
<h3>Overview &amp; analysis</h3>
<table class="t">
<tr><th style="width:110px">สัญลักษณ์</th><th>ความหมาย</th></tr>
<tr><td><span class="b bg">[GAME]</span></td><td>เกมที่ตรวจพบ พร้อม CPU / GPU / RAM ที่ใช้ (แยกแนว FPS · FiveM · Racing)</td></tr>
<tr><td><span class="b bo">[!]</span></td><td>ปัญหาที่ควรแก้</td></tr>
<tr><td><span class="b bb">[TIP]</span></td><td>คำแนะนำเพิ่ม FPS / ลด input lag</td></tr>
<tr><td><span class="b bg">[OK]</span></td><td>ส่วนนี้ปกติดี</td></tr>
<tr><td><span class="b bx">[i]</span></td><td>ข้อมูลประกอบ</td></tr>
</table>
<p class="muted">BOTTLENECK CHECK: GPU เต็ม → ลดความละเอียด/เงา หรือเปิด FSR/DLSS · CPU เต็ม → ลดระยะมองเห็นและจำนวนคน · ไม่มีตัวไหนเต็ม → มีการล็อก FPS หรือ V-Sync</p>

<h3>Running processes</h3>
<p><span class="b bg">เขียว</span> เกม &nbsp; <span class="b bb">ฟ้า</span> สตรีม/เสียง &nbsp; <span class="b bo">เหลือง/ส้ม</span> เบราว์เซอร์และโปรแกรมเบื้องหลัง — เลือกแถว (<span class="key">Ctrl</span> เลือกหลายแถว) แล้วกด:</p>
<table class="t">
<tr><td style="width:200px"><b>Auto-boost detected</b></td><td>ตั้ง priority ให้เกม/OBS ตาม Profile และล็อกคอร์ให้ FiveM อัตโนมัติ</td></tr>
<tr><td><b>Priority: High / Above normal</b></td><td>ตั้ง priority ให้แถวที่เลือก (หายเมื่อปิดโปรแกรม)</td></tr>
<tr><td><b>Make priority permanent</b></td><td>ให้โปรแกรมนั้นเปิดด้วย priority High ทุกครั้ง</td></tr>
<tr><td><b>High-perf GPU</b></td><td>บังคับใช้การ์ดจอแยก (โน้ตบุ๊ก)</td></tr>
<tr><td><b>Pin to fast cores</b></td><td>ล็อกโปรแกรมไว้ที่คอร์ที่เร็วที่สุด (Intel hybrid บน Win10 / AMD X3D)</td></tr>
<tr><td><b>Disable FSO for exe</b></td><td>ปิด Fullscreen Optimizations เฉพาะเกมนั้น ลองเมื่อเกมเก่ากระตุก</td></tr>
<tr><td><b>End process</b></td><td>ปิดโปรแกรมที่กินทรัพยากร (งานที่ยังไม่ save จะหาย)</td></tr>
</table>

<h3>Tweaks</h3>
<p>ติ๊กรายการที่ต้องการแล้วกด <b>Apply selected</b> · ป้าย <span class="b bx">[restart]</span> = มีผลหลังรีสตาร์ท · เอาเมาส์ชี้ค้างเพื่ออ่านเหตุผลเต็ม</p>
<p><span class="b bg">Applied</span> ทำแล้ว &nbsp; <span class="b bb">Recommended</span> แนะนำสำหรับเครื่องนี้ &nbsp; <span class="b bx">Optional</span> แล้วแต่ความชอบ</p>

<h2><span class="n">6</span>รายการปรับแต่งทั้งหมด</h2>
<table class="t">
<tr><th style="width:230px">รายการ</th><th>ทำอะไร</th></tr>
<tr><td>System Restore point</td><td>สร้างจุดคืนค่าของ Windows ก่อนปรับ</td></tr>
<tr><td>Ultimate Performance plan</td><td>CPU ทำงานเต็มที่ ไม่พักคอร์ ไม่ประหยัดไฟ USB / PCIe / ดิสก์</td></tr>
<tr><td>CPU full boost</td><td>Boost Aggressive · EPP 0 · ramp-up ทันที · Intel hybrid ให้ P-core ก่อน</td></tr>
<tr><td>Page file · Memory compression</td><td>มี page file เสมอ (กัน crash) · ปิดการบีบอัดแรมเมื่อมี 32 GB ขึ้นไป</td></tr>
<tr><td>Input buffer fix</td><td>คืนค่า MouseDataQueueSize / KeyboardDataQueueSize ที่ถูกลดจนเล็กเกินไป</td></tr>
<tr><td>Fast Startup off · Timer</td><td>บูตใหม่สะอาดทุกครั้ง · Windows 11 timer ละเอียด</td></tr>
<tr><td>Game Mode · Game DVR off</td><td>ให้เกมได้ทรัพยากรก่อน ปิดการอัดวิดีโอเบื้องหลังที่กิน FPS</td></tr>
<tr><td>HAGS</td><td>การ์ดจอจัดคิวงานเอง ลดภาระ CPU และ latency</td></tr>
<tr><td>Multimedia scheduler · Foreground boost</td><td>เกมและหน้าต่างที่เล่นได้ CPU/GPU priority สูงขึ้น ไม่จำกัดความเร็วเน็ต</td></tr>
<tr><td>Power Throttling off</td><td>ไม่ลดความเร็ว OBS/Discord เบื้องหลัง (เครื่องตั้งโต๊ะ)</td></tr>
<tr><td>Nagle off</td><td>ส่งแพ็กเก็ตเกมออนไลน์ทันที ping นิ่งขึ้น</td></tr>
<tr><td><span class="b bo">Input lag</span> USB power saving</td><td>ไม่ให้ Windows พักเมาส์/คีย์บอร์ด/หูฟัง — คลิกแรกไม่หน่วง</td></tr>
<tr><td><span class="b bo">Input lag</span> Keyboard repeat</td><td>กดค้างแล้วปุ่มซ้ำเร็วสุด ดีเลย์สั้นสุด</td></tr>
<tr><td><span class="b bo">Input lag</span> Sticky / Filter Keys</td><td>ไม่เด้งหน้าต่างตอนกด Shift รัว ไม่หน่วงปุ่ม</td></tr>
<tr><td>Mouse acceleration off · Mouse 1:1</td><td>การเล็งสม่ำเสมอ เมาส์ไม่ถูกขยาย/ย่อ</td></tr>
<tr><td>Background apps · Notifications</td><td>ประหยัด RAM, ไม่มี pop-up แย่ง focus ตอนเล่นเต็มจอ</td></tr>
<tr><td>Visual effects</td><td>ปิดแอนิเมชันของ Windows (เครื่อง Entry)</td></tr>
<tr><td>SysMain · Search · Telemetry</td><td>ลดงานเบื้องหลังของดิสก์และ CPU ตามชนิดไดรฟ์</td></tr>
<tr><td>Fullscreen Optimizations</td><td>ปิดทั้งเครื่อง (ไม่แนะนำ — ใช้แบบรายเกมแทน)</td></tr>
<tr><td>Clean temp files</td><td>ลบไฟล์ชั่วคราวและล้าง DNS cache</td></tr>
</table>
<div class="tip"><b>นอกโปรแกรม (ได้ผลมาก):</b> polling rate เมาส์ 1000 Hz ขึ้นไป · เสียบ USB หลังเครื่อง · เปิด XMP/EXPO และ Resizable BAR ใน BIOS · อัปเดตไดรเวอร์การ์ดจอ · AMD: เปิด Anti-Lag · NVIDIA: เปิด Reflex · จอ FreeSync/G-SYNC ล็อก FPS ต่ำกว่า Hz จอ 3</div>

<h2><span class="n">7</span>แก้ปัญหา</h2>
<table class="t">
<tr><th style="width:260px">อาการ</th><th>วิธีแก้</th></tr>
<tr><td>เกมกระตุก / Alt+Tab มีปัญหาหลังปรับ</td><td>กด <b>Restore all</b> → รีสตาร์ท → เลือกปรับทีละรายการ</td></tr>
<tr><td>Current ไม่เปลี่ยนหลัง Apply</td><td>ดูแท็บ <b>Log</b> แล้ว Apply รายการนั้นอีกครั้ง</td></tr>
<tr><td>FiveM ล่ม <code>d3d11.dll</code> / <code>dxgi.dll</code></td><td>กด <b>Crash check</b> ดูสาเหตุ · Screen mode <b>Borderless</b> · ลองติ๊ก <b>Temporarily disable ReShade</b> · ปิด overlay ของ Discord / AMD / NVIDIA · อัปเดตไดรเวอร์การ์ดจอ · Intel รุ่น 13–14: อัปเดต BIOS</td></tr>
<tr><td>ตั้ง Borderless แล้วเกมยังเปิดเป็น Fullscreen</td><td>ถ้าติ๊ก Keep my in-game tweaks ไว้ Screen mode ที่คุณตั้งในเกมจะไม่ถูกเปลี่ยน · ดูบรรทัด <b>Screen type</b> ในแท็บ Overview ว่าสองไฟล์ตรงกันไหม · ถ้า <code>fivem.cfg</code> ไม่มีบรรทัด <code>profile_vidScreenType</code> ให้เปลี่ยน Screen Type ในเกมเองหนึ่งครั้ง</td></tr>
<tr><td>FiveM ไม่ถูกตรวจเจอ</td><td>เปิด FiveM ให้เข้าเกมก่อน แล้วกด Rescan</td></tr>
<tr><td>หน้าต่าง FiveM บอก Graphics file NOT found</td><td>เปิด FiveM เข้าเกม 1 ครั้งเพื่อให้สร้างไฟล์ แล้วทำใหม่</td></tr>
<tr><td>เปลี่ยน priority ของบางเกมไม่ได้</td><td>anti-cheat บล็อกไว้ ไม่เป็นอันตราย</td></tr>
<tr><td>เมาส์ / Visual effects ยังไม่เปลี่ยน</td><td>Sign out หรือรีสตาร์ท 1 ครั้ง</td></tr>
</table>

<h2><span class="n">8</span>แชร์ให้เพื่อน · เกี่ยวกับโปรแกรม</h2>
<div class="card">
<ul>
<li>ส่งไฟล์ <b>NightFrame.bat</b> ไฟล์เดียวให้เพื่อนได้เลย ไม่ต้องติดตั้ง ไม่ต้องเชื่อมต่ออินเทอร์เน็ต ทำงานบน Windows 10 / 11 ทุกเครื่อง</li>
<li>กด <b>Create desktop shortcut</b> ด้านล่าง เพื่อสร้างไอคอน NightFrame บน desktop</li>
<li>ไฟล์สำรองและ log: <code>C:\ProgramData\NightFrame</code></li>
<li>ถ้า Windows SmartScreen เตือนตอนเปิดไฟล์ที่โหลดมา: กด <b>More info → Run anyway</b> (เป็นเรื่องปกติของไฟล์ .bat ที่ไม่มีลายเซ็น)</li>
</ul>
<p class="muted">NightFrame v{{VER}} — created by {{AUTHOR}}. แจกจ่ายได้ฟรี กรุณาคงเครดิตผู้สร้างไว้ · ไม่ได้เกี่ยวข้องกับ Cfx.re, Rockstar Games หรือ Microsoft · ใช้งานด้วยความรับผิดชอบของผู้ใช้ ทุกการเปลี่ยนแปลงคืนค่าได้ด้วย Restore all</p>
</div>

<div class="foot">NIGHTFRAME &nbsp;·&nbsp; GAME PERFORMANCE SUITE &nbsp;·&nbsp; v{{VER}} &nbsp;·&nbsp; by {{AUTHOR}}</div>
</div></body></html>
'@


# ------------------------------------------------------------- FiveM ----
$script:FiveMApp      = Join-Path $env:LOCALAPPDATA 'FiveM\FiveM.app'
$script:FiveMSettings = Join-Path $env:APPDATA 'CitizenFX\gta5_settings.xml'
$script:FiveMGameRx   = '^FiveM_(b\d+_)?GTAProcess$'
$script:FiveMBuilds   = @('', 'b2060_', 'b2189_', 'b2372_', 'b2545_', 'b2612_', 'b2699_', 'b2802_', 'b2944_', 'b3095_', 'b3258_', 'b3323_', 'b3407_', 'b3570_', 'b3717_')

function Get-FiveMGameProcs { return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $script:FiveMGameRx }) }
function Get-FiveMAllProcs  { return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^FiveM' }) }

# Intel hybrid CPU (P + E cores) on Windows 10: logical CPUs 0..(2*P-1) are the P-cores
function Get-PCoreMask {
    $S = $script:Snap
    $script:CoreMaskLabel = 'not needed on this CPU'
    if (-not $S) { return $null }
    if ($S.CPU -match 'Ryzen 9 (7900X3D|7950X3D|9900X3D|9950X3D)') {
        $script:CoreMaskLabel = 'AMD X3D - game kept on the 3D V-Cache CCD'
        $half = [int]([int]$S.Threads / 2)
        if ($half -lt 2 -or $half -ge 63) { return $null }
        return [long]([math]::Pow(2, $half) - 1)
    }
    if (-not $S.IsWin10 -or $S.CPU -notmatch 'Intel') { return $null }
    $p = [int]$S.Threads - [int]$S.Cores
    if ($p -le 0 -or $p -ge [int]$S.Cores) { return $null }
    $lp = 2 * $p
    if ($lp -ge 63) { return $null }
    $script:CoreMaskLabel = 'Intel hybrid CPU on Windows 10 - game kept on P-cores'
    return [long]([math]::Pow(2, $lp) - 1)
}

function Set-PCoreAffinity([int]$ProcId, [string]$Name) {
    $mask = Get-PCoreMask
    if (-not $mask) { return $false }
    try {
        (Get-Process -Id $ProcId -ErrorAction Stop).ProcessorAffinity = [IntPtr]$mask
        Write-Log ('Pinned {0} [{1}] to the fastest cores (mask 0x{2:X})' -f $Name, $ProcId, $mask)
        return $true
    } catch {
        Write-Log ('! Cannot pin {0}: {1}' -f $Name, $_.Exception.Message)
        return $false
    }
}

function Set-XmlSetting([ref]$Xml, [string]$Name, [string]$Value) {
    $rx = '(<' + [regex]::Escape($Name) + '\s+value=")[^"]*(")'
    if ($Xml.Value -match $rx) {
        $Xml.Value = [regex]::Replace($Xml.Value, $rx, ('${1}' + $Value + '${2}'))
        return $true
    }
    return $false
}

function Get-FiveMPresetValues([string]$Preset, [string]$Screen = 'Borderless') {
    $S    = $script:Snap
    $vram = if ($S -and $S.MainGPU) { [double]$S.MainGPU.VRAM } else { 4 }
    $hz   = if ($S) { [int](($S.GPUs | Measure-Object Hz -Maximum).Maximum) } else { 0 }
    $tex  = if ($vram -ge 6) { '2' } elseif ($vram -ge 3) { '1' } else { '0' }
    if ($Preset -eq 'MaxFPS') { $Preset = 'Competitive' }
    if ($Preset -eq 'Star') {
        # STAR / DARUMA pro PvP file (Setting STAR folder): everything at or below the in-game minimum
        # except textures and PostFX. Only monitor / VRAM / screen-mode values are adapted to this PC.
        $v = [ordered]@{
            'LodScale' = '0.000000'; 'MaxLodScale' = '0.000000'; 'PedLodBias' = '-0.500000'; 'VehicleLodBias' = '-0.500000'
            'CityDensity' = '0.000000'; 'PedVarietyMultiplier' = '0.000000'; 'VehicleVarietyMultiplier' = '0.000000'; 'HdStreamingInFlight' = 'false'
            'Tessellation' = '0'; 'GrassQuality' = '0'
            'ShadowQuality' = '0'; 'Shadow_SoftShadows' = '4'; 'UltraShadows_Enabled' = 'false'; 'Shadow_ParticleShadows' = 'false'
            'Shadow_Distance' = '1.000000'; 'Shadow_LongShadows' = 'false'; 'Shadow_SplitZStart' = '-0.500000'; 'Shadow_SplitZEnd' = '-0.500000'; 'Shadow_aircraftExpWeight' = '-0.500000'
            'ReflectionQuality' = '-1'; 'ReflectionMSAA' = '0'; 'Reflection_MipBlur' = 'false'
            'SSAO' = '-1'; 'WaterQuality' = '-1'; 'ParticleQuality' = '-1'; 'ShaderQuality' = '-1'
            'Lighting_FogVolumes' = 'false'; 'Shader_SSA' = 'false'; 'PostFX' = '2'
            'AnisotropicFiltering' = '0'; 'MSAA' = '0'; 'MSAAFragments' = '-1'; 'MSAAQuality' = '-1'; 'SamplingMode' = '0'
            'FXAA_Enabled' = 'false'; 'TXAA_Enabled' = 'false'; 'DoF' = 'false'; 'MotionBlurStrength' = '0.000000'
            'TextureQuality' = $tex; 'DX_Version' = '2'
            'Windowed' = $(if ($Screen -eq 'Fullscreen') { '0' } else { '2' }); 'VSync' = '0'
        }
        if ($hz -gt 0) { $v['RefreshRate'] = [string]$hz }
        return $v
    }
    $ix = switch ($Preset) { 'Extreme' { 0 } 'Balanced' { 2 } default { 1 } }
    function Pick($ext, $comp, $bal) { (@($ext, $comp, $bal))[$ix] }
    if ($ix -eq 0 -and $vram -lt 4) { $tex = '0' }

    #                                    EXTREME      COMPETITIVE   BALANCED
    $vals = [ordered]@{
        # --- draw distance / population: FiveM is CPU-bound here (biggest FPS + 1% low gain in busy areas)
        'LodScale'                 = (Pick '0.000000' '0.300000' '0.500000')
        'MaxLodScale'              = '0.000000'
        'CityDensity'              = (Pick '0.000000' '0.200000' '0.500000')
        'PedVarietyMultiplier'     = (Pick '0.000000' '0.200000' '0.500000')
        'VehicleVarietyMultiplier' = (Pick '0.000000' '0.200000' '0.500000')
        'HdStreamingInFlight'      = 'false'
        # --- heavy GPU effects (grass/shadows/reflections hide players and cost the most)
        'GrassQuality'             = (Pick '0' '0' '1')
        'ShadowQuality'            = (Pick '1' '1' '2')
        'Shadow_SoftShadows'       = (Pick '0' '0' '1')
        'UltraShadows_Enabled'     = 'false'
        'Shadow_LongShadows'       = 'false'
        'Shadow_ParticleShadows'   = (Pick 'false' 'false' 'true')
        'ReflectionQuality'        = (Pick '0' '0' '1')
        'ReflectionMSAA'           = '0'
        'Reflection_MipBlur'       = (Pick 'false' 'false' 'true')
        'WaterQuality'             = (Pick '0' '0' '1')
        'ParticleQuality'          = (Pick '0' '0' '1')
        'ShaderQuality'            = (Pick '0' '1' '2')
        'PostFX'                   = (Pick '0' '0' '1')
        'Lighting_FogVolumes'      = (Pick 'false' 'false' 'true')
        'Shader_SSA'               = (Pick 'false' 'false' 'true')
        'SSAO'                     = (Pick '0' '0' '1')
        'Tessellation'             = (Pick '0' '0' '1')
        'AnisotropicFiltering'     = (Pick '8' '16' '16')
        'MSAA'                     = '0'
        'MSAAFragments'            = '0'
        'MSAAQuality'              = '0'
        'TXAA_Enabled'             = 'false'
        'FXAA_Enabled'             = 'true'
        'SamplingMode'             = '0'
        'DoF'                      = 'false'
        'MotionBlurStrength'       = '0.000000'
        # --- textures cost VRAM, not FPS: as high as VRAM allows (clear long-range visibility)
        'TextureQuality'           = $tex
        'DX_Version'               = '2'
        # Windowed: 0 = exclusive Fullscreen (lowest lag), 2 = Borderless (most stable)
        'Windowed'                 = $(if ($Screen -eq 'Fullscreen') { '0' } else { '2' })
        'VSync'                    = '0'
        'TripleBuffered'           = '0'
        'PauseOnFocusLoss'         = '0'
    }
    if ($hz -gt 0) { $vals['RefreshRate'] = [string]$hz }
    return $vals
}

function Get-XmlValue([string]$Xml, [string]$Name) {
    $m = [regex]::Match($Xml, '<' + [regex]::Escape($Name) + '\s+value="([^"]*)"')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

# Values the user changed in-game since NightFrame last wrote the preset. Without a record of a previous
# write, every value that differs from the preset counts as the user's own.
function Get-FiveMUserValues([string]$Preset, [string]$Screen) {
    $r = [ordered]@{}
    if (-not (Test-Path -LiteralPath $script:FiveMSettings)) { return $r }
    $dr = Get-FiveMDrift
    if ($dr) {
        foreach ($d in $dr.Diff) { $r[$d.Name] = $d.Now }
    } else {
        $x = [IO.File]::ReadAllText($script:FiveMSettings)
        $vals = Get-FiveMPresetValues $Preset $Screen
        foreach ($k in $vals.Keys) { $cur = Get-XmlValue $x $k; if ($null -ne $cur -and $cur -ne [string]$vals[$k]) { $r[$k] = $cur } }
    }
    return $r
}

function Set-FiveMGraphics([string]$Preset, [string]$Screen = 'Borderless', [bool]$Keep = $false) {
    $f = $script:FiveMSettings
    if (-not (Test-Path -LiteralPath $f)) { Write-Log "  ! $f not found - start FiveM once, then run this again"; return $false }
    if ($Preset -eq 'MaxFPS') { $Preset = 'Competitive' }
    $vals = Get-FiveMPresetValues $Preset $Screen
    $keepKeys = if ($Keep) { Get-FiveMUserValues $Preset $Screen } else { [ordered]@{} }

    $bak = Join-Path $script:BackupDir ('gta5_settings_{0:yyyyMMdd_HHmmss}.xml' -f (Get-Date))
    Copy-Item -LiteralPath $f -Destination $bak -Force
    [void]$script:Journal.Add([pscustomobject]@{ Kind = 'File'; Path = $f; Backup = $bak })

    $bytes  = [IO.File]::ReadAllBytes($f)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $x = [IO.File]::ReadAllText($f)

    $n = 0
    foreach ($k in $vals.Keys) {
        if ($keepKeys.Contains($k)) { continue }
        if (Set-XmlSetting ([ref]$x) $k $vals[$k]) { $n++ }
    }
    [IO.File]::WriteAllText($f, $x, (New-Object Text.UTF8Encoding($hasBom)))
    Write-Log ("  - FiveM graphics preset '{0}' written ({1} settings, screen {2})" -f $Preset, $n, $Screen)
    if ($keepKeys.Count) { Write-Log ('  - Kept your in-game values: ' + (($keepKeys.Keys | ForEach-Object { '{0}={1}' -f $_, $keepKeys[$_] }) -join ', ')) }
    # screen type lives in two files; fivem.cfg is only touched when the screen mode was actually written
    if (-not $keepKeys.Contains('Windowed')) { [void](Sync-FiveMScreenType $vals['Windowed']) }

    # remember the file as it is NOW (written + kept), so later scans show only new in-game changes
    $final = [ordered]@{}
    foreach ($k in $vals.Keys) { $cur = Get-XmlValue $x $k; if ($null -ne $cur) { $final[$k] = $cur } }
    Save-FiveMPresetState $Preset $Screen $final
    $script:LastPresetResult = [pscustomobject]@{ Written = $n; Kept = $keepKeys.Count }
    return $true
}

function Clear-FiveMCache {
    $data = Join-Path $script:FiveMApp 'data'
    if (-not (Test-Path -LiteralPath $data)) { Write-Log "  ! FiveM data folder not found: $data"; return }
    $before = (Get-PSDrive $env:SystemDrive.Substring(0, 1)).Free
    $targets = @()
    foreach ($sub in @('cache', 'server-cache')) {
        $p = Join-Path $data $sub
        if (Test-Path -LiteralPath $p) {
            # keep the 'game' folder - it holds the GTA V files (deleting forces a full re-download)
            $targets += @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'game' })
        }
    }
    foreach ($sub in @('server-cache-priv')) {
        $p = Join-Path $data $sub
        if (Test-Path -LiteralPath $p) { $targets += Get-Item -LiteralPath $p -Force }
    }
    foreach ($sub in @('crashes', 'logs')) {
        $p = Join-Path $script:FiveMApp $sub
        if (Test-Path -LiteralPath $p) { $targets += @(Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue) }
    }
    foreach ($t in $targets) { Remove-Item -LiteralPath $t.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    $after = (Get-PSDrive $env:SystemDrive.Substring(0, 1)).Free
    Write-Log ('  - FiveM cache cleared ({0} items, {1:N0} MB freed; game files kept)' -f $targets.Count, [math]::Max(0, ($after - $before) / 1MB))
}

function Set-FiveMPriority([string]$Prof) {
    $cls = if ($Prof -eq 'Gaming + Streaming') { 6 } else { 3 }   # 6 = AboveNormal (OBS keeps headroom), 3 = High
    $names = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($b in $script:FiveMBuilds) {
        [void]$names.Add("FiveM_${b}GTAProcess.exe")
    }
    foreach ($p in Get-FiveMGameProcs) { [void]$names.Add($p.ProcessName + '.exe') }
    foreach ($exe in $names) {
        Set-Reg "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$exe\PerfOptions" 'CpuPriorityClass' $cls
    }
    Write-Log ('  - FiveM always starts with {0} priority ({1} game builds covered)' -f $(if ($cls -eq 3) { 'High' } else { 'Above normal' }), $names.Count)
}

$script:FiveMCfg = Join-Path $env:APPDATA 'CitizenFX\fivem.cfg'
function Test-FiveMEnhanced {
    foreach ($b in @($env:APPDATA, $env:LOCALAPPDATA)) {
        if ($b -and (Test-Path -LiteralPath (Join-Path $b 'FiveM for GTAV Enhanced'))) { return $true }
    }
    return $false
}

# Writes 'seta' lines in fivem.cfg (replaces an existing line, appends a missing one). UTF-8 without BOM,
# so nicknames / binds with non-English text survive. FiveM must be closed (it rewrites the file on exit).
function Set-FiveMCvars([hashtable]$Vars, [string]$Why) {
    $f = $script:FiveMCfg
    if (-not (Test-Path -LiteralPath $f)) { Write-Log "  ! $f not found - start FiveM once first"; return 0 }
    $bak = Join-Path $script:BackupDir ('fivem_cfg_{0:yyyyMMdd_HHmmss_fff}.cfg' -f (Get-Date))
    Copy-Item -LiteralPath $f -Destination $bak -Force
    [void]$script:Journal.Add([pscustomobject]@{ Kind = 'File'; Path = $f; Backup = $bak })
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($l in [IO.File]::ReadAllLines($f)) { $lines.Add($l) }
    $n = 0
    foreach ($k in $Vars.Keys) {
        $new = 'seta "{0}" "{1}"' -f $k, $Vars[$k]
        $hit = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match ('^\s*seta?\s+"?' + [regex]::Escape($k) + '"?\s')) {
                if ($lines[$i] -ne $new) { $lines[$i] = $new; $n++ }
                $hit = $true
            }
        }
        if (-not $hit) { $lines.Add($new); $n++ }
    }
    [IO.File]::WriteAllLines($f, $lines, (New-Object Text.UTF8Encoding($false)))
    Write-Log ('  - fivem.cfg: {0} ({1} value(s) changed)' -f $Why, $n)
    return $n
}

# FiveM client options taken from the STAR / DARUMA fivem.cfg (all are FiveM's own settings)
function Set-FiveMClientTune {
    $v = @{ 'nui_useInProcessGpu' = 'true'; 'nui_enableDevtools' = 'false'; 'game_useSynchronousAudio' = 'true'; 'game_useAudioFrameLimiter' = 'true' }
    if ($script:Snap -and $script:Snap.MainGPU -and $script:Snap.MainGPU.Vendor -eq 'AMD') { $v['game_useAmdAntiLag'] = 'true' }
    return (Set-FiveMCvars $v 'STAR client options (in-process NUI GPU, AMD Anti-Lag, devtools off)')
}

# STAR / DARUMA camera: close camera on foot (see around you in fights), far camera in cars
$script:FiveMCam = Join-Path $env:APPDATA 'CitizenFX\camera_save_structure.xml'
function Set-FiveMStarCamera {
    $f = $script:FiveMCam
    $want = [ordered]@{ IN_AIRCRAFT = 'THIRD_PERSON_FAR'; IN_BOAT = 'THIRD_PERSON_MEDIUM'; IN_HELI = 'THIRD_PERSON_MEDIUM'; IN_SUBMARINE = 'THIRD_PERSON_NEAR'
        IN_TURRET = 'THIRD_PERSON_MEDIUM'; IN_VEHICLE = 'THIRD_PERSON_FAR'; ON_BIKE = 'THIRD_PERSON_NEAR'; ON_FOOT = 'THIRD_PERSON_NEAR' }
    if (Test-Path -LiteralPath $f) {
        $bak = Join-Path $script:BackupDir ('camera_save_structure_{0:yyyyMMdd_HHmmss}.xml' -f (Get-Date))
        Copy-Item -LiteralPath $f -Destination $bak -Force
        [void]$script:Journal.Add([pscustomobject]@{ Kind = 'File'; Path = $f; Backup = $bak })
        $x = [IO.File]::ReadAllText($f)
        foreach ($k in 'ON_FOOT', 'IN_VEHICLE') { $x = [regex]::Replace($x, '(<Item key="' + $k + '">)[^<]*(</Item>)', ('${1}' + $want[$k] + '${2}')) }
    } else {
        [void]$script:Journal.Add([pscustomobject]@{ Kind = 'NewFile'; Path = $f })
        $x = "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`r`n`r`n<CCameraSaveStructure>`r`n  <ContextViewModeMap>`r`n"
        foreach ($k in $want.Keys) { $x += "    <Item key=`"$k`">$($want[$k])</Item>`r`n" }
        $x += "  </ContextViewModeMap>`r`n</CCameraSaveStructure>`r`n"
    }
    [IO.File]::WriteAllText($f, $x, (New-Object Text.UTF8Encoding($false)))
    Write-Log '  - Camera: on foot = close, in vehicle = far (STAR camera)'
}

# Per-program "Disable fullscreen optimizations" (exe Properties > Compatibility) for FiveM and its game builds.
# Gives true exclusive fullscreen = the lowest input lag when the game is set to Fullscreen.
function Set-FiveMNoFSO {
    $key = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
    if (-not (Test-Path -LiteralPath $key)) { New-Item -Path $key -Force | Out-Null }
    $exes = @()
    $main = Join-Path $env:LOCALAPPDATA 'FiveM\FiveM.exe'
    if (Test-Path -LiteralPath $main) { $exes += $main }
    $sub = Join-Path $script:FiveMApp 'data\cache\subprocess'
    if (Test-Path -LiteralPath $sub) { $exes += @(Get-ChildItem -LiteralPath $sub -Filter 'FiveM_*GTAProcess.exe' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }) }
    $n = 0
    foreach ($e in $exes) {
        $cur = [string](Get-RegValue $key $e '')
        if ($cur -match 'DISABLEDXMAXIMIZEDWINDOWEDMODE') { continue }
        $new = if ($cur) { ($cur.Trim() + ' DISABLEDXMAXIMIZEDWINDOWEDMODE') } else { '~ DISABLEDXMAXIMIZEDWINDOWEDMODE' }
        if ($new -notmatch '^~') { $new = '~ ' + $new }
        Set-Reg $key $e $new 'String'
        $n++
    }
    Write-Log ('  - Fullscreen optimizations disabled for {0} FiveM program(s) ({1} checked)' -f $n, $exes.Count)
    return $exes.Count
}

# official client convar (docs.fivem.net): caps vehicle texture size -> fewer texture-loss / out-of-memory hitches on low VRAM
function Set-FiveMLowVram {
    $f = $script:FiveMCfg
    $dir = Split-Path -Parent $f
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (Test-Path -LiteralPath $f) {
        $bak = Join-Path $script:BackupDir ('fivem_cfg_{0:yyyyMMdd_HHmmss}.cfg' -f (Get-Date))
        Copy-Item -LiteralPath $f -Destination $bak -Force
        [void]$script:Journal.Add([pscustomobject]@{ Kind = 'File'; Path = $f; Backup = $bak })
        $lines = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue | Where-Object { $_ -notmatch 'str_maxVehicleTextureRes' })
    } else {
        [void]$script:Journal.Add([pscustomobject]@{ Kind = 'NewFile'; Path = $f })
        $lines = @()
    }
    $lines += 'seta "str_maxVehicleTextureRes" "512"'
    [IO.File]::WriteAllLines($f, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
    Write-Log '  - fivem.cfg: str_maxVehicleTextureRes = 512 (low-VRAM texture fix)'
}

# optional: stop real-time scanning of FiveM's own cache folder (removes scan hitches while assets stream in)
function Add-FiveMDefenderExclusion {
    if (-not (Get-Command Add-MpPreference -ErrorAction SilentlyContinue)) { Write-Log '  - Microsoft Defender not available - skipped'; return $false }
    $path = $script:FiveMApp
    try {
        $cur = @((Get-MpPreference -ErrorAction Stop).ExclusionPath)
        if ($cur -contains $path) { Write-Log '  - Defender exclusion already present'; return $true }
        Add-MpPreference -ExclusionPath $path -ErrorAction Stop
        [void]$script:Journal.Add([pscustomobject]@{ Kind = 'MpExcl'; Path = $path })
        Write-Log "  - Defender exclusion added: $path"
        return $true
    } catch {
        Write-Log ('  ! Defender exclusion failed (Tamper Protection or another antivirus?): ' + $_.Exception.Message)
        return $false
    }
}

function Get-FiveMChecklist([string]$Preset, [string]$Screen = 'Borderless') {
    $S = $script:Snap
    $L = New-Object System.Collections.Generic.List[string]
    $vram = if ($S -and $S.MainGPU) { [double]$S.MainGPU.VRAM } else { 0 }
    $hz   = if ($S) { [int](($S.GPUs | Measure-Object Hz -Maximum).Maximum) } else { 0 }
    $vend = if ($S -and $S.MainGPU) { $S.MainGPU.Vendor } else { '' }

    $L.Add('=== IN-GAME (Esc > Settings) ===')
    $L.Add('[TIP] Keyboard / Mouse > Mouse Input Method: Raw Input')
    $L.Add('[TIP] Camera > First Person Field of View: max - you see more of the fight around you')
    $L.Add('[TIP] Melee (ตีไม้): hold Aim to lock on before you swing; keep FPS steady in crowds (hits are checked on your own screen)')
    $L.Add('[TIP] Audio > Output: Headphones (footsteps and shot direction)')
    $L.Add(('[TIP] Graphics: Screen Type = {0}, Motion Blur OFF, V-Sync OFF, DirectX 11' -f $(if ($Screen -eq 'Fullscreen') { 'Fullscreen' } else { 'Windowed Borderless' })))
    $bud = if ($vram -ge 8) { '50-70%' } elseif ($vram -ge 6) { '35-50%' } elseif ($vram -gt 0) { '25-35%' } else { '25%' }
    $L.Add(('[TIP] Advanced > Extended Texture Budget: keep default; raise ONLY if textures fail to load, start around {0} for {1} GB VRAM (higher = more memory pressure)' -f $bud, $vram))
    $L.Add('[TIP] Advanced > High Detail Streaming While Flying: OFF')
    $L.Add('')
    $L.Add('=== FPS CAP ===')
    if ($hz -gt 60) { $L.Add(('[TIP] FreeSync / G-SYNC on: cap FPS at {0} (refresh {1} Hz - 3) in the GPU driver. Without adaptive sync: uncapped, or a cap you can hold in busy areas.' -f ($hz - 3), $hz)) }
    else { $L.Add('[TIP] Cap FPS at a value you can hold in the busiest area of your server - steady frametime beats a higher peak.') }
    $L.Add('')
    $L.Add('=== GPU DRIVER (add the FiveM_..._GTAProcess as a program profile) ===')
    switch ($vend) {
        'NVIDIA' {
            $L.Add('[TIP] NVIDIA Control Panel: Power management = Prefer maximum performance, Low Latency Mode = Ultra (if the game has no Reflex), Texture filtering - Quality = High performance')
            $L.Add('[TIP] Shader Cache Size: Driver default or larger - never disabled (prevents shader-compile stutter)')
        }
        'AMD' {
            $L.Add('[TIP] AMD Adrenalin > Gaming > FiveM: Radeon Anti-Lag ON, Radeon Chill OFF, Radeon Boost OFF, Enhanced Sync OFF, FreeSync ON')
            $L.Add('[TIP] Radeon Image Sharpening ~80%: far players look clearer at almost no FPS cost')
            $L.Add('[TIP] Keep the shader cache enabled (do not reset it before playing - it rebuilds with stutter)')
            $L.Add('[TIP] After a driver update or Factory Reset, set Anti-Lag and FreeSync in Adrenalin again (Factory Reset clears them)')
        }
        'Intel' { $L.Add('[TIP] Intel Graphics Software: Low Latency ON, keep the shader cache enabled') }
        default { $L.Add('[TIP] Update the GPU driver and keep its shader cache enabled') }
    }
    $L.Add('')
    $L.Add('=== OVERLAYS (turn off while playing FiveM) ===')
    $ov = @()
    $pn = @(Get-Process -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessName -Unique)
    function Has([string]$rx) { [bool]($pn | Where-Object { $_ -match $rx }) }
    if (Has '^steam$|^GameOverlayUI') { $ov += 'Steam: Settings > In Game > turn off "Enable the Steam Overlay while in-game"' }
    if (Has '^Discord$') { $ov += 'Discord: User Settings > Game Overlay > OFF' }
    if (Has '^Medal|^MedalEncoder') { $ov += 'Medal: turn off its in-game overlay in Medal settings, or quit Medal while playing' }
    if (Has '^Overwolf') { $ov += 'Overwolf: quit it, or disable its overlay for GTA V / FiveM' }
    if (Has '^DisplayFusion') {
        $gp = @(Get-FiveMGameProcs | Select-Object -First 1)
        $exe = if ($gp.Count) { $gp[0].ProcessName + '.exe' } else { 'FiveM_bXXXX_GTAProcess.exe' }
        $ov += "DisplayFusion: Settings > Compatibility > add $exe > Disable Application Hooks"
    }
    if (Has '^(MSIAfterburner|RTSS|RTSSHooksLoader64|EncoderServer)$') { $ov += 'MSI Afterburner / RTSS: close it, or use it ONLY as the FPS limiter' }
    if (Has '^(RadeonSoftware|AMDRSServ|AMDRSSrcExt)$') { $ov += 'Radeon Software: Adrenalin > Settings > Preferences > In-Game Overlay OFF (amdihk64 hook)' }
    if (Has '^(NVIDIA Overlay|NVIDIA Share)$') { $ov += 'NVIDIA overlay: NVIDIA App / GeForce Experience > Settings > In-game overlay OFF' }
    if ($ov.Count) { foreach ($x in $ov) { $L.Add('[!] ' + $x) } } else { $L.Add('[OK] No overlay apps detected') }
    $L.Add('')
    $L.Add('=== F8 CONSOLE (official FiveM commands) ===')
    $L.Add('[i] cl_drawperf true   - FPS, ping, packet loss, CPU/GPU load overlay')
    $L.Add('[i] cl_drawfps true    - FPS counter only')
    $L.Add('[i] resmon true        - which server script costs CPU (find the laggy resource)')
    if (Test-FiveMEnhanced) { $L.Add('[i] game_setDefaultEntityCapLimitToLow true - Enhanced only, helps low-end PCs in crowded areas') }
    $fx = Get-FiveMClientFacts
    $L.Add('')
    $L.Add('=== FiveM CLIENT ===')
    if ($fx.Channel -and $fx.Channel -ne 'production') { $L.Add(("[TIP] Update channel is '{0}' - less stable than Release. If FiveM crashes often: FiveM Settings > Game > Update Channel (NightFrame does not change it)." -f $fx.Channel)) }
    elseif ($fx.Channel) { $L.Add('[OK] Update channel: ' + $fx.Channel) }
    if ($fx.DrawCount -ge 2) { $L.Add(('[TIP] {0} cl_draw* overlays are on at the same time - each costs a little CPU; cl_drawFPS alone is enough' -f $fx.DrawCount)) }
    if ($fx.DevTools) { $L.Add('[TIP] nui_enableDevtools is on - you can turn it off if you do not make resources (F8: nui_enableDevtools false)') }
    $rsL = @(Find-ReShade | Where-Object { $_.Loaded })
    if ($rsL.Count) {
        $L.Add('[i] ' + (Get-ReShadeLabel $rsL[0]) + ' is loaded by FiveM')
        if ($Screen -eq 'Fullscreen') { $L.Add('[i] ReShade + Fullscreen: if it crashes at d3d11/dxgi on Alt+Tab, try Borderless') }
    }
    $L.Add('')
    $L.Add('=== EVERY TIME YOU PLAY ===')
    $L.Add('[TIP] Start FiveM, then press "Auto-boost detected" (Running processes tab) - priority + fastest cores')
    $L.Add('[TIP] Stutter only after a server/game update? Run Optimize for FiveM again with "Clear FiveM cache" ticked')
    return ($L -join "`r`n")
}

function Show-NFReport([string]$Title, [string]$Text) {
    $d = New-Object Windows.Forms.Form
    $d.Text = "NightFrame - $Title"
    try { $d.Icon = $form.Icon } catch {}
    $wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $d.Size = New-Object Drawing.Size([math]::Min(980, $wa.Width - 60), [math]::Min(720, $wa.Height - 60))
    $d.StartPosition = 'CenterParent'; $d.BackColor = $C_BG; $d.ForeColor = $C_TEXT; $d.Font = $FontUI
    $rt = New-Rtb
    $rt.Font = New-Object Drawing.Font('Consolas', 10)
    $bar = New-FlowBar
    $ok = New-Btn 'OK' 120 $true
    $ok.DialogResult = 'OK'
    $cp = New-Btn 'Copy to clipboard' 150
    $cp.Add_Click({ try { [Windows.Forms.Clipboard]::SetText($Text) } catch {} }.GetNewClosure())
    $bar.Controls.AddRange(@($ok, $cp))
    $d.Controls.Add($rt); $d.Controls.Add($bar)
    $d.AcceptButton = $ok
    $d.Add_Shown({ Write-Rich $rt $Text }.GetNewClosure())
    [void]$d.ShowDialog($form)
}

function Get-GtaPath {
    $ini = Join-Path $script:FiveMApp 'CitizenFX.ini'
    if (Test-Path -LiteralPath $ini) {
        $m = Select-String -LiteralPath $ini -Pattern '^\s*IVPath\s*=\s*(.+)$' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($m) { $p = $m.Matches[0].Groups[1].Value.Trim(); if (Test-Path -LiteralPath $p) { return $p } }
    }
    return $null
}

# Finds ReShade in the FiveM plugins folder (loaded by FiveM) and the GTA V folder (NOT loaded by FiveM =
# leftover from single-player). A proxy DLL counts only when it is ReShade itself (version info) or sits
# next to ReShade.ini - other mods are never touched.
function Find-ReShade {
    $plug = Join-Path $script:FiveMApp 'plugins'
    $dirs = @(@{ P = $plug; Loaded = $true }, @{ P = (Get-GtaPath); Loaded = $false }) | Where-Object { $_.P -and (Test-Path -LiteralPath $_.P) }
    $hits = @()
    foreach ($e in $dirs) {
        $d = $e.P
        $ini = Join-Path $d 'ReShade.ini'
        $hasIni = Test-Path -LiteralPath $ini
        $items = @(); $ver = ''; $dllName = ''
        foreach ($dll in @('dxgi.dll', 'd3d11.dll', 'd3d10.dll', 'd3d9.dll', 'ReShade64.dll', 'ReShade.dll')) {
            $f = Join-Path $d $dll
            if (-not (Test-Path -LiteralPath $f)) { continue }
            $vi = (Get-Item -LiteralPath $f).VersionInfo
            $isRs = (([string]$vi.ProductName + ' ' + [string]$vi.FileDescription) -match 'ReShade') -or ($dll -like 'ReShade*')
            if ($isRs -or $hasIni) {
                $items += $f
                if (-not $dllName) { $dllName = $dll; $ver = ([string]$vi.ProductVersion).Trim(); if (-not $ver) { $ver = ([string]$vi.FileVersion).Trim() } }
            }
        }
        if ($items.Count -or $hasIni) {
            foreach ($n in @('ReShade.ini', 'ReShade.log', 'ReShade.log1', 'ReShadePreset.ini', 'ReShade', 'reshade-shaders', 'reshade-presets')) {
                $f = Join-Path $d $n
                if (Test-Path -LiteralPath $f) { $items += $f }
            }
            $preset = ''
            if ($hasIni) {
                $m = Select-String -LiteralPath $ini -Pattern '^\s*PresetPath\s*=\s*(.+)$' -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($m) {
                    $pp = $m.Matches[0].Groups[1].Value.Trim()
                    $full = if ([IO.Path]::IsPathRooted($pp)) { $pp } else { Join-Path $d $pp }
                    $preset = Split-Path -Leaf $pp
                    # move the preset only when it lives in this same folder
                    if ((Test-Path -LiteralPath $full) -and ((Split-Path -Parent ([IO.Path]::GetFullPath($full))) -eq ([IO.Path]::GetFullPath($d).TrimEnd('\', '/')))) { $items += $full }
                }
            }
            $hits += [pscustomobject]@{
                Folder = $d; Loaded = [bool]$e.Loaded; Dll = $dllName; Version = $ver; Preset = $preset
                Items = @($items | Select-Object -Unique)
            }
        }
    }
    return $hits
}

function Get-ReShadeLabel($Hit) {
    $v = if ($Hit.Version) { ' ' + $Hit.Version } else { '' }
    $p = if ($Hit.Preset) { ', preset ' + $Hit.Preset } else { '' }
    $d = if ($Hit.Dll) { $Hit.Dll } else { 'ReShade.ini' }
    return ('ReShade{0} ({1}{2})' -f $v, $d, $p)
}

# Moves ONLY the ReShade that FiveM loads (plugins folder). Nothing is deleted; Restore all moves it back.
function Disable-ReShade {
    $hits = @(Find-ReShade | Where-Object { $_.Loaded })
    if (-not $hits.Count) { Write-Log '  - No ReShade in the FiveM plugins folder'; return 0 }
    $dest = Join-Path $script:BackupDir ('ReShade_{0:yyyyMMdd_HHmmss}' -f (Get-Date))
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    $n = 0
    foreach ($h in $hits) {
        foreach ($it in $h.Items) {
            $to = Join-Path $dest (Split-Path -Leaf $it)
            try {
                Move-Item -LiteralPath $it -Destination $to -Force -ErrorAction Stop
                [void]$script:Journal.Add([pscustomobject]@{ Kind = 'Move'; From = $it; To = $to })
                $n++
            } catch { Write-Log ("  ! Could not move {0}: {1}" -f $it, $_.Exception.Message) }
        }
        Write-Log ("  - {0} disabled in {1}" -f (Get-ReShadeLabel $h), $h.Folder)
    }
    Write-Log "  - ReShade files kept in $dest (Restore all puts them back)"
    return $n
}

# ===== (1) keep fivem.cfg profile_vidScreenType in sync with gta5_settings.xml Windowed =====
# Same GTA screen-type numbering in both files: 0 = Fullscreen, 1 = Windowed, 2 = Windowed Borderless.
# The line is only changed when it already exists - it is never added.
function Sync-FiveMScreenType([string]$Val) {
    $f = $script:FiveMCfg
    if (-not (Test-Path -LiteralPath $f)) { Write-Log '  - fivem.cfg not found - screen type set in gta5_settings.xml only'; return $false }
    $bytes  = [IO.File]::ReadAllBytes($f)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $x = [IO.File]::ReadAllText($f)
    $rx = '(?mi)^(\s*seta\s+"?profile_vidScreenType"?\s+)"?([^"\s]*)"?'
    $m = [regex]::Match($x, $rx)
    if (-not $m.Success) { Write-Log '  - fivem.cfg has no profile_vidScreenType line - left unchanged'; return $false }
    if ($m.Groups[2].Value -eq $Val) { Write-Log "  - fivem.cfg profile_vidScreenType already $Val"; return $true }
    $bak = Join-Path $script:BackupDir ('fivem_cfg_{0:yyyyMMdd_HHmmss_fff}.cfg' -f (Get-Date))
    Copy-Item -LiteralPath $f -Destination $bak -Force
    [void]$script:Journal.Add([pscustomobject]@{ Kind = 'File'; Path = $f; Backup = $bak })
    $x = [regex]::Replace($x, $rx, ('${1}"' + $Val + '"'))
    [IO.File]::WriteAllText($f, $x, (New-Object Text.UTF8Encoding($hasBom)))
    Write-Log ("  - fivem.cfg profile_vidScreenType {0} -> {1}" -f $m.Groups[2].Value, $Val)
    return $true
}

# ===== (5) preset drift: remember what NightFrame wrote, compare on every scan =====
$script:FiveMStateFile = Join-Path $script:BackupDir 'fivem_preset_last.json'
$script:FiveMStateOld  = Join-Path $script:AppDir 'fivem_preset_state.json'
function Save-FiveMPresetState([string]$Preset, [string]$Screen, $Written) {
    try {
        $o = [ordered]@{ Preset = $Preset; Screen = $Screen; Time = (Get-Date).ToString('yyyy-MM-dd HH:mm'); Values = $Written }
        ConvertTo-Json -InputObject $o -Depth 4 | Set-Content -LiteralPath $script:FiveMStateFile -Encoding UTF8
    } catch {}
}
function Get-FiveMDrift {
    $sf = if (Test-Path -LiteralPath $script:FiveMStateFile) { $script:FiveMStateFile } elseif (Test-Path -LiteralPath $script:FiveMStateOld) { $script:FiveMStateOld } else { $null }
    if (-not $sf -or -not (Test-Path -LiteralPath $script:FiveMSettings)) { return $null }
    try {
        $st = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $sf -Raw -Encoding UTF8)
        $x  = [IO.File]::ReadAllText($script:FiveMSettings)
        $diff = @()
        foreach ($pr in $st.Values.PSObject.Properties) {
            $m = [regex]::Match($x, '<' + [regex]::Escape($pr.Name) + '\s+value="([^"]*)"')
            if ($m.Success -and $m.Groups[1].Value -ne [string]$pr.Value) {
                $diff += [pscustomobject]@{ Name = $pr.Name; Set = [string]$pr.Value; Now = $m.Groups[1].Value }
            }
        }
        return [pscustomobject]@{ Preset = $st.Preset; Screen = $st.Screen; Time = $st.Time; Diff = $diff }
    } catch { return $null }
}

# ===== (8) read-only facts about the FiveM client config =====
function Get-FiveMClientFacts {
    $r = [ordered]@{ Channel = ''; DrawCount = 0; DevTools = $false; ScreenType = '' }
    $ini = Join-Path $script:FiveMApp 'CitizenFX.ini'
    if (Test-Path -LiteralPath $ini) {
        $m = Select-String -LiteralPath $ini -Pattern '^\s*UpdateChannel\s*=\s*(\S+)' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($m) { $r.Channel = $m.Matches[0].Groups[1].Value.Trim() }
    }
    if (Test-Path -LiteralPath $script:FiveMCfg) {
        $c = [IO.File]::ReadAllText($script:FiveMCfg)
        $r.DrawCount = ([regex]::Matches($c, '(?mi)^\s*seta\s+"?cl_draw\w+"?\s+"?(true|1)"?')).Count
        $r.DevTools  = [regex]::IsMatch($c, '(?mi)^\s*seta\s+"?nui_enableDevtools"?\s+"?(true|1)"?')
        $m = [regex]::Match($c, '(?mi)^\s*seta\s+"?profile_vidScreenType"?\s+"?([^"\s]*)"?')
        if ($m.Success) { $r.ScreenType = $m.Groups[1].Value }
    }
    return [pscustomobject]$r
}

# ===== (4) Crash check - read only =====
function Get-FiveMCrashReport {
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add('=== FiveM CRASH CHECK (read only - no file is changed) ===')
    $logDir   = Join-Path $script:FiveMApp 'logs'
    $crashDir = Join-Path $script:FiveMApp 'crashes'
    $modRx  = '([A-Za-z0-9_\-\.]+\.(dll|exe))\+([0-9A-Fa-f]{2,})'
    $crashRx = 'stop working|Crash signature|caused .* to stop|Unhandled exception|An error at'
    $tsRx   = '^\[\s*(\d+)\]'
    $today  = (Get-Date).Date
    $mods = @()

    # --- crash dumps
    $dumps = @()
    if (Test-Path -LiteralPath $crashDir) { $dumps = @(Get-ChildItem -LiteralPath $crashDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending) }
    $dumpsToday = @($dumps | Where-Object { $_.LastWriteTime -ge $today -and $_.Extension -eq '.dmp' }).Count
    foreach ($c in ($dumps | Where-Object { $_.Length -lt 2MB -and $_.Extension -in '.json', '.txt', '.log', '' } | Select-Object -First 5)) {
        try { foreach ($m in [regex]::Matches([IO.File]::ReadAllText($c.FullName), $modRx)) { $mods += $m.Value } } catch {}
    }

    # --- logs: crashes today = logs from today that contain a crash line
    $logs = @()
    if (Test-Path -LiteralPath $logDir) { $logs = @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending) }
    $logCrashToday = 0
    foreach ($lg in ($logs | Where-Object { $_.LastWriteTime -ge $today })) {
        try { if (Select-String -LiteralPath $lg.FullName -Pattern $crashRx -Quiet -ErrorAction Stop) { $logCrashToday++ } } catch {}
    }
    $crashesToday = [math]::Max($dumpsToday, $logCrashToday)

    $crashLine = ''; $videoNote = ''; $gfxMods = @(); $log = $null
    if ($logs.Count) {
        $log = $logs[0]
        $lines = @(Get-Content -LiteralPath $log.FullName -Tail 8000 -ErrorAction SilentlyContinue)
        $ci = -1
        for ($i = $lines.Count - 1; $i -ge 0; $i--) { if ($lines[$i] -match $crashRx) { $ci = $i; break } }
        foreach ($ln in $lines) { if ($ln -match 'Loaded graphics mod') { $gfxMods += ($ln -replace '^.*Loaded graphics mod[:\s]*', '').Trim() } }
        $gfxMods = @($gfxMods | Where-Object { $_ } | Select-Object -Unique)
        if ($ci -ge 0) {
            $crashLine = $lines[$ci].Trim()
            foreach ($m in [regex]::Matches($crashLine, $modRx)) { $mods += $m.Value }
            $cts = $null; if ($lines[$ci] -match $tsRx) { $cts = [long]$Matches[1] }
            $found = $false; $gap = $null
            for ($i = $ci; $i -ge 0; $i--) {
                if ($lines[$i] -notmatch 'Changing video mode') { continue }
                if ($null -ne $cts -and $lines[$i] -match $tsRx) {
                    $d = $cts - [long]$Matches[1]
                    if ($d -ge 0 -and $d -le 30000) { $found = $true; $gap = $d }
                    break
                } elseif ($null -eq $cts -and ($ci - $i) -le 400) { $found = $true; break }
            }
            if ($found -and $null -ne $gap) { $videoNote = ('[!] "Changing video mode" {0:N1} s before the crash (screen-mode switch)' -f ($gap / 1000.0)) }
            elseif ($found) { $videoNote = '[!] "Changing video mode" shortly before the crash (log has no timestamps)' }
            else { $videoNote = '[i] no "Changing video mode" in the 30 s before the crash' }
        }
    }

    if (-not $crashLine -and $crashesToday -eq 0) {
        $L.Add('[OK] No FiveM crash found')
        if ($log) { $L.Add(('[i] latest log: {0} ({1:yyyy-MM-dd HH:mm})' -f $log.Name, $log.LastWriteTime)) }
        if ($dumps.Count) { $L.Add(('[i] older crash files: {0}, newest {1:yyyy-MM-dd HH:mm}' -f $dumps.Count, $dumps[0].LastWriteTime)) }
        if ($gfxMods.Count) { $L.Add('[i] graphics mod loaded: ' + ($gfxMods -join ', ')) }
        return ($L -join "`r`n")
    }

    $mods = @($mods | Select-Object -Unique)
    $L.Add(('[i] crashes today: {0}' -f $crashesToday))
    if ($log) { $L.Add(('[i] latest log: {0} ({1:yyyy-MM-dd HH:mm})' -f $log.Name, $log.LastWriteTime)) }
    if ($crashLine) { $L.Add('[!] crash line: ' + $crashLine) } else { $L.Add('[i] the latest log has no crash line (the crash is in an older session)') }
    if ($mods.Count) { $L.Add('[!] module + offset: ' + ($mods -join ', ')) }
    if ($videoNote) { $L.Add($videoNote) }
    $L.Add($(if ($gfxMods.Count) { '[i] graphics mod loaded: ' + ($gfxMods -join ', ') } else { '[i] no "Loaded graphics mod" in the latest log' }))

    $L.Add('')
    $L.Add('=== WHAT TO DO ===')
    $gpu  = [bool]($mods | Where-Object { $_ -match '^(d3d11|d3d12|dxgi|d3d10|amdxx64|amdxc64|atidxx64|aticfx64|nvwgf2umx|nvldumdx|igd10iumd64|igd12umd64)\.dll' })
    $game = [bool]($mods | Where-Object { $_ -match '^(GTA5|FiveM_|citizen-|gta-)' })
    $rs = @(Find-ReShade | Where-Object { $_.Loaded })
    if ($gpu) {
        $L.Add('[i] Crash inside DirectX / the GPU driver (screen output).')
        $L.Add('[TIP] Turn off overlays that hook into the game (Steam, Discord, Medal, Overwolf, DisplayFusion, AMD/NVIDIA overlay, RTSS).')
        $L.Add('[TIP] Keep the GPU driver up to date (clean install / Factory Reset if crashes continue).')
        if ($videoNote -like '`[!`]*') { $L.Add('[TIP] It followed a screen-mode switch: if it keeps happening on Alt+Tab, try Screen mode Borderless.') }
        if ($rs.Count -or $gfxMods.Count) { $L.Add('[TIP] Graphics mod loaded (' + $(if ($rs.Count) { Get-ReShadeLabel $rs[0] } else { $gfxMods -join ', ' }) + '): to rule it out, tick "Temporarily disable ReShade" for one session.') }
    } elseif ($game) {
        $L.Add('[i] Crash inside the game / FiveM itself.')
        $L.Add('[TIP] Try another server: if only one server crashes, it is that server''s resources.')
        $L.Add('[TIP] Crashes after an update: Optimize for FiveM > Clear FiveM cache.')
        $f = Get-FiveMClientFacts
        if ($f.Channel -and $f.Channel -ne 'production') { $L.Add("[TIP] Update channel is '$($f.Channel)': FiveM Settings > Game > Update Channel > Release if crashes continue.") }
    } elseif ($mods.Count) {
        $L.Add('[i] Module not in NightFrame''s list - keep the crash zip (Save information) for whoever helps you.')
    } else {
        $L.Add('[i] No module found in the log. Press "Save information" in the FiveM crash window next time and keep the zip.')
    }
    return ($L -join "`r`n")
}

function Get-FiveMExePaths {
    $list = New-Object 'System.Collections.Generic.HashSet[string]'
    $root = Split-Path -Parent $script:FiveMApp
    $fx = Join-Path $root 'FiveM.exe'
    if (Test-Path -LiteralPath $fx) { [void]$list.Add($fx) }
    $sub = Join-Path $script:FiveMApp 'data\cache\subprocess'
    foreach ($b in $script:FiveMBuilds) { [void]$list.Add((Join-Path $sub "FiveM_${b}GTAProcess.exe")) }
    if (Test-Path -LiteralPath $sub) {
        Get-ChildItem -LiteralPath $sub -Filter 'FiveM_*.exe' -ErrorAction SilentlyContinue | ForEach-Object { [void]$list.Add($_.FullName) }
    }
    foreach ($p in Get-FiveMGameProcs) { try { if ($p.Path) { [void]$list.Add($p.Path) } } catch {} }
    $ini = Join-Path $script:FiveMApp 'CitizenFX.ini'
    if (Test-Path -LiteralPath $ini) {
        $m = Select-String -LiteralPath $ini -Pattern '^\s*IVPath\s*=\s*(.+)$' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($m) { [void]$list.Add((Join-Path $m.Matches[0].Groups[1].Value.Trim() 'GTA5.exe')) }
    }
    return @($list)
}

function Set-FiveMGpuPreference {
    if (-not ($script:Snap -and $script:Snap.HybridGfx)) { Write-Log '  - GPU preference skipped: this PC has one graphics card (nothing to choose)'; return $false }
    $paths = @(Get-FiveMExePaths)
    foreach ($path in $paths) { Set-Reg 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences' $path 'GpuPreference=2;' 'String' }
    Write-Log ('  - High-performance GPU forced for {0} FiveM/GTA executables' -f $paths.Count)
    return $true
}

function Close-BackgroundApps {
    $rx = '^(chrome|msedge|firefox|opera|opera_gx|brave|vivaldi|EpicGamesLauncher|EpicWebHelper|EADesktop|EABackgroundService|UbisoftConnect|upc|Battle\.net|GalaxyClient|RiotClientServices|RiotClientUx|RiotClientUxRender|OneDrive|Dropbox|GoogleDriveFS|Teams|ms-teams|Zoom|Slack|Skype|wallpaper32|wallpaper64|webwallpaper32|AdobeIPCBroker|CCXProcess|Creative Cloud)$'
    $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $rx })
    if (-not $procs.Count) { Write-Log '  - No background apps to close'; return }
    $names = ($procs | Select-Object -ExpandProperty ProcessName -Unique) -join ', '
    $r = Show-Msg "Close these apps now? Unsaved work in them will be lost.`n`n$names`n`n(Steam, Discord, OBS and mouse/keyboard software are kept.)" 'YesNo' 'Warning'
    if ($r -ne 'Yes') { Write-Log '  - Closing background apps skipped'; return }
    foreach ($p in $procs) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch {} }
    Write-Log "  - Closed: $names"
}

function Invoke-FiveMBoostNow([string]$Prof) {
    $n = 0
    foreach ($p in Get-FiveMGameProcs) {
        $o = [pscustomobject]@{ Id = $p.Id; Name = $p.ProcessName }
        Set-ProcPriority $o $(if ($Prof -eq 'Gaming + Streaming') { 'AboveNormal' } else { 'High' })
        [void](Set-PCoreAffinity $p.Id $p.ProcessName)
        $n++
    }
    if ($Prof -eq 'Gaming + Streaming') {
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(obs64|obs32|obs|Streamlabs OBS|Streamlabs Desktop)$' })) {
            Set-ProcPriority ([pscustomobject]@{ Id = $p.Id; Name = $p.ProcessName }) 'High'
        }
    }
    return $n
}

function Show-FiveMDialog {
    $hasFile = Test-Path -LiteralPath $script:FiveMSettings
    $hasApp  = Test-Path -LiteralPath $script:FiveMApp
    $mask    = Get-PCoreMask

    $d = New-Object Windows.Forms.Form
    $d.Text = 'NightFrame - Optimize for FiveM'
    try { $d.Icon = $form.Icon } catch {}
    $d.Size = New-Object Drawing.Size(760, 700)
    $d.StartPosition = 'CenterParent'; $d.FormBorderStyle = 'FixedDialog'; $d.MaximizeBox = $false; $d.MinimizeBox = $false
    $d.BackColor = $C_BG; $d.ForeColor = $C_TEXT; $d.Font = $FontUI

    $y = 14
    $h = New-Object Windows.Forms.Label
    $h.Text = 'OPTIMIZE FOR FiveM'; $h.Font = New-Object Drawing.Font('Segoe UI Black', 15); $h.ForeColor = $C_ORG; $h.AutoSize = $true
    $h.Location = New-Object Drawing.Point(16, $y); $d.Controls.Add($h); $y += 40

    $info = New-Object Windows.Forms.Label
    $info.AutoSize = $false; $info.Size = New-Object Drawing.Size(700, 60); $info.ForeColor = $C_DIM
    $info.Location = New-Object Drawing.Point(18, $y); $info.UseMnemonic = $false
    $info.Text = ("FiveM: {0}    Graphics file: {1}    Running now: {2}`r`nProfile: {3}    PC class: {5}    CPU pinning: {4}" -f `
        $(if ($hasApp) { 'found' } else { 'NOT found' }), $(if ($hasFile) { 'found' } else { 'NOT found (start FiveM once)' }),
        $(if ((Get-FiveMAllProcs).Count) { 'yes' } else { 'no' }), $cbProfile.SelectedItem,
        $script:CoreMaskLabel, $(if ($script:Snap) { $script:Snap.Tier } else { '?' }))
    $d.Controls.Add($info); $y += 62

    function Add-Cb([string]$Text, [bool]$On, [bool]$Enabled = $true, [int]$Indent = 0) {
        $c = New-Object Windows.Forms.CheckBox
        $c.Text = $Text; $c.Checked = ($On -and $Enabled); $c.Enabled = $Enabled
        $c.AutoSize = $true; $c.UseMnemonic = $false; $c.ForeColor = $C_TEXT
        $c.Location = New-Object Drawing.Point((18 + $Indent), $script:dlgY)
        $d.Controls.Add($c); $script:dlgY += 28
        return $c
    }
    $script:dlgY = $y
    $cbWin   = Add-Cb 'Windows gaming tweaks - all recommended items incl. input lag (Tweaks tab)' $true
    $cbGfx   = Add-Cb 'FiveM graphics preset (backup of your current settings is kept)' $true $hasFile
    function Add-Rb([string]$Text, [System.Drawing.Color]$Color) {
        $r = New-Object Windows.Forms.RadioButton
        $r.Text = $Text; $r.AutoSize = $true; $r.UseMnemonic = $false; $r.ForeColor = $Color; $r.Enabled = $hasFile
        $r.Location = New-Object Drawing.Point(44, $script:dlgY); $d.Controls.Add($r); $script:dlgY += 26
        return $r
    }
    $rbStar = Add-Rb 'STAR (DARUMA)  -  pro PvP file from your STAR folder: lowest shadows / water / shaders, sharp textures' $C_GREEN
    $rbExt = Add-Rb 'EXTREME  -  max FPS at any cost: no grass, minimal effects, shortest draw distance' $C_ORG
    $rbMax = Add-Rb 'COMPETITIVE  -  very high FPS + clean visibility for fights (recommended)' $C_ACC
    $rbBal = Add-Rb 'BALANCED  -  high FPS but keeps the look (RP / streaming)' $C_TEXT
    $rbStar.Checked = $true
    $script:dlgY += 6
    $lblScr = New-Object Windows.Forms.Label
    $lblScr.Text = 'Screen mode:'; $lblScr.AutoSize = $true; $lblScr.ForeColor = $C_DIM
    $lblScr.Location = New-Object Drawing.Point(44, ($script:dlgY + 3)); $d.Controls.Add($lblScr)
    $pnlScr = New-Object Windows.Forms.Panel
    $pnlScr.Location = New-Object Drawing.Point(140, $script:dlgY); $pnlScr.Size = New-Object Drawing.Size(600, 26)
    $rbBdr = New-Object Windows.Forms.RadioButton
    $curWin = $null
    if ($hasFile) { try { $curWin = Get-XmlValue ([IO.File]::ReadAllText($script:FiveMSettings)) 'Windowed' } catch {} }
    $rbBdr.Text = 'Borderless (most stable)'; $rbBdr.AutoSize = $true; $rbBdr.Checked = ($curWin -ne '0'); $rbBdr.Enabled = $hasFile
    $rbBdr.Location = New-Object Drawing.Point(0, 0); $rbBdr.ForeColor = $C_GREEN
    $rbFul = New-Object Windows.Forms.RadioButton
    $rbFul.Text = 'Fullscreen (lowest input lag)'; $rbFul.AutoSize = $true; $rbFul.Enabled = $hasFile; $rbFul.Checked = ($curWin -eq '0')
    $rbFul.Location = New-Object Drawing.Point(330, 0); $rbFul.ForeColor = $C_TEXT
    $pnlScr.Controls.AddRange(@($rbBdr, $rbFul)); $d.Controls.Add($pnlScr)
    $script:dlgY += 30
    $defPreset = 'Star'
    $defScreen = if ($rbFul.Checked) { 'Fullscreen' } else { 'Borderless' }
    $userVals  = if ($hasFile) { Get-FiveMUserValues $defPreset $defScreen } else { [ordered]@{} }
    $keepText  = if ($userVals.Count) { ('Keep my in-game tweaks - {0} of your values differ from the preset and will not be touched' -f $userVals.Count) } else { 'Keep my in-game tweaks - only change values you have not adjusted yourself' }
    $cbKeep    = Add-Cb $keepText ([bool]$userVals.Count) $hasFile 26
    if ($userVals.Count) { $cbKeep.ForeColor = $C_GREEN }
    $script:dlgY += 4
    $cbCache = Add-Cb 'Clear FiveM cache - only if stutter / texture loss started after an update (game files kept)' $false $hasApp
    $cbPrio  = Add-Cb 'Always start FiveM with high priority' $true
    $cbPin   = Add-Cb 'Keep FiveM on the fastest cores (Auto-boost does it every time FiveM runs)' $true ([bool]$mask)
    $hyb     = [bool]($script:Snap -and $script:Snap.HybridGfx)
    $cbGpu   = Add-Cb $(if ($hyb) { 'Force the high-performance GPU for FiveM (two graphics cards found)' } else { 'Force the high-performance GPU - not needed: one graphics card' }) $hyb $hyb
    $lowV    = [bool]($script:Snap -and $script:Snap.MainGPU -and $script:Snap.MainGPU.VRAM -gt 0 -and $script:Snap.MainGPU.VRAM -le 4)
    $cbTune  = Add-Cb 'FiveM client options from STAR: in-process NUI GPU, AMD Anti-Lag (AMD cards), NUI devtools off' $true $hasApp
    $cbCam   = Add-Cb 'STAR camera: close third-person on foot (see the whole fight), far camera in vehicles' $false
    $cbFso   = Add-Cb 'Disable fullscreen optimizations for FiveM (true exclusive Fullscreen = lowest input lag; off by default with ReShade)' (-not @(Find-ReShade | Where-Object { $_.Loaded }).Count) $hasApp
    $cbVram  = Add-Cb 'Low-VRAM texture fix: cap vehicle textures at 512 (official FiveM setting, GPUs with 4 GB or less)' $lowV $lowV
    $cbDef   = Add-Cb 'Defender: skip scanning the FiveM cache folder (fewer streaming hitches; slightly less protection)' $false
    $rsAll   = @(Find-ReShade)
    $rsLoad  = @($rsAll | Where-Object { $_.Loaded })
    $rsLeft  = @($rsAll | Where-Object { -not $_.Loaded })
    $rsText  = if ($rsLoad.Count) { 'Temporarily disable ' + (Get-ReShadeLabel $rsLoad[0]) + ' - moved to Backups, Restore all puts it back' } else { 'Temporarily disable ReShade - not found in the FiveM plugins folder' }
    $cbRs    = Add-Cb $rsText $false ([bool]$rsLoad.Count)
    if ($rsLoad.Count) { $cbRs.ForeColor = $C_ORG }
    if ($rsLeft.Count) {
        $lblLeft = New-Object Windows.Forms.Label
        $lblLeft.AutoSize = $true; $lblLeft.UseMnemonic = $false; $lblLeft.ForeColor = $C_DIM
        $lblLeft.Text = ('       Leftover in the GTA V folder (FiveM does not load it): ' + (Get-ReShadeLabel $rsLeft[0]))
        $lblLeft.Location = New-Object Drawing.Point(18, $script:dlgY); $d.Controls.Add($lblLeft); $script:dlgY += 24
    }
    $cbBg    = Add-Cb 'Close background apps now (browsers, other launchers, cloud sync) - asks first' $false
    $script:dlgY += 8

    $lblWarn = New-Object Windows.Forms.Label
    $lblWarn.AutoSize = $false; $lblWarn.Size = New-Object Drawing.Size(700, 40); $lblWarn.ForeColor = $C_TIP; $lblWarn.UseMnemonic = $false
    $lblWarn.Location = New-Object Drawing.Point(18, $script:dlgY); $d.Controls.Add($lblWarn); $script:dlgY += 42
    $hiEnd = [bool]($script:Snap -and $script:Snap.Tier -eq 'High-end')
    $rsOn  = [bool]$rsLoad.Count
    $upd = {
        $w = @()
        if ($rbExt.Checked -and $hiEnd) { $w += '[i] Your PC is strong enough for COMPETITIVE: clearer picture, almost the same FPS.' }
        if ($rbFul.Checked -and $rsOn -and -not $cbRs.Checked) { $w += '[i] ReShade + Fullscreen: if it crashes at d3d11/dxgi on Alt+Tab, try Borderless.' }
        $lblWarn.Text = ($w -join "`r`n")
    }.GetNewClosure()
    foreach ($c in @($rbStar, $rbExt, $rbMax, $rbBal, $rbBdr, $rbFul, $cbRs)) { $c.Add_CheckedChanged($upd) }
    & $upd

    $note = New-Object Windows.Forms.Label
    $note.AutoSize = $false; $note.Size = New-Object Drawing.Size(700, 64); $note.ForeColor = $C_DIM; $note.UseMnemonic = $false
    $note.Location = New-Object Drawing.Point(18, $script:dlgY)
    $note.Text = "FiveM must be closed for the graphics preset, cache and ReShade steps (you will be asked).`r`nEverything can be undone with 'Restore all'. Restart the PC once when finished."
    if (Test-FiveMEnhanced) { $note.Text += "`r`nFiveM for GTAV Enhanced found: the graphics preset is for FiveM (Legacy) - set Enhanced in-game with the checklist." }
    $d.Controls.Add($note); $script:dlgY += 66

    $ok = New-Btn 'Optimize now' 170 $true
    $ok.Location = New-Object Drawing.Point(330, $script:dlgY); $ok.DialogResult = 'OK'
    $cancel = New-Btn 'Cancel' 120
    $cancel.Location = New-Object Drawing.Point(530, $script:dlgY); $cancel.DialogResult = 'Cancel'
    $crashBtn = New-Btn 'Crash check' 130
    $crashBtn.Location = New-Object Drawing.Point(18, $script:dlgY)
    $crashBtn.Add_Click({ Show-NFReport 'FiveM crash check' (Get-FiveMCrashReport) })
    $combBtn = New-Btn 'Combat check' 130
    $combBtn.Location = New-Object Drawing.Point(160, $script:dlgY)
    $combBtn.Add_Click({ Show-NFReport 'Combat check' (Get-CombatReport) })
    $d.Controls.AddRange(@($crashBtn, $combBtn, $ok, $cancel)); $d.AcceptButton = $ok; $d.CancelButton = $cancel
    $d.ClientSize = New-Object Drawing.Size(740, ($script:dlgY + 52))

    if ($d.ShowDialog($form) -ne 'OK') { return $null }
    return @{
        Win = $cbWin.Checked; Gfx = $cbGfx.Checked; Preset = $(if ($rbStar.Checked) { 'Star' } elseif ($rbExt.Checked) { 'Extreme' } elseif ($rbMax.Checked) { 'Competitive' } else { 'Balanced' })
        Tune = $cbTune.Checked; Cam = $cbCam.Checked; Fso = $cbFso.Checked
        Cache = $cbCache.Checked; Prio = $cbPrio.Checked; Pin = $cbPin.Checked; Gpu = $cbGpu.Checked; Bg = $cbBg.Checked
        Vram = $cbVram.Checked; Def = $cbDef.Checked; Rs = $cbRs.Checked; Keep = $cbKeep.Checked; Screen = $(if ($rbFul.Checked) { 'Fullscreen' } else { 'Borderless' })
    }
}

# Same defaults the FiveM dialog pre-ticks - used by the ONE-TAP button
function Get-FiveMDefaultOptions {
    $hasFile = Test-Path -LiteralPath $script:FiveMSettings
    $curWin = $null
    if ($hasFile) { try { $curWin = Get-XmlValue ([IO.File]::ReadAllText($script:FiveMSettings)) 'Windowed' } catch {} }
    $preset = 'Star'
    $screen = if ($curWin -eq '0') { 'Fullscreen' } else { 'Borderless' }
    $userVals = [ordered]@{}; if ($hasFile) { try { $userVals = Get-FiveMUserValues $preset $screen } catch {} }
    $lowV = [bool]($script:Snap -and $script:Snap.MainGPU -and $script:Snap.MainGPU.VRAM -gt 0 -and $script:Snap.MainGPU.VRAM -le 4)
    return @{
        Win = $true; Gfx = $hasFile; Preset = $preset; Screen = $screen; Keep = [bool]$userVals.Count
        Cache = $false; Prio = $true; Pin = [bool](Get-PCoreMask); Gpu = [bool]($script:Snap -and $script:Snap.HybridGfx)
        Vram = $lowV; Def = $false; Rs = $false; Bg = $false; Tune = (Test-Path -LiteralPath $script:FiveMCfg); Cam = $false
        Fso = ((Test-Path -LiteralPath $script:FiveMApp) -and -not @(Find-ReShade | Where-Object { $_.Loaded }).Count)
    }
}

function Invoke-FiveMOneTap {
    if ($script:Busy) { return }
    $running = [bool](Get-FiveMAllProcs).Count
    $msg = "ONE-CLICK FiveM will:`n`n" +
        " 1. Fix harmful leftovers of old tweak packs`n" +
        " 2. Apply every RECOMMENDED Windows / CPU / RAM / input / network tweak`n" +
        " 3. FiveM: full STAR (DARUMA) graphics + STAR client options" + $(if ($running) { ' - SKIPPED now: FiveM is open' } else { '' }) + "`n" +
        " 4. FiveM: high priority every launch, fastest cores, GPU preference`n" +
        " 5. Auto-lock FiveM + auto-clean RAM, then start FiveM for you`n`n" +
        "A backup is saved first - Restore all undoes everything.`n`n" +
        "YES = go (full STAR graphics, replaces your own in-game graphics changes)`n" +
        "NO  = go, but keep the graphics values you changed yourself in-game`n" +
        "CANCEL = do nothing"
    $ans = [string](Show-Msg $msg 'YesNoCancel' 'Question')
    if ($ans -ne 'Yes' -and $ans -ne 'No') { return }
    Invoke-Scan
    Write-Log '===== ONE-TAP FiveM BOOST ====='
    $script:NicTouched = $false
    $bad = @(); try { $bad = @(Get-OldTweakAudit | Where-Object { $_.Level -eq 'BAD' }) } catch {}
    foreach ($x in $bad) { try { & $x.Fix; Write-Log ('  - old tweak fixed: ' + $x.FixText) } catch { Write-Log ('  ! ' + $_.Exception.Message) } }
    if ($script:NicTouched) { foreach ($a in Get-WiredAdapters) { try { Restart-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction Stop } catch {} } }
    $script:OneTapFixed = $bad.Count
    $cbAutoRam.Checked = $true
    if ($cbLock) { $cbLock.Checked = $true }
    $opt = Get-FiveMDefaultOptions
    if ($ans -eq 'Yes') { $opt.Keep = $false }
    Invoke-FiveMOptimize $opt $true
}

function Start-FiveMGame {
    $exe = Join-Path $env:LOCALAPPDATA 'FiveM\FiveM.exe'
    if (-not (Test-Path -LiteralPath $exe)) { Write-Log "  ! FiveM.exe not found at $exe"; return $false }
    if ((Get-FiveMAllProcs).Count) { Write-Log '  - FiveM is already running'; return $true }
    try { Start-Process -FilePath $exe -ErrorAction Stop; Write-Log '  - FiveM started (Auto-lock will pin it as soon as the game loads)'; return $true }
    catch { Write-Log ('  ! Could not start FiveM: ' + $_.Exception.Message); return $false }
}

function Invoke-FiveMOptimize([hashtable]$Opt = $null, [bool]$OneTap = $false) {
    if (-not $script:Snap) { Invoke-Scan }
    $o = if ($Opt) { $Opt } else { Show-FiveMDialog }
    if (-not $o) { return }
    $prof = [string]$cbProfile.SelectedItem
    $script:PinFiveM = [bool]$o.Pin
    $done = New-Object System.Collections.Generic.List[string]

    if ($o.Gfx -or $o.Cache -or $o.Rs -or $o.Tune -or $o.Cam) {
        $running = @(Get-FiveMAllProcs)
        if ($running.Count -and $OneTap) {
            $o.Gfx = $false; $o.Cache = $false; $o.Rs = $false; $o.Tune = $false; $o.Cam = $false
            $done.Add('Graphics preset + FiveM client options skipped - FiveM was open (press ONE-TAP again with FiveM closed)')
        } elseif ($running.Count) {
            $r = Show-Msg "FiveM is running. The graphics preset, cache and ReShade steps need it closed.`n`nYes = close FiveM now and continue`nNo = skip those steps" 'YesNo' 'Question'
            if ($r -eq 'Yes') {
                foreach ($p in $running) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch {} }
                Start-Sleep -Seconds 3
                $done.Add('FiveM closed')
            } else { $o.Gfx = $false; $o.Cache = $false; $o.Rs = $false; $o.Tune = $false; $o.Cam = $false }
        }
    }

    Write-Log "===== OPTIMIZE FOR FiveM ($prof) ====="
    $script:NeedReboot = $false
    if ($o.Win) {
        Fill-Tweaks
        Set-Status 'FiveM: applying Windows gaming tweaks...'
        if (Invoke-ApplyTweaks $true $true) { $done.Add('Windows gaming + input-lag tweaks') }
        else { $done.Add('Windows tweaks were already applied') }
    }
    $script:Busy = $true
    $form.Cursor = 'WaitCursor'
    try {
        if ($o.Gfx)   { Set-Status 'FiveM: writing graphics preset...'; if (Set-FiveMGraphics $o.Preset $o.Screen $o.Keep) {
                $lr = $script:LastPresetResult
                if ($o.Keep -and $lr.Kept) { $done.Add(("Graphics preset {0}: {1} values written, {2} of your in-game values kept" -f $o.Preset.ToUpper(), $lr.Written, $lr.Kept)) }
                else { $done.Add("Graphics preset: $($o.Preset.ToUpper()) ($($o.Screen), V-Sync off, full refresh rate)") }
            } }
        if ($o.Cache) { Set-Status 'FiveM: clearing cache...'; Clear-FiveMCache; $done.Add('FiveM cache cleared (game files kept)') }
        if ($o.Prio)  { Set-Status 'FiveM: setting permanent priority...'; Set-FiveMPriority $prof; $done.Add('FiveM always starts with high priority') }
        if ($o.Gpu)   { if (Set-FiveMGpuPreference) { $done.Add('FiveM forced onto the high-performance GPU') } }
        if ($o.Tune)  { $tn = Set-FiveMClientTune; $done.Add($(if ($tn -gt 0) { "FiveM client options from STAR: $tn value(s) set (in-process NUI GPU, AMD Anti-Lag, devtools off)" } else { 'FiveM client options from STAR were already set' })) }
        if ($o.Cam)   { Set-FiveMStarCamera; $done.Add('STAR camera (close on foot, far in vehicles)') }
        if ($o.Fso)   { $fc = Set-FiveMNoFSO; $done.Add("Fullscreen optimizations off for FiveM ($fc program(s)) - true exclusive Fullscreen") }
        if ($o.Vram)  { Set-FiveMLowVram; $done.Add('Low-VRAM texture fix (vehicle textures capped at 512)') }
        if ($o.Def)   { if (Add-FiveMDefenderExclusion) { $done.Add('Defender skips the FiveM cache folder') } }
        if ($o.Rs)    { Set-Status 'FiveM: disabling ReShade...'; $rn = Disable-ReShade; if ($rn) { $done.Add("ReShade disabled ($rn items moved to C:\ProgramData\NightFrame\Backups\ReShade_<date>)") } }
        if ($o.Bg)    { Close-BackgroundApps; $done.Add('Background apps checked') }
        ipconfig /flushdns 2>&1 | Out-Null
        $f = Save-Journal
        if ($f) { Write-Log "Backup saved: $f" }
        $n = Invoke-FiveMBoostNow $prof
        if ($n) { $done.Add("FiveM boosted now ($n process)") }
    } catch {
        Write-Log ('! FiveM optimize error: ' + $_.Exception.Message)
    } finally {
        $form.Cursor = 'Default'
        $script:Busy = $false
    }
    Invoke-Scan
    if ($OneTap) {
        $done.Insert(0, ('{0} harmful old-tweak value(s) fixed' -f [int]$script:OneTapFixed))
        $done.Add('Auto-lock FiveM ON + Auto-clean RAM ON (Live monitor tab - keep NightFrame open or minimized)')
    }
    $report = "=== FiveM OPTIMIZATION DONE ===`r`n" + (($done | ForEach-Object { '[OK] ' + $_ }) -join "`r`n") + "`r`n`r`n" + (Get-FiveMChecklist $o.Preset $o.Screen)
    Show-NFReport 'FiveM checklist' $report
    if ($script:NeedReboot) {
        $r = Show-Msg $(if ($OneTap) { "A restart is needed for some changes (do it once).`n`nYES = restart now`nNO = restart later and start FiveM now" } else { "A restart is needed for some changes. Restart now?" }) 'YesNo' 'Question'
        if ($r -eq 'Yes') { Restart-Computer -Force; return }
    }
    if ($OneTap -and -not (Get-FiveMAllProcs).Count) { [void](Start-FiveMGame) }
}

# ------------------------------------------------- Valorant / PUBG ----
# Kernel anti-cheat games (Vanguard, BattlEye, EAC, Ricochet, ACE): NightFrame never opens the running game
# process. Priority is set the Windows way (Image File Execution Options, read by Windows at launch).
$script:AcGameRx = '^(VALORANT-Win64-Shipping|TslGame|FortniteClient-Win64-Shipping|r5apex|r5apex_dx12|RainbowSix|RainbowSix_Vulkan|cod|ModernWarfare|BlackOps.*|Warzone.*|DeltaForceClient-Win64-Shipping|EscapeFromTarkov|bf2042|bf6|Marvel-Win64-Shipping)$'

function Get-UninstallLocation([string]$NameRx) {
    $roots = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($r in $roots) {
        foreach ($k in @(Get-ChildItem -LiteralPath $r -ErrorAction SilentlyContinue)) {
            $dn = [string]$k.GetValue('DisplayName', ''); $id = $k.PSChildName
            if ($dn -match $NameRx -or $id -match $NameRx) {
                $loc = [string]$k.GetValue('InstallLocation', '')
                if ($loc -and (Test-Path -LiteralPath $loc)) { return $loc.TrimEnd('\') }
            }
        }
    }
    return $null
}

function Get-SteamLibraries {
    $libs = @()
    $sp = [string](Get-RegValue 'HKCU:\Software\Valve\Steam' 'SteamPath' '')
    if (-not $sp) { $sp = [string](Get-RegValue 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' 'InstallPath' '') }
    if ($sp) {
        $sp = $sp -replace '/', '\'
        $libs += $sp
        $vdf = Join-Path $sp 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdf) {
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf), '"path"\s+"([^"]+)"')) { $libs += ($m.Groups[1].Value -replace '\\\\', '\') }
        }
    }
    return @($libs | Select-Object -Unique)
}

# Installed competitive games: name, exe file name (for IFEO), full path (for GPU / fullscreen settings)
function Get-CompGames {
    $list = New-Object System.Collections.Generic.List[object]
    $val = Get-UninstallLocation '^(VALORANT|Riot Game valorant\.live)'
    if (-not $val) { foreach ($d in 'C:\Riot Games\VALORANT\live', 'D:\Riot Games\VALORANT\live', 'E:\Riot Games\VALORANT\live') { if (Test-Path -LiteralPath $d) { $val = $d; break } } }
    $vexe = if ($val) { Join-Path $val 'ShooterGame\Binaries\Win64\VALORANT-Win64-Shipping.exe' } else { $null }
    $list.Add([pscustomobject]@{ Name = 'VALORANT'; Exe = 'VALORANT-Win64-Shipping.exe'; Path = $(if ($vexe -and (Test-Path -LiteralPath $vexe)) { $vexe } else { $null }); AntiCheat = 'Riot Vanguard' })
    $pexe = $null
    $ploc = Get-UninstallLocation '^(PUBG: BATTLEGROUNDS|Steam App 578080)$'
    if ($ploc) { $c = Join-Path $ploc 'TslGame\Binaries\Win64\TslGame.exe'; if (Test-Path -LiteralPath $c) { $pexe = $c } }
    if (-not $pexe) {
        foreach ($l in Get-SteamLibraries) { $c = Join-Path $l 'steamapps\common\PUBG\TslGame\Binaries\Win64\TslGame.exe'; if (Test-Path -LiteralPath $c) { $pexe = $c; break } }
    }
    $list.Add([pscustomobject]@{ Name = 'PUBG: BATTLEGROUNDS'; Exe = 'TslGame.exe'; Path = $pexe; AntiCheat = 'BattlEye' })
    return $list
}

# What the anti-cheat needs from Windows (read only - NightFrame never turns security features off)
function Get-AntiCheatCheck {
    $L = New-Object System.Collections.Generic.List[string]
    try { $tpm = Get-Tpm -ErrorAction Stop
        $L.Add($(if ($tpm.TpmPresent -and $tpm.TpmReady) { '[OK] TPM 2.0 ready (Vanguard needs it on Windows 11, and from 11 Dec 2026 for Ascendant+ on Windows 10)' } else { '[!] TPM not ready: turn on Intel PTT / AMD fTPM in the BIOS - VALORANT will not start without it on Windows 11' }))
    } catch { $L.Add('[i] TPM state could not be read') }
    try { $sb = Confirm-SecureBootUEFI -ErrorAction Stop
        $L.Add($(if ($sb) { '[OK] Secure Boot on' } else { '[!] Secure Boot OFF: VALORANT shows VAN 9003 on Windows 11 - turn it on in the BIOS (UEFI mode)' }))
    } catch { $L.Add('[i] Secure Boot: not a UEFI system or state unknown (VALORANT on Windows 11 needs UEFI + Secure Boot)') }
    foreach ($s in @(@('vgc', 'Riot Vanguard service'), @('vgk', 'Riot Vanguard driver'), @('BEService', 'BattlEye service (PUBG)'))) {
        $st = Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Services\$($s[0])" 'Start' $null
        if ($null -eq $st) { if ($s[0] -ne 'BEService') { $L.Add("[i] $($s[1]) not installed (installs with the game)") } }
        elseif ([int]$st -eq 4) { $L.Add("[!] $($s[1]) is set to Disabled - if you did not turn it off yourself, an old tweak pack did. The game will ask for a restart / repair: Riot Client or Steam > Verify files") }
        else { $L.Add("[OK] $($s[1]) present and not disabled") }
    }
    if ($script:Snap -and $script:Snap.VBS) { $L.Add('[i] VBS / Memory Integrity is ON: keep it - Vanguard On-Demand mode needs VBS + HVCI + IOMMU on Windows 11 25H2') }
    else { $L.Add('[i] VBS / Memory Integrity is off: fine for normal Vanguard; only Vanguard On-Demand mode needs it on') }
    return $L
}

function Invoke-CompOptimize {
    if ($script:Busy) { return }
    if (-not $script:Snap) { Invoke-Scan }
    $games = @(Get-CompGames)
    $found = @($games | Where-Object { $_.Path })
    $prof = [string]$cbProfile.SelectedItem
    $msg = "OPTIMIZE FOR VALORANT / PUBG will:`n`n" +
        " 1. Fix harmful leftovers of old tweak packs`n" +
        " 2. Apply every RECOMMENDED Windows / CPU / RAM / input / network tweak`n" +
        " 3. VALORANT + PUBG: high priority at every launch, high-performance GPU, true exclusive Fullscreen`n" +
        " 4. Check TPM / Secure Boot / anti-cheat services (nothing is switched off)`n`n" +
        "Found: " + $(if ($found.Count) { ($found | ForEach-Object { $_.Name }) -join ', ' } else { 'no install found (priority is still set by program name)' }) + "`n`n" +
        "Anti-cheat safe: NightFrame never touches the game files or the running game.`nA backup is saved first - Restore all undoes it. Continue?"
    if ((Show-Msg $msg 'YesNo' 'Question') -ne 'Yes') { return }
    Invoke-Scan
    Write-Log "===== OPTIMIZE FOR VALORANT / PUBG ($prof) ====="
    $done = New-Object System.Collections.Generic.List[string]
    $script:NeedReboot = $false
    $script:NicTouched = $false
    $bad = @(); try { $bad = @(Get-OldTweakAudit | Where-Object { $_.Level -eq 'BAD' }) } catch {}
    foreach ($x in $bad) { try { & $x.Fix; Write-Log ('  - old tweak fixed: ' + $x.FixText) } catch { Write-Log ('  ! ' + $_.Exception.Message) } }
    if ($script:NicTouched) { foreach ($a in Get-WiredAdapters) { try { Restart-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction Stop } catch {} } }
    $done.Add(('{0} harmful old-tweak value(s) fixed' -f $bad.Count))
    Fill-Tweaks
    Set-Status 'Valorant / PUBG: applying Windows gaming tweaks...'
    if (Invoke-ApplyTweaks $true $true) { $done.Add('Windows gaming + input-lag tweaks') } else { $done.Add('Windows tweaks were already applied') }
    $cls = if ($prof -eq 'Gaming + Streaming') { 6 } else { 3 }   # 6 = Above normal, 3 = High
    $lay = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
    foreach ($g in $games) {
        Set-Reg "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$($g.Exe)\PerfOptions" 'CpuPriorityClass' $cls
        $line = "$($g.Name): $(if ($cls -eq 3) { 'High' } else { 'Above normal' }) priority at every launch"
        if ($g.Path) {
            Set-Reg 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences' $g.Path 'GpuPreference=2;' 'String'
            $cur = [string](Get-RegValue $lay $g.Path '')
            if ($cur -notmatch 'DISABLEDXMAXIMIZEDWINDOWEDMODE') { Set-Reg $lay $g.Path $(if ($cur) { ($cur.Trim() + ' DISABLEDXMAXIMIZEDWINDOWEDMODE') } else { '~ DISABLEDXMAXIMIZEDWINDOWEDMODE' }) 'String' }
            $line += ', high-performance GPU, exclusive Fullscreen'
        } else { $line += ' (game folder not found: GPU / Fullscreen steps skipped)' }
        $done.Add($line); Write-Log "  - $line"
    }
    $f = Save-Journal; if ($f) { Write-Log "Backup saved: $f" }
    $ac = Get-AntiCheatCheck
    $hz = if ($script:Snap -and $script:Snap.MainGPU) { [int]$script:Snap.MainGPU.Hz } else { 0 }
    $cap = if ($hz -gt 60) { "$($hz - 3)" } else { 'refresh - 3' }
    $isAmd = $script:Snap -and $script:Snap.MainGPU -and $script:Snap.MainGPU.Vendor -eq 'AMD'
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add('=== VALORANT / PUBG OPTIMIZATION DONE ===')
    foreach ($d in $done) { $L.Add('[OK] ' + $d) }
    $L.Add(''); $L.Add('=== ANTI-CHEAT CHECK ==='); foreach ($a in $ac) { $L.Add($a) }
    $L.Add(''); $L.Add('=== VALORANT (Settings > Video) ===')
    $L.Add('[TIP] General > Display Mode: Fullscreen (exclusive) - lowest input lag')
    $L.Add($(if ($isAmd) { '[TIP] Graphics Quality > AMD Anti-Lag 2: On (needs RDNA / RX 6000+; small gain on fast PCs, never worse)' } else { '[TIP] Graphics Quality > NVIDIA Reflex Low Latency: On (+ Boost only if your 1% lows stay steady)' }))
    $L.Add('[TIP] Multithreaded Rendering: On  |  Material, Texture, Detail, UI quality: Low  |  Vignette, VSync, Bloom, Distortion, Cast Shadows: Off')
    $L.Add('[TIP] Anti-Aliasing: MSAA 2x or None  |  Anisotropic Filtering: 4x  |  Improve Clarity: Off')
    $L.Add("[TIP] Limit FPS: Off - or $cap with FreeSync / G-SYNC on")
    $L.Add('[TIP] Stats > Network Buffering: Minimum (if your connection is stable)  |  General > Raw Input Buffer: On')
    $L.Add(''); $L.Add('=== PUBG (Settings > Graphics) ===')
    $L.Add('[TIP] Display Mode: Fullscreen  |  DirectX: DX11 Enhanced (DX12 is still beta: shader stutter)')
    $L.Add('[TIP] Screen Scale: 100  |  FPP Camera FOV: 103  |  V-Sync, Motion Blur, Smoothed Framerate: Off')
    $L.Add('[TIP] Anti-Aliasing and Textures: Medium or higher (sharp enemies)  |  Shadows, Effects, Foliage: Very Low  |  Post-Processing: Low  |  View Distance: Medium')
    $L.Add($(if ($isAmd) { '[TIP] AMD: Adrenalin > Gaming > PUBG > Radeon Anti-Lag On, Radeon Chill / Boost Off' } else { '[TIP] NVIDIA Reflex: On + Boost' }))
    $L.Add("[TIP] Cap FPS at $cap with FreeSync / G-SYNC, or leave it unlocked without adaptive sync")
    $L.Add(''); $L.Add('=== GOOD TO KNOW ===')
    $L.Add('[i] Auto-boost / core pin / Auto-lock never touch these games while they run - anti-cheat blocks it. Priority comes from Windows at launch instead.')
    $L.Add('[i] Turn overlays off while playing (Medal, Overwolf, Discord, Steam, Radeon overlay) - fewer hooks = steadier frame times')
    Show-NFReport 'Valorant / PUBG' ($L -join "`r`n")
    Invoke-Scan
    if ($script:NeedReboot) {
        if ((Show-Msg 'Some changes need a restart. Restart now?' 'YesNo' 'Question') -eq 'Yes') { Restart-Computer -Force }
    }
}

# ------------------------------------------------------------- colors ----
$C_BG    = [Drawing.Color]::FromArgb(15, 17, 21)
$C_PANEL = [Drawing.Color]::FromArgb(24, 27, 33)
$C_SIDE  = [Drawing.Color]::FromArgb(19, 21, 26)
$C_TEXT  = [Drawing.Color]::FromArgb(236, 238, 241)
$C_DIM   = [Drawing.Color]::FromArgb(139, 146, 158)
$C_ACC   = [Drawing.Color]::FromArgb(56, 189, 248)
$C_VIO   = [Drawing.Color]::FromArgb(167, 139, 250)
$C_GREEN = [Drawing.Color]::FromArgb(52, 211, 153)
$C_YEL   = [Drawing.Color]::FromArgb(251, 191, 36)
$C_ORG   = [Drawing.Color]::FromArgb(251, 146, 60)
$C_TIP   = [Drawing.Color]::FromArgb(125, 211, 252)

$FontUI   = New-Object Drawing.Font('Segoe UI', 10)
$FontMono = New-Object Drawing.Font('Consolas', 10)
$FontHead = New-Object Drawing.Font('Segoe UI Semibold', 14)

function New-Btn([string]$Text, [int]$W = 160, [bool]$Accent = $false) {
    if ($script:UiOk) {
        $b = New-Object NightFrameUI.NFButton
        $b.Text = $Text; $b.AutoSize = $true; $b.AutoSizeMode = 'GrowOnly'
        $b.MinimumSize = New-Object Drawing.Size([math]::Min($W, 120), 38)
        $b.Margin = New-Object Windows.Forms.Padding(4, 4, 4, 4)
        if ($Accent) { $b.BackColor = $C_ACC; $b.Accent = $true }
        return $b
    }
    $b = New-Object Windows.Forms.Button
    $b.Text = $Text
    $b.AutoSize = $true; $b.AutoSizeMode = 'GrowOnly'
    $b.MinimumSize = New-Object Drawing.Size($W, 34)
    $b.Padding = New-Object Windows.Forms.Padding(10, 2, 10, 2)
    $b.UseMnemonic = $false
    $b.FlatStyle = 'Flat'
    $b.BackColor = $(if ($Accent) { $C_ACC } else { $C_PANEL })
    $b.ForeColor = $(if ($Accent) { [Drawing.Color]::Black } else { $C_TEXT })
    $b.FlatAppearance.BorderColor = $C_ACC
    $b.Margin = New-Object Windows.Forms.Padding(4)
    $b.Cursor = 'Hand'
    return $b
}
# Big / small action card (falls back to a plain button)
function New-Card([string]$Title, [string]$Sub, [string]$Glyph, $Tint, [bool]$Big = $false) {
    if ($script:UiOk) {
        $c = New-Object NightFrameUI.NFCard
        $c.Title = $Title; $c.Sub = $Sub; $c.Glyph = $Glyph; $c.Tint = $Tint; $c.Big = $Big
        $c.Text = $Title; $c.Dock = 'Fill'
        return $c
    }
    $b = New-Btn ($Title + "`r`n" + $Sub) 200 $Big
    $b.Dock = 'Fill'
    return $b
}
function New-Toggle([string]$Text, [string]$Sub) {
    if ($script:UiOk) {
        $t = New-Object NightFrameUI.NFToggle
        $t.Text = $Text; $t.SubText = $Sub; $t.Size = $t.GetPreferredSize([Drawing.Size]::Empty)
        return $t
    }
    $t = New-Object Windows.Forms.CheckBox
    $t.Text = "$Text  ($Sub)"; $t.AutoSize = $true; $t.ForeColor = $C_TEXT
    return $t
}
# Calm look for lists / text boxes: dark scrollbars + header, double buffered, taller rows
function Set-NFLook($Ctl, [int]$RowH = 0) {
    if (-not $script:UiOk) { return }
    try { [NightFrameUI.Theme]::DarkScroll($Ctl); [NightFrameUI.Theme]::DoubleBuffer($Ctl) } catch {}
    if ($RowH -gt 0 -and $Ctl -is [Windows.Forms.ListView]) {
        $il = New-Object Windows.Forms.ImageList; $il.ImageSize = New-Object Drawing.Size(1, $RowH); $Ctl.SmallImageList = $il
    }
}
function New-Rtb {
    $r = New-Object Windows.Forms.RichTextBox
    $r.ReadOnly = $true; $r.Dock = 'Fill'; $r.BorderStyle = 'None'
    $r.BackColor = $C_PANEL; $r.ForeColor = $C_TEXT; $r.Font = $FontMono; $r.WordWrap = $true
    return $r
}
function New-FlowBar {
    $f = New-Object Windows.Forms.FlowLayoutPanel
    $f.Dock = 'Bottom'; $f.BackColor = $C_BG
    $f.AutoSize = $true; $f.AutoSizeMode = 'GrowAndShrink'
    $f.Padding = New-Object Windows.Forms.Padding(6, 6, 6, 6); $f.WrapContents = $true; $f.AutoScroll = $false
    return $f
}

# ------------------------------------------------------------- brand ----
# NightFrame icon: neon crosshair on a dark rounded tile, drawn in code (no external files)
function New-NFIconBitmap([int]$Size) {
    $bmp = New-Object Drawing.Bitmap($Size, $Size)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([Drawing.Color]::Transparent)
    $s = [single]$Size
    $r = [single]($s * 0.30)
    $e = [single]($s - $r - 1)
    $path = New-Object Drawing.Drawing2D.GraphicsPath
    $path.AddArc([single]0, [single]0, $r, $r, [single]180, [single]90)
    $path.AddArc($e, [single]0, $r, $r, [single]270, [single]90)
    $path.AddArc($e, $e, $r, $r, [single]0, [single]90)
    $path.AddArc([single]0, $e, $r, $r, [single]90, [single]90)
    $path.CloseFigure()
    $bg = New-Object Drawing.Drawing2D.LinearGradientBrush((New-Object Drawing.PointF(0, 0)), (New-Object Drawing.PointF($s, $s)), [Drawing.Color]::FromArgb(34, 40, 58), [Drawing.Color]::FromArgb(8, 9, 14))
    $g.FillPath($bg, $path)
    $w   = [single][math]::Max(1.5, $s * 0.075)
    $pen = New-Object Drawing.Pen([Drawing.Color]::FromArgb(0, 190, 255), $w)
    $m   = [single]($s * 0.21)
    $g.DrawEllipse($pen, $m, $m, [single]($s - 2 * $m), [single]($s - 2 * $m))
    $c  = [single]($s / 2); $t1 = [single]($s * 0.10); $t2 = [single]($s * 0.33)
    $g.DrawLine($pen, $c, $t1, $c, $t2)
    $g.DrawLine($pen, $c, [single]($s - $t1), $c, [single]($s - $t2))
    $g.DrawLine($pen, $t1, $c, $t2, $c)
    $g.DrawLine($pen, [single]($s - $t1), $c, [single]($s - $t2), $c)
    $d = [single]($s * 0.12)
    $pts = [Drawing.PointF[]]@(
        (New-Object Drawing.PointF($c, [single]($c - $d))), (New-Object Drawing.PointF([single]($c + $d), $c)),
        (New-Object Drawing.PointF($c, [single]($c + $d))), (New-Object Drawing.PointF([single]($c - $d), $c)))
    $core = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(255, 140, 40))
    $g.FillPolygon($core, $pts)
    $g.Dispose(); $pen.Dispose(); $bg.Dispose(); $core.Dispose(); $path.Dispose()
    return $bmp
}

# Classic 32-bit DIB icon entry (what Explorer reliably reads for small sizes)
function Get-NFIconDib([int]$Size) {
    $bmp  = New-NFIconBitmap $Size
    $rect = New-Object Drawing.Rectangle(0, 0, $Size, $Size)
    $data = $bmp.LockBits($rect, [Drawing.Imaging.ImageLockMode]::ReadOnly, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $stride = $data.Stride
    $raw = New-Object byte[] ($stride * $Size)
    [Runtime.InteropServices.Marshal]::Copy($data.Scan0, $raw, 0, $raw.Length)
    $bmp.UnlockBits($data); $bmp.Dispose()
    $row     = $Size * 4
    $maskRow = [int]([math]::Ceiling($Size / 32.0) * 4)
    $ms = New-Object IO.MemoryStream
    $bw = New-Object IO.BinaryWriter($ms)
    # BITMAPINFOHEADER (height is doubled: colour rows + AND-mask rows)
    $bw.Write([uint32]40); $bw.Write([int32]$Size); $bw.Write([int32]($Size * 2))
    $bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]0)
    $bw.Write([uint32]($row * $Size + $maskRow * $Size))
    $bw.Write([int32]0); $bw.Write([int32]0); $bw.Write([uint32]0); $bw.Write([uint32]0)
    # BGRA pixels, bottom-up
    for ($y = $Size - 1; $y -ge 0; $y--) { $bw.Write($raw, [int]($y * $stride), [int]$row) }
    # AND mask (all zero: transparency comes from the alpha channel)
    $bw.Write((New-Object byte[] ($maskRow * $Size)))
    $bw.Flush()
    return , $ms.ToArray()
}

# Multi-size .ico: 256 px as PNG (Vista+ standard), 64/48/32/24/16 px as DIB
function Save-NFIcon([string]$Path) {
    $sizes = @(256, 64, 48, 32, 24, 16)
    $blobs = foreach ($sz in $sizes) {
        if ($sz -ge 256) {
            $b = New-NFIconBitmap $sz
            $ms = New-Object IO.MemoryStream
            $b.Save($ms, [Drawing.Imaging.ImageFormat]::Png); $b.Dispose()
            , $ms.ToArray()
        } else {
            , (Get-NFIconDib $sz)
        }
    }
    $fs = [IO.File]::Create($Path)
    $bw = New-Object IO.BinaryWriter($fs)
    $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
    $offset = 6 + 16 * $sizes.Count
    for ($i = 0; $i -lt $sizes.Count; $i++) {
        $dim = if ($sizes[$i] -ge 256) { 0 } else { $sizes[$i] }
        $bw.Write([byte]$dim); $bw.Write([byte]$dim); $bw.Write([byte]0); $bw.Write([byte]0)
        $bw.Write([uint16]1); $bw.Write([uint16]32)
        $bw.Write([uint32]$blobs[$i].Length); $bw.Write([uint32]$offset)
        $offset += $blobs[$i].Length
    }
    foreach ($blob in $blobs) { $bw.Write([byte[]]$blob) }
    $bw.Close(); $fs.Close()
}

function New-NFShortcut {
    try {
        $self = $env:NF_SELF
        if (-not $self -or -not (Test-Path -LiteralPath $self)) { [void](Show-Msg 'Cannot find NightFrame.bat - start NightFrame by double-clicking the .bat file.' 'OK' 'Warning'); return }
        $ico = Join-Path $script:AppDir 'NightFrame.ico'
        Save-NFIcon $ico
        $lnkOld = Join-Path ([Environment]::GetFolderPath('Desktop')) 'NightFrame.lnk'
        if (Test-Path -LiteralPath $lnkOld) { Remove-Item -LiteralPath $lnkOld -Force -ErrorAction SilentlyContinue }
        $desk = [Environment]::GetFolderPath('Desktop')
        $lnk  = Join-Path $desk 'NightFrame.lnk'
        $ws = New-Object -ComObject WScript.Shell
        $sc = $ws.CreateShortcut($lnk)
        $sc.TargetPath = $self
        $sc.WorkingDirectory = Split-Path -Parent $self
        $sc.IconLocation = "$ico,0"
        $sc.Description = "NightFrame - Game Performance Suite by $script:Author"
        $sc.WindowStyle = 7
        $sc.Save()
        # make Explorer drop its cached icon and read the new one
        try { Start-Process -FilePath "$env:windir\System32\ie4uinit.exe" -ArgumentList '-show' -WindowStyle Hidden } catch {}
        Write-Log "Desktop shortcut created: $lnk"
        [void](Show-Msg ("Desktop shortcut created with the NightFrame icon.`n`nIt points to:`n{0}`n`nIf you move the .bat file, create the shortcut again." -f $self))
    } catch {
        Write-Log ('! Shortcut error: ' + $_.Exception.Message)
        [void](Show-Msg ('Could not create the shortcut: ' + $_.Exception.Message) 'OK' 'Warning')
    }
}

# Coloured, readable text panels
function Write-Rich($Rtb, [string]$Text) {
    $Rtb.SuspendLayout()
    $Rtb.Clear()
    $last = $C_TEXT
    foreach ($line in ($Text -split "`r?`n")) {
        $c = $C_TEXT
        if     ($line -match '^===')                        { $c = $C_ACC }
        elseif ($line -match '^\[!\]')                      { $c = $C_ORG }
        elseif ($line -match '^\[OK\]')                     { $c = $C_GREEN }
        elseif ($line -match '^\[TIP\]')                    { $c = $C_TIP }
        elseif ($line -match '^\[(GAME|GAME\?|FPS|FiveM|RACE)\]') { $c = $C_GREEN }
        elseif ($line -match '^\[STREAM\]')                 { $c = $C_ACC }
        elseif ($line -match '^\[i\]')                      { $c = $C_DIM }
        elseif ($line -match '^\s{3,}')                     { $c = $last }
        $Rtb.SelectionStart = $Rtb.TextLength; $Rtb.SelectionLength = 0
        $Rtb.SelectionColor = $c
        $Rtb.AppendText($line + "`r`n")
        $last = $c
    }
    $Rtb.SelectionStart = 0; $Rtb.ScrollToCaret()
    $Rtb.ResumeLayout()
}

# ---------------------------------------------------------------- form ----
$form = New-Object Windows.Forms.Form
$form.Text = $script:AppName
$wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Size = New-Object Drawing.Size([math]::Min(1320, $wa.Width - 40), [math]::Min(860, $wa.Height - 40))
$form.MinimumSize = New-Object Drawing.Size([math]::Min(1080, $wa.Width), [math]::Min(660, $wa.Height))
$form.StartPosition = 'CenterScreen'
$form.BackColor = $C_BG; $form.ForeColor = $C_TEXT; $form.Font = $FontUI
try { $form.Icon = [Drawing.Icon]::FromHandle((New-NFIconBitmap 64).GetHicon()) } catch {}
if ($script:UiOk) { try { [NightFrameUI.Theme]::DarkTitle($form); [NightFrameUI.Theme]::DoubleBuffer($form) } catch {} }

# shared buttons that live in the sidebar footer
$btnRestore = New-Btn 'Restore all' 186
$btnRescan  = New-Btn 'Rescan' 186
$cbProfile = New-Object Windows.Forms.ComboBox
$cbProfile.DropDownStyle = 'DropDownList'; $cbProfile.Width = 186
$cbProfile.BackColor = $C_PANEL; $cbProfile.ForeColor = $C_TEXT; $cbProfile.FlatStyle = 'Flat'
[void]$cbProfile.Items.AddRange(@('Gaming', 'Gaming + Streaming'))
$cbProfile.SelectedIndex = 0
$lblProf = New-Object Windows.Forms.Label
$lblProf.Text = 'Profile'; $lblProf.AutoSize = $true; $lblProf.ForeColor = $C_DIM
$btnFiveM1 = New-Btn 'ONE-CLICK FiveM' 160 $true   # kept for older wiring; the Home card is the one shown

# sidebar
$script:Nav = $null
if ($script:UiOk) {
    try {
        $script:Nav = New-Object NightFrameUI.NFNav
        $script:Nav.Dock = 'Left'; $script:Nav.Width = 224
        $script:Nav.Title = 'NightFrame'; $script:Nav.Sub = ('by {0}  ·  v{1}' -f $script:Author, $script:AppVer)
        try { $script:Nav.Logo = New-NFIconBitmap 96 } catch {}
    } catch { $script:Nav = $null }
}
$navFoot = New-Object Windows.Forms.FlowLayoutPanel
$navFoot.FlowDirection = 'TopDown'; $navFoot.WrapContents = $false; $navFoot.AutoSize = $true; $navFoot.AutoSizeMode = 'GrowAndShrink'
$navFoot.BackColor = $C_SIDE; $navFoot.Padding = New-Object Windows.Forms.Padding(16, 6, 16, 18)
$lblProf.Margin = New-Object Windows.Forms.Padding(2, 0, 0, 4)
$cbProfile.Margin = New-Object Windows.Forms.Padding(0, 0, 0, 10)
foreach ($b in $btnRescan, $btnRestore) { $b.AutoSize = $false; $b.Size = New-Object Drawing.Size(186, 38); $b.Margin = New-Object Windows.Forms.Padding(0, 0, 0, 8) }
$navFoot.Controls.AddRange(@($lblProf, $cbProfile, $btnRescan, $btnRestore))
if ($script:Nav) { $navFoot.Dock = 'Bottom'; $script:Nav.Controls.Add($navFoot) }
else { $navFoot.Dock = 'Top'; $navFoot.FlowDirection = 'LeftToRight'; $navFoot.BackColor = $C_BG }

# status strip
$status = New-Object Windows.Forms.StatusStrip
$status.BackColor = $C_BG; $status.SizingGrip = $false
try { $status.RenderMode = 'ManagerRenderMode' } catch {}
$script:StatusLbl = New-Object Windows.Forms.ToolStripStatusLabel
$script:StatusLbl.ForeColor = $C_DIM; $script:StatusLbl.Spring = $true; $script:StatusLbl.TextAlign = 'MiddleLeft'
$lblLive = New-Object Windows.Forms.ToolStripStatusLabel
$lblLive.ForeColor = $C_DIM
[void]$status.Items.Add($script:StatusLbl)
[void]$status.Items.Add($lblLive)

# pages (a TabControl whose tab strip is hidden when the sidebar is used)
$tabs = New-Object Windows.Forms.TabControl
$tabHome = New-Object Windows.Forms.TabPage; $tabHome.Text = 'Home'; $tabHome.BackColor = $C_BG
$tabOv = New-Object Windows.Forms.TabPage; $tabOv.Text = 'PC check'; $tabOv.BackColor = $C_BG
$tabPr = New-Object Windows.Forms.TabPage; $tabPr.Text = 'Apps'; $tabPr.BackColor = $C_BG
$tabTw = New-Object Windows.Forms.TabPage; $tabTw.Text = 'Tweaks'; $tabTw.BackColor = $C_BG
$tabLg = New-Object Windows.Forms.TabPage; $tabLg.Text = 'Log'; $tabLg.BackColor = $C_BG
$tabHp = New-Object Windows.Forms.TabPage; $tabHp.Text = 'Help'; $tabHp.BackColor = $C_BG
$tabSv = New-Object Windows.Forms.TabPage; $tabSv.Text = 'Services'; $tabSv.BackColor = $C_BG
$tabLv = New-Object Windows.Forms.TabPage; $tabLv.Text = 'Live monitor'; $tabLv.BackColor = [Drawing.Color]::FromArgb(6, 8, 14)
$script:Pages = @($tabHome, $tabLv, $tabTw, $tabSv, $tabPr, $tabOv, $tabLg, $tabHp)
$tabs.TabPages.AddRange($script:Pages)
foreach ($pg in $script:Pages) { $pg.Padding = New-Object Windows.Forms.Padding(0); $pg.UseVisualStyleBackColor = $false }
$pageHost = New-Object Windows.Forms.Panel
$pageHost.Dock = 'Fill'; $pageHost.BackColor = $C_BG
if ($script:Nav) {
    # hide the tab strip and the 3D border: the TabControl is a bit bigger than its host panel
    $tabs.Appearance = 'FlatButtons'; $tabs.ItemSize = New-Object Drawing.Size(0, 1); $tabs.SizeMode = 'Fixed'
    $tabs.Dock = 'None'
    $pageHost.Add_Resize({ $tabs.Bounds = New-Object Drawing.Rectangle(-4, -5, ($pageHost.Width + 8), ($pageHost.Height + 9)) })
    $navGlyphs = @([char]0xE80F, [char]0xE9D9, [char]0xE90F, [char]0xE9F5, [char]0xE71D, [char]0xE946, [char]0xE8A5, [char]0xE897)
    $navNames  = @('Home', 'Live monitor', 'Tweaks', 'Services', 'Apps', 'PC check', 'Log', 'Help')
    for ($i = 0; $i -lt $navNames.Count; $i++) { $script:Nav.Add([string]$navGlyphs[$i], $navNames[$i]) }
} else {
    $tabs.Dock = 'Fill'; $tabs.Padding = New-Object Drawing.Point(14, 6)
}
$pageHost.Controls.Add($tabs)

# --- home page
$homePage = New-Object Windows.Forms.Panel
$homePage.Dock = 'Fill'; $homePage.BackColor = $C_BG; $homePage.AutoScroll = $true; $homePage.Padding = New-Object Windows.Forms.Padding(36, 30, 36, 20)
if ($script:UiOk) { try { [NightFrameUI.Theme]::DoubleBuffer($homePage) } catch {} }
$homeGrid = New-Object Windows.Forms.TableLayoutPanel
$homeGrid.Dock = 'Top'; $homeGrid.AutoSize = $true; $homeGrid.ColumnCount = 1; $homeGrid.BackColor = $C_BG
[void]$homeGrid.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent, 100)))
$lblHomeTitle = New-Object Windows.Forms.Label
$lblHomeTitle.Text = 'Checking this PC...'; $lblHomeTitle.Font = New-Object Drawing.Font('Segoe UI Semibold', 22)
$lblHomeTitle.ForeColor = $C_TEXT; $lblHomeTitle.AutoSize = $true; $lblHomeTitle.UseMnemonic = $false; $lblHomeTitle.Margin = New-Object Windows.Forms.Padding(0, 0, 0, 2)
$lblHomeSub = New-Object Windows.Forms.Label
$lblHomeSub.Text = ' '; $lblHomeSub.Font = New-Object Drawing.Font('Segoe UI', 10.5)
$lblHomeSub.ForeColor = $C_DIM; $lblHomeSub.AutoSize = $true; $lblHomeSub.UseMnemonic = $false; $lblHomeSub.Margin = New-Object Windows.Forms.Padding(2, 0, 0, 22)

$bigRow = New-Object Windows.Forms.TableLayoutPanel
$bigRow.ColumnCount = 3; $bigRow.RowCount = 1; $bigRow.Dock = 'Fill'; $bigRow.Height = 176; $bigRow.BackColor = $C_BG
$bigRow.Margin = New-Object Windows.Forms.Padding(0, 0, 0, 20)
for ($i = 0; $i -lt 3; $i++) { [void]$bigRow.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent, 33.34))) }
$btnOneTap   = New-Card 'ONE-CLICK FiveM' 'ปรับเครื่อง + กราฟิก FiveM ครบในคลิกเดียว แล้วเปิดเกมให้เลย' ([string][char]0xE7FC) $C_ACC $true
$btnComp     = New-Card 'Valorant / PUBG' 'ลื่นสุด หน่วงน้อยสุด ปลอดภัยกับ Vanguard และ BattlEye' ([string][char]0xE945) $C_ORG $true
$btnOneClick = New-Card 'Optimize this PC' 'ปรับ Windows ให้ทุกเกมลื่นขึ้น ตามที่เครื่องนี้แนะนำ' ([string][char]0xEC4A) $C_VIO $true
if ($script:UiOk) { $btnOneTap.Badge = 'แนะนำ' }
if ($script:UiOk) { $btnComp.Badge = 'ใหม่' }
$btnOneTap.Margin = New-Object Windows.Forms.Padding(0, 0, 8, 0); $btnComp.Margin = New-Object Windows.Forms.Padding(4, 0, 4, 0); $btnOneClick.Margin = New-Object Windows.Forms.Padding(8, 0, 0, 0)
$bigRow.Controls.Add($btnOneTap, 0, 0); $bigRow.Controls.Add($btnComp, 1, 0); $bigRow.Controls.Add($btnOneClick, 2, 0)

$lblQuick = New-Object Windows.Forms.Label
$lblQuick.Text = 'ทางลัด'; $lblQuick.Font = New-Object Drawing.Font('Segoe UI Semibold', 11); $lblQuick.ForeColor = $C_DIM
$lblQuick.AutoSize = $true; $lblQuick.Margin = New-Object Windows.Forms.Padding(2, 0, 0, 8)
$quickRow = New-Object Windows.Forms.TableLayoutPanel
$quickRow.ColumnCount = 4; $quickRow.RowCount = 1; $quickRow.Dock = 'Fill'; $quickRow.Height = 90; $quickRow.BackColor = $C_BG
$quickRow.Margin = New-Object Windows.Forms.Padding(0, 0, 0, 22)
for ($i = 0; $i -lt 4; $i++) { [void]$quickRow.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent, 25))) }
$btnCpuRam   = New-Card 'CPU & RAM' 'เช็กความเร็วจริง / XMP' ([string][char]0xE9D9) $C_GREEN
$btnAudit    = New-Card 'Old tweaks' 'หาค่าที่ทำให้เครื่องช้า' ([string][char]0xEA18) $C_ORG
$btnRamClean = New-Card 'Clean RAM' 'ล้างแรมที่ค้างอยู่' ([string][char]0xE74D) $C_ACC
$btnFiveM    = New-Card 'FiveM options' 'เลือกปรับเองทีละข้อ' ([string][char]0xE713) $C_VIO
$qi = 0
foreach ($c in $btnCpuRam, $btnAudit, $btnRamClean, $btnFiveM) {
    $c.Margin = New-Object Windows.Forms.Padding($(if ($qi -eq 0) { 0 } else { 6 }), 0, $(if ($qi -eq 3) { 0 } else { 6 }), 0)
    $quickRow.Controls.Add($c, $qi, 0); $qi++
}

$bottomRow = New-Object Windows.Forms.TableLayoutPanel
$bottomRow.ColumnCount = 2; $bottomRow.RowCount = 1; $bottomRow.Dock = 'Fill'; $bottomRow.Height = 124; $bottomRow.BackColor = $C_BG
[void]$bottomRow.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent, 50)))
[void]$bottomRow.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent, 50)))
$toggles = New-Object Windows.Forms.FlowLayoutPanel
$toggles.FlowDirection = 'TopDown'; $toggles.WrapContents = $false; $toggles.Dock = 'Fill'; $toggles.BackColor = $C_BG
$cbLock    = New-Toggle 'ล็อก FiveM อัตโนมัติ' 'ตั้ง priority สูงทันทีที่เกมเปิด (ต้องเปิด NightFrame ไว้)'
$cbAutoRam = New-Toggle 'ล้างแรมอัตโนมัติระหว่างเล่น' 'เมื่อแรมว่างจริงเหลือน้อยกว่า 1 GB'
$cbLock.Margin = New-Object Windows.Forms.Padding(0, 4, 0, 14); $cbAutoRam.Margin = New-Object Windows.Forms.Padding(0, 0, 0, 0)
$toggles.Controls.AddRange(@($cbLock, $cbAutoRam))
$stats = New-Object Windows.Forms.TableLayoutPanel
$stats.ColumnCount = 1; $stats.RowCount = 3; $stats.Dock = 'Fill'; $stats.BackColor = $C_BG
[void]$stats.ColumnStyles.Add((New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent, 100)))
$script:Stats = @()
foreach ($nm in 'CPU', 'RAM', 'GPU') {
    if ($script:UiOk) {
        $st = New-Object NightFrameUI.NFStat
        $st.Label = $nm; $st.Dock = 'Fill'; $st.Height = 36; $st.Margin = New-Object Windows.Forms.Padding(0, 0, 0, 4)
        $stats.Controls.Add($st); $script:Stats += $st
    }
}
$bottomRow.Controls.Add($toggles, 0, 0); $bottomRow.Controls.Add($stats, 1, 0)
$homeGrid.Controls.AddRange(@($lblHomeTitle, $lblHomeSub, $bigRow, $lblQuick, $quickRow, $bottomRow))
$homePage.Controls.Add($homeGrid)
$tabHome.Controls.Add($homePage)

# --- live monitor tab
$script:Mon = $null
if ($script:LiveOk) {
    try { $script:Mon = New-Object NightFrameUI.LiveMonitor; $script:Mon.Dock = 'Fill' } catch { $script:LiveErr = $_.Exception.Message }
}
if ($script:Mon) { $tabLv.Controls.Add($script:Mon) }
else {
    $lvErr = New-Object Windows.Forms.Label
    $lvErr.Dock = 'Fill'; $lvErr.ForeColor = $C_DIM; $lvErr.TextAlign = 'MiddleCenter'
    $lvErr.Text = "Live monitor could not start on this PC.`r`n$script:LiveErr"
    $tabLv.Controls.Add($lvErr)
}
$lvBar = New-Object Windows.Forms.FlowLayoutPanel
$lvBar.Dock = 'Bottom'; $lvBar.AutoSize = $true; $lvBar.AutoSizeMode = 'GrowAndShrink'; $lvBar.WrapContents = $true
$lvBar.BackColor = [Drawing.Color]::FromArgb(6, 8, 14); $lvBar.Padding = New-Object Windows.Forms.Padding(16, 4, 10, 8)
$cbAnim = New-Object Windows.Forms.CheckBox
$cbAnim.Text = 'Animations'; $cbAnim.AutoSize = $true; $cbAnim.Checked = $true
$cbAnim.ForeColor = [Drawing.Color]::FromArgb(92, 122, 138); $cbAnim.Margin = New-Object Windows.Forms.Padding(4, 6, 10, 4)
$lvBar.Controls.Add($cbAnim)
$tabLv.Controls.Add($lvBar)

# --- PC check (overview) tab
$split = New-Object Windows.Forms.SplitContainer
$split.Dock = 'Fill'; $split.BackColor = $C_BG; $split.SplitterWidth = 10
$rtInfo = New-Rtb
$rtAna  = New-Rtb
$split.Panel1.Controls.Add($rtInfo)
$split.Panel2.Controls.Add($rtAna)
$ovBar = New-FlowBar
$btnStartup  = New-Btn 'Startup apps' 130
$btnGfx      = New-Btn 'Graphics settings' 150
$btnGameMode = New-Btn 'Game Mode settings' 160
$btnDisplay  = New-Btn 'Display settings' 140
$btnFolder   = New-Btn 'Open backup / log folder' 180
$btnCombat   = New-Btn 'Combat check' 130 $true
$btnPing     = New-Btn 'Ping test' 100
$ovBar.Controls.AddRange(@($btnCombat, $btnPing, $btnStartup, $btnGfx, $btnGameMode, $btnDisplay, $btnFolder))
$tabOv.Padding = New-Object Windows.Forms.Padding(16, 16, 16, 4)
$tabOv.Controls.Add($split)
$tabOv.Controls.Add($ovBar)

# --- apps (processes) tab
$lvP = New-Object Windows.Forms.ListView
$lvP.View = 'Details'; $lvP.FullRowSelect = $true; $lvP.MultiSelect = $true; $lvP.Dock = 'Fill'
$lvP.BackColor = $C_PANEL; $lvP.ForeColor = $C_TEXT; $lvP.BorderStyle = 'None'; $lvP.HideSelection = $false
foreach ($c in @(@('Process', 190), @('PID', 60), @('Type', 85), @('CPU %', 60), @('GPU %', 60), @('RAM MB', 70), @('Priority', 95), @('Path', 520))) {
    [void]$lvP.Columns.Add($c[0], $c[1])
}
Set-NFLook $lvP 30
$prBar = New-FlowBar
$btnBoostAll = New-Btn 'Auto-boost detected' 90 $true
$btnHigh     = New-Btn 'Priority: High' 90
$btnAbove    = New-Btn 'Priority: Above normal' 90
$btnPerm     = New-Btn 'Make priority permanent' 90
$btnGpuPref  = New-Btn 'High-perf GPU' 90
$btnFsoExe   = New-Btn 'Disable FSO for exe' 90
$btnPin      = New-Btn 'Pin to fast cores' 90
$btnKill     = New-Btn 'End process' 90
$prBar.Controls.AddRange(@($btnBoostAll, $btnHigh, $btnAbove, $btnPerm, $btnGpuPref, $btnFsoExe, $btnPin, $btnKill))
$tabPr.Padding = New-Object Windows.Forms.Padding(16, 16, 16, 4)
$tabPr.Controls.Add($lvP)
$tabPr.Controls.Add($prBar)

# --- tweaks tab
$lvT = New-Object Windows.Forms.ListView
$lvT.View = 'Details'; $lvT.CheckBoxes = $true; $lvT.FullRowSelect = $true; $lvT.Dock = 'Fill'
$lvT.BackColor = $C_PANEL; $lvT.ForeColor = $C_TEXT; $lvT.BorderStyle = 'None'; $lvT.ShowItemToolTips = $true
foreach ($c in @(@('Tweak', 470), @('Current', 170), @('Advice', 110), @('Why', 520))) { [void]$lvT.Columns.Add($c[0], $c[1]) }
Set-NFLook $lvT 30
$twBar = New-FlowBar
$btnApply = New-Btn 'Apply selected' 150 $true
$btnRec   = New-Btn 'Select recommended' 160
$btnNone  = New-Btn 'Select none' 110
$pb = New-Object Windows.Forms.ProgressBar
$pb.Width = 260; $pb.Height = 8; $pb.Margin = New-Object Windows.Forms.Padding(14, 19, 4, 4); $pb.Style = 'Continuous'
$twBar.Controls.AddRange(@($btnApply, $btnRec, $btnNone, $pb))
$tabTw.Padding = New-Object Windows.Forms.Padding(16, 16, 16, 4)
$tabTw.Controls.Add($lvT)
$tabTw.Controls.Add($twBar)

# --- services tab
$lvS = New-Object Windows.Forms.ListView
$lvS.View = 'Details'; $lvS.CheckBoxes = $true; $lvS.FullRowSelect = $true; $lvS.Dock = 'Fill'
$lvS.BackColor = $C_PANEL; $lvS.ForeColor = $C_TEXT; $lvS.BorderStyle = 'None'; $lvS.ShowItemToolTips = $true
foreach ($c in @(@('Service', 270), @('Group', 95), @('Status', 70), @('Startup now', 135), @('Set to', 80), @('CPU %', 55), @('RAM MB', 65), @('What it does / what stops working', 600))) { [void]$lvS.Columns.Add($c[0], $c[1]) }
Set-NFLook $lvS 30
$svBar = New-FlowBar
$btnSvApply = New-Btn 'Apply selected' 150 $true
$btnSvRec   = New-Btn 'Select recommended' 160
$btnSvNone  = New-Btn 'Select none' 110
$btnSvRef   = New-Btn 'Refresh' 100
$btnSvMsc   = New-Btn 'Open services.msc' 150
$lblSv = New-Object Windows.Forms.Label
$lblSv.AutoSize = $true; $lblSv.ForeColor = $C_DIM; $lblSv.Margin = New-Object Windows.Forms.Padding(12, 14, 4, 4); $lblSv.UseMnemonic = $false
$svBar.Controls.AddRange(@($btnSvApply, $btnSvRec, $btnSvNone, $btnSvRef, $btnSvMsc, $lblSv))
$tabSv.Padding = New-Object Windows.Forms.Padding(16, 16, 16, 4)
$tabSv.Controls.Add($lvS)
$tabSv.Controls.Add($svBar)

# --- log tab
$script:LogBox = New-Rtb
$tabLg.Padding = New-Object Windows.Forms.Padding(16, 16, 16, 16)
$tabLg.Controls.Add($script:LogBox)

# --- help tab (HTML)
$wbHelp = New-Object Windows.Forms.WebBrowser
$wbHelp.Dock = 'Fill'; $wbHelp.ScriptErrorsSuppressed = $true
$wbHelp.IsWebBrowserContextMenuEnabled = $false; $wbHelp.AllowWebBrowserDrop = $false; $wbHelp.WebBrowserShortcutsEnabled = $true
$wbHelp.DocumentText = $script:HelpHtml.Replace('{{VER}}', $script:AppVer).Replace('{{AUTHOR}}', $script:Author)
$hpBar = New-FlowBar
$btnShortcut = New-Btn 'Create desktop shortcut' 200 $true
$btnHpFolder = New-Btn 'Open backup / log folder' 180
$hpBar.Controls.AddRange(@($btnShortcut, $btnHpFolder))
$tabHp.Controls.Add($wbHelp)
$tabHp.Controls.Add($hpBar)

foreach ($r in $rtInfo, $rtAna, $script:LogBox) { Set-NFLook $r }

$form.Controls.Add($pageHost)
if ($script:Nav) { $form.Controls.Add($script:Nav) } else { $form.Controls.Add($navFoot) }
$form.Controls.Add($status)

# ------------------------------------------------------------ UI logic ----
function Set-FillColumn($Lv, [int]$MinWidth = 160) {
    try {
        $n = $Lv.Columns.Count
        if ($n -lt 2) { return }
        $used = 0
        for ($i = 0; $i -lt $n - 1; $i++) { $used += $Lv.Columns[$i].Width }
        $w = $Lv.ClientSize.Width - $used - 2
        $Lv.Columns[$n - 1].Width = [math]::Max($MinWidth, $w)
    } catch {}
}

function Fill-Processes {
    $lvP.BeginUpdate(); $lvP.Items.Clear()
    foreach ($p in $script:Scan) {
        $it = [Windows.Forms.ListViewItem]::new([string]$p.Name)
        foreach ($v in @($p.Id, $p.Category, $p.CPU, $p.GPU, $p.RAM, $p.Priority, $p.Path)) { [void]$it.SubItems.Add([string]$v) }
        $it.Tag = $p
        switch ($p.Category) {
            'Game'      { $it.ForeColor = $C_GREEN }
            'Game?'     { $it.ForeColor = $C_GREEN }
            'Streaming' { $it.ForeColor = $C_ACC }
            'Browser'   { $it.ForeColor = $C_YEL }
            'Background'{ $it.ForeColor = $C_ORG }
        }
        [void]$lvP.Items.Add($it)
    }
    $lvP.EndUpdate()
    Set-FillColumn $lvP
}

# "Current" text that means the tweak is already in effect
$script:DoneRx = @{
    PowerPlan = 'NightFrame|GameTuner'; GameMode = '^On$'; GameDVR = '^Off$'; HAGS = '^On$'; MMCSS = '=(0|10)( \(= 10 to Windows\))?$'
    Win32Prio = '^0x26$'; PowerThrottling = '^Disabled$'; Nagle = '^Disabled$'; BackgroundApps = '^Blocked$'
    FSO = '^Disabled$'; MouseAccel = '^Off$'; VisualFX = 'Best|Custom'
    SysMain = 'Disabled$'; WSearch = 'Disabled$'; Telemetry = 'Disabled$'
    UsbPower = '^([1-9]\d*) of \1 '; Keyboard = '^Delay 0 / Speed 31$'; AccessKeys = '^Pop-ups off$'
    MouseSens = '^Pointer speed 10 '; Toasts = '^Off$'
    NicLatency = '^(\d+) of \1 set$'; Hpet = '^Not forced'
    CpuBoost = '^Boost Aggressive / EPP 0$'; PageFile = '^System managed$'; MemCompress = '^Off$'
    InputQueue = '^(Default \(100\)|Mouse 100 / Keyboard 100)$'; Timer = '^On$'; FastStartup = '^Off$'
}

function Fill-Services([bool]$Recommended = $true) {
    Set-Status 'Reading services and their CPU / RAM use...'
    $rows = @(Get-ServiceRows)
    $lvS.BeginUpdate(); $lvS.Items.Clear()
    $cpuSum = 0.0; $ramSum = 0; $todo = 0
    foreach ($r in $rows) {
        $title = $r.Display
        $it = [Windows.Forms.ListViewItem]::new($title)
        foreach ($v in @($r.Group, $r.State, $r.Mode, $(if ($r.Done) { 'Done' } else { $r.Target }), $r.Cpu, $r.Ram, ($r.What + '  |  Off = ' + $r.Breaks))) { [void]$it.SubItems.Add([string]$v) }
        $it.ToolTipText = ("{0} ({1})`r`n{2}`r`nWhat stops working: {3}" -f $r.Display, $r.Name, $r.What, $r.Breaks)
        $it.Tag = $r
        $it.Checked = ($Recommended -and $r.Rec -and -not $r.Done)
        $it.ForeColor = $(if ($r.Done) { $C_GREEN } elseif ($r.Fix) { $C_ORG } elseif ($r.Rec) { $C_TEXT } else { $C_DIM })
        if (-not $r.Done) {
            $todo++
            if ($r.Cpu -match '^[\d.]+$') { $cpuSum += [double]$r.Cpu }
            if ($r.Ram -match '^\d+$') { $ramSum += [int]$r.Ram }
        }
        [void]$lvS.Items.Add($it)
    }
    $lvS.EndUpdate()
    Set-FillColumn $lvS
    $lblSv.Text = ('{0} services can change - they use {1:N1}% CPU and {2:N0} MB RAM right now (own processes only)' -f $todo, $cpuSum, $ramSum)
    Set-Status 'Services list ready.'
}

function Invoke-ServiceApply {
    $sel = @($lvS.CheckedItems | ForEach-Object { $_.Tag } | Where-Object { -not $_.Done })
    if (-not $sel.Count) { [void](Show-Msg 'Nothing selected.'); return }
    $list = ($sel | ForEach-Object { ' - {0}  ->  {1}' -f $_.Display, $_.Target }) -join "`n"
    $r = Show-Msg ("Change these {0} service(s)?`n`n{1}`n`nRunning ones are stopped now. Restore all puts every one back." -f $sel.Count, $list) 'YesNo' 'Question'
    if ($r -ne 'Yes') { return }
    Write-Log '===== SERVICES ====='
    foreach ($x in $sel) { Set-SvcStart $x.Name $x.Target }
    $f = Save-Journal
    if ($f) { Write-Log "Backup saved: $f" }
    Fill-Services $false
    [void](Show-Msg 'Done. Restore all puts every service back the way it was.')
}

function Fill-Tweaks {
    if (-not $script:Snap) { return }
    $prof = [string]$cbProfile.SelectedItem
    $lvT.BeginUpdate(); $lvT.Items.Clear()
    foreach ($t in $script:Tweaks) {
        $st = ''; try { $st = [string](& $t.Check $script:Snap) } catch { $st = '?' }
        $r = @{ On = $false; Why = '' }; try { $r = & $t.Rec $script:Snap $prof } catch {}
        $title = $t.Title; if ($t.Reboot) { $title += '   [restart]' }
        $done = $false
        if ($script:DoneRx.ContainsKey($t.Id) -and $st -match $script:DoneRx[$t.Id]) { $done = $true }
        $it = [Windows.Forms.ListViewItem]::new($title)
        [void]$it.SubItems.Add($st)
        $adv = if ($done) { 'Applied' } elseif ($r.On) { 'Recommended' } else { 'Optional' }
        [void]$it.SubItems.Add($adv)
        [void]$it.SubItems.Add([string]$r.Why)
        $it.ToolTipText = [string]$r.Why
        $it.Checked = ([bool]$r.On -and -not $done)
        $it.ForeColor = $(if ($done) { $C_GREEN } elseif ($r.On) { $C_TEXT } else { $C_DIM })
        $it.Tag = $t
        [void]$lvT.Items.Add($it)
    }
    $lvT.EndUpdate()
    Set-FillColumn $lvT
    Update-HomeStatus
}

# Home page headline: how many recommended things are still left, plus a one-line PC summary
function Update-HomeStatus {
    if (-not $lblHomeTitle) { return }
    $left = @($lvT.Items | Where-Object { $_.SubItems[2].Text -eq 'Recommended' }).Count
    $lblHomeTitle.Text = $(if ($left -eq 0) { 'เครื่องพร้อมเล่นเกมแล้ว' } else { "ปรับให้ดีขึ้นได้อีก $left อย่าง" })
    $S = $script:Snap
    if ($S) {
        $cpu = (($S.CPU -replace '\(R\)|\(TM\)|\bCPU\b|\bProcessor\b|\d+-Core|@.*$', '') -replace '\s+', ' ').Trim()
        $gpu = if ($S.MainGPU) { [string]$S.MainGPU.Name } else { '' }
        $os = ([string]$S.OSName) -replace '^Microsoft\s+', ''
        $lblHomeSub.Text = (@($cpu, $gpu, ('{0} GB RAM' -f $S.RamGB), $os) | Where-Object { $_ }) -join '   ·   '
    }
}

function Invoke-Scan {
    if ($script:Busy) { return }
    $script:Busy = $true
    $form.Cursor = 'WaitCursor'
    try {
        Set-Status 'Scanning hardware and Windows settings...'
        $script:Snap = Get-SystemSnapshot
        Update-LiveMonInfo
        Set-Status 'Measuring running processes (CPU / GPU / RAM)...'
        $script:Scan = @(Get-ProcessScan)
        $hasGame   = [bool]($script:Scan | Where-Object { $_.Category -like 'Game*' })
        $hasStream = [bool]($script:Scan | Where-Object { $_.Category -eq 'Streaming' -and $_.Name -notmatch 'Discord' })
        if ($script:FirstScan) {
            if ($hasStream) { $cbProfile.SelectedItem = 'Gaming + Streaming' }
            $script:FirstScan = $false
        }
        Write-Rich $rtInfo (Format-SystemInfo $script:Snap)
        Write-Rich $rtAna (Get-Analysis $script:Snap $script:Scan ([string]$cbProfile.SelectedItem))
        Fill-Processes
        Fill-Tweaks
        $nG = @($script:Scan | Where-Object { $_.Category -like 'Game*' }).Count
        $nS = @($script:Scan | Where-Object { $_.Category -eq 'Streaming' }).Count
        Set-Status ("Scan complete: {0} game(s), {1} streaming/voice app(s) detected. Profile: {2}" -f $nG, $nS, $cbProfile.SelectedItem)
        Write-Log ("Scan: {0} | {1} | {2} GB RAM | GPU {3} | games {4}, streaming {5}" -f $script:Snap.OSName, $script:Snap.CPU, $script:Snap.RamGB, $(if ($script:Snap.MainGPU) { $script:Snap.MainGPU.Name } else { '-' }), $nG, $nS)
    } catch {
        Write-Log ('! Scan error: ' + $_.Exception.Message)
        Set-Status 'Scan error - see Log tab'
    } finally {
        $form.Cursor = 'Default'
        $script:Busy = $false
    }
}

function Invoke-ApplyTweaks([bool]$Silent = $false, [bool]$Deferred = $false) {
    $sel = @($lvT.CheckedItems | ForEach-Object { $_.Tag })
    if ($sel.Count -eq 0) { if (-not $Deferred) { [void](Show-Msg 'Nothing selected.') }; return $false }
    if (-not $Silent) {
        $names = ($sel | ForEach-Object { ' - ' + $_.Title }) -join "`n"
        $r = Show-Msg ("Apply these {0} tweak(s)?`n`n{1}`n`nA backup is saved first; use 'Restore all' to undo." -f $sel.Count, $names) 'YesNo' 'Question'
        if ($r -ne 'Yes') { return $false }
    }
    $script:Busy = $true
    $form.Cursor = 'WaitCursor'
    $pb.Minimum = 0; $pb.Maximum = $sel.Count; $pb.Value = 0
    $needReboot = $false
    Write-Log ('===== APPLY ({0}) =====' -f $cbProfile.SelectedItem)
    foreach ($t in $sel) {
        Set-Status "Applying: $($t.Title)"
        Write-Log "APPLY: $($t.Title)"
        try {
            & $t.Apply
            if ($t.Reboot) { $needReboot = $true }
        } catch {
            Write-Log ('  ! FAILED: ' + $_.Exception.Message)
            if ($t.Id -eq 'RestorePoint') {
                $r = Show-Msg ("Could not create a System Restore point:`n{0}`n`nContinue anyway? (NightFrame's own undo backup is still saved.)" -f $_.Exception.Message) 'YesNo' 'Warning'
                if ($r -ne 'Yes') { break }
            }
        }
        if ($pb.Value -lt $pb.Maximum) { $pb.Value++ }
        [Windows.Forms.Application]::DoEvents()
    }
    $f = Save-Journal
    if ($f) { Write-Log "Backup saved: $f" }
    $form.Cursor = 'Default'
    $script:Busy = $false
    if ($Deferred) { $script:NeedReboot = ($script:NeedReboot -or $needReboot); return $true }
    Invoke-Scan
    if ($needReboot) {
        $r = Show-Msg "Done. Some changes need a restart (marked [restart]).`n`nRestart now?" 'YesNo' 'Question'
        if ($r -eq 'Yes') { Restart-Computer -Force }
    } else {
        Set-Status 'Tweaks applied.'
    }
    return $true
}

function Set-ProcPriority($p, [string]$Cls) {
    if ($p.Name -match $script:AcGameRx) {
        $exe = if ($p.Path) { [IO.Path]::GetFileName($p.Path) } else { "$($p.Name).exe" }
        $v = if ($Cls -eq 'High') { 3 } else { 6 }
        Set-Reg "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$exe\PerfOptions" 'CpuPriorityClass' $v
        Write-Log ("Anti-cheat game {0}: priority {1} set for its next launch (the running game is not touched)" -f $p.Name, $Cls)
        return
    }
    try {
        (Get-Process -Id $p.Id -ErrorAction Stop).PriorityClass = $Cls
        Write-Log ("Priority {0} -> {1} [{2}]" -f $Cls, $p.Name, $p.Id)
    } catch {
        Write-Log ("! Cannot set priority of {0}: {1}" -f $p.Name, $_.Exception.Message)
    }
}

function Invoke-AutoBoost {
    $prof = [string]$cbProfile.SelectedItem
    $n = 0
    foreach ($p in $script:Scan) {
        if ($p.Category -eq 'Game') {
            Set-ProcPriority $p $(if ($prof -eq 'Gaming + Streaming') { 'AboveNormal' } else { 'High' }); $n++
            if ($script:PinFiveM -and $p.Name -match $script:FiveMGameRx) { [void](Set-PCoreAffinity $p.Id $p.Name) }
        } elseif ($p.Category -eq 'Streaming' -and $p.Name -notmatch 'Discord|Voicemod|StreamDeck') {
            Set-ProcPriority $p $(if ($prof -eq 'Gaming') { 'AboveNormal' } else { 'High' }); $n++
        }
    }
    if ($n -eq 0) { Write-Log 'Auto-boost: no game or streaming app detected.' }
    return $n
}

function Get-SelectedProcs { return @($lvP.SelectedItems | ForEach-Object { $_.Tag }) }

function Update-LiveMonInfo {
    if (-not $script:Mon -or -not $script:Snap) { return }
    $S = $script:Snap
    $script:Mon.CpuName = (($S.CPU -replace '\(R\)|\(TM\)|\bCPU\b|\bProcessor\b|\d+-Core|@.*$', '') -replace '\s+', ' ').Trim()
    $c = [int]$S.Cores; $t = [int]$S.Threads; $p = $t - $c
    if ($S.CPU -match 'Intel' -and $p -gt 0 -and $p -lt $c) {
        $script:Mon.PThreads = 2 * $p; $script:Mon.GroupA = 'P-CORES'; $script:Mon.GroupB = 'E-CORES'; $script:Mon.Smt = $true; $script:Mon.GroupBSmt = $false
    } elseif ($S.CPU -match 'Ryzen 9 (7900X3D|7950X3D|9900X3D|9950X3D)') {
        $script:Mon.PThreads = [int]($t / 2); $script:Mon.GroupA = 'V-CACHE CCD0'; $script:Mon.GroupB = 'CCD1'; $script:Mon.Smt = ($t -eq 2 * $c); $script:Mon.GroupBSmt = ($t -eq 2 * $c)
    } else {
        $script:Mon.PThreads = 0; $script:Mon.Smt = ($t -eq 2 * $c)
    }
}

# Runs every 3 s: tells the monitor which game to track, reads the real clock, auto-locks FiveM
function Update-LiveTarget {
    $procs = @(Get-Process -ErrorAction SilentlyContinue)
    $game = $procs | Where-Object { $_.ProcessName -match $script:FiveMGameRx } | Select-Object -First 1
    if (-not $game) { $game = $procs | Where-Object { $_.ProcessName -match $script:FpsRx -or $_.ProcessName -match $script:RacingRx -or ($_.ProcessName -match $script:GameNameRx) } | Select-Object -First 1 }
    if ($script:Mon) {
        if ($game) { if ($script:Mon.GamePid -ne $game.Id) { $script:Mon.GameName = $game.ProcessName }; $script:Mon.GamePid = $game.Id } else { $script:Mon.GamePid = 0; $script:Mon.GameName = '' }
        if ($tabs.SelectedTab -eq $tabLv) {
            try {
                $pi = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop
                $script:Mon.ClockMHz = [int]([double]$pi.ProcessorFrequency * [double]$pi.PercentProcessorPerformance / 100)
            } catch {}
        }
    }
    # FiveM resets the core mask while it loads a server, so the lock is checked every 3 s and put back
    if ($script:AutoLock -and $game -and $game.ProcessName -match $script:FiveMGameRx) {
        $cls = if ([string]$cbProfile.SelectedItem -eq 'Gaming + Streaming') { 'AboveNormal' } else { 'High' }
        $first = -not $script:Locked.ContainsKey($game.Id)
        if ($first) { $script:Locked[$game.Id] = 0 }
        $n = [int]$script:Locked[$game.Id]
        if ($n -ge 40) { return }
        $curPrio = ''; try { $curPrio = [string]$game.PriorityClass } catch {}
        if ($curPrio -and $curPrio -ne $cls -and $curPrio -ne 'RealTime') {
            try { $game.PriorityClass = $cls; Write-Log ("Auto-lock: {0} [{1}] priority {2} -> {3}" -f $game.ProcessName, $game.Id, $curPrio, $cls) } catch { Write-Log "! Auto-lock priority: $($_.Exception.Message)" }
        }
        $mask = Get-PCoreMask
        if ($mask) {
            $cur = 0; try { $cur = [int64]$game.ProcessorAffinity } catch {}
            if ($cur -ne $mask) {
                if (-not $first) { Write-Log ("Auto-lock: {0} reset its cores (0x{1:X}) - pinned again" -f $game.ProcessName, $cur) }
                if (Set-PCoreAffinity $game.Id $game.ProcessName) { $script:Locked[$game.Id] = $n + 1 }
                if ($n + 1 -ge 40) { Write-Log '! Auto-lock: FiveM keeps resetting its cores - stopped re-pinning for this session' }
            }
        }
    }
}

# ------------------------------------------------------------- events ----
$btnRescan.Add_Click({ Invoke-Scan })
$btnRestore.Add_Click({ Invoke-RestoreAll })
$cbProfile.Add_SelectedIndexChanged({
    if ($script:Busy -or -not $script:Snap) { return }
    Fill-Tweaks
    Write-Rich $rtAna (Get-Analysis $script:Snap $script:Scan ([string]$cbProfile.SelectedItem))
})
$btnRec.Add_Click({ Fill-Tweaks })
$btnSvApply.Add_Click({ Invoke-ServiceApply })
$btnSvRec.Add_Click({ foreach ($i in $lvS.Items) { $i.Checked = ($i.Tag.Rec -and -not $i.Tag.Done) } })
$btnSvNone.Add_Click({ foreach ($i in $lvS.Items) { $i.Checked = $false } })
$btnSvRef.Add_Click({ Fill-Services $false })
$btnSvMsc.Add_Click({ Start-Process services.msc })
$script:SvLoaded = $false
$tabs.Add_SelectedIndexChanged({ if ($tabs.SelectedTab -eq $tabSv -and -not $script:SvLoaded) { $script:SvLoaded = $true; Fill-Services $true } })
$btnNone.Add_Click({ foreach ($i in $lvT.Items) { $i.Checked = $false } })
$btnApply.Add_Click({ [void](Invoke-ApplyTweaks) })

$btnOneClick.Add_Click({
    $r = Show-Msg ("One-click optimize will:`n`n1. Rescan this PC`n2. Apply every RECOMMENDED tweak for the '{0}' profile (backup first)`n3. Raise priority of detected games / streaming apps`n`nContinue?" -f $cbProfile.SelectedItem) 'YesNo' 'Question'
    if ($r -ne 'Yes') { return }
    Invoke-Scan
    Fill-Tweaks
    $tabs.SelectedTab = $tabTw
    $n = Invoke-AutoBoost
    [void](Invoke-ApplyTweaks $true)
    Write-Log "One-click: boosted $n process(es)."
})

$btnBoostAll.Add_Click({
    $n = Invoke-AutoBoost
    Invoke-Scan
    Set-Status "Auto-boost: $n process(es) adjusted."
})
$btnHigh.Add_Click({ foreach ($p in Get-SelectedProcs) { Set-ProcPriority $p 'High' }; Invoke-Scan })
$btnAbove.Add_Click({ foreach ($p in Get-SelectedProcs) { Set-ProcPriority $p 'AboveNormal' }; Invoke-Scan })

$btnPerm.Add_Click({
    $sel = Get-SelectedProcs
    if (-not $sel) { [void](Show-Msg 'Select a game or app in the list first.'); return }
    $r = Show-Msg "Always start the selected program(s) with HIGH priority (Image File Execution Options)?`n`nNote: a few anti-cheat systems block priority changes; that is harmless." 'YesNo' 'Question'
    if ($r -ne 'Yes') { return }
    foreach ($p in $sel) {
        $exe = if ($p.Path) { [IO.Path]::GetFileName($p.Path) } else { "$($p.Name).exe" }
        Set-Reg "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\$exe\PerfOptions" 'CpuPriorityClass' 3
        Write-Log "Permanent High priority: $exe"
    }
    $f = Save-Journal; if ($f) { Write-Log "Backup saved: $f" }
})

$btnGpuPref.Add_Click({
    $sel = Get-SelectedProcs
    if (-not $sel) { [void](Show-Msg 'Select a game in the list first.'); return }
    foreach ($p in $sel) {
        if (-not $p.Path) { Write-Log "! No path for $($p.Name)"; continue }
        Set-Reg 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences' $p.Path 'GpuPreference=2;' 'String'
        Write-Log "High-performance GPU: $($p.Path)"
    }
    $f = Save-Journal; if ($f) { Write-Log "Backup saved: $f" }
    [void](Show-Msg 'Done. Restart the game for the GPU preference to take effect.')
})

$btnFsoExe.Add_Click({
    $sel = Get-SelectedProcs
    if (-not $sel) { [void](Show-Msg 'Select a game in the list first.'); return }
    $k = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'
    foreach ($p in $sel) {
        if (-not $p.Path) { Write-Log "! No path for $($p.Name)"; continue }
        $cur = [string](Get-RegValue $k $p.Path '')
        if ($cur -match 'DISABLEDXMAXIMIZEDWINDOWEDMODE') { continue }
        $new = if ($cur) { "$cur DISABLEDXMAXIMIZEDWINDOWEDMODE" } else { '~ DISABLEDXMAXIMIZEDWINDOWEDMODE' }
        Set-Reg $k $p.Path $new 'String'
        Write-Log "Fullscreen optimizations disabled for: $($p.Path)"
    }
    $f = Save-Journal; if ($f) { Write-Log "Backup saved: $f" }
    [void](Show-Msg 'Done. Restart the game to test it.')
})

$btnFiveM.Add_Click({ Invoke-FiveMOptimize })
$btnFiveM1.Add_Click({ Invoke-FiveMOneTap })
$btnComp.Add_Click({ Invoke-CompOptimize })
$btnShortcut.Add_Click({ New-NFShortcut })
$btnHpFolder.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$script:AppDir`"" })
$btnPin.Add_Click({
    if (-not (Get-PCoreMask)) { [void](Show-Msg 'Not needed on this CPU. Core pinning helps only Intel 12th-14th gen (P+E cores) on Windows 10 and AMD Ryzen 9 X3D (two CCDs).'); return }
    $sel = Get-SelectedProcs
    if (-not $sel) { [void](Show-Msg 'Select a game in the list first.'); return }
    foreach ($p in $sel) {
        if ($p.Name -match $script:AcGameRx) { Write-Log "Skipped $($p.Name): anti-cheat game - core pinning is not used on it"; continue }
        [void](Set-PCoreAffinity $p.Id $p.Name)
    }
})
$btnKill.Add_Click({
    $sel = Get-SelectedProcs
    if (-not $sel) { return }
    $names = ($sel | ForEach-Object { '{0} (PID {1})' -f $_.Name, $_.Id }) -join "`n"
    $r = Show-Msg "End these processes? Unsaved work in them will be lost.`n`n$names" 'YesNo' 'Warning'
    if ($r -ne 'Yes') { return }
    foreach ($p in $sel) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; Write-Log "Ended $($p.Name) [$($p.Id)]" }
        catch { Write-Log ("! Could not end {0}: {1}" -f $p.Name, $_.Exception.Message) }
    }
    Invoke-Scan
})

$btnStartup.Add_Click({ Start-Process taskmgr.exe -ArgumentList '/0 /startup' })
$btnGfx.Add_Click({ Start-Process 'ms-settings:display-advancedgraphics' })
$btnGameMode.Add_Click({ Start-Process 'ms-settings:gaming-gamemode' })
$btnDisplay.Add_Click({ Start-Process 'ms-settings:display' })
$btnFolder.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$script:AppDir`"" })
$btnCombat.Add_Click({
    if (-not $script:Snap) { Invoke-Scan }
    Set-Status 'Combat check: testing input, display, FiveM settings and ping...'
    $form.Cursor = 'WaitCursor'
    $t = ''; try { $t = Get-CombatReport } catch { $t = '[!] Combat check error: ' + $_.Exception.Message }
    $form.Cursor = 'Default'
    Set-Status 'Combat check done.'
    Write-Log (($t -split "`r`n")[1])
    Show-NFReport 'Combat check' $t
})
$btnPing.Add_Click({
    Set-Status 'Ping test running (about 5 seconds)...'
    $form.Cursor = 'WaitCursor'
    $t = ''; try { $t = (Get-NetReport).Text } catch { $t = '[!] Ping test error: ' + $_.Exception.Message }
    $form.Cursor = 'Default'
    Set-Status 'Ping test done.'
    Show-NFReport 'Ping test' $t
})

$btnAudit.Add_Click({ Show-OldTweakAudit })
$btnOneTap.Add_Click({ Invoke-FiveMOneTap })
$cbLock.Add_CheckedChanged({
    $script:AutoLock = $cbLock.Checked; $script:Locked = @{}
    Write-Log $(if ($cbLock.Checked) { 'Auto-lock FiveM ON: priority + fastest cores the moment FiveM starts (while NightFrame is open)' } else { 'Auto-lock FiveM OFF' })
})
$cbAnim.Add_CheckedChanged({ if ($script:Mon) { $script:Mon.Animate = $cbAnim.Checked } })
$btnCpuRam.Add_Click({
    if (-not $script:Snap) { Invoke-Scan }
    Set-Status 'CPU & RAM check...'
    $form.Cursor = 'WaitCursor'
    $t = ''; try { $t = Get-CpuRamReport } catch { $t = '[!] CPU & RAM check error: ' + $_.Exception.Message }
    $form.Cursor = 'Default'
    Set-Status 'CPU & RAM check done.'
    Show-NFReport 'CPU & RAM check' $t
})
$btnRamClean.Add_Click({
    $r = Invoke-RamClean 'manual'
    if ($r) { Set-Status ('RAM cleaned: standby cache {0:N0} -> {1:N0} MB, truly free {2:N0} -> {3:N0} MB' -f $r.Before.StandbyMB, $r.After.StandbyMB, $r.Before.FreeMB, $r.After.FreeMB) }
    else { Set-Status 'RAM clean failed - see Log tab' }
})
$script:LastRamClean = [datetime]::MinValue
$script:RamTick = 0
$cbAutoRam.Add_CheckedChanged({ Write-Log $(if ($cbAutoRam.Checked) { 'Auto-clean RAM ON: empties the standby cache when a game runs and free RAM < 1 GB (needs NightFrame open)' } else { 'Auto-clean RAM OFF' }) })

# live CPU / RAM / GPU meter
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({
    if ($script:Busy) { return }
    try {
        $c = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'").PercentProcessorTime
        $o = Get-CimInstance Win32_OperatingSystem
        $r = [math]::Round((1 - $o.FreePhysicalMemory / $o.TotalVisibleMemorySize) * 100)
        $g = Get-GpuTotal
        $lblLive.Text = "CPU $c%   |   RAM $r%   |   GPU $g%   "
        if ($script:Mon) { $script:Mon.Gpu = [double]$g }
        if ($script:Stats.Count -eq 3) { $script:Stats[0].Value = [double]$c; $script:Stats[1].Value = [double]$r; $script:Stats[2].Value = [double]$g }
    } catch {}
    Update-LiveTarget
    if ($cbAutoRam.Checked) {
        $script:RamTick++
        if ($script:RamTick % 5 -eq 0 -and ((Get-Date) - $script:LastRamClean).TotalSeconds -ge 120) {
            try {
                $live = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match $script:FiveMRx -or $_.ProcessName -match $script:FpsRx -or $_.ProcessName -match $script:RacingRx -or $_.ProcessName -match $script:GameNameRx })
                $m = Get-MemCounters
                if ($live.Count -and $m -and $m.FreeMB -lt 1024 -and $m.StandbyMB -gt 1024) { [void](Invoke-RamClean ('auto, ' + $live[0].ProcessName)) }
            } catch {}
        }
    }
})

if ($script:Nav) {
    $script:Nav.add_SelectedChanged({ $p = $script:Pages[$script:Nav.SelectedIndex]; if ($tabs.SelectedTab -ne $p) { $tabs.SelectedTab = $p } })
    $tabs.Add_SelectedIndexChanged({ $i = [array]::IndexOf($script:Pages, $tabs.SelectedTab); if ($i -ge 0 -and $script:Nav.SelectedIndex -ne $i) { $script:Nav.SelectedIndex = $i } })
}
$form.Opacity = 0
$fadeIn = New-Object Windows.Forms.Timer
$fadeIn.Interval = 15
$fadeIn.Add_Tick({ if ($form.Opacity -lt 1) { $form.Opacity = [math]::Min(1, $form.Opacity + 0.08) } else { $fadeIn.Stop() } })
$form.Add_Shown({
    $fadeIn.Start()
    $form.Activate()
    $split.SplitterDistance = [int]($split.Width * 0.45)
    $lvP.Add_Resize({ Set-FillColumn $lvP })
    $lvT.Add_Resize({ Set-FillColumn $lvT })
    $lvS.Add_Resize({ Set-FillColumn $lvS })
    $split.Add_Resize({ try { $split.SplitterDistance = [int]($split.Width * 0.45) } catch {} })
    Write-Log "NightFrame v$script:AppVer started (backups: $script:BackupDir)"
    Invoke-Scan
    $timer.Start()
})
$form.Add_FormClosing({ $timer.Stop() })

try {
    [void]$form.ShowDialog()
} catch {
    [System.Windows.Forms.MessageBox]::Show("NightFrame crashed:`n$($_.Exception.Message)`n`nLog: $script:LogFile", 'NightFrame', 'OK', 'Error') | Out-Null
}
