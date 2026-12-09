module auroraopencode.taskmutation;

import auroraopencode.core;
import auroraopencode.taskflow;
import auroraopencode.worktracking;
import auroraopencode.planhistory : recordPlanHistory;
import std.json : JSONValue, JSONType, parseJSON;
import std.algorithm : canFind;
import std.string : strip, startsWith;
import std.conv : to;

void applyTaskPlan(ref ChatSession session, string arguments)
{
    JSONValue root;
    try root = parseJSON(arguments);
    catch (Exception) return;
    if (root.type != JSONType.object) return;
    if ("parent_id" in root.object) { applyTaskSubplan(session, arguments); return; }
    if (session.taskSteps.length || session.nestedPlans.length) recordPlanHistory(session,"before_update");
    auto plan = "plan" in root.object;
    if (plan !is null && plan.type != JSONType.array) return;
    // The model rewrites the durable objective here so the plan card shows
    // the task's actual goal instead of a copy of the user's message, which
    // is also the chat title. An omitted field keeps the current objective.
    if (auto field = "objective" in root.object)
        if (!taskInvestigation(session) && field.type == JSONType.string)
        {
            const value = field.str.strip();
            if (value.length > 0) session.objective = value;
        }
    const replacement = "replace_entire_plan" in root.object && root["replace_entire_plan"].type == JSONType.true_;
    // "full" is documented as an explicit ordered snapshot, so it must not
    // re-append earlier completed rows. Treating it as a merge is what made a
    // cleaned-up checklist keep every old row (holes in the plan card).
    const snapshot = replacement || ("plan_mode" in root.object &&
        root["plan_mode"].type == JSONType.string && root["plan_mode"].str == "full");
    auto steps = plan !is null ? normalizedPlan(session, *plan, session.taskSteps, !snapshot, incrementalPlan(root)) : session.taskSteps.dup;
    foreach (key; ["constraints", "decisions"])
        if (auto field = key in root.object)
            if (field.type == JSONType.array)
            {
                string[] values;
                foreach (item; field.array) if (item.type == JSONType.string) values ~= item.str;
                if (key == "constraints")
                {
                    foreach (constraint; session.contract.constraints)
                        if (constraint.startsWith("User restriction: ") && !values.canFind(constraint)) values ~= constraint;
                    session.contract.constraints = values;
                }
                else
                {
                    foreach (decision; session.contract.decisions)
                        if (decision.startsWith("Plan change: ") && !values.canFind(decision)) values ~= decision;
                    session.contract.decisions = values;
                }
            }
    session.nestedPlans = replacement ? null : retainNestedWork(session.taskSteps, steps, session.nestedPlans);
    rememberPlanRevision(session, root, session.taskSteps, steps);
    session.contract.workItems = normalizedWorkItems(session, root, steps);
    session.contract.work = workContextForPlan(session, steps, root);
    session.taskSteps = steps;
    initializeLegacyTask(session);
    // A plan describes approach and position. It has no delivery authority.
    if (session.taskStatus != "reviewing" && session.taskStatus != "waiting_dependency" &&
        session.taskStatus != "completed") session.taskStatus = "active";
    recordPlanHistory(session, "update_plan", root);
}

/// Stable IDs own subplans; row numbers are accepted only for older clients.
size_t subplanParent(const ref ChatSession session, JSONValue root)
{
    if (auto id = "parent_id" in root.object)
    {
        if (id.type != JSONType.string || !id.str.length) return size_t.max;
        foreach (i, step; session.taskSteps) if (step.id == id.str) return i;
        return size_t.max;
    }
    if (auto index = "parent_step" in root.object)
        if (index.type == JSONType.integer && index.integer >= 1 && index.integer <= session.taskSteps.length)
            return cast(size_t) index.integer - 1;
    return size_t.max;
}

private TaskStep[] subplanSteps(const ref ChatSession session, JSONValue root, size_t parent)
{
    const(TaskStep)[] previous;
    foreach (plan; session.nestedPlans)
        if (nestedPlanParentIndex(plan,session.taskSteps) == parent) previous = plan.steps;
    const replacement = "replace_entire_plan" in root.object && root["replace_entire_plan"].type == JSONType.true_;
    const snapshot = replacement || ("plan_mode" in root.object &&
        root["plan_mode"].type == JSONType.string && root["plan_mode"].str == "full");
    return normalizedPlan(session,root["plan"],previous,!snapshot,incrementalPlan(root),session.taskSteps[parent].id);
}

string nestedPlanError(const ref ChatSession session, string arguments, bool enabled = true)
{
    JSONValue root;
    try root = parseJSON(arguments);
    catch (Exception) return "Error: invalid subplan arguments.";
    if (root.type != JSONType.object || !("plan" in root.object)) return "Error: subplans require a plan array.";
    const parent = subplanParent(session,root);
    if (parent == size_t.max) return "Error: parent_id must identify a current main-plan outcome. Use the stable IDs returned by update_plan or read_plan.";
    const(TaskStep)[] previous;
    foreach (plan; session.nestedPlans)
        if (nestedPlanParentIndex(plan,session.taskSteps) == parent) previous = plan.steps;
    // The validation view replaces containers; it never mutates shared history.
    auto scoped = cast(ChatSession) session;
    scoped.contract.workItems = null;
    scoped.taskSteps = cast(TaskStep[]) previous;
    scoped.nestedPlans = null;
    return planUpdateError(scoped,arguments,previous);
}

string subplanUpdateText(const ref ChatSession session, string arguments)
{
    const root = parseJSON(arguments);
    const parent = subplanParent(session,root);
    if (parent == size_t.max) return "Error: unknown main-plan parent.";
    auto output = "Subplan for " ~ session.taskSteps[parent].text ~ " [parent_id: " ~ session.taskSteps[parent].id ~ "]:";
    foreach (step; subplanSteps(session,root,parent))
        output ~= "\n- [" ~ step.status ~ "] " ~ step.text ~ " [id: " ~ step.id ~ "]";
    return output;
}

void applyTaskSubplan(ref ChatSession session, string arguments)
{
    const root = parseJSON(arguments);
    ensurePlanStepIds(session.taskSteps,session.contract.id);
    const parent = subplanParent(session,root);
    if (parent == size_t.max) return;
    if (session.taskSteps.length || session.nestedPlans.length) recordPlanHistory(session,"before_update");
    auto steps = subplanSteps(session,root,parent);
    bool complete = steps.length > 0, active = session.taskSteps[parent].status == "in_progress";
    foreach (step; steps) { complete = complete && step.status == "completed"; active = active || step.status == "in_progress"; }
    foreach (ref nested; session.nestedPlans)
        if (nestedPlanParentIndex(nested,session.taskSteps) == parent)
        {
            bool wasComplete=nested.steps.length>0;
            foreach(child;nested.steps)wasComplete=wasComplete && child.status=="completed";
            rememberPlanRevision(session,root,nested.steps,steps);
            nested.steps = steps; nested.parentStep = parent + 1; nested.parentId = session.taskSteps[parent].id;
            if (complete) nested.expanded = false;
            else if(wasComplete && active)nested.expanded=true;
            recordPlanHistory(session,"subplan",root);
            return;
        }
    auto nested = NestedPlan(parent + 1,steps,active && !complete);
    nested.parentId = session.taskSteps[parent].id;
    session.nestedPlans ~= nested;
    recordPlanHistory(session,"subplan",root);
}

/// A short plan for one phase must not silently erase a large unfinished
/// parent plan. Explicit user-directed replacement remains available.
string planReplacementError(const ref ChatSession session,
    string arguments)
{
    try { const root=parseJSON(arguments); if(root.type==JSONType.object && "parent_id" in root.object) return nestedPlanError(session,arguments); }
    catch(Exception){}
    const error = planUpdateError(session, arguments, session.taskSteps);
    if (error.length) return error;
    // A bare merge that submits only rows the parent plan does not contain is
    // a replacement attempt wearing merge clothes. A short phase plan must not
    // silently add/replace a long checklist; the model has to use patch mode
    // with existing outcome IDs, or ask for an explicit replacement.
    JSONValue root;
    try root = parseJSON(arguments);
    catch(Exception) return "";
    if (root.type == JSONType.object &&
        !("parent_id" in root.object) && !incrementalPlan(root))
    {
        const replacement = "replace_entire_plan" in root.object &&
            root["replace_entire_plan"].type == JSONType.true_;
        auto plan = "plan" in root.object;
        if (!replacement && plan !is null && plan.type == JSONType.array &&
            plan.array.length && session.taskSteps.length > plan.array.length)
        {
            size_t represented;
            foreach (row; plan.array)
            {
                if (row.type != JSONType.object) continue;
                const id = "id" in row.object ? row["id"].str : "";
                const text = "step" in row.object ? row["step"].str.strip : "";
                foreach (old; session.taskSteps)
                    if ((id.length && old.id == id) ||
                        (!id.length && text.length && old.text == text))
                    {
                        ++represented;
                        break;
                    }
            }
            if (represented == 0)
                return "Error: this " ~ to!string(plan.array.length) ~
                    "-step plan would replace the existing " ~
                    to!string(session.taskSteps.length) ~
                    "-step plan without preserving its outcomes. Use " ~
                    "plan_mode=patch with existing outcome IDs, or " ~
                    "replace_entire_plan=true after the user explicitly asks " ~
                    "to replace the plan.";
        }
    }
    return "";
}

