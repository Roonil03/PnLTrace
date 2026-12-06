"""Exercise the packaged viewer with the bundled ACME ledgers."""
import json
import os
from pathlib import Path
import queue
import re
import shutil
import subprocess
import tempfile
import threading
from urllib.error import HTTPError
from urllib.request import Request, urlopen


def request(base, path, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    headers = {"Content-Type": "application/json", "Origin": base.rstrip("/")}
    with urlopen(Request(base + path, data=data, headers=headers), timeout=60) as response:
        body = response.read()
        return json.loads(body) if path.startswith("api/") else body


def main():
    cli = Path("pnltrace").resolve()
    viewer = Path("priv/viewer")
    kernel = Path(os.environ.get("PNLTRACE_KERNEL") or (
        "build/Release/pnltrace-kernel.exe" if os.name == "nt" else "build/pnltrace-kernel"
    )).resolve()
    with tempfile.TemporaryDirectory() as temp:
        store = Path(temp, "store")
        executable = Path(temp, kernel.name)
        shutil.copy2(kernel, executable)
        options = ["--store", store, "--kernel", executable]
        ids = [subprocess.check_output(
            ["escript", cli, "capture", "--input", ledger, *options], text=True
        ).strip() for ledger in ("examples/trades.tsv", "examples/trades-corrected.tsv")]
        before = {p: p.read_bytes() for p in store.rglob("*") if p.is_file()}
        server = subprocess.Popen(["escript", cli, "viewer", *options], cwd=temp,
                                  stdout=subprocess.PIPE, text=True)
        try:
            ready = queue.Queue()
            threading.Thread(target=lambda: ready.put(server.stdout.readline()), daemon=True).start()
            base = re.search(r"http://127[.]0[.]0[.]1:[0-9]+/", ready.get(timeout=45))[0]
            assert b"<html" in request(base, "").lower()
            for asset in ("app.js", "app.css"):
                assert request(base, asset) == (viewer / "dist" / asset).read_bytes()
            for asset in ("terrain.svg", "share.png"):
                assert request(base, asset) == (viewer / asset).read_bytes()
            assert len(request(base, "api/snapshots")["snapshots"]) == 2
            route = "api/snapshots/" + ids[0]
            sample = request(base, route)["result"]
            assert [sample[k] for k in ("recorded_pnl", "explained_pnl", "residual")] == ["1460", "1460", "0"]
            assert request(base, route + "/verify", {})["verified"] is True
            preview = request(base, route + "/preview", {"fill_id": "fill_001", "reference_price": "10010"})
            assert preview["result"]["components"]["signal_pnl"] == "450"
            assert preview["result"]["components"]["execution_pnl"] == "30"
            assert preview["result"]["explained_pnl"] == "1460"
            assert preview["result"]["residual"] == "0"
            cmp = request(base, f"api/compare?left={ids[0]}&right={ids[1]}&same_period=true")
            assert cmp["right"]["result"]["explained_pnl"] == "1327"
            assert cmp["right"]["result"]["residual"] == "13"
            with executable.open("ab") as changed:
                changed.write(b"checksum mismatch")
            try:
                request(base, route + "/verify", {})
            except HTTPError as error:
                assert 400 <= error.code < 500 and b"checksum" in error.read().lower()
            else:
                raise AssertionError("Replay accepted a changed executable")
            assert before == {p: p.read_bytes() for p in store.rglob("*") if p.is_file()}
        finally:
            if server.poll() is None:
                if os.name == "nt":
                    subprocess.run(["taskkill", "/PID", str(server.pid), "/T", "/F"], check=False)
                else:
                    server.terminate()
            server.wait(timeout=20)


if __name__ == "__main__":
    main()
