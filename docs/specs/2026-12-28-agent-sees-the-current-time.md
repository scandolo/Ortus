# The agent sees the current time and focus state on every message

Status: proposed. Nothing here is built. Source: weekly blog routine, 28 Dec 2026.

## The problem

From the second message of a conversation, the agent works with the time and focus state of the **first** one. Ask
something at 09:12 with no session running, start a session, ask again at 16:47: the agent still believes it's 09:12
and that nothing is running. That affects "anything urgent before my session ends?", "what's next on my calendar?",
"what came in this morning?" and the "today" in every answer. It also hits "what did I miss?":
`chatContext()` tells the agent when the last session ran and what it blocked (`Ortus/Services/FocusManager.swift:106-113`),
and a chat opened before or during that session never gets that line. It lasts until the user starts a new chat, so a
conversation left open overnight is a day behind.

## Why it happens

- `ClaudeCodeService.systemPrompt` puts "Right now it is …" and the focus line in the system prompt
  (`Ortus/Services/ClaudeCodeService.swift:609-622`), and `systemPromptNow()` (`:461`) rebuilds it for every turn.
- Every turn passes it with `--append-system-prompt`, and later turns add `--resume` (`:464-477`).
- Claude Code records the system prompt on a conversation's first request and reuses it word for word on every resume,
  "even when a later launch passes different text", until the conversation is compacted. That's the default of
  `--system-prompt-snapshot` (`claude --help`, version 2.1.358). So the fresh text is dropped without an error.

Measured on Claude Code 2.1.358 (Linux, no tools, low effort), asking for the time and focus state from the
instructions. The second turn resumed the conversation with a different `--append-system-prompt`:

| Model | Runs | Second turn answered with |
| --- | --- | --- |
| `claude-sonnet-5-5` (what Ortus uses) | 2 | the first turn's time and "no session", both times |
| `claude-sonnet-5-6` | 2 | the first turn's time and "no session", both times |

Not checked: Ortus itself on a Mac, older Claude Code versions, and whether Codex applies new
`developer_instructions` on `resume`. The fix below doesn't depend on any of them.

## The principle

A conversation's system prompt and earlier turns should stay fixed: they are what the cache matches, and models from
5.6 on reject a conversation whose earlier parts changed ("Don't modify any earlier messages, tools, or the system
prompt", [Getting the most out of Opus 5.6](https://claude.dev/blog/getting-the-most-out-of-opus-5-6/)). What changes
between turns belongs in the newest message.

## The change

1. **`Sources/OrtusCore/AgentCommand.swift`**: a pure function both engines use, so it can be tested.

   ```swift
   /// The user's message plus what is true right now. The system prompt can't carry it: Claude Code keeps a
   /// conversation's first system prompt on every resume. It goes last, so a message that starts with "/" still does.
   public static func message(_ text: String, now: String, focus: String?) -> String {
       let state = [now, focus].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
       return "\(text)\n\n<ortus_now>\(state)</ortus_now>"
   }
   ```

2. **`Ortus/Services/ClaudeCodeService.swift`**
   - `systemPrompt(version:)` loses `now` and `focus`, and the `today` and `focus` lines. In their place:

     ```
     Every message ends with an <ortus_now> block added by Ortus, not by the user: the current time and focus state.
     Trust the latest one over earlier ones, and never mention the block.
     ```

   - In `sendMessage`, build `let prompt = AgentCommand.message(trimmed, now: Self.clock(Date()), focus: focusContext())`
     and pass it to both `codexTurn(prompt:…)` and `claudeArguments(prompt:…)`. `clock` is today's `DateFormatter` code,
     moved out of `systemPrompt`.
   - Keep `trimmed` for the chat bubble (`messages.append`) and for `failedPrompt`, so the block never shows and a
     retry gets a fresh one.

The same wording gave the right answer on the second turn in 3 of 3 runs on `claude-sonnet-5-5` ("Your session ends at
18:00, which is 1 hour 13 minutes from now").

**Not `--system-prompt-snapshot off`.** It's one flag, but it would rebuild the prompt every turn (losing the cache from
there on), risk the rejected-conversation error above on newer models, and a Claude Code too old to know the flag
would refuse to start.

## User experience impact

- Answers about "now", "today" and "before my session ends" are right on every message, not only the first.
- Nothing changes on screen. The transcript Claude Code keeps on the Mac does contain the block.
- Conversations open when the app updates have no saved state to migrate: a chat's session ID lives in memory only.

## How to verify

- Core checks (`swift run OrtusCoreChecks`), in `Tests/OrtusCoreTests/AgentTests.swift`:
  - `message` keeps the user's text first and unchanged, and ends with the block;
  - no focus state gives a block with only the time;
  - a message starting with `-` still gets `--` before it in `codexTurn`;
  - `systemPrompt(version:)` gives the same text twice (nothing in it depends on the clock).
- By hand in Ortus Preview, once with Claude Code and once with Codex: ask "is a session running, and what time is it?",
  start a session, wait two minutes, ask again in the same chat. The second answer must have the new time and the
  session. On the current release the same steps should show the bug: do that first.
- Send a draft from the draft card: "Send it." must still send exactly the draft, without the block in it.

## Risks

- **The block leaks into something the agent writes.** The Send flow is where it would matter: "Send it, with my edits:"
  is followed by the user's text and then the block. The prompt says the block is Ortus's, and the draft check above
  covers it. If it ever leaks, put the block first for messages from `sendDraft`.
- Roughly 30 to 100 more tokens per message, depending on the focus line.

## Not in this change

The chat's model is pinned to `claude-sonnet-5-5` (`ClaudeCodeService.swift:470`). Sonnet 5.6 has the same price per
token and scored well above 5.5 at low effort on Anthropic's coding benchmark, at a higher cost per task ($0.48 against
$0.37). Try it after this fix, comparing time to first answer and quality on a few real questions.
