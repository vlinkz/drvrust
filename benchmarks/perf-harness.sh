#!/usr/bin/env bash
# Frozen local benchmark harness for drvrust optimization mission.
# Usage:
#   benchmarks/perf-harness.sh [--trials N] [--tree PATH] [--store ROOT] [--label NAME] [--quick]
set -euo pipefail

TRIALS=3
TREE="$(cd "$(dirname "$0")/.." && pwd)"
STORE="/var/lib/drvbuild/main2"
LABEL="run"
QUICK=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --trials) TRIALS="$2"; shift 2 ;;
    --tree)   TREE="$(cd "$2" && pwd)"; shift 2 ;;
    --store)  STORE="$2"; shift 2 ;;
    --label)  LABEL="$2"; shift 2 ;;
    --quick)  QUICK=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

OUT_DIR="/tmp/drvbuild/harness/runs/${LABEL}"
mkdir -p "$OUT_DIR"

cat > "$OUT_DIR/gm.nix" <<NIX
{ tree, dir }:
let
  pkgs = import /nix/store/j09c6s8p6jnf5sd0wvnfj96hivzixb3n-source { system = "x86_64-linux"; };
  baseline = import (/tmp/drvbuild + "/\${dir}/default.nix") { inherit pkgs; };
in (import (tree + "/package.nix") { drvkit = /tmp/drvbuild/drvkit-new; }) pkgs {
  inherit (baseline) src;
  nativeBuildInputs = [ pkgs.git pkgs.coreutils ];
}
NIX

cat > "$OUT_DIR/hexyl.nix" <<NIX
{ tree }:
let
  pkgs = import /nix/store/j09c6s8p6jnf5sd0wvnfj96hivzixb3n-source { system = "x86_64-linux"; };
  hexylSrc = (import (tree + "/benchmarks/source.nix")).outPath;
  hexyl = (import (tree + "/package.nix") { drvkit = /tmp/drvbuild/drvkit-new; }) pkgs {
    src = hexylSrc;
  };
in pkgs.runCommand "drvrust-hexyl-output" { __contentAddressed = true; } ''
  printf 'drvlang' | \${hexyl}/bin/hexyl --color=never > "\$out"
  grep -F '64 72 76 6c 61 6e 67' "\$out"
''
NIX

cat > "$OUT_DIR/tc.nix" <<NIX
{ tree }:
let
  pkgs = import /nix/store/j09c6s8p6jnf5sd0wvnfj96hivzixb3n-source { system = "x86_64-linux"; };
  tc = import (tree + "/nix/toolchain.nix") { inherit pkgs; };
in pkgs.lib.filter pkgs.lib.isDerivation (builtins.attrValues (builtins.removeAttrs tc [ "workerTests" ]))
NIX

sudo /tmp/drvbuild/ns.sh "$STORE" env TREE="$TREE" OUT_DIR="$OUT_DIR" TRIALS="$TRIALS" QUICK="$QUICK" bash -c '
set -euo pipefail

# Warm drvrust toolchain derivations (worker, rustcSlim, crtSlice, linker) and hexyl fetchTarball cache BEFORE timing.
nix build --store local --file "$OUT_DIR/tc.nix" --arg tree "$TREE" --no-link \
  --option substituters https://cache.nixos.org --option extra-substituters "" >/dev/null 2>&1
nix eval --impure --store local --raw --expr "(import \"$TREE/benchmarks/source.nix\").outPath" >/dev/null 2>&1 || true

clean_drvrust() {
  # Delete every store path not in the frozen seed snapshot (except toolchain outputs & crate .tar.gz archives)
  # so any build architecture (monolithic, layered, per-crate) gets a 100% clean cold start.
  for pass in 1 2 3 4 5 6 7 8; do
    local current extra known all_del
    current=$(mktemp)
    nix path-info --store local --all 2>/dev/null | sort > "$current"
    extra=$(comm -23 "$current" /tmp/drvbuild/harness/seed-paths.txt \
      | grep -vE "drvrust-(worker|rustc|crt)" \
      | grep -vE "\.tar\.gz(\.drv)?$|-source$|-gm-(base|edit|bump)" || true)
    rm -f "$current"
    known=$(nix path-info --store local --all 2>/dev/null | grep -E "drvrust-(package|vendor|hexyl|test)" || true)
    all_del=$(printf "%s\n%s\n" "$extra" "$known" | sed "/^$/d" | sort -u || true)
    [ -z "$all_del" ] && break
    local deleted=0
    for p in $all_del; do
      if nix store delete --store local --ignore-liveness "$p" >/dev/null 2>&1; then
        deleted=1
      fi
    done
    [ "$deleted" -eq 0 ] && break
  done
}

# 1. Pure Nix eval (5 warm trials: nixpkgs baseline vs gm.nix)
nix eval --impure --store local --raw --expr "let pkgs = import /nix/store/j09c6s8p6jnf5sd0wvnfj96hivzixb3n-source { system = \"x86_64-linux\"; }; in pkgs.hello.drvPath" >/dev/null 2>&1
nix path-info --store local --derivation --file "$OUT_DIR/gm.nix" --arg tree "$TREE" --argstr dir gm-base >/dev/null 2>&1
nixpkgs_evals=()
eval_vals=()
for i in 1 2 3 4 5; do
  s=$(date +%s.%N)
  nix eval --impure --store local --raw --expr "let pkgs = import /nix/store/j09c6s8p6jnf5sd0wvnfj96hivzixb3n-source { system = \"x86_64-linux\"; }; in pkgs.hello.drvPath" >/dev/null 2>&1
  e=$(date +%s.%N)
  nixpkgs_evals+=("$(awk "BEGIN{printf \"%.3f\", $e - $s}")")
  s=$(date +%s.%N)
  nix path-info --store local --derivation --file "$OUT_DIR/gm.nix" --arg tree "$TREE" --argstr dir gm-base >/dev/null 2>&1
  e=$(date +%s.%N)
  eval_vals+=("$(awk "BEGIN{printf \"%.3f\", $e - $s}")")
done
echo "EVAL_NIXPKGS ${nixpkgs_evals[*]}"
echo "EVAL_WARM ${eval_vals[*]}"

run_build() {
  local tag=$1 nix_file=$2 extra_args=$3
  local log="$OUT_DIR/${tag}.log"
  local s e dt out_path
  s=$(date +%s.%N)
  # shellcheck disable=SC2086
  nix build --store local --file "$nix_file" --arg tree "$TREE" $extra_args --no-link --print-out-paths -L --option substitute false 2>&1 \
    | grep --line-buffered -v "^warning: unknown" \
    | awk -v s="$s" '\''{ "date +%s.%N" | getline now; close("date +%s.%N"); printf "%7.3f %s\n", now - s, $0; fflush() }'\'' > "$log"
  e=$(date +%s.%N)
  dt=$(awk "BEGIN{printf \"%.3f\", $e - $s}")
  out_path=$(grep -Eo "/nix/store/[a-z0-9]{32}-[A-Za-z0-9._+-]+$" "$log" | tail -n 1 || true)

  local t_plan_start t_vendor_start t_build_start t_first_compile
  t_plan_start=$(grep -m1 "building '\''/nix/store/.*-drvrust-package-plan\.drv\.drv'\''" "$log" | awk "{print \$1}" || true)
  t_vendor_start=$(grep -m1 "building '\''/nix/store/.*-drvrust-vendor\.drv'\''" "$log" | awk "{print \$1}" || true)
  t_build_start=$(grep -m1 "building '\''/nix/store/.*-drvrust-package-plan\.drv'\''" "$log" | awk "{print \$1}" || true)
  if [ -z "$t_build_start" ]; then
    t_build_start=$(grep -E "building '\''/nix/store/" "$log" | grep -vE "(plan\.drv\.drv|vendor\.drv)" | head -n 1 | awk "{print \$1}" || true)
  fi
  t_first_compile=$(grep -m1 "Compiling " "$log" | awk "{print \$1}" || true)
  echo "RUN tag=$tag total=$dt plan_start=${t_plan_start:-NA} vendor_start=${t_vendor_start:-NA} build_start=${t_build_start:-NA} first_compile=${t_first_compile:-NA} out=${out_path:-NA}"
}

for t in $(seq 1 "$TRIALS"); do
  clean_drvrust
  run_build "gm_cold_${t}" "$OUT_DIR/gm.nix" "--argstr dir gm-base"
  if [ "$t" -eq 1 ]; then
    out_p=$(grep -Eo "/nix/store/[a-z0-9]{32}-drvrust-package$" "$OUT_DIR/gm_cold_1.log" | tail -n 1 || true)
    if [ -n "$out_p" ] && [ -x "$out_p/bin/git-metadata" ]; then
      h=$("$out_p/bin/git-metadata" --help | sha256sum | awk "{print \$1}")
      echo "GUARDRAIL gm_help_sha256=$h"
    else
      echo "GUARDRAIL gm_help_sha256=MISSING" >&2
      exit 1
    fi
    if grep -q "test result: ok.*7 passed; 0 failed" "$OUT_DIR/gm_cold_1.log"; then
      echo "GUARDRAIL gm_tests=7_passed"
    else
      echo "GUARDRAIL gm_tests=CHECK_LOG"
    fi
  fi
  run_build "gm_edit_${t}" "$OUT_DIR/gm.nix" "--argstr dir gm-edit"
  run_build "gm_bump_${t}" "$OUT_DIR/gm.nix" "--argstr dir gm-bump"
  if [ "$QUICK" -eq 0 ]; then
    clean_drvrust
    run_build "hexyl_cold_${t}" "$OUT_DIR/hexyl.nix" ""
    if [ "$t" -eq 1 ]; then
      hout=$(grep -Eo "/nix/store/[a-z0-9]{32}-drvrust-hexyl-output$" "$OUT_DIR/hexyl_cold_1.log" | tail -n 1 || true)
      if [ -n "$hout" ] && grep -qF "64 72 76 6c 61 6e 67" "$hout"; then
        echo "GUARDRAIL hexyl_output=ok"
      else
        echo "GUARDRAIL hexyl_output=MISSING" >&2
        exit 1
      fi
    fi
  fi
done
' | tee "$OUT_DIR/summary.txt"

python3 - "$OUT_DIR/summary.txt" <<'PY'
import re, statistics, sys
lines = open(sys.argv[1]).read().splitlines()
evals, np_evals = [], []
buckets = {"gm_cold": [], "gm_edit": [], "gm_bump": [], "hexyl_cold": [], "eval_plan_vendor": [], "first_compile": [], "plan_dur": [], "vendor_dur": []}
for l in lines:
    if l.startswith("EVAL_NIXPKGS "):
        np_evals = [float(x) for x in l.split()[1:]]
    elif l.startswith("EVAL_WARM "):
        evals = [float(x) for x in l.split()[1:]]
    elif l.startswith("RUN "):
        kv = dict(tok.split("=", 1) for tok in l.split()[1:] if "=" in tok)
        tag = kv["tag"]
        base = re.sub(r"_\d+$", "", tag)
        if base in buckets:
            buckets[base].append(float(kv["total"]))
        if base == "gm_cold":
            bs = kv.get("build_start", "NA")
            ps = kv.get("plan_start", "NA")
            vs = kv.get("vendor_start", "NA")
            fc = kv.get("first_compile", "NA")
            if bs != "NA":
                buckets["eval_plan_vendor"].append(float(bs))
            if fc != "NA":
                buckets["first_compile"].append(float(fc))
            if ps != "NA" and vs != "NA":
                buckets["plan_dur"].append(float(vs) - float(ps))
            elif ps != "NA" and bs != "NA":
                buckets["plan_dur"].append(float(bs) - float(ps))
            if vs != "NA" and bs != "NA":
                buckets["vendor_dur"].append(float(bs) - float(vs))

print("\n=== MEDIAN SUMMARY ===")
if np_evals:
    print(f"eval_nixpkgs_s:    median={statistics.median(np_evals):.3f}s  range=[{min(np_evals):.3f}, {max(np_evals):.3f}]  n={len(np_evals)}")
if evals:
    print(f"eval_warm_s:       median={statistics.median(evals):.3f}s  range=[{min(evals):.3f}, {max(evals):.3f}]  n={len(evals)}")
if evals and np_evals:
    print(f"eval_drvrust_s:    delta={statistics.median(evals) - statistics.median(np_evals):.3f}s (eval_warm - eval_nixpkgs)")
for k in ["eval_plan_vendor", "first_compile", "plan_dur", "vendor_dur", "gm_cold", "gm_edit", "gm_bump", "hexyl_cold"]:
    vals = buckets[k]
    if vals:
        print(f"{k:18s} median={statistics.median(vals):.3f}s  range=[{min(vals):.3f}, {max(vals):.3f}]  n={len(vals)}")
PY
