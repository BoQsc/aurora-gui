# Storage budgets and warnings

The desktop checks the state directory's volume on startup and every 30 seconds.
A separate persistent banner warns below **20 GiB free** and becomes critical
below **5 GiB**. Ordinary chat status updates cannot overwrite it. A recovery
journal above **512 MiB** produces its own warning, including when the volume has
ample free space. Failed measurement is visible instead of reporting healthy
storage. Notices do not change user scope, checks, continuations or tool access.

Crash symbols use an immutable content-addressed pool under
`%LOCALAPPDATA%/AuroraOpenCode/symbol-cache`, with a **256 MiB** cache budget.
Each app profile links its archive to the shared object on the same volume;
hundreds of disposable test profiles therefore share a single build's symbols.
The pool is separate from the compiler's writable PDB. Cache retention removes
only pool entries; existing profile links preserve crash evidence. A cross-volume
copy and a new pool object require **5 GiB** free after their planned allocation.
If that reserve cannot be met, optional archival is deferred and logged; the
current executable's symbols remain available. Conversation persistence is not
given a new disk-admission gate.

The November 30 audit found 12.7 GiB of duplicated test-profile PDBs, 1.8 GiB of
test executables, a 5 GiB recovery journal and 6.5 GiB of rollback data. Older lab
profiles bypassed the existing architecture-run retention. Filesystem compression
can reclaim allocated space while retaining every byte; it does not justify
silently deleting chats, saves, assets, branches or regression evidence.

`storage_budget_contracts` verifies warning thresholds, reserve admission,
physical hard-link sharing, archive independence from compiler output and cache
retention. `storage_warning_ui_contracts` verifies persistent notices without
changing task or verification state. Neither uses a live provider.
