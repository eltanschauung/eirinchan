"""Offline snapshots and upgrades for the single-host Compose installer."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
STATE = ROOT / ".eirinchan"
BACKUPS = ROOT / ".eirinchan-backups"
IMAGE = "ghcr.io/eltanschauung/eirinchan"
LOCAL = "eirinchan:local"
VERSION = re.compile(r"v?([0-9]+\.[0-9]+\.[0-9]+)")
REQUIRED = ("install.env", "secrets/postgres_password", "secrets/secret_key_base")
GEOIP = ("secrets/maxmind_account_id", "secrets/maxmind_license_key")
DATA = ("database.dump", "application.tar")


def check(ok, message):
    if not ok:
        raise ValueError(message)


def docker(*args, output=None, source=None, capture=False):
    result = subprocess.run(
        ["docker", *args], check=True, stdin=source or subprocess.DEVNULL,
        stdout=subprocess.PIPE if capture else output,
    )
    if capture:
        return result.stdout.decode().strip()


def settings(directory):
    values = {}
    for line in (directory / "install.env").read_text().splitlines():
        if line.strip() and not line.startswith("#"):
            key, sep, value = line.partition("=")
            check(sep and key not in values, "Invalid or duplicate installation setting")
            values[key] = value
    check(re.fullmatch(r"[a-z0-9][a-z0-9_-]*", values.get("COMPOSE_PROJECT_NAME", "")),
          "Invalid Compose project name")
    for name in ("POSTGRES_DB", "POSTGRES_USER", "EIRINCHAN_HOST"):
        check(values.get(name), "Incomplete installation configuration")
    return values


def private_files(values):
    return REQUIRED + (GEOIP if values.get("EIRINCHAN_GEOIP_ENABLED") == "1" else ())


def compose(*args, **kwargs):
    profile = ["--profile", "geoip"] if settings(STATE).get("EIRINCHAN_GEOIP_ENABLED") == "1" else []
    return docker("compose", "--project-directory", ROOT, "--env-file", STATE / "install.env",
                  "-f", ROOT / "compose.yaml", *profile, *args, **kwargs)


def start(*services):
    compose("up", "-d", "--wait", "--wait-timeout", "150", "--no-build", *services)


def db(command, *args, **kwargs):
    env = settings(STATE)
    compose("exec", "-T", "database", command, "--username", env["POSTGRES_USER"],
            "--dbname", env["POSTGRES_DB"], *args, **kwargs)


def app(*args, **kwargs):
    compose("run", "--rm", "--no-deps", "-T", "app", *args, **kwargs)


def digest(path):
    with path.open("rb") as f:
        h = hashlib.sha256()
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
        return h.hexdigest()


def verify(directory):
    manifest = json.loads((directory / "manifest.json").read_text())
    check(manifest["format"] == 1, "Unsupported backup format")
    required = private_files(settings(directory)) + DATA
    check(set(manifest["sha256"]) == set(required), "Incomplete backup")
    for name in required:
        path = directory / name
        check(path.is_file() and not path.is_symlink() and path.stat().st_size
              and digest(path) == manifest["sha256"][name], "Invalid backup file: " + name)
    with tarfile.open(directory / "application.tar", "r|") as archive:
        for entry in archive:
            path = Path(entry.name)
            check((entry.isfile() or entry.isdir()) and not path.is_absolute()
                  and ".." not in path.parts and path.parts[:2] != ("var", "geoip"),
                  "Unsafe application archive entry")


def snapshot(destination):
    env = settings(STATE)
    parent = destination.parent if destination else BACKUPS
    parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if destination is None:
        destination = parent / (time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + "-" + secrets.token_hex(4))
    check(not destination.exists(), "Backup destination already exists")
    with tempfile.TemporaryDirectory(dir=parent, prefix=".incomplete-") as temp:
        directory = Path(temp)
        (directory / "secrets").mkdir()
        for name in private_files(env):
            shutil.copyfile(STATE / name, directory / name)
        with (directory / DATA[0]).open("wb") as output:
            db("pg_dump", "--format=custom", output=output)
        with (directory / DATA[1]).open("wb") as output:
            app("tar", "-C", "/var/lib/eirinchan", "--exclude=./var/geoip", "-cf", "-", ".", output=output)
        hashes = {name: digest(directory / name) for name in private_files(env) + DATA}
        (directory / "manifest.json").write_text(json.dumps({"format": 1, "sha256": hashes}) + "\n")
        verify(directory)
        directory.rename(destination)
    print("Verified private backup:", destination, flush=True)
    return destination


def choose_image(version):
    if version == "build":
        tag = "eirinchan:build-" + secrets.token_hex(8)
        docker("build", "-t", tag, ROOT)
        return tag
    match = VERSION.fullmatch(version)
    check(match or version == "latest", "Expected a version such as 2.5.0 or latest")
    ref = IMAGE + ":" + (match[1] if match else version)
    docker("pull", ref)
    pin = docker("image", "inspect", "--format", "{{index .RepoDigests 0}}", ref, capture=True)
    check(re.fullmatch(re.escape(IMAGE) + r"@sha256:[0-9a-f]{64}", pin), "Unexpected image digest")
    return pin


def ensure_image(ref):
    try:
        docker("image", "inspect", ref, output=subprocess.DEVNULL)
    except subprocess.CalledProcessError:
        if ref.startswith((IMAGE + "@", IMAGE + ":")):
            docker("pull", ref)
        elif ref == LOCAL or ref.startswith("eirinchan:build-"):
            docker("build", "-t", ref, ROOT)
        else:
            raise


def restore(directory, image, previous):
    # Compose sees new named volumes even if the original container was stopped.
    suffix = "-" + secrets.token_hex(8)
    env = settings(directory)
    with tempfile.TemporaryDirectory(dir=ROOT, prefix=".eirinchan.new.") as temp:
        pending = Path(temp) / "pending"
        (pending / "secrets").mkdir(parents=True)
        for name in private_files(env):
            shutil.copyfile(directory / name, pending / name)
        env.update(EIRINCHAN_IMAGE=image, EIRINCHAN_VOLUME_SUFFIX=suffix)
        (pending / "install.env").write_text("".join(f"{k}={v}\n" for k, v in env.items()))
        if previous:
            compose("down")
            STATE.rename(previous)
        try:
            pending.rename(STATE)
            compose("config", "--quiet")
            start("database")
            with (directory / DATA[0]).open("rb") as dump:
                db("pg_restore", "--no-owner", "--no-privileges", "--exit-on-error",
                   "--single-transaction", source=dump)
            with (directory / DATA[1]).open("rb") as archive:
                app("tar", "--no-same-owner", "--no-overwrite-dir", "-C", "/var/lib/eirinchan",
                    "-xf", "-", source=archive)
            app("/app/bin/container-migrate")
            start("app")
            if env.get("EIRINCHAN_GEOIP_ENABLED") == "1":
                compose("up", "-d", "geoipupdate")
            # Reconnect the public proxy last so no posts arrive during migration.
            start("caddy")
        except BaseException:
            try:
                if STATE.exists():
                    compose("down")
            finally:
                # Restore the original selection even if the daemon is unavailable.
                if STATE.exists():
                    STATE.rename(Path(temp) / "failed")
                if previous:
                    previous.rename(STATE)
            raise


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("backup").add_argument("directory", type=Path, nargs="?")
    update = commands.add_parser("update")
    choice = update.add_mutually_exclusive_group()
    choice.add_argument("version", nargs="?", default="latest")
    choice.add_argument("--build", action="store_true")
    recovery = commands.add_parser("restore")
    recovery.add_argument("directory", type=Path)
    recovery.add_argument("--replace", action="store_true")
    args = parser.parse_args()
    installed = STATE.exists()
    if installed:
        for key, value in settings(STATE).items():
            check(os.environ.get(key, value) == value,
                  f"Shell override for {key} differs from install.env")
    if args.command == "backup" and args.directory:
        path = args.directory.resolve()
        check(not path.exists(), "Backup destination already exists")
        check(ROOT not in path.parents or BACKUPS in path.parents,
              "Keep backups outside the checkout or inside .eirinchan-backups/")
    if args.command == "restore":
        check(not installed or args.replace, "Use --replace to restore over an installation")
        verify(args.directory)
        env = settings(args.directory)
        for key, value in env.items():
            check(os.environ.get(key, value) == value,
                  f"Shell override for {key} differs from the backup")
        project = env["COMPOSE_PROJECT_NAME"]
        if installed:
            check(project == settings(STATE)["COMPOSE_PROJECT_NAME"], "Compose project mismatch")
        else:
            check(not docker("ps", "-aq", "--filter", "label=com.docker.compose.project=" + project, capture=True),
                  "An existing Compose project is still present")
        image = env.get("EIRINCHAN_IMAGE", LOCAL)
        ensure_image(image)
    elif args.command == "update":
        image = choose_image("build" if args.build else args.version)

    if not installed:
        check(args.command == "restore", "No installation found")
        restore(args.directory, image, None)
        return

    compose("config", "--quiet")
    active = settings(STATE)
    # A wrong project or missing volume must not yield an empty replacement site.
    for volume in ("database-data", "application-state"):
        name = active["COMPOSE_PROJECT_NAME"] + "_" + volume + active.get("EIRINCHAN_VOLUME_SUFFIX", "")
        docker("volume", "inspect", name, output=subprocess.DEVNULL)
    running = compose("ps", "--services", "--status", "running", capture=True).splitlines()
    resume = True
    try:
        compose("stop", "caddy", "app")
        start("database")
        current = snapshot(args.directory if args.command == "backup" else None)
        if args.command != "backup":
            source = args.directory if args.command == "restore" else current
            previous = current / "previous-installation"
            print("Previous installation will be retained in", previous, flush=True)
            restore(source, image, previous)
            resume = False
            print("Migration and health checks passed.")
    finally:
        if resume and STATE.exists() and settings(STATE) == active:
            if running:
                start(*running)
            if "database" not in running:
                compose("stop", "database")


if __name__ == "__main__":
    os.umask(0o077)
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        main()
    except (OSError, ValueError, KeyError, tarfile.TarError, subprocess.CalledProcessError, KeyboardInterrupt) as exc:
        sys.exit(f"Maintenance failed: {exc}")
