# Private Vault Community Build

This is an independent personal/community build configuration derived from the upstream
GPL-3.0 source. It is not an official release and is not affiliated with the upstream
project or its publisher.

## What this flavor changes

- Enables the local vault features in this build without using or fabricating App Store purchase receipts.
- Keeps the upstream encryption, vault, PIN and biometric implementation.
- Disables StoreKit purchases and Enclave Link. Enclave Link is a separate service and requires
  its own supported account/service configuration and iCloud entitlements.
- Uses the display name **Private Vault**, a separate bundle identifier
  (`com.privatevault.community`) and a generic lock icon rather than the upstream app branding.
- Uses the existing GitHub Actions workflow to create an **unsigned** IPA.

## Build on GitHub, using only an iPhone

1. Push this modified source to your own GitHub repository.
2. Open the repository's **Actions** tab.
3. Select **Build Private Vault community IPA**.
4. Tap **Run workflow** and leave the configuration at `Release`.
5. When the run completes, open its Artifacts section and download
   `PrivateVault-community-unsigned-ipa`.
6. The downloaded IPA is unsigned. It must be signed with a compatible signing method
   before iOS can install it.

## Important limitations

- This repository has not been compiled in this environment. The GitHub Actions run is the
  first real Xcode build verification.
- The build workflow deliberately removes provisioning profiles and signing entitlements.
  Local Face ID / Keychain use does not normally require a special Apple capability, but
  iCloud-based Enclave Link is disabled in this flavor.
- Change `ZE_BUNDLE_ID_community` in `apple/Config/Base.xcconfig` to a unique bundle identifier
  if `com.privatevault.community` is already used by another app on your device.
- Keep the upstream GPL-3.0 license and notices when redistributing source. The upstream name,
  logo and branding assets are not covered by that license; this flavor replaces the app icon
  and display name and should not be presented as an official upstream release.

## Security

Do not add Apple signing certificates, provisioning profiles, API tokens or passwords to the
repository. Store any future signing secrets only in GitHub Actions Secrets, never in source.
