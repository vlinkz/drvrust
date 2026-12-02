# drvrust Performance Optimization Summary

Measured on a 16-core x86_64-linux offline local Nix store harness (`--trials 3`, medians reported) against upstream `main` (`a6dee65`), preserving full release optimization (`-O3`) on shipped Rust binaries and native C libraries (including `aws-lc-sys/bcm.c`) and running full test suites.

## Before / After Results (3-trial medians)

| Scenario | Baseline (`a6dee65`) | Optimized (`perf-2x`) | Range (n=3) | Speedup |
|---|---:|---:|---:|---:|
| Eval + Tier-1 plan + vendor (183-crate TLS/HTTP CLI) | 6.871s | **0.777s** | [0.774s, 0.799s] | **8.84×** |
| Cold build (183-crate TLS/HTTP CLI with `aws-lc-sys` + `ring`) | 63.150s | **41.424s** | [41.100s, 41.644s] | **1.52×** |
| Source-edit rebuild (183-crate TLS/HTTP CLI) | 55.346s | **21.283s** | [21.223s, 21.948s] | **2.60×** |
| Isolated dep bump (`itoa` 1.0.17 → 1.0.18, 183-crate CLI) | 63.433s | **20.785s** | [20.485s, 21.779s] | **3.05×** |
| Cold build (`hexyl`, 54 crates) | 60.524s | **13.312s** | [13.297s, 18.453s] | **4.55×** |

Notes:
- Nix evaluation overhead of `drvrust` alone (excluding `nixpkgs` import) is **0.337s** (`0.677s` warm eval minus `0.340s` `nixpkgs` import; Tier-1 plan duration **0.102s**).
- The 183-crate CLI cold build is bounded below by single-threaded `-O3` compilation of `aws-lc-sys/bcm.c` (~19–20s on this runner), keeping full C `-O3` and Rust release optimization intact.

## Baseline and harness

[`perf-harness.sh`](./perf-harness.sh) is the harness every number here comes from. It needs a private Nix store root seeded with the toolchain and crate archives, and three copies of the 183-crate CLI (base, source edit, dep bump); those fixtures are local and not part of this repository.

Upstream `main` (`a6dee65`), `--trials 3` (5 samples for the two eval rows), seconds:

| Metric | Median | Range |
|---|---:|---:|
| Nix eval, warm | 0.694 | [0.684, 0.747] |
| `nixpkgs` import alone | 0.328 | [0.315, 0.334] |
| Eval + plan + vendor | 6.871 | [6.798, 6.887] |
| Cold build | 63.150 | [61.218, 63.329] |
| Source-edit rebuild | 55.346 | [55.064, 57.129] |
| Dep bump | 63.433 | [61.363, 66.236] |
| `hexyl` cold build | 60.524 | [59.052, 60.909] |

## Kept Changes

1. **Evaluation & Vendoring (`package.nix`, `nix/toolchain.nix`, `src/plan.rs`, `src/tar_gz.rs`, `src/build.rs`)**
   - Short-circuit `Cargo.lock` parsing in Nix eval for Tier-2 detection.
   - Compile `drvrust-worker` with `-C opt-level=2` instead of `-C opt-level=0`.
   - Stream-decompress `.tar.gz` archives via `libz` and unpack in parallel (up to 8 threads) directly into `$TMPDIR/vendor`, removing the separate `drvrust-vendor.drv` CA store round-trip.

2. **Tier-2 Compilation & Linking (`nix/toolchain.nix`, `src/build.rs`, `src/linker.rs`)**
   - Bundle `ld.lld` into `rustcSlim` (reusing the LLVM libraries already present).
   - Compile test harnesses (`--test`) at `-C opt-level=0` while preserving full release optimization for shipped binaries and libraries.
   - Wrap native C compilers directly in `drvrust-cc` to bypass shell wrapper fork overhead on hundreds of C translation units.
   - Tune `CARGO_PROFILE_RELEASE_LTO=off`, `CARGO_PROFILE_RELEASE_CODEGEN_UNITS=64`, `CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_CODEGEN_UNITS=16`, and `CARGO_BUILD_JOBS=cores`.

3. **Selective Zero-Reupload Unit Caching & Priority Scheduling (`src/unit.rs`, `src/nixstore.rs`, `src/linker.rs`)**
   - Cache heavy crates and native build scripts via `recursive-nix` dynamic derivations without paying per-unit Nix daemon round-trips on cheap leaf crates.
   - Run background Rust libraries, proc-macros, test harnesses, and small build scripts at `nice(19)` with `NUM_JOBS=cores` so critical-path native C builds (`aws-lc-sys`) and their host build-deps (`libc`, `cc`, `cmake`) are not starved.

## Verification

- `checks.x86_64-linux.worker-tests`: passed
- `checks.x86_64-linux.workspace`: passed
- `checks.x86_64-linux.benchmark`: passed
- CLI integration tests (7/7) and `--help` output hash verified identical to baseline; `hexyl` output verified identical.

## Round 2

Three further changes, measured against the round-1 commit in the same session (3 interleaved trials each, medians, seconds):

| | cold | edit | dep bump | hexyl cold |
|---|---|---|---|---|
| Round 1 | 43.13 | 21.33 | 21.69 | 13.56 |
| Round 2 | 41.62 | 17.71 | 19.62 | 14.99 |

hexyl cold is 1.4s slower (round 1: one run; round 2: median of 14.71, 14.99, 15.74): five more of its crates become units, and `aho-corasick` as a unit delays `regex-automata`, which no longer starts from its metadata.

- More crates cached as units: optimized crates from a 50 kB archive. The Rust wrapper of a huge C-source archive (`aws-lc-sys`) and its direct dependents still compile in place, since they start when the longest native build ends.
- Build-script C compiles queue for one slot per core in `drvrust-cc` while `cc-rs` spawns ahead, so the longest translation unit starts sooner.
- Unit derivations set `preferLocalBuild`, which avoids a 5s lock-poll wait Nix can hit after offering a unit to the build hook.

The unit rule above was narrowed after the table was measured. Against the table's round-2 commit, in a later session where the machine ran about 15% slower (4 interleaved pairs, medians): cold 47.56 → 46.44, edit 19.78 → 16.21, dep bump 21.97 → 22.14. Only the edit difference exceeds the noise.

Host crates with dependencies are then cached from 100 kB rather than 150 kB, which adds `cc`, and unoptimized host libraries build at normal priority. Against the commit before it, with the machine about 20% slower (6 interleaved pairs, medians): cold 49.21 → 48.75, edit 17.18 → 16.05, dep bump 22.69 → 22.50. Again only the edit difference exceeds the noise.

### Final measurement

Upstream `main` (`a6dee65`) and the final round-2 source, measured one after the other in one session with `perf-harness.sh --trials 2` (median and range, seconds):

| | upstream `main` | round 2 | speedup |
|---|---:|---:|---:|
| Eval + plan + vendor | 8.56 [8.06, 9.06] | 0.80 [0.77, 0.82] | 10.8× |
| Cold build | 59.76 [58.04, 61.47] | 37.71 [37.70, 37.73] | 1.58× |
| Source-edit rebuild | 48.71 [48.52, 48.90] | 13.38 [12.52, 14.24] | 3.64× |
| Dep bump | 57.75 [57.61, 57.89] | 17.28 [17.11, 17.45] | 3.34× |
| `hexyl` cold build | 52.68 [52.53, 52.82] | 13.03 [12.97, 13.08] | 4.04× |

The round-1 commit in that session, one run: cold 37.28, edit 20.43, dep bump 18.47. One earlier `hexyl` run of the same source took 20.41, of which 4.8s was an unexplained stall before the doc-test step.

A unit now clears its output path before building. Nix reuses the path of a unit whose build was killed, and the leftover files made the next build fail.

**Use Nix 2.35 or later.** Nix 2.34 records the paths and outputs added through recursive Nix in sets that each connection's thread modifies without a lock (`RestrictedStore::buildPathsWithResults`, `addDependency`), so units that finish at the same time can corrupt them. On 2.34.7 this ended 3 of about 135 builds in one day: one hang in `registerOutputs`, one segfault, one double free. A fourth, the same segfault, followed in a later session. 2.35.0 guards that state with a lock. The insert happens inside Nix when each unit build completes, outside the control of drvrust.

See [`ledger.tsv`](./ledger.tsv) for all 30 kept and discarded experiments.
