$ErrorActionPreference = 'Stop'
$git = 'C:\Users\windows10\AppData\Local\GitHubDesktop\app-4.0.0\resources\app\git\cmd\git.exe'
$repo = (Resolve-Path '..').Path
$env:GIT_TERMINAL_PROMPT = '0'
Write-Output '--- remote tip before ---'
& $git -C $repo ls-remote origin refs/heads/main
Write-Output '--- local status (relevant) ---'
& $git -C $repo status --porcelain -- aurora-opencode-pro/source aurora-opencode-pro/shared aurora-opencode-pro/assets aurora-opencode-core/source vendor/aurora-d-0.4.5/source
$file = 'aurora-opencode-pro/source/auroraopencode/computeruse.d'
& $git -C $repo add -- $file
& $git -C $repo commit -m "Fix idle CPU spin in computer-use ghost cursor overlay" -m "The hidden ghost-cursor overlay handled WM_PAINT with GetDC/ValidateRect and no BeginPaint/EndPaint, leaving the update region dirty so Windows re-posted WM_PAINT in a tight loop (~12k paints/s, one full CPU core while idle). Paint through BeginPaint/EndPaint with the paint DC and skip drawing while the overlay is hidden." -- $file
Write-Output '--- new head ---'
& $git -C $repo rev-parse HEAD
Write-Output '--- status after commit (relevant) ---'
& $git -C $repo status --porcelain -- aurora-opencode-pro/source aurora-opencode-pro/shared aurora-opencode-pro/assets aurora-opencode-core/source vendor/aurora-d-0.4.5/source
Write-Output '--- pushing ---'
& $git -C $repo push origin main
Write-Output '--- remote tip after ---'
& $git -C $repo ls-remote origin refs/heads/main
