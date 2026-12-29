module opencodelite.store_watch;

import aurorahost.background : FileSnapshot;
import opencodelite.store : LiteSession, SessionStore, StoreView, TranscriptCache,
    loadStore, sessionsPath, sessionIndex;

// Each conversation DLL has one active reader. Never mutate a handed-off
// snapshot, even if a replacement reader starts before the last one retires.
private void decodeActive(LiteSession* session)
{
    static __gshared TranscriptCache cache;
    synchronized
    {
        if (session is null) cache = TranscriptCache.init;
        else cache.read(*session);
    }
}

private SessionStore readActive()
{
    auto store = loadStore(true, StoreView.transcript);
    int index = sessionIndex(store, store.activeId);
    if (index >= 0)
    {
        auto active = store.sessions[cast(size_t) index];
        // Decode the selected transcript on this worker, never during paint.
        decodeActive(&active);
        active.providerHistory = null;
        store.sessions = [active];
    }
    return store;
}

/// A reader keeps its last complete snapshot while the controller publishes.
struct StoreWatch
{
    private FileSnapshot!SessionStore _watch;
    private string _path;

    bool read(ref SessionStore store)
    {
        if (!_path.length) _path = sessionsPath();
        return _watch.poll(_path, &readActive, store, 50);
    }

    bool pending() const { return _watch.pending; }
    void finish() { _watch.finish(); decodeActive(null); }
}
