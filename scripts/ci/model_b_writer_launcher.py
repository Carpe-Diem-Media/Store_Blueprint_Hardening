#!/usr/bin/python3 -I
"""Root-supervised fixed command for the disposable Model B identity proof."""

import ctypes
import json
import os
import pwd
import resource
import signal
import stat
import subprocess
import sys
import time

ROOT = "/opt/store-membership-writer"
RELEASE = ROOT + "/release"
VERSION = RELEASE + "/releases/0.1.0"
LAUNCHER = "/opt/jc381-writer-launch"
EXPR = "Store.Release.membership_writer_boundary_probe()"
MARKER = "WRITER_IDENTITY_VERIFIED"
# Only a fixed root-installed path can select a transaction profile.
PROFILES = {f"/opt/jc274-{name}-launch": name
            for name in ("rollback", "commit", "deferred", "replay")}
if __file__ in PROFILES:
    LAUNCHER = __file__
    profile = PROFILES[__file__]
    EXPR = ('Code.require_file("/opt/store-membership-writer/release/model_b_transaction_probe.exs"); '
            f'TransactionProbe.main!(:{profile})')
    MARKER = f"WRITER_{profile.upper()}_VERIFIED"


def secure_path(path):
    """Reject symlinks, non-root owners and writable ancestors."""
    current = os.path.abspath(path)
    while True:
        entry = os.lstat(current)
        if (entry.st_uid != 0 or entry.st_mode & 0o022 or
                not (stat.S_ISDIR(entry.st_mode) or
                     (stat.S_ISREG(entry.st_mode) and entry.st_nlink == 1))):
            raise RuntimeError("unprotected path")
        if current == "/":
            return
        current = os.path.dirname(current)


def children(parent):
    result = []
    task_dir = f"/proc/{parent}/task"
    try:
        tids = os.listdir(task_dir)
    except FileNotFoundError:
        return result
    for tid in tids:
        try:
            with open(f"{task_dir}/{tid}/children", encoding="ascii") as stream:
                result.extend(int(item) for item in stream.read().split())
        except FileNotFoundError:
            continue
    return list(set(result))


def descendants(parent):
    result = set()
    pending = children(parent)
    while pending:
        pid = pending.pop()
        if pid not in result:
            result.add(pid)
            pending.extend(children(pid))
    return result


def cleanup():
    deadline = time.monotonic() + 5
    while True:
        for pid in descendants(os.getpid()):
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return
        if pid > 0:
            continue
        if time.monotonic() >= deadline:
            raise RuntimeError("descendant cleanup failed")
        time.sleep(0.02)


def main():
    if (os.getuid() != 0 or os.geteuid() != 0 or len(sys.argv) != 1
            or os.environ.get("SUDO_UID") != str(pwd.getpwnam("jc381_operator").pw_uid)
            or os.environ.get("SUDO_USER") != "jc381_operator"):
        raise RuntimeError("launch denied")
    for path in (ROOT, RELEASE, VERSION, VERSION + "/elixir", VERSION + "/start_clean.boot",
                 VERSION + "/sys.config", VERSION + "/vm.args", ROOT + "/credentials.json",
                 ROOT + "/native.json", LAUNCHER):
        secure_path(path)
    for root, directories, files in os.walk(RELEASE, followlinks=False):
        for name in directories + files:
            secure_path(os.path.join(root, name))
    writer = pwd.getpwnam("jc381_writer")
    if writer.pw_uid in (0, pwd.getpwnam("jc381_operator").pw_uid,
                          pwd.getpwnam("jc381_runtime").pw_uid):
        raise RuntimeError("invalid writer identity")
    if ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0) != 0:
        raise RuntimeError("subreaper unavailable")

    def drop_privileges():
        os.setgroups([])
        os.setgid(writer.pw_gid)
        os.setuid(writer.pw_uid)

    command = [VERSION + "/elixir", "--erl-config", VERSION + "/sys", "--boot",
               VERSION + "/start_clean", "--boot-var", "RELEASE_LIB", RELEASE + "/lib",
               "--vm-args", VERSION + "/vm.args", "--eval", EXPR]
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    try:
        process = subprocess.Popen(command, env={"PATH": "/usr/bin:/bin", "HOME": "/nonexistent",
                                                  "LANG": "C.UTF-8", "ERL_CRASH_DUMP": "/dev/null"},
                                   preexec_fn=drop_privileges, start_new_session=True,
                                   stdin=subprocess.DEVNULL, cwd="/", stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        output, _ = process.communicate(timeout=15)
        if process.returncode in (41, 42):
            sys.exit(process.returncode)
        transaction = LAUNCHER in PROFILES
        contention = transaction and process.returncode == 43
        if transaction and process.returncode == 44:
            if output == b"CHILD_LOCK_TIMEOUT_55P03\n":
                print("CHILD_LOCK_TIMEOUT_55P03", file=sys.stderr)
            sys.exit(44)
        if process.returncode and not contention:
            raise RuntimeError("writer failed")
        result = json.loads(output)
        expected = "MANIFEST_LOCK_TIMEOUT" if contention else MARKER
        if not contention and MARKER == "WRITER_COMMIT_VERIFIED" and result.get("status") == "WRITER_RETRY_VERIFIED":
            expected = "WRITER_RETRY_VERIFIED"
        if (result.get("status") != expected
                or not isinstance(result.get("executable_paths"), list)
                or not result["executable_paths"]):
            raise RuntimeError("writer attestation failed")
    finally:
        cleanup()
    # Compare the live post-query mappings with the protected installed closure.
    with open(ROOT + "/native.json", encoding="utf-8") as stream:
        manifest = json.load(stream)
    paths = set(result["executable_paths"])
    if not set(manifest["required"]) <= paths <= set(manifest["allowed"]):
        raise RuntimeError("unverified native mappings")
    if contention:
        print("MANIFEST_LOCK_TIMEOUT", file=sys.stderr)
        sys.exit(43)
    print(expected)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, KeyError, ValueError, TypeError, subprocess.TimeoutExpired):
        print("WRITER_IDENTITY_DENIED_OR_FAILED", file=sys.stderr)
        sys.exit(1)
