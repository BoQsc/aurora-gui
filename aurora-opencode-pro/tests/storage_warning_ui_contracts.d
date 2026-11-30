module storage_warning_ui_contracts;
import aurora;
import aurora.testing : UiTestDriver;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import auroraopencode.storagehealth : storageGiB;
import core.thread : Thread;
import core.time : MonoTime,seconds,msecs;
import std.file : tempDir,mkdirRecurse;
import std.path : buildPath;
import std.algorithm : canFind;
import std.stdio : writeln;
import std.uuid : randomUUID;

int main()
{
    const state=buildPath(tempDir(),"aurora-storage-ui-"~randomUUID().toString());mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    Settings settings;settings.apiKey="";settings.quickTitle=false;saveSettings(settings);
    WindowOptions options;options.width=1280;options.height=900;options.renderer=RendererPreference.software;
    auto window=new GuiWindow(options,opencodeTheme());auto root=new OpenCodeRoot(window);window.setRoot(root);
    scope(exit){root.shutdownClient();window.close();}
    const deadline=MonoTime.currTime+5.seconds;
    while(root.startupPendingForTesting() && MonoTime.currTime<deadline){root.tickTree(0.02);Thread.sleep(5.msecs);}
    assert(!root.startupPendingForTesting());root.pauseToolContinuationForTesting();
    root.addConversationForTesting(["user","assistant"],["Continue the existing project","Working on the requested changes."]);
    root.setTaskStateForTesting("Finish the requested changes","active","required");
    const before=root.taskStateJsonForTesting();
    root.storageHealthForTesting(2*storageGiB,2*storageGiB);
    assert(root.storageWarningForTesting().canFind("Storage critical"));
    assert(root.storageWarningForTesting().canFind("512 MiB"));
    root.addConversationForTesting(["assistant"],["The next project change is in progress."]);
    assert(root.storageWarningForTesting().canFind("Storage critical"),"Ordinary chat updates hid the low-space warning");
    assert(root.taskStateJsonForTesting()==before,"A storage notice changed task or verification authority");
    auto driver=new UiTestDriver(window);root.projectTranscriptForTesting();assert(driver.paint());
    window.saveScreenshot("build/storage-critical-warning.ppm");
    root.storageHealthForTesting(12*storageGiB,0);
    assert(root.storageWarningForTesting().canFind("Storage warning"));
    root.storageHealthForTesting(25*storageGiB,0);assert(!root.storageWarningForTesting().length);
    assert(root.taskStatusForTesting()=="active" && !root.storageBlockedForTesting());
    writeln("PASS persistent warning, critical reserve, journal budget, ordinary-update visibility and unchanged task/verification flow");
    return 0;
}
