module ui_priority_contracts;

// The window thread must outrank every background worker so input and paint
// are never starved by provider, tool, storage or logging work.

import auroraopencode.uipriority : demoteBackgroundThread, promoteUiThread;
import std.stdio : writeln;
import core.thread : Thread;

version (Windows)
{
    private extern (Windows) void* GetCurrentThread();
    private extern (Windows) int GetThreadPriority(void* thread);
    private enum int threadPriorityBelowNormal = -1;
    private enum int threadPriorityHighest = 2;
}

int main()
{
    version (Windows)
    {
        promoteUiThread();
        assert(GetThreadPriority(GetCurrentThread()) == threadPriorityHighest,
            "UI thread was not promoted to highest priority");

        int workerPriority = int.min;
        auto worker = new Thread({
            demoteBackgroundThread();
            workerPriority = GetThreadPriority(GetCurrentThread());
        });
        worker.start();
        worker.join();
        assert(workerPriority == threadPriorityBelowNormal,
            "background worker was not demoted below normal priority");
        assert(GetThreadPriority(GetCurrentThread()) == threadPriorityHighest,
            "demoting a worker changed the UI thread priority");
    }
    writeln("PASS UI thread is highest priority; background workers run below normal");
    return 0;
}
