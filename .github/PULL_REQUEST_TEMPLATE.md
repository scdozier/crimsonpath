## Summary

<!-- Describe what this change does and why. Link any related issue. -->

## Scope

<!-- List the crates/files touched and call out anything intentionally left out of scope. -->

## Verification

<!-- Paste the exact commands you ran and their results: -->

```text
blood check && blood test
./bin/app
bash mac/audit-dylibs.sh build/CrimsonPath.app
codesign --verify --deep --strict build/CrimsonPath.app
node docs/check-links.mjs
```

## Checklist

- [ ] Original code is contributed under the **MIT License** (inbound = outbound).
- [ ] Changes stay focused; no vendored `std/` or `pkg/` directories were added.
- [ ] All write tests use isolated `cp2test-` temporary directories and never touch `$HOME` or real user files.
- [ ] No polling timers were added and caches remain bounded.
- [ ] Documentation (`README.md`, `ARCHITECTURE.md`, `SECURITY.md`, `mac/*.md`) was updated if behavior changed and `node docs/check-links.mjs` passes.
- [ ] No fabricated metrics, benchmark numbers, or personal local paths were added.
