$ErrorActionPreference = 'Continue'
$p = Get-Process aurora-opencode-pro -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
if (-not $p) { Write-Output 'app not running'; exit 0 }
$target = $p.Id
Write-Output ("pid=" + $target + " start=" + $p.StartTime)
$sig = @'
[DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder sb, int max);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
[DllImport("user32.dll")] public static extern bool GetUpdateRect(IntPtr h, out RECT r, bool erase);
[DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lp);
public delegate bool EnumProc(IntPtr h, IntPtr lp);
public struct RECT { public int L, T, R, B; }
'@
Add-Type -MemberDefinition $sig -Name W5 -Namespace P
$rows = New-Object System.Collections.ArrayList
$callback = [P.W5+EnumProc]{
    param($h, $l)
    $pid2 = 0
    $tid = [P.W5]::GetWindowThreadProcessId($h, [ref]$pid2)
    if ($pid2 -eq $script:targetPid) {
        $sb = New-Object System.Text.StringBuilder 256
        [void][P.W5]::GetClassName($h, $sb, 256)
        $rect = New-Object P.W5+RECT
        $has = [P.W5]::GetUpdateRect($h, [ref]$rect, $false)
        [void]$script:rows.Add("tid=$tid class=$($sb.ToString()) visible=$([P.W5]::IsWindowVisible($h)) update=$has ($($rect.L),$($rect.T),$($rect.R),$($rect.B))")
    }
    return $true
}
$script:targetPid = $target
$script:rows = $rows
[void][P.W5]::EnumWindows($callback, [IntPtr]::Zero)
$rows | ForEach-Object { Write-Output $_ }
