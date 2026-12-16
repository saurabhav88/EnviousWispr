"""#2885: hand a RUNNING dev build a file for Transcribe a File without the screen.

The dev build (DEBUG only; `Sources/EnviousWisprAppKit/App/DebugImportDoor.swift`)
listens for one distributed notification naming it by PID and per-launch id. It runs
the wizard's own steps with whatever Settings hold and replies twice: `accepted`
(or `busy`/`malformed`/`wrongLaunch`/`duplicate`) and then a terminal status with the
History row id. Nothing is activated and nothing is typed, so the founder keeps his
keyboard and mouse.

Every dev build shares one bundle id, so the caller names the PID. The door answers only
its own PID and only a `transcribe` carrying the launch id it handed out to `discover`,
and every reply names the answering process's executable; with `worktree` given, that
executable is validated, so the build validated is the build handed the file whatever
happened to the PID in between.

    from import_door import transcribe_file_backend
    reply = transcribe_file_backend(pid, "/abs/clip.m4a", timeout=600,
                                    worktree="/Users/x/EnviousWispr-feature")
    reply["status"]   # finished | refused | superseded | timeout | busy ...
    reply["history"]  # the row's UUID when status is finished/refused
    reply["saved"]    # "true" when the row was written; validate the JSON yourself
"""
import os
import time
import uuid

import objc
from Foundation import (NSDate, NSDistributedNotificationCenter, NSObject, NSRunLoop)

from instance_guard import running_enviouswispr_instances

REQUEST_NAME = "com.enviouswispr.dev.import.request"
REPLY_NAME = "com.enviouswispr.dev.import.reply"
TERMINAL = {"chosen", "finished", "refused", "superseded", "timeout", "unexpected", "cancelled"}
REFUSALS = {"busy", "malformed", "wrongLaunch", "duplicate"}


class _Replies(NSObject):
    """Collects every reply the door posts, as plain dicts, in arrival order."""

    def init(self):
        self = objc.super(_Replies, self).init()
        if self is None:
            return None
        self.rows = []
        return self

    def onReply_(self, note):
        info = note.userInfo() or {}
        row = {str(k): str(v) for k, v in info.items()}
        row["_at"] = time.time()
        self.rows.append(row)


def _center():
    return NSDistributedNotificationCenter.defaultCenter()


def _post(info):
    _center().postNotificationName_object_userInfo_deliverImmediately_(
        REQUEST_NAME, None, info, True)


def _pump(seconds):
    NSRunLoop.currentRunLoop().runUntilDate_(
        NSDate.dateWithTimeIntervalSinceNow_(seconds))


def _wait(observer, request, statuses, timeout, echo):
    """The first reply for `request` whose status is in `statuses`, or None."""
    seen = 0
    deadline = time.time() + timeout
    while True:
        for row in observer.rows[seen:]:
            seen += 1
            if row.get("request") != request:
                continue
            if echo and not row.get("_echoed"):
                row["_echoed"] = True
                fields = " ".join(f"{k}={row[k]}" for k in sorted(row)
                                  if not k.startswith("_"))
                print(f"  door: {fields}")
            if row.get("status") in statuses:
                return row
        if time.time() >= deadline:
            return None
        _pump(0.1)


def _instance_executable(pid):
    """The executable of `pid` if it is a running EnviousWispr, else None. A convenience
    for a readable error BEFORE posting; the binding check is the door's own answer."""
    return running_enviouswispr_instances().get(str(pid))


def resolve_pid(worktree):
    """The one running dev app built from `worktree`, or a RuntimeError naming every
    running instance. REFUSES rather than picks when the count is not exactly one."""
    root = os.path.abspath(os.path.expanduser(worktree)) + "/"
    instances = running_enviouswispr_instances()
    mine = {p: e for p, e in instances.items() if e.startswith(root)}
    if len(mine) != 1:
        rows = "\n".join(f"    {p}  {e}" for p, e in sorted(instances.items()))
        raise RuntimeError(
            f"need exactly one running EnviousWispr built under {root}; found "
            f"{len(mine)} of {len(instances)} running:\n{rows}")
    return int(next(iter(mine)))


def transcribe_file_backend(pid, path, timeout=900, worktree=None, echo=True, choose_only=False):
    """Hand `path` to the dev app with process id `pid` and wait for its terminal reply.

    Returns the reply dict. A refusal (`busy`, `malformed`, `wrongLaunch`, `duplicate`)
    is returned as-is with no wait; a RuntimeError names a door that never answered
    (a Release build, a wrong PID, or a build without #2885).
    `choose_only` (#5414) leaves the file on the Upload step for the caller to drive the
    wizard's own buttons; the terminal status is then `chosen` or `refused`.
    """
    pid = str(int(pid))
    path = os.path.abspath(os.path.expanduser(path))
    if not os.path.isfile(path):
        raise RuntimeError(f"not a file: {path}")
    exe = _instance_executable(pid)
    if exe is None:
        instances = running_enviouswispr_instances()
        rows = "\n".join(f"    {p}  {e}" for p, e in sorted(instances.items()))
        raise RuntimeError(f"pid {pid} is not a running EnviousWispr; running:\n{rows}")
    root = None if worktree is None else os.path.abspath(os.path.expanduser(worktree)) + "/"
    if root is not None and not exe.startswith(root):
        raise RuntimeError(f"pid {pid} runs {exe}, not a build under {root}")

    observer = _Replies.alloc().init()
    # Registered BEFORE the first post: a reply that lands before the observer exists is
    # lost, and the door answers `discover` at once.
    _center().addObserver_selector_name_object_(observer, "onReply:", REPLY_NAME, None)
    try:
        discover = str(uuid.uuid4())
        _post({"kind": "discover", "pid": pid, "request": discover})
        # Up to 15 s: with Ollama selected the door probes the daemon first, the way the
        # screen does on appear.
        alive = _wait(observer, discover, {"alive"}, 15.0, echo)
        if alive is None:
            raise RuntimeError(
                f"pid {pid} ({exe}) did not answer discover in 15 s: "
                "is it a DEBUG build carrying #2885's door?")
        launch = alive["launch"]
        # The binding check. The reply names the executable of the process that ANSWERED,
        # and `launch` names that same process for the transcribe below, so the build
        # validated here is the build handed the file, whatever happened to the PID in
        # between (reuse of any timing). No process-table snapshot can say that; only the
        # answering process can.
        answered = alive.get("executable", "")
        if not answered.endswith(".app/Contents/MacOS/EnviousWispr"):
            raise RuntimeError(f"pid {pid} answered discover with an unexpected executable "
                               f"{answered!r}; refusing to hand it a file")
        if root is not None and not answered.startswith(root):
            raise RuntimeError(f"the process that answered discover on pid {pid} runs "
                               f"{answered}, not a build under {root}; refusing")

        request = str(uuid.uuid4())
        # The door parses a Double; a fraction is kept (a `0.5` must not become `"0"`,
        # which the door refuses as malformed).
        _post({"kind": "choose" if choose_only else "transcribe", "pid": pid, "launch": launch, "request": request,
               "path": path, "timeout": repr(float(timeout))})
        # A refusal can be a busy/malformed one OR a `refused` raised before any file is
        # chosen (the screen's polish gate, #2885 round 4): both come instead of
        # `accepted`, so both are terminal here. Found live: the first version waited only
        # for the busy family and timed out on a `polishNotReady` refusal.
        # The door's own deadline bounds this: a probe that outlives the request's timeout
        # is answered `timeout reason=probe`, so waiting the full window can never hang.
        first = _wait(observer, request, REFUSALS | TERMINAL | {"accepted"}, timeout + 15, echo)
        if first is None:
            raise RuntimeError(
                f"pid {pid} did not answer the transcribe request within {timeout + 15:.0f} s")
        if first["status"] != "accepted":
            return first
        final = _wait(observer, request, TERMINAL, timeout + 15, echo)
        if final is None:
            raise RuntimeError(
                f"pid {pid} accepted request {request} but sent no terminal reply "
                f"within {timeout + 15:.0f} s")
        return final
    finally:
        _center().removeObserver_(observer)
