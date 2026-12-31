"""Linux download controller. Keep control responsive even when stdout stalls."""
import ctypes
import os
import select
import signal
import struct
import sys
import time


def frame(payload):
    return struct.pack(">I", len(payload)) + payload


def terminate(pid):
    # A stopped process must be continued to handle its pending TERM.
    for sig in (signal.SIGTERM, signal.SIGCONT):
        try:
            os.killpg(pid, sig)
        except ProcessLookupError:
            break
    deadline = time.monotonic() + 1
    while True:
        try:
            child, _ = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return
        if child == 0:
            if time.monotonic() >= deadline:
                try:
                    os.killpg(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            time.sleep(0.025)


def run(pid, output):
    pending = bytearray()
    incoming = bytearray()
    generation = -1
    expires = 0
    running = False
    os.set_blocking(1, False)
    while True:
        if running and time.monotonic() >= expires:
            os.killpg(pid, signal.SIGSTOP)
            running = False

        # Leave the launcher unreaped until group teardown to pin its PID.
        result = os.waitid(os.P_PID, pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
        if result:
            return (result.si_status if result.si_code == os.CLD_EXITED else 128 + result.si_status), pending

        readers = [0]
        if output is not None and len(pending) < 131072:
            readers.append(output)
        ready, writable, _ = select.select(readers, [1] if pending else [], [], 0.05)
        if 0 in ready:
            data = os.read(0, 4096)
            if not data:
                return 1, bytearray()
            incoming.extend(data)
            while len(incoming) >= 4:
                size = struct.unpack(">I", incoming[:4])[0]
                if len(incoming) < size + 4:
                    break
                line = incoming[4:4 + size]
                del incoming[:4 + size]
                if not line.strip():
                    return 1, bytearray()
                seq, deadline = map(int, line.split())
                if seq > generation:
                    generation = seq
                    remaining = min(2.5, deadline / 1000 - time.time())
                    expires = time.monotonic() + remaining
                    if running != (remaining > 0):
                        running = remaining > 0
                        os.killpg(pid, signal.SIGCONT if running else signal.SIGSTOP)
                    pending.extend(frame(b"A" + str(seq).encode()))
        if output in ready:
            chunk = os.read(output, 65536)
            if chunk:
                pending.extend(frame(b"D" + chunk))
            else:
                output = None
        if writable:
            del pending[:os.write(1, pending)]


def main():
    # Adopt orphaned ffmpeg processes when the launcher exits first.
    if ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) != 0:  # PR_SET_CHILD_SUBREAPER
        raise OSError("cannot supervise download descendants")
    reader, writer = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.setsid()
        os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
        os.dup2(writer, 1)
        if sys.argv[1] == "merge":
            os.dup2(writer, 2)
        os.kill(os.getpid(), signal.SIGSTOP)
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
        os.execvp(sys.argv[2], sys.argv[2:])

    os.close(writer)
    _, status = os.waitpid(pid, os.WUNTRACED)
    if not os.WIFSTOPPED(status):
        return 1
    try:
        os.write(1, frame(b"R"))
        code, pending = run(pid, reader)
    finally:
        terminate(pid)

    os.set_blocking(1, True)
    with open(1, "wb", closefd=False) as stream:
        stream.write(pending)
        while chunk := os.read(reader, 65536):
            stream.write(frame(b"D" + chunk))
        stream.write(frame(b"X"))
    return code


if __name__ == "__main__":
    sys.exit(main())
