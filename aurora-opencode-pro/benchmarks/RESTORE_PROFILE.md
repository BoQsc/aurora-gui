# OpenCode Pro restore and chat switching

Run from the Pro package on Windows with DMD on PATH. The restore probe uses
a temporary directory and a synthetic 512-chat index with plan history, an
escaped task archive and a 600-message transcript. It measures the storage
work that overlaps window creation. Each row reports five samples and the
median bytes allocated by the calling thread. Allocation measures churn,
not retained memory or total process working set.

```powershell
New-Item -ItemType Directory -Force build/restore-profile | Out-Null
dmd -i -O -inline -lowmem -version=AuroraHeadless -Isource -Ishared "-I../aurora-opencode-core/source" "-I../vendor/aurora-d-0.4.5/source" -Jassets benchmarks/restore_profile.d user32.lib gdi32.lib shell32.lib wininet.lib winmm.lib ole32.lib "-of=build/restore-profile/restore.exe"
.\build\restore-profile\restore.exe
```

For a before/after comparison, compile the same probe against both revisions
using the same flags and keep the two executables separate. The UI tests below
exercise the real sidebar, scrolling, background work and deferred actions.
The large journal case replays a missing tool result over an inactive branch
larger than the paging threshold, then saves a different conversation and
reopens the original.

```powershell
python tests/run_architecture_checks.py --release conversation_switch_responsiveness_contracts transcript_rebuild_responsiveness_contracts
python tests/run_architecture_checks.py startup_responsiveness_contracts snapshot_json_contracts history_mailbox_contracts presentation_contracts thread_history_safety_contracts journal_history_restore_folded exit_checkpoint_contracts
$env:AURORA_HISTORY_RESTORE_CASE = "large-result-in-journal"
try { python tests/run_architecture_checks.py journal_history_restore_contracts }
finally { Remove-Item Env:AURORA_HISTORY_RESTORE_CASE }
python benchmarks/multichat_ui_perf.py
```

A warm switch includes the click handler and a subsequent software-rendered
frame. A cold switch also waits for the selected history to arrive. The
multi-chat probe measures background streaming and completion while viewing
a different chat. For network and native window measurements, see
[delivery latency checks](../tests/DELIVERY_PERFORMANCE.md).

## Text rendering and memory

From the Pro package, build the same probe against both revisions on the same
machine. Keep the renderer settings, OS fonts and compiler flags fixed.

```powershell
$output = (New-Item -ItemType Directory -Force build/text-profile).FullName
dmd -i -lowmem -version=AuroraHeadless "-I../vendor/aurora-d-0.4.5/source" benchmarks/text_render_profile.d user32.lib gdi32.lib shell32.lib winmm.lib ole32.lib "-od=$output" "-of=$output/text.exe"
& "$output/text.exe"
```

The two passes exercise narrow and wide text, tabs, ligatures, combining
marks, bidirectional text, emoji and fallback fonts. Check that the geometry
and coverage fingerprints match across revisions. The byte counts measure
cumulative allocations on this thread. Track process private bytes and peak
working set separately, at the same window size and with the same chat open.
Paging under memory pressure can reduce the working set of an idle window.

For the first jump to the beginning, compare `large_history_scroll_top_us`
from fresh runs of `conversation_switch_responsiveness_contracts`. Alternate
old and new executables and compare the medians across runs. Keep the warm,
background and cold switch timings from those same runs. Repeated jumps in
one process can reuse previously shaped text.
