# Integrating a forked FX with Code's `cde` protocol

This guide explains how an agent such as a forked FX can report its activity to Code. No plugin or hook is required: Code exposes a private Unix socket and a small `cde` helper that writes events to it.

`cde` is a **status channel**, not a terminal I/O channel. Events update Code's sidebar indicators, unread badges, desktop notifications, and Dock badge. They do not print text into the terminal pane.

Source references in this guide point at the current checkout:

- `docs/agent-protocol.md`
- `internal/agent/event.go`
- `internal/agent/cde.go`
- `internal/agent/socket.go`
- `internal/agent/store.go`
- `internal/agent/adapter.go`
- `internal/agent/adapters.go`
- `internal/app/app.go`
- `cmd/cde/main.go`

## Short answer

Yes, another program can write to Code's agent socket. Any process running as the same user can connect to the Unix socket and append newline-delimited JSON events. The program must know the terminal's `surfaceID`; events for a closed or unknown terminal are dropped.

There are two ways to send events:

1. Call the `cde` helper, preferably via `$CODE_CDE`.
2. Write a JSON line directly to `$CODE_SOCKET`.

For most agents, option 1 is simpler. Option 2 is useful if the forked FX wants no subprocess dependency.

## How Code wires this up

On startup, `App` creates a listener at `~/.config/code/agent.<pid>.sock` (or under `$XDG_CONFIG_HOME/code`) and chmods it `0600` (`internal/app/app.go:176-181`, `internal/agent/socket.go:108-130`). The socket path is exported to each terminal as `CODE_SOCKET`.

`main.go` checks whether it was invoked as `cde` before starting the app. If so, it runs `agent.RunCde(...)` and exits. Inside a Code terminal, the app binary itself is the helper, and `CODE_CDE` points at it (`docs/agent-protocol.md:8-14`, `cmd/cde/main.go:17-19`).

`cde` is not installed on `PATH` by default. Code's shim installer only writes shims for adapters that need launch rewriting, and none of the current adapters do (`internal/agent/launch.go:132-137`). Use `"$CODE_CDE"`, or build the standalone helper outside Code.

## Environment provided to agents

`App.agentEnvFor` sets these variables on every terminal, including the right-panel agent (`internal/app/app.go:499-508`). The names are defined in `internal/agent/adapter.go:13-25`.

| Variable | Meaning | Notes |
| --- | --- | --- |
| `CODE_SURFACE_ID` | Stable id of the terminal | Required for routing. Events without a live surface are dropped. |
| `CODE_WORKSPACE_ID` | Id of the workspace owning the terminal | Optional, but a mismatch with the real workspace causes a drop. |
| `CODE_SOCKET` | Exact Unix socket path | Write JSON lines here for direct socket access. |
| `CODE_CDE` | Path to the app binary invoked as `cde` | Use this to call the helper inside Code. |
| `PWD` / process cwd | Sender's directory | `cde event` uses `os.Getwd()` when available; direct writers must set `cwd` themselves. |

If the forked FX daemonizes or clears its environment, capture these values at startup and keep them. A process started outside the pane cannot reliably guess its `surfaceID`.

## Option 1: call `cde event`

Usage (`internal/agent/cde.go:16-24`):

```text
cde event <kind> [--agent NAME] [--session ID] [--detail TEXT]
                 [--cwd PATH] [--surface UUID] [--workspace UUID]
```

Inside a Code terminal, call the exported binary:

```sh
"$CODE_CDE" event sessionStarted --agent fx --session "$FX_SESSION_ID"
"$CODE_CDE" event turnStarted    --agent fx --session "$FX_SESSION_ID"
"$CODE_CDE" event working        --agent fx --session "$FX_SESSION_ID" --detail "Reading src/main.go"
"$CODE_CDE" event needsInput     --agent fx --session "$FX_SESSION_ID" --detail "Approve this command?"
"$CODE_CDE" event turnEnded      --agent fx --session "$FX_SESSION_ID" --detail "Done"
"$CODE_CDE" event sessionEnded   --agent fx --session "$FX_SESSION_ID"
```

`cde event` fills in several fields automatically (`internal/agent/cde.go:180-225`):

- `surfaceID` from `CODE_SURFACE_ID` unless `--surface` is given.
- `workspaceID` from `CODE_WORKSPACE_ID` unless `--workspace` is given.
- `cwd` from `os.Getwd()` unless `--cwd` is given.
- `at` from `time.Now()`.
- `v` (version) as `1`.

Flags must be in name/value pairs. An unknown flag, a missing value, or an invalid kind makes the helper silently send nothing. `cde event` exits `0` in those cases by design, so validate arguments in the caller (`internal/agent/cde.go:79-85`).

Outside Code, build the standalone helper and pass the surface explicitly:

```sh
go build -o cde ./cmd/cde
cde event working --agent fx --surface "$SURFACE_ID" --workspace "$WORKSPACE_ID" --detail "Working"
cde ping
```

`cde ping` prints the resolved socket path and tests the connection with a 250 ms timeout.

## Option 2: write the socket directly

The listener reads newline-delimited JSON from each connection. There is no response or acknowledgment: write one line and close, or write several lines and then close (`internal/agent/socket.go:175-201`).

Example event line:

```json
{"v":1,"agent":"fx","kind":"working","sessionID":"s-1","surfaceID":"term-uuid","workspaceID":"ws-uuid","cwd":"/Users/me/project","at":"2026-11-27T12:00:00Z","detail":"Reading src/main.go"}
```

Minimal Go implementation:

```go
type Event struct {
	Version     int       `json:"v"`
	Agent       string    `json:"agent"`
	Kind        string    `json:"kind"`
	SessionID   string    `json:"sessionID,omitempty"`
	SurfaceID   string    `json:"surfaceID,omitempty"`
	WorkspaceID string    `json:"workspaceID,omitempty"`
	Cwd         string    `json:"cwd,omitempty"`
	At          time.Time `json:"at"`
	Detail      string    `json:"detail,omitempty"`
}

func report(sessionID, kind, detail string) error {
	e := Event{
		Version:     1,
		Agent:       "fx",
		Kind:        kind,
		SessionID:   sessionID,
		SurfaceID:   os.Getenv("CODE_SURFACE_ID"),
		WorkspaceID: os.Getenv("CODE_WORKSPACE_ID"),
		At:          time.Now().UTC(),
		Detail:      detail,
	}
	if cwd, err := os.Getwd(); err == nil {
		e.Cwd = cwd
	}

	line, err := json.Marshal(e)
	if err != nil {
		return err
	}
	line = append(line, '\n')

	conn, err := net.DialTimeout("unix", os.Getenv("CODE_SOCKET"), 250*time.Millisecond)
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetWriteDeadline(time.Now().Add(250 * time.Millisecond))
	_, err = conn.Write(line)
	return err
}
```

If `CODE_SOCKET` is unset, `cde` falls back to `$CODE_SOCKET_DIR`, then the default config directory, and picks the newest `agent.<pid>.sock` whose PID is still alive (`internal/agent/cde.go:168-178`, `internal/agent/socket.go:27-55`). Using the standalone `cde` helper avoids reimplementing that discovery.

### Socket discovery algorithm

To mirror Code's fallback behavior:

1. List the directory from `CODE_SOCKET_DIR`, or `$XDG_CONFIG_HOME/code`, or `~/.config/code`.
2. Keep files named `agent.<pid>.sock` where `<pid>` is an integer.
3. Drop entries whose pid is no longer running.
4. Choose the remaining file with the newest modification time.

## Event format

The wire format is one JSON object per line. Field names are case-sensitive and come from `internal/agent/event.go:12-34`.

| JSON field | Go type | Notes |
| --- | --- | --- |
| `v` | int | Protocol version. Omitted means `1`. |
| `agent` | string | Display label. Use `"fx"` to match Code's existing adapter. |
| `kind` | string | Required. Must be one of the exact kinds below. |
| `sessionID` | string | Identifies the agent session. |
| `surfaceID` | string | Terminal id. Required in practice; unknown ids are dropped. |
| `workspaceID` | string | Optional; mismatch with the terminal's workspace is dropped. |
| `cwd` | string | Where the sender is running. Does not change the sidebar directory once the shell has reported one. |
| `at` | RFC3339 string | Event time. Used for ordering. |
| `detail` | string | Short message; meaning depends on `kind`. |

Use RFC3339/RFC3339Nano for `at`. Numeric epochs are not parsed as event time; Code substitutes `time.Now()` (`internal/agent/event.go:89-103`).

Unknown fields are ignored. Unknown `kind` values are converted to `unknown` and dropped (`internal/agent/event.go:75-79`, `internal/agent/store.go:152-154`).

## Event kinds and lifecycle

Exact kinds (`internal/agent/event.go:39-50`):

- `sessionStarted`
- `turnStarted`
- `working`
- `needsInput`
- `turnEnded`
- `sessionEnded`
- `attention`

Code folds events into one session per surface (`internal/agent/store.go:150-205`):

| Kind | Effect |
| --- | --- |
| `sessionStarted` | Creates or restates a session. With the same session id while live, keeps the current detail. |
| `turnStarted`, `working` | State becomes **working**; clears a previous “finished unseen” mark. |
| `needsInput` | State becomes **waiting**, the strongest indicator, with an unread alert. |
| `turnEnded` | State becomes **idle**; marked “finished unseen” if the pane was not visible. |
| `sessionEnded` | State becomes **ended**; no indicator. |
| `attention` | Sets an unread attention message without changing working/waiting state. |

Indicator priority is waiting > working > finished-unseen (`internal/agent/store.go:67-99`, `internal/agent/store.go:366-386`).

`detail` is interpreted by kind:

- `working`: tool or action currently running.
- `needsInput`: prompt or reason the user must respond.
- `turnEnded`: last or final message.
- `attention`: message the user has not seen.

The forked FX sends the first line of a finished answer as `turnEnded.detail`,
up to 200 bytes, so Code's notification says what the turn did. That line,
the working directory, the session id, and tool names are the only content it
sends; prompts, code, file contents, tool output, and credentials stay out.
Every socket write has a deadline. A Code process that accepts but stops
reading cannot block the session, and exit drops queued status events rather
than wait.

Keep `detail` short. Code folds it onto one line, and `cde` summarizes detail when an event would exceed the 64 KiB line cap (`internal/agent/adapter.go:143-151`, `internal/agent/cde.go:153-158`).

## Validation, ordering, and failure behavior

- Lines are capped at 64 KiB by the listener. Longer lines are dropped and logged (`internal/agent/socket.go:17-19`).
- Events for a surface that is not currently open are dropped (`internal/app/app.go:619-622`, `internal/agent/store.go:156-158`).
- If `workspaceID` is present and the surface belongs to a different workspace, the event is dropped (`internal/app/app.go:624-630`).
- Code drops events whose `at` is earlier than the session's last update, except for a live `sessionStarted` restatement (`internal/agent/store.go:165-174`). Send monotonically increasing timestamps.
- The socket is chmod `0600`, so only the same OS user can connect. There is no other authentication.
- `cde event` is fire-and-forget: bad flags, unknown kinds, and a missing Code all silently result in no event. Check connectivity separately with `cde ping` if needed.
- `agent` is primarily a display label. Use `"fx"` so Code uses the existing FX adapter label. Do not use `cde hook fx` for reporting: `fxAdapter` has no hook translator, so that subcommand reads stdin and sends nothing (`internal/agent/adapters.go:131-137`).

## Recommended FX lifecycle

1. On startup in a Code pane, save `CODE_SURFACE_ID`, `CODE_WORKSPACE_ID`, `CODE_SOCKET`, and `CODE_CDE` before daemonizing or clearing the environment.
2. Send `sessionStarted` with the FX session id.
3. On each prompt, send `turnStarted`, then `working` updates with short details.
4. When FX needs user confirmation, send `needsInput`.
5. On completion, send `turnEnded` with a one-line summary.
6. On exit, send `sessionEnded`.
7. Optionally send `attention` for a message that should create an unread alert.

The existing test `internal/agent/cde_test.go:21-43` demonstrates a `cde event working` call reaching a listener and being parsed into an `Event`.
