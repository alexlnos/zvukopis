#!/usr/bin/env python3
"""Verify local update manifests and archives with the public key only.

The Windows QA installer is deliberately outside this release folder.
"""
import argparse
import base64
import hashlib
import json
import plistlib
import re
import subprocess
import tempfile
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate(directory):
    project = Path(__file__).resolve().parents[2]
    pinned = plistlib.loads((project / 'Resources/Info.plist').read_bytes())
    version = pinned['CFBundleShortVersionString']
    require(re.fullmatch(r'\d+\.\d+\.\d+', version), 'Invalid release version')
    public_key = base64.b64decode(pinned['ZvukopisUpdatePublicKey'], validate=True)
    require(len(public_key) == 32, 'Invalid public key')
    checks = [('update', 'arm64', 'zip'), ('linux-deb-x64', 'linux-deb-x64', 'deb'),
              ('linux-appimage-x64', 'linux-appimage-x64', 'AppImage'),
              ('linux-x64', 'linux-x64', 'flatpak')]
    with tempfile.TemporaryDirectory(prefix='zv-verify-') as tmp:
        root = Path(tmp)
        (root / 'key.der').write_bytes(bytes.fromhex('302a300506032b6570032100') + public_key)
        for name, target, extension in checks:
            doc = directory / f'Zvukopis-{name}.json'
            require(doc.is_file() and not doc.is_symlink() and doc.stat().st_size <= 16384,
                    f'Missing or invalid {doc.name}')
            envelope = json.loads(doc.read_bytes())
            body = base64.b64decode(envelope['payload'], validate=True)
            sig = base64.b64decode(envelope['signature'], validate=True)
            (root / 'payload').write_bytes(body)
            (root / 'sig').write_bytes(sig)
            result = subprocess.run(
                ['openssl', 'pkeyutl', '-verify', '-pubin', '-rawin', '-keyform', 'DER',
                 '-inkey', 'key.der', '-in', 'payload', '-sigfile', 'sig'],
                cwd=root, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, timeout=10)
            require(result.returncode == 0, f'Invalid signature for {name}')
            payload = json.loads(body)
            require(payload['version'] == version and type(payload['build']) is int and
                    payload['build'] > 0, f'Invalid release metadata for {name}')
            if target == 'arm64':
                require(payload['build'] == int(pinned['CFBundleVersion']) and
                        payload['minimumSystem'] == pinned['LSMinimumSystemVersion'], 'Wrong Mac version')
            else:
                require(payload['target'] == target, 'Unexpected platform')
            archive = directory / f'Zvukopis-{version}-{target}.{extension}'
            require(archive.is_file() and not archive.is_symlink() and
                    0 < archive.stat().st_size == payload['size'], f'Invalid {archive.name}')
            with archive.open('rb') as handle:
                digest = hashlib.file_digest(handle, 'sha256').hexdigest()
            require(digest == payload['sha256'], f'Checksum mismatch for {name}')
            print(f'OK {archive.name} build {payload["build"]} signature, size, SHA-256 {digest}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    validate(parser.parse_args().directory.resolve(strict=True))
