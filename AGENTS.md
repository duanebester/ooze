# Ooze

Ooze is a small Linux image that boots into an agent. See README.md for what it does.

- `app/src/oozed.zig` runs the agent loop as root, with `model.zig` (the HTTP request) and
  `session.zig` (the saved conversation). `command.zig` runs approved commands, and `pin.zig` keeps
  the pinned screen up to date on its own thread.
- `app/src/shell.zig` draws the screen with Gooey. It holds no saved state.
- `app/src/protocol.zig` is everything the two agree on.
- `buildroot/` assembles the image. `app/build.zig.zon` and `buildroot/package/gooey/` pin the same
  Gooey commit; change them together.

## Commands

- `./build.sh` runs the tests and style checks, then builds the image. It needs Docker.
- `./run.sh` boots the image in QEMU. Start `./mock-model.py` or `./model.sh` first.
- `zig build test` in `app/` runs only the tests and style checks. It needs Linux.

## Security rules

- Only root can reach oozed's sockets, the saved conversation and the saved pin. Commands run as
  `agent`.
- No command runs before the person approves it, and the panel shows exactly what will run.
- Approving a pin approves repeating that exact command, and the panel says so. Any other command
  needs a new approval.
- A command's output reaches a pinned screen only as quoted text or a plain number.
- The shell draws the approval panel itself, outside the model's answer.

## Style

Ooze follows Gooey's engineering style, which adapts TigerStyle:
<https://github.com/duanebester/gooey/blob/main/CLAUDE.md>. Safety comes first, then performance,
then developer experience. The rules that come up most here:

- **Memory:** reserve it at startup. oozed serves each request from one fixed buffer, and the
  shell declares its Gooey limits at compile time. When a buffer is full, fail with an error that
  names the limit.
- **Limits:** bound every loop, buffer, retry and message with a named constant. Put units and
  qualifiers last: `command_bytes_max`, `attempt_count_max`.
- **Assertions:** average at least two per function. Assert arguments, invariants and results, one
  property per assertion. Assertions are for programmer errors; anything the model, the network,
  the disk or a command can cause is an error to handle.
- **Errors:** handle every one. `catch unreachable` needs a comment that proves it.
- **Functions:** at most 70 lines, no recursion. Keep control flow in the parent.
- **Names:** `snake_case` functions, no abbreviations. Use sized integers such as `u32` except
  where Zig requires `usize`.
- **Comments:** say why, in sentences.
- **Tests:** try each limit exactly and one past it, and every way the input can be malformed.
- **Formatting:** `zig fmt` and at most 100 columns.

`zig build test` enforces formatting, line length and function length.

### Exceptions

- `std.Io` allocates two small tasks and one argument list per request, and has no way to reserve
  them. See the top of `oozed.zig`.
- An approved command has no time limit, because the person can always stop it. Its output is
  limited. A pinned command has a time limit, because nobody watches it.
- `src/prompt.md` is model input, so its lines are not wrapped.
- `mock-model.py` is Python, and `build.sh`, `run.sh` and `model.sh` are shell scripts, where
  Gooey prefers Zig.
