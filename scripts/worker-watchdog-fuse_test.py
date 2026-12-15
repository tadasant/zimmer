#!/usr/bin/env python3
"""Run worker-watchdog.sh against a real FUSE filesystem that stops answering.

The unit tests (test/scripts/worker_watchdog_test.rb) stub /proc. Three things they cannot
show are properties of the kernel, and this checks them:

  * a thread blocked on a silent FUSE daemon sleeps in a function the watchdog recognises;
  * such a process survives SIGKILL, which is why a probe must never be started twice;
  * the watchdog still finishes, starts exactly one probe, and reports.

Needs root on a throwaway Linux host, so CI runs it on a hosted runner. Never run it on a
Zimmer worker. `docker` is a stub that executes locally: /proc/uptime in the probe is
replaced by a file on the hung mount, and everything else is the real script.
"""
import ctypes
import glob
import os
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "worker-watchdog.sh")
FUSE_INIT = 26
libc = ctypes.CDLL(None, use_errno=True)


def serve(fd, received):
    """Answer INIT, then read every later request and never reply."""
    while True:
        try:
            req = os.read(fd, 1 << 17)
        except OSError:
            return
        _, opcode, unique = struct.unpack_from("<IIQ", req)
        if opcode == FUSE_INIT:
            body = struct.pack("<IIIIHHIIHHI", 7, 31, 65536, 0, 12, 10, 65536, 1, 16, 0, 0) + b"\0" * 28
            os.write(fd, struct.pack("<IiQ", 16 + len(body), 0, unique) + body)
        else:
            received.append(opcode)


def expect(ok, what):
    print(("ok    " if ok else "FAIL  ") + what, flush=True)
    if not ok:
        sys.exit(1)


def names():
    found = []
    for path in glob.glob("/proc/[0-9]*/comm"):
        try:
            with open(path) as f:
                if f.read().strip() == "zimmer-fsprobe":
                    found.append(int(path.split("/")[2]))
        except OSError:
            pass
    return found


def main():
    tmp = tempfile.mkdtemp(prefix="watchdog-fuse-")
    mnt, state, stubs = (os.path.join(tmp, d) for d in ("mnt", "state", "bin"))
    cg = os.path.join(tmp, "cgroup/docker/fullid")
    for d in (mnt, state, stubs, cg):
        os.makedirs(d)

    fd = os.open("/dev/fuse", os.O_RDWR)
    opts = f"fd={fd},rootmode=40000,user_id=0,group_id=0,allow_other".encode()
    if libc.mount(b"hung", mnt.encode(), b"fuse", 0, opts) != 0:
        raise OSError(ctypes.get_errno(), "mount")
    received = []
    threading.Thread(target=serve, args=(fd, received), daemon=True).start()

    alerts = os.path.join(tmp, "alerts")
    with open(os.path.join(stubs, "docker"), "w") as f:
        f.write(f"""#!/bin/bash
case "$1" in
  ps) [[ "$*" == *zimmer-web* ]] && echo webid || echo workerid ;;
  inspect) case "$3" in *Id*) echo fullid ;; *Name*) echo /worker ;; *Paused*) echo false ;; *Pid*) echo 0 ;; *) echo true ;; esac ;;
  exec)
    if [ "$2" = -i ]; then cat >>{alerts}; exit 0; fi
    shift 2
    [ "$1" = /bin/true ] && exit 0
    # As Docker does, leave the process running when the client is killed.
    setsid "$1" "$2" "${{3//\\/proc\\/uptime/{mnt}/uptime}}" "$4" </dev/null >/dev/null 2>&1 &
    echo $! >>{cg}/cgroup.procs
    wait $! ;;
esac
""")
    os.chmod(os.path.join(stubs, "docker"), 0o755)
    env = dict(os.environ, PATH=stubs + ":" + os.environ["PATH"], ZIMMER_WATCHDOG_STATE_DIR=state,
               ZIMMER_WATCHDOG_CGROUP_ROOT=os.path.join(tmp, "cgroup"), ZIMMER_WATCHDOG_PROBE_TIMEOUT="3")

    # An agent stuck on the same daemon, so the waiting-process evidence has something real.
    stuck = subprocess.Popen(["cat", os.path.join(mnt, "anything")], stderr=subprocess.DEVNULL)
    with open(os.path.join(cg, "cgroup.procs"), "w") as f:
        f.write(f"{stuck.pid}\n")

    try:
        for run in range(1, 5):
            started = time.monotonic()
            out = subprocess.run(["bash", SCRIPT], env=env, capture_output=True, text=True, timeout=60)
            took = time.monotonic() - started
            print(out.stdout + out.stderr, flush=True)
            expect(out.returncode == 0 and took < 20, f"run {run} finished by itself in {took:.1f}s")
            expect(len(names()) == 1, f"run {run}: exactly one probe process exists")
        expect(len(received) > 0, f"the daemon really was asked (opcodes {sorted(set(received))})")
        with open(f"/proc/{stuck.pid}/wchan") as f:
            print("wchan of the stuck reader:", f.read(), flush=True)
        expect("1 other process(es) waiting on FUSE" in out.stdout, "the stuck reader was recognised by its wait function")
        with open(alerts) as f:
            body = f.read()
        expect(body.count('"kind": "sysboxfs_hung"') == 1, "reported once across four failing runs")

        os.kill(names()[0], signal.SIGKILL)
        time.sleep(2)
        expect(len(names()) == 1, "the stuck probe survived SIGKILL")
    finally:
        with open(f"/sys/fs/fuse/connections/{connection_id(mnt)}/abort", "w") as f:
            f.write("1")
        stuck.wait(timeout=10)
        libc.umount2(mnt.encode(), 2)

    time.sleep(1)
    expect(names() == [], "the probe exited once the read returned")
    out = subprocess.run(["bash", SCRIPT], env=env, capture_output=True, text=True, timeout=60)
    print(out.stdout, flush=True)
    expect("sysbox-fs OK" in out.stdout, "and the next run reads healthy")


def connection_id(mnt):
    """The minor device number, from mountinfo: stat() on the mount would block."""
    with open("/proc/self/mountinfo") as f:
        for line in f:
            fields = line.split()
            if fields[4] == mnt:
                return fields[2].split(":")[1]
    raise RuntimeError("mount not found")


if __name__ == "__main__":
    main()
