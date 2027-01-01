# App updates

`./publish-updates.sh [TAG]` publishes a release for the update check of the
apps and for the Linux package repository. Run it **after** a release is
complete, and again after Windows files were signed and replaced.

| Address under `https://www.privycs.com/updates/` | Content |
|---|---|
| `manifest.json` | current version per platform, signed with ed25519 |
| `files/` | packages the apps install themselves (Windows, macOS) |
| `linux/apt`, `linux/rpm` | package repositories, signed with GPG |
| `linux/privycs-vpn.asc` | public key of the repositories |

**Keys.** Both private keys are in `~/.config/privycs-update-signing` on the
machine that publishes, never in this repository and not in CI. Whoever has
them can install software on every user's computer. Keep an offline copy: if
`update-ed25519.key` is lost, no installed app accepts an update any more and
every user has to download the next version by hand. The public half is in
`desktop/update_key.go`, `ios/Core/…/Crypto/UpdateManifest.swift` and
`android/…/update/UpdateManifest.kt`; the three must be identical.

**Mobile apps.** `stores.json` names the version that is live in the stores.
Without an entry the app shows no hint. Add one only when the store really
offers that version. For Apple use the version as the App Store shows it
(`MARKETING_VERSION` in `ios/project.yml`, three numbers): the app compares it
with its own, so a release that only changes the build number gives no hint.

```json
{
  "ios": { "version": "1.1.7", "url": "https://apps.apple.com/app/id…" },
  "macos-store": { "version": "1.1.7", "url": "https://apps.apple.com/app/id…" },
  "android": { "version": "1.1.7.0", "url": "https://play.google.com/store/apps/details?id=com.privycs.vpn" }
}
```

**Web server.** `nginx.conf` holds the one `location` block that is needed.
