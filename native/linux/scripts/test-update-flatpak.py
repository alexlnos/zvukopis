#!/usr/bin/env python3
"""Run mock tests by default. Add --real for private, offline Flatpak/OSTree repos."""
from contextlib import redirect_stdout, redirect_stderr
import base64
import importlib.util
from io import StringIO
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("updater", Path(__file__).with_name("update-flatpak.py"))
u = importlib.util.module_from_spec(spec)
spec.loader.exec_module(u)
REAL = "--real" in sys.argv
if REAL:
    sys.argv.remove("--real")
OLD, NEW = "a" * 64, "b" * 64
META = f"""[Application]
name={u.APP}
runtime=org.freedesktop.Platform/x86_64/25.08
sdk=org.freedesktop.Sdk/x86_64/25.08
command=zvukopis

[Context]
sockets=wayland;fallback-x11;pulseaudio;
"""


def signing_fixture(test, root):
    """An ephemeral key in this test's directory, never the release key."""
    private = root / "fixture.key"
    u.run("openssl", "genpkey", "-algorithm", "ED25519", "-out", private)
    public = sp.check_output(["openssl", "pkey", "-in", private, "-pubout", "-outform", "DER"])
    assert public[:-32] == bytes.fromhex("302a300506032b6570032100")
    test.enterContext(patch.object(u, "PUBLIC_KEY", base64.b64encode(public[-32:]).decode()))
    folder = Path.home() / ".var" / "app" / u.APP / "data/zvukopis/Updates"
    folder.mkdir(parents=True)
    return folder


def sign(root, folder, bundle, **changes):
    release = dict(version="0.5.0", target="linux-x64", size=bundle.stat().st_size,
                   sha256=u.checksum(bundle), build=2)
    release.update(changes)
    body = root / "fixture.payload"
    body.write_text(json.dumps(release))
    signature = sp.check_output(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey",
                                 root / "fixture.key", "-in", body])
    enc = lambda raw: base64.b64encode(raw).decode()
    (folder / "linux-x64.json").write_text(json.dumps(dict(payload=enc(body.read_bytes()),
                                                          signature=enc(signature))))
    return f"ZVUKOPIS_INSTALL_FLATPAK {release['version']} {release['sha256']}\n".encode()


def fake_application(line, code=0):
    real_run = sp.run

    def dispatch(command, **kwargs):
        if command[:3] == ["flatpak", "run", "--user"]:
            assert "--env=ZVUKOPIS_MANAGED_FLATPAK=1" in command
            assert "--arch=x86_64" in command and "--branch=stable" in command
            assert command[-1] == u.APP and not kwargs.get("shell", False)
            kwargs["stdout"].write(line)
            kwargs["stdout"].flush()
            return sp.CompletedProcess(command, code)
        return real_run(command, **kwargs)

    return patch.object(u.sp, "run", side_effect=dispatch)


class Managed(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.dict(os.environ, HOME=str(self.root)))
        self.folder = signing_fixture(self, self.root)
        self.bundle = self.folder / "Zvukopis-0.5.0-linux-x64.flatpak"
        self.bundle.write_bytes(b"synthetic signed bundle")
        self.manifest = self.folder / "linux-x64.json"
        self.line = sign(self.root, self.folder, self.bundle)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        (self.repo / "config").write_text(f'[remote "fixture"]\nurl=\nxa.main-ref={u.REF}\n')
        self.installation = self.enterContext(patch.object(u, "installation",
                                                           return_value=(OLD, "fixture", self.repo)))
        self.enterContext(patch.object(u, "idle"))

    def launch(self, line, code=0):
        with tempfile.TemporaryDirectory(dir=self.root) as tmp, fake_application(line, code):
            u.launch(self.root, Path(tmp))

    def test_confirmed_snapshot(self):
        original = self.bundle.read_bytes()

        def update(args, state, work):
            self.assertTrue(args.yes)
            self.assertEqual(args.version, "0.5.0")
            self.assertEqual(args.expected, self.installation.return_value)
            self.bundle.write_bytes(b"source changed")
            self.assertEqual(args.bundle.parent, work)
            self.assertEqual(args.bundle.read_bytes(), original)
            self.assertEqual(u.checksum(args.bundle), args.sha256)

        with patch.object(u, "update", side_effect=update) as apply:
            self.launch(self.line)
            apply.assert_called_once()

    def test_normal_exit_and_invalid_requests(self):
        with patch.object(u, "update") as apply, patch.object(u, "verify_bundle") as verify:
            self.launch(b"")
            for line, code in [(self.line, 23), (self.line * 2, 0), (b"output\n" + self.line, 0),
                               (self.line.rstrip(), 0), (self.line + b"\x00", 0),
                               (self.line.replace(b"0.5.0", b"../candidate"), 0),
                               (self.line.replace(b"0.5.0", b"00.5.0"), 0), (b"x" * 1024, 0)]:
                with self.assertRaises(RuntimeError):
                    self.launch(line, code)
            apply.assert_not_called()
            verify.assert_not_called()

    def test_restarted_app_can_request_a_second_signed_update(self):
        expected = []

        def update(args, state, work):
            expected.append((args.version, args.expected[0]))
            child = Mock()
            child.wait.return_value = 0
            args.managed_output.write(f"ZVUKOPIS_READY {args.version}\n".encode())
            if len(expected) == 1:
                package = self.bundle.rename(self.folder / "Zvukopis-0.6.0-linux-x64.flatpak")
                args.managed_output.write(sign(self.root, self.folder, package, version="0.6.0", build=3))
            args.managed_output.flush()
            return child, NEW

        with patch.object(u, "update", side_effect=update):
            self.launch(self.line)
        self.assertEqual(expected, [("0.5.0", OLD), ("0.6.0", NEW)])

    def test_restarted_app_cannot_replay_request(self):
        def update(args, state, work):
            child = Mock()
            child.wait.return_value = 0
            args.managed_output.write(b"ZVUKOPIS_READY 0.5.0\n" + self.line)
            args.managed_output.flush()
            return child, NEW

        with patch.object(u, "update", side_effect=update) as install:
            with self.assertRaisesRegex(RuntimeError, "Версия"):
                self.launch(self.line)
            install.assert_called_once()

    def test_target_version_build_size_hash(self):
        with patch.object(u, "update") as apply:
            for change in [dict(target="windows-x64"), dict(version="0.3.1"), dict(version="0.4.0"),
                           dict(build=1), dict(build=False), dict(size=1), dict(size=u.LIMIT+1),
                           dict(size=self.bundle.stat().st_size+1), dict(sha256="a"*64),
                           dict(extra="not part of the format")]:
                line = sign(self.root, self.folder, self.bundle, **change)
                with self.subTest(change=change), self.assertRaises(RuntimeError):
                    self.launch(line)
            apply.assert_not_called()

    def test_tampered_content_and_wrong_key(self):
        with patch.object(u, "update") as apply:
            with patch.object(u, "PUBLIC_KEY", base64.b64encode(bytes(32)).decode()):
                with self.assertRaises(RuntimeError):
                    self.launch(self.line)
            original = self.manifest.read_bytes()
            for broken in (b"X"*16385, b'{"payload":0}', b'{"payload":1,"payload":2,"signature":""}',
                           original.replace(b'"signature": "', b'"signature": "!')):
                self.manifest.write_bytes(broken)
                with self.assertRaises(RuntimeError):
                    self.launch(self.line)
            self.manifest.write_bytes(original)
            self.bundle.write_bytes(b"X" * self.bundle.stat().st_size)
            with self.assertRaises(RuntimeError):
                self.launch(self.line)
            apply.assert_not_called()

    def test_linked_files_and_ancestor(self):
        with patch.object(u, "update") as apply:
            for path in (self.bundle, self.manifest, self.folder, self.folder.parent.parent):
                moved = path.rename(self.root / "other")
                path.symlink_to(moved)
                with self.subTest(path=path), self.assertRaises((OSError, RuntimeError)):
                    self.launch(self.line)
                path.unlink()
                moved.rename(path)
            apply.assert_not_called()

    def test_origin_changed_or_not_standalone(self):
        self.installation.side_effect = [(OLD, "fixture", self.repo), (OLD, "different", self.repo)]
        with patch.object(u, "prepare") as prepare:
            with self.assertRaisesRegex(RuntimeError, "Установка изменилась"):
                self.launch(self.line)
            prepare.assert_not_called()
        self.installation.side_effect = None
        (self.repo / "config").write_text('[remote "fixture"]\nurl=https://example.invalid\n')
        with patch.object(u, "update") as apply, self.assertRaisesRegex(RuntimeError, "источник"):
            self.launch(self.line)
        apply.assert_not_called()


class Tests(unittest.TestCase):
    def test_flatpak_ps_lags_behind_child_exit(self):
        with patch.object(u, "run", side_effect=[u.APP, u.APP, "org.example.app"]), \
                patch.object(u.time, "sleep") as sleep:
            u.idle(wait_for_exit=True)
            self.assertEqual(sleep.call_count, 2)

    def test_running_instance_blocks_rollback_after_grace_period(self):
        with patch.object(u, "run", return_value=u.APP), \
                patch.object(u.time, "monotonic", side_effect=[100, 101, 105]), \
                patch.object(u.time, "sleep") as sleep:
            with self.assertRaisesRegex(RuntimeError, "Завершите запись"):
                u.idle(wait_for_exit=True)
            sleep.assert_called_once_with(.1)

    def test_busy(self):
        with patch.object(u, "run", return_value="org.example.app\n" + u.APP):
            with self.assertRaisesRegex(RuntimeError, "Завершите запись"):
                u.idle()

    def test_inactive_origin(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "config").write_text('[remote "source"]\nurl=https://example.invalid\ngpg-verify=false\n')
            with patch.object(u, "run", side_effect=AssertionError("must not pull")):
                with self.assertRaisesRegex(RuntimeError, "подписанного"):
                    u.prepare(SimpleNamespace(bundle=None), root, "source", root)

    def test_permissions(self):
        self.assertNotEqual(u.permissions(META), u.permissions(META + "filesystems=host;\n"))
        self.assertNotEqual(u.permissions(META), u.permissions(META.replace("25.08", "26.08")))

    def test_launch_parameters(self):
        with patch.object(u.sp, "Popen") as popen:
            for restore, id_, flag in [(False, NEW, "UPDATE_PROBE"), (True, OLD, "ROLLBACK")]:
                u.start(id_, restore, sp.DEVNULL)
                cmd = popen.call_args.args[0]
                self.assertEqual(cmd[:3], ["flatpak", "run", "--user"])
                self.assertIn(f"--commit={id_}", cmd)
                self.assertIn(f"--env=ZVUKOPIS_{flag}=1", cmd)
                self.assertEqual(cmd[-1], u.APP)
                self.assertNotIn("--env=ZVUKOPIS_MANAGED_FLATPAK=1", cmd)
            u.start(NEW, False, sp.DEVNULL, managed=True)
            self.assertIn("--env=ZVUKOPIS_MANAGED_FLATPAK=1", popen.call_args.args[0])

    def test_wrong_version_waits_for_normal_exit(self):
        def launch(*args):
            self.child = sp.Popen([sys.executable, "-c",
                                   "import time; print('ZVUKOPIS_READY 0.3.0', flush=True); time.sleep(.4)"],
                                  stdout=args[-1])
            return self.child
        with patch.object(u, "start", side_effect=launch), redirect_stderr(StringIO()):
            with self.assertRaisesRegex(RuntimeError, "не подтвердила"):
                u.probe(NEW, "0.5.0")
        self.assertEqual(self.child.returncode, 0)

    def test_decline(self):
        fields = {"commit": OLD, "origin": "test", "location": f"/tmp/example/{u.REF}/{OLD}"}
        with patch.object(u, "idle"), patch.object(u, "info", side_effect=fields.get), \
             patch.object(u, "prepare", return_value=(NEW, ())), patch("builtins.input", return_value="n"), \
             patch.object(u, "save_backup", side_effect=AssertionError("decline must do nothing")), \
             redirect_stdout(StringIO()):
            u.update(SimpleNamespace(yes=False, version="0.5.0"), None, None)


@unittest.skipUnless(REAL, "use --real for offline Flatpak testing")
class Integration(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="zv-flatpak-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        isolated = {k: str(self.root / k) for k in ("HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME",
                    "XDG_CACHE_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR", "FLATPAK_USER_DIR",
                    "FLATPAK_SYSTEM_DIR", "GNUPGHOME")}
        for folder in isolated.values():
            Path(folder).mkdir(mode=0o700)
        environment = patch.dict(os.environ, isolated)
        environment.start()
        self.addCleanup(environment.stop)
        for key in ("DBUS_SESSION_BUS_ADDRESS", "DISPLAY", "WAYLAND_DISPLAY", "GPG_AGENT_INFO"):
            os.environ.pop(key, None)
        u.run("ostree", "init", "--mode=bare-user-only", f"--repo={os.environ['FLATPAK_SYSTEM_DIR']}/repo")
        self.build = self.root / "build"
        (self.build / "files/bin").mkdir(parents=True)
        (self.build / "export").mkdir()
        (self.build / "metadata").write_text(META)
        self.repo = self.root / "dist"
        self.flags = []
        self.args = SimpleNamespace(version="0.5.0", bundle=None, sha256=None, yes=True)

    def release(self, version):
        app = self.build / "files/bin/zvukopis"
        app.write_text(f"#!/bin/sh\necho ZVUKOPIS_READY {version}\n")
        app.chmod(0o755)
        u.run("flatpak", "build-export", "--arch=x86_64", *self.flags, self.repo, self.build, "stable")
        return u.run("ostree", "rev-parse", f"--repo={self.repo}", u.REF)

    def bundle(self, version, *options):
        file = self.root / f"{version}.flatpak"
        u.run("flatpak", "build-bundle", "--arch=x86_64", *options, self.repo, file, u.APP, "stable")
        return file

    def apply(self, success, request=None):
        calls, children = [], []

        def launch(commit, restore, output, managed=False):
            self.assertEqual(managed, request is not None and not restore)
            calls.append((commit, restore))
            self.assertEqual(u.info("commit"), commit)
            script = "import time; print('ZVUKOPIS_READY 0.5.0', flush=True); time.sleep(.75)"
            if not success and not restore:
                script = "raise SystemExit(23)"
            children.append(sp.Popen([sys.executable, "-c", script], stdout=output))
            return children[-1]

        with tempfile.TemporaryDirectory(dir=self.root) as tmp, \
             patch.object(u, "start", side_effect=launch), redirect_stdout(StringIO()):
            def apply_update():
                if request is None:
                    u.update(self.args, self.root, Path(tmp))
                else:
                    with fake_application(request):
                        u.launch(self.root, Path(tmp))
            try:
                if success:
                    apply_update()
                    self.assertEqual(calls, [(self.new, False)])
                else:
                    with self.assertRaisesRegex(RuntimeError, "Восстановлена предыдущая версия"):
                        apply_update()
                    self.assertEqual(calls, [(self.new, False), (self.old, True)])
                self.assertEqual(u.info("commit"), self.new if success else self.old)
                self.assertEqual(u.info("origin"), self.origin)
            finally:
                for child in children:
                    child.wait(timeout=10)

    def test_managed_rollback_and_update(self):
        self.old = self.release("0.4.0")
        u.run("flatpak", "install", *u.FLAGS, "--bundle", self.bundle("0.4.0"))
        self.origin = u.info("origin")
        self.new = self.release("0.5.0")
        folder = signing_fixture(self, self.root)
        bundle = self.bundle("0.5.0").rename(folder / "Zvukopis-0.5.0-linux-x64.flatpak")
        request = sign(self.root, folder, bundle)
        self.apply(False, request)
        self.apply(True, request)

    def test_standalone(self):
        self.old = self.release("0.4.0")
        u.run("flatpak", "install", *u.FLAGS, "--bundle", self.bundle("0.4.0"))
        self.origin = u.info("origin")
        self.new = self.release("0.5.0")
        config = Path(os.environ["FLATPAK_USER_DIR"]) / "repo/config"
        original = config.read_bytes()
        self.args.bundle = self.bundle("0.5.0", f"--repo-url={self.repo.as_uri()}")
        self.args.sha256 = "0" * 64
        with self.assertRaisesRegex(RuntimeError, "контрольная сумма"):
            u.update(self.args, self.root, self.root)
        self.assertEqual(u.info("commit"), self.old)
        self.args.sha256 = u.checksum(self.args.bundle)
        self.apply(False)
        self.assertEqual(config.read_bytes(), original)
        self.apply(True)
        self.assertEqual(config.read_bytes(), original)

    def test_signed_remote(self):
        # GnuPG can use the desktop agent even under a temporary HOME.
        # Require a per-homedir socket before creating the throwaway key.
        socket = Path(u.run("gpgconf", "--list-dirs", "agent-socket"))
        self.assertTrue(self.root in socket.parents or socket.parent.name.startswith("d."),
                        "A separate test signing agent is required.")
        u.run("gpg", "--batch", "--pinentry-mode", "loopback", "--passphrase", "", "--quick-generate-key",
              "Flatpak fixture <qa@example.invalid>", "ed25519", "sign", "1d")
        self.addCleanup(u.run, "gpgconf", "--kill", "gpg-agent")
        keys = u.run("gpg", "--batch", "--with-colons", "--list-secret-keys").splitlines()
        key = next(line.split(":")[9] for line in keys if line.startswith("fpr:"))
        public = self.root / "public.asc"
        public.write_text(u.run("gpg", "--batch", "--armor", "--export", key) + "\n")
        self.flags = ["--gpg-sign", key, "--gpg-homedir", os.environ["GNUPGHOME"]]
        self.old = self.release("0.4.0")
        self.origin = "fixture"
        u.run("flatpak", "remote-add", "--user", f"--gpg-import={public}", self.origin, self.repo.as_uri())
        u.run("flatpak", "install", *u.FLAGS, self.origin, u.REF)
        self.new = self.release("0.5.0")
        self.apply(False)
        self.apply(True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
