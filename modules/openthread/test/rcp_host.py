"""Drive two consecutive OpenThread POSIX CLI sessions against the same RCP."""

import os
import pathlib
import pty
import select
import subprocess
import sys
import tempfile
import time
import tty


class Cli:
    def __init__(self, executable, device, state_dir):
        self.process = subprocess.Popen(
            [executable, "--data-path", state_dir, "--verbose", f"spinel+hdlc+uart://{device}"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        self.pending = b""

    def prompt(self, timeout=5):
        end = time.monotonic() + timeout
        while b"> " not in self.pending:
            fd = self.process.stdout.fileno()
            if not select.select([fd], [], [], max(0, end - time.monotonic()))[0]:
                raise RuntimeError(f"ot-cli prompt timed out: {self.pending!r}")
            data = os.read(fd, 4096)
            if not data:
                raise RuntimeError(f"ot-cli exited: {self.process.wait()}")
            self.pending += data
        response, self.pending = self.pending.split(b"> ", 1)
        return response

    def command(self, text):
        self.process.stdin.write(text.encode() + b"\n")
        self.process.stdin.flush()
        response = self.prompt()
        if b"Done" not in response.splitlines():
            raise RuntimeError(f"ot-cli {text!r}: {response!r}")
        return response

    def leader(self):
        for _ in range(80):
            if b"leader" in self.command("state").splitlines():
                return
            time.sleep(0.25)
        raise RuntimeError("ot-cli did not become leader")

    def close(self):
        self.process.kill()
        self.process.wait(timeout=5)
        self.process.stdin.close()
        self.process.stdout.close()


def run(rcp, cli):
    master, slave = pty.openpty()
    try:
        tty.setraw(slave)
        os.set_blocking(master, False)
        device = os.ttyname(slave)
        with tempfile.TemporaryDirectory(prefix="rcp-host-") as directory:
            state_dir = str(pathlib.Path(directory) / "state")
            os.mkdir(state_dir)
            audit_path = pathlib.Path(directory) / "counters"
            with audit_path.open("wb") as audit, subprocess.Popen(
                [rcp, str(master)], stdin=subprocess.PIPE, stdout=audit, pass_fds=(master,)
            ) as server:
                previous = []
                try:
                    for first in (True, False):
                        host = Cli(cli, device, state_dir)
                        try:
                            host.prompt()
                            host.command("version")
                            if first:
                                host.command("dataset init new")
                                host.command("dataset channel 15")
                                host.command("dataset commit active")
                            host.command("extaddr 0200000000000001")
                            host.command("ifconfig up")
                            host.command("thread start")
                            host.leader()
                            host.command("udp open")
                            host.command("udp send ff02::1 12345 rcp-test")
                            deadline = time.monotonic() + 2
                            while len(audit_path.read_text().splitlines()) == len(previous):
                                if time.monotonic() >= deadline:
                                    raise RuntimeError("passive listener captured no secured frames")
                                time.sleep(0.02)
                        finally:
                            host.close()
                        observed = audit_path.read_text().splitlines()
                        current = observed[len(previous):]
                        if not current:
                            raise RuntimeError("passive listener captured no secured frames")
                        if set(current).intersection(previous):
                            raise RuntimeError("frame counter repeated after host restart")
                        previous = observed
                finally:
                    server.stdin.close()
                    if server.wait(timeout=5) != 0:
                        raise RuntimeError("simulated RCP or air-frame audit failed")
    finally:
        os.close(master)
        os.close(slave)


if __name__ == "__main__":
    run(*sys.argv[1:])
