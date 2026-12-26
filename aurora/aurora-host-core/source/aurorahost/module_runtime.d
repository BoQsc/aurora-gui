module aurorahost.module_runtime;

import core.runtime : rt_init, rt_term;

/// A UI DLL has a private copy of druntime. Initialize it once on the host's
/// UI thread before using exceptions, clocks or GC allocations. Parallel GC
/// workers are unsafe in these independently linked DMD/MSVCRT generations.
/// Keep collection enabled, including during long-running live sessions.
extern(C) __gshared string[] rt_options = ["gcopt=parallel:0"];

private __gshared bool initialized;

bool initializeModuleRuntime()
{
    if (!initialized)
        initialized = rt_init() != 0;
    return initialized;
}

/// Call after dropping per-generation data and draining workers, on private
/// DMD module runtimes only. Older hosts stop at this step.
void releaseModuleMemory()
{
    import core.memory : GC;
    if (!initialized) return;
    GC.collect();
    GC.minimize();
}

/// Explicitly opt in only in DLLs whose shutdown drains all workers and
/// unregisters native callbacks. The host calls this outside the loader lock,
/// on the same thread as init, after the last callback has returned.
mixin template RetirableModule()
{
    export extern(C) int aurora_module_retire()
    {
        import aurorahost.module_runtime : retireModuleRuntime;
        return retireModuleRuntime();
    }
}

int retireModuleRuntime()
{
    if (!initialized) return 1;
    if (!rt_term()) return 0;
    initialized = false;
    return 1;
}
