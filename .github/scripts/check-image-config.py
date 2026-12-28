#!/usr/bin/env python3
"""Compare a flattened image's settings with those of the image it starts from.

php, db and typesense end in `FROM scratch` and one COPY, which keeps the files
of the upstream image and nothing else it declares. Their Dockerfiles repeat
what matters; this fails when an upstream release adds or changes something
they do not repeat.

Usage: check-image-config.py php|db|typesense <built image>
"""
import json
from pathlib import Path
import re
import subprocess
import sys

REPO = Path(__file__).resolve().parents[2]
# Dockerfile, its first stage, and what is left out on purpose: variables that
# only compiling uses or nothing reads, and MySQL's X Protocol port (off here).
IMAGES = {
    "php": ("Dockerfile", "php-build", {
        "PHPIZE_DEPS", "PHP_CFLAGS", "PHP_CPPFLAGS", "PHP_LDFLAGS", "GPG_KEYS",
        "PHP_VERSION", "PHP_URL", "PHP_ASC_URL", "PHP_SHA256"}),
    "db": ("_docker/mysql/Dockerfile", "build", {
        "GOSU_VERSION", "MYSQL_MAJOR", "MYSQL_VERSION", "MYSQL_SHELL_VERSION", "33060/tcp"}),
    "typesense": ("_docker/typesense/Dockerfile", "build", set()),
}


def docker(*args):
    return subprocess.run(["docker", *args], check=True, capture_output=True, text=True).stdout


def upstream_config(reference):
    image = json.loads(docker("buildx", "imagetools", "inspect", reference, "--format", "{{json .Image}}"))
    if "config" not in image:
        platform = docker("version", "--format", "{{.Server.Os}}/{{.Server.Arch}}").strip()
        image = next(value for key, value in image.items() if key.startswith(platform))
    return image["config"]


def main():
    service, built = sys.argv[1:]
    dockerfile, stage, left_out = IMAGES[service]
    text = (REPO / dockerfile).read_text(encoding="utf-8")
    reference = re.search(rf"^FROM (\S+) AS {stage}$", text, re.MULTILINE).group(1)
    base = upstream_config(reference)
    ours = json.loads(docker("image", "inspect", built))[0]["Config"]

    def env(config):
        return dict(item.split("=", 1) for item in config.get("Env") or [])

    problems = [f"variable {name}={value!r} is {env(ours).get(name)!r}"
                for name, value in env(base).items() if name not in left_out and env(ours).get(name) != value]
    for key, default in (("WorkingDir", "/"), ("StopSignal", "SIGTERM"), ("Cmd", None)):
        if (base.get(key) or default) != (ours.get(key) or default):
            problems.append(f"{key} {base.get(key)!r} is {ours.get(key)!r}")
    for key in ("ExposedPorts", "Volumes"):
        expected = set(base.get(key) or {}) - left_out
        if expected != set(ours.get(key) or {}):
            problems.append(f"{key} {sorted(expected)} is {sorted(ours.get(key) or {})}")
    for problem in problems:
        print(f"ERROR: {dockerfile} no longer matches {reference.split('@')[0]}: {problem}", file=sys.stderr)
    if problems:
        sys.exit(1)
    print(f"    {service}: settings of {reference.split('@')[0]} kept")


if __name__ == "__main__":
    main()
