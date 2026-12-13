# Interactive commands in the Python kernel

Use `await sh.start(cmd, cwd=None, tty=True)` when a command needs input after
it starts. Keep the returned object in a variable to continue the conversation
in a later cell of the same kernel.

```python
# Cell 1
proc = await sh.start("printf 'Name? '; read name; echo Hello, \"$name\"")
print(await proc.read(timeout=3))  # Name?
```

```python
# Cell 2
await proc.write("Pylon\n")
status = await proc.wait(timeout=3)
while not proc.eof:
    print(await proc.read(), end="")
print("exit", status)
```

The default is a real 80×24 controlling PTY. Terminal echo, control characters,
color codes and CRLF line endings can appear in the output. For a line-oriented
program that needs plain pipes, pass `tty=False`. Use unbuffered output in the
child if it holds back prompts on pipes. Both modes merge stdout and stderr.

| Operation | Behavior |
| --- | --- |
| `await proc.read(timeout=1.0, max_chars=16384)` | Consume up to `max_chars` of available UTF-8 text. Returns `""` on timeout or drained EOF. Use `timeout=0` to poll. |
| `await proc.write(data, timeout=5.0)` | Send a string as UTF-8 or send bytes unchanged. Include the newline yourself. Returns bytes sent. A timeout reports how many bytes were sent. |
| `await proc.wait(timeout=30.0)` | Return the exit status after output collection. A negative value identifies a signal. A timeout raises `TimeoutError` and leaves the process running. |
| `await proc.terminate()` | Signal the process group with TERM, then KILL after 0.3 seconds if needed. Return the exit status. Remaining output is still readable. |
| `proc.pid`, `proc.returncode`, `proc.eof` | Group leader PID, exit status (`None` while running), and whether collection has ended and all text was consumed. |

Timeouts are finite, nonnegative seconds. Read promptly during long runs.
The kernel drains output between cells and keeps the latest 1,048,576 unread
characters per terminal. When older text is lost the next read reports the
number of dropped characters. For a long unattended job with a log, use `sh.bg`.

## Permissions and lifetime

The daemon checks `sh.start` before the worker starts `/bin/sh -c`. The working
directory defaults to the workspace and must resolve inside it. The command
inherits the kernel's sandbox. Plan mode permits only sandboxed execution with
the workspace read-only. There is no escalation parameter. A failed PTY
allocation raises an error and never retries outside the sandbox.

Call `await proc.terminate()` when finished with a running command, including
after a timeout if you no longer need it. Kernel shutdown stops active groups.
A separate pipe watcher kills the command group if the worker is forcibly
stopped. Jobs that deliberately detach into another session can outlive a
process group. Snapshots skip terminal handles and variables containing them.
Start a new command after a kernel restart or sandbox profile change.
