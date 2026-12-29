# Aurora OpenCode Lite

Extract the ZIP on Windows x64. Keep the four DLLs beside `Aurora OpenCode Lite.exe` and open the EXE. Press **F1** for a quick reminder of the controls.

## Pick a project

The far-left column lists projects. Click the chevron to show their names, choose a tile to return to a project, or press **Ctrl+1** through **Ctrl+9**. The second column lists that project's chats. Drag its right edge to resize it. **Ctrl+B** hides or shows the chat list.

- Use **+** at the bottom of the project column for a new sandbox. To work on existing files, right-click the column and choose **Add existing folder**.
- Drag projects to reorder them. Right-click a tile to rename it, change its folder or remove it from the list. Changing the folder moves its chats to that folder in Lite. Removing a project leaves the files and saved chats intact.
- Drag a chat to a project to move it, to the top of the list to pin it, or into the conversation to attach a text copy to your draft. Select the archive icon beside the project name to browse archived chats.

On the first normal launch, Lite uses the local Aurora OpenCode Pro project list and layout when available. A dot beside a title marks a linked Pro chat. Opening it makes a separate Lite copy. The Pro files stay unchanged. Both apps work on the same project files, so an approved edit in Lite affects that folder.

Lite follows the selected Pro reply branch. The copy includes visible text, an unsent text draft up to 96 KB and a compatible checklist of up to 16 steps. Check the draft before sending it. Goals, queued work, hidden reasoning, credentials, permissions and image data stay in Pro. A linked thread can be up to 128 MiB. For histories over 2,048 records Lite keeps older tool names and timing, with output excerpts for the most recent 256 records. Manual file import has a 32 MiB limit.

Use the project name menu to search all chats or switch off **Show Pro chats**. **Update** can refresh titles and find new Pro projects. Lite keeps its own names, order and drafts.

## Get connected

1. Open **Settings** with **Ctrl+,**. Choose OpenCode, CommandCode, OpenAI, Local, or enter an OpenAI-compatible base URL. Check the model, enter your API key and save. **Use Pro key** can copy a matching OpenCode or CommandCode credential. A loopback server can use **Allow without key**.
2. Choose **Profile → Test connection**. Select a model in the composer. **Thinking** sets the reasoning effort on supported models.
3. Click the provider status in the title bar for model filtering and tool permissions. Switching projects turns off write and command permissions.

## Work on a project

- Click **Set goal** above the composer to give the chat a standing instruction. Add a request reminder under **… → Reminders**. Turn on **Tools** to let the model inspect project files, recall earlier turns and keep a checklist. File contents and tool results used in a request go to your selected provider.
- Turn on **Plan** and ask for an approach. Click the step count to see the checklist. **Adjust** lets you refine the proposal. **Approve plan** leaves read-only planning and asks the assistant to continue. File changes and commands still need separate approval.
- Enable **Writes** for edits or **Commands** for builds and tests. Inspect the proposed change or command before approving. Commands start in the workspace with your Windows account's permissions and can affect files outside it. Stop cancels a running command. Each command has a maximum runtime of 120 seconds.
- Click a tool summary to see output and checks. **… → Review last change** offers undo for the last direct file change in memory. Use **Checkpoint** before a batch of edits to keep a restore point across restarts. Lite retains up to five points per folder within an 8 MiB limit. It checks that the files still match before restoring. This covers direct Lite edits only. Commands and external changes are outside undo and checkpoints.
- Web searches and page requests show what would be sent to Exa for approval. Deny requests containing sensitive details. Start Lite with `AURORA_WEBSEARCH=off` to remove those tools.

## Keep the conversation moving

| Action | Shortcut or control |
| --- | --- |
| Find any command | Ctrl+K or Ctrl+P |
| New chat · hide or show chats | Ctrl+N · Ctrl+B |
| Find in the open conversation | Ctrl+F, Enter for the next match, ‹ for the previous one, Esc to close |
| Find another conversation | **Search chats** on the left or Ctrl+K → Search chats. Press Enter to open a result. |
| Copy part of a conversation | Drag over the text, then Ctrl+C or right-click → Copy selection |
| Focus the composer · add a line · send | Ctrl+L · Shift+Enter · Enter |
| Attach text or an image | Ctrl+O, drop files in the composer, or paste a screenshot |
| Dictate into the message box | Microphone button or Windows+H where available |
| Queue while a reply is running | Enter, then drag to reorder or use **Manage** |
| Stop a reply | **Stop** or Esc with popups closed |
| Branch, edit an earlier prompt or regenerate | Open the message menu |
| See the latest request size and chat details | Click the context indicator by the model |
| Compare recorded token usage across projects | Profile → Usage across projects |
| Bring a chat over from Pro | Click its linked title or use Ctrl+K → Import a Pro chat |

Find and selection use the displayed message text, including code. With the transcript focused, Ctrl+A selects all message bodies. Use a message’s menu to copy thinking or tool output separately. Ctrl+F in an empty conversation goes to **Search chats**.

A chat can hold 12 follow-ups. A stop, failure, chat switch or restart leaves pending items paused. **Resume** runs the queue separately from the draft. Each run allows up to 12 tool rounds. Use **Continue** to pick up interrupted work. **… → Compact context** shortens future requests and keeps the full local conversation.

Attach up to six files per message, 8 MiB total. Text must be UTF-8 and at most 96,000 bytes. Images can be PNG, JPEG, GIF or WebP up to 5 MiB each. Use a vision-capable model for images. Imported chats copy visible dialogue and tool history. They do not inherit permissions, pending jobs or credentials.

## Local data

Keep `%APPDATA%\AuroraOpenCodeLiteV2` private. It holds settings including saved keys, chats, drafts, tool output, checkpoint contents, linked titles and attachment copies. To use a separate data folder, start Lite with `--state-dir "C:\path\to\folder"`. Isolated folders skip automatic Pro project and credential lookup.
