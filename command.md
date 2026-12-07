Syntax — a custom command is one markdown file in `$FX_HOME/commands`, named after the slash command it creates.

 File

`$FX_HOME/commands/review.md` → `/review`

The file name must be 1 to 64 ASCII letters, digits, `-`, or `_`. No dots, slashes, `.` or `..`. Built-in names such as `statusline.md` are skipped with a warning; built-ins always win.

Body

The whole file becomes the prompt. Only UTF-8 files are accepted, capped at 256 KiB. The first non-empty line, with leading `#`, `*`, `-`, and spaces removed, becomes the description shown in `/` completion.

Placeholders

| Token         | Expands to                                         |
| ------------- | -------------------------------------------------- |
| `$@`          | Everything typed after the command name            |
| `$1`, `$2`, … | The first, second, … whitespace-separated argument |
| `$NAME`       | Left literal when not a recognised placeholder     |

If the file has no placeholder and you type arguments, the arguments are appended after a blank line.

Considerations:

- This is a forked source code and I will sync fork with upstream so the implementation of custom command should self-contained and minimize the sync fork conflict.
