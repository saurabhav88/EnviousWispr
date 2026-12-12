"""Set up, prove and undo everything an audio take needs (#3764).

    with AudioRig() as rig:                      # TextEdit: the one test document, never the founder's
        w.test_recording(sentence="...")
    with AudioRig(target=AppTarget("com.google.Chrome", prepare=open_gmail_compose)) as rig:
        w.record_tts("...")

Entering the rig:
1. routes system output, input and alert sounds to BlackHole and pins the app's microphone to it
   (silent_audio.AudioRoute / AlertSink, restore file on disk first); the microphone and the
   app's sounds go through the #3765 dev control door, never a Settings click (#3990);
2. READS BACK all four and refuses (`take_gate.SetupFailed`) unless each is BlackHole;
   the shared output gate also refuses muted or unreadable BlackHole output (#4133);
   with `quiet_app` (default) it also turns the app's start/stop sounds and "other audio"
   ducking off for the takes (`silent_audio.AppSounds`) and puts them back;
3. prepares the paste target, proves it is frontmost and names it to `take_gate`, which
   re-checks it before every take and checks the take's own app.log lines afterwards.
Leaving it restores the devices and the app's microphone and verifies them; a failed restore is
printed and leaves `python3 silent_audio.py restore` to finish.

Every failure here is SETUP, never an app result. `python3 audio_rig.py check` enters and leaves
a rig with no take: run it before a test session (also `uat.py rig-check`).
"""
import os
import signal
import subprocess
import sys
import time

import audio_route_lease as lease
import silent_audio as sa
import take_gate as tg
import wispr_eyes as w

BLACKHOLE_UID = sa.BLACKHOLE_UID
TEXTEDIT = "com.apple.TextEdit"
DEV_APP = "com.enviouswispr.app.dev"


def _wait_frontmost(bundle_id, seconds=5.0, is_front=None):
    """Wait for the target to become frontmost (activation has no acknowledgment)."""
    if is_front is None:
        is_front = lambda: tg.frontmost_bundle() == bundle_id
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if is_front():
            return True
        time.sleep(0.2)  # settle: app activation is asynchronous and signals nothing we can await
    return False


class AppTarget:
    """Any app as the paste target. `prepare` (optional) puts the cursor where the text should
    land, e.g. opens a Gmail compose box; it runs once, after the app is activated."""

    def __init__(self, bundle_id, prepare=None):
        self.bundle_id, self.prepare = bundle_id, prepare
        self._dev_client = None

    def activate(self):
        if self.bundle_id != DEV_APP:
            subprocess.run(["open", "-b", self.bundle_id], capture_output=True)
            return
        from ui_helpers import activate_app, get_ax_app, get_attr
        client = self.pin_dev_app()
        if not self._is_pinned_process(client):
            raise tg.SetupFailed("paste-target", f"the pinned dev app (PID {client.pid}) is gone")
        app = get_ax_app(client.pid)
        if not get_attr(app, "AXWindows"):
            try:
                w._open_settings(app, pid=client.pid)
            except (w.NavigationError, RuntimeError) as error:
                raise tg.SetupFailed("paste-target", str(error)) from error
        else:
            activate_app(client.pid)
        if not _wait_frontmost(self.bundle_id, is_front=self.dev_app_is_front):
            raise tg.SetupFailed(
                "paste-target", f"the pinned dev app (PID {client.pid}) did not come to the front")

    def pin_dev_app(self):
        """Resolve once from this worktree. Never launch or switch to another copy."""
        if self._dev_client is None:
            from dev_control import Boundaries, DoorClient, resolve_instance, resolve_worktree
            boundaries = Boundaries()
            pid, _ = resolve_instance(resolve_worktree(None, boundaries), boundaries)
            self._dev_client = DoorClient(pid, boundaries=boundaries)
        return self._dev_client

    @staticmethod
    def _is_pinned_process(client):
        return client.boundaries.instances().get(str(client.pid)) == client.executable

    def dev_app_is_front(self):
        from ui_helpers import get_ax_app, get_attr
        client = self.pin_dev_app()
        try:
            asn = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True,
                                 timeout=5, check=True).stdout.strip()
            if not asn:
                return False
            info = subprocess.run(["lsappinfo", "info", "-only", "pid", asn],
                                  capture_output=True, text=True, timeout=5, check=True).stdout
            return tg.parse_lsappinfo("pid", info) == str(client.pid) and self._is_pinned_process(client) and bool(
                get_attr(get_ax_app(client.pid), "AXWindows"))
        except (OSError, subprocess.SubprocessError) as error:
            raise tg.SetupFailed("paste-target", f"cannot verify the pinned dev app: {error}") from error

    def close(self):
        """Nothing to close: the caller's app and content stay as the test left them."""

    def ready(self):
        self.activate()
        if self.prepare:
            self.prepare()
        if self.bundle_id != DEV_APP and not _wait_frontmost(self.bundle_id):
            raise tg.SetupFailed("paste-target",
                                 f"{self.bundle_id} did not come to the front "
                                 f"(front is {tg.frontmost_bundle()!r})")


TEXTEDIT_TARGET_FILE = os.path.expanduser("~/.ew-uat-paste-target.txt")


def _osascript(*lines):
    r = subprocess.run(["osascript", *[a for line in lines for a in ("-e", line)]],
                       capture_output=True, text=True, timeout=20)
    return r.returncode, r.stdout.strip(), r.stderr.strip()


def _target_doc():
    return f'(first document whose path is "{TEXTEDIT_TARGET_FILE}")'


def close_test_document():
    """Close the test file's TextEdit window, if open. The file is saved, so TextEdit asks nothing."""
    rc, out, _ = _osascript('if application "TextEdit" is running then',
                            'tell application "TextEdit"',
                            f'if exists {_target_doc()} then',
                            f"close {_target_doc()} saving yes", 'return "closed"', "end if",
                            "end tell", "end if", 'return "none"')
    return rc == 0 and out == "closed"


class TextEditTarget(AppTarget):
    """ONE dedicated plain-text file, `~/.ew-uat-paste-target.txt`, emptied and reused by every
    rig. A new untitled document is not used: TextEdit autosaves it into the founder's TextEdit
    folder under a name it invents from the text ("Quarterly Report - Finance"), leaves its
    window open, and asks keep-or-delete when closed by hand (#3774). Never touches a document
    the founder may have open."""

    def __init__(self):
        super().__init__(TEXTEDIT)

    def activate(self):
        _osascript('tell application "TextEdit"', "activate",
                   f"if exists {_target_doc()} then set index of (first window whose document is "
                   f"{_target_doc()}) to 1", "end tell")

    def ready(self):
        if not os.path.exists(TEXTEDIT_TARGET_FILE):
            open(TEXTEDIT_TARGET_FILE, "w").close()
        rc, _, err = _osascript('tell application "TextEdit"', "activate",
                                f'open POSIX file "{TEXTEDIT_TARGET_FILE}"',
                                f'set text of {_target_doc()} to ""', "end tell")
        if rc != 0:
            raise tg.SetupFailed("paste-target", f"TextEdit could not open the test file: {err!r}")
        self.activate()
        if not _wait_frontmost(TEXTEDIT):
            raise tg.SetupFailed("paste-target",
                                 f"TextEdit did not come to the front (front is {tg.frontmost_bundle()!r})")

    def close(self):
        """Keep the test file open for the next rig; `close_test_document()` closes it."""


class AudioRig:
    """`route=False` keeps the real microphone and speaker (only for a take that must hear the
    room, such as the silent probe): the target is still proven, and the BlackHole check is
    skipped through `EW_UAT_SPEAKER_REASON`, which the caller must set. `quiet_app=False` keeps
    the app's sounds as they are, for a take whose subject is those sounds; a `route=False`
    rig never touches them."""

    def __init__(self, target=None, route=True, quiet_app=True):
        self.target = target or TextEditTarget()
        self.use_route = route
        self.quiet_app = quiet_app
        self.route = None
        self.alerts = None
        self.sounds = None
        self.restored = None
        self._old_handlers = {}
        self._lease = None

    def __enter__(self):
        if tg.declared_target() is not None:
            # Checked before any device moves: a nested rig would overwrite the outer one's restore
            # files and clear its target on exit.
            raise tg.SetupFailed("rig", f"a paste target ({tg.declared_target()}) is already set: "
                                 "no nested rigs; leave the outer one or clear_target() first")
        try:
            # #4312: one owner of the Mac's audio at a time, taken before anything is read or
            # moved, for route=False too (a REAL-mic take must not run under another harness's
            # BlackHole route).
            self._lease = lease.acquire(f"audio_rig ({os.path.basename(sys.argv[0] or 'python')})")
        except lease.RouteBusy as busy:
            raise tg.SetupFailed("audio-reservation", str(busy)) from None
        except RuntimeError as stale:
            raise tg.SetupFailed("audio-reservation", str(stale)) from None
        try:
            if self.use_route:
                # Before any device moves: the dev-app lock and a restorable microphone (#3990).
                if self.target.bundle_id == DEV_APP:
                    self.route = sa.AudioRoute(client=self.target.pin_dev_app())
                else:
                    self.route = sa.AudioRoute()
                self._install_restore_handlers()
                self.alerts = sa.AlertSink()
                if not self.alerts.apply():
                    raise tg.SetupFailed("audio-route", "alert sounds did not move to BlackHole")
                self.route.apply()
                self._prove_route()
                # #4829: the idle check asks THIS app's door, never the first EnviousWispr by name.
                w._idle_door = self.route.client
                if self.quiet_app:
                    self.sounds = sa.AppSounds(self.route.client)
                    self.sounds.apply()
            elif not tg.speaker_reason():
                raise tg.SetupFailed("audio-route", "route=False needs EW_UAT_SPEAKER_REASON")
            self.target.ready()
            is_front = self.target.dev_app_is_front if self.target.bundle_id == DEV_APP else None
            tg.declare_target(self.target.bundle_id, activate=self.target.activate, is_front=is_front)
            route = "BlackHole in/out/alerts, app mic pinned" if self.use_route else "REAL mic and speaker"
            print(f"RIG READY: {route}, paste target {self.target.bundle_id}", flush=True)
            return self
        except BaseException as exc:
            self._restore_all()
            if isinstance(exc, (tg.SetupFailed, KeyboardInterrupt)):
                raise
            # SystemExit included: wispr_eyes.connect() exits when the app is gone mid-setup.
            raise tg.SetupFailed("rig", repr(exc)) from exc

    def _install_restore_handlers(self):
        """An interrupt unwinds the take (its own cleanup, then `take_gate.stop_active_take`) and
        then this rig's exit restores BOTH the route and the alert device, in that order. A SIGKILL
        leaves the on-disk restore files for `python3 silent_audio.py restore`."""
        def _unwind(*_):
            raise SystemExit(130)

        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            self._old_handlers[sig] = signal.signal(sig, _unwind)

    def _prove_route(self):
        tg.check_loopback_output()
        for kind in ("input", "system"):
            now = sa._current(kind)
            if now != tg.SILENT_DEVICE:
                raise tg.SetupFailed("audio-route", f"{kind} device is {now!r}, not {tg.SILENT_DEVICE!r}")
        # Read from the RUNNING app through the door, both keys in one snapshot. take_gate's
        # per-take `transport=virtual` stays the proof of what the take captured.
        mic = sa.AppMic.read(self.route.client)
        if mic != sa.AppMic(BLACKHOLE_UID, BLACKHOLE_UID):
            raise tg.SetupFailed("app-microphone",
                                 f"the app's stored microphone is {mic!r}, not {BLACKHOLE_UID}")

    def _restore_all(self):
        """Every step runs even if another fails; True only when all verified. A take still
        running is stopped FIRST, so no recording outlives its route. However it ends, even
        interrupted, the rig lets go of the audio lease (#4312): unfinished parts are abandoned
        with their journals kept, so `silent_audio.py restore` is never blocked by this rig."""
        try:
            return self._restore_steps()
        finally:
            for part in (self.route, self.alerts):
                if part is not None:
                    part.abandon()  # no-op for a part already restored or abandoned
            if self._lease is not None:
                self._lease.release()
                self._lease = None

    def _restore_steps(self):
        player_gone, take_idle = tg.stop_active_take()
        if player_gone and not take_idle:
            # #4829: the stop the take sent is not proof capture ended (a menu Stop can even start
            # a second take on BlackHole, #3107). Cancel through the app's own door and confirm
            # idle from its own state before any real microphone comes back.
            take_idle = self._cancel_take()
            if take_idle:
                tg.take_proven_idle()
        w._idle_door = None
        tg.clear_target()
        try:
            self.target.close()
        except Exception as close_exc:  # a leftover test document never blocks the restore
            print(f"RIG: could not close the test document: {close_exc!r}", flush=True)
        ok = player_gone and take_idle
        # The app's sounds first: the founder's chime setting comes back even if a device
        # restore then fails.
        parts = (self.sounds, self.route, self.alerts)
        if not player_gone:
            # A test sound may still be playing: every device stays on BlackHole (nothing audible,
            # nothing captured). The on-disk restore files finish the job once it is stopped.
            print("RIG: the test sound is not proven stopped; all audio stays on BlackHole. Stop "
                  "`afplay`, then run `python3 Tests/RuntimeUAT/silent_audio.py restore`", flush=True)
            # The kept journals refuse the next run until that restore (#4312).
            for part in (self.route, self.alerts):
                if part is not None:
                    part.abandon()
            parts = ()
        elif not take_idle:
            # Stop sent, cancel sent, still not proven idle. Restore every device anyway and report
            # the failure (#4829, oversight 2026-11-22): leaving the Mac's input on BlackHole breaks
            # the founder's next real dictation, and the only thing a restore can cut into is this
            # test take, already stopped, cancelled and reported as failed.
            print("RIG: a take could not be proven stopped after a stop and a cancel; every device "
                  "is restored anyway. Check the app is idle before the next take.", flush=True)
        for part in parts:
            if part is None:
                continue
            try:
                ok = bool(part.restore()) and ok
            except (Exception, SystemExit) as restore_exc:  # wispr_eyes.connect() exits if the app went
                print(f"RIG: restore step failed: {restore_exc!r}", flush=True)
                ok = False
        self.route = self.alerts = self.sounds = None
        for sig, old in self._old_handlers.items():
            signal.signal(sig, old)
        self._old_handlers = {}
        self.restored = ok
        return ok

    def _cancel_take(self):
        """Cancel the app's dictation through the dev control door of the app under test (the
        rig's pinned client), then confirm idle from that app's own state (#4829). True only when
        idle is confirmed; never raises."""
        try:
            client = self.route.client if self.route is not None else w.door()
            client.call(["dictation", "cancel"])
            print("RIG: the take was cancelled through the app's control door", flush=True)
        except (Exception, SystemExit) as exc:  # nothing to cancel, or the door is unavailable
            print(f"RIG: cancel through the control door did not run: {exc!r}", flush=True)
        # Only the app's own state confirms a cancel: its menu shows a disabled Start Recording while
        # it loads, transcribes or polishes, so a menu read cannot prove the take ended.
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            state = w._driver_state(timeout=max(0.2, min(2.0, deadline - time.monotonic())))
            if state is not None and state not in w._DRIVER_ACTIVE_STATES and time.monotonic() <= deadline:
                return True
            time.sleep(0.3)
        print("RIG: the app's own state did not confirm the cancelled take ended", flush=True)
        return False

    def __exit__(self, exc_type, exc, tb):
        if self._restore_all():
            return False
        print("RIG RESTORE INCOMPLETE: run `python3 Tests/RuntimeUAT/silent_audio.py restore`",
              flush=True)
        if exc_type is None:
            # A take that passed while the founder's devices stayed on BlackHole, or while the app
            # may still be recording, is not a pass.
            raise tg.SetupFailed("restore", "a take was not proven stopped, or audio devices or the "
                                 "app microphone were not put back")
        return False


def check():
    """Enter and leave a rig with no take. True when setup and restore both held."""
    rig = AudioRig()
    try:
        with rig:
            pass
    except tg.SetupFailed as exc:
        print(exc, flush=True)
        return False
    if not rig.restored:
        print("RIG CHECK FAIL: setup held but the restore did not verify", flush=True)
        return False
    print("RIG CHECK PASS: setup proven and restored", flush=True)
    return True


def _self_test():
    """Never the real lock or journals: a live harness may hold them (#4312)."""
    import tempfile
    saved = lease.LOCK_PATH, lease.ROUTE_JOURNAL, lease.ALERT_JOURNAL, lease.SOUNDS_JOURNAL
    with tempfile.TemporaryDirectory(prefix="ew-rig-selftest-") as folder:
        lease.LOCK_PATH, lease.ROUTE_JOURNAL, lease.ALERT_JOURNAL, lease.SOUNDS_JOURNAL = (
            os.path.join(folder, n) for n in ("lock", "route.json", "alert.json", "sounds.json"))
        try:
            return _self_test_body()
        finally:
            lease.LOCK_PATH, lease.ROUTE_JOURNAL, lease.ALERT_JOURNAL, lease.SOUNDS_JOURNAL = saved


def _self_test_body():
    """Offline: restore failures and nesting, with fake route/alert/target objects."""
    ok = True

    def expect(name, cond):
        nonlocal ok
        ok &= bool(cond)
        print(f"  {'PASS' if cond else 'FAIL'}  {name}")

    class Fake:
        def __init__(self, result=True, boom=False):
            self.result, self.boom, self.calls, self.abandoned = result, boom, 0, 0

        def abandon(self):
            self.abandoned += 1

        def restore(self):
            self.calls += 1
            if self.boom:
                raise RuntimeError("restore exploded")
            return self.result

    class FakeTarget(AppTarget):
        def __init__(self):
            super().__init__("com.example.Fake")
            self.closed = 0

        def close(self):
            self.closed += 1

    print("audio_rig --self-test")
    # Offline: the cancel step never reaches the real app's door here (#4829); each case below
    # that needs it says what the cancel reports.
    cancel_results = []
    AudioRig._cancel_take = lambda self: cancel_results.pop(0) if cancel_results else False
    rig = AudioRig(target=FakeTarget())
    first_alerts = Fake()
    rig.route, rig.alerts = Fake(boom=True), first_alerts
    tg.declare_target("com.example.Fake")
    try:
        rig.__exit__(None, None, None)
        expect("a failed restore after a passing take raises SetupFailed", False)
    except tg.SetupFailed as exc:
        expect("a failed restore after a passing take raises SetupFailed", exc.step == "restore")
    expect("an exploding route restore still restores the alerts",
           rig.restored is False and first_alerts.calls == 1)
    expect("the target was cleared and its document closed", tg.declared_target() is None and rig.target.closed == 1)

    rig = AudioRig(target=FakeTarget())
    alerts = Fake(result=False)
    rig.route, rig.alerts = Fake(), alerts
    expect("a failed restore during an exception does not mask it",
           rig.__exit__(RuntimeError, RuntimeError("x"), None) is False and alerts.calls == 1)

    rig = AudioRig(target=FakeTarget())
    rig.route, rig.alerts = Fake(), Fake()
    expect("a clean restore returns normally", rig.__exit__(None, None, None) is False and rig.restored)

    rig = AudioRig(target=FakeTarget())
    later = Fake()

    class Exits(Fake):
        def restore(self):
            self.calls += 1
            raise SystemExit(1)  # wispr_eyes.connect() when the app disappeared
    rig.route, rig.alerts = Exits(), later
    try:
        rig.__exit__(None, None, None)
    except tg.SetupFailed:
        pass
    expect("an app that vanished during restore still lets the alerts restore", later.calls == 1)

    order = []
    tg.take_started(lambda: order.append("take stopped"), lambda: True)

    class Logs(Fake):
        def restore(self):
            order.append("devices restored")
            return True
    rig = AudioRig(target=FakeTarget())
    rig.route, rig.alerts = Logs(), None
    rig.__exit__(RuntimeError, RuntimeError("take crashed"), None)
    expect("a running take is stopped before the devices are restored",
           order == ["take stopped", "devices restored"])

    tg.take_started(lambda: 1 / 0, lambda: True)
    rig = AudioRig(target=FakeTarget())
    rig.route, rig.alerts = Fake(), Fake()
    expect("a stop that raises but leaves the app idle restores normally",
           rig.__exit__(None, None, None) is False and rig.restored)

    for label, stop, idle in (("a take that stays recording", lambda: None, lambda: False),
                              ("an idle check that raises", lambda: None, lambda: 1 / 0)):
        tg._take = None  # self-test reset: the previous case left an unproven take on purpose
        tg.take_started(stop, idle)
        rig = AudioRig(target=FakeTarget())
        route = Fake()
        alerts = Fake()
        rig.route, rig.alerts = route, alerts
        try:
            rig.__exit__(None, None, None)
            expect(f"{label}: never a pass", False)
        except tg.SetupFailed as exc:
            expect(f"{label}: SETUP FAILED, and every device is restored anyway (#4829)",
                   exc.step == "restore" and route.calls == 1 and alerts.calls == 1)

    tg._take = None
    tg.take_started(lambda: None, lambda: False)
    cancel_results[:] = [True]
    rig = AudioRig(target=FakeTarget())
    route, alerts = Fake(), Fake()
    rig.route, rig.alerts = route, alerts
    expect("#4829 a take the cancel proves idle restores normally, no SETUP FAILED",
           rig.__exit__(None, None, None) is False and rig.restored and route.calls == 1)
    expect("#4829 a take the cancel proves idle is no longer registered", tg._take is None)

    class Player:
        def __init__(self):
            self.terminated = False
        def poll(self):
            return None if not self.terminated else -15
        def terminate(self):
            self.terminated = True
        def wait(self, timeout=None):
            return -15
        def kill(self):
            pass
    tg._take = None
    player = Player()
    tg.take_started(lambda: None, lambda: True)
    tg.take_player(player)
    expect("an interrupted take's player is stopped before the restore",
           tg.stop_active_take() == (True, True) and player.terminated)

    tg._take = None
    tg.take_started(lambda: None, lambda: False)
    first = tg.stop_active_take()
    expect("a second cleanup after a failed one is still not proven",
           first == (True, False) and tg.stop_active_take() == (True, False))

    tg._take = None
    sent = []
    tg.take_started(lambda: sent.append("stop"), lambda: False)
    tg.take_stopped()
    expect("a take that stopped itself is still verified, and no second stop is sent",
           tg.stop_active_take() == (True, False) and sent == [])
    try:
        tg.take_started(lambda: None, lambda: True)
        expect("a new take is refused while the previous one is unproven", False)
    except tg.SetupFailed as exc:
        expect("a new take is refused while the previous one is unproven", exc.step == "take-cleanup")

    class Stuck(Player):
        def terminate(self):
            pass
        def wait(self, timeout=None):
            raise subprocess.TimeoutExpired("afplay", timeout)
    tg._take = None
    tg.take_started(lambda: None, lambda: True)
    tg.take_player(Stuck())
    rig = AudioRig(target=FakeTarget())
    alerts = Fake()
    rig.route, rig.alerts = Fake(), alerts
    try:
        rig.__exit__(None, None, None)
        expect("an unkillable player keeps every device on BlackHole", False)
    except tg.SetupFailed:
        expect("an unkillable player keeps every device on BlackHole, and frees the route's lease",
               rig.route is None and alerts.calls == 0 and alerts.abandoned == 1)

    tg._take = None
    tg.take_started(lambda: None, lambda: False)
    rig = AudioRig(target=FakeTarget())
    alerts = Fake()
    rig.route, rig.alerts = Fake(boom=True), alerts
    try:
        rig.__exit__(None, None, None)
    except tg.SetupFailed:
        pass
    expect("an unproven take whose route restore fails still restores the alerts", alerts.calls == 1)
    tg._take = None

    class Boom(FakeTarget):
        def ready(self):
            raise SystemExit(1)
    rig = AudioRig(target=Boom(), route=False)
    os_reason = __import__("os").environ
    os_reason["EW_UAT_SPEAKER_REASON"] = "self-test"
    try:
        rig.__enter__()
        expect("an exit during setup becomes SETUP FAILED", False)
    except tg.SetupFailed as exc:
        expect("an exit during setup becomes SETUP FAILED", exc.step == "rig")
    finally:
        os_reason.pop("EW_UAT_SPEAKER_REASON", None)

    # #3990: the app's sounds are restored first, and follow the two safety branches.
    order = []

    class Named(Fake):
        def __init__(self, name):
            super().__init__()
            self.name = name

        def restore(self):
            order.append(self.name)
            return super().restore()
    tg._take = None
    rig = AudioRig(target=FakeTarget())
    rig.sounds, rig.route, rig.alerts = Named("sounds"), Named("route"), Named("alerts")
    rig.__exit__(None, None, None)
    expect("#3990 app sounds are restored before the route and the alerts",
           order == ["sounds", "route", "alerts"] and rig.restored and rig.sounds is None)

    rig = AudioRig(target=FakeTarget())
    sounds, route, alerts = Fake(boom=True), Fake(), Fake()
    rig.sounds, rig.route, rig.alerts = sounds, route, alerts
    try:
        rig.__exit__(None, None, None)
    except tg.SetupFailed:
        pass
    expect("#3990 a sounds restore that raises still restores the route and the alerts",
           route.calls == 1 and alerts.calls == 1 and rig.restored is False)

    tg._take = None
    tg.take_started(lambda: None, lambda: True)
    tg.take_player(Stuck())
    rig = AudioRig(target=FakeTarget())
    sounds = Fake()
    rig.sounds, rig.route, rig.alerts = sounds, Fake(), Fake()
    try:
        rig.__exit__(None, None, None)
    except tg.SetupFailed:
        pass
    expect("#3990 an unkillable player leaves the app sounds untouched too", sounds.calls == 0)

    tg._take = None
    tg.take_started(lambda: None, lambda: False)
    rig = AudioRig(target=FakeTarget())
    sounds, route, alerts = Fake(), Fake(), Fake()
    rig.sounds, rig.route, rig.alerts = sounds, route, alerts
    try:
        rig.__exit__(None, None, None)
    except tg.SetupFailed:
        pass
    expect("#3990/#4829 an unproven take restores sounds, the route and the alerts",
           sounds.calls == 1 and alerts.calls == 1 and route.calls == 1)
    tg._take = None

    tg.declare_target("com.example.Outer")
    try:
        AudioRig(target=FakeTarget()).__enter__()
        expect("a nested rig is refused before any device moves", False)
    except tg.SetupFailed as exc:
        expect("a nested rig is refused before any device moves", exc.step == "rig")
    finally:
        tg.clear_target()

    # #4133 harness contract: real setup/cleanup, fake OS and app boundaries.
    from unittest import mock
    import preflight

    class MutedRoute(Fake):
        client = None
        def apply(self):
            pass

    class Alerts(Fake):
        def apply(self):
            return True

    class Target(FakeTarget):
        ready_calls = 0
        def ready(self):
            self.ready_calls += 1

    route, alerts, target = MutedRoute(), Alerts(), Target()
    rig = AudioRig(target=target, quiet_app=False)
    with mock.patch.object(sa, "AudioRoute", return_value=route), \
            mock.patch.object(sa, "AlertSink", return_value=alerts), \
            mock.patch.object(sa, "_current", return_value=tg.SILENT_DEVICE), \
            mock.patch.object(sa.AppMic, "read", return_value=sa.AppMic(BLACKHOLE_UID, BLACKHOLE_UID)), \
            mock.patch.object(tg, "output_device", return_value=tg.SILENT_DEVICE), \
            mock.patch.object(preflight, "output_volume", return_value=("warn", "muted", 75, True)), \
            mock.patch.object(rig, "_install_restore_handlers"):
        refused = False
        try:
            rig.__enter__()
        except tg.SetupFailed as exc:
            refused = exc.step == "audio-output"
        else:
            rig.__exit__(None, None, None)
        expect("muted setup refuses before target readiness and restores both routes",
               refused and target.ready_calls == 0 and target.closed == 1
               and route.calls == 1 and alerts.calls == 1 and rig.restored
               and tg.declared_target() is None)
    _lease_cases(expect, Target, MutedRoute, Alerts, mock, preflight)
    print("PASS" if ok else "FAIL")
    return ok


def _lease_cases(expect, target_cls, route_cls, alerts_cls, mock, preflight):
    """#4312: the rig holds the audio route for its whole life, route=False included. The lock
    file is temporary; the other holder is a real second process."""
    import tempfile
    saved = lease.LOCK_PATH, lease.ROUTE_JOURNAL, lease.ALERT_JOURNAL, lease.SOUNDS_JOURNAL
    folder = tempfile.mkdtemp(prefix="ew-rig-lease-")
    lease.LOCK_PATH, lease.ROUTE_JOURNAL, lease.ALERT_JOURNAL, lease.SOUNDS_JOURNAL = (
        os.path.join(folder, n) for n in ("lock", "route.json", "alert.json", "sounds.json"))
    holder = subprocess.Popen(
        [sys.executable, "-c", "import fcntl, os, sys, time\n"
         "fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)\n"
         "fcntl.flock(fd, fcntl.LOCK_EX); os.write(fd, b'other-harness')\n"
         "print('held', flush=True); time.sleep(60)\n", lease.LOCK_PATH],
        stdout=subprocess.PIPE, text=True)
    try:
        held = lease.read_ready_line(holder) == "held"
        for route_on in (True, False):
            built = []
            target = target_cls()
            rig = AudioRig(target=target, route=route_on, quiet_app=False)
            os.environ["EW_UAT_SPEAKER_REASON"] = "self-test"
            with mock.patch.object(sa, "AudioRoute", side_effect=lambda *a, **k: built.append("route")), \
                    mock.patch.object(sa, "AlertSink", side_effect=lambda *a, **k: built.append("alerts")):
                try:
                    rig.__enter__()
                    step = None
                except tg.SetupFailed as exc:
                    step = exc.step
            os.environ.pop("EW_UAT_SPEAKER_REASON", None)
            expect(f"#4312 a rig (route={route_on}) refuses while another process holds the route, "
                   "before any device or target is touched",
                   held and step == "audio-reservation" and built == [] and target.ready_calls == 0
                   and lease.depth() == 0)
    finally:
        holder.kill()
        holder.wait()

    route, alerts, target = route_cls(), alerts_cls(), target_cls()
    rig = AudioRig(target=target, quiet_app=False)
    with mock.patch.object(sa, "AudioRoute", return_value=route), \
            mock.patch.object(sa, "AlertSink", return_value=alerts), \
            mock.patch.object(sa, "_current", return_value=tg.SILENT_DEVICE), \
            mock.patch.object(sa.AppMic, "read", return_value=sa.AppMic(BLACKHOLE_UID, BLACKHOLE_UID)), \
            mock.patch.object(tg, "output_device", return_value=tg.SILENT_DEVICE), \
            mock.patch.object(preflight, "output_volume", return_value=("ok", "", 75, False)), \
            mock.patch.object(rig, "_install_restore_handlers"), \
            mock.patch.object(tg, "check_loopback_output", return_value=None):
        rig.__enter__()
        during = lease.depth()
        rig.__exit__(None, None, None)
    expect("#4312 a rig holds the route from setup to restore and frees it after",
           during == 1 and lease.depth() == 0 and rig.restored)

    class Interrupted:
        abandoned = 0

        def restore(self):
            raise KeyboardInterrupt

        def abandon(self):
            Interrupted.abandoned += 1
    rig = AudioRig(target=target_cls(), quiet_app=False)
    rig._lease = lease.acquire("self-test rig")
    rig.route, rig.alerts = Interrupted(), Interrupted()
    try:
        rig._restore_all()
    except KeyboardInterrupt:
        pass
    expect("#4312 an interrupted restore still lets go of the lease and abandons what it did not restore",
           lease.depth() == 0 and Interrupted.abandoned == 2)
    lease.LOCK_PATH, lease.ROUTE_JOURNAL, lease.ALERT_JOURNAL, lease.SOUNDS_JOURNAL = saved
    for name in os.listdir(folder):
        os.remove(os.path.join(folder, name))
    os.rmdir(folder)


if __name__ == "__main__" and sys.argv[1:] == ["check"]:
    sys.exit(0 if check() else 1)
if __name__ == "__main__" and sys.argv[1:] == ["close-target"]:
    print("closed test document window", close_test_document())
    sys.exit(0)
if __name__ == "__main__" and sys.argv[1:] == ["--self-test"]:
    sys.exit(0 if _self_test() else 1)
