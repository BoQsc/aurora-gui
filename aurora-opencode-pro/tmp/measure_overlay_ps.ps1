$ErrorActionPreference = 'Continue'
$p = Get-Process aurora-opencode-pro -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
if (-not $p) { Write-Output 'app not running'; exit 0 }
$target = $p.Id
$sig = @'
[DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder sb, int max);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
[DllImport("user32.dll")] public static extern bool GetUpdateRect(IntPtr h, out RECT r, bool erase);
[DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lp);
public delegate bool EnumProc(IntPtr h, IntPtr lp);
public struct RECT { public int L, T, R, B; }
'@
Add-Type -MemberDefinition $sig -Name W6 -Namespace P
$script:overHwnd = [IntPtr]::Zero
$script:overTid = 0
$callback = [P.W6+EnumProc]{
    param($h, $l)
    $pid2 = 0
    $tid = [P.W6]::GetWindowThreadProcessId($h, [ref]$pid2)
    if ($pid2 -eq $target) {
        $sb = New-Object System.Text.StringBuilder 256
        [void][P.W6]::GetClassName($h, $sb, 256)
        if ($sb.ToString() -eq 'AuroraComputerUseCursor') {
            $script:overHwnd = $h
            $script:overTid = $tid
        }
    }
    return $true
}
[void][P.W6]::EnumWindows($callback, [IntPtr]::Zero)
if ($script:overHwnd -eq [IntPtr]::Zero) { Write-Output 'overlay window not found'; exit 1 }
$rect = New-Object P.W6+RECT
$dirty = [P.W6]::GetUpdateRect($script:overHwnd, [ref]$rect, $false)
$vis = [P.W6]::IsWindowVisible($script:overHwnd)
Write-Output ("overlay hwnd=" + $script:overHwnd + " tid=" + $script:overTid + " visible=" + $vis + " dirty=" + $dirty + " rect=(" + $rect.L + "," + $rect.T + "," + $rect.R + "," + $rect.B + ")")

$p.Refresh()
$t = $p.Threads | Where-Object { $_.Id -eq $script:overTid }
$before = if ($t) { $t.TotalProcessorTime.TotalMilliseconds } else { $null }
$p0 = $p.TotalProcessorTime.TotalMilliseconds
$sec = 4
Start-Sleep -Seconds $sec
$p.Refresh()
$t2 = $p.Threads | Where-Object { $_.Id -eq $script:overTid }
$after = if ($t2) { $t2.TotalProcessorTime.TotalMilliseconds } else { $null }
$p1 = $p.TotalProcessorTime.TotalMilliseconds
Write-Output ("overlay thread cpu delta over ${sec}s: " + [math]::Round(($after - $before), 1) + " ms = " + [math]::Round((($after - $before) / ($sec * 1000.0)) * 100, 2) + "% of one core")
Write-Output ("process cpu delta over ${sec}s: " + [math]::Round(($p1 - $p0), 0) + " ms = " + [math]::Round((($p1 - $p0) / ($sec * 1000.0)) * 100, 1) + "% of one core (active turn: UI + agent worker)")
