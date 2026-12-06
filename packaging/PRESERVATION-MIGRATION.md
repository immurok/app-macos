# Draft preservation package and migration acceptance

This implements the explicit-package alternative discussed on app PR #21 and
tap PR #1. The maintainer can adopt these changes in those PRs; this branch is
not a claim of a tested signed release. Do not merge the marker protocol too.

`render-uninstaller.sh` creates full and preserve modes from the same source.
The mode is a literal in each generated signed postinstall script. Environment
variables and `/tmp` markers cannot choose it. The default/in-app uninstall
remains full removal. The new `immurok_preserve_uninstall.pkg` preserves user
configuration, preferences and PAM key files, and skips legacy Keychain cleanup.
It is signed and bundled before app signing, and copied outside the app like
the existing full-removal package. The final installer uses the existing
notarization workflow. Verify the nested package signatures/notarization on real
supported Macs before shipping; no signing credentials were used during review.

`homebrew-preserve.patch` is a companion against the current tap cask. It uses
only the preservation package; a missing package aborts even when PAM references
are absent. Installer failure remains fatal (`must_succeed: true`). It deliberately
does not bump the cask version or checksum: those must reference the actual
vendor-signed release that includes the new package. Existing tap PR #1 must be
revised or superseded; this patch contains no marker creation.

## Existing users: release gate

An installed legacy cask can invoke its old full-removal package before a new
package is installed. A new release/cask alone does not establish a safe first
upgrade. Do not tell existing users to run brew upgrade/reinstall until this
transition has been validated.

Maintainer must test and publish a migration route on disposable supported Macs:
1. Record current app/cask/package versions, PAM ordering, key ID and provisioning
   status, user settings, and Keychain agreement without logging secret values.
2. Evaluate a direct signed package upgrade (without the legacy brew uninstall)
   as a bootstrap, then reconcile the installed cask metadata through a supported
   Homebrew procedure. Do not copy the preserve package over the full uninstaller:
   in-app full removal must retain its own signed behavior.
3. Confirm the next brew upgrade actually uses the new preservation stanza;
   verify exact key and data preservation, permissions and usable Keychain copy.
4. Exercise installer refusal, partial failure and retry at both transition stages;
   normal macOS authentication must remain usable and PAM references must not dangle.
5. Verify ordinary brew uninstall preserves data, explicit in-app full removal
   clears its intended data/Keychain entries, and no shared marker changes either.
6. Publish only the tested sequence with the release. If bootstrap/cask reconciliation
   cannot be made reliable, explicitly stop the upgrade and provide vendor-assisted
   migration. Never silently choose destructive uninstall.

The above is a validation plan, not user-ready migration commands. It needs a
vendor release and installed legacy cask testing that has not been performed here.
PAM ordering is still removed/re-added by this approach; preservation of customized
PAM order is outside this patch and must be disclosed or handled before release.

Full cleanup of the root-owned key via `sudo imk pam-key remove` must happen
while the CLI is still installed. Brew zap alone cannot clear that root-owned
key or the app's user Keychain entries. Do not prescribe imk after removing it.

## Validation performed

- Existing postinstall, repair and full-uninstall fixture tests.
- Generated modes: real 32-byte key, key ID and user-data byte/mode/owner equality;
  marker file/directory/symlink independence; environment override resistance;
  denied PAM write and retry; full-mode removal and retained module safety.
- Companion cask patch application, missing-package abort, both lookup paths and
  installer failure propagation using a private fake installer.
- Shell and Ruby syntax checks. CI runs the packaging fixtures.

Fake-root tests skip actual defaults/security/pkgutil/TCC operations. Real preference
and Keychain preservation, app lifecycle, signatures, architectures, and old/new
cask migration remain required native acceptance; they are not proven by these tests.
