#!/usr/bin/env python3
"""English UAT speech from the Mac's own `say`: no key, no network, no cloud model.

OpenAI shuts down its speech models on 2027-01-06, and a set key used to make `tts()`
raise instead of reaching the local voice. Non-English speech uses Azure.
Imports no PyObjC, so `--self-test` runs on the hosted runner.
"""
import subprocess
import sys

# `say` exits 0 and speaks with the system default when a voice is missing, so pin one
# that ships with macOS and probe for it (`voice_installed`, read by preflight).
VOICE = "Samantha"
PATH = "/tmp/wispr_eyes_tts.aiff"


def voice_installed(listing=None):
    if listing is None:
        listing = subprocess.run(["say", "-v", "?"], capture_output=True, text=True,
                                 timeout=10).stdout
    return any(line.split()[:1] == [VOICE] for line in listing.splitlines())


def tts(sentence="The quick brown fox jumps over the lazy dog"):
    """Speak `sentence` into an audio file and return its path."""
    subprocess.run(["say", "-v", VOICE, "-o", PATH, "--", sentence], check=True, timeout=10)
    print(f"TTS (say/{VOICE}): \"{sentence}\" -> {PATH}")
    return PATH


def _self_test():
    import os
    import urllib.request
    from unittest import mock
    # The reported defect: a key is set and the OpenAI request fails.
    with mock.patch.dict(os.environ, {"OPENAI_API_KEY": "test-key"}), \
            mock.patch.object(urllib.request, "urlopen", side_effect=OSError("model retired")) as net, \
            mock.patch.object(subprocess, "run") as run:
        path = tts("hello there")
    checks = {
        "key set, network down: local audio is returned": path == PATH,
        "no network request is made": not net.called,
        "`say` gets the pinned voice and the sentence":
            run.call_args.args[0] == ["say", "-v", VOICE, "-o", PATH, "--", "hello there"],
        "installed voice is found": voice_installed(f"{VOICE} (English (US)) en_US  # Hello!"),
        "missing voice is reported": not voice_installed("Fred  en_US  # Hello!"),
    }
    for name, ok in checks.items():
        print(("  PASS  " if ok else "  FAIL  ") + name)
    return 0 if all(checks.values()) else 1


if __name__ == "__main__":
    if sys.argv[1:] != ["--self-test"]:
        sys.exit("usage: local_speech.py --self-test")
    sys.exit(_self_test())
