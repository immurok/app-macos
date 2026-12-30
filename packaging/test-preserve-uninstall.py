#!/usr/bin/env python3
"""No installer/sudo/device: generated scripts run against private fake roots."""
import os
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent

def run(args, **kw):
    return subprocess.run(args, capture_output=True, text=True, **kw)

def snapshot(path):
    stat = path.stat()
    return path.read_bytes(), stat.st_mode & 0o777, stat.st_uid, stat.st_gid

with tempfile.TemporaryDirectory(prefix="immurok-preserve-test-") as build:
    scripts = {}
    for mode in ("full", "preserve"):
        scripts[mode] = Path(build) / mode
        p = run(["bash", str(HERE / "render-uninstaller.sh"), mode, str(scripts[mode])])
        assert p.returncode == 0, p.stderr
        # Existing outputs must not be overwritten, including symlinks.
        assert run(["bash", str(HERE / "render-uninstaller.sh"), mode, str(scripts[mode])]).returncode != 0
    for mode in ("full", "preserve"):
        for marker_kind in ("absent", "file", "directory", "symlink"):
            with tempfile.TemporaryDirectory(prefix="immurok-fake-root-") as tmp:
                root = Path(tmp)
                for d in ("etc/pam.d", "etc/immurok/pam", "usr/local/bin", "usr/local/lib/pam", "Applications/immurok.app", "home/.immurok", "tmp"):
                    (root / d).mkdir(parents=True)
                auth = root / "etc/pam.d/authorization"
                auth.write_text("auth sufficient /usr/local/lib/pam/pam_immurok.so\nauth required pam_opendirectory.so\n")
                (root / "etc/pam.d/sudo_local").write_text("auth sufficient /usr/local/lib/pam/pam_immurok.so\n# stock\n")
                key = root / "etc/immurok/pam/501.key"
                key.write_bytes(bytes(range(32))); key.chmod(0o600)
                keyid = root / "etc/immurok/pam/501.keyid"; keyid.write_text("sample-key-id")
                data = root / "home/.immurok/automation.json"; data.write_text('{"enabled":false}'); data.chmod(0o600)
                cli = root / "usr/local/bin/imk"; cli.touch()
                module = root / "usr/local/lib/pam/pam_immurok.so"; module.touch()
                marker = root / "tmp/immurok-keep-user-data"
                target = root / "marker-target"; target.write_text("unchanged")
                if marker_kind == "file": marker.touch()
                if marker_kind == "directory": marker.mkdir()
                if marker_kind == "symlink": marker.symlink_to(target)
                second_key = root / "etc/immurok/pam/502.key"
                second_key.write_bytes(bytes(reversed(range(32))))
                second_key.chmod(0o600)
                before = {p: snapshot(p) for p in (key, keyid, data, second_key)}
                env = dict(os.environ, IMMUROK_ROOT=str(root), KEEP_USER_DATA="0" if mode == "preserve" else "1")
                if mode == "preserve":
                    # A denied write must retain all data; a subsequent retry can succeed.
                    auth.chmod(0o444)
                    p = run(["bash", str(scripts[mode])], env=env)
                    assert p.returncode != 0, "run this test as an ordinary user, not root"
                    assert cli.exists()
                    assert all(snapshot(p) == v for p, v in before.items())
                    auth.chmod(0o644)
                p = run(["bash", str(scripts[mode])], env=env)
                assert p.returncode == 0, p.stderr
                assert not cli.exists() and module.exists()
                assert "pam_immurok" not in auth.read_text()
                if mode == "preserve":
                    assert all(snapshot(p) == v for p, v in before.items())
                else:
                    assert all(not p.exists() for p in before)
                assert target.read_text() == "unchanged"
                if marker_kind != "absent": assert marker.exists()
    invalid = run(["bash", str(HERE / "render-uninstaller.sh"), "invalid", str(Path(build) / "bad")])
    assert invalid.returncode != 0 and not (Path(build) / "bad").exists()
print("PASS: both generated modes, marker collisions, override resistance, byte/mode/owner preservation, denied write and retry")
