module stop_admission_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import core.sync.semaphore : Semaphore;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.file : getcwd, mkdirRecurse;
import std.json : parseJSON;
import std.path : buildPath;
import std.stdio : writeln;
import std.uuid : randomUUID;

int main(string[] args)
{
    assert(args.length == 2);
    const state = buildPath(getcwd(), "stop-admission-state-" ~ randomUUID().toString()); mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    Settings settings; settings.baseUrl=args[1]; settings.apiKey="offline-fixture";
    settings.model="stop-admission"; settings.quickTitle=false;
    settings.autoGoalFromFirstMessage=false; settings.composerSuggestion=false;
    saveSettings(settings);
    WindowOptions options; options.renderer=RendererPreference.software;
    auto window=new GuiWindow(options,opencodeTheme());
    auto root=new OpenCodeRoot(window); window.setRoot(root);
    scope(exit) root.shutdownClient();
    void pump() { window.onNativeTick(0.01); }
    const ready=MonoTime.currTime+5.seconds;
    while(root.startupPendingForTesting() && MonoTime.currTime<ready) { pump(); Thread.sleep(2.msecs); }
    assert(!root.startupPendingForTesting());
    root.newChatForTesting();

    // Hold the actual desktop dispatch after durable admission has started,
    // before startChatMessages has acquired the transport mutex or set busy.
    auto entered=new Semaphore(), release=new Semaphore();
    bool gateReleased;
    scope(exit) if(!gateReleased) release.notify();
    root.beforeProviderStartForTesting(delegate() { entered.notify(); release.wait(); });
    root.setInputForTesting("Say STOPPED_REQUEST."); root.sendForTesting();
    assert(entered.wait(5.seconds),"The real provider admission never reached the transport boundary");
    const session=root.currentSessionForTesting();
    root.queueFollowUpForTesting("Research this later.");
    root.queueFollowUpForTesting("Review this later.");
    const before=parseJSON(root.sessionMetadataJsonForTesting(session));
    const verification=root.verificationStatusForTesting();
    assert(!parseJSON(root.sessionBusyDetailsForTesting(session))["clientBusy"].boolean);
    const stopStarted=MonoTime.currTime;
    root.setInputForTesting(""); root.clickSendButtonForTesting();
    writeln("STOP_ADMITTED_US ",(MonoTime.currTime-stopStarted).total!"usecs");
    assert(!root.turnBusyForTesting(),"Stop did not immediately release the composer");
    release.notify(); gateReleased=true;
    root.flushJournalForTesting();
    assert(!root.turnBusyForTesting(),
        "Admitted request started its transport after Stop: " ~ root.sessionBusyDetailsForTesting(session));
    const after=parseJSON(root.sessionMetadataJsonForTesting(session));
    assert(after["taskContract"]==before["taskContract"] && root.verificationStatusForTesting()==verification,
        "Stop changed task scope or waived verification");
    assert(root.queuedFollowUpCountForTesting()==2 && after["turnStatus"].str=="interrupted");
    root.beforeProviderStartForTesting(null);

    // The stopped admission cannot occupy the next chat's client or leak a
    // late result. A fresh ordinary reply must still finish normally.
    root.newChatForTesting();
    root.setInputForTesting("Say FRESH_REPLY."); root.sendForTesting();
    const done=MonoTime.currTime+5.seconds;
    while(root.turnBusyForTesting() && MonoTime.currTime<done) { pump(); Thread.sleep(2.msecs); }
    assert(!root.turnBusyForTesting(),"A fresh turn could not finish after the cancelled admission");
    assert(root.lastAssistantContentForTesting()=="FRESH_REPLY",root.lastAssistantContentForTesting());

    // Also exercise the opposite ordering: the transport is already streaming
    // when Stop wins. The provider releases late old output on the next request.
    root.newChatForTesting();
    root.setInputForTesting("Say STREAMING_REQUEST."); root.sendForTesting();
    const streaming=MonoTime.currTime+5.seconds;
    while(root.lastAssistantContentForTesting()!="PARTIAL_OLD" && MonoTime.currTime<streaming)
    { pump(); Thread.sleep(2.msecs); }
    assert(root.lastAssistantContentForTesting()=="PARTIAL_OLD","The real transport never started streaming");
    root.setInputForTesting(""); root.clickSendButtonForTesting();
    assert(!root.turnBusyForTesting(),"An already streaming client retained Stop ownership");
    root.setInputForTesting("Say FRESH_REPLY."); root.sendForTesting();
    const resumed=MonoTime.currTime+5.seconds;
    while(root.turnBusyForTesting() && MonoTime.currTime<resumed) { pump(); Thread.sleep(2.msecs); }
    assert(!root.turnBusyForTesting() && root.lastAssistantContentForTesting()=="FRESH_REPLY",
        "Late output from the stopped transport replaced or blocked the new turn");

    // Stop before durable admission is acknowledged must still revoke the
    // queued effect. No provider request may start when storage is released.
    root.newChatForTesting();
    auto queuedEntered=new Semaphore(), queuedRelease=new Semaphore();
    bool queuedReleased;
    scope(exit) if(!queuedReleased) queuedRelease.notify();
    assert(root.queueRepositoryWorkForTesting(delegate(){queuedEntered.notify();queuedRelease.wait();}));
    assert(queuedEntered.wait(5.seconds));
    root.setInputForTesting("Say QUEUED_REQUEST."); root.sendForTesting();
    root.setInputForTesting(""); root.clickSendButtonForTesting();
    assert(!root.turnBusyForTesting(),"Stop waited for durable admission");
    queuedRelease.notify(); queuedReleased=true; root.flushJournalForTesting();
    assert(!root.turnBusyForTesting(),"A revoked queued admission restarted the turn");
    root.setInputForTesting("Say FRESH_REPLY."); root.sendForTesting();
    const fresh=MonoTime.currTime+5.seconds;
    while(root.turnBusyForTesting() && MonoTime.currTime<fresh) { pump(); Thread.sleep(2.msecs); }
    assert(!root.turnBusyForTesting() && root.lastAssistantContentForTesting()=="FRESH_REPLY");
    writeln("PASS Stop before/after admission and during streaming; no late restart/output; scope/checks/queued work preserved; fresh turns finish");
    return 0;
}
