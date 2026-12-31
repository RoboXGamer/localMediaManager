# /// script
# dependencies = []
# ///
"""Windows integration checks. Run: uv run tests/automation.py [--bin DIR].

Uses isolated app data and an offline native provider; never touches the user's
queue, media or installed bundle. Evidence is retained under build/automation-tests.
"""
import argparse
import concurrent.futures
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import shutil
import sqlite3
import struct
import subprocess
import time
import uuid
import wave


ROOT = Path(__file__).resolve().parents[1]
KERNEL = ctypes.WinDLL("kernel32", use_last_error=True)
KERNEL.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
KERNEL.OpenProcess.restype = wintypes.HANDLE
KERNEL.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
KERNEL.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
KERNEL.CloseHandle.argtypes = [wintypes.HANDLE]
KERNEL.QueryFullProcessImageNameW.argtypes = [wintypes.HANDLE, wintypes.DWORD, wintypes.LPWSTR, ctypes.POINTER(wintypes.DWORD)]


def alive(pid):
    handle = KERNEL.OpenProcess(0x100000, False, pid)
    if not handle:
        return False
    try:
        return KERNEL.WaitForSingleObject(handle, 0) == 258
    finally:
        KERNEL.CloseHandle(handle)


def terminate(pid, expected_directory):
    handle = KERNEL.OpenProcess(1 | 0x100000 | 0x1000, False, pid)
    if handle:
        try:
            image = ctypes.create_unicode_buffer(32768)
            length = wintypes.DWORD(len(image))
            if not KERNEL.QueryFullProcessImageNameW(handle, 0, image, ctypes.byref(length)):
                return
            executable = Path(image.value).resolve()
            # PIDs can be reused. Never terminate anything outside this test's
            # isolated binary directory, even if an earlier engine used its PID.
            if executable.name != "lmm-engine.exe" or not executable.is_relative_to(expected_directory):
                return
            KERNEL.TerminateProcess(handle, 99)
            KERNEL.WaitForSingleObject(handle, 5000)
        finally:
            KERNEL.CloseHandle(handle)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", type=Path, default=ROOT / "zig-out/bin")
    options = parser.parse_args()
    binaries = options.bin.resolve()
    work = ROOT / "build/automation-tests" / uuid.uuid4().hex
    work.mkdir(parents=True)
    # Exercise executable-path quoting as well as argument-path quoting.
    staged = work / "bin with spaces"
    staged.mkdir()
    for filename in ("lmm.exe", "lmm-engine.exe"):
        shutil.copyfile(binaries / filename, staged / filename)
    binaries = staged
    tools = work / "local/LocalMediaManager/tools"
    tools.mkdir(parents=True)
    compiler = shutil.which("zig")
    subprocess.run([compiler, "build-exe", str(ROOT / "tests/provider_fixture.zig"),
                    "-lc", "-O", "ReleaseSafe", f"-femit-bin={tools / 'yt-dlp.exe'}"], check=True, cwd=ROOT)
    shutil.copyfile(tools / "yt-dlp.exe", tools / "ffprobe.exe")
    media = work / "fixture.wav"
    with wave.open(str(media), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(8000)
        wav.writeframes(b"\x00\x00" * 800)
    env = dict(os.environ, LOCALAPPDATA=str(work / "local"),
               LMM_FIXTURE_MEDIA=str(media), LMM_FIXTURE_DELAY_MS="1800")
    env["PATH"] = str(tools) + os.pathsep + env["PATH"]
    state = work / "state with spaces"
    downloads = work / "downloads with spaces"
    common = ["--json", "--data-dir", str(state), "--downloads-dir", str(downloads)]
    pids = set()
    checks = []

    def cli(*args, code=0, common_args=True):
        proc = subprocess.run([str(binaries / "lmm.exe"), *args, *(common if common_args else [])],
                              env=env, capture_output=True, text=True, encoding="utf-8", timeout=45)
        assert proc.returncode == code, (args, proc.returncode, proc.stdout, proc.stderr)
        if not common_args:
            return proc.stdout
        result = json.loads(proc.stdout)
        if result.get("engine_pid"):
            pids.add(result["engine_pid"])
        return result

    def checked(name):
        checks.append(name)
        print(f"PASS {name}", flush=True)

    def snapshot():
        return cli("queue", "list")["queue_state"]

    def until(predicate, seconds=15):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            value = predicate()
            if value:
                return value
            time.sleep(0.1)
        raise AssertionError("condition timed out")

    def wire(request, *, version=1, abandon=False, oversized=False):
        # Discover only this engine's local endpoint by server PID. No guessed
        # hashing implementation and no dependency on another app's pipes.
        KERNEL.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD,
                                      wintypes.LPVOID, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
        KERNEL.CreateFileW.restype = wintypes.HANDLE
        KERNEL.GetNamedPipeServerProcessId.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.ULONG)]
        KERNEL.SetNamedPipeHandleState.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD), wintypes.LPVOID, wintypes.LPVOID]
        KERNEL.ReadFile.argtypes = [wintypes.HANDLE, wintypes.LPVOID, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD), wintypes.LPVOID]
        KERNEL.WriteFile.argtypes = KERNEL.ReadFile.argtypes
        handle = None
        for name in os.listdir("\\\\.\\pipe\\"):
            if not name.startswith("LocalMediaManager-"):
                continue
            candidate = KERNEL.CreateFileW("\\\\.\\pipe\\" + name, 0xC0000000, 0, None, 3, 0, None)
            if candidate == wintypes.HANDLE(-1).value:
                continue
            owner = wintypes.ULONG()
            if KERNEL.GetNamedPipeServerProcessId(candidate, ctypes.byref(owner)) and owner.value == pid:
                handle = candidate
                break
            KERNEL.CloseHandle(candidate)
        assert handle, "test engine pipe not found"
        try:
            mode = wintypes.DWORD(1)
            assert KERNEL.SetNamedPipeHandleState(handle, ctypes.byref(mode), None, None)
            packet = json.dumps({"version": version, "downloads": str(downloads), "request": request}).encode()
            frame = struct.pack("<I", 4 * 1024 * 1024 + 1) if oversized else struct.pack("<I", len(packet)) + packet
            written = wintypes.DWORD()
            assert KERNEL.WriteFile(handle, frame, len(frame), ctypes.byref(written), None)
            assert written.value == len(frame)
            if abandon:
                until(lambda: any(item["token"] == request["token"] for item in snapshot()["submissions"]))
                return
            if oversized:
                time.sleep(0.2)
                return

            def read(size):
                result = bytearray()
                deadline = time.monotonic() + 8
                while len(result) < size and time.monotonic() < deadline:
                    buffer = ctypes.create_string_buffer(size - len(result))
                    count = wintypes.DWORD()
                    ok = KERNEL.ReadFile(handle, buffer, len(buffer), ctypes.byref(count), None)
                    if not ok:
                        assert ctypes.get_last_error() == 232
                    result.extend(buffer.raw[:count.value])
                    if not count.value:
                        time.sleep(0.01)
                assert len(result) == size
                return result

            length = struct.unpack("<I", read(4))[0]
            result = json.loads(read(length))
            ack = struct.pack("<I", 1) + b"\x01"
            assert KERNEL.WriteFile(handle, ack, len(ack), ctypes.byref(written), None)
            return result
        finally:
            KERNEL.CloseHandle(handle)

    try:
        assert "Usage:" in cli("--help", common_args=False)
        cli("queue", "no-such-command", code=2, common_args=False)
        checked("help and usage exit code")

        # Race multiple clients against a cold start. Exactly one engine owns
        # SQLite; all responses identify the same process.
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            replies = list(pool.map(lambda _: cli("queue", "list"), range(8)))
        assert len({reply["engine_pid"] for reply in replies}) == 1
        pid = replies[0]["engine_pid"]
        checked("concurrent cold start selects one engine")

        cli("queue", "pause")
        cli("queue", "pause")
        assert snapshot()["paused"]
        checked("pause is idempotent")

        url = "https://www.youtube.com/watch?v=fixture0001"
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
            replies = list(pool.map(lambda _: cli("add", url, "--request-id", "same-submission"), range(6)))
        ids = replies[0]["job_ids"]
        assert ids and all(reply["job_ids"] == ids for reply in replies)
        assert len(snapshot()["jobs"]) == 1
        checked("concurrent duplicate request commits one durable job")

        conflict = cli("add", "https://www.youtube.com/watch?v=fixture0002", "--request-id", "same-submission", code=1)
        assert "different arguments" in conflict["failure"]
        cli("queue", "drain", "--wait", code=3)
        cli("add", url, "--request-id", "same-submission", "--wait", code=3)
        checked("request ID conflicts and paused waits have explicit errors")

        # The CLI has returned, yet the engine still owns and drains the job.
        cli("queue", "resume")
        until(lambda: any(job["state"] == "running" for job in snapshot()["jobs"]))
        assert alive(pid)
        cli("queue", "drain", "--wait")
        completed = snapshot()["jobs"][0]
        assert completed["state"] == "completed" and Path(completed["record"]["file"]).is_file()
        assert cli("library", "list")["library"]["records"]
        checked("detached engine drains and commits actual file plus library")

        replay = cli("add", url, "--request-id", "same-submission")
        assert replay["job_ids"] == ids and len(snapshot()["jobs"]) == 1
        checked("completed submission replay does not enqueue again")

        cli("queue", "pause")
        lost_url = "https://www.youtube.com/watch?v=lost0000001"
        wire({"id": 500, "action": "add", "url": lost_url, "token": "lost-reply"}, abandon=True)
        until(lambda: any(item["token"] == "lost-reply" for item in snapshot()["submissions"]))
        lost = cli("add", lost_url, "--request-id", "lost-reply")
        assert len(lost["job_ids"]) == 1 and len(snapshot()["jobs"]) == 2
        cli("job", "cancel", str(lost["job_ids"][0]))
        checked("lost response replays the committed receipt without duplication")

        incompatible = wire({"id": 501, "action": "queue_snapshot"}, version=999)
        assert incompatible["reply"]["failure"] == "EngineVersionMismatch"
        wire({"id": 502, "action": "queue_snapshot"}, oversized=True)
        assert cli("queue", "list")["engine_pid"] == pid
        checked("incompatible protocol and oversized packet leave engine usable")

        # New IDs must survive simultaneous writes; each URL resolves locally.
        cli("queue", "pause")
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(lambda number: cli("add", f"https://www.youtube.com/watch?v=sample{number:05d}", "--request-id", f"batch-{number}"), range(8)))
        assert len(snapshot()["jobs"]) == 10
        cli("queue", "resume")
        cli("queue", "drain", "--wait")
        assert all(job["state"] in {"completed", "cancelled"} for job in snapshot()["jobs"])
        checked("parallel distinct submissions lose no jobs")

        failure = cli("add", "https://www.youtube.com/watch?v=fail0000001", "--wait", code=1)
        failed_id = failure["job_ids"][0]
        assert next(job for job in failure["queue_state"]["jobs"] if job["id"] == failed_id)["state"] == "failed"
        cli("job", "retry", str(failed_id), "--wait", code=1)
        cli("job", "retry", "999999", code=1)
        checked("wait and retry report download failures and unknown job IDs")

        cli("queue", "pause")
        cancelled = cli("add", "https://www.youtube.com/watch?v=cancel00001")
        cli("job", "cancel", str(cancelled["job_ids"][0]))
        cli("queue", "resume")
        cli("queue", "drain", "--wait")
        checked("cancel works and old history failures do not fail a fresh drain")

        synced = cli("sync", "https://www.youtube.com/playlist?list=fixture", "--request-id", "playlist-sync", "--wait")
        assert len(synced["job_ids"]) == 2
        batch = synced["queue_state"]["batches"][-1]
        assert batch["playlist"] and Path(batch["playlist"]["file"]).is_file()
        assert cli("sync", "https://www.youtube.com/playlist?list=fixture", "--request-id", "playlist-sync")["job_ids"] == synced["job_ids"]
        checked("playlist sync finalizes M3U8 and replays without a duplicate batch")

        # Kill only this test engine, after observing persisted running state.
        crash = cli("add", "https://www.youtube.com/watch?v=crash000001", "--request-id", "crash-receipt")
        until(lambda: any(job["id"] in crash["job_ids"] and job["state"] == "running" for job in snapshot()["jobs"]))
        terminate(pid, binaries)
        assert not alive(pid)
        recovered = cli("add", "https://www.youtube.com/watch?v=crash000001", "--request-id", "crash-receipt", "--wait")
        assert recovered["job_ids"] == crash["job_ids"]
        assert recovered["engine_pid"] != pid
        pid = recovered["engine_pid"]
        checked("engine crash recovers running job and durable receipt")

        cli("queue", "resume")
        assert alive(pid)
        checked("engine remains usable after recovery")

        # A short idle lifetime is an engine-only test option. No GUI is open.
        cli("queue", "pause")
        held = cli("add", "https://www.youtube.com/watch?v=idle0000001")
        terminate(pid, binaries)
        short = subprocess.Popen([str(binaries / "lmm-engine.exe"), "--data-dir", str(state),
                                  "--downloads-dir", str(downloads), "--idle-seconds", "2"],
                                 env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        pids.add(short.pid)
        time.sleep(0.4)
        assert cli("queue", "list")["engine_pid"] == short.pid
        short.wait(timeout=8)
        assert short.returncode == 0, short.communicate()
        restarted = cli("queue", "list")
        assert restarted["queue_state"]["paused"]
        assert next(job for job in restarted["queue_state"]["jobs"] if job["id"] in held["job_ids"])["state"] == "queued"
        checked("idle engine exits and next client restarts it")
        cli("job", "cancel", str(held["job_ids"][0]))
        cli("queue", "resume")
        checked("paused pending work survives idle shutdown and restart")

        with sqlite3.connect(state / "downloads.sqlite") as db:
            assert db.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
            payload = json.loads(db.execute("SELECT payload FROM scheduler WHERE id=1").fetchone()[0])
            assert len(payload["submissions"]) >= 11
        checked("SQLite integrity and receipt persistence")

        # Existing app snapshots predate the submissions field. Loading and
        # saving one must preserve its settings/revision without a schema reset.
        legacy = work / "legacy state"
        legacy.mkdir()
        with sqlite3.connect(legacy / "downloads.sqlite") as db:
            db.execute("CREATE TABLE scheduler(id INTEGER PRIMARY KEY CHECK(id=1), payload BLOB NOT NULL)")
            db.execute("INSERT INTO scheduler VALUES(1,?)", (json.dumps({"revision": 5, "next_id": 7, "paused": True, "jobs": [], "batches": []}).encode(),))
        common = ["--json", "--data-dir", str(legacy), "--downloads-dir", str(downloads)]
        old = snapshot()
        assert old["revision"] == 5 and old["paused"] and old["next_id"] == 7 and old["submissions"] == []
        cli("queue", "resume")
        assert snapshot()["revision"] == 6
        checked("legacy snapshot loads and saves without losing existing state")
    finally:
        for pid in pids:
            terminate(pid, binaries)
        report = {"checks": checks, "count": len(checks), "work": str(work)}
        (work / "report.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        print(f"Evidence: {work / 'report.json'}", flush=True)


if __name__ == "__main__":
    main()
