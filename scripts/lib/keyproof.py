#!/usr/bin/env python3
"""
Shaida key proof: show that a private key really opens this server's offsite copies.

Offsite copies are encrypted to public keys (ATLAS_AGE_RECIPIENT, comma separated,
and/or the lines of ATLAS_AGE_RECIPIENTS_FILE). If every matching private key is
lost, every offsite copy is unreadable, and nothing else will tell you until the
day you need one. This proves a key works, records when, and reports it.

  list                       the public keys copies are encrypted to, and when each was proven
  check --identity FILE      encrypt a random test message to the configured keys, decrypt it
                             with FILE, and record which key passed. FILE is read, never copied
                             or stored; delete it from the server afterwards.
  state                      print the recorded proofs as JSON

Proofs are kept in <backup dir>/.key-proof.json: public keys and times only.
"""

import json
import os
import secrets
import subprocess
import sys
import tempfile
import time

STATE_NAME = ".key-proof.json"
STALE_DAYS = 90


def recipients(env=None):
    env = os.environ if env is None else env
    keys = []
    for k in (env.get("ATLAS_AGE_RECIPIENT") or "").replace(",", " ").split():
        if k.startswith("age1"):
            keys.append(k)
    path = env.get("ATLAS_AGE_RECIPIENTS_FILE") or ""
    if path and os.path.isfile(path):
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if line.startswith("age1"):
                    keys.append(line.split()[0])
    seen, out = set(), []
    for k in keys:
        if k not in seen:
            seen.add(k)
            out.append(k)
    return out


def _state_path(backups):
    return os.path.join(backups, STATE_NAME)


def load_state(backups):
    try:
        with open(_state_path(backups), encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) and isinstance(data.get("proven"), dict) else {"proven": {}}
    except (OSError, ValueError):
        return {"proven": {}}


def summary(backups, env=None, now=None):
    """What the heartbeat sends: public keys, and when each was last proven."""
    now = now or time.time()
    keys = recipients(env)
    proven = load_state(backups)["proven"]
    rows = [{"recipient": k, "proven_at": proven.get(k)} for k in keys]
    times = [r["proven_at"] for r in rows if r["proven_at"]]
    newest = max(times) if times else None
    return {
        "opened": load_state(backups).get("opened"),
        "recipients": rows,
        "holders": len(keys),
        "last_proven_at": newest,
        "proven_age_days": round((now - newest) / 86400, 1) if newest else None,
    }


def _public_keys_of(identity):
    out = subprocess.run(["age-keygen", "-y", identity], capture_output=True, text=True, timeout=30)
    if out.returncode != 0:
        raise ValueError("that file is not an age private key (age-keygen -y could not read it)")
    return [line.strip() for line in out.stdout.splitlines() if line.strip().startswith("age1")]


def check(backups, identity, env=None, now=None):
    keys = recipients(env)
    if not keys:
        raise ValueError("no public key is configured (ATLAS_AGE_RECIPIENT), so offsite copies are not encrypted to anyone")
    if not os.path.isfile(identity):
        raise ValueError(f"no file at {identity}")
    mine = _public_keys_of(identity)
    match = [k for k in mine if k in keys]
    if not match:
        raise ValueError(
            "this private key does not belong to any public key this server encrypts to. "
            f"It opens {', '.join(mine) or 'nothing'}; copies go to {', '.join(keys)}"
        )
    # Round trip through age itself, to all configured keys, exactly as offsite copies are made.
    challenge = secrets.token_hex(32).encode()
    with tempfile.TemporaryDirectory() as tmp:
        enc = os.path.join(tmp, "challenge.age")
        args = ["age", "-o", enc]
        for k in keys:
            args += ["-r", k]
        r = subprocess.run(args, input=challenge, capture_output=True, timeout=30)
        if r.returncode != 0:
            raise ValueError(f"age could not encrypt the test message: {r.stderr.decode().strip()}")
        d = subprocess.run(["age", "-d", "-i", identity, enc], capture_output=True, timeout=30)
        if d.returncode != 0 or d.stdout != challenge:
            raise ValueError("the key matched by name but did not decrypt the test message")
    opened = open_real_copies(backups, identity)
    state = load_state(backups)
    stamp = int(now or time.time())
    for k in match:
        state["proven"][k] = stamp
    if opened["archives"]:
        state["opened"] = {"at": stamp, **opened}
    os.makedirs(backups, exist_ok=True)
    tmp_path = _state_path(backups) + ".tmp"
    with open(tmp_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh, indent=1)
    os.replace(tmp_path, _state_path(backups))
    return match, opened


def open_real_copies(backups, identity):
    """Open the newest encrypted settings copy of each app with the key and check every file.

    This proves the key on real backups, not just on a test message. Settings copies are
    small, so this is quick. Decrypted data goes to a private temporary folder and is
    removed straight after."""
    here = os.path.dirname(os.path.abspath(__file__))
    result = {"archives": 0, "passed": 0, "failed": []}
    if not os.path.isdir(backups):
        return result
    for app in sorted(os.listdir(backups)):
        base = os.path.join(backups, app)
        if not os.path.isdir(base):
            continue
        copies = sorted(f for f in os.listdir(base) if f.startswith(f"{app}-settings-") and f.endswith(".tar.gz.age"))
        if not copies:
            continue
        newest = os.path.join(base, copies[-1])
        manifest = newest[: -len(".age")] + ".manifest.json"
        result["archives"] += 1
        with tempfile.TemporaryDirectory() as tmp:
            os.chmod(tmp, 0o700)
            plain = os.path.join(tmp, "settings.tar.gz")
            d = subprocess.run(["age", "-d", "-i", identity, "-o", plain, newest], capture_output=True, timeout=120)
            ok = d.returncode == 0 and os.path.isfile(manifest)
            if ok:
                v = subprocess.run([sys.executable, "-I", os.path.join(here, "files_backup.py"), "verify", plain, manifest], capture_output=True, timeout=120)
                ok = v.returncode == 0
        if ok:
            result["passed"] += 1
        else:
            result["failed"].append(copies[-1])
    return result


def _short(k):
    return f"{k[:12]}…{k[-6:]}"


def main(argv):
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from atlas_paths import backup_dir
    cmd = argv[1] if len(argv) > 1 else "list"
    try:
        backups = backup_dir()
    except Exception as exc:
        sys.stderr.write(f"key: {exc}\n")
        return 2

    if cmd == "state":
        print(json.dumps(summary(backups), indent=2))
        return 0

    if cmd == "list":
        s = summary(backups)
        if not s["recipients"]:
            print("No public key configured: offsite copies are not encrypted. Set ATLAS_AGE_RECIPIENT.")
            return 1
        print(f"Offsite copies are encrypted to {s['holders']} key{'s' if s['holders'] != 1 else ''}:")
        now = time.time()
        for r in s["recipients"]:
            when = "never proven" if not r["proven_at"] else f"proven {round((now - r['proven_at']) / 86400)} days ago"
            print(f"  {_short(r['recipient'])}  {when}")
        if s["holders"] < 2:
            print("Only one key: if it is lost, every offsite copy is unreadable. Add a second holder's key.")
        if s["last_proven_at"] is None or s["proven_age_days"] > STALE_DAYS:
            print("Run: shaida key check --identity=/path/to/private-key.txt")
        return 0

    if cmd == "check":
        identity = ""
        rest = argv[2:]
        for i, a in enumerate(rest):
            if a.startswith("--identity="):
                identity = a.split("=", 1)[1]
            elif a in ("--identity", "-i") and i + 1 < len(rest):
                identity = rest[i + 1]
        if not identity:
            sys.stderr.write("usage: shaida key check --identity=/path/to/private-key.txt\n")
            return 2
        try:
            match, opened = check(backups, identity)
        except (ValueError, subprocess.TimeoutExpired, FileNotFoundError) as exc:
            sys.stderr.write(f"Key check FAILED: {exc}\n")
            return 1
        print(f"Key check passed: this private key opens copies encrypted to {', '.join(_short(k) for k in match)}.")
        if opened["archives"]:
            print(f"Opened {opened['passed']} of {opened['archives']} real settings copies; every file matched." if not opened["failed"]
                  else f"But {len(opened['failed'])} settings copies did not open or did not match: {', '.join(opened['failed'])}")
            if opened["failed"]:
                return 1
        print("Recorded (public key and time only). Now delete the private key file from this server.")
        return 0

    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
