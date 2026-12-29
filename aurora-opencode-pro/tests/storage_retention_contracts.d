module storage_retention_contracts;

import auroraopencode.checkpoint : createCheckpoint, listCheckpoints,
    restoreCheckpoint;
import auroraopencode.core : OpenCodeToolCall, setOpencodeStateDirectoryForTesting;
import auroraopencode.repository : ConversationRepository, RepositoryRuntime;
import auroraopencode.runtime : AgentEventKind, AgentRuntimeEvent,
    readAgentRuntimeEventsFrom;
import auroraopencode.tools : ChangeContext, changeJournalPath, executeTool,
    listChangeRecords, pruneStaleChangeHistory, runFilesystemHelperMode;
import core.time : MonoTime;
import std.array : replicate;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
import std.path : absolutePath, buildPath, dirName;
import std.stdio : writeln;

private OpenCodeToolCall makeEdit(string id, string args)
{
    OpenCodeToolCall call;
    call.id = id;
    call.name = "edit";
    call.arguments = args;
    return call;
}

private void removeTreeQuietly(string path)
{
    try rmdirRecurse(path);
    catch (Exception) {}
}

int main(string[] args)
{
    const helper = runFilesystemHelperMode(args);
    if (helper >= 0) return helper;
    const stamp = to!string(MonoTime.currTime.ticks);

    // 1. RepositoryRuntime compacts only the folded prefix and preserves enough
    // tail bytes for sequence numbering and incremental replay.
    {
        const directory = buildPath(tempDir(),
            "storage-retention-journal-" ~ stamp);
        mkdirRecurse(directory);
        scope (exit) removeTreeQuietly(directory);
        auto repository = new ConversationRepository();
        scope (exit) repository.close();
        auto runtime = new RepositoryRuntime(repository,
            buildPath(directory, "runtime-events.jsonl"));
        ulong foldedOffset;
        const filler = "x".replicate(160);
        foreach (i; 0 .. 40)
        {
            AgentRuntimeEvent event;
            event.kind = AgentEventKind.threadUpdated;
            event.threadId = "chat";
            event.payloadJson = `{"text":"` ~ filler ~ `"}`;
            assert(runtime.publish(event));
            if (i == 34) foldedOffset = runtime.journalSize();
        }
        const before = runtime.journalSize();
        assert(foldedOffset > 0 && before > foldedOffset);
        ulong newOffset;
        assert(runtime.compactJournal(foldedOffset, 4096, newOffset),
            "expected the folded prefix to compact");
        assert(runtime.latestSequence() == 40, "compaction lost the sequence high-water mark");
        assert(runtime.journalSize() < before, "compaction did not reclaim journal bytes");
        assert(newOffset < runtime.journalSize(), "new folded offset is outside the compacted journal");
        const tail = readAgentRuntimeEventsFrom(
            buildPath(directory, "runtime-events.jsonl"), newOffset);
        assert(tail.length == 5 && tail[0].sequence == 36 && tail[$ - 1].sequence == 40,
            "folded marker no longer points at the first unfolded event");
        AgentRuntimeEvent next;
        next.kind = AgentEventKind.turnCompleted;
        next.threadId = "chat";
        assert(runtime.publish(next) && runtime.latestSequence() == 41,
            "sequence numbering did not continue after compaction");
        writeln("PASS folded runtime journal compaction preserves replay tail and sequences");
    }

    // 2. Change-history retention removes old prefix records/blobs, rebases a
    // checkpoint at the new zero point, and clears history/checkpoints that
    // fall wholly outside the retention window.
    {
        const state = buildPath(tempDir(), "storage-retention-state-" ~ stamp);
        const workspace = buildPath(tempDir(),
            "storage-retention-work-" ~ stamp);
        mkdirRecurse(state);
        mkdirRecurse(workspace);
        setOpencodeStateDirectoryForTesting(state);
        scope (exit)
        {
            setOpencodeStateDirectoryForTesting("");
            removeTreeQuietly(state);
            removeTreeQuietly(workspace);
        }
        const file = buildPath(workspace, "a.txt");
        write(file, "v0\n");
        ChangeContext context;
        context.conversationId = "conv-retention";
        context.turnId = "turn-retention";
        import auroraopencode.checkpoint : Checkpoint;
        Checkpoint firstCheckpoint, boundaryCheckpoint;
        foreach (i; 0 .. 5)
        {
            auto call = makeEdit("retention-" ~ to!string(i),
                `{"filePath":"a.txt","oldString":"v` ~ to!string(i) ~
                `","newString":"v` ~ to!string(i + 1) ~ `"}`);
            auto changed = executeTool(call, workspace, null, context);
            assert(!changed.failed, "journaled edit failed: " ~ changed.output);
            if (i == 1)
                firstCheckpoint = createCheckpoint(workspace, context.conversationId,
                    "after two edits");
            if (i == 2)
                boundaryCheckpoint = createCheckpoint(workspace, context.conversationId,
                    "after three edits");
        }
        auto records = listChangeRecords(workspace);
        assert(records.length == 5, "expected five mutation records");
        assert(listCheckpoints(workspace).length == 2);

        auto pruned = pruneStaleChangeHistory(Clock.currTime.toUnixTime(),
            30L * 24 * 60 * 60, 2, 1024UL * 1024 * 1024);
        assert(pruned.removedRecords == 3 && pruned.keptRecords == 2,
            "record-count retention did not trim the expected prefix");
        auto kept = listChangeRecords(workspace);
        assert(kept.length == 2 && kept[0].id == records[3].id,
            "retention did not keep the newest suffix");
        assert(!exists(records[0].beforeBlob) && exists(records[3].beforeBlob) &&
            exists(records[4].afterBlob), "retention leaked or deleted the wrong blobs");

        auto checkpoints = listCheckpoints(workspace);
        assert(checkpoints.length == 1 && checkpoints[0].id == boundaryCheckpoint.id,
            "retention did not drop the expired checkpoint");
        assert(checkpoints[0].markerBytes == 0,
            "surviving checkpoint marker was not rebased to zero");
        const restoreMessage = restoreCheckpoint(workspace, boundaryCheckpoint.id);
        assert(readText(file) == "v3\n", "checkpoint restore failed after rebasing: " ~ restoreMessage);
        assert(!exists(buildPath(dirName(changeJournalPath(workspace)),
            "journal.jsonl.bak")), "pruned journal backup remained on disk");

        const later = Clock.currTime.toUnixTime() + 31L * 24 * 60 * 60;
        auto cleared = pruneStaleChangeHistory(later, 30L * 24 * 60 * 60,
            2000, 1024UL * 1024 * 1024);
        assert(cleared.removedRecords > 0, "age retention did not clear old history");
        assert(listChangeRecords(workspace).length == 0,
            "old change history survived retention");
        assert(listCheckpoints(workspace).length == 0,
            "old checkpoints survived history clearing");
        assert(!exists(changeJournalPath(workspace)),
            "cleared workspace journal file was not removed");
        writeln("PASS change-history retention rebases/drops checkpoints and cleans old blobs");
    }
    return 0;
}