# Android app distribution (APK download)

Until the app is on Google Play, people install the APK themselves from your
server:

| URL | What |
|---|---|
| `https://<host>/android/` | Download page: button, install / update steps, what's new, SHA-256 and signing-certificate fingerprints |
| `https://<host>/android/qth-dashboard-<version>.apk` | The APK of one version (cached forever; the page links this) |
| `https://<host>/android/qth-dashboard.apk` | Always the newest APK (a symlink, never cached): for links in chats, QR codes… |
| `https://<host>/android/latest.json` | Newest version, machine-readable (`version`, `version_code`, `file`, `bytes`, `sha256`, `min_sdk`, `cert_sha256`, `changes`) |

The web planner links the page from its ⋮ menu (**Get the Android app (APK)**).

Pieces:

* `deploy/android/index.html` — page template (static, no scripts: fits the
  site's CSP).
* `deploy/build_android.ps1` — packs an APK into `dist\deploy\android-<stamp>\`
  (APK, filled-in page, `latest.json`, `bundle.json`). `scripts\release.ps1`
  runs it after every release, so you normally never call it yourself.
  "What's new" comes from the last release commits ("Release X.Y.Z+N (summary)").
* `deploy/upload.ps1 -Android` — uploads the newest bundle in the same
  verified, one-connection way as the web bundle (`deploy/qth-remote.sh`
  checks every SHA-256, then publishes APK → page → `qth-dashboard.apk` link →
  `latest.json`, and keeps the newest `-KeepApks` APKs, default 2 — ~90 MB each).
* `deploy/nginx/qth.conf` — `location ^~ /android/` (alias `<root>/android/`).

## 1. One-time: a release signing key

Android only installs an **update** if it is signed with the same key as the
app already on the phone. Release builds are signed with the Android Studio
**debug key** until you create a real one, and that key differs on every PC.
So create the release key **before you share the APK with anyone** — switching
keys later forces every user to uninstall (back up first) and install again.
`deploy\upload.ps1 -Android` therefore refuses a debug-signed APK (override:
`-AllowDebugSigned`, e.g. to try the page yourself).

1. Create the keystore (you type the passwords; keep the file and passwords
   safe and backed up — losing them means users can never update again).
   Keep it **outside** the repository:

   ```powershell
   & "C:\Program Files\Android\Android Studio\jbr\bin\keytool.exe" -genkeypair -v -keystore "$env:USERPROFILE\qth-release.jks" -storetype JKS -keyalg RSA -keysize 4096 -validity 10000 -alias qth
   ```

2. Create `android/key.properties` (git-ignored — never commit it):

   ```properties
   storeFile=C:/Users/<you>/qth-release.jks
   storePassword=<the store password>
   keyAlias=qth
   keyPassword=<the key password>
   ```

3. Release as usual (`scripts\release.ps1 patch`). The build log no longer
   warns about the debug key, and `deploy\build_android.ps1` prints
   "signed with release key …".

Your own phone has the debug-signed app: Android will refuse the first
release-signed APK as an update. Back up your data in the app first, then
uninstall, install the new APK and restore (once).

## 2. One-time: the server

The new `location ^~ /android/` block must be in the live nginx config:
re-render the server config (`deploy/render-server-config.sh`, docs/hosting.md
§1.1) and install it as in docs/hosting.md, then
`sudo nginx -t && sudo systemctl reload nginx`. The directory
`<root>/android/` is created by the first upload.

## 3. Every release

```powershell
.\scripts\release.ps1 patch                      # APK + Android bundle
.\deploy\upload.ps1 -HostName qth@<host> -Android # publish it
```

`-Android` combines with `-Web` (`-Web -Android` uploads both in one
connection). The page and `latest.json` switch only after the APK is in place
and verified.

## 4. Later: Google Play

* Use **Play App Signing with your own key** (upload the existing release key
  as the app signing key when you create the app). Then the Play version is an
  update of the sideloaded one — users can switch without uninstalling.
* Keep `/android/` for people without Play (or replace the page's button with
  the Play link: edit `deploy/android/index.html`).
* An in-app "Check for updates" (explicit user action only — the app makes no
  network requests on its own) can read `latest.json` and compare
  `version_code` with the installed one.
