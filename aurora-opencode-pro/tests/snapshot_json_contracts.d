module snapshot_json_contracts;

import auroraopencode.snapshotjson : parseSnapshotJson, readIndexMetadata;
import auroraopencode.core : PlanHistoryEntry, planHistoryFromJson;
import std.json : JSONValue, parseJSON;
import std.stdio : writeln;
import std.array : replicate;

private void compare(string input)
{
    JSONValue expected;
    bool accepted;
    try
    {
        expected = parseJSON(input);
        accepted = true;
    }
    catch (Exception) {}
    foreach (detach; [false, true])
    {
        try
        {
            auto result = parseSnapshotJson(input, detach);
            assert(accepted && result == expected, "Snapshot mismatch for " ~ input);
        }
        catch (Exception e)
        {
            assert(!accepted, "Rejected standard JSON " ~ input ~ " " ~ e.msg);
        }
    }
}

private void checkIndex()
{
    const step = `{"blocker":"","done":"ok","evidence":["a\nb","\uD83C\uDF0C"],"id":"","kind":"work","status":"completed","text":"read \"notes\""}`;
    const entry = `{"at":123,"explanation":"ok","nestedPlans":[{"parentStep":1,"steps":[` ~ step ~
        `]}],"objective":"test","source":"update","status":"done","steps":[` ~ step ~ `]}`;
    const input = `{"version":2,"sessions":[{"id":"a"},{"id":"b","planHistory":[` ~ entry ~
        `,` ~ entry ~ `]},{"id":"c","planHistory":[]}]}`;
    PlanHistoryEntry[][] histories;
    auto metadata = readIndexMetadata(input, histories);
    auto ordinary = parseJSON(input);
    assert(histories.length == 3 && !histories[0].length && !histories[2].length);
    assert(histories[1].length == 2);
    assert(histories[1] == planHistoryFromJson(ordinary["sessions"][1]["planHistory"]));
    assert(metadata["sessions"][1]["id"].str == "b");
    assert("planHistory" !in metadata["sessions"][1].object);

    foreach (legacy; [
        `{"sessions":[{"planHistory":[{"steps":[{"status":"pending","step":"old"}]}]}]}`,
        `{"sessions":[{"planHistory":[],"planHistory":[{"objective":"last"}]}]}`,
        `{"sessions":[{}],"sessions":[]}`,
        `{"sessions":[{"extra":{"planHistory":[1]}}]}`,
        `{ "sessions" : [ { "planHistory" : [] } ] }`])
        assert(readIndexMetadata(legacy, histories) == parseJSON(legacy));
    // std.json represents an empty file as null. Every nonempty prefix
    // below is an incomplete object and must be rejected.
    assert(readIndexMetadata("", histories) == JSONValue.init && !histories.length);
    foreach (end; 1 .. input.length)
    {
        bool rejected;
        try readIndexMetadata(input[0 .. end], histories);
        catch (Exception) rejected = true;
        assert(rejected && !histories.length, "Partial index escaped the reader");
    }
}

int main()
{
    checkIndex();
    foreach (input; [
        `{"s":"a\/b\\c\t\r\n\b\f\"","nested":[{},[],false,true,null],"empty":""}`,
        `{"text":"\uD83C\uDF0C / 文本","key\u0073":[0,-1,1.25,4e+9,18446744073709551615]}`,
        `{"duplicate":true,"duplicate":false}`,
        ` { "pretty" : [ 1, 2, {"b": 3} ] }`,
        `{"id":"a","text":"unterminated\`, `{"id":"x","n":-}`,
        `{"id":"a","bad":"\uD83C"}`, `["\z"]`, `[1,]`, `{"items":}`,
        `{"id":"a"}trailing`, `{"id":"a","s":"line` ~ "\n" ~ `break"}`,
        "[".replicate(80) ~ "0" ~ "]".replicate(80)])
        compare(input);

    const data = `{"messages":[{"id":"one","content":"say \"hello\""},{"id":"two","content":"\u0000"}]}`;
    foreach (end; 0 .. data.length + 1) compare(data[0 .. end]);
    writeln("PASS snapshot JSON agrees with std.json on escaped, nested and incomplete data");
    return 0;
}
