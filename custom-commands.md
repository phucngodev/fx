Syntax — a custom command is one markdown file in `$FX_HOME/commands`, named after the slash command it creates.

With your current `FX_HOME=~/.fx/agent`, the folder is `~/.fx/agent/commands`. With the default profile it is `~/.fx/commands`.

 File

`~/.fx/agent/commands/review.md` → `/review`

The file name must be 1 to 64 ASCII letters, digits, `-`, or `_`. No dots, slashes, `.` or `..`. Built-in names such as `statusline.md` are skipped with a warning; built-ins always win.

Body

The whole file becomes the prompt. Only UTF-8 files are accepted, capped at 256 KiB. The first non-empty line, with leading `#`, `*`, `-`, and spaces removed, becomes the description shown in `/` completion and `/help`.

Placeholders

| Token         | Expands to                                         |
| ------------- | -------------------------------------------------- |
| `$ARGUMENTS`  | Everything typed after the command name            |
| `$@`          | The same full argument string                      |
| `$1`, `$2`, … | The first, second, … whitespace-separated argument |
| `$NAME`       | Left literal when not a recognised placeholder     |

If the file has no placeholder and you type arguments, the arguments are appended after a blank line.

```markdown
# Review helper

Review $1 with attention to $ARGUMENTS.
Also listed: $@
Keep $OTHER literal.
Typing /review focus on auth submits:

# Review helper

Review focus with attention to focus on auth.
Also listed: focus on auth
Keep $OTHER literal.
Lifecycle
Custom commands are loaded once at startup. Editing a command file needs a restart. They appear in /, Tab completion, and /help under General. They work in the chat composer only, not in fx ask, ACP, or libfx, and cannot be bound to a keyboard shortcut.
```
