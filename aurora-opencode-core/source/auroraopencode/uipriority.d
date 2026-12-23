module auroraopencode.uipriority;

/// Scheduling priority for the process's user interface.
///
/// Responsiveness is the top priority: the window thread runs at the highest
/// ordinary priority while background workers run below normal. A burst of
/// provider, tool, storage or log work therefore cannot starve input handling
/// and frame painting. `THREAD_PRIORITY_HIGHEST` (rather than TIME_CRITICAL)
/// lets the UI win over every ordinary worker without starving the OS when a
/// busy-yield path is active.
version (Windows)
{
    private extern (Windows) void* GetCurrentThread();
    private extern (Windows) int SetThreadPriority(void* thread, int priority);

    private enum int threadPriorityBelowNormal = -1;
    private enum int threadPriorityHighest = 2;
}

/// Promote the calling thread as the UI thread. Call once before building the
/// window (and before any UI/headless tick loop).
public void promoteUiThread()
{
    version (Windows)
        SetThreadPriority(GetCurrentThread(), threadPriorityHighest);
}

/// Lower the calling background worker below normal so UI input and painting
/// always win scheduling contention. Call at the top of every worker loop.
public void demoteBackgroundThread()
{
    version (Windows)
        SetThreadPriority(GetCurrentThread(), threadPriorityBelowNormal);
}
