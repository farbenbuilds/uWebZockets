"""Exercise the actual publish shell offline, including both mutation paths."""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from publish_requires_native_runtimes import workflow


FAKE_GH = """#!/bin/bash
set -eu
echo "$*" >> "$fixture/calls"
case "$*" in
  "release view $GITHUB_REF_NAME")
    if [[ $scenario == view_error ]]; then echo unavailable >&2; exit 1; fi
    if [[ $operation == create ]]; then echo 'release not found' >&2; exit 1; fi ;;
  "api repos/example/project/git/ref/tags/$GITHUB_REF_NAME")
    if [[ -f $fixture/read ]]; then
      [[ $scenario != recheck_error ]] || exit 1
      echo "$last"
    else
      touch "$fixture/read"
      [[ $scenario != ref_error ]] || exit 1
      echo "$first"
    fi ;;
  "api repos/example/project/git/tags/$oid")
    [[ $scenario != tag_error ]] || exit 1
    echo "$tag" ;;
  "release create "*|"release edit "*) echo "$*" >> "$fixture/writes" ;;
  *) exit 2 ;;
esac
"""


def run_step(step, env):
    return subprocess.run(["bash", "-eo", "pipefail", "-c", step["run"]],
                          env=env, capture_output=True, text=True, timeout=15)


def check_metadata(jobs, env):
    step = next(s for s in jobs["metadata"]["steps"] if s.get("id") == "read")
    output = Path(env["fixture"]) / "output"
    for name, status, release in ((env["GITHUB_REF_NAME"], 0, "true"),
                                  ("v999.888.777", 1, "false"),
                                  ("v999.888.777-pin", 0, "false")):
        output.write_text("")
        result = run_step(step, dict(env, GITHUB_REF_NAME=name, GITHUB_OUTPUT=str(output)))
        if result.returncode != status or output.read_text() != f"release={release}\n":
            raise SystemExit(f"metadata routing changed for {name} {result.stderr}")


def check_case(step, base, operation, scenario):
    env = dict(base, operation=operation, scenario=scenario)
    name, commit, oid = env["GITHUB_REF_NAME"], env["GITHUB_SHA"], env["oid"]
    ref = {"ref": f"refs/tags/{name}", "object": {"type": "tag", "sha": oid}}
    tag = {"tag": name, "sha": oid, "verification": {"verified": True},
           "object": {"type": "commit", "sha": commit}}
    other = "b" * 40
    env["last"] = json.dumps(ref)
    if scenario == "moved":
        env["last"] = json.dumps(dict(ref, object={"type": "tag", "sha": other}))
    if scenario == "lightweight":
        ref["object"] = {"type": "commit", "sha": commit}
    if scenario == "wrong_ref":
        ref["ref"] += "-other"
    if scenario == "wrong_tag":
        tag["tag"] += "-other"
    if scenario == "wrong_object":
        tag["sha"] = other
    if scenario == "missing":
        del tag["verification"]
    if scenario in ("unsigned", "string"):
        tag["verification"]["verified"] = False if scenario == "unsigned" else "true"
    if scenario == "nested":
        tag["object"]["type"] = "tag"
    if scenario in ("wrong_commit", "wrong_checkout"):
        tag["object"]["sha"] = other
    if scenario in ("wrong_event", "wrong_checkout"):
        env["GITHUB_SHA"] = other

    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory)
        result = run_step(step, dict(env, fixture=directory, first=json.dumps(ref),
                                     tag=json.dumps(tag)))
        writes = (path / "writes").read_text().splitlines() if (path / "writes").exists() else []
        if scenario != "valid":
            return result.returncode != 0 and not writes
        calls = (path / "calls").read_text().splitlines()
        return (result.returncode == 0 and len(writes) == 1
                and writes[0].startswith(f"release {operation} {name} ")
                and (operation == "edit" or "--verify-tag" in writes[0].split())
                and calls[-2] == f"api repos/example/project/git/ref/tags/{name}")


def publish_requires_verified_annotated_tag_before_create_and_edit():
    jobs = workflow("publish")["jobs"]
    release = jobs["release"]
    if (release["if"] != "needs.metadata.outputs.release == 'true'"
            or set(release["needs"]) != set(jobs) - {"release"}
            or "continue-on-error" in release):
        raise SystemExit("release must require matching metadata and successful dependencies")
    step = release["steps"][-1]
    if step["shell"] != "bash" or "if" in step or "continue-on-error" in step:
        raise SystemExit("publish step must run unconditionally within the release job")
    version = re.search(r'\.version = "([^"]+)"', Path("build.zig.zon").read_text())[1]
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    scenarios = ("lightweight", "missing", "unsigned", "string", "wrong_ref", "wrong_tag",
                 "wrong_object", "wrong_commit", "wrong_checkout", "wrong_event", "nested",
                 "moved", "ref_error", "tag_error", "recheck_error", "view_error", "valid")
    with tempfile.TemporaryDirectory() as directory:
        gh = Path(directory) / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o700)
        env = dict(PATH=f"{directory}:{os.environ['PATH']}", fixture=directory,
                   GITHUB_REPOSITORY="example/project", GITHUB_REF_NAME=f"v{version}",
                   GITHUB_SHA=head, oid="a" * 40)
        check_metadata(jobs, env)
        failures = [(op, case) for op in ("create", "edit") for case in scenarios
                    if not check_case(step, env, op, case)]
    if failures:
        raise SystemExit(f"publish_requires_verified_annotated_tag_before_create_and_edit failed {failures}")
    print(f"metadata routing and {2 * len(scenarios)} offline publication fixtures passed")


if __name__ == "__main__":
    publish_requires_verified_annotated_tag_before_create_and_edit()
