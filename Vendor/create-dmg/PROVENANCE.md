# create-dmg (vendored)

The release job packages the DMG with this copy, never a Homebrew install (#5569): the signing machine runs only bytes that are in this repository.

- Upstream: https://github.com/create-dmg/create-dmg
- Version: v1.3.0, tag commit `a2b71d0fda6d0df2a86dc7f67082d4d73e84c59f`
- Source: `https://github.com/create-dmg/create-dmg/archive/refs/tags/v1.3.0.tar.gz`, SHA-256 `c50d2bc97c3d6292642bac55f530d247eaf4bf65ee605f26b4caf339383e381c` (downloaded 2026-12-21)
- License: MIT (`LICENSE`). It is a build tool; none of it ships inside the app.
- Files kept, byte-identical to the tarball: `create-dmg`, `.this-is-the-create-dmg-repo`, `LICENSE`, `support/template.applescript`, `support/eula-resources-template.xml`. The marker file makes `create-dmg` read `support/` from beside itself.

To bump: download the new tag's tarball, record its commit and SHA-256 here, replace the five files with the tarball's copies, read the diff of `create-dmg` and `support/`, then prove it with a `mode=build-only` release dispatch and a look at the mounted DMG window.
