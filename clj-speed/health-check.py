#!/usr/bin/env python3
"""Health check and metrics report for clojure-lsp-fast and fastlein REPL."""

import argparse
import datetime
import glob
import json
import os
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

HOME = Path.home()
STARTS_LOG = Path(os.environ.get("CLJ_SPEED_LOG", HOME / ".cache/clj-speed/starts.jsonl"))
LSP_DIR = HOME / ".local/clojure-lsp-fast"
FASTLEIN_DIR = HOME / ".local/share/fastlein"
LOCAL_BIN = HOME / ".local/bin"
FASTLEIN_CACHE = Path(os.environ.get("FASTLEIN_CACHE", HOME / ".cache/fastlein"))
LSP_CACHE = HOME / ".cache/clojure-lsp"
REPL_CACHE = HOME / ".cache/zed-clojure-repl"
KONDO_INC_CACHE = HOME / ".cache/kondo-inc"
ARDOQ_API_ROOT = HOME / "Documents/work/ardoq-api"
ZED_SETTINGS = HOME / ".config/zed/settings.json"
ZED_BIN = Path("/Applications/Zed Clojure.app/Contents/MacOS/zed")


def dir_mb(path: Path) -> float:
    if not path.exists():
        return 0.0
    try:
        out = subprocess.check_output(["du", "-sk", str(path)], text=True, stderr=subprocess.DEVNULL)
        return int(out.split()[0]) / 1024.0
    except (OSError, subprocess.SubprocessError, ValueError):
        return 0.0


def parse_ts(ts: str) -> datetime.datetime | None:
    try:
        return datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    except ValueError:
        return None


def pct(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    idx = min(len(s) - 1, max(0, int(round((p / 100.0) * (len(s) - 1)))))
    return s[idx]


def check_zed_and_install(issues: list[str]) -> dict:
    info = {}
    if ZED_SETTINGS.exists():
        text = ZED_SETTINGS.read_text(errors="replace")
        info["zed_lsp_wired"] = str(LSP_DIR / "clojure-lsp") in text
        if not info["zed_lsp_wired"]:
            issues.append(f"Zed settings ({ZED_SETTINGS}) do not point clojure-lsp to {LSP_DIR / 'clojure-lsp'}")
    else:
        info["zed_lsp_wired"] = False
        issues.append(f"Zed settings missing: {ZED_SETTINGS}")

    info["zed_bin_exists"] = ZED_BIN.exists()
    if ZED_BIN.exists():
        res = subprocess.run(["grep", "-aq", "startrepl", str(ZED_BIN)])
        info["zed_uses_startrepl"] = res.returncode == 0
        if not info["zed_uses_startrepl"]:
            issues.append(f"{ZED_BIN} does not reference startrepl")
    else:
        info["zed_uses_startrepl"] = False

    launcher = LSP_DIR / "clojure-lsp"
    jar = LSP_DIR / "clojure-lsp-standalone.jar"
    aot = LSP_DIR / "clojure-lsp.aot"
    jdk_file = LSP_DIR / "clojure-lsp.jdk"
    depscan = LSP_DIR / "depscan"

    info["lsp_launcher"] = launcher.exists() and os.access(launcher, os.X_OK)
    info["lsp_depscan"] = depscan.exists() and os.access(depscan, os.X_OK)
    info["lsp_aot_ok"] = False

    if not info["lsp_launcher"]:
        issues.append(f"Missing or non-executable LSP launcher: {launcher}")
    else:
        launcher_text = launcher.read_text(errors="replace")
        m = re.search(r"^JH='([^']+)'", launcher_text, re.M)
        jh = Path(m.group(1)) if m else None
        if not jh or not (jh / "bin/java").exists():
            issues.append(f"LSP JDK missing ({jh}); needs AOT rebuild via auto-repair.sh")
        elif not aot.exists() or aot.stat().st_size == 0:
            issues.append("LSP AOT cache missing; needs rebuild via auto-repair.sh")
        elif jar.exists() and jar.stat().st_mtime > aot.stat().st_mtime:
            issues.append("LSP jar is newer than clojure-lsp.aot; needs AOT rebuild")
        elif not jdk_file.exists() or not (jh / "release").exists():
            issues.append("LSP JDK release file missing; cannot verify AOT match")
        elif (jh / "release").read_text(errors="replace") != jdk_file.read_text(errors="replace"):
            issues.append("LSP JDK release changed since AOT build; needs rebuild via auto-repair.sh")
        else:
            info["lsp_aot_ok"] = True

    info["fastlein_on"] = (FASTLEIN_DIR / "fastlein").exists() and not (FASTLEIN_DIR / "off").exists()
    if not info["fastlein_on"]:
        issues.append("fastlein is OFF or missing")

    return info


def check_fastlein_cache(issues: list[str]) -> dict:
    images_root = FASTLEIN_CACHE / "images/images"
    full_images = 0
    delta_images = 0
    failed_images = []
    missing_aot_full = []

    if images_root.exists():
        for gen in images_root.glob("*/gen-*"):
            if not gen.is_dir() or not (gen / "meta").exists():
                continue
            is_delta = (gen / "base").exists()
            if is_delta:
                delta_images += 1
            else:
                full_images += 1
                if not (gen / "app.aot").exists():
                    missing_aot_full.append(gen.name)
            if (gen / "failed").exists():
                failed_images.append(gen.name)

    if failed_images:
        issues.append(f"fastlein has {len(failed_images)} set-aside failed image(s): {', '.join(failed_images)}")
    if missing_aot_full:
        issues.append(f"fastlein has {len(missing_aot_full)} full image(s) without app.aot: {', '.join(missing_aot_full)}")

    main_built = list((FASTLEIN_CACHE / "main").glob("*.built")) if (FASTLEIN_CACHE / "main").exists() else []
    main_info = [p.read_text(errors="replace").strip() for p in main_built]
    if not main_info:
        issues.append("fastlein main branch is not prepared (run `fastlein :prepare` in ardoq-api)")

    fastlein_mb = dir_mb(FASTLEIN_CACHE)
    lsp_mb = dir_mb(LSP_CACHE)
    repl_mb = dir_mb(REPL_CACHE)
    kondo_mb = dir_mb(KONDO_INC_CACHE)
    if fastlein_mb > 18000:
        issues.append(f"fastlein cache is large: {fastlein_mb:.0f} MB")
    if lsp_mb > 4000:
        issues.append(f"clojure-lsp cache is large: {lsp_mb:.0f} MB")
    if kondo_mb > 2000:
        issues.append(f"kondo-inc cache is large: {kondo_mb:.0f} MB")

    return {
        "full_images": full_images,
        "delta_images": delta_images,
        "failed_images": failed_images,
        "main_prepared": main_info,
        "disk_mb": {
            "fastlein": round(fastlein_mb),
            "clojure_lsp": round(lsp_mb),
            "zed_repl": round(repl_mb),
            "kondo_inc": round(kondo_mb),
        },
    }


def check_lint_fmt(issues: list[str]) -> dict:
    bins = {name: (LOCAL_BIN / name).exists() and os.access(LOCAL_BIN / name, os.X_OK) for name in ("fastfmt", "fastlint", "cljfmt-fast", "kondo-inc")}
    for name, ok in bins.items():
        if not ok:
            issues.append(f"Missing or non-executable {LOCAL_BIN / name}")

    cljfmt_ver = None
    kondo_ver = None
    if bins["cljfmt-fast"]:
        res = subprocess.run([str(LOCAL_BIN / "cljfmt-fast"), "--version"], capture_output=True, text=True, timeout=10)
        m = re.search(r"cljfmt\s+([0-9][^\s]*)", res.stdout)
        if m:
            cljfmt_ver = m.group(1)
    if bins["kondo-inc"]:
        res = subprocess.run([str(LOCAL_BIN / "kondo-inc"), "--version"], capture_output=True, text=True, timeout=10)
        m = re.search(r"clj-kondo\s+v?([0-9][^\s]*)", res.stdout)
        if m:
            kondo_ver = m.group(1)

    proj_cljfmt = None
    proj_kondo = None
    proj_file = ARDOQ_API_ROOT / "project.clj"
    if proj_file.exists():
        text = proj_file.read_text(errors="replace")
        m1 = re.search(r'lein-cljfmt\s+"([^"]+)"', text)
        if m1:
            proj_cljfmt = m1.group(1)
        m2 = re.search(r'lein-clj-kondo\s+"([^"]+)"', text)
        if m2:
            proj_kondo = m2.group(1)
        if cljfmt_ver and proj_cljfmt and cljfmt_ver != proj_cljfmt:
            issues.append(f"cljfmt version drift: fastfmt is {cljfmt_ver} but ardoq-api/project.clj uses {proj_cljfmt}")
        if kondo_ver and proj_kondo and kondo_ver != proj_kondo:
            issues.append(f"clj-kondo version drift: fastlint is {kondo_ver} but ardoq-api/project.clj uses {proj_kondo}")

    git_cfg = {}
    if ARDOQ_API_ROOT.exists():
        for key in ("fastfmt.paths", "fastlint.args"):
            res = subprocess.run(["git", "-C", str(ARDOQ_API_ROOT), "config", "--get", key], capture_output=True, text=True, timeout=5)
            val = res.stdout.strip() if res.returncode == 0 else ""
            git_cfg[key] = bool(val)
            if not val:
                issues.append(f"git config {key} is not set in {ARDOQ_API_ROOT}")

    return {
        "bins": bins,
        "cljfmt_version": cljfmt_ver,
        "project_cljfmt_version": proj_cljfmt,
        "kondo_version": kondo_ver,
        "project_kondo_version": proj_kondo,
        "git_config": git_cfg,
    }


def analyze_starts_log(days: int, issues: list[str]) -> dict:
    cutoff = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=days)
    repl_rows = []
    lsp_rows = []
    repair_rows = []
    fastfmt_rows = []
    fastlint_rows = []

    if STARTS_LOG.exists():
        for line in STARTS_LOG.read_text(errors="replace").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            dt = parse_ts(rec.get("ts", ""))
            if dt and dt < cutoff:
                continue
            tool = rec.get("tool")
            if tool == "repl":
                repl_rows.append(rec)
            elif tool == "lsp":
                lsp_rows.append(rec)
            elif tool == "lsp-repair":
                repair_rows.append(rec)
            elif tool == "fastfmt":
                fastfmt_rows.append(rec)
            elif tool == "fastlint":
                fastlint_rows.append(rec)

    repl_durs = [r["duration_ms"] for r in repl_rows if r.get("ok") and isinstance(r.get("duration_ms"), (int, float))]
    repl_fails = [r for r in repl_rows if not r.get("ok")]
    repl_slow_fallbacks = [r for r in repl_rows if r.get("ok") and not r.get("fast_path")]
    lsp_fallbacks = [r for r in lsp_rows if not r.get("fast_path")]
    repair_fails = [r for r in repair_rows if not r.get("ok")]
    fastfmt_durs = [r["duration_ms"] for r in fastfmt_rows if r.get("ok") and isinstance(r.get("duration_ms"), (int, float))]
    fastfmt_fails = [r for r in fastfmt_rows if not r.get("ok")]
    fastlint_durs = [r["duration_ms"] for r in fastlint_rows if r.get("ok") and isinstance(r.get("duration_ms"), (int, float))]
    fastlint_fails = [r for r in fastlint_rows if not r.get("ok")]

    if repl_fails:
        issues.append(f"{len(repl_fails)} failed REPL start(s) in last {days}d (last: {repl_fails[-1].get('reason')})")
    if repl_slow_fallbacks:
        issues.append(f"{len(repl_slow_fallbacks)} slow/fallback REPL start(s) in last {days}d (last: {repl_slow_fallbacks[-1].get('reason')})")
    if repl_durs and statistics.median(repl_durs) > 12000:
        issues.append(f"REPL median start time is elevated: {statistics.median(repl_durs)/1000:.1f}s")
    if lsp_fallbacks:
        issues.append(f"{len(lsp_fallbacks)} non-AOT LSP start(s) in last {days}d (last: {lsp_fallbacks[-1].get('reason')})")
    if repair_fails:
        issues.append(f"{len(repair_fails)} failed LSP auto-repair(s) in last {days}d (last: {repair_fails[-1].get('detail')})")
    if fastfmt_fails:
        issues.append(f"{len(fastfmt_fails)} fastfmt tool error(s) in last {days}d (last: {fastfmt_fails[-1].get('reason')})")
    if fastfmt_durs and statistics.median(fastfmt_durs) > 2000:
        issues.append(f"fastfmt median time is elevated: {statistics.median(fastfmt_durs):.0f}ms")
    if fastlint_fails:
        issues.append(f"{len(fastlint_fails)} fastlint tool error(s) in last {days}d (last: {fastlint_fails[-1].get('reason')})")
    if fastlint_durs and statistics.median(fastlint_durs) > 5000:
        issues.append(f"fastlint median time is elevated: {statistics.median(fastlint_durs)/1000:.1f}s")

    return {
        "repl": {
            "count": len(repl_rows),
            "ok": sum(1 for r in repl_rows if r.get("ok")),
            "fast_path": sum(1 for r in repl_rows if r.get("fast_path")),
            "median_ms": round(statistics.median(repl_durs)) if repl_durs else None,
            "p90_ms": round(pct(repl_durs, 90)) if repl_durs else None,
            "max_ms": round(max(repl_durs)) if repl_durs else None,
        },
        "lsp": {
            "count": len(lsp_rows),
            "aot_hits": sum(1 for r in lsp_rows if r.get("fast_path")),
            "local_db_hits": sum(1 for r in lsp_rows if r.get("local_db")),
            "repairs": len(repair_rows),
            "repair_failures": len(repair_fails),
        },
        "fastfmt": {
            "count": len(fastfmt_rows),
            "ok": sum(1 for r in fastfmt_rows if r.get("ok")),
            "median_ms": round(statistics.median(fastfmt_durs)) if fastfmt_durs else None,
            "p90_ms": round(pct(fastfmt_durs, 90)) if fastfmt_durs else None,
            "max_ms": round(max(fastfmt_durs)) if fastfmt_durs else None,
        },
        "fastlint": {
            "count": len(fastlint_rows),
            "ok": sum(1 for r in fastlint_rows if r.get("ok")),
            "median_ms": round(statistics.median(fastlint_durs)) if fastlint_durs else None,
            "p90_ms": round(pct(fastlint_durs, 90)) if fastlint_durs else None,
            "max_ms": round(max(fastlint_durs)) if fastlint_durs else None,
        },
    }


def analyze_lsp_tmp_logs(days: int, issues: list[str]) -> dict:
    tmpdir = Path(os.environ.get("TMPDIR", "/tmp"))
    cutoff_epoch = time.time() - days * 86400
    jar = LSP_DIR / "clojure-lsp-standalone.jar"
    if jar.exists():
        cutoff_epoch = max(cutoff_epoch, jar.stat().st_mtime)
    benign = ("Log4j", "No cache DB found", "Could not refresh clojuredocs")
    init_ms = []
    errors = []

    for path_s in glob.glob(str(tmpdir / "clojure-lsp.*.out")):
        p = Path(path_s)
        try:
            if p.stat().st_mtime < cutoff_epoch:
                continue
            text = p.read_text(errors="replace")
        except OSError:
            continue
        for m in re.finditer(r":lsp/initialize (\d+)ms", text):
            init_ms.append(int(m.group(1)))
        for line in text.splitlines():
            if " ERROR " in line and not any(b in line for b in benign):
                errors.append(line[:200])

    if errors:
        issues.append(f"{len(errors)} ERROR line(s) in recent clojure-lsp logs (last: {errors[-1]})")

    return {
        "initialize_samples": len(init_ms),
        "initialize_median_ms": round(statistics.median(init_ms)) if init_ms else None,
        "initialize_max_ms": max(init_ms) if init_ms else None,
        "error_count": len(errors),
    }


def run_smoke_checks(issues: list[str]) -> dict:
    results = {}
    t0 = time.monotonic()
    res = subprocess.run(
        [str(LSP_DIR / "clojure-lsp"), "--version"],
        capture_output=True,
        text=True,
        timeout=15,
    )
    lsp_ms = round((time.monotonic() - t0) * 1000)
    results["lsp_version_ms"] = lsp_ms
    results["lsp_version_ok"] = res.returncode == 0
    if res.returncode != 0:
        issues.append(f"clojure-lsp --version failed (rc={res.returncode}): {res.stderr.strip()[:160]}")
    elif lsp_ms > 2000:
        issues.append(f"clojure-lsp --version took {lsp_ms}ms (expected <2000ms with AOT)")

    t0 = time.monotonic()
    res2 = subprocess.run(
        [str(FASTLEIN_DIR / "fastlein"), ":status"],
        capture_output=True,
        text=True,
        timeout=15,
    )
    results["fastlein_status_ms"] = round((time.monotonic() - t0) * 1000)
    results["fastlein_status_ok"] = res2.returncode == 0
    if res2.returncode != 0:
        issues.append(f"fastlein :status failed (rc={res2.returncode})")

    for label, binary in (("cljfmt_fast", "cljfmt-fast"), ("kondo_inc", "kondo-inc")):
        t0 = time.monotonic()
        res_b = subprocess.run(
            [str(LOCAL_BIN / binary), "--version"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        ms = round((time.monotonic() - t0) * 1000)
        results[f"{label}_ms"] = ms
        results[f"{label}_ok"] = res_b.returncode == 0
        if res_b.returncode != 0:
            issues.append(f"{binary} --version failed (rc={res_b.returncode})")
        elif ms > 1000:
            issues.append(f"{binary} --version took {ms}ms (expected <1000ms)")

    return results


def main() -> int:
    parser = argparse.ArgumentParser(description="Health check for clojure-lsp-fast, fastlein REPL, fastfmt, and fastlint")
    parser.add_argument("--days", type=int, default=7, help="Lookback window in days (default: 7)")
    parser.add_argument("--smoke", action="store_true", help="Run timed smoke checks")
    parser.add_argument("--json", action="store_true", help="Output JSON")
    args = parser.parse_args()

    issues: list[str] = []
    report = {
        "status": "ok",
        "install": check_zed_and_install(issues),
        "lint_fmt": check_lint_fmt(issues),
        "cache": check_fastlein_cache(issues),
        "starts": analyze_starts_log(args.days, issues),
        "lsp_tmp_logs": analyze_lsp_tmp_logs(args.days, issues),
    }
    if args.smoke:
        report["smoke"] = run_smoke_checks(issues)
    report["issues"] = issues
    report["status"] = "issues" if issues else "ok"

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(f"STATUS: {report['status'].upper()}")
        inst = report["install"]
        lf = report["lint_fmt"]
        print(
            f"INSTALL: zed_lsp={inst['zed_lsp_wired']} zed_startrepl={inst['zed_uses_startrepl']} "
            f"lsp_aot={inst['lsp_aot_ok']} depscan={inst['lsp_depscan']} fastlein_on={inst['fastlein_on']} "
            f"fastfmt={lf['cljfmt_version']} fastlint={lf['kondo_version']}"
        )
        c = report["cache"]
        d = c["disk_mb"]
        print(
            f"CACHE: full_images={c['full_images']} delta_images={c['delta_images']} "
            f"failed={len(c['failed_images'])} disk_mb=(fastlein:{d['fastlein']}, lsp:{d['clojure_lsp']}, repl:{d['zed_repl']}, kondo_inc:{d['kondo_inc']})"
        )
        s = report["starts"]
        r = s["repl"]
        l = s["lsp"]
        ff = s["fastfmt"]
        fl = s["fastlint"]
        print(
            f"STARTS ({args.days}d): repl={r['ok']}/{r['count']} ok (fast={r['fast_path']}, "
            f"med={r['median_ms']}ms, p90={r['p90_ms']}ms, max={r['max_ms']}ms) | "
            f"lsp={l['count']} (aot={l['aot_hits']}, local_db={l['local_db_hits']}, repairs={l['repairs']})"
        )
        print(
            f"LINT/FMT ({args.days}d): fastfmt={ff['ok']}/{ff['count']} ok (med={ff['median_ms']}ms, p90={ff['p90_ms']}ms, max={ff['max_ms']}ms) | "
            f"fastlint={fl['ok']}/{fl['count']} ok (med={fl['median_ms']}ms, p90={fl['p90_ms']}ms, max={fl['max_ms']}ms)"
        )
        t = report["lsp_tmp_logs"]
        print(
            f"LSP TMP LOGS ({args.days}d): init_samples={t['initialize_samples']} "
            f"med={t['initialize_median_ms']}ms max={t['initialize_max_ms']}ms errors={t['error_count']}"
        )
        if "smoke" in report:
            sm = report["smoke"]
            print(
                f"SMOKE: lsp_version={sm['lsp_version_ms']}ms (ok={sm['lsp_version_ok']}) "
                f"fastlein_status={sm['fastlein_status_ms']}ms "
                f"cljfmt_fast={sm['cljfmt_fast_ms']}ms kondo_inc={sm['kondo_inc_ms']}ms"
            )
        if issues:
            print("ISSUES:")
            for item in issues:
                print(f"  - {item}")
    return 1 if issues else 0


if __name__ == "__main__":
    sys.exit(main())
