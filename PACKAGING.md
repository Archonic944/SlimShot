# Code Signing, Notarization & `.pkg` Release Guide

To distribute `SlimShot-1.0.0.pkg` publicly outside the Mac App Store so any macOS user can double-click and install it with **zero Gatekeeper warnings**, Apple requires three things:

1. **`Developer ID Application` certificate** — signs `SlimShot.app` and every bundled `.dylib` inside `Contents/Frameworks/` with Hardened Runtime (`--options runtime --timestamp`).
2. **`Developer ID Installer` certificate** — signs the `.pkg` installer itself via `productbuild --sign`.
3. **Apple Notarization + Stapling** — submits the signed `.pkg` to Apple’s automated notary service (`xcrun notarytool`) and staples the offline ticket (`xcrun stapler`).

---

## 1. Check What You Already Have

Run this in Terminal:

```sh
security find-identity -v -p basic
```

You need **both** of these in your login Keychain:
- `"Developer ID Application: Your Name (TEAM_ID)"`
- `"Developer ID Installer: Your Name (TEAM_ID)"`

> If you already see `Developer ID Application` but **not** `Developer ID Installer`, follow Step 2 below to add `Developer ID Installer`.

---

## 2. Create Your `Developer ID Installer` Certificate on Apple’s Website

1. **Generate a Certificate Signing Request (CSR) on your Mac:**
   - Open **Keychain Access** (`⌘Space` → type `Keychain Access`).
   - In the top menu bar, choose **Keychain Access → Certificate Assistant → Request a Certificate From a Certificate Authority…**
   - Enter your Apple Developer email address and Common Name, select **Saved to disk**, and save `CertificateSigningRequest.certSigningRequest`.

2. **Issue the certificate on the Apple Developer Portal:**
   - Sign in at **https://developer.apple.com/account/resources/certificates/list** (must be the **Account Holder**).
   - Click the **`+`** button next to **Certificates**.
   - Under **Software**, select **Developer ID Installer** *(note: if you also ever need the app cert on a new Mac, that one is **Developer ID Application** right above it)*.
   - Click **Continue**, choose **G2 Sub-CA (Xcode 11.4.1 or later)** if asked, and upload your `CertificateSigningRequest.certSigningRequest` file.
   - Click **Download** to get `developerID_installer.cer`.

3. **Install it into Keychain:**
   - Double-click `developerID_installer.cer` to add it to your **login** keychain.
   - Re-run `security find-identity -v -p basic` to confirm both `Developer ID Application` and `Developer ID Installer` appear as valid identities.

---

## 3. Set Up One-Time Notarization Credentials (`notarytool`)

Apple’s `notarytool` needs an **App-Specific Password** (not your regular Apple ID password):

1. Sign in at **https://account.apple.com** → **Sign-In and Security** → **App-Specific Passwords**.
2. Click **`+`**, name it `SlimShot Notary`, and copy the generated `xxxx-xxxx-xxxx-xxxx` password.
3. Find your 10-character **Team ID** (shown in parentheses on your `Developer ID Application` certificate, or at https://developer.apple.com/account under **Membership Details**).
4. Save the credential permanently into your macOS Keychain under the profile name `slimshot-notary`:

```sh
xcrun notarytool store-credentials "slimshot-notary" --apple-id "YOUR_APPLE_ID_EMAIL" --team-id "YOUR_TEAM_ID" --password "xxxx-xxxx-xxxx-xxxx"
```

---

## 4. Build, Sign, Notarize & Staple the Release `.pkg`

Once both certificates and the `slimshot-notary` keychain profile are in place, build the entire public release in a single command:

```sh
make release
```

*(The first time `codesign` or `productbuild` accesses your `Developer ID` private key, macOS will show a Keychain prompt—enter your Mac login password and click **Always Allow**.)*

### What `make release` does automatically:
1. Generates `assets/AppIcon.icns`.
2. Compiles `SlimShot` (`-O` / `-O3`) and bundles all required `FFmpeg` + `x264` `.dylib`s into `SlimShot.app/Contents/Frameworks/`, rewriting every load path via `install_name_tool` so the app has **zero Homebrew dependencies** on user machines.
3. Signs **every bundled `.dylib` inside-out**, then signs `SlimShot.app` with `Developer ID Application`, `--options runtime`, `--timestamp`, and `packaging/entitlements.plist`.
4. Builds `dist/SlimShot-1.0.0.pkg` (installing `/Applications/SlimShot.app`, `/usr/local/bin/slimshot`, and bootstrapping the user’s `LaunchAgent` via `postinstall`) and signs the `.pkg` with `Developer ID Installer` + `--timestamp`.
5. Uploads `dist/SlimShot-1.0.0.pkg` to Apple via `xcrun notarytool submit --wait` (typically finishes in 30–90 seconds).
6. Staples Apple’s offline notarization ticket onto `dist/SlimShot-1.0.0.pkg` (`xcrun stapler staple`) and verifies Gatekeeper approval (`spctl -a -vvv -t install`).

Your finished `dist/SlimShot-1.0.0.pkg` is then ready to upload directly to **GitHub Releases** or your website!

---

## Troubleshooting Notarization

If Apple’s notary service ever reports `Invalid`, inspect the exact JSON reason from Apple with:

```sh
xcrun notarytool log <SUBMISSION_ID> --keychain-profile "slimshot-notary"
```
