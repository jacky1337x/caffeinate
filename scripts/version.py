"""Manage the shared XcodeGen version and check GitHub release tags."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

PROJECT = Path(__file__).resolve().parents[1] / "project.yml"
PART = r"(?:0|[1-9][0-9]*)"
VERSION = rf"{PART}\.{PART}\.{PART}"
TAG = re.compile(rf"v({VERSION})")


def field(text, name, pattern):
    # Only edit the one quoted value in the project's shared base settings.
    lines = list(re.finditer(rf'^ *{name}:.*$', text, re.MULTILINE))
    if len(lines) != 1:
        raise ValueError(f"Expected one {name} in project.yml")
    match = re.fullmatch(rf'    {name}: "({pattern})"', lines[0].group())
    if not match:
        raise ValueError(f"Invalid {name} in project.yml")
    return match[1]


def read(text):
    return field(text, "MARKETING_VERSION", VERSION), int(field(text, "CURRENT_PROJECT_VERSION", "[1-9][0-9]*"))


def bump(text, component):
    version, build = read(text)
    if component != "build":
        numbers = [int(value) for value in version.split(".")]
        index = ("major", "minor", "patch").index(component)
        numbers[index] += 1
        numbers[index + 1:] = [0] * (2 - index)
        updated = ".".join(map(str, numbers))
        text = text.replace(f'MARKETING_VERSION: "{version}"', f'MARKETING_VERSION: "{updated}"')
    return text.replace(f'CURRENT_PROJECT_VERSION: "{build}"', f'CURRENT_PROJECT_VERSION: "{build + 1}"')


def validate(tag, current, previous):
    version, build = current
    if tag != "v" + version:
        raise ValueError(f"Tag {tag!r} must match project.yml (v{version})")
    for old_version, old_build in previous:
        if tuple(map(int, version.split("."))) <= tuple(map(int, old_version.split("."))):
            raise ValueError(f"Release version must be newer than {old_version}")
        if build <= old_build:
            raise ValueError(f"Build number must exceed {old_build} from v{old_version}")


def git(*args):
    return subprocess.check_output(["git", *args], cwd=PROJECT.parent, text=True).strip()


def history(tag):
    for name in git("tag", "--list", "v*").splitlines():
        match = TAG.fullmatch(name)
        if match and name != tag:
            version, build = read(git("show", f"refs/tags/{name}:project.yml"))
            if name != "v" + version:
                raise ValueError(f"Tag {name} has inconsistent project metadata")
            yield version, build


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--bump", choices=("build", "major", "minor", "patch"))
    group.add_argument("--check-tag", metavar="vX.Y.Z")
    group.add_argument("--tag", action="store_true", help="Print the expected tag")
    group.add_argument("--build", action="store_true", help="Print only the build number")
    args = parser.parse_args()
    text = PROJECT.read_text()
    if args.bump:
        text = bump(text, args.bump)
        read(text)
        PROJECT.write_text(text)
    version, build = read(text)
    if args.check_tag is not None:
        validate(args.check_tag, (version, build), history(args.check_tag))
    if args.tag or args.build:
        print("v" + version if args.tag else build)
        return
    print(f"{version} ({build})")
    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print(f"version={version}\nbuild={build}", file=output)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
