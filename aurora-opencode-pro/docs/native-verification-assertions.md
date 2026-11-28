# Native assertions in verify

`verify` accepts `artifacts` steps alongside its existing command and render
steps. Assertions read actual files without creating validation scripts.

```json
{
  "inputs": ["style.css", "routes.csv", "routes.sqlite", "baseline.bin", "output.bin"],
  "steps": [
    {
      "kind": "artifacts",
      "assertions": [
        {"type": "text_contains", "path": "style.css", "expected": ".button.primary { padding: 12px; }"},
        {"type": "csv_equals", "path": "routes.csv", "pointer": "/1/2", "expected": "5"},
        {"type": "files_equal", "path": "baseline.bin", "otherPath": "output.bin"},
        {"type": "sqlite_rows", "path": "routes.sqlite", "query": "SELECT id,cost FROM jobs WHERE id=? ORDER BY id", "parameters": ["via"], "expected": [["via",5]]}
      ]
    }
  ]
}
```

Supported assertion types:

| Type | Comparison |
| --- | --- |
| `text_equals` | Exact bytes equal the literal `expected` string, including line endings. |
| `text_contains`, `text_not_contains` | Presence/absence of a non-empty literal; matches across read chunks. |
| `json_equals` | Whole document or RFC 6901 `pointer` equals `expected`; object order is ignored, arrays and scalar types remain exact. |
| `csv_equals` | Whole parsed row array or `pointer` equals `expected`; cells are strings, header is row zero, optional `delimiter` defaults to comma. |
| `sha256` | File bytes match a 64-digit hexadecimal `expected` digest. |
| `files_equal` | Two distinct, tracked files have identical bytes. |
| `sqlite_rows` | One SELECT returns exactly the ordered `expected` row arrays, with optional positional `parameters`. Use `ORDER BY` when order matters and `hex(column)` for BLOBs. |

All inspected files must be covered by `inputs`, including a SQLite `-wal` or
`-journal` file when present. A tracked directory may cover those files. Inputs
retain the existing before/after byte hashes, checkout and link guards. JSON/CSV
reuse the existing structured-data parser and its resource guards. No tool-call,
retry, assertion-count or query-row caps are introduced.

SQLite assertions use the OS SQLite library on a private copy of the database
and its journals. Source files and shared-memory files are not opened by SQLite.
An authorizer permits SELECT/read operations and a set of pure built-in
functions; writes, attachments, pragmas, extension loading and additional SQL
statements are rejected. Cancellation also interrupts query execution. The
implementation follows SQLite's [authorizer API](https://sqlite.org/c3ref/set_authorizer.html)
and checks [statement read-only status](https://sqlite.org/c3ref/stmt_readonly.html).

Successful native assertions produce `verify:artifacts` receipts with evidence
level `artifact_assertions`. These establish artifact facts, not project-code
execution, compilation, rendering or interaction. Required behavioral checks
remain required; combine an artifact step with existing `tests` commands when
both are needed. Native assertions cannot clear a failed named program check.

Failures retain the original assertion and its verdict. A subsequent check must
rerun the same expectation, or an erroneous agent-authored inline expectation
may use the existing `check_revisions` mechanism with an explicit reason. Such
corrections may repair selectors or SQL as well as expected values, but must
retain every original input, checked file and assertion type, without collapsing
multiple original assertions into one. Saved recipes
and user-specified structured assertions stay strict. Artifact-only corrections
cannot waive a failed behavioral check.
