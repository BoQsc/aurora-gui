$ErrorActionPreference = 'Continue'
$candidates = @(
    'C:\Program Files\Git\cmd\git.exe',
    'C:\Program Files\Git\bin\git.exe',
    'C:\Program Files (x86)\Git\cmd\git.exe',
    'C:\Program Files (x86)\Git\bin\git.exe'
)
$gh = Get-ChildItem "$env:LOCALAPPDATA\GitHubDesktop\app-*\resources\app\git\cmd\git.exe" -ErrorAction SilentlyContinue
foreach ($h in $gh) { $candidates += $h.FullName }
$git = $null
foreach ($c in $candidates) {
    if (Test-Path $c) { Write-Output ("candidate: " + $c); if (-not $git) { $git = $c } }
}
if (-not $git) {
    Write-Output "no git found in standard locations"
    exit 0
}
$repo = (Resolve-Path '..').Path
Write-Output ("repo: " + $repo)
Write-Output "--- branch/head ---"
& $git -C $repo rev-parse --abbrev-ref HEAD
& $git -C $repo rev-parse HEAD
Write-Output "--- status ---"
& $git -C $repo status --porcelain | Select-Object -First 30
Write-Output "--- remote ---"
& $git -C $repo remote -v
Write-Output "--- log ---"
& $git -C $repo log -3 --oneline
Write-Output "--- maintainer branch file ---"
Get-Content (Join-Path $repo 'aurora-opencode-pro\assets\maintainer-source-branch.txt') -ErrorAction SilentlyContinue
