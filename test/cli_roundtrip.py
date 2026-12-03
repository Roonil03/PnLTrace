"""Run from the repository root after building the kernel and the escript."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


def run(*args, success=True, env=None):
    proc = subprocess.run(
        ["escript", "pnltrace", *args], capture_output=True, check=False, env=env
    )
    if success:
        assert proc.returncode == 0, proc.stderr
        return proc.stdout
    assert (
        proc.returncode == 1
        and not proc.stdout
        and proc.stderr.startswith(b"pnltrace: ")
    ), proc
    return proc.stderr


def parsing_limits(root, kernel, options, store):
    """Small generated fixtures exercise the same limits through both executables."""
    ledger = root / "bounded.tsv"

    def check(text, accepted=True, diagnostic=b""):
        ledger.write_bytes(text)
        proc = subprocess.run([kernel, ledger], capture_output=True, check=False)
        if accepted:
            assert proc.returncode == 0 and not proc.stderr, proc
            identity = run("capture", "--input", ledger, *options).decode("ascii").strip()
            assert (store / identity / "result.json").read_bytes().rstrip(b"\n") == proc.stdout.rstrip(b"\n")
        else:
            assert proc.returncode == 1 and not proc.stdout and diagnostic in proc.stderr, proc
            assert diagnostic in run("capture", "--input", ledger, *options, success=False)

    header = b"V\t1\t" + b"0" * (4096 - 4)
    check(header)
    check(header + b"\r\n")
    check(header + b"0", False, b"record byte limit")
    identifier = "é".encode() * 128
    check(b"V\t1\t0\nP\t" + identifier + b"\ts\tg\t0\t0\t0\n")
    check(b"V\t1\t0\nP\t" + identifier + b"x\ts\tg\t0\t0\t0\n", False, b"identifier byte limit")
    rows = b"V\t1\t0\n" + b"".join(f"P\tI{i}\ts\tg\t0\t0\t0\n".encode() for i in range(10_000))
    check(rows)
    check(rows + b"P\textra\ts\tg\t0\t0\t0\n", False, b"row count limit")
    sized = bytearray(b"V\t1\t0\n")
    index = 0
    while len(sized) < 1_048_576:
        size = min(4097, 1_048_576 - len(sized))
        prefix = f"P\tI{index}\ts\tg\t".encode()
        sized.extend(prefix + b"0" * (size - len(prefix) - 5) + b"\t0\t0\n")
        index += 1
    check(bytes(sized))
    check(bytes(sized[:-5] + b"0" + sized[-5:]), False, b"input byte limit")
    for record in (b"P\t", b"T\t"):
        check(b"V\t1\t0\n" + record + b"\t" * 100, False, b"field count")
    for value in (b"+" + b"0" * 4000 + b"9223372036854775807",
                  b"-" + b"0" * 4000 + b"9223372036854775808", b"-" + b"0" * 4000):
        check(b"V\t1\t" + value)
    check(b"V\t1\t" + b"9" * 4000, False, b"integer")

    # A byte-limit canonical ledger without its final LF would grow by one byte.
    canonical = bytearray(b"V\t1\t0\n")
    for i in range(4096):
        size = 256 if i < 4095 else 251
        prefix = f"P\tI{i:04d}".encode()
        suffix = b"\ts\tg\t0\t0\t0\n"
        canonical.extend(prefix + b"x" * (size - len(prefix) - len(suffix)) + suffix)
    assert len(canonical) == 1_048_577
    ledger.write_bytes(canonical[:-1])
    proc = subprocess.run([kernel, ledger], capture_output=True, check=False)
    assert proc.returncode == 0, proc.stderr
    assert b"input byte limit" in run("capture", "--input", ledger, *options, success=False)


def main():
    missing_kernel = run("capture", success=False)
    assert missing_kernel.splitlines()[0] == b"pnltrace: missing required --kernel option"
    assert b"Usage:" in missing_kernel
    binary = Path("build") / (
        "Release/pnltrace-kernel.exe" if os.name == "nt" else "pnltrace-kernel"
    )
    with tempfile.TemporaryDirectory(prefix="pnltrace cli ") as directory:
        root = Path(directory)
        kernel = root / binary.name
        shutil.copy2(binary, kernel)
        ledger = root / "example input.tsv"
        shutil.copyfile("examples/trades.tsv", ledger)
        store = root / "saved runs"
        options = ["--kernel", kernel, "--store", store, "--timeout-ms", "30000"]
        for invalid_timeout in ("0", "-1", "2147483648", "abc"):
            run("capture", "--input", ledger, "--kernel", kernel, "--store", store,
                "--timeout-ms", invalid_timeout, success=False)
        for invalid_limit in ("0", "-1", "2147483648", "abc"):
            run("capture", "--input", ledger, "--kernel", kernel, "--store", store,
                "--max-output-bytes", invalid_limit, success=False)
        assert not store.exists()
        capture = ["capture", "--input", ledger, *options]
        snapshot_id = run(*capture).decode("ascii").strip()
        assert re.fullmatch("[0-9a-f]{64}", snapshot_id)
        # The installed escript carries its supervisor. Its source tree and
        # native build directory are not needed from the invocation directory.
        installed = root / "installed cli"
        installed.mkdir()
        cli = installed / "pnltrace"
        shutil.copy2("pnltrace", cli)
        standalone = subprocess.run(
            [shutil.which("escript"), str(cli), *map(str, capture)],
            cwd=installed, capture_output=True, check=False,
        )
        assert standalone.returncode == 0, standalone.stderr
        assert standalone.stdout.decode("ascii").strip() == snapshot_id
        snapshot = store / snapshot_id
        metadata_path = snapshot / "metadata.json"
        original_metadata = metadata_path.read_bytes()
        assert run(*capture).decode("ascii").strip() == snapshot_id
        assert metadata_path.read_bytes() == original_metadata

        result_file = snapshot / "result.json"
        saved = result_file.read_bytes()
        replay = ["replay", snapshot_id, *options]
        assert run(*replay) == saved
        assert run(*replay, "--max-output-bytes", str(len(saved))) == saved
        error = run(*capture, "--max-output-bytes", str(len(saved) - 1), success=False)
        assert f"kernel stdout exceeded {len(saved) - 1} bytes".encode() in error
        error = run(*replay, "--max-output-bytes", str(len(saved) - 1), success=False)
        assert f"snapshot result.json exceeds {len(saved) - 1} bytes".encode() in error
        assert sorted(path.name for path in store.iterdir()) == [snapshot_id]
        result = json.loads(saved)
        assert (result["recorded_pnl"], result["explained_pnl"], result["residual"]) == (1460, 1460, 0)
        meta = json.loads(original_metadata)
        digests = [hashlib.sha256(path.read_bytes()).hexdigest() for path in
                   (snapshot / "input.tsv", kernel, result_file)]
        assert digests == [meta[key] for key in ("input_sha256", "kernel_sha256", "result_sha256")]
        identity = ("\n".join(["pnltrace-snapshot-v1", *digests]) + "\n").encode("ascii")
        assert hashlib.sha256(identity).hexdigest() == snapshot_id

        unicode_ledger = root / "unicode.tsv"
        unicode_ledger.write_text(
            ledger.read_text(encoding="utf-8").replace("ACME", "é信号😀"),
            encoding="utf-8",
        )
        unicode_id = run("capture", "--input", unicode_ledger, *options).decode("ascii").strip()
        unicode_saved = (store / unicode_id / "result.json").read_bytes()
        assert json.loads(unicode_saved)["positions"][0]["instrument"] == "é信号😀"
        assert run("replay", unicode_id, *options) == unicode_saved
        c_locale = {**os.environ, "LC_ALL": "C", "LANG": "C"}
        assert run("replay", unicode_id, *options, env=c_locale) == unicode_saved

        overflow = root / "overflow.tsv"
        overflow.write_bytes(b"V\t1\t0\nP\tA\ts\tg\t9223372036854775807\t0\t2\n")
        failure = subprocess.run(
            ["escript", "pnltrace", "capture", "--input", overflow, *options],
            capture_output=True,
        )
        assert failure.returncode == 1 and not failure.stdout, failure
        assert b"integer overflow" in failure.stderr, failure.stderr

        parsing_limits(root, kernel, options, store)

        result_file.write_bytes(saved + b" ")
        run(*replay, success=False)
        result_file.write_bytes(saved)
        with kernel.open("ab") as stream:
            stream.write(b"changed executable")
        run(*replay, success=False)


if __name__ == "__main__":
    main()
