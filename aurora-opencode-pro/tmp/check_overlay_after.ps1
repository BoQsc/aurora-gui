$ErrorActionPreference = 'Stop'
$p = Get-Process aurora-opencode-pro -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
if (-not $p) { Write-Output 'FAIL: aurora-opencode-pro not running'; exit 1 }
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
Add-Type -MemberDefinition $sig -Name WCheck -Namespace P
$script:hwndFound = [IntPtr]::Zero
$script:tidFound = 0
$callback = [P.WCheck+EnumProc]{
    param($h, $l)
    $procId = 0
    $tid = [P.WCheck]::GetWindowThreadProcessId($h, [ref]$procId)
    if ($procId -eq $target) {
        $sb = New-Object System.Text.StringBuilder 256
        [void][P.WCheck]::GetClassName($h, $sb, 256)
        if ($sb.ToString() -eq 'AuroraComputerUseCursor') {
            $script:hwndFound = $h
            $script:tidFound = $tid
        }
    }
    return $true
}
[void][P.WCheck]::EnumWindows($callback, [IntPtr]::Zero)
if ($script:hwndFound -eq [IntPtr]::Zero) { Write-Output 'FAIL: AuroraComputerUseCursor overlay window not found'; exit 1 }
$rect = New-Object P.WCheck+RECT
$dirty = [P.WCheck]::GetUpdateRect($script:hwndFound, [ref]$rect, $false)
Write-Output ("overlay window found: tid=" + $script:tidFound + " dirty=" + $dirty + " rect=(" + $rect.L + "," + $rect.T + "," + $rect.R + "," + $rect.B + ")")
if ($dirty) { Write-Output 'FAIL: overlay update region is dirty (WM_PAINT spin risk)'; exit 1 }
$p.Refresh()
$t1 = $p.Threads | Where-Object { $_.Id -eq $script:tidFound }
if (-not $t1) { Write-Output 'FAIL: overlay thread missing'; exit 1 }
$before = $t1.TotalProcessorTime.TotalMilliseconds
$sec = 3
Start-Sleep -Seconds $sec
$p.Refresh()
$t2 = $p.Threads | Where-Object { $_.Id -eq $script:tidFound }
$after = $t2.TotalProcessorTime.TotalMilliseconds
$corePct = (($after - $before) / ($sec * 1000.0)) * 100.0
Write-Output ("overlay thread cpu over ${sec}s: " + [math]::Round(($after - $before), 1) + " ms = " + [math]::Round($corePct, 2) + "% of one core")
if ($corePct -ge 5.0) { Write-Output 'FAIL: overlay thread still spinning'; exit 1 }
Write-Output 'PASS: overlay window update region clean and overlay thread idle'
exit 0
