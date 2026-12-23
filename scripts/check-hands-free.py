#!/usr/bin/env python3
"""When does the hands-free listening window show? The app's own code (VeloDive --check-hands-free), on recordings
played in place of the microphone: no window, no microphone, no AI, nothing said out loud. The voices are VeloDive's
own reply voices: the woman's is "the person", the man's is somebody else.

  scripts/check-hands-free.py [--typing <recording of someone typing>] [--model <speech model>]

Without --typing, key clicks made in code are used. Needs a dev build (scripts/build.sh --dev), the reply voice, the
voice pack and a speech model on this Mac. Runs in its own home folder, so the app's settings and logs aren't touched."""

import array, concurrent.futures, os, random, re, subprocess, sys, tempfile, wave

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "build/VeloDive.app/Contents/MacOS/VeloDive")
CLI = os.path.join(ROOT, "build/velodive-cli")
SUPPORT = os.path.expanduser("~/Library/Application Support/VeloDive")
RATE = 16_000


def option(name):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else None


def pick_model():
    folder = os.path.join(SUPPORT, "Models")
    found = sorted((os.path.getsize(os.path.join(folder, f)), f) for f in os.listdir(folder) if f.endswith((".gguf", ".bin")))
    if not found:
        sys.exit("no speech model in " + folder)
    return os.path.join(folder, found[0][1])


def read(path):
    """Any sound file as 16 kHz mono numbers, -1 to 1."""
    out = path + ".16k.wav"
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", path, out], check=True)
    with wave.open(out) as w:
        return [v / 32768 for v in array.array("h", w.readframes(w.getnframes()))]


def write(path, samples):
    with wave.open(path, "w") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(RATE)
        w.writeframes(array.array("h", [int(max(-1, min(1, v)) * 32767) for v in samples]).tobytes())


def clicks(seconds, every, loud):
    """Key presses: 12 to 25 ms of noise that dies away, at uneven times."""
    r = random.Random(7)
    out = [r.gauss(0, 0.0008) for _ in range(int(seconds * RATE))]
    t = 0.1
    while t < seconds - 0.1:
        n, start, level = int(r.uniform(0.012, 0.025) * RATE), int(t * RATE), loud * r.uniform(0.5, 1)
        for k in range(n):
            out[start + k] += r.gauss(0, 1) * level * (1 - k / n) ** 2
        t += every * r.uniform(0.6, 1.4)
    return out


def quiet(seconds):
    r = random.Random(3)
    return [r.gauss(0, 0.0008) for _ in range(int(seconds * RATE))]


def add(a, b, at):
    out = a + [0.0] * max(0, int(at * RATE) + len(b) - len(a))
    for k, v in enumerate(b):
        out[int(at * RATE) + k] += v
    return out


def main():
    model = option("--model") or pick_model()
    with tempfile.TemporaryDirectory() as tmp:
        def said(name, text, man=False):
            folder = os.path.join(tmp, name)
            os.mkdir(folder)
            subprocess.run([CLI, "speak"] + (["--male"] if man else []) + ["--out", folder, text], check=True, stdout=subprocess.DEVNULL)
            return read(os.path.join(folder, "00.wav"))

        home = os.path.join(tmp, "home")
        os.makedirs(os.path.join(home, "Library/Application Support/VeloDive"))
        os.symlink(os.path.join(SUPPORT, "VoicePack"), os.path.join(home, "Library/Application Support/VeloDive/VoicePack"))
        mine = os.path.join(tmp, "mine.wav")
        write(mine, said("mine", "I usually check my messages in the morning, and then I start with the work that matters most. "
                                 "The quick brown fox jumps over the lazy dog near the river bank."))
        ask = said("ask", "Open Safari and go to the weather page for tomorrow.")
        said_mac = os.path.join(tmp, "woman.aiff")      # another woman: one of macOS's own voices
        subprocess.run(["say", "-v", "Samantha", "-o", said_mac, "Welcome back everyone. Today we are looking at the five best cameras you can buy this year."], check=True)
        woman = read(said_mac)
        named = said("named", "VeloDive, open Safari and go to the weather page.")
        middle = said("middle", "Yesterday I was telling my friend about VeloDive and how it opens every app for me.")
        other = said("other", "Welcome back to the channel everyone. Today we are looking at the five best cameras you can buy this year.", man=True)
        typing = read(option("--typing")) if option("--typing") else clicks(5, 0.16, 0.25)

        stop = quiet(1) + said("stop", "Stop reading.")
        reads = "I found twenty files. Here is what each of them is about, one after the other, as you asked."
        own = quiet(0.5) + said("own", "Here is what each of them is about.")

        # VeloDive's own voice as it comes back to the microphone: later, quieter, and off the walls
        aloud = said("aloud", "Here is what the lease says. It is for twelve months from the first of March, at two thousand four "
                     "hundred dollars a month. The rent is due on the first, and there is a late fee of twenty dollars a day. You must "
                     "give sixty days notice before you leave, and ending it early costs two months of rent.")[:int(12.5 * RATE)]
        def room(sound):
            out = [0.0] * len(sound)
            for delay, part in ((0.034, 0.22), (0.041, -0.1), (0.057, 0.07), (0.083, 0.04), (0.12, 0.02)):
                late = int(delay * RATE)
                for i in range(late, len(sound)):
                    out[i] += part * sound[i - late]
            return out

        # name, sound, only the person's voice, wake word, when the window may show (None = never), asked for something
        # and, when VeloDive is reading something out meanwhile: what, and whether that ends
        cases = [
            ("typing", typing[:5 * RATE], True, None, None, False),
            ("typing, any voice counts", typing[:5 * RATE], False, None, None, False),
            ("knocks on the desk", clicks(4, 0.7, 0.8), True, None, None, False),
            ("somebody else talks", quiet(0.5) + other, True, None, None, False),
            ("another woman talks", quiet(0.5) + woman, True, None, None, False),
            ("the person asks very quietly", quiet(0.5) + [v * 0.05 for v in ask], True, None, (0.5, 2.8), True),
            ("the wake word in the middle of talk", quiet(0.5) + middle, True, "VeloDive", None, False),
            ("the person says um", quiet(0.5) + said("um", "Um."), True, None, None, False),
            ("the person asks", quiet(0.5) + ask, True, None, (0.5, 2.3), True),
            ("any voice counts, somebody asks", quiet(0.5) + ask, False, None, (0.5, 2.3), True),
            ("typing, then the person asks", add((typing * 3)[:int(3 * RATE)], ask, 3.2), True, None, (3.2, 4.9), True),
            ("typing goes on while they ask", add([v * 0.5 for v in (typing * 3)[:int(6.5 * RATE)]], ask, 3), True, None, (3, 4.7), True),
            ("wake word set, not said", quiet(0.5) + ask, True, "VeloDive", None, False),
            ("wake word said", quiet(0.5) + named, True, "VeloDive", (0.5, 2.8), True),
            ("VeloDive reads, the person asks", quiet(1) + ask, True, None, (1, 2.8), True, reads, True),
            ("VeloDive reads, the person says stop", stop, True, None, None, False, reads, True),
            ("VeloDive reads, somebody else talks", quiet(0.5) + other, True, None, None, False, reads, False),
            ("VeloDive reads, typing goes on", typing[:5 * RATE], True, None, None, False, reads, False),
            ("VeloDive reads and hears itself", own, False, None, None, False, reads, False),
            ("its voice fills the room", room(aloud), True, None, None, False, reads, False, aloud),
            ("its voice fills the room, any voice counts", room(aloud), False, None, None, False, reads, False, aloud),
            ("the person talks over its voice", add(room(aloud), ask, 10), True, None, (10, 12), True, reads, True, aloud),
            ("the person says stop over its voice", add(room(aloud), stop, 9), True, None, None, False, reads, True, aloud),
        ]

        def run(case):
            name, sound, only_mine, wake, shows, asks, speaking, ends, voice = (*case, None, False, None)[:9] if len(case) != 8 else (*case, None)
            path = os.path.join(tmp, re.sub(r"\W+", "-", name) + ".wav")
            write(path, sound)
            if voice:
                write(path[:-4] + "-own.wav", voice)
            args = [APP, "--check-hands-free", path, "--model", model]
            args += (["--mine", mine] if only_mine else []) + (["--wake", wake] if wake else []) + (["--speaking", speaking] if speaking else []) + (["--own", path[:-4] + "-own.wav"] if voice else [])
            r = subprocess.run(args, capture_output=True, text=True, timeout=120, env=dict(os.environ, CFFIXED_USER_HOME=home))
            lines = [l for l in r.stdout.splitlines() if l.split(" ")[0] in ("window", "gone", "asked", "quiet", "problem", "no", "the")]
            windows = [float(l.split()[1]) for l in lines if l.startswith("window")]
            ok = r.returncode == 0 and not any(l.split(" ")[0] in ("problem", "no", "the") for l in lines)
            ok = ok and (len(windows) == 1 and shows[0] <= windows[0] <= shows[1] if shows else not windows)
            ok = ok and any(l.startswith("asked") for l in lines) == asks and not (shows and any(l.startswith("gone") for l in lines))
            ok = ok and any(l.startswith("quiet") for l in lines) == ends
            return ok, name, "; ".join(lines) or "nothing shown, nothing asked" + (r.stderr[-300:] if r.returncode else "")

        with concurrent.futures.ThreadPoolExecutor(6) as pool:
            results = list(pool.map(run, cases))
        for ok, name, what in results:
            print(("ok   " if ok else "BAD  ") + name + ": " + what)
        bad = sum(not ok for ok, _, _ in results)
        print(f"{len(results)} cases, {bad} bad")
        sys.exit(1 if bad else 0)


main()
