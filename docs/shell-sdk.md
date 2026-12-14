# Bash jobs in the Python kernel

`rlm.bash(command, persistent=False)` starts a command immediately. It is safe to save the handle in a variable and continue in another cell of the same kernel. The command runs in a new non-interactive Bash process. Standard input is closed. Standard output and standard error share one stream.

```python
result = await rlm.bash("git status --short")
if result.running:
    job = result.handle
    print(job.pid, result.output)
else:
    print(result.exit_code, result.output, result.duration)
```

A nonzero exit is a result. Permission failures and process startup errors raise exceptions. Each launch goes through the existing `sh.start` hook and permission check with the exact command and current directory. The directory must be inside the workspace. Child processes inherit the worker's sandbox. Bash handles cannot request escalation. Use `sh.start(..., tty=True)` for interactive input or `sh.run(..., timeout=...)` for a hard execution deadline and separate stdout and stderr.

## Background work

```python
job = rlm.bash("python -m unittest discover")
print(job.pid, job.running)
print(job.tail(10))
```

- `job.output()` returns the current combined text. `job.tail(n=50)` returns its last lines. Reads preserve the buffer. Large outputs keep the first 512 KiB and last 1536 KiB with an omission marker.
- `job.poll()` returns `None` until the foreground command completes and a `BashResult` afterwards. Its `exit_code`, `output` and `duration` in seconds stay available on subsequent reads.
- `job.kill(sig=signal.SIGTERM, grace=5.0)` signals the command's process group. A terminating signal escalates to a group kill if the job outlives the grace period.
- Interrupting an immediate `await rlm.bash(...)` cancels its group. Reading the handle's PID, running state or output first releases that ownership. Cancelling a later wait leaves the background job alive.

For an ordinary command ending in `&`, `await job` and `job.poll()` capture the foreground result. The shell waits for its background jobs, so `job.running` can still be true. Use `job.output()` or `job.tail()` to read later output, including from an exit trap. Use `job.kill()` to stop remaining work. An explicit `exit` or `exec` can end the shell early. Persistent commands wait for background jobs before reporting their result.

In a saved root session, awaiting a slow command yields a `BashSnapshot` after a bounded wait. Its output and timestamp describe that instant. Its `handle`, `running`, `poll()`, `exit_code`, `tail()` and a new `await` track the live command. A quiet session waits 30 seconds. With 3, 6, 12 or 16 other jobs and active direct children the window drops to 10, 4, 2 or 1 second. Set a positive `PYLON_BASH_AWAIT_TIMEOUT_MS` in the kernel to override the window. The Prime environment spelling `PRIME_AGENT_BASH_AWAIT_TIMEOUT_MS` also works. This changes only the wait. No command deadline is implied.

When a detached command completes after its creating cell, Pylon queues one `bash-done` notice with its PID, command, status and output tail. An idle root can start a model turn. The wake contains a request to read the inbox, keeping command output out of the prompt. Use the message as diagnostic data.

```python
mail = await rlm.inbox.read(inbox_class="bash-done", sender=str(job.pid))
result = job.poll()
```

Awaiting or reading a finished result consumes the completion and withdraws its unread notice. A child agent, a Factory driver or an ephemeral daemon has no root inbox wake for its own Bash jobs. In those contexts an await waits for completion.

## Surviving a restart

```python
job = rlm.bash("python -m unittest discover", persistent=True)
print(job.pid)
# In a later kernel attached to this saved session
for job in rlm.persistent_shells():
    print(job.pid, job.command, job.running, job.tail(8))
```

Persistence is available to saved root sessions on POSIX. Each job is independent. Shell variables and directory changes do not carry over to the next command. A persistent group runs until it exits or is explicitly stopped, even when its kernel or daemon stops. Cancelling an await leaves it running.

The kernel stores the launch record, combined log and exit status under the session's `bash` artifact directory. Disk logs can grow for the duration of the command. The next `rlm.persistent_shells()` or `rlm.bash(...)` reconnects to surviving jobs and surfaces offline completions. Reconnection checks the process start identity before signalling a PID. A process killed before it could publish an exit status reports `-1`. Reading the final result or successfully publishing the notification retires the disk record. A live handle is never pickled into a kernel snapshot.
