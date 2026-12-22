# Private Vault Community Build

An independent community build derived from the upstream iOS encrypted-vault project.

This fork is not an official release and is not affiliated with the upstream publisher.

## Features in this build

- Local encrypted photo, video and document vault.
- PIN and Face ID unlock using the upstream implementation.
- Local albums, folders, recovery and encrypted backup/export features included by the community build.
- No App Store purchase flow for the local features.
- Enclave Link is disabled because it is a separate service requiring its own service configuration and iCloud entitlements.

The encryption core and vault implementation are retained from the upstream source. The community build changes entitlement gating and app identity only; it does not replace the cryptographic implementation.

## Build

See [COMMUNITY_BUILD.md](COMMUNITY_BUILD.md) for iPhone-only GitHub Actions instructions. The workflow creates an unsigned IPA; it must be signed before iOS can install it.

## License and attribution

The upstream source is distributed under GNU GPL version 3. See [LICENSE](LICENSE). Keep the GPL license and required notices when modifying or redistributing this code.

The upstream project name, app icon and branding assets are not covered by the GPL grant. This fork replaces the app display name and icon and must not be presented as an official upstream build.
