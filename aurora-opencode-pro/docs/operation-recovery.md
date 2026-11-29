# Tool operation recovery

A final-looking reply can leave a real edit, failed named check or goal outcome
unfinished. Repeating recovery prose lets a provider produce another paraphrase.
Recovery now requests a structured tool operation when the shared turn decision
still requires work after a completion attempt. Every offered tool remains
available. No tool-count limit, planning prerequisite or verification waiver is
introduced.

The recovery request keeps the full grounded context, pending invocations and
original check inputs. A temporary operation-selection pass uses non-thinking
mode and `tool_choice: required`; the chat's configured reasoning preference
resumes after a tool result. Initial requests, ordinary replies, diagnostic
reviews, summary-only requests and genuinely completed work retain their normal
behavior. Dispatch is logged as `select-operation`.

This separation is necessary for providers such as DeepSeek: its Chat Completions
API rejects required tool choice in thinking mode. The native DeepSeek endpoint
gets an explicit disabled-thinking field for the dispatch. Other adapters retain
their existing off-mode projection.

If an endpoint explicitly rejects required tool choice, the client repairs that
parameter without dropping tools, history or evidence. The capability mismatch
is cached for that endpoint/model and logged, so it does not repeatedly produce
HTTP 400 errors. Verification continues to decide completion from actual receipts.
If a provider returns text without the required structured operation, the text
is recorded as a redacted diagnostic and rejected through automatic output recovery.
It is not streamed as another final answer. Ordinary answer streaming is unchanged.

References: [OpenAI tool choice](https://developers.openai.com/api/docs/guides/function-calling),
[DeepSeek Chat Completions](https://api-docs.deepseek.com/api/create-chat-completion/).

`operation_dispatch_contracts` checks admission, evidence and reasoning
restoration. `test_operation_dispatch.py` uses only a localhost fake HTTP server
to check request repair and capability caching. Its native actor case writes one
file in a private temporary workspace through the actual filesystem tool, recovers
from HTTP 503 and a tool-free recovery response, and checks completion without
user input. It contacts no live provider.
