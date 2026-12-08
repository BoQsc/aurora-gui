module slash_template_contracts;

// Pure contracts for the composer's "/" template selector: only a leading
// slash token opens the list, and the typed query filters template labels and
// prompts without case sensitivity.

import auroraopencode.slashtemplate : TemplateEntry, filterTemplates,
    slashTokenAt;
import std.stdio : writeln;

int main()
{
    size_t start;
    string query;

    assert(slashTokenAt("/"d, 1, start, query));
    assert(start == 0 && query.length == 0,
        "a bare slash should open every template");

    assert(slashTokenAt("/explain"d, 8, start, query));
    assert(start == 0 && query == "explain");

    assert(!slashTokenAt("/review "d, 8, start, query),
        "a finished command followed by a space is ordinary text");
    assert(!slashTokenAt("please /review"d, 14, start, query),
        "a slash inside prose must not open the template selector");
    assert(!slashTokenAt("C:\\work/app"d, 10, start, query),
        "a path containing a slash must stay ordinary text");
    assert(!slashTokenAt(""d, 0, start, query));

    assert(slashTokenAt("first line\n/te"d, 14, start, query),
        "a slash starting a fresh line opens the selector");
    assert(start == 11 && query == "te");

    const entries = [
        TemplateEntry("Explain this codebase", "Explain this codebase"),
        TemplateEntry("Fix Aurora OpenCode", "Investigate and fix an issue"),
        TemplateEntry("Search the web ", "Search the web "),
    ];
    assert(filterTemplates(entries, "").length == entries.length);
    assert(filterTemplates(entries, "EXPLAIN").length == 1);
    assert(filterTemplates(entries, "explain")[0].label ==
        "Explain this codebase");
    assert(filterTemplates(entries, "issue").length == 1,
        "the inserted prompt should be searchable too");
    assert(filterTemplates(entries, "issue")[0].label ==
        "Fix Aurora OpenCode");
    assert(filterTemplates(entries, "nothing").length == 0);

    writeln("Slash template detection and filtering contracts hold");
    return 0;
}
