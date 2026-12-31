# Changelog

## v0.3.17 — unreleased

- Stop generating `!(a == b)` when the `relational` operator already generates the same program as `a != b`, and the same for `!=`. Mutant counts are lower and scores can change slightly. Ordering comparisons such as `a < b` are still negated.

## v0.3.16 — 2026-12-08

- The `run-mutation-testing` action takes `prebuilt-version` and `prebuilt-sha256` to download a release's prebuilt macOS binary and check it against the pinned SHA-256, instead of building mutest-swift and swift-syntax from source. This saves about a minute and a half per run on a hosted Mac.

## v0.3.15 — 2026-12-06

- Attach a prebuilt macOS (Apple silicon) binary, `mutest-swift-vX.Y.Z-macos-arm64.tar.gz`, with its SHA-256 file and build provenance to each release. CI workflows can download and check it instead of building mutest-swift.

## v0.3.14 — 2026-11-28

- Score schema mutants that no selected test reaches as no coverage without a separate Xcode test run. The inactive schema run records the reached sites. Pass `--run-unreached-mutants` to run every mutant.
- Run the inactive schema validation on all simulator workers at the same time instead of one after another.

## v0.3.13 — 2026-11-28

- Add `--reuse-simulator-workers` to keep worker simulators booted between runs. A newly created simulator made each Xcode test command start 10 to 65 seconds slower than a settled one. Reused simulators have the previous run's test host apps removed before the baseline.
- Skip hashing every project input when `--no-cache` disables the verdict journal, which is the only user of that hash.

## v0.3.12 — 2026-11-28

- Keep compiled Xcode products after a failed or interrupted run instead of starting the next run cold. Changed source files are replaced and given a new modification time, so Xcode recompiles them. A second incomplete run in a row starts clean.
- Replace files in the compiled build cache atomically, so an interrupted copy cannot leave new contents with an old modification time.
- Share one compiled build cache entry between runs that select different test targets of the same scheme.
- Retry build rule timeouts up to twice with the caller's build settings, including `--xcode-build-jobs 1`, instead of once with one build job.
- Explain in the README that per-pull-request package paths make every run cold.

## v0.3.11 — 2026-11-28

- Start simulator workers after the original Xcode build, reducing competition for resources during build plugins.

## v0.3.10 — 2026-11-28

- Reuse the original Xcode build workspace for isolated mutants to avoid another cold build, while keeping source-relative fixtures stable during their tests.
- Add opt-in compiled Xcode caching, test plan selection, configurable build jobs and Xcode timing summaries.
- Narrow Xcode builds automatically when tests are selected. Xcode chooses build parallelism by default.
- Explain when the mutation baseline can replace a separate CI build step.
- Report original, schema and isolated builds separately from unit test commands, with timing for each retry.
- Cover comment and blank-line edits with a change selection regression test.

## v0.3.9 — 2026-11-28

- Use generic wording for build rule timeout retry messages and logs.

## v0.3.8 — 2026-11-28

- Retry Xcode builds once with one build job when the only reported errors are build rule timeouts. The retry uses the same DerivedData folder so successful cache entries can be reused.

## v0.3.7 — 2026-11-27

- Document a pull request workflow that builds and runs mutest-swift directly from a release tag, without using the mutest-swift GitHub Action.
- Skip successfully with a clear report when commit-based test selection finds no test files, instead of failing the workflow.
- Let Xcode runs reuse existing Swift package checkouts and caches without resolving or fetching packages.

## v0.3.6 — 2026-11-27

### Added

- Add `--test-scope affected-packages` and the matching GitHub Action input. With changed source selection, this runs all test targets declared by the Swift packages containing changed source files. Xcode package test targets must be included in the chosen scheme's test plan.
- Add CentOS Stream 9 and 10 integration coverage for package-based test selection, plus manual dispatch for macOS tests.

### Improved

- Report a clear error when changed source is outside a Swift package or affected packages have duplicate test target names, instead of selecting an ambiguous test target.
- Document package-based test selection and align the CLI and report version with the release.
