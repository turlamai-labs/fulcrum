"""Check release workflow structure and embedded Bash without executing jobs."""
import argparse
from graphlib import CycleError, TopologicalSorter
from pathlib import Path
import re
import subprocess
import unittest

import yaml


class UniqueLoader(yaml.SafeLoader):
    pass


def mapping(loader, node, deep=False):
    result = {}
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in result:
            raise ValueError(
                f"duplicate YAML key {key!r} at line {key_node.start_mark.line + 1}"
            )
        result[key] = loader.construct_object(value_node, deep=deep)
    return result


UniqueLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, mapping)


def validate(source):
    data = yaml.load(source, Loader=UniqueLoader)
    if not isinstance(data, dict) or not isinstance(data.get("jobs"), dict) or not data["jobs"]:
        raise ValueError("missing or empty jobs")
    jobs = data["jobs"]
    dependencies = {}
    for name, job in jobs.items():
        if not isinstance(job, dict):
            raise ValueError(f"invalid job {name}")
        needs = job.get("needs", [])
        needs = [needs] if isinstance(needs, str) else needs
        if not isinstance(needs, list) or not all(isinstance(n, str) and n in jobs for n in needs):
            raise ValueError(f"unknown dependency for {name}")
        dependencies[name] = needs
    try:
        tuple(TopologicalSorter(dependencies).static_order())
    except CycleError as exc:
        raise ValueError(f"cyclic job dependencies: {exc.args[1]}") from exc

    for name, job in jobs.items():
        if "uses" in job:
            continue
        steps = job.get("steps")
        if not isinstance(steps, list) or not steps:
            raise ValueError(f"empty job {name}")
        for index, step in enumerate(steps, 1):
            if not isinstance(step, dict):
                raise ValueError(f"invalid step {name}/{index}")
            run = step.get("run")
            shell = step.get(
                "shell",
                job.get("defaults", {}).get("run", {}).get(
                    "shell", data.get("defaults", {}).get("run", {}).get("shell")
                ),
            )
            runner = job.get("runs-on", "")
            unix = isinstance(runner, str) and runner.startswith(("ubuntu", "macos"))
            if run is None:
                continue
            if not isinstance(run, str):
                raise ValueError(f"invalid run script {name}/{index}")
            # Explicit Bash, including a custom Bash invocation, or the
            # default shell on a statically known Unix runner.
            bash = isinstance(shell, str) and shell.split()[:1] == ["bash"]
            if not (bash or (shell is None and unix)):
                continue
            run = re.sub(r"\$\{\{.*?\}\}", "ACTION_EXPRESSION", run, flags=re.S)
            parsed = subprocess.run(
                ["bash", "-n"], input=run, text=True, capture_output=True
            )
            if parsed.returncode:
                raise ValueError(f"Bash syntax in {name}/{index}: {parsed.stderr.strip()}")


class ValidationTests(unittest.TestCase):
    def test_valid_dependencies_and_actions_expression(self):
        validate("""
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo "\${{ github.ref_name }}"
  publish:
    needs: build
    uses: example/repo/.github/workflows/release.yml@main
""".replace(r"\$", "$"))

    def test_duplicate_key(self):
        with self.assertRaisesRegex(ValueError, "duplicate YAML key"):
            validate("jobs: {build: {runs-on: ubuntu-latest, runs-on: macos-latest}}")

    def test_empty_job(self):
        with self.assertRaisesRegex(ValueError, "empty job"):
            validate("jobs: {build: {runs-on: ubuntu-latest, steps: []}}")

    def test_unknown_dependency(self):
        with self.assertRaisesRegex(ValueError, "unknown dependency"):
            validate("jobs: {build: {needs: absent, steps: [{run: echo}]}}")

    def test_cyclic_dependency(self):
        with self.assertRaisesRegex(ValueError, "cyclic job dependencies"):
            validate("jobs: {a: {needs: b}, b: {needs: a}}")

    def test_default_unix_bash(self):
        with self.assertRaisesRegex(ValueError, "Bash syntax in build/1"):
            validate("jobs: {build: {runs-on: ubuntu-latest, steps: [{run: 'if true; then'}]}}")

    def test_custom_bash_on_windows(self):
        with self.assertRaisesRegex(ValueError, "Bash syntax in build/1"):
            validate("""
jobs:
  build:
    runs-on: windows-latest
    steps:
      - shell: bash --noprofile {0}
        run: 'if true; then'
""")

    def test_job_default_overrides_workflow_default(self):
        validate("""
defaults: {run: {shell: bash}}
jobs:
  build:
    runs-on: windows-latest
    defaults: {run: {shell: pwsh}}
    steps:
      - run: 'if ($true) {'
""")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(ValidationTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1
    for path in (
        Path(".github/workflows/release.yml"),
        Path(".github/workflows/version-release.yml"),
        Path(".github/workflows/dmg-background.yml"),
    ):
        try:
            validate(path.read_text(encoding="utf-8"))
        except (ValueError, yaml.YAMLError) as exc:
            parser.exit(1, f"{path}: {exc}\n")
        print(f"{path}: duplicate-key, job dependency and Bash syntax checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
