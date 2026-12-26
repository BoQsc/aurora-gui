module snapshot_json_contracts;

import auroraopencode.snapshotjson : parseSnapshotJson;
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

int main()
{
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
