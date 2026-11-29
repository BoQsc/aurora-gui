module two_level_plan_ui_contracts;

import aurora;
import aurora.testing : UiTestDriver;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import core.thread : Thread;
import core.time : MonoTime, seconds, msecs;
import std.file : mkdirRecurse, tempDir;
import std.path : buildPath;
import std.json : parseJSON;
import std.stdio : writeln;
import std.string : indexOf;
import std.uuid : randomUUID;

Widget findById(Widget widget,string id)
{
    if(widget.id()==id)return widget;
    foreach(child;widget.children()){auto found=findById(child,id);if(found !is null)return found;}
    return null;
}

int main()
{
    const state=buildPath(tempDir(),"two-level-plan-ui-"~randomUUID().toString());mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    Settings settings;settings.baseUrl="http://127.0.0.1:1/v1";settings.apiKey="";settings.quickTitle=false;
    settings.detachedPlan=true;settings.experimentalNestedPlans=false;saveSettings(settings);
    WindowOptions options;options.width=1200;options.height=900;options.renderer=RendererPreference.software;
    auto window=new GuiWindow(options,opencodeTheme());auto root=new OpenCodeRoot(window);window.setRoot(root);
    scope(exit){root.shutdownClient();window.close();}
    const ready=MonoTime.currTime+5.seconds;
    while(root.startupPendingForTesting() && MonoTime.currTime<ready){root.tickTree(0.02);Thread.sleep(5.msecs);}
    assert(!root.startupPendingForTesting());root.pauseToolContinuationForTesting();
    root.addConversationForTesting(["user","assistant"],["Build the complete chat program","Working on the requested outcomes."]);
    root.setTaskStateForTesting("Deliver a complete chat program","active","required");
    root.injectToolResultForTesting("update_plan","",false,
        `{"plan":[{"id":"sessions","step":"Sessions persist correctly","status":"completed"},{"id":"followups","step":"Follow-ups survive failures","status":"in_progress"},{"id":"delivery","step":"Integrated behavior is verified","status":"pending"}]}`);
    root.injectToolResultForTesting("update_plan","",false,
        `{"parent_id":"followups","plan":[{"id":"queue","step":"Queue for the next complete turn","status":"completed"},{"id":"recover","step":"Recover provider and tool failures","status":"in_progress"},{"id":"restart","step":"Verify restart and interruption recovery","status":"pending"}]}`);
    auto driver=new UiTestDriver(window);
    root.projectTranscriptForTesting();assert(driver.paint());
    assert(root.currentPlanViewCountForTesting()==1,"Planning updates created competing current views");
    assert(root.detachedPlanStepCountForTesting()==3 && root.currentPlanVisibleSubstepsForTesting()==3,
        "Default two-level planning was hidden by the old setting");
    assert(root.detachedPlanTitleForTesting().indexOf("Current plan")>=0 && root.detachedPlanStripCountForTesting()==0,
        "Historical plans displaced the current plan without opening history");
    window.saveScreenshot("build/two-level-plan-current.ppm");

    auto toggle=root.currentPlanHistoryToggleForTesting();assert(toggle.width>0);
    driver.click(Point(toggle.x+toggle.width/2,toggle.y+toggle.height/2));
    root.projectTranscriptForTesting();assert(driver.paint());
    assert(root.detachedPlanStripCountForTesting()>=2 && root.currentPlanViewCountForTesting()==1,
        "History disclosure opened another current plan");
    window.saveScreenshot("build/two-level-plan-history.ppm");
    const panel=findById(root,"oc-plan-panel");assert(panel !is null);
    auto revision=root.detachedPlanStripRectForTesting(0);
    driver.moveTo(panel.localToGlobal(Point(revision.x+revision.width/2,revision.y+revision.height/2)));
    assert(driver.paint());
    assert(root.detachedPlanPreviewIndexForTesting()==0 && root.currentPlanVisibleSubstepsForTesting()==0,
        "An earlier revision borrowed detail from the live plan");
    revision=root.detachedPlanStripRectForTesting(1);
    driver.moveTo(panel.localToGlobal(Point(revision.x+revision.width/2,revision.y+revision.height/2)));
    assert(driver.paint());
    assert(root.detachedPlanPreviewIndexForTesting()==1 && root.currentPlanVisibleSubstepsForTesting()==3,
        "A historical revision lost its own detail");
    // The live plan remains the default; leaving a deliberate history preview returns to it.
    driver.moveTo(Point(4,850));assert(driver.paint());
    assert(root.detachedPlanPreviewIndexForTesting()==-1);
    toggle=root.currentPlanHistoryToggleForTesting();driver.click(Point(toggle.x+toggle.width/2,toggle.y+toggle.height/2));
    assert(driver.paint());assert(root.detachedPlanStripCountForTesting()==0);

    root.injectToolResultForTesting("update_plan","",false,
        `{"plan_mode":"full","plan":[{"id":"followups","step":"Queued follow-ups recover reliably","status":"in_progress"},{"id":"sessions","step":"Sessions persist correctly","status":"completed"},{"id":"delivery","step":"Integrated behavior is verified","status":"pending"}]}`);
    root.projectTranscriptForTesting();assert(driver.paint());
    auto saved=parseJSON(root.taskStateJsonForTesting());
    assert(saved["nestedPlans"][0]["parentId"].str=="followups" && saved["nestedPlans"][0]["parentStep"].integer==1);
    assert(root.currentPlanViewCountForTesting()==1 && root.currentPlanVisibleSubstepsForTesting()==3);
    root.injectToolResultForTesting("update_plan","",false,
        `{"parent_id":"followups","plan":[{"id":"recover","status":"completed"},{"id":"restart","status":"completed"}]}`);
    root.projectTranscriptForTesting();assert(driver.paint());
    saved=parseJSON(root.taskStateJsonForTesting());
    assert(saved["nestedPlans"][0]["steps"].array.length==3 && root.currentPlanVisibleSubstepsForTesting()==0,
        "Completing detail removed work or left every finished subplan expanded");
    assert(root.taskStatusForTesting()!="completed","Child checkboxes completed the task");
    window.saveScreenshot("build/two-level-plan-completed-detail.ppm");
    root.setDetachedPlanForTesting(false);root.projectTranscriptForTesting();assert(driver.paint());
    assert(root.currentPlanViewCountForTesting()==1,"Switching view location duplicated the current plan");
    window.saveScreenshot("build/two-level-plan-inline.ppm");
    writeln("PASS one current plan, default active detail, explicit collapsed history, ID-preserving rename/reorder, retained completed detail and advisory completion");
    return 0;
}
