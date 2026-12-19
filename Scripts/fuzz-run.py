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
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PER_FILE_TIMEOUT = {
    "inspect": 10,
    "loadseek": 20,
    "render": 30,
    "loop": 30,
    "live": 20,
    "export": 60,
    "export-cancel": 30,
}


def run(cmd, timeout, env=None, cwd=None):
    try:
        # (macOS RLIMIT_AS lowering is broken (EINVAL); memory blowups
        # surface as OOM-kill signals / timeouts instead, recorded as such.)
        proc = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=timeout,
            env=env,
            cwd=cwd,
        )
        return proc.returncode, proc.stdout.decode("utf-8", "replace")
    except subprocess.TimeoutExpired as exc:
        out = (exc.stdout or b"").decode("utf-8", "replace")
        return "timeout", out


def isolate(cli, stage, files, backend, per_file_timeout, findings_dir, manifest, extra=(), seed0=0):
    found = 0
    for pos, f in enumerate(files):
        cmd = [cli, "fuzz-one", stage, str(f)]
        if backend:
            cmd += ["--backend", backend]
        cmd += list(extra)
        if stage in ("live", "export-cancel"):
            cmd += ["--seed", str(seed0 + pos)]
        if stage == "render":
            cmd += ["--out", f"/tmp/fuzz-render-out-{os.getpid()}.wav"]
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
    ap.add_argument(
        "--stage", required=True,
        choices=["inspect", "loadseek", "render", "loop", "live", "export", "export-cancel", "app-export"],
    )
    ap.add_argument("--corpus", required=True)
    ap.add_argument("--backend", default=None)
    ap.add_argument("--format", default=None, help="export WAV format: pcm16|pcm24|float32")
    ap.add_argument("--transcode", default=None, help="export transcode: flac|alac|aiff|m4a")
    ap.add_argument("--loop-mode", default=None, help="loop stage: infinite (default count(3,fade))")
    ap.add_argument("--seed-base", type=int, default=0)
    ap.add_argument("--repo", default=".", help="repo root for app-export swift test")
    ap.add_argument("--chunk", type=int, default=200)
    ap.add_argument("--limit", type=int, default=0, help="0 = whole corpus")
    ap.add_argument("--start", type=int, default=0, help="skip first N files")
    ap.add_argument("--app-export-scratch", default=None, help="swift --scratch-path for app-export (default: mkdtemp)")
    ap.add_argument("--findings", default="/tmp/fuzz-findings")
    ap.add_argument("--max-findings", type=int, default=10)
    args = ap.parse_args()
    if args.app_export_scratch is None:
        args.app_export_scratch = tempfile.mkdtemp(prefix="rmp-app-export-")

    files = sorted(str(p) for p in Path(args.corpus).glob("*") if p.is_file())
    files = files[args.start :]
    if args.limit:
        files = files[: args.limit]
    per_file = PER_FILE_TIMEOUT.get(args.stage, 120)
    findings_dir = Path(args.findings)
    findings_dir.mkdir(parents=True, exist_ok=True)
    manifest = findings_dir / "findings.jsonl"
    manifest.touch(exist_ok=True)

    total_ok = total_err = total_findings = 0
    started = time.time()
    extra: list[str] = []
    if args.format:
        extra += ["--format", args.format]
    if args.transcode:
        extra += ["--transcode", args.transcode]
    if args.loop_mode:
        extra += ["--loop", args.loop_mode]

    def unique_listfile(segment):
        fd, name = tempfile.mkstemp(prefix="fuzz-list-", suffix=".txt")
        with os.fdopen(fd, "w") as fh:
            fh.write("\n".join(segment) + "\n")
        return Path(name)

    def run_segment(segment, seg_base):
        """Runs one batch segment; on crash, isolates the last FILE printed
        (sequential batch => the crasher), records it, and resumes with the
        remainder. Falls back to per-file isolation if the suspect passes
        individually (timing flake). Returns when the segment is done."""
        nonlocal total_ok, total_err, total_findings
        rest = list(segment)
        rest_base = seg_base
        while rest:
            listfile = unique_listfile(rest)
            try:
                cmd = [args.cli, "fuzz-batch", args.stage, str(listfile)]
                if args.backend:
                    cmd += ["--backend", args.backend]
                cmd += extra
                if args.stage in ("live", "export-cancel"):
                    cmd += ["--seed", str(args.seed_base + rest_base)]
                rc, out = run(cmd, per_file * len(rest) + 60)
            finally:
                listfile.unlink(missing_ok=True)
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
                idx = rest.index(last_file)
                found = isolate(
                    args.cli, args.stage, [last_file], args.backend,
                    per_file, findings_dir, manifest, extra, args.seed_base + rest_base + idx,
                )
                total_findings += found
                # Files before the suspect completed inside the batch:
                # split them exactly by their ERR lines in the captured
                # output (ok == completed - err).
                err_before = sum(1 for line in out.splitlines() if line.startswith("ERR "))
                total_err += err_before
                total_ok += idx - err_before
                rest = rest[idx + 1 :]
                rest_base += idx + 1
                if found == 0:
                    # Suspect passed alone: full isolation of the remainder.
                    total_findings += isolate(
                        args.cli, args.stage, rest, args.backend,
                        per_file, findings_dir, manifest, extra, args.seed_base + rest_base,
                    )
                    return
                if total_findings >= args.max_findings:
                    return
                continue
            total_findings += isolate(
                args.cli, args.stage, rest, args.backend, per_file, findings_dir, manifest,
                extra, args.seed_base + rest_base,
            )
            return

    def run_app_export(segment):
        """Drives the RMP_FUZZ_EXPORT gated MidiPlayerAppTests gate in a
        subprocess per chunk. On failure, bisects the list to the single
        offending file and records it as a finding."""
        nonlocal total_ok, total_err, total_findings
        seg = list(segment)
        while seg:
            listfile = unique_listfile(seg)
            env = dict(os.environ, RMP_FUZZ_EXPORT="1", RMP_FUZZ_EXPORT_LIST=str(listfile))
            try:
                rc, out = run(
                    ["swift", "test", "--scratch-path", args.app_export_scratch, "--filter", "fuzzAppExportGate"],
                    timeout=600 + 120 * len(seg),
                    env=env,
                    cwd=args.repo,
                )
            finally:
                listfile.unlink(missing_ok=True)
            with open(findings_dir / "app-export-gate.log", "a") as log:
                log.write(out + "\n")
            processed = sum(1 for line in out.splitlines() if line.startswith("APPEXPORT"))
            if rc == 0:
                total_ok += processed or len(seg)
                return
            print(f"app-export segment rc={rc} processed={processed}; bisecting", flush=True)
            if len(seg) == 1:
                f = seg[0]
                dest = findings_dir / Path(f).name
                shutil.copyfile(f, dest)
                entry = {
                    "stage": "app-export", "backend": None, "file": Path(f).name,
                    "kind": "timeout" if rc == "timeout" else f"signal{-rc if isinstance(rc, int) else rc}",
                    "rc": str(rc), "tail": out.strip().splitlines()[-3:],
                }
                with open(findings_dir / "findings.jsonl", "a") as fh:
                    fh.write(json.dumps(entry) + "\n")
                print(f"FINDING app-export {Path(f).name} rc={rc}", flush=True)
                total_findings += 1
                return
            mid = len(seg) // 2
            run_app_export(seg[:mid])
            if total_findings >= args.max_findings:
                return
            run_app_export(seg[mid:])
            return

    for base in range(0, len(files), args.chunk):
        if args.stage == "app-export":
            run_app_export(files[base : base + args.chunk])
        else:
            run_segment(files[base : base + args.chunk], base)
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
