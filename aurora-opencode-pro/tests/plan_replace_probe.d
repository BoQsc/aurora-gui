module plan_replace_probe;
import auroraopencode.core : ChatSession, TaskStep;
import auroraopencode.taskmutation : applyTaskPlan;
import std.stdio : writeln;
import std.conv : to;

void main()
{
    ChatSession s;
    s.contract.id = "probe";
    s.taskSteps = [
        TaskStep("Reproduce", "completed"),
        TaskStep("Fix", "pending"),
        TaskStep("Verify", "completed"),
        TaskStep("Deploy", "completed"),
        TaskStep("Click", "completed"),
        TaskStep("Second", "in_progress"),
        TaskStep("Cover", "pending"),
        TaskStep("Rebuild", "pending")];
    applyTaskPlan(s, `{"replace_entire_plan":true,"explanation":"Rebuild the checklist in order.","plan":[{"step":"One","status":"completed"},{"step":"Two","status":"completed"},{"step":"Three","status":"completed"},{"step":"Four","status":"in_progress"},{"step":"Five","status":"pending"}]}`);
    writeln("steps=", s.taskSteps.length);
    foreach (step; s.taskSteps) writeln(" - ", step.text, " [", step.status, "]");
    assert(s.taskSteps.length == 5, "replacement kept rows: " ~ to!string(s.taskSteps.length));
    writeln("PASS replacement drops earlier rows");
}
