"""Check native release gates and their pre-release PR entry points."""

from pathlib import Path

import yaml


def require(condition, message):
    if not condition:
        raise SystemExit(f"publish_requires_native_runtimes: {message}")


def workflow(name):
    return yaml.load(Path(f".github/workflows/{name}.yml").read_text(), Loader=yaml.BaseLoader)


def publish_requires_native_runtimes():
    publish = workflow("publish")
    require(publish["on"] == {"push": {"tags": ["v*"]}},
            "publish must run on v* tag pushes")
    jobs = publish["jobs"]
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
        require(native["on"] == {"pull_request": "", "workflow_dispatch": "", "workflow_call": ""},
                f"{platform} requires unrestricted PR, manual and reusable triggers")
        runtime = native["jobs"]["runtime_tests"]
        require(runtime["runs-on"] == runner and "if" not in runtime
                and "continue-on-error" not in runtime, f"require native {runner} tests")
        command = "zig build test --summary all"
        if platform == "windows":
            command += " --test-timeout 120s"
        steps = runtime["steps"]
        full = next((i for i, step in enumerate(steps) if step.get("run") == command
                     and "if" not in step and "continue-on-error" not in step), None)
        require(full is not None, f"{platform} must run the full test suite")
        if platform == "windows":
            sql = "zig build test-unit -Dsql=true -Dtest-filter=sql-iocp --summary all --test-timeout 120s"
            matches = [i for i, step in enumerate(steps) if step.get("run") == sql]
            require(len(matches) == 1 and matches[0] > full
                    and steps[matches[0]].get("shell") == "pwsh"
                    and "if" not in steps[matches[0]] and "continue-on-error" not in steps[matches[0]],
                    "windows must run SQL IOCP after the full suite")
    print("publish_requires_native_runtimes: Windows and macOS required")


if __name__ == "__main__":
    publish_requires_native_runtimes()
