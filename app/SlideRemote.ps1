<#
  Slide Remote - control PowerPoint on this PC from your phone.

  Runs a small web server on this computer. Your phone opens the remote in its
  web browser (same Wi-Fi), so nothing has to be installed on the phone.

  Usage (normally started by "Start Slide Remote.bat"):
    powershell -NoProfile -ExecutionPolicy Bypass -File SlideRemote.ps1 [-Port 8765] [-Demo] [-NoBrowser] [-NewCode]

  -Demo       Fake presentation, no PowerPoint needed (try out the phone remote).
  -NoBrowser  Do not open the pairing page in this PC's browser.
  -NewCode    Make a new 6-digit pairing code (phones paired before must re-pair).

  This file must stay plain ASCII: Windows PowerShell 5.1 reads BOM-less scripts
  in the local code page.
#>
param(
  [int]$Port = 8765,
  [switch]$Demo,
  [switch]$NoBrowser,
  [switch]$NewCode
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 can turn arrays into {"value":[...],"Count":n} in JSON; this is the usual fix.
try { Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue } catch {}
$WebRoot   = Join-Path $PSScriptRoot 'web'
$OnWindows = ($env:OS -eq 'Windows_NT')

# ---------------------------------------------------------------------------
# Settings, pairing code, slide-image cache
# ---------------------------------------------------------------------------
$DataDir = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'SlideRemote'
if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
$CodeFile  = Join-Path $DataDir 'pair-code.txt'
$CacheRoot = Join-Path ([IO.Path]::GetTempPath()) 'SlideRemote-cache'
try { if (Test-Path -LiteralPath $CacheRoot) { Remove-Item -LiteralPath $CacheRoot -Recurse -Force } } catch {}

function New-PairCode {
  $b = New-Object byte[] 4
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
  return ('{0:D6}' -f ([BitConverter]::ToUInt32($b, 0) % 1000000))
}

$Code = ''
if (-not $NewCode -and (Test-Path -LiteralPath $CodeFile)) { $Code = ([IO.File]::ReadAllText($CodeFile)).Trim() }
if ($Code -notmatch '^\d{6}$') { $Code = New-PairCode; [IO.File]::WriteAllText($CodeFile, $Code) }

$script:Mode    = 'auto'   # auto = PowerPoint when open, otherwise clicker keys; keys = always clicker keys
$script:Gen     = 0        # bumps when the phone asks to refresh slide pictures
$script:LaserOn = $false
$script:PenLast = $null
$script:Fails   = @{}      # ip -> wrong-code counter
$script:Phones  = @{}      # ip -> last seen

# ---------------------------------------------------------------------------
# Windows helpers: mouse, keyboard, window position (user32.dll)
# ---------------------------------------------------------------------------
$NativeOK = $false
if ($OnWindows -and -not $Demo) {
  $nativeSource = @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class SlideRemoteNative {
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] static extern void mouse_event(uint flags, int dx, int dy, int data, UIntPtr extra);
  [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
  [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO mi);
  [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr h);
  [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr h, IntPtr dc);
  [DllImport("gdi32.dll")] static extern int GetDeviceCaps(IntPtr dc, int index);
  [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }

  public static void DpiAware() { try { SetProcessDPIAware(); } catch { } }
  public static void MoveTo(int x, int y) { SetCursorPos(x, y); }
  public static void MoveBy(int dx, int dy) { POINT p; GetCursorPos(out p); SetCursorPos(p.X + dx, p.Y + dy); }
  public static void Click(bool right) {
    uint down = right ? 0x0008u : 0x0002u, up = right ? 0x0010u : 0x0004u;
    mouse_event(down, 0, 0, 0, UIntPtr.Zero); mouse_event(up, 0, 0, 0, UIntPtr.Zero);
  }
  public static void Scroll(int amount) { mouse_event(0x0800, 0, 0, amount, UIntPtr.Zero); }
  public static void Key(byte vk, bool extended) {
    uint f = extended ? 1u : 0u;
    keybd_event(vk, 0, f, UIntPtr.Zero); keybd_event(vk, 0, f | 2u, UIntPtr.Zero);
  }
  // Client area of a window in screen pixels: x, y, width, height
  public static int[] ClientArea(long hwnd) {
    RECT r; IntPtr h = new IntPtr(hwnd);
    if (hwnd == 0 || !GetClientRect(h, out r)) return null;
    POINT p = new POINT(); ClientToScreen(h, ref p);
    return new int[] { p.X, p.Y, r.Right - r.Left, r.Bottom - r.Top };
  }
  public static int SystemDpi() {
    IntPtr dc = GetDC(IntPtr.Zero);
    int d = GetDeviceCaps(dc, 88);
    ReleaseDC(IntPtr.Zero, dc);
    return d > 0 ? d : 96;
  }
  // The slideshow window of PowerPoint (any of these process ids): the window of
  // class "screenClass" if there is one, otherwise the biggest full-screen window.
  // Presenter View ("PodiumParent") is skipped.
  public static int[] FindShowArea(int[] pids) {
    return ClientArea(FindShowWindow(pids));
  }
  public static long FindShowWindow(int[] pids) {
    IntPtr best = IntPtr.Zero; long bestScore = -1;
    EnumWindows(delegate (IntPtr h, IntPtr l) {
      if (!IsWindowVisible(h)) return true;
      uint pid; GetWindowThreadProcessId(h, out pid);
      if (Array.IndexOf(pids, (int)pid) < 0) return true;
      StringBuilder sb = new StringBuilder(256);
      GetClassName(h, sb, sb.Capacity);
      string cls = sb.ToString();
      if (cls == "PodiumParent") return true;
      RECT r; if (!GetWindowRect(h, out r)) return true;
      long area = (long)(r.Right - r.Left) * (long)(r.Bottom - r.Top);
      if (area <= 0) return true;
      long score;
      if (cls == "screenClass") {
        score = area + (1L << 40);
      } else {
        MONITORINFO mi = new MONITORINFO();
        mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
        if (!GetMonitorInfo(MonitorFromWindow(h, 2), ref mi)) return true;
        bool full = r.Left <= mi.rcMonitor.Left && r.Top <= mi.rcMonitor.Top && r.Right >= mi.rcMonitor.Right && r.Bottom >= mi.rcMonitor.Bottom;
        if (!full) return true;
        score = area;
      }
      if (score > bestScore) { bestScore = score; best = h; }
      return true;
    }, IntPtr.Zero);
    return best.ToInt64();
  }
}
'@
  try {
    if (-not ('SlideRemoteNative' -as [type])) { Add-Type -TypeDefinition $nativeSource -Language CSharp }
    [SlideRemoteNative]::DpiAware()
    $NativeOK = $true
  } catch {
    Write-Host "Note: laser pointer, mouse and clicker-key features are off on this PC." -ForegroundColor Yellow
    Write-Host "      ($($_.Exception.Message))" -ForegroundColor DarkYellow
  }
}

# Live view: a picture of what the audience sees right now (animations, colors, ink)
$CaptureOK = $false
if ($NativeOK) {
  $captureSource = @'
using System;
using System.IO;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class SlideRemoteCapture {
  [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  [StructLayout(LayoutKind.Sequential)] struct POINT { public int X; public int Y; }
  [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref POINT p);

  static bool MostlyBlack(Bitmap b) {
    for (int i = 1; i < 8; i++) for (int j = 1; j < 8; j++) {
      Color c = b.GetPixel(b.Width * i / 8, b.Height * j / 8);
      if (c.R + c.G + c.B > 24) return false;
    }
    return true;
  }

  // Picture of the screen area x, y, w, h (the slide). Tries the window itself first
  // (works even if another window covers it), then the screen.
  public static byte[] CaptureSlide(long hwnd, int x, int y, int w, int h, int maxW, int quality) {
    if (w <= 0 || h <= 0) return null;
    Bitmap shot = null;
    if (hwnd != 0) {
      try {
        IntPtr hw = new IntPtr(hwnd);
        RECT r; POINT o = new POINT();
        if (GetClientRect(hw, out r) && ClientToScreen(hw, ref o) && r.Right > 0 && r.Bottom > 0) {
          using (Bitmap win = new Bitmap(r.Right, r.Bottom, PixelFormat.Format24bppRgb)) {
            bool ok;
            using (Graphics g = Graphics.FromImage(win)) {
              IntPtr dc = g.GetHdc();
              ok = PrintWindow(hw, dc, 3);   // client area, full DirectX content
              g.ReleaseHdc(dc);
            }
            Rectangle crop = Rectangle.Intersect(new Rectangle(x - o.X, y - o.Y, w, h), new Rectangle(0, 0, r.Right, r.Bottom));
            if (ok && crop.Width > 0 && crop.Height > 0) {
              shot = win.Clone(crop, PixelFormat.Format24bppRgb);
              if (MostlyBlack(shot)) { shot.Dispose(); shot = null; }
            }
          }
        }
      } catch { shot = null; }
    }
    if (shot == null) {
      shot = new Bitmap(w, h, PixelFormat.Format24bppRgb);
      using (Graphics g = Graphics.FromImage(shot)) { g.CopyFromScreen(x, y, 0, 0, new Size(w, h), CopyPixelOperation.SourceCopy); }
    }
    try {
      int tw = Math.Min(maxW, shot.Width);
      int th = (int)Math.Round((double)shot.Height * tw / shot.Width);
      using (Bitmap small = new Bitmap(tw, th, PixelFormat.Format24bppRgb)) {
        using (Graphics g = Graphics.FromImage(small)) {
          g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBilinear;
          g.DrawImage(shot, 0, 0, tw, th);
        }
        ImageCodecInfo jpeg = null;
        foreach (ImageCodecInfo c in ImageCodecInfo.GetImageEncoders()) { if (c.FormatID == ImageFormat.Jpeg.Guid) jpeg = c; }
        EncoderParameters ep = new EncoderParameters(1);
        ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, (long)quality);
        using (MemoryStream ms = new MemoryStream()) {
          small.Save(ms, jpeg, ep);
          return ms.ToArray();
        }
      }
    } finally {
      shot.Dispose();
    }
  }
}
'@
  try {
    if (-not ('SlideRemoteCapture' -as [type])) { Add-Type -TypeDefinition $captureSource -Language CSharp -ReferencedAssemblies System.Drawing }
    $CaptureOK = $true
  } catch {
    Write-Host "Note: live view of the big screen is off on this PC ($($_.Exception.Message))" -ForegroundColor DarkYellow
  }
}

# ---------------------------------------------------------------------------
# Text helpers
# ---------------------------------------------------------------------------
function Clean-Text([string]$t) {
  if (-not $t) { return '' }
  return ($t -replace '\r\n|\r|\x0B', "`n").Trim()
}

function Get-DeviceName([string]$ua) {
  if (-not $ua) { return 'Phone' }
  if ($ua -match 'iPhone') { return 'iPhone' }
  if ($ua -match 'iPad') { return 'iPad' }
  if ($ua -match 'Android') { return 'Android phone' }
  return 'Web browser'
}

function Write-Log([string]$msg) {
  Write-Host ('[{0}] {1}' -f (Get-Date).ToString('HH:mm:ss'), $msg)
}

# ---------------------------------------------------------------------------
# PowerPoint (COM automation)
# ---------------------------------------------------------------------------
function Get-PowerPoint {
  try { return [Runtime.InteropServices.Marshal]::GetActiveObject('PowerPoint.Application') } catch {}
  # Office only registers itself once its window has lost focus at least once.
  # If PowerPoint is running, asking COM for it attaches to that same copy.
  try {
    if (Get-Process -Name POWERPNT -ErrorAction SilentlyContinue) { return New-Object -ComObject PowerPoint.Application }
  } catch {}
  return $null
}

# Everything we need to know about what PowerPoint is doing right now.
function Get-Ctx {
  $app = Get-PowerPoint
  if ($null -eq $app) { return $null }
  $ctx = @{ App = $app; Pres = $null; Show = $null; View = $null; InShow = $false; State = 0; Index = 0; Protected = $false }
  try {
    if ($app.SlideShowWindows.Count -gt 0) {
      $ssw = $app.SlideShowWindows.Item(1)
      $ctx.Show = $ssw; $ctx.View = $ssw.View; $ctx.Pres = $ssw.Presentation; $ctx.InShow = $true
    }
  } catch {}
  if ($null -eq $ctx.Pres) {
    try {
      if ($app.Presentations.Count -gt 0) {
        try { $ctx.Pres = $app.ActivePresentation } catch { $ctx.Pres = $app.Presentations.Item(1) }
      }
    } catch {}
  }
  if ($null -eq $ctx.Pres) {
    try { $ctx.Protected = ($app.ProtectedViewWindows.Count -gt 0) } catch {}
    return $ctx
  }
  if ($ctx.InShow) {
    try { $ctx.State = [int]$ctx.View.State } catch {}
    try { $ctx.Index = [int]$ctx.View.Slide.SlideIndex } catch { $ctx.Index = 0 }
  } else {
    try { $ctx.Index = [int]$app.ActiveWindow.View.Slide.SlideIndex } catch {
      try { $ctx.Index = [int]$app.ActiveWindow.Selection.SlideRange.Item(1).SlideIndex } catch { $ctx.Index = 1 }
    }
  }
  return $ctx
}

function Get-SlideTitle($slide) {
  try {
    if ($slide.Shapes.HasTitle) {
      $t = Clean-Text $slide.Shapes.Title.TextFrame.TextRange.Text
      if ($t) { return ($t -replace '\s+', ' ') }
    }
  } catch {}
  return ''
}

# Notes text with bullets, numbering and indents kept (PowerPoint's plain text drops them)
function Format-NotesText($tr) {
  $raw = [string]$tr.Text
  if (-not $raw.Trim()) { return '' }
  $plain = Clean-Text $raw
  try {
    $paras = $raw -split '\r\n|\r'
    if ($paras.Count -gt 80) { return $plain }
    $bullet = [string][char]0x2022
    $lines = New-Object System.Collections.Generic.List[string]
    for ($p = 1; $p -le $paras.Count; $p++) {
      $line = ($paras[$p - 1] -replace '\x0B', "`n").TrimEnd()
      if ($line) {
        $para = $tr.Paragraphs($p, 1)
        $level = 1
        try { $level = [int]$para.IndentLevel } catch {}
        $prefix = ''
        try {
          $b = $para.ParagraphFormat.Bullet
          if ($b.Visible -eq -1) {
            if ($b.Type -eq 2) { $prefix = '' + $b.Number + '. ' } else { $prefix = $bullet + ' ' }
          }
        } catch {}
        $pad = '    ' * [Math]::Max(0, [Math]::Min(4, $level - 1))
        $line = $pad + $prefix + ($line -replace "`n", ("`n" + $pad + (' ' * $prefix.Length)))
      }
      $lines.Add($line)
    }
    return (($lines -join "`n") -replace '\n{3,}', "`n`n").Trim()
  } catch {
    return $plain
  }
}

$script:NotesCache = @{}
function Get-SlideNotes($slide, [string]$cacheKey) {
  if ($cacheKey -and $script:NotesCache.ContainsKey($cacheKey)) { return $script:NotesCache[$cacheKey] }
  $text = ''
  try {
    $ph = $slide.NotesPage.Shapes.Placeholders
    for ($i = 1; $i -le $ph.Count; $i++) {
      $sh = $ph.Item($i)
      # 2 = ppPlaceholderBody: the speaker-notes text box
      if ($sh.PlaceholderFormat.Type -eq 2 -and $sh.HasTextFrame) { $text = Format-NotesText $sh.TextFrame.TextRange; break }
    }
  } catch {}
  if ($cacheKey) {
    if ($script:NotesCache.Count -gt 500) { $script:NotesCache.Clear() }
    $script:NotesCache[$cacheKey] = $text
  }
  return $text
}

function Test-Hidden($slide) {
  try { return ($slide.SlideShowTransition.Hidden -eq -1) } catch { return $false }
}

# Short id for "this presentation, this many slides, this refresh" (used to
# invalidate cached slide pictures on the phone and here).
function Get-PresKey($pres) {
  $name = ''; $count = 0
  try { $name = $pres.FullName } catch {}
  try { $count = $pres.Slides.Count } catch {}
  $sha = [Security.Cryptography.SHA256]::Create()
  $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$name|$count"))
  return ([BitConverter]::ToString($hash, 0, 6) -replace '-', '').ToLower() + '-' + $script:Gen
}

function New-BaseState {
  return [ordered]@{
    ok = $true; demo = [bool]$Demo; mode = $script:Mode; native = $NativeOK
    ppt = $false; hasPres = $false; protected = $false
    name = ''; count = 0; index = 0; inShow = $false; screen = 'none'
    title = ''; notes = ''; next = 0; nextTitle = ''; key = ''; aspect = 1.7778
    click = 0; clicks = 0; live = ($CaptureOK -or [bool]$Demo)
    error = $null
  }
}

function Get-PptState {
  $st = New-BaseState
  if ($script:Mode -eq 'keys') { return $st }
  $ctx = Get-Ctx
  if ($null -eq $ctx) { return $st }
  $st.ppt = $true
  $st.protected = $ctx.Protected
  if ($null -eq $ctx.Pres) { return $st }
  $pres = $ctx.Pres
  $st.hasPres = $true
  try { $st.name = [string]$pres.Name } catch {}
  try { $st.count = [int]$pres.Slides.Count } catch {}
  try { $st.aspect = [double]$pres.PageSetup.SlideWidth / [double]$pres.PageSetup.SlideHeight } catch {}
  $st.key = Get-PresKey $pres
  $st.inShow = $ctx.InShow
  $st.index = $ctx.Index
  if ($ctx.InShow) {
    $st.screen = switch ($ctx.State) { 3 { 'black' } 4 { 'white' } 5 { 'done' } default { 'normal' } }
    # where we are in the slide's click animations (the phone refreshes its live picture when this moves)
    try { $st.click = [int]$ctx.View.GetClickIndex() } catch {}
    try { $st.clicks = [int]$ctx.View.GetClickCount() } catch {}
  }
  if ($st.index -ge 1 -and $st.index -le $st.count) {
    try {
      $slide = $pres.Slides.Item($st.index)
      $st.title = Get-SlideTitle $slide
      $st.notes = Get-SlideNotes $slide ($st.key + '|' + $slide.SlideID)
    } catch {}
    # Next slide the audience will see (the slideshow skips hidden slides)
    $n = $st.index + 1
    while ($n -le $st.count -and $ctx.InShow -and (Test-Hidden ($pres.Slides.Item($n)))) { $n++ }
    if ($n -le $st.count) {
      $st.next = $n
      try { $st.nextTitle = Get-SlideTitle ($pres.Slides.Item($n)) } catch {}
    }
  }
  return $st
}

function Set-EditSlide($ctx, [int]$n) {
  $count = $ctx.Pres.Slides.Count
  if ($n -lt 1) { $n = 1 }
  if ($n -gt $count) { $n = $count }
  try { $ctx.App.ActiveWindow.View.GotoSlide($n) } catch { try { $ctx.Pres.Slides.Item($n).Select() } catch {} }
}

function Start-Show($ctx, [int]$n) {
  if ($n -lt 1) { $n = 1 }
  if ($n -gt 1) {
    # Same as PowerPoint's own "From Current Slide" button (lets you go back to earlier slides)
    $ran = $false
    try {
      Set-EditSlide $ctx $n
      $ctx.App.CommandBars.ExecuteMso('SlideShowFromCurrent')
      $ran = $true
    } catch {}
    if ($ran) {
      for ($i = 0; $i -lt 20; $i++) {
        try { if ($ctx.App.SlideShowWindows.Count -gt 0) { return } } catch {}
        Start-Sleep -Milliseconds 100
      }
    }
  }
  $ssw = $ctx.Pres.SlideShowSettings.Run()
  if ($n -gt 1) { try { $ssw.View.GotoSlide($n) } catch {} }
}

# Page Down / Page Up etc. to whatever window is in front: works with Google
# Slides, PDF viewers, Canva, Prezi... like a USB presentation clicker.
function Invoke-KeyCmd([string]$c) {
  if (-not $NativeOK) { return 'Clicker keys are not available on this PC.' }
  switch ($c) {
    'next'  { [SlideRemoteNative]::Key(0x22, $true); return $null }   # Page Down
    'prev'  { [SlideRemoteNative]::Key(0x21, $true); return $null }   # Page Up
    'first' { [SlideRemoteNative]::Key(0x24, $true); return $null }   # Home
    'last'  { [SlideRemoteNative]::Key(0x23, $true); return $null }   # End
    'black' { [SlideRemoteNative]::Key(0x42, $false); return $null }  # B
    'white' { [SlideRemoteNative]::Key(0x57, $false); return $null }  # W
    'end'   { [SlideRemoteNative]::Key(0x1B, $false); return $null }  # Esc
  }
  return 'That button needs PowerPoint (switch Control to PowerPoint in More).'
}

function Invoke-PptCmd([string]$c, $q) {
  $ctx = Get-Ctx
  if ($null -eq $ctx -or $null -eq $ctx.Pres) {
    if ($c -in @('next', 'prev', 'first', 'last', 'black', 'white', 'end')) { return Invoke-KeyCmd $c }
    if ($ctx -and $ctx.Protected) { return 'Click "Enable Editing" in PowerPoint first.' }
    return 'Open your presentation in PowerPoint first.'
  }
  $count = $ctx.Pres.Slides.Count
  if ($ctx.InShow) {
    $v = $ctx.View
    $s = $ctx.State
    $paused = ($s -eq 3 -or $s -eq 4)
    switch ($c) {
      'next'  { if ($paused) { $v.State = 1 } elseif ($s -eq 5) { $v.Exit() } else { $v.Next() } }
      'prev'  { if ($paused) { $v.State = 1 } else { $v.Previous() } }
      'first' { $v.First() }
      'last'  { $v.Last() }
      'goto'  { $n = [int]$q['n']; if ($n -ge 1 -and $n -le $count) { $v.GotoSlide($n) } }
      'black' { if ($s -eq 3) { $v.State = 1 } else { $v.State = 3 } }
      'white' { if ($s -eq 4) { $v.State = 1 } else { $v.State = 4 } }
      'end'   { $v.Exit() }
      'start' { $v.GotoSlide(1) }
      'startHere' { }
      'erase' { $v.EraseDrawing() }
      default { return 'Unknown button.' }
    }
  } else {
    switch ($c) {
      'next'  { Set-EditSlide $ctx ($ctx.Index + 1) }
      'prev'  { Set-EditSlide $ctx ($ctx.Index - 1) }
      'first' { Set-EditSlide $ctx 1 }
      'last'  { Set-EditSlide $ctx $count }
      'goto'  { Set-EditSlide $ctx ([int]$q['n']) }
      'start' { Start-Show $ctx 1 }
      'startHere' { Start-Show $ctx $ctx.Index }
      'end'   { }
      default { return 'Start the slideshow first.' }
    }
  }
  return $null
}

# Where the slide is drawn on screen, in pixels: x, y, width, height
$script:ShowArea = $null
$script:ShowHwnd = [int64]0
$script:ShowAreaTime = [DateTime]::MinValue
$script:ShowAreaNoted = $false
function Get-ShowWindowArea($ctx) {
  # remembered for 2 seconds so a laser drag doesn't search for the window on every move
  if ($script:ShowArea -and ([DateTime]::UtcNow - $script:ShowAreaTime).TotalSeconds -lt 2) { return $script:ShowArea }
  $area = $null
  $hwnd = [int64]0
  try { $hwnd = [int64]$ctx.Show.HWND } catch {}
  if ($hwnd -ne 0) { $area = [SlideRemoteNative]::ClientArea($hwnd) }
  if ($null -eq $area -or $area[2] -le 0 -or $area[3] -le 0) {
    # Some PowerPoint versions don't report the window: look for it
    $hwnd = [int64]0
    $ids = @(Get-Process -Name POWERPNT -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.Id })
    if ($ids.Count -gt 0) {
      $hwnd = [SlideRemoteNative]::FindShowWindow([int[]]$ids)
      if ($hwnd -ne 0) { $area = [SlideRemoteNative]::ClientArea($hwnd) }
    }
    if (-not $script:ShowAreaNoted) {
      $script:ShowAreaNoted = $true
      if ($area) { Write-Log "Laser: found the slideshow window by searching (PowerPoint reported $hwnd)." }
    }
  }
  if ($null -eq $area -or $area[2] -le 0 -or $area[3] -le 0) {
    # Last resort: PowerPoint's own idea of where the window is, in points
    try {
      $k = [SlideRemoteNative]::SystemDpi() / 72.0
      $area = @([int]([double]$ctx.Show.Left * $k), [int]([double]$ctx.Show.Top * $k), [int]([double]$ctx.Show.Width * $k), [int]([double]$ctx.Show.Height * $k))
      Write-Log "Laser: using PowerPoint's window position (points x $k)."
      $hwnd = [int64]0
    } catch { $area = $null }
  }
  if ($null -eq $area -or $area[2] -le 0 -or $area[3] -le 0) { return $null }
  $script:ShowArea = $area
  $script:ShowHwnd = $hwnd
  $script:ShowAreaTime = [DateTime]::UtcNow
  return $area
}

function Get-SlideScreenRect($ctx) {
  $area = Get-ShowWindowArea $ctx
  if ($null -eq $area) { return $null }
  $aspect = [double]$ctx.Pres.PageSetup.SlideWidth / [double]$ctx.Pres.PageSetup.SlideHeight
  $x = [double]$area[0]; $y = [double]$area[1]; $w = [double]$area[2]; $h = [double]$area[3]
  if ($w / $h -gt $aspect) { $cw = $h * $aspect; $x += ($w - $cw) / 2; $w = $cw }
  else { $ch = $w / $aspect; $y += ($h - $ch) / 2; $h = $ch }
  return @($x, $y, $w, $h)
}

# "0.25,0.5;0.26,0.52" -> list of (x, y) fractions of the slide
function Read-Points([string]$body) {
  $pts = New-Object System.Collections.Generic.List[object]
  if (-not $body) { return ,$pts }
  foreach ($pair in $body.Split(';')) {
    $xy = $pair.Split(',')
    if ($xy.Count -ne 2) { continue }
    try {
      $x = [Math]::Min(1.0, [Math]::Max(0.0, [double]$xy[0]))
      $y = [Math]::Min(1.0, [Math]::Max(0.0, [double]$xy[1]))
      $pts.Add(@($x, $y))
    } catch {}
  }
  return ,$pts
}

# Laser pointer and pen, positioned by touching the slide picture on the phone
function Invoke-Pointer($q, [string]$body) {
  $mode = [string]$q['m']
  $pts = Read-Points $body
  if ($Demo) { return $null }
  if (-not $NativeOK) { return 'The pointer is not available on this PC.' }
  $ctx = Get-Ctx
  if ($null -eq $ctx -or -not $ctx.InShow) { return 'Start the slideshow to use the pointer.' }
  $v = $ctx.View

  if ($mode -eq 'up') {
    if ($script:LaserOn) {
      try { $v.LaserPointerEnabled = $false } catch {}
      $script:LaserOn = $false
      # park the arrow in the corner so it doesn't sit on the slide
      $rect = Get-SlideScreenRect $ctx
      if ($rect) { [SlideRemoteNative]::MoveTo([int]($rect[0] + $rect[2] - 2), [int]($rect[1] + $rect[3] - 2)) }
      try { $v.PointerType = 4 } catch {}   # arrow hides itself after a few seconds
    }
    $script:PenLast = $null
    return $null
  }
  if ($pts.Count -eq 0) { return $null }

  if ($mode -eq 'laser') {
    if (-not $script:LaserOn) {
      try { $v.LaserPointerEnabled = $true } catch { return 'This PowerPoint version has no laser pointer.' }
      $script:LaserOn = $true
    }
    $rect = Get-SlideScreenRect $ctx
    if ($null -eq $rect) { return 'Could not find the slideshow window. The Mouse mode works as a pointer too.' }
    $p = $pts[$pts.Count - 1]
    [SlideRemoteNative]::MoveTo([int]($rect[0] + $p[0] * $rect[2]), [int]($rect[1] + $p[1] * $rect[3]))
    return $null
  }

  if ($mode -eq 'pen') {
    if ($q['s'] -eq '1') { $script:PenLast = $null }
    $color = [string]$q['c']
    if ($color -match '^[0-9a-fA-F]{6}$') {
      $r = [Convert]::ToInt32($color.Substring(0, 2), 16)
      $g = [Convert]::ToInt32($color.Substring(2, 2), 16)
      $b = [Convert]::ToInt32($color.Substring(4, 2), 16)
      try { $v.PointerColor.RGB = $r + 256 * $g + 65536 * $b } catch {}
    }
    $sw = [double]$ctx.Pres.PageSetup.SlideWidth
    $sh = [double]$ctx.Pres.PageSetup.SlideHeight
    $last = $script:PenLast
    if ($null -eq $last -and $pts.Count -eq 1) {
      # a single tap: draw a dot
      $x = $pts[0][0] * $sw; $y = $pts[0][1] * $sh
      try { $v.DrawLine($x, $y, $x + 0.8, $y + 0.8) } catch { return 'Drawing is not supported by this PowerPoint version.' }
    }
    foreach ($p in $pts) {
      $x = $p[0] * $sw; $y = $p[1] * $sh
      if ($null -ne $last) {
        try { $v.DrawLine($last[0], $last[1], $x, $y) } catch { return 'Drawing is not supported by this PowerPoint version.' }
      }
      $last = @($x, $y)
    }
    $script:PenLast = $last
    return $null
  }
  return 'Unknown pointer mode.'
}

# Phone as a touchpad for the PC's mouse
function Invoke-Mouse($q) {
  if ($Demo) { return $null }
  if (-not $NativeOK) { return 'Mouse control is not available on this PC.' }
  if ($q['start'] -eq '1') {
    # make the arrow visible during a slideshow
    $ctx = Get-Ctx
    if ($ctx -and $ctx.InShow) { try { $ctx.View.PointerType = 1 } catch {} }
  }
  $dx = 0; $dy = 0
  try { $dx = [int][Math]::Round([double]$q['dx']) } catch {}
  try { $dy = [int][Math]::Round([double]$q['dy']) } catch {}
  if ($dx -ne 0 -or $dy -ne 0) { [SlideRemoteNative]::MoveBy($dx, $dy) }
  return $null
}

function Invoke-Click($q) {
  if ($Demo) { return $null }
  if (-not $NativeOK) { return 'Mouse control is not available on this PC.' }
  $b = [string]$q['b']
  if ($b -eq 'scroll') {
    $amt = 0; try { $amt = [int]$q['d'] } catch {}
    [SlideRemoteNative]::Scroll($amt)
  } else {
    [SlideRemoteNative]::Click($b -eq 'right')
  }
  return $null
}

# Slide picture as PNG, made by PowerPoint and cached on disk. Returns the file path.
function Export-SlideImage($pres, [int]$n, [int]$w) {
  $sw = [double]$pres.PageSetup.SlideWidth
  $sh = [double]$pres.PageSetup.SlideHeight
  $h = [int][Math]::Round($w * $sh / $sw)
  $slide = $pres.Slides.Item($n)
  $dir = Join-Path $CacheRoot (Get-PresKey $pres)
  $file = Join-Path $dir ('{0}-{1}.png' -f $slide.SlideID, $w)
  if (-not (Test-Path -LiteralPath $file)) {
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $slide.Export($file, 'PNG', $w, $h)
  }
  return $file
}

function Get-SlideList {
  $list = New-Object System.Collections.Generic.List[object]
  $key = ''
  if ($Demo) {
    for ($i = 1; $i -le $DemoSlides.Count; $i++) { $list.Add([ordered]@{ n = $i; title = $DemoSlides[$i - 1].t; hidden = $false }) }
    $key = 'demo-' + $script:Gen
  } elseif ($script:Mode -ne 'keys') {
    $ctx = Get-Ctx
    if ($ctx -and $ctx.Pres) {
      $slides = $ctx.Pres.Slides
      for ($i = 1; $i -le $slides.Count; $i++) {
        $s = $slides.Item($i)
        $list.Add([ordered]@{ n = $i; title = (Get-SlideTitle $s); hidden = (Test-Hidden $s) })
      }
      $key = Get-PresKey $ctx.Pres
    }
  }
  return [ordered]@{ ok = $true; key = $key; slides = @($list.ToArray()) }
}

# ---------------------------------------------------------------------------
# Demo mode: a pretend presentation, so the remote can be tried without PowerPoint
# ---------------------------------------------------------------------------
$DemoSlides = @(
  @{ t = 'Welcome!'; s = 'This is a demo deck - no PowerPoint needed'; c1 = '#1e3a8a'; c2 = '#2563eb'
     n = "Welcome everyone and thank them for coming.`nIntroduce yourself in one sentence.`nTell them what they'll get out of the next 15 minutes." },
  @{ t = 'Who we are'; s = 'A quick introduction'; c1 = '#064e3b'; c2 = '#059669'
     n = "Keep this short: who we are, how long we've been doing this, who we serve." },
  @{ t = 'The problem'; s = 'What our customers struggle with'; c1 = '#7c2d12'; c2 = '#ea580c'
     n = "Ask the room: 'Has this ever happened to you?'`nPause for answers before moving on." },
  @{ t = 'Our solution'; s = 'How we fix it'; c1 = '#4c1d95'; c2 = '#7c3aed'
     n = "Walk through the three steps:`n1. We come out and look`n2. We give you a clear price`n3. We do the work`nUse the laser pointer on each step." },
  @{ t = 'Before and after'; s = 'Real results'; c1 = '#0f172a'; c2 = '#475569'
     n = "Let the pictures do the talking - stay quiet for a few seconds here." },
  @{ t = 'Pricing'; s = 'Simple and clear'; c1 = '#713f12'; c2 = '#ca8a04'
     n = "Mention the seasonal discount.`nDon't read the table - point at the middle column." },
  @{ t = 'What customers say'; s = 'Reviews and ratings'; c1 = '#134e4a'; c2 = '#0d9488'
     n = "Read one short review out loud." },
  @{ t = 'Questions?'; s = 'Thank you!'; c1 = '#1e3a8a'; c2 = '#9333ea'
     n = "Thank everyone.`nRepeat each question before answering so everyone hears it." }
)
$script:DemoIndex  = 1
$script:DemoClick  = 0
$DemoClicks = @{ 4 = 3 }   # slide 4 has three click animations
$script:DemoShow   = $false
$script:DemoScreen = 'normal'

function Get-DemoState {
  $st = New-BaseState
  if ($script:Mode -eq 'keys') { return $st }
  $count = $DemoSlides.Count
  $st.ppt = $true; $st.hasPres = $true
  $st.name = 'Demo presentation.pptx'
  $st.count = $count
  $st.key = 'demo-' + $script:Gen
  $st.inShow = $script:DemoShow
  $st.index = $script:DemoIndex
  if ($script:DemoShow) {
    $st.screen = $script:DemoScreen
    $st.click = $script:DemoClick
    if ($DemoClicks.ContainsKey($st.index)) { $st.clicks = $DemoClicks[$st.index] }
  }
  $d = $DemoSlides[$st.index - 1]
  $st.title = $d.t
  $st.notes = $d.n
  if ($st.index -lt $count) { $st.next = $st.index + 1; $st.nextTitle = $DemoSlides[$st.index].t }
  return $st
}

function Invoke-DemoCmd([string]$c, $q) {
  $count = $DemoSlides.Count
  $paused = ($script:DemoShow -and ($script:DemoScreen -eq 'black' -or $script:DemoScreen -eq 'white'))
  $clicks = 0
  if ($DemoClicks.ContainsKey($script:DemoIndex)) { $clicks = $DemoClicks[$script:DemoIndex] }
  switch ($c) {
    'next' {
      if ($paused) { $script:DemoScreen = 'normal' }
      elseif ($script:DemoShow -and $script:DemoScreen -eq 'done') { $script:DemoShow = $false; $script:DemoScreen = 'normal' }
      elseif ($script:DemoShow -and $script:DemoClick -lt $clicks) { $script:DemoClick++ }
      elseif ($script:DemoIndex -lt $count) { $script:DemoIndex++; $script:DemoClick = 0 }
      elseif ($script:DemoShow) { $script:DemoScreen = 'done' }
    }
    'prev' {
      if ($paused) { $script:DemoScreen = 'normal' }
      elseif ($script:DemoShow -and $script:DemoScreen -eq 'done') { $script:DemoScreen = 'normal' }
      elseif ($script:DemoShow -and $script:DemoClick -gt 0) { $script:DemoClick-- }
      elseif ($script:DemoIndex -gt 1) {
        $script:DemoIndex--
        $script:DemoClick = 0
        if ($script:DemoShow -and $DemoClicks.ContainsKey($script:DemoIndex)) { $script:DemoClick = $DemoClicks[$script:DemoIndex] }
      }
    }
    'first' { $script:DemoIndex = 1; $script:DemoClick = 0; $script:DemoScreen = 'normal' }
    'last'  { $script:DemoIndex = $count; $script:DemoClick = 0; $script:DemoScreen = 'normal' }
    'goto'  { $n = [int]$q['n']; if ($n -ge 1 -and $n -le $count) { $script:DemoIndex = $n; $script:DemoClick = 0; $script:DemoScreen = 'normal' } }
    'start' { $script:DemoShow = $true; $script:DemoIndex = 1; $script:DemoClick = 0; $script:DemoScreen = 'normal' }
    'startHere' { $script:DemoShow = $true; $script:DemoClick = 0; $script:DemoScreen = 'normal' }
    'end'   { $script:DemoShow = $false; $script:DemoClick = 0; $script:DemoScreen = 'normal' }
    'black' { if (-not $script:DemoShow) { return 'Start the slideshow first.' }; if ($script:DemoScreen -eq 'black') { $script:DemoScreen = 'normal' } else { $script:DemoScreen = 'black' } }
    'white' { if (-not $script:DemoShow) { return 'Start the slideshow first.' }; if ($script:DemoScreen -eq 'white') { $script:DemoScreen = 'normal' } else { $script:DemoScreen = 'white' } }
    'erase' { }
    default { return 'Unknown button.' }
  }
  return $null
}

function Get-DemoSvg([int]$n, [int]$click = 0) {
  $d = $DemoSlides[$n - 1]
  $title = [Security.SecurityElement]::Escape($d.t)
  $sub = [Security.SecurityElement]::Escape($d.s)
  $extra = ''
  if ($DemoClicks.ContainsKey($n)) {
    # three steps that turn from blue to red, one per click (like an emphasis animation)
    $labels = @('Look', 'Price', 'Work')
    for ($i = 0; $i -lt 3; $i++) {
      $fill = '#3b82f6'
      if ($i -lt $click) { $fill = '#ef4444' }
      $x = 120 + $i * 330
      $extra += "<rect x=`"$x`" y=`"600`" width=`"290`" height=`"140`" rx=`"22`" fill=`"$fill`"/>"
      $extra += "<text x=`"$($x + 145)`" y=`"688`" text-anchor=`"middle`" font-family=`"Segoe UI, Helvetica, Arial, sans-serif`" font-size=`"52`" font-weight=`"700`" fill=`"#ffffff`">$($i + 1). $($labels[$i])</text>"
    }
  }
  return @"
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1600 900" width="1600" height="900">
<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="$($d.c1)"/><stop offset="1" stop-color="$($d.c2)"/></linearGradient></defs>
<rect width="1600" height="900" fill="url(#g)"/>
<circle cx="1380" cy="170" r="260" fill="#ffffff" opacity="0.07"/>
<circle cx="1500" cy="760" r="180" fill="#ffffff" opacity="0.05"/>
<rect x="120" y="300" width="120" height="10" rx="5" fill="#ffffff" opacity="0.8"/>
<text x="120" y="440" font-family="Segoe UI, Helvetica, Arial, sans-serif" font-size="112" font-weight="700" fill="#ffffff">$title</text>
<text x="120" y="530" font-family="Segoe UI, Helvetica, Arial, sans-serif" font-size="50" fill="#ffffff" opacity="0.85">$sub</text>
<text x="1480" y="840" text-anchor="end" font-family="Segoe UI, Helvetica, Arial, sans-serif" font-size="40" fill="#ffffff" opacity="0.6">$n / $($DemoSlides.Count)</text>
$extra
</svg>
"@
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
function Get-State {
  if ($Demo) { return Get-DemoState }
  return Get-PptState
}

function Invoke-Cmd([string]$c, $q) {
  if ($c -eq 'refresh') {
    $script:Gen++
    $script:NotesCache = @{}
    try { if (Test-Path -LiteralPath $CacheRoot) { Remove-Item -LiteralPath $CacheRoot -Recurse -Force } } catch {}
    return $null
  }
  if ($Demo) { return Invoke-DemoCmd $c $q }
  if ($script:Mode -eq 'keys') { return Invoke-KeyCmd $c }
  return Invoke-PptCmd $c $q
}

function Get-LanIPs {
  $ips = New-Object System.Collections.Generic.List[string]
  # The address used for the default route (normally the Wi-Fi adapter). No packet is sent.
  try {
    $s = New-Object System.Net.Sockets.Socket([Net.Sockets.AddressFamily]::InterNetwork, [Net.Sockets.SocketType]::Dgram, [Net.Sockets.ProtocolType]::Udp)
    $s.Connect('8.8.8.8', 53)
    $ip = $s.LocalEndPoint.Address.ToString()
    $s.Close()
    if ($ip -and $ip -ne '0.0.0.0') { $ips.Add($ip) }
  } catch {}
  try {
    foreach ($ni in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
      if ($ni.OperationalStatus -ne [Net.NetworkInformation.OperationalStatus]::Up) { continue }
      if ($ni.NetworkInterfaceType -eq [Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }
      foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {
        if ($ua.Address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { continue }
        $a = $ua.Address.ToString()
        if ($a.StartsWith('127.') -or $a.StartsWith('169.254.') -or $ips.Contains($a)) { continue }
        $ips.Add($a)
      }
    }
  } catch {}
  return ,$ips.ToArray()
}

function Get-PublicNetworkName {
  if (-not $OnWindows) { return '' }
  try {
    $pub = @(Get-NetConnectionProfile -ErrorAction Stop | Where-Object { $_.NetworkCategory -eq 'Public' })
    if ($pub.Count -gt 0) { return [string]$pub[0].Name }
  } catch {}
  return ''
}
$script:PublicNet = Get-PublicNetworkName
$script:PublicNetChecked = [DateTime]::UtcNow

function Get-ConnectInfo {
  if (([DateTime]::UtcNow - $script:PublicNetChecked).TotalSeconds -gt 15) {
    $script:PublicNet = Get-PublicNetworkName
    $script:PublicNetChecked = [DateTime]::UtcNow
  }
  $ips = Get-LanIPs
  $urls = @()
  foreach ($ip in $ips) { $urls += "http://${ip}:$Port/?k=$Code" }
  $phones = @()
  foreach ($k in @($script:Phones.Keys)) {
    $ph = $script:Phones[$k]
    if (([DateTime]::UtcNow - $ph.Seen).TotalSeconds -lt 12) { $phones += [ordered]@{ ip = $k; device = $ph.Device } }
  }
  $st = Get-State
  return [ordered]@{
    ok = $true; code = $Code; port = $Port; ips = @($ips); urls = @($urls); phones = @($phones)
    demo = [bool]$Demo; mode = $script:Mode; ppt = $st.ppt; hasPres = $st.hasPres; protected = $st.protected
    name = $st.name; inShow = $st.inShow; native = $NativeOK; windows = $OnWindows; publicNet = $script:PublicNet
  }
}

# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------
$Mime = @{
  '.html' = 'text/html; charset=utf-8'; '.js' = 'application/javascript; charset=utf-8'
  '.css' = 'text/css; charset=utf-8'; '.png' = 'image/png'; '.svg' = 'image/svg+xml'
  '.json' = 'application/manifest+json; charset=utf-8'; '.webmanifest' = 'application/manifest+json; charset=utf-8'
}

function New-Json($obj, [int]$code = 200) {
  $s = ConvertTo-Json -InputObject $obj -Depth 6 -Compress
  return @{ Code = $code; Type = 'application/json; charset=utf-8'; Body = [Text.Encoding]::UTF8.GetBytes($s) }
}

function New-Text([int]$code, [string]$text) {
  return @{ Code = $code; Type = 'text/plain; charset=utf-8'; Body = [Text.Encoding]::UTF8.GetBytes($text) }
}

function Get-Static([string]$name) {
  $f = Join-Path $WebRoot $name
  if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return New-Text 404 'Not found' }
  $type = $Mime[[IO.Path]::GetExtension($f).ToLower()]
  if (-not $type) { $type = 'application/octet-stream' }
  return @{ Code = 200; Type = $type; Body = [IO.File]::ReadAllBytes($f) }
}

function Test-Auth($req, [string]$ip) {
  $k = $req.Headers['x-key']
  if (-not $k) { $k = $req.Query['k'] }
  $f = $script:Fails[$ip]
  if ($f -and $f.Until -gt [DateTime]::UtcNow) { return 'locked' }
  if ($k -eq $Code) {
    $script:Fails.Remove($ip)
    if (-not $script:Phones.ContainsKey($ip)) { Write-Log ("Phone connected: {0} ({1})" -f (Get-DeviceName $req.Headers['user-agent']), $ip) }
    $script:Phones[$ip] = @{ Seen = [DateTime]::UtcNow; Device = (Get-DeviceName $req.Headers['user-agent']) }
    return 'ok'
  }
  if (-not $f) { $f = @{ Count = 0; Until = [DateTime]::MinValue }; $script:Fails[$ip] = $f }
  $f.Count++
  if ($f.Count -ge 10) { $f.Until = [DateTime]::UtcNow.AddSeconds(60); $f.Count = 0; Write-Log "Too many wrong codes from $ip - blocked for 60 seconds" }
  return 'bad'
}

function Read-HttpRequest([IO.MemoryStream]$ms) {
  $bytes = $ms.ToArray()
  $text = [Text.Encoding]::ASCII.GetString($bytes)
  $end = $text.IndexOf("`r`n`r`n")
  if ($end -lt 0) {
    if ($bytes.Length -gt 32768) { throw 'Request too large' }
    return $null
  }
  $lines = $text.Substring(0, $end) -split "`r`n"
  $first = $lines[0] -split ' '
  if ($first.Count -lt 2) { throw 'Bad request' }
  $headers = @{}
  for ($i = 1; $i -lt $lines.Count; $i++) {
    $c = $lines[$i].IndexOf(':')
    if ($c -gt 0) { $headers[$lines[$i].Substring(0, $c).Trim().ToLower()] = $lines[$i].Substring($c + 1).Trim() }
  }
  $len = 0
  if ($headers.ContainsKey('content-length')) { $len = [int]$headers['content-length'] }
  if ($len -gt 262144) { throw 'Request too large' }
  $bodyStart = $end + 4
  if ($bytes.Length -lt $bodyStart + $len) { return $null }   # body still arriving
  $body = ''
  if ($len -gt 0) { $body = [Text.Encoding]::UTF8.GetString($bytes, $bodyStart, $len) }
  $target = $first[1]
  $path = $target
  $query = @{}
  $qi = $target.IndexOf('?')
  if ($qi -ge 0) {
    $path = $target.Substring(0, $qi)
    foreach ($kv in $target.Substring($qi + 1).Split('&')) {
      if (-not $kv) { continue }
      $p = $kv -split '=', 2
      $v = ''
      if ($p.Count -gt 1) { $v = [Uri]::UnescapeDataString($p[1].Replace('+', ' ')) }
      $query[[Uri]::UnescapeDataString($p[0])] = $v
    }
  }
  return @{ Method = $first[0].ToUpper(); Path = $path; Query = $query; Headers = $headers; Body = $body }
}

function Invoke-Route($req, [string]$ip, [bool]$isLocal) {
  $p = $req.Path
  $m = $req.Method

  if ($m -eq 'GET') {
    if ($p -eq '/' -or $p -eq '/index.html') { return Get-Static 'index.html' }
    if ($p -eq '/connect') {
      if (-not $isLocal) { return New-Text 403 'This page only opens on the computer running Slide Remote.' }
      return Get-Static 'connect.html'
    }
    if ($p -match '^/([A-Za-z0-9_-]+\.(js|css|png|svg|json|webmanifest))$') { return Get-Static $Matches[1] }
  }

  # Pairing page on the PC itself
  if ($p -eq '/api/connect-info') {
    if (-not $isLocal) { return New-Text 403 'Forbidden' }
    return New-Json (Get-ConnectInfo)
  }
  if ($p -eq '/api/new-code' -and $m -eq 'POST') {
    if (-not $isLocal) { return New-Text 403 'Forbidden' }
    $script:Code = New-PairCode
    [IO.File]::WriteAllText($CodeFile, $script:Code)
    $script:Phones = @{}
    Write-Log "New pairing code: $($script:Code)"
    return New-Json (Get-ConnectInfo)
  }

  if (-not $p.StartsWith('/api/')) { return New-Text 404 'Not found' }

  $auth = Test-Auth $req $ip
  if ($auth -eq 'locked') { return New-Json ([ordered]@{ ok = $false; error = 'Too many wrong codes. Wait a minute, then try again.' }) 429 }
  if ($auth -ne 'ok') { return New-Json ([ordered]@{ ok = $false; error = 'wrong-code' }) 401 }

  switch ($p) {
    '/api/state'  { return New-Json (Get-State) }
    '/api/slides' { return New-Json (Get-SlideList) }
    '/api/img' {
      $n = [int]$req.Query['n']
      $w = [int]$req.Query['w']
      if ($w -lt 120) { $w = 120 }
      if ($w -gt 1920) { $w = 1920 }
      if ($Demo) {
        if ($n -lt 1 -or $n -gt $DemoSlides.Count) { return New-Text 404 'No such slide' }
        return @{ Code = 200; Type = 'image/svg+xml'; Body = [Text.Encoding]::UTF8.GetBytes((Get-DemoSvg $n)) }
      }
      if ($script:Mode -eq 'keys') { return New-Text 404 'No slides in clicker-key mode' }
      $ctx = Get-Ctx
      if ($null -eq $ctx -or $null -eq $ctx.Pres) { return New-Text 404 'No presentation open' }
      if ($n -lt 1 -or $n -gt $ctx.Pres.Slides.Count) { return New-Text 404 'No such slide' }
      $file = Export-SlideImage $ctx.Pres $n $w
      return @{ Code = 200; Type = 'image/png'; Body = [IO.File]::ReadAllBytes($file) }
    }
    '/api/live' {
      $w = [int]$req.Query['w']
      if ($w -lt 320) { $w = 320 }
      if ($w -gt 1600) { $w = 1600 }
      if ($Demo) {
        if (-not $script:DemoShow -or $script:DemoScreen -ne 'normal') { return New-Text 404 'Not presenting' }
        return @{ Code = 200; Type = 'image/svg+xml'; Body = [Text.Encoding]::UTF8.GetBytes((Get-DemoSvg $script:DemoIndex $script:DemoClick)) }
      }
      if (-not $CaptureOK -or $script:Mode -eq 'keys') { return New-Text 404 'Live view is not available' }
      $ctx = Get-Ctx
      if ($null -eq $ctx -or -not $ctx.InShow -or $ctx.State -ne 1) { return New-Text 404 'Not presenting' }
      $rect = Get-SlideScreenRect $ctx
      if ($null -eq $rect) { return New-Text 404 'Slideshow window not found' }
      $jpg = [SlideRemoteCapture]::CaptureSlide([int64]$script:ShowHwnd, [int]$rect[0], [int]$rect[1], [int]$rect[2], [int]$rect[3], $w, 72)
      if ($null -eq $jpg) { return New-Text 404 'Could not take the picture' }
      return @{ Code = 200; Type = 'image/jpeg'; Body = $jpg }
    }
    '/api/cmd' {
      $c = [string]$req.Query['c']
      $err = Invoke-Cmd $c $req.Query
      $st = Get-State
      $st.error = $err
      $label = $c
      if ($c -eq 'goto') { $label = "go to slide $($req.Query['n'])" }
      if ($err) { Write-Log "$label - $err" }
      elseif ($st.hasPres -and $st.index -gt 0) { Write-Log ("{0,-12} -> slide {1} of {2}" -f $label, $st.index, $st.count) }
      else { Write-Log $label }
      return New-Json $st
    }
    '/api/pointer' { $err = Invoke-Pointer $req.Query $req.Body; return New-Json ([ordered]@{ ok = ($null -eq $err); error = $err }) }
    '/api/mouse'   { $err = Invoke-Mouse $req.Query; return New-Json ([ordered]@{ ok = ($null -eq $err); error = $err }) }
    '/api/click'   { $err = Invoke-Click $req.Query; return New-Json ([ordered]@{ ok = ($null -eq $err); error = $err }) }
    '/api/mode' {
      $newMode = [string]$req.Query['m']
      if ($newMode -in @('auto', 'keys')) { $script:Mode = $newMode; Write-Log "Control mode: $newMode" }
      return New-Json (Get-State)
    }
  }
  return New-Text 404 'Not found'
}

$Reasons = @{ 200 = 'OK'; 400 = 'Bad Request'; 401 = 'Unauthorized'; 403 = 'Forbidden'; 404 = 'Not Found'; 429 = 'Too Many Requests'; 500 = 'Internal Server Error' }

function Send-Http($tc, $req) {
  $ep = $tc.Client.RemoteEndPoint
  $ip = $ep.Address.ToString()
  $isLocal = [Net.IPAddress]::IsLoopback($ep.Address)
  $resp = $null
  try {
    $resp = Invoke-Route $req $ip $isLocal
  } catch {
    $msg = $_.Exception.Message
    Write-Log "Error on $($req.Path): $msg"
    $resp = New-Json ([ordered]@{ ok = $false; error = "The computer reported a problem: $msg" }) 500
  } finally {
    if (-not $Demo -and $req.Path.StartsWith('/api/')) {
      # Let go of PowerPoint objects right away, so PowerPoint can close normally
      $global:Error.Clear()
      [GC]::Collect()
      [GC]::WaitForPendingFinalizers()
    }
  }
  $body = [byte[]]$resp.Body
  if ($null -eq $body) { $body = New-Object byte[] 0 }
  $reason = $Reasons[[int]$resp.Code]
  if (-not $reason) { $reason = 'OK' }
  $head = "HTTP/1.1 $($resp.Code) $reason`r`nContent-Type: $($resp.Type)`r`nContent-Length: $($body.Length)`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nConnection: close`r`n`r`n"
  $hb = [Text.Encoding]::ASCII.GetBytes($head)
  $stream = $tc.GetStream()
  $stream.Write($hb, 0, $hb.Length)
  if ($body.Length -gt 0 -and $req.Method -ne 'HEAD') { $stream.Write($body, 0, $body.Length) }
  $stream.Flush()
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------
$listener = $null
for ($p = $Port; $p -lt $Port + 20; $p++) {
  try {
    $l = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Any, $p)
    $l.Start()
    $listener = $l
    $Port = $p
    break
  } catch {}
}
if ($null -eq $listener) {
  Write-Host "Could not start: ports $Port to $($Port + 19) are all in use." -ForegroundColor Red
  exit 1
}

$ips = Get-LanIPs
$mainUrl = "http://127.0.0.1:$Port/?k=$Code"
if ($ips.Count -gt 0) { $mainUrl = "http://$($ips[0]):$Port/?k=$Code" }

Write-Host ''
Write-Host '  ==========================================================' -ForegroundColor Cyan
if ($Demo) {
  Write-Host '   Slide Remote is running  (DEMO - no PowerPoint needed)' -ForegroundColor Cyan
} else {
  Write-Host '   Slide Remote is running' -ForegroundColor Cyan
}
Write-Host '  ==========================================================' -ForegroundColor Cyan
Write-Host ''
Write-Host '   On your phone (same Wi-Fi as this computer), open:'
Write-Host "      $mainUrl" -ForegroundColor Green
Write-Host ''
Write-Host "   Pairing code:  $Code" -ForegroundColor Yellow
if ($ips.Count -gt 1) {
  Write-Host ''
  Write-Host '   Other addresses for this computer, if that one does not work:'
  for ($i = 1; $i -lt $ips.Count; $i++) { Write-Host "      http://$($ips[$i]):$Port" }
}
Write-Host ''
Write-Host '   A page with a QR code to scan is opening in your browser.'
Write-Host "   If Windows asks about the firewall, click 'Allow'."
Write-Host "   Phone says 'site can't be reached'? Run 'Allow phones to connect (run once).bat'."
if ($script:PublicNet) {
  Write-Host ''
  Write-Host "   NOTE: Windows has the network '$($script:PublicNet)' set to Public." -ForegroundColor Yellow
  Write-Host "   Phones are often blocked on Public networks. In the firewall question, tick" -ForegroundColor Yellow
  Write-Host "   BOTH boxes, or set this Wi-Fi to Private in Settings > Network & internet." -ForegroundColor Yellow
}
Write-Host '   Keep this window open while you present (minimizing is fine).'
Write-Host '   To stop, close this window.'
Write-Host ''

if ($OnWindows -and -not $NoBrowser) {
  try { Start-Process "http://127.0.0.1:$Port/connect" } catch {}
}

$conns = New-Object System.Collections.Generic.List[object]
$recv = New-Object byte[] 65536
try {
  while ($true) {
    $busy = $false
    while ($listener.Pending()) {
      $tc = $listener.AcceptTcpClient()
      $tc.NoDelay = $true
      $tc.SendTimeout = 5000
      $conns.Add(@{ C = $tc; B = (New-Object IO.MemoryStream); T = [DateTime]::UtcNow })
      $busy = $true
    }
    # One request at a time, from whichever connection has a complete request.
    # (Single thread keeps every PowerPoint call on the same thread.)
    for ($i = $conns.Count - 1; $i -ge 0; $i--) {
      $cn = $conns[$i]
      $sock = $cn.C.Client
      $done = $false
      try {
        if ($sock.Available -gt 0) {
          $n = $sock.Receive($recv)
          $cn.B.Write($recv, 0, $n)
          $busy = $true
          $req = Read-HttpRequest $cn.B
          if ($null -ne $req) { Send-Http $cn.C $req; $done = $true }
        } elseif ($sock.Poll(0, [Net.Sockets.SelectMode]::SelectRead) -and $sock.Available -eq 0) {
          # readable with nothing to read = the phone closed the connection
          # (data that arrived just now is read on the next pass)
          $done = $true
        } elseif (([DateTime]::UtcNow - $cn.T).TotalSeconds -gt 20) {
          $done = $true   # idle too long
        }
      } catch {
        $done = $true
      }
      if ($done) {
        try { $cn.C.Close() } catch {}
        $conns.RemoveAt($i)
      }
    }
    if (-not $busy) { Start-Sleep -Milliseconds 5 }
  }
} finally {
  foreach ($cn in $conns) { try { $cn.C.Close() } catch {} }
  $listener.Stop()
  Write-Host 'Slide Remote stopped.'
}
