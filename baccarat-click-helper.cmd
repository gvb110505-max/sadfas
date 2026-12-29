@chcp 65001 >nul & title Baccarat Click Helper & set "HELPER_SELF=%~f0" & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$t=[IO.File]::ReadAllText($env:HELPER_SELF,[Text.Encoding]::UTF8); & ([ScriptBlock]::Create($t.Substring($t.IndexOf('#PS'+'-BEGIN'))))" & pause & exit /b
#PS-BEGIN
# Baccarat click helper for Windows. Double-click to run; close the window to end it.
# It moves the mouse and clicks only when the paired web page asks, only on this PC.
# Nothing is installed or sent anywhere. The first line only starts the PowerShell below;
# it must stay first and in one piece, or cmd.exe trips over the Korean text further down.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

# Only these pages may talk to the helper. Add your own address here if you move the site.
$AllowedOrigins = '^(https://gvb110505-max\.github\.io|http://(localhost|127\.0\.0\.1)(:\d+)?)$'
$Port = 8788
$MaxSteps = 40
$MaxClicksPerMinute = 80

Add-Type -Namespace ClickHelper -Name Native -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] public struct Point { public int X; public int Y; }
[DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
[DllImport("user32.dll")] public static extern bool GetCursorPos(out Point point);
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
[DllImport("user32.dll")] public static extern short GetAsyncKeyState(int key);
[DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, UIntPtr extra);
[DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr window);
[DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr window, IntPtr dc);
[DllImport("gdi32.dll")] public static extern uint GetPixel(IntPtr dc, int x, int y);
'@
$Api = [ClickHelper.Native]
# Real pixels on every monitor, whatever its scaling (per-monitor v2).
[void]$Api::SetThreadDpiAwarenessContext([IntPtr](-4))

$random = [Security.Cryptography.RandomNumberGenerator]::Create()
$bytes = New-Object byte[] 4
$random.GetBytes($bytes)
$Code = '{0:D6}' -f ([BitConverter]::ToUInt32($bytes, 0) % 1000000)

$script:stopped = $false
$script:wrong = 0
$script:clickTimes = New-Object 'Collections.Generic.Queue[datetime]'

function Get-Screen {
  @{ x = $Api::GetSystemMetrics(76); y = $Api::GetSystemMetrics(77); w = $Api::GetSystemMetrics(78); h = $Api::GetSystemMetrics(79)
     mainW = $Api::GetSystemMetrics(0); mainH = $Api::GetSystemMetrics(1) }
}

function Get-Cursor {
  $p = New-Object ClickHelper.Native+Point
  [void]$Api::GetCursorPos([ref]$p)
  $p
}

function Get-Color([int]$x, [int]$y) {
  $dc = $Api::GetDC([IntPtr]::Zero)
  try { $c = $Api::GetPixel($dc, $x, $y) } finally { [void]$Api::ReleaseDC([IntPtr]::Zero, $dc) }
  , @([int]($c -band 0xFF), [int](($c -shr 8) -band 0xFF), [int](($c -shr 16) -band 0xFF))
}

function Test-Escape {
  if ($Api::GetAsyncKeyState(0x1B) -ne 0) {
    if (-not $script:stopped) { Write-Host '  Esc 를 눌러 멈췄습니다.' -ForegroundColor Yellow }
    $script:stopped = $true
  }
  $script:stopped
}

function Test-OnScreen([int]$x, [int]$y) {
  $s = Get-Screen
  $x -ge $s.x -and $y -ge $s.y -and $x -lt ($s.x + $s.w) -and $y -lt ($s.y + $s.h)
}

# Clicks each step in turn. Any sign that a person wants the mouse back ends it at once.
function Invoke-Steps($steps, [int]$gap, [bool]$moveOnly) {
  $clicks = 0
  $last = $null
  foreach ($step in $steps) {
    $x = [int]$step.x; $y = [int]$step.y
    if (Test-Escape) { return @{ done = $false; reason = 'esc'; clicks = $clicks } }
    if ($last) {
      $now = Get-Cursor
      if ([Math]::Abs($now.X - $last.x) -gt 12 -or [Math]::Abs($now.Y - $last.y) -gt 12) {
        return @{ done = $false; reason = 'moved'; clicks = $clicks }
      }
    }
    if (-not $moveOnly) {
      $minuteAgo = (Get-Date).AddMinutes(-1)
      while ($script:clickTimes.Count -and $script:clickTimes.Peek() -lt $minuteAgo) { [void]$script:clickTimes.Dequeue() }
      if ($script:clickTimes.Count -ge $MaxClicksPerMinute) { return @{ done = $false; reason = 'rate'; clicks = $clicks } }
    }
    [void]$Api::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 60
    if (-not $moveOnly) {
      $Api::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
      Start-Sleep -Milliseconds 40
      $Api::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
      $script:clickTimes.Enqueue((Get-Date))
      $clicks++
    }
    $last = @{ x = $x; y = $y }
    $until = (Get-Date).AddMilliseconds($gap)
    while ((Get-Date) -lt $until) {
      if (Test-Escape) { return @{ done = $false; reason = 'esc'; clicks = $clicks } }
      Start-Sleep -Milliseconds 20
    }
  }
  @{ done = $true; clicks = $clicks }
}

function Send-Json($context, [int]$status, $body) {
  $response = $context.Response
  $response.StatusCode = $status
  $response.ContentType = 'application/json; charset=utf-8'
  $data = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $body -Compress -Depth 4))
  $response.ContentLength64 = $data.Length
  $response.OutputStream.Write($data, 0, $data.Length)
  $response.Close()
}

function Invoke-Request($context) {
  $request = $context.Request
  $response = $context.Response
  $origin = $request.Headers['Origin']
  if (-not $origin -or $origin -notmatch $AllowedOrigins) { return Send-Json $context 403 @{ error = 'origin' } }
  $response.AddHeader('Access-Control-Allow-Origin', $origin)
  $response.AddHeader('Vary', 'Origin')
  $response.AddHeader('Cache-Control', 'no-store')
  if ($request.HttpMethod -eq 'OPTIONS') {
    $response.AddHeader('Access-Control-Allow-Methods', 'GET, POST')
    $response.AddHeader('Access-Control-Allow-Headers', 'content-type, x-helper-code')
    $response.AddHeader('Access-Control-Allow-Private-Network', 'true')
    $response.StatusCode = 204
    return $response.Close()
  }
  if ($request.Headers['X-Helper-Code'] -cne $Code) {
    $script:wrong++
    Send-Json $context 403 @{ error = 'code' }
    if ($script:wrong -ge 10) {
      Write-Host '  번호가 10번 틀려서 도우미를 끕니다. 다시 실행해 주세요.' -ForegroundColor Red
      $script:quit = $true
    }
    return
  }
  $script:wrong = 0
  [void](Test-Escape)

  switch ("$($request.HttpMethod) $($request.Url.AbsolutePath)") {
    'GET /status' { return Send-Json $context 200 @{ stopped = $script:stopped; screen = Get-Screen } }
    'GET /cursor' {
      $p = Get-Cursor
      return Send-Json $context 200 @{ x = $p.X; y = $p.Y; rgb = Get-Color $p.X $p.Y }
    }
    'GET /pixel' {
      $x = 0; $y = 0
      $valid = [int]::TryParse($request.QueryString['x'], [ref]$x) -and [int]::TryParse($request.QueryString['y'], [ref]$y)
      if (-not $valid -or -not (Test-OnScreen $x $y)) { return Send-Json $context 400 @{ error = 'point' } }
      return Send-Json $context 200 @{ stopped = $script:stopped; rgb = Get-Color $x $y }
    }
    'POST /resume' {
      [void]$Api::GetAsyncKeyState(0x1B)
      $script:stopped = $false
      return Send-Json $context 200 @{ stopped = $false }
    }
    'POST /run' {
      if ($request.ContentLength64 -lt 2 -or $request.ContentLength64 -gt 20000) { return Send-Json $context 400 @{ error = 'body' } }
      $reader = New-Object IO.StreamReader($request.InputStream, [Text.Encoding]::UTF8)
      $body = ConvertFrom-Json $reader.ReadToEnd()
      $steps = @($body.steps)
      if ($steps.Count -lt 1 -or $steps.Count -gt $MaxSteps) { return Send-Json $context 400 @{ error = 'steps' } }
      foreach ($step in $steps) {
        if ($null -eq $step.x -or $null -eq $step.y -or -not (Test-OnScreen $step.x $step.y)) { return Send-Json $context 400 @{ error = 'point' } }
      }
      $gap = [Math]::Max(100, [Math]::Min(3000, [int]$body.gap))
      $moveOnly = $body.move -ne $false   # Clicks only when the page says so outright.
      $result = Invoke-Steps $steps $gap $moveOnly
      $what = if ($moveOnly) { '이동만' } else { "클릭 $($result.clicks)번" }
      $end = if ($result.done) { '' } else { ' - 중단' }
      Write-Host ("  {0:HH:mm:ss}  {1}{2}" -f (Get-Date), $what, $end)
      return Send-Json $context 200 $result
    }
  }
  Send-Json $context 404 @{ error = 'path' }
}

$listener = New-Object Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
try { $listener.Start() } catch {
  Write-Host "  도우미가 이미 켜져 있거나 $Port 포트를 다른 프로그램이 쓰고 있습니다." -ForegroundColor Red
  return
}

Write-Host ''
Write-Host '  바카라 클릭 도우미' -ForegroundColor Cyan
Write-Host ''
Write-Host '  웹 페이지에 입력할 번호:  ' -NoNewline
Write-Host $Code -ForegroundColor Green
Write-Host ''
Write-Host '  멈추기: Esc 키를 누르거나, 마우스를 직접 움직이거나, 이 창을 닫으세요.'
Write-Host '  이 창이 열려 있는 동안에만 작동합니다.'
Write-Host ''

[void]$Api::GetAsyncKeyState(0x1B)
$script:quit = $false
try {
  while (-not $script:quit) {
    $next = $listener.GetContextAsync()
    while (-not $next.Wait(40)) { [void](Test-Escape) }
    try { Invoke-Request $next.Result } catch {
      try { Send-Json $next.Result 500 @{ error = 'failed' } } catch { $next.Result.Response.Abort() }
    }
  }
} finally { $listener.Stop() }
