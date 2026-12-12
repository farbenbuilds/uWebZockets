"""Check native release gates and their pre-release PR entry points."""

from pathlib import Path

import yaml


def require(condition, message):
    if not condition:
        raise SystemExit(f"publish_requires_native_runtimes: {message}")


def workflow(name):
    return yaml.load(Path(f".github/workflows/{name}.yml").read_text(), Loader=yaml.BaseLoader)


def publish_requires_native_runtimes():
    jobs = workflow("publish")["jobs"]
    release = jobs["release"]
    condition = "needs.metadata.outputs.release == 'true'"
    require(release["if"] == condition, "release must honor failed dependencies")
    for platform, runner in (("windows", "windows-2025"), ("macos", "macos-latest")):
        require(platform in release["needs"], f"release must require {platform}")
        gate = jobs[platform]
        require(gate["uses"] == f"./.github/workflows/{platform}.yml"
                and gate["needs"] == "metadata" and gate["if"] == condition,
                f"{platform} workflow must run on matching release tags")
        native = workflow(platform)
        require(set(native["on"]) == {"pull_request", "workflow_dispatch", "workflow_call"},
                f"{platform} must support PR, manual and reusable runs without a second tag trigger")
        runtime = native["jobs"]["runtime_tests"]
        require(runtime["runs-on"] == runner and "if" not in runtime
                and "continue-on-error" not in runtime, f"require native {runner} tests")
        require(any(step.get("run") == "zig build test --summary all"
                    and "if" not in step and "continue-on-error" not in step
                    for step in runtime["steps"]), f"{platform} must run the full test suite")
    print("publish_requires_native_runtimes: Windows and macOS required")


if __name__ == "__main__":
    publish_requires_native_runtimes()
