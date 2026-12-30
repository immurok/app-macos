#!/usr/bin/env python3
"""Check the companion patch against a supplied cask, then run its shell in fixtures."""
from pathlib import Path
import subprocess
import tempfile
import sys
import textwrap
HERE = Path(__file__).resolve().parent
with tempfile.TemporaryDirectory(prefix="imk-cask-review-") as tmp:
    root = Path(tmp)
    (root / "Casks").mkdir()
    cask = root / "Casks/immurok.rb"
    cask.write_text(Path(sys.argv[1]).read_text())
    result = subprocess.run(["patch", "-p1", "-i", str(HERE / "homebrew-preserve.patch")], cwd=root, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    source = cask.read_text()
    assert 'sudo:         true' in source and 'must_succeed: true' in source
    shell = textwrap.dedent(source.split('<<~SH,\n')[1].split('                SH')[0])
    assert 'touch ' not in shell and 'immurok_uninstall.pkg' not in shell
    external = root / "external.pkg"
    bundled = root / "bundled.pkg"
    installer = root / "installer"
    installer.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "'+str(root / 'called')+'"\nexit "${FAKE_INSTALLER_EXIT:-0}"\n')
    installer.chmod(0o755)
    shell = shell.replace('/Library/Application Support/immurok/immurok_preserve_uninstall.pkg',str(external)).replace('/Applications/immurok.app/Contents/Resources/immurok_preserve_uninstall.pkg',str(bundled)).replace('/usr/sbin/installer',str(installer))
    # Missing both packages must fail, even with no PAM reference.
    assert subprocess.run(['/bin/sh','-c',shell],capture_output=True).returncode != 0
    assert not (root / 'called').exists()
    for chosen in (external, bundled):
        chosen.touch()
        for code in (0, 1):
            result = subprocess.run(['/bin/sh','-c',shell],env={'FAKE_INSTALLER_EXIT':str(code)},capture_output=True)
            assert result.returncode == code
            assert str(chosen) in (root / 'called').read_text()
        chosen.unlink()
print('PASS: companion patch applies; missing package aborts; both lookup paths work; installer failure propagates')
