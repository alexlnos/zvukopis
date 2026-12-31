#!/usr/bin/env python3
"""Update the current user's existing Zvukopis Flatpak from the host."""
import argparse
import base64
import configparser
from contextlib import contextmanager, nullcontext
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess as sp
import sys
import tempfile
import time

APP = "ru.zvukopis.linux"
REF = f"app/{APP}/x86_64/stable"
FLAGS = ("--user", "--noninteractive", "--no-deps", "--no-related")
HEX = r"[a-f0-9]{64}"
PUBLIC_KEY = "lt7wpyeT6GRjJj81KV2N6rWLQL/1eoL5MZtfnOeaIxI="
VERSION = r"(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){2}"
REQUEST = re.compile(rf"ZVUKOPIS_INSTALL_FLATPAK ({VERSION}) ({HEX})\n".encode("ascii"))
LIMIT = 1_073_741_824


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def run(*args):
    result = sp.run(args, env=dict(os.environ, LC_ALL="C", LANGUAGE="C"), stdin=sp.DEVNULL,
                    capture_output=True, text=True, encoding="utf-8", errors="replace")
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or f"{args[0]} {args[1]} failed")
    return result.stdout.strip()


def info(field):
    return run("flatpak", "info", "--user", f"--show-{field}", REF)


def idle(wait_for_exit=False):
    # flatpak ps may briefly list a sandbox after flatpak run has exited.
    # Only give a known exiting child a grace period. An unrelated running
    # instance must never be stopped or have its installation changed.
    deadline = time.monotonic() + (5 if wait_for_exit else 0)
    while APP in run("flatpak", "ps", "--columns=application").split():
        require(time.monotonic() < deadline, "Завершите запись и закройте Звукопись.")
        time.sleep(.1)


def keyfile(text):
    config = configparser.ConfigParser(interpolation=None, delimiters=("=",))
    config.optionxform = str
    config.read_string(text)
    return config


def permissions(metadata):
    config = keyfile(metadata)
    require(config["Application"]["name"] == APP, "Неожиданный идентификатор приложения.")
    # Runtime changes or new permissions need a separate review in the system
    # manager. This updater only swaps the application and its exact backup.
    return (config["Application"]["runtime"],
            {key: dict(config[key]) for key in config if key != "Application"})


def checksum(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


@contextmanager
def cached_file(name, limit):
    # Every component is opened relative to an already opened directory.
    # Never follow a sandbox link into an unrelated host directory.
    folder = Path.home() / ".var" / "app" / APP / "data/zvukopis/Updates"
    require(folder.is_absolute() and ".." not in folder.parts and Path(name).name == name,
            "Недопустимый каталог обновления.")
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC
    directory = os.open("/", flags | os.O_DIRECTORY)
    try:
        for part in folder.parts[1:]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=directory)
            os.close(directory)
            directory = child
        file = os.open(name, flags | os.O_NONBLOCK, dir_fd=directory)
    finally:
        os.close(directory)
    with os.fdopen(file, "rb") as stream:
        attrs = os.fstat(file)
        require(stat.S_ISREG(attrs.st_mode) and attrs.st_uid == os.getuid()
                and attrs.st_nlink == 1 and 0 < attrs.st_size <= limit,
                "Ожидался обычный файл обновления допустимого размера.")
        yield stream


def unique_fields(items):
    fields = dict(items)
    require(len(fields) == len(items), "Повторяющееся поле манифеста.")
    return fields


def verify_bundle(work, version, digest, minimum_version, minimum_build):
    with cached_file("linux-x64.json", 16384) as stream:
        raw = stream.read(16385)
    require(len(raw) <= 16384, "Превышен размер манифеста.")
    try:
        envelope = json.loads(raw, object_pairs_hook=unique_fields)
        require(isinstance(envelope, dict) and set(envelope) == {"payload", "signature"},
                "Некорректный формат манифеста.")
        body, signature = (base64.b64decode(envelope[k], validate=True)
                           for k in ("payload", "signature"))
        require(body and len(signature) == 64, "Некорректная подпись манифеста.")
        # DER SubjectPublicKeyInfo for Ed25519 and the public key pinned by
        # native/sign-update.swift and core/zvuk-core/src/desktop.rs.
        key = bytes.fromhex("302a300506032b6570032100") + base64.b64decode(PUBLIC_KEY, validate=True)
        for filename, data in (("public.der", key), ("body", body), ("signature", signature)):
            with (work / filename).open("xb") as file:
                file.write(data)
        try:
            run("openssl", "pkeyutl", "-verify", "-pubin", "-rawin", "-keyform", "DER",
                "-inkey", work / "public.der", "-in", work / "body", "-sigfile", work / "signature")
        except (OSError, RuntimeError) as error:
            raise RuntimeError("Не удалось проверить подпись обновления через OpenSSL 3.") from error
        release = json.loads(body, object_pairs_hook=unique_fields)
    except (TypeError, ValueError, RecursionError) as error:
        raise RuntimeError("Не удалось прочитать манифест обновления.") from error
    require(isinstance(release, dict) and set(release) == {"version", "build", "size", "target", "sha256"}
            and release["target"] == "linux-x64" and release["version"] == version
            and re.fullmatch(VERSION, version) and tuple(map(int, version.split("."))) > minimum_version
            and type(release["build"]) is int and minimum_build < release["build"] <= 10_000_000
            and type(release["size"]) is int and 0 < release["size"] <= LIMIT
            and release["sha256"] == digest and re.fullmatch(HEX, digest),
            "Версия, платформа, размер или SHA-256 не соответствуют запросу.")
    # Work exclusively on a private snapshot from this point onwards.
    snapshot = work / "verified.flatpak"
    remaining = release["size"]
    hashed = hashlib.sha256()
    with cached_file(f"Zvukopis-{version}-linux-x64.flatpak", remaining) as src, snapshot.open("xb") as dst:
        while remaining:
            block = src.read(min(remaining, 1024 * 1024))
            require(block, "Пакет обновления короче заявленного размера.")
            dst.write(block)
            hashed.update(block)
            remaining -= len(block)
        require(not src.read(1) and hashed.hexdigest() == digest,
                "Не совпадает размер или SHA-256 пакета обновления.")
    return snapshot, release["build"]


def installation():
    old, origin = info("commit"), info("origin")
    location = Path(info("location"))
    require(re.fullmatch(HEX, old) and re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]*", origin)
            and location.is_absolute() and location.parts[-5:] == (*Path(REF).parts, old),
            "Требуется установленная пользователем Звукопись для x86_64, ветка stable.")
    return old, origin, location.parents[4] / "repo"


def require_standalone(repo, origin):
    remote = keyfile((repo / "config").read_text())[f'remote "{origin}"']
    require(not remote.get("url", "") and remote.get("xa.main-ref") == REF,
            "У этой установки есть источник. Обновите её из настроенного репозитория.")


def launch(state, work):
    idle()
    old, origin, repo = expected = installation()
    require_standalone(repo, origin)
    with tempfile.TemporaryFile() as output:
        child = sp.run(["flatpak", "run", "--user", "--arch=x86_64", "--branch=stable",
                        f"--commit={old}", "--env=ZVUKOPIS_MANAGED_FLATPAK=1", APP],
                       stdin=sp.DEVNULL, stdout=output, start_new_session=True)
        require(child.returncode == 0, "Звукопись завершилась с ошибкой. Обновление отменено.")
        line = os.pread(output.fileno(), 256, 0)
    minimum_version, minimum_build = (0, 4, 0), 1
    while line:
        match = REQUEST.fullmatch(line)
        require(match, "Некорректный или повторный запрос обновления.")
        version, digest = (s.decode("ascii") for s in match.groups())
        with tempfile.TemporaryFile() as output:
            # Drop the install scratch area before waiting on another session.
            with tempfile.TemporaryDirectory(dir=work) as tmp:
                bundle, minimum_build = verify_bundle(Path(tmp), version, digest,
                                                      minimum_version, minimum_build)
                args = argparse.Namespace(version=version, bundle=bundle, sha256=digest,
                                          yes=True, expected=expected, managed_output=output)
                restarted = update(args, state, Path(tmp))
            if restarted is None:
                return
            child, commit = restarted
            expected = commit, origin, repo
            minimum_version = tuple(map(int, version.split(".")))
            # A failure after the successful startup receipt is not an
            # installation failure and must never trigger a later rollback.
            require(child.wait() == 0, "Звукопись завершилась с ошибкой. Обновление отменено.")
            line = os.pread(output.fileno(), 256, 0)
            ready = f"ZVUKOPIS_READY {version}\n".encode()
            require(line.startswith(ready), "Нарушен порядок подтверждений запуска.")
            line = line[len(ready):]


def save_backup(repo, old, work, backup):
    # The remote-tracking ref can already point at a staged update. Export
    # exactly the deployed commit, without changing refs in the user's repo.
    snap = work / "snapshot"
    run("ostree", "init", f"--repo={snap}", "--mode=archive-z2")
    run("ostree", "pull-local", "--untrusted", f"--repo={snap}", repo, old)
    run("ostree", "refs", f"--repo={snap}", f"--create={REF}", old)
    temp = work / "previous.flatpak"
    run("flatpak", "build-bundle", "--arch=x86_64", snap, temp, APP, "stable")
    digest = checksum(temp)
    with temp.open("rb") as stream:
        os.fsync(stream.fileno())
    temp.replace(backup)
    folder = os.open(backup.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(folder)
    finally:
        os.close(folder)
    return digest


def prepare(args, repo, origin, work):
    remote = keyfile((repo / "config").read_text())[f'remote "{origin}"']
    url = remote.get("url", "")
    if args.bundle:
        require_standalone(repo, origin)
        bundle = work / "candidate.flatpak"
        require(args.bundle.is_file(), "Укажите обычный файл .flatpak.")
        shutil.copyfile(args.bundle, bundle)
        require(checksum(bundle) == args.sha256, "Неверная контрольная сумма пакета.")
        inspection = work / "inspect"
        run("ostree", "init", f"--repo={inspection}", "--mode=archive-z2")
        run("flatpak", "build-import-bundle", inspection, bundle)
        require(run("ostree", "refs", f"--repo={inspection}") == REF, "Пакет для другого приложения.")
        commit = run("ostree", "rev-parse", f"--repo={inspection}", REF)
        metadata = run("ostree", "cat", f"--repo={inspection}", commit, "/metadata")
        # A bundle may also contain a repository URL and keyring. Installing
        # it verbatim could turn a standalone origin into an unsigned remote.
        # Re-export only the authenticated application commit, no new source.
        clean = work / "application.flatpak"
        run("flatpak", "build-bundle", "--arch=x86_64", inspection, clean, APP, "stable")
        command = ("flatpak", "install", *FLAGS, "--bundle", "--or-update", clean)
    else:
        require(url.startswith(("https://", "file:///")) and
                remote.getboolean("gpg-verify", False) and remote.getboolean("gpg-verify-summary", False)
                and origin in run("flatpak", "remotes", "--user", "--columns=name").splitlines(),
                "Нет активного подписанного источника. Для отдельного пакета нужны --bundle и --sha256.")
        commit = run("flatpak", "remote-info", "--user", "--show-commit", origin, REF)
        metadata = run("flatpak", "remote-info", "--user", "--show-metadata", f"--commit={commit}", origin, REF)
        command = ("flatpak", "update", *FLAGS, f"--commit={commit}", REF)
    require(re.fullmatch(HEX, commit), "Некорректная ревизия Flatpak.")
    require(permissions(metadata) == permissions(info("metadata")),
            "Изменились разрешения или среда выполнения. Проверьте пакет через менеджер Flatpak.")
    return commit, command


def start(commit, rollback, output, managed=False):
    flag = "ZVUKOPIS_ROLLBACK" if rollback else "ZVUKOPIS_UPDATE_PROBE"
    options = ["--env=ZVUKOPIS_MANAGED_FLATPAK=1"] if managed else []
    return sp.Popen(["flatpak", "run", "--user", "--arch=x86_64", "--branch=stable",
                     f"--commit={commit}", f"--env={flag}=1", *options, APP],
                    stdin=sp.DEVNULL, stdout=output, start_new_session=True)


def probe(commit, version, timeout=90, managed_output=None):
    expected = f"ZVUKOPIS_READY {version}".encode()
    with (tempfile.TemporaryFile() if managed_output is None else nullcontext(managed_output)) as output:
        child = (start(commit, False, output) if managed_output is None
                 else start(commit, False, output, managed=True))
        deadline = time.monotonic() + timeout
        while child.poll() is None:
            lines = os.pread(output.fileno(), 8192, 0).split(b"\n")[:-1]
            if expected in lines:
                time.sleep(0.25)
                if child.poll() is None:
                    return child
                break
            if time.monotonic() >= deadline or any(line.startswith(b"ZVUKOPIS_READY ") for line in lines):
                print("Запуск не подтверждён. Закройте Звукопись для возврата к предыдущей версии.",
                      file=sys.stderr, flush=True)
                child.wait()  # Never terminate an application that might be recording.
                break
            time.sleep(0.1)
    raise RuntimeError("Новая версия не подтвердила запуск.")


def update(args, state, work):
    idle(wait_for_exit=getattr(args, "managed_output", None) is not None)
    old, origin, repo = current = installation()
    require(getattr(args, "expected", current) == current,
            "Установка изменилась после запуска. Обновление отменено.")
    new, command = prepare(args, repo, origin, work)
    if old == new:
        print("Эта ревизия уже установлена.")
        return
    print(f"Звукопись {args.version} · {origin}\n{old} → {new}", flush=True)
    if not args.yes and input("Обновить и перезапустить? [д/N] ").strip().lower() not in {"д", "да", "y", "yes"}:
        return
    backup = state / "previous.flatpak"
    digest = save_backup(repo, old, work, backup)
    print(f"Резервная копия {backup}\nSHA-256 {digest}", flush=True)
    idle()
    require((info("commit"), info("origin")) == (old, origin), "Установка изменилась. Повторите проверку.")
    if args.bundle:
        require_standalone(repo, origin)
    try:
        run(*command)
        require((info("commit"), info("origin")) == (new, origin), "Ревизия или источник изменились.")
        idle()
        child = probe(new, args.version, managed_output=getattr(args, "managed_output", None))
    except (OSError, RuntimeError) as error:
        idle(wait_for_exit=True)
        current = info("commit")
        require(current in (old, new) and info("origin") == origin,
                f"Другая установка активна. Автоматический откат отменён. Копия {backup}")
        if current != old:
            require(checksum(backup) == digest, "Резервная копия изменилась. Откат отменён.")
            run("flatpak", "install", *FLAGS, "--bundle", "--or-update", backup)
        require((info("commit"), info("origin")) == (old, origin), "Не удалось подтвердить откат.")
        idle()
        restored = start(old, True, sp.DEVNULL)
        time.sleep(0.3)
        require(restored.poll() is None, "Предыдущая версия восстановлена. Запустите её вручную.")
        raise RuntimeError(f"{error} Восстановлена предыдущая версия.") from error
    print(f"Звукопись {args.version} открыта.")
    if getattr(args, "managed_output", None) is not None:
        return child, new


def main():
    parser = argparse.ArgumentParser(description="Обновление пользовательской установки Flatpak с откатом.")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--launch", action="store_true", help="Запустить приложение с установкой после подтверждения в окне")
    mode.add_argument("--version", help="Ожидаемая версия, например 0.5.0")
    parser.add_argument("--bundle", type=Path, help="Для установки без удалённого репозитория")
    parser.add_argument("--sha256", type=str.lower, help="SHA-256 из независимого доверенного источника")
    parser.add_argument("--yes", action="store_true", help="Подтвердить установку без запроса")
    args = parser.parse_args()
    if args.launch and (args.yes or args.bundle is not None or args.sha256 is not None):
        parser.error("Режим --launch не принимает параметры установки.")
    if args.version is not None and not re.fullmatch(r"[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}", args.version):
        parser.error("Проверьте номер версии.")
    if bool(args.bundle) != bool(args.sha256) or (args.sha256 and not re.fullmatch(HEX, args.sha256)):
        parser.error("Укажите --bundle и --sha256 вместе.")
    require(os.geteuid() != 0 and not Path("/.flatpak-info").exists(),
            "Запускайте на хосте от своего имени без sudo.")
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "zvukopis" / "flatpak"
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (state / "update.lock").open("a") as lock, tempfile.TemporaryDirectory(dir=state) as tmp:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.launch:
            launch(state, Path(tmp))
        else:
            update(args, state, Path(tmp))


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, EOFError, KeyError, configparser.Error) as err:
        sys.exit(str(err))
