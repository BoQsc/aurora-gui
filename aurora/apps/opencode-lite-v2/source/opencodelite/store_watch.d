module opencodelite.store_watch;

import aurorahost.background : FileSnapshot;
import opencodelite.store : SessionStore, loadStore, sessionsPath, sessionIndex;

private SessionStore readActive()
{
    auto store = loadStore(true);
    int index = sessionIndex(store, store.activeId);
    if (index >= 0)
    {
        auto active = store.sessions[cast(size_t) index];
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
    void finish() { _watch.finish(); }
}
