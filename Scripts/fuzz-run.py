#!/usr/bin/env python3
# Driver for the load-pipeline fuzz audit (batch 4). Runs midi-cli
# fuzz-batch over chunks of a generated corpus; on crash/timeout it
# isolates the offending file(s) with fuzz-one and records findings.
#
#   python3 Scripts/fuzz-run.py --stage inspect|loadseek|render \
#       --corpus DIR --backend adlmidi [--chunk 200] [--limit N]
#
# Findings land in --findings DIR (copied seed files + findings.jsonl).
# Exit code 0 = sweep finished (findings, if any, are data, not failure).

import argparse
import json
import resource
import shutil
import subprocess
import sys
import time
from pathlib import Path

PER_FILE_TIMEOUT = {"inspect": 10, "loadseek": 20, "render": 30}


def run(cmd, timeout):
    try:
        # (macOS RLIMIT_AS lowering is broken (EINVAL); memory blowups
        # surface as OOM-kill signals / timeouts instead, recorded as such.)
        proc = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout.decode("utf-8", "replace")
    except subprocess.TimeoutExpired as exc:
        out = (exc.stdout or b"").decode("utf-8", "replace")
        return "timeout", out


def isolate(cli, stage, files, backend, per_file_timeout, findings_dir, manifest):
    found = 0
    for f in files:
        cmd = [cli, "fuzz-one", stage, str(f)]
        if backend:
            cmd += ["--backend", backend]
        if stage == "render":
            cmd += ["--out", "/tmp/fuzz-render-out.wav"]
        rc, out = run(cmd, per_file_timeout)
        if rc == 0 or rc == 3:
            continue
        kind = "timeout" if rc == "timeout" else f"signal{-rc if isinstance(rc, int) else rc}"
        dest = findings_dir / Path(f).name
        shutil.copyfile(f, dest)
        entry = {
            "stage": stage,
            "backend": backend,
            "file": Path(f).name,
            "kind": kind,
            "rc": str(rc),
            "tail": out.strip().splitlines()[-3:],
        }
        with open(findings_dir / "findings.jsonl", "a") as fh:
            fh.write(json.dumps(entry) + "\n")
        print(f"FINDING {kind} {stage} {Path(f).name} rc={rc}", flush=True)
        found += 1
    return found


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", default=".build/release/midi-cli")
    ap.add_argument("--stage", required=True, choices=["inspect", "loadseek", "render"])
    ap.add_argument("--corpus", required=True)
    ap.add_argument("--backend", default=None)
    ap.add_argument("--chunk", type=int, default=200)
    ap.add_argument("--limit", type=int, default=0, help="0 = whole corpus")
    ap.add_argument("--start", type=int, default=0, help="skip first N files")
    ap.add_argument("--findings", default="/tmp/fuzz-findings")
    ap.add_argument("--max-findings", type=int, default=10)
    args = ap.parse_args()

    files = sorted(str(p) for p in Path(args.corpus).glob("*") if p.is_file())
    files = files[args.start :]
    if args.limit:
        files = files[: args.limit]
    per_file = PER_FILE_TIMEOUT[args.stage]
    findings_dir = Path(args.findings)
    findings_dir.mkdir(parents=True, exist_ok=True)
    manifest = findings_dir / "findings.jsonl"
    manifest.touch(exist_ok=True)

    total_ok = total_err = total_findings = 0
    started = time.time()
    def run_segment(segment):
        """Runs one batch segment; on crash, isolates the last FILE printed
        (sequential batch => the crasher), records it, and resumes with the
        remainder. Falls back to per-file isolation if the suspect passes
        individually (timing flake). Returns when the segment is done."""
        nonlocal total_ok, total_err, total_findings
        rest = list(segment)
        while rest:
            listfile = Path("/tmp/fuzz-chunk-list.txt")
            listfile.write_text("\n".join(rest) + "\n")
            cmd = [args.cli, "fuzz-batch", args.stage, str(listfile)]
            if args.backend:
                cmd += ["--backend", args.backend]
            rc, out = run(cmd, per_file * len(rest) + 60)
            if rc == 0:
                for line in out.splitlines():
                    if line.startswith("DONE"):
                        parts = dict(kv.split("=") for kv in line.split()[1:] if "=" in kv)
                        total_ok += int(parts.get("ok", 0))
                        total_err += int(parts.get("err", 0))
                return
            last_file = None
            for line in out.splitlines():
                if line.startswith("FILE "):
                    last_file = line[5:].strip()
            print(f"segment rc={rc} last_file={last_file}; isolating suspect", flush=True)
            if last_file and last_file in rest:
                found = isolate(
                    args.cli, args.stage, [last_file], args.backend,
                    per_file, findings_dir, manifest,
                )
                total_findings += found
                idx = rest.index(last_file)
                # Files before the suspect completed inside the batch:
                # split them exactly by their ERR lines in the captured
                # output (ok == completed - err).
                err_before = sum(1 for line in out.splitlines() if line.startswith("ERR "))
                total_err += err_before
                total_ok += idx - err_before
                rest = rest[idx + 1 :]
                if found == 0:
                    # Suspect passed alone: full isolation of the remainder.
                    total_findings += isolate(
                        args.cli, args.stage, rest, args.backend,
                        per_file, findings_dir, manifest,
                    )
                    return
                if total_findings >= args.max_findings:
                    return
                continue
            total_findings += isolate(
                args.cli, args.stage, rest, args.backend, per_file, findings_dir, manifest
            )
            return

    for base in range(0, len(files), args.chunk):
        run_segment(files[base : base + args.chunk])
        if total_findings >= args.max_findings:
            print("finding cap reached; stopping sweep")
            break
        elapsed = time.time() - started
        print(
            f"progress {min(base + args.chunk, len(files))}/{len(files)} "
            f"ok~{total_ok} err={total_err} findings={total_findings} elapsed={elapsed:.0f}s",
            flush=True,
        )
    print(
        f"SWEEP DONE stage={args.stage} backend={args.backend} files={len(files)} "
        f"ok={total_ok} err={total_err} findings={total_findings} elapsed={time.time() - started:.0f}s"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
