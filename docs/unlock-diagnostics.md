# Screen unlock diagnostics for issue #13

> These instructions apply to the `diag/macos-unlock-13-alpha3` branch. Check out that branch before running the build commands. The standard build on `main` does not include the wizard.

Version 1.6.19-alpha.3 helps investigate Mac lock screen failures with and without Platform SSO. The wizard pauses regular fingerprint unlock while you test. Each password attempt requires your approval. You can skip all password attempts and still share a useful report.

## Run the tests

1. Confirm your organization allows this build and that you can unlock your Mac manually. Quit any other instance of immurok. Open **Settings → About → Diagnostic Logs → Unlock diagnostics…**.
2. Choose **Check access and start**. If the check fails, export the report. Keep your existing permissions and company policies in place.
3. For each round, follow the on-screen instructions and press **Control–Command–Q** to lock your Mac. Keep the display awake. Avoid Touch ID, Apple Watch and remote control. In the **manual** round, wait five seconds and unlock by typing your password without touching the reader.
4. In **baseline**, choose **Observe focus only** or **Skip to markers** if your account could be locked out. If you approve one password attempt, start with an empty password field, touch the reader once and wait ten seconds. If the screen stays locked, clear the field and unlock manually. Select **Yes, fingerprint only** only if nothing else unlocked your Mac.
5. In each marker round, start with an empty field, touch once and wait five seconds. Look for a single dot. Clear the field, unlock manually and report what you saw. These rounds send a test character without Return and never load your saved password.
6. The optional **verify** rounds follow the same steps as **baseline**. Approve each attempt separately. Stop if an earlier attempt may have counted toward an account lockout or if anything unexpected happens. The wizard never retries automatically.
7. Select **Export JSON…** before closing or restarting the wizard. Review the report before sharing it on [issue #13](https://github.com/immurok/app-macos/issues/13). Partial reports are useful. Please mention your SSO provider, whether the lid was closed and whether you used an external display. Leave out company names, account names and full application logs.

## Read the report

Schema version 3 records access checks on the desktop and again after locking. The `ax` field records Accessibility trust and `post` records the event posting preflight. A failed check stops testing and records the stage and reason. It cannot identify a specific enterprise policy.

| Round | What the wizard does |
| --- | --- |
| manual | Records focus changes during manual unlock. |
| focus | Tries to activate the lock window without typing, then proceeds to markers. |
| baseline | Uses the regular display wake, lock window, activation, Apple Watch, modifier and keyboard handling. Requires a trusted system process, a visible window and secure focus. Allows about three seconds after the fingerprint match. Observes the two-second retry point without resubmitting or counting a failure toward automatic suspension. |
| A | Attempts activation, then sends one Unicode marker. |
| B | Preserves the foreground app and sends the same marker. |
| C | Preserves the foreground app and waits at least 300 ms before sending the marker. |
| D | Uses the same delay as C with a layout-dependent virtual key. A visible dot ends the test. This method never sends a password. |
| E | Attempts activation and waits at least 500 ms before sending the marker. |
| directed | Repeats the successful marker with the same target type, focus strategy, delay and character, changing only delivery to the target PID. Stops unless the user confirms a dot. |
| verify | Requires a confirmed dot on both routes. Tests the candidate with PID delivery, standard Return and secure field checks. Stops after three user-confirmed successes or the first unsuccessful attempt. |

Times are relative to the first observation of a locked session. `matchMs` marks the first accepted fingerprint callback, `dispatchMs` marks completion of the posting calls and `unlockMs` marks an unlock notification or session transition. A posting call cannot confirm delivery. An unlock event cannot identify what unlocked the Mac. `extraMatches` counts additional callbacks, which may differ from physical touches.

The wizard samples changes at roughly 100 ms intervals. Accessibility calls and main-thread scheduling can affect timing. A blocked round did not complete. An inaccessible field may still exist. The baseline includes additional safety checks and sampling. A single successful verification cannot isolate the effects of character input, modifiers and Return.

## Privacy

Reports label known system processes by category and other apps as `other`. Modifier state is sampled only at the fingerprint callback. Reports exclude passwords, typed text, account names, process IDs, screenshots and window titles. They stay on the Mac until you choose to share them. Regular application logs are separate.

## Build and regression checks

Run these commands on a Mac with Xcode installed.

```sh
swift test --build-system native -Xswiftc -DUNLOCK_DIAGNOSTICS --filter UnlockPlanTests
swift build --build-system native -c release --product immurokApp
```

Check that the regular build has no wizard. In the signing environment, run `VERSION=1.6.19-alpha.3 packaging/build-pkg.sh` to build the diagnostic package. The packaging script enables `UNLOCK_DIAGNOSTICS` only for this version. The package includes the app, CLI and PAM module. The wizard itself leaves PAM, firmware, enterprise policies and system authentication rules unchanged.

On a Mac, test access loss before and after locking, PAM priority, repeated touches, immediate relocking, delayed callbacks after stopping, Apple Watch and a Mac without SSO. Verify that no extra password attempts occur.
