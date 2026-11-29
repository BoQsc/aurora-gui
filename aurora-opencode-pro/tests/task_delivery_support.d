module task_delivery_support;

import auroraopencode.core : ChatSession;
import auroraopencode.taskstate : taskScopeIds;
import std.json : JSONValue;

/// Fixtures supply the native receipts they actually produced. This helper
/// supplies only the new assessment shape; production validation still runs.
JSONValue deliveryAssessment(const ref ChatSession s, string proof)
{
    JSONValue result;
    result["action"] = "complete";
    result["summary"] = "The fixture's requested behavior was delivered and checked.";
    result["evidence"] = JSONValue([proof]);
    result["remaining"] = JSONValue(string[].init);
    auto rows = JSONValue.emptyArray;
    foreach (id; taskScopeIds(s))
    {
        JSONValue row; row["request_id"] = id; row["outcome"] = "The requested fixture outcome holds.";
        row["evidence"] = JSONValue([proof]); rows.array ~= row;
    }
    result["coverage"] = rows;
    JSONValue review; review["assessment"] = "The isolated fixture preserves its original interface and tested behavior.";
    review["evidence"] = JSONValue([proof]); review["findings"] = JSONValue(string[].init); result["review"] = review;
    return result;
}
