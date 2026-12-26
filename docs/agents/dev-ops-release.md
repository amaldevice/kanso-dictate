# Dev, Ops & Release Flow

Operational workflow and unwritten conventions for developing, verifying, and releasing Kanso Dictate. Build scripts (`scripts/build-app.sh`, `scripts/build-dmg.sh`), CI definitions (`.github/workflows/`), and contributor setup (`CONTRIBUTING.md`) remain the authoritative source for flags and steps.

## Dev flow

1. Branch from `main` using `feat/<topic>`, `fix/<topic>`, `docs/<topic>`, or `chore/<topic>`, and use Conventional Commits (`<type>(<scope>): <summary>` — see `CONTRIBUTING.md`).
2. Enable local hooks once (`git config core.hooksPath .githooks`) so `pre-commit` (`scripts/ci/verify-local.sh`) and `pre-push` (`swift build --build-tests` + `swift run KansoCoreTests`) gate pushes automatically.
3. Run `swift run KansoCoreTests` for logic changes. The run includes property tests (`KANSO_PROPERTY_SEED=<n>` explores other cases; a failure prints its seed). To split a run into parallel processes use `--properties [group…]`, `--suites [name…]`, and `--skip-suites --skip-properties` for the rest. For Settings UI layout changes, verify with `.build/debug/KansoDictate --screenshot-settings <out.png> [width] [height]` (`SettingsView` lives in the `KansoDictate` executable target, outside `KansoCoreTests`).
4. Open a PR targeting `main` and land it with a **merge commit** (`gh pr merge <n> --merge --delete-branch`).

**Done when:** `CI/build-and-test` is green, the PR is merged into `main`, local `main` is fast-forwarded, and the feature branch is deleted.

## Ops & CI gotchas

- **CI trigger scope (`.github/workflows/ci.yml`):** pushes to `main` and `feat/**` run CI directly; `fix/**` and `docs/**` branches trigger CI on pull request events.
- **Known runner timing flake:** `testRecordingDurationCapStopsSessionWithWarning` (`Tests/KansoCoreTests/CoordinatorPipelineTests.swift`) uses a `75ms` near-limit warning window that can elapse under shared GitHub Actions macOS VM load. Inspect `gh run view <id> --log-failed` first; rerun once (`gh run rerun <id> --failed`) when that assertion is the sole failure.
- **TCC identity & signing:** ad-hoc signing (`codesign --sign -`) changes code-signing identity per build, silently invalidating macOS Accessibility, Input Monitoring, and Microphone grants while System Settings toggles stay ON. Export `KANSO_CODESIGN_IDENTITY` (and `KANSO_CODESIGN_KEYCHAIN` if outside the login keychain) for stable local or CI builds.
- **Headless DMG layout:** `scripts/build-dmg.sh` falls back to default Finder icon layout when Automation → Finder permission is absent (expected on headless CI runners); `hdiutil verify` still validates the DMG.

## Release flow (tag-triggered)

Releases are built and published by `.github/workflows/release.yml` whenever a `vX.Y.Z` tag is pushed.

1. Start from clean, up-to-date `main` with `CI/build-and-test` green.
2. Bump `CFBundleShortVersionString` (`X.Y.Z`) and increment `CFBundleVersion` in `Sources/KansoDictate/Resources/Info.plist`; update `README.md` if defaults or platform/language support changed.
3. Commit (`chore(release): bump to vX.Y.Z`) and push `main` (ensure tag `vX.Y.Z` matches `CFBundleShortVersionString` — `release.yml` enforces version parity).
4. Create and push an annotated tag: `git tag -a vX.Y.Z -m "vX.Y.Z - <summary>" && git push origin vX.Y.Z`.
5. Watch the release workflow: `gh run watch --exit-status`.

**Done when:** `release.yml` completes green and `gh release view vX.Y.Z` shows `Kanso-Dictate-vX.Y.Z-macos-arm64.dmg` attached with its SHA-256 recorded in the release notes.
