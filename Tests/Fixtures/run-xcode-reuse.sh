#!/usr/bin/env bash
set -euo pipefail

cli=$1
fixture=$2
artifacts=$3
mkdir -p "$artifacts"

project="$fixture/MutationTestIOSApp.xcodeproj"
source_path=Modules/CheckoutDomain/Sources/CheckoutDomain/CheckoutCalculator.swift
test_path=AppTests/Features/Checkout/CheckoutScenarioTests.swift

# Run the real engine on a small deterministic addition to the sample app.
# append(true) generates overlapping statement and expression mutants, while
# the never-called function exercises the no-activation result.
cat >> "$fixture/$source_path" <<'SWIFT'

public func mutestCoveredValue() -> Bool {
    var values = [Bool]()
    values.append(true)
    return values.first ?? false
}

public func mutestUncoveredValue() -> Bool { return true }

public func mutestSharedReachedValue() -> Bool { return true }
SWIFT

cat >> "$fixture/$test_path" <<'SWIFT'

import CheckoutDomain
import XCTest

final class BuildReuseXCTests: XCTestCase {
    func testMutestBuildReuseXCTest() {
        XCTAssertTrue(mutestCoveredValue())
        XCTAssertTrue(mutestSharedReachedValue())
    }
}

struct BuildReuseSwiftTests {
    @Test func mutestBuildReuseSwiftTest() {
        #expect(mutestCoveredValue())
        #expect(mutestSharedReachedValue())
    }
}
SWIFT

device="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
for runtime in reversed(sorted(devices)):
    if ".iOS-" not in runtime:
        continue
    for device in devices[runtime]:
        if device["name"].startswith("iPhone"):
            print(device["udid"])
            sys.exit()
sys.exit("No available iPhone simulator")
')"

for pass in cold warm; do
    "$cli" run --project "$project" --project-kind xcode-project \
        --scheme MutationTestIOSApp --xcode-test-plan MutationTestIOSApp \
        --destination-simulator "platform=iOS Simulator,id=$device" \
        --source "$source_path" --test-name testMutestBuildReuseXCTest \
        --test-name mutestBuildReuseSwiftTest --operators boolean,removeSideEffects \
        --xcode-build-timing-summary --reuse-simulator-workers \
        --xcode-build-cache-dir "$artifacts/../compiled-cache" \
        --xcodebuild-arg CODE_SIGNING_ALLOWED=NO --workers 1 --no-cache \
        --build-timeout 600 --baseline-timeout 180 --mutant-timeout 120 \
        --maximum-integrity-warnings 0 --output "$artifacts/$pass" \
        | tee "$artifacts/$pass.log"
done

python3 - "$artifacts" "$fixture/$source_path" <<'PY'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
source_text = Path(sys.argv[2]).read_text()
verdicts = []
for name in ("cold", "warm"):
    assert "Narrowed the Xcode test build to: MutationTestIOSAppTests." in (root / f"{name}.log").read_text()
    report = json.loads((root / name / "report.json").read_text())
    scope = report["scope"]
    assert len(scope["tests"]) == 2, scope
    mutants = report["mutants"]
    assert any(m.get("activated") and m["status"] == "killed" for m in mutants), mutants
    assert any(m["status"] == "noCoverage" for m in mutants), mutants
    attempts = report["timings"]["xcodeAttempts"]
    assert any(a["phase"] == "isolatedBuild" and a["exitCode"] == 0 for a in attempts), attempts
    original_logs = [a["log"] for a in attempts if a["phase"] == "originalTest"]
    baseline_output = "\n".join((root / name / "logs" / log).read_text() for log in original_logs)
    assert "testMutestBuildReuseXCTest" in baseline_output, baseline_output
    assert "mutestBuildReuseSwiftTest" in baseline_output, baseline_output
    # A shared-schema mutant that the tests reach must still run and be killed; only the
    # never-called function may be scored from the inactive run without its own test run.
    source_lines = source_text.splitlines()
    reached_line = next(i + 1 for i, line in enumerate(source_lines) if "func mutestSharedReachedValue" in line)
    # Never evaluated: the uncalled function, and the `?? false` default of a non-empty array.
    unreached_lines = {next(i + 1 for i, line in enumerate(source_lines) if "func mutestUncoveredValue" in line),
                       next(i + 1 for i, line in enumerate(source_lines) if "values.first ?? false" in line)}
    reached = [m for m in mutants if m["line"] == reached_line]
    assert reached and all(m["status"] == "killed" and m.get("activated") for m in reached), reached
    skipped = [m for m in mutants if "No selected test reached" in (m.get("message") or "")]
    assert skipped and {m["line"] for m in skipped} == unreached_lines, skipped
    verdicts.append({m["id"]: m["status"] for m in mutants})
assert verdicts[0] == verdicts[1], verdicts
assert "Compiled Xcode build cache available:" in (root / "warm.log").read_text()
import re
assert "Created reusable Xcode worker simulator" in (root / "cold.log").read_text()
assert "Reusing Xcode worker simulator" in (root / "warm.log").read_text()
assert re.search(r"[0-9]+ of [0-9]+ schema mutants are not reached", (root / "cold.log").read_text())
assert re.search(r"Reusing Xcode worker simulator \S+ \(booted\)", (root / "warm.log").read_text())
for name in ("cold", "warm"):
    starts = [float(m) for log in (root / name / "logs").glob("*.log")
              for m in re.findall(r"([0-9.]+) elapsed -- Testing started completed", log.read_text())]
    print(f"{name}: {len(starts)} Xcode test commands, start overhead {sum(starts):.1f}s total, max {max(starts):.1f}s")
PY
# The reusable workers outlive the campaign by design; remove them from this runner.
xcrun simctl list devices -j | python3 -c '
import json, sys
for runtime in json.load(sys.stdin)["devices"].values():
    for device in runtime:
        if device["name"].startswith("mutest-reusable-"):
            print(device["udid"])
' | while read -r id; do xcrun simctl shutdown "$id" >/dev/null 2>&1 || true; xcrun simctl delete "$id"; done
