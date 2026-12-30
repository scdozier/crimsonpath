# Signing and Notarizing CrimsonPath on macOS

[`mac/build-dmg.sh`](build-dmg.sh) supports both local ad-hoc preview builds and Developer ID
signed, notarized, stapled public releases.
[`.github/workflows/release-macos.yml`](../.github/workflows/release-macos.yml) runs either mode
manually via `workflow_dispatch` on a GitHub-hosted Apple silicon runner (`macos-15`) and uploads
only the verified DMG, `SHA256SUMS.txt`, and `build-info.txt` as a workflow artifact.

## Current status

Source builds and preview DMGs are **ad-hoc signed** (`codesign --sign -`), **not notarized**, and
explicitly labeled `-unsigned`. Gatekeeper will warn on first launch for downloaded unsigned builds
until a maintainer configures the Developer ID secrets below and runs a signed release. See
[`../SECURITY.md`](../SECURITY.md) for checksum verification commands.

## Trust model

- **Manual dispatch only.** `.github/workflows/release-macos.yml` triggers only on
  `workflow_dispatch` from `refs/heads/main`.
- **Validated tag input.** `tag` must match `vX.Y.Z` (optional pre-release suffix) and be an
  ancestor of `origin/main`.
- **Pinned toolchain & actions.** GitHub Actions are pinned to full commit SHAs; Blood `0.0.26` is
  downloaded from its fixed release URL and verified against its exact SHA-256
  (`d057a989731a975d68da322a5cee546b72dff5a0553ae9a7df0bf3cdbe2bf028`).
- **Least privilege.** `permissions: contents: read`. The workflow never mutates tags, releases, or
  the repository.
- **Ephemeral keychain.** When `sign=true`, the job creates a random-password temporary keychain
  under `$RUNNER_TEMP`, imports the `.p12` and `.p8` credentials for the build step only, and
  deletes the keychain and temporary files in an `if: always()` cleanup step.

## Publishing updates

The workflow remains artifact-only. To make a build visible to **Check for Updates…**, attach the verified `CrimsonPath-<version>-macos-arm64.dmg` and its `SHA256SUMS.txt` to the public GitHub Release on the exact stable tag `v<version>`. Drafts, prereleases, and `-unsigned.dmg` assets are not install candidates. Automatic checks are opt-in.

The helper in `Contents/Helpers/CrimsonPathUpdater` is signed by the nested Mach-O loop before the outer app is signed. Keep the same Developer ID Team ID and bundle identifier across releases: the updater uses the currently installed app as its trust anchor. Users of ad-hoc/source builds (or builds from a different signing team) must install a signed release from the publishing team manually once to bootstrap in-app installs. The installed app's parent directory must be writable by the user.

## Required secrets (`macos-release` GitHub Environment)

Create a GitHub Environment named **`macos-release`** restricted to `main` (optionally with
required reviewers) and configure these six Environment secrets:

| Secret | Description |
| --- | --- |
| `MACOS_SIGNING_IDENTITY` | Exact identity string, e.g. `Developer ID Application: Example Name (TEAMID1234)`. |
| `MACOS_SIGNING_P12_BASE64` | Single-line Base64 of the exported `.p12` containing the Developer ID Application certificate, private key, and Apple WWDR intermediates. |
| `MACOS_SIGNING_P12_PASSWORD` | Password protecting the `.p12` archive. |
| `MACOS_NOTARY_KEY_ID` | App Store Connect API key ID (`XXXXXXXXXX`). |
| `MACOS_NOTARY_ISSUER_ID` | App Store Connect Issuer ID (UUID). |
| `MACOS_NOTARY_KEY_P8_BASE64` | Single-line Base64 of `AuthKey_XXXXXXXXXX.p8`. |

Never commit `.p12`, `.p8`, `.pem`, passwords, or Base64 encodings to the repository (`.gitignore`
blocks them as a guardrail).

## Verifying a signed release DMG

```bash
shasum -a 256 -c SHA256SUMS.txt
codesign --verify --verbose=2 CrimsonPath-<version>-macos-arm64.dmg
xcrun stapler validate CrimsonPath-<version>-macos-arm64.dmg
spctl -a -t open --context context:primary-signature -vv CrimsonPath-<version>-macos-arm64.dmg
```

Mount the DMG read-only and verify the enclosed app as well:

```bash
codesign --verify --deep --strict --verbose=2 /Volumes/CrimsonPath\ <version>/CrimsonPath.app
xcrun stapler validate /Volumes/CrimsonPath\ <version>/CrimsonPath.app
spctl -a -t exec -vv /Volumes/CrimsonPath\ <version>/CrimsonPath.app
bash mac/audit-dylibs.sh /Volumes/CrimsonPath\ <version>/CrimsonPath.app
```
