module intent_classification_contracts;

import auroraopencode.requestintent;
import std.stdio : writeln;

void expect(string text, RequestIntent wanted)
{
    const actual = requestIntent(text);
    assert(actual == wanted,
        text ~ ": got " ~ requestIntentName(actual) ~ ", wanted " ~ requestIntentName(wanted));
}

void main()
{
    // A defect report with no imperative verb still asks for a change.
    expect("the parser fails on negations", RequestIntent.changeRequest);
    expect("the parser does not handle negations", RequestIntent.changeRequest);
    expect("the parser fails when the input is quoted", RequestIntent.changeRequest);

    // Cause questions authorize diagnosis. Statements that mention a cause do
    // not, or a completed turn would be reopened for work nobody asked for.
    expect("Why did it stop?", RequestIntent.diagnosis);
    expect("why does it fail", RequestIntent.diagnosis);
    expect("why is it still not switching immediately?", RequestIntent.diagnosis);
    expect("Find why the Lite app is not usable.", RequestIntent.analysis);
    assert(requestIntent("that's why I asked for tests") != RequestIntent.diagnosis,
        "A cause statement authorized diagnosis");
    assert(requestIntent("I don't know why the build fails, but summarize the intent module") !=
        RequestIntent.diagnosis, "A reported cause authorized diagnosis");
    expect("I don't know why the build fails; summarize the intent module", RequestIntent.clarification);
    expect("why are you refusing?", RequestIntent.clarification);

    // A software artifact named after a generation verb keeps the request as
    // work instead of being read as a request for prose.
    expect("make the parser handle \"don't fix it\"", RequestIntent.implementation);
    expect("make the intent classifier ignore quoted text", RequestIntent.implementation);
    expect("make a poem about the parser", RequestIntent.clarification);

    writeln("PASS request intent classification corpus");
}