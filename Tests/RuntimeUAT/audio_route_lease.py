#!/usr/bin/env python3
"""One machine-wide reservation of the shared audio route for UAT harnesses (#4312, #3435 Slice C).

Two harnesses that change the system speakers, microphone, alert device or the app's microphone at
the same time overwrite each other's saved originals: whichever restores last leaves BlackHole
behind (reproduced 2026-12-04, `4312-route-repro.log`). The dev-app lock does not prevent it: it
lets a founder shell through and lets two harnesses of one session through.

    entry = acquire("paste_landing_uat")   # RouteBusy if another process holds it
    try: ... finally: entry.release()      # exactly once; a second release does nothing

    with lease("m5-speed-card"):
        ...

The lease is an exclusive `flock` on one lock file that is never removed or replaced, taken by the
process that changes devices. The kernel drops it when that process exits, SIGKILL included; the
on-disk journals then stay and refuse the next entry until `silent_audio.py restore` replays them.
Entries nest inside one process (refcount), so `AudioRig` can hold the route while the
`AudioRoute` and `AlertSink` it builds take their own entries. The descriptor is close-on-exec, so
an exec'd child (`afplay`) never holds it, except a device switch passed `held_fds()`, which keeps
the route held until it exits. A bare `fork()` while holding it is not supported. The holder label is best effort: it decorates the refusal and never decides
ownership.

This module owns the journal paths, so the list every outermost entry checks has one owner.
PyObjC-free, so `--self-test` runs on the hosted runner (`scripts/ci/fast-checks.sh`).
"""
import contextlib
import fcntl
import os
import pwd
import select
import subprocess
import sys
import tempfile

# The OS account's home, never $HOME: two harnesses of one account with different HOME values
# still switch the same audio devices, so they must meet at one lock (as local-ci-queue.py does).
_ACCOUNT_HOME = pwd.getpwuid(os.getuid()).pw_dir
LOCK_PATH = os.path.join(_ACCOUNT_HOME, "Library/Caches/EnviousWispr/uat-audio-route.lock")
# The journals stay where every earlier harness wrote them (under $HOME), so recovery and older
# checkouts read the same files. A run under a different $HOME does not see them (unchanged).
ROUTE_JOURNAL = os.path.expanduser("~/.ew-uat-audio-restore.json")
ALERT_JOURNAL = os.path.expanduser("~/.ew-uat-alert-restore.json")
SOUNDS_JOURNAL = os.path.expanduser("~/.ew-uat-app-sounds-restore.json")


def journals():
    """Every journal a killed harness can leave; read at call time so self-tests can move them."""
    return (ROUTE_JOURNAL, ALERT_JOURNAL, SOUNDS_JOURNAL)


class RouteBusy(RuntimeError):
    """Another process (or, for an outermost-only entry, this one) holds the audio route."""


def refuse_stale_journal(path):
    """Refuse a setup while a previous run's restore file exists: overwriting it would replace
    the founder's real devices or settings with this run's BlackHole values (#3990)."""
    if os.path.exists(path):
        raise RuntimeError(f"{path} is left from an earlier run that was not put back; run "
                           "`python3 Tests/RuntimeUAT/silent_audio.py restore` first")


_held = {"fd": None, "depth": 0}


def _default_label():
    return os.path.basename(sys.argv[0] or "python")


def _holder(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read().strip()
    except OSError:
        return ""


class Entry:
    """One reference to this process's hold. `release()` drops it exactly once."""

    def __init__(self):
        self.released = False

    def release(self):
        if self.released:
            return
        self.released = True
        _held["depth"] -= 1
        if _held["depth"] == 0:
            fd, _held["fd"] = _held["fd"], None
            try:
                os.ftruncate(fd, 0)
            except OSError:
                pass  # the holder label is diagnostic only
            finally:
                os.close(fd)  # closing the only descriptor drops the flock


def acquire(label=None, *, allow_journals=False, outermost_only=False):
    """Take one entry on the audio route. The first entry in a process takes the lock and, unless
    `allow_journals`, refuses while any journal from a killed run is left. A nested entry only
    counts up; `outermost_only` refuses it instead (recovery must never run inside a live hold).
    Raises RouteBusy when another process holds the route, RuntimeError for a stale journal."""
    label = label or _default_label()
    if _held["depth"]:
        if outermost_only:
            raise RouteBusy(f"this process already holds the audio route; {label} must run on its own")
        _held["depth"] += 1
        return Entry()
    os.makedirs(os.path.dirname(LOCK_PATH), mode=0o700, exist_ok=True)
    try:
        fd = os.open(LOCK_PATH, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    except OSError as error:
        if not os.path.exists(LOCK_PATH):
            raise
        # A lock file that can be read but not written (permissions, read-only volume): an
        # exclusive flock works on a read-only descriptor, so the same lock is still required.
        try:
            fd = os.open(LOCK_PATH, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        except OSError:
            raise error from None
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            holder = _holder(LOCK_PATH) or "another process"
            raise RouteBusy(f"the audio route is held by {holder}; wait for it to finish") from None
        if not allow_journals:
            for path in journals():
                refuse_stale_journal(path)
        try:
            os.ftruncate(fd, 0)
            os.pwrite(fd, f"{label} (PID {os.getpid()})\n".encode(), 0)
        except OSError:
            pass  # the holder label is diagnostic only: a full disk must not stop a run or recovery
    except BaseException:
        os.close(fd)
        raise
    _held["fd"], _held["depth"] = fd, 1
    return Entry()


@contextlib.contextmanager
def lease(label=None, *, allow_journals=False, outermost_only=False):
    entry = acquire(label, allow_journals=allow_journals, outermost_only=outermost_only)
    try:
        yield entry
    finally:
        entry.release()


def depth():
    """How many entries this process holds (self-tests and assertions only)."""
    return _held["depth"]


def held_fds():
    """Pass to a DEVICE-SWITCHING child (`subprocess.run(..., pass_fds=held_fds())`): it then
    shares this process's lock and keeps the route held until it exits, so a switch still
    running when this process is killed cannot land after recovery took the route. Playback
    and read-only children get nothing and never hold it. Empty when nothing is held."""
    return (_held["fd"],) if _held["fd"] is not None else ()


def read_ready_line(proc, timeout=20.0):
    """Self-test fixtures: the first stdout line of a holder child, or "" when it says nothing
    within `timeout` (the child is then killed and reaped), so a stalled child fails its row
    instead of hanging the hosted runner."""
    ready, _, _ = select.select([proc.stdout], [], [], timeout)
    if ready:
        return proc.stdout.readline().strip()
    proc.kill()
    proc.wait()
    return ""


# ------------------------------------------------------------------------------------ self-test --

_CHILD = r"""
import sys, time
sys.path.insert(0, sys.argv[1])
import audio_route_lease as L
L.LOCK_PATH = sys.argv[2]
L.ROUTE_JOURNAL = L.ALERT_JOURNAL = L.SOUNDS_JOURNAL = sys.argv[3]
mode = sys.argv[4]
if mode == "hold":
    L.acquire("holder-child")
    print("held", flush=True)
    time.sleep(60)
elif mode == "try":
    try:
        L.acquire("second-child")
        print("acquired")
    except L.RouteBusy as e:
        print("busy:", e)
"""


def _self_test():
    ok = True

    def expect(name, cond):
        nonlocal ok
        ok &= bool(cond)
        print(f"  {'PASS' if cond else 'FAIL'}  {name}")

    global LOCK_PATH, ROUTE_JOURNAL, ALERT_JOURNAL, SOUNDS_JOURNAL
    saved = (LOCK_PATH, ROUTE_JOURNAL, ALERT_JOURNAL, SOUNDS_JOURNAL)
    print("audio_route_lease --self-test")
    with tempfile.TemporaryDirectory(prefix="ew-route-lease-") as folder:
        LOCK_PATH = os.path.join(folder, "route.lock")
        ROUTE_JOURNAL = os.path.join(folder, "route.json")
        ALERT_JOURNAL = os.path.join(folder, "alert.json")
        SOUNDS_JOURNAL = os.path.join(folder, "sounds.json")
        here = os.path.dirname(os.path.abspath(__file__))

        def child(mode):
            return subprocess.Popen([sys.executable, "-c", _CHILD, here, LOCK_PATH, ROUTE_JOURNAL, mode],
                                    stdout=subprocess.PIPE, text=True)
        try:
            holder = child("hold")
            expect("a holder process takes the route", read_ready_line(holder) == "held")
            try:
                acquire("self-test")
                refused = None
            except RouteBusy as e:
                refused = str(e)
            expect("a second process is refused and told who holds it",
                   refused is not None and "holder-child" in refused and depth() == 0)
            holder.kill()
            holder.wait()
            # A full disk while the holder label is written (or cleared) never stops the hold.
            from unittest import mock
            with mock.patch("os.pwrite", side_effect=OSError(28, "No space left on device")), \
                    mock.patch("os.ftruncate", side_effect=OSError(28, "No space left on device")):
                full = acquire("full disk")
                full_depth = depth()
                full.release()
            expect("a full disk while writing the holder label never stops the hold",
                   full_depth == 1 and depth() == 0)
            # A lock file that can be read but not written still gives the same exclusive lock.
            os.chmod(LOCK_PATH, 0o400)
            try:
                ro = acquire("read-only lock file")
                ro_depth = depth()
                ro.release()
            finally:
                os.chmod(LOCK_PATH, 0o600)
            expect("a read-only lock file still takes the exclusive lock", ro_depth == 1 and depth() == 0)
            entry = acquire("self-test")
            expect("SIGKILL of the holder frees the route", depth() == 1)
            inner = acquire("nested")
            expect("a nested entry in the same process counts up, not busy", depth() == 2)
            try:
                acquire("recover", outermost_only=True)
                recover_refused = False
            except RouteBusy:
                recover_refused = True
            expect("an outermost-only entry refuses inside this process's own hold", recover_refused and depth() == 2)
            second = child("try")
            out, _ = second.communicate(timeout=20)
            expect("while held, another process is refused naming this holder", out.startswith("busy:") and "self-test" in out)
            inner.release()
            inner.release()
            expect("release is exactly once: a second release does nothing", depth() == 1)
            switcher = subprocess.Popen(["/bin/sleep", "30"], pass_fds=held_fds())
            sleeper = subprocess.Popen(["/bin/sleep", "30"])
            entry.release()
            out, _ = child("try").communicate(timeout=20)
            expect("a device switch given held_fds() keeps the route held after its parent lets go",
                   out.startswith("busy:"))
            switcher.kill()
            switcher.wait()
            expect("the outermost release frees the route", depth() == 0 and _holder(LOCK_PATH) == "")
            third = child("try")
            out, _ = third.communicate(timeout=20)
            expect("an exec'd child of the former holder does not keep the route", out.strip() == "acquired")
            sleeper.kill()
            sleeper.wait()

            with open(ALERT_JOURNAL, "w") as fh:
                fh.write("{}")
            try:
                acquire("self-test")
                stale = False
            except RouteBusy:
                stale = False
            except RuntimeError as e:
                stale = ALERT_JOURNAL in str(e)
            expect("a stale journal refuses the outermost entry and leaves nothing held", stale and depth() == 0)
            with lease("recover", allow_journals=True, outermost_only=True):
                expect("recovery may enter over a stale journal", depth() == 1)
                nested = acquire("inner")
                expect("a nested entry does not re-check journals", depth() == 2)
                nested.release()
            expect("the context manager releases on exit", depth() == 0)
            os.remove(ALERT_JOURNAL)
            try:
                with lease("raises"):
                    raise ValueError("boom")
            except ValueError:
                pass
            expect("an exception inside the lease still releases it", depth() == 0)
            expect("the lock file stays in place (one inode for its life)", os.path.exists(LOCK_PATH))
            home = dict(os.environ, HOME=folder)
            other = subprocess.run([sys.executable, "-c", "import sys; sys.path.insert(0, sys.argv[1]); "
                                    "import audio_route_lease as L; print(L.LOCK_PATH)", here],
                                   env=home, capture_output=True, text=True, timeout=20)
            expect("a different HOME still meets the same lock", other.stdout.strip() == saved[0])
        finally:
            LOCK_PATH, ROUTE_JOURNAL, ALERT_JOURNAL, SOUNDS_JOURNAL = saved
    print("PASS" if ok else "FAIL")
    return ok


if __name__ == "__main__" and sys.argv[1:] == ["--self-test"]:
    sys.exit(0 if _self_test() else 1)
