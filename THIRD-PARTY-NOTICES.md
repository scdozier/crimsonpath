# Third-Party Notices

CrimsonPath is licensed under the **MIT License** ([`LICENSE`](LICENSE)).

CrimsonPath builds against the following external toolchain, packages, and system frameworks, each of which retains its own upstream license and copyright:

## Blood Compiler, Standard Library, and Packages (`v0.0.26`)

- **Project:** Blood (`https://github.com/anomalyco/blood`)
- **Pinned release:** `v0.0.26` (`commit 5e39bf1df33b6f948a10ad29dc8060682bf0233d`, recorded in [`package.lock`](package.lock))
- **License and notices:** [MIT](licenses/Blood/LICENSE), [third-party notices](licenses/Blood/THIRD-PARTY-NOTICES.md), and [Unicode License V3](licenses/Blood/UNICODE-LICENSE.txt), from the pinned Blood distribution. CrimsonPath compiles against Blood's standard library and locked packages without vendoring `std/` or `pkg/`.

## Aorta Patterns & Packaging Inspiration

- **Project:** [Aorta](https://github.com/aarushvan/Aorta), used under its [MIT license](licenses/Aorta-LICENSE-MIT).
- **Notes:** CrimsonPath's atomic metadata-preserving file save module (`apps/crimsonpath/safe_save.blood`, `apps/crimsonpath/csrc/cp_safesave.m`), dylib self-containment audit (`mac/audit-dylibs.sh`), DMG packaging scripts (`mac/build-dmg.sh`, `mac/setup.sh`), and documentation link checker (`docs/check-links.mjs`) were modeled on Aorta's patterns and adapted for macOS and Blood `0.0.26`.

## Apple macOS System Frameworks & SF Symbols

- **Linked dynamically at runtime from `/System/Library/Frameworks/` and `/usr/lib/`:** AppKit, Carbon, CoreFoundation, CoreGraphics, CoreServices, CoreText, CoreVideo, Foundation, ImageIO, IOSurface, Metal, NetFS, Network, QuartzCore, QuickLookThumbnailing, Security, UniformTypeIdentifiers, UserNotifications, `libSystem.B.dylib`, `libobjc.A.dylib`.
- **Icons / Typography:** Uses system-installed macOS fonts and SF Symbols rendered dynamically by AppKit / CoreText at runtime; no proprietary Apple font files or icon assets are redistributed in this repository.
