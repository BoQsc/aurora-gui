module auroraopencode.webfetchsummary;

import std.algorithm : startsWith;
import std.string : indexOf, strip;

enum webFetchResultPrefix = "Web fetch: ";

/// Keep source text first in the reader without changing the saved tool result
/// or the evidence sent to the agent. Historical body-only results stay intact.
string webFetchDisplayContent(string output)
{
    if (!output.startsWith(webFetchResultPrefix)) return output;
    const boundary = indexOf(output, "\n\n");
    if (boundary < 0) return output;
    const details = output[0 .. boundary];
    if (indexOf(details, "\nURL: ") < 0 || indexOf(details, "\nHTTP: ") < 0) return output;
    const body = output[boundary + 2 .. $];
    if (!body.length) return output;
    return body ~ "\n\nRequest details\n" ~ details;
}

/// Read only the result heading, never a possibly large document body.
string webFetchOutcomeLabel(string output, bool failed)
{
    const newline = indexOf(output, '\n');
    const heading = (newline < 0 ? output : output[0 .. newline]).strip;
    if (heading.startsWith(webFetchResultPrefix))
    {
        const outcome = heading[webFetchResultPrefix.length .. $];
        foreach (known; ["Text retrieved", "Response received", "No readable text",
            "Empty response", "Request failed"])
            if (outcome == known)
                return failed && (known == "Text retrieved" || known == "Response received")
                    ? "Failed" : known;
        if (outcome.length == 8 && outcome.startsWith("HTTP ") &&
            outcome[5] >= '0' && outcome[5] <= '9' &&
            outcome[6] >= '0' && outcome[6] <= '9' &&
            outcome[7] >= '0' && outcome[7] <= '9') return outcome;
    }
    if (failed) return "Failed";
    // Historical results did not distinguish an empty HTTP body from HTML
    // whose readable text was lost. Do not invent status or byte counts.
    if (heading == "(empty response body)") return "No readable text";
    if (!heading.length || heading == "(no output)") return "Empty response";
    return "Response received";
}
