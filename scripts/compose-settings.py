#!/usr/bin/env python3
"""Read selected non-secret settings from rendered Compose JSON on stdin."""
import json
import re
import sys


def resolve(config, args):
    command, *values = args
    if command == "project":
        name = config.get("name", "")
        if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", name):
            raise ValueError("Invalid Compose project name")
        return [name]
    if command == "volume":
        service, target = values
        mounts = [m for m in config["services"].get(service, {}).get("volumes", [])
                  if m.get("target") == target]
        if not mounts:
            return [""]
        if len(mounts) != 1 or mounts[0].get("type") != "volume":
            raise ValueError(f"{service}:{target} must use a named volume for these backup/restore helpers")
        definition = config.get("volumes", {}).get(mounts[0]["source"], {})
        if not definition.get("external") and (definition.get("driver", "local") != "local" or definition.get("driver_opts")):
            raise ValueError("Provision custom storage separately as an external volume before using these helpers")
        name = definition.get("name", "")
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", name):
            raise ValueError(f"Cannot resolve Docker volume for {service}:{target}")
        return [name]
    if command == "external":
        return ["1" if any(v.get("name") == values[0] and v.get("external")
                           for v in config.get("volumes", {}).values()) else "0"]
    if command == "secrets":
        # File-based top-level secrets (compose.secrets.yml), one
        # "name<TAB>host path" line each. Names become file names inside a
        # backup, so only plain identifiers are accepted.
        lines = []
        for name, definition in sorted((config.get("secrets") or {}).items()):
            path = (definition or {}).get("file")
            if not path:
                continue
            if not re.fullmatch(r"[a-z0-9_]+", name):
                raise ValueError(f"Unsupported secret name for backup/restore: {name!r}")
            if "\t" in path or "\n" in path:
                raise ValueError(f"Unsupported secret file path for {name}")
            lines.append(f"{name}\t{path}")
        return lines
    if command == "manifests":
        build = config["services"]["php"].get("build", {})
        settings = build.get("args", {})
        # `manifests` lists them all; `manifests modules` / `manifests themes`
        # only that kind. The IIIF list counts only where it is built in.
        iiif = str(settings.get("ENABLE_IIIF", "")).lower() == "true"
        kinds = {
            "modules": ["_docker/default-modules.txt", "_docker/extra-modules.txt",
                        settings.get("EXTRA_MODULES_FILE"),
                        "_docker/iiif-modules.txt" if iiif else None],
            "themes": ["_docker/default-themes.txt", "_docker/extra-themes.txt",
                       settings.get("EXTRA_THEMES_FILE")],
        }
        paths = kinds[values[0]] if values else kinds["modules"] + kinds["themes"]
        return list(dict.fromkeys(p for p in paths if p))
    if command == "extension-layout":
        # "volume": modules/themes are admin-managed volumes that shadow the
        # image's copies (the default). "image": compose.immutable.yml.
        mounts = config["services"]["php"].get("volumes", [])
        on_volume = any(m.get("target") == "/var/www/html/modules" for m in mounts)
        return ["volume" if on_volume else "image"]
    if command == "image-source":
        # "pull" with compose.images.yml, which removes the build sections.
        return ["build" if config["services"]["php"].get("build") else "pull"]
    if command == "local-builds":
        # Services whose image is built from this checkout, not from a remote
        # repository. Compose renders a local context as an absolute path.
        contexts = {name: (service.get("build") or {}).get("context", "")
                    for name, service in config["services"].items()}
        return sorted(name for name, context in contexts.items() if context.startswith("/"))
    if command == "php-env-names":
        return sorted(config["services"]["php"].get("environment") or {})
    raise ValueError(f"Unknown setting: {command}")


if __name__ == "__main__":
    try:
        for value in resolve(json.load(sys.stdin), sys.argv[1:]):
            print(value)
    except (ValueError, KeyError, TypeError) as error:
        sys.exit(f"ERROR: {error}")
