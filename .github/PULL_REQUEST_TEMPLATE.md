> **Branch note:** Day-to-day integration happens on **`staging`** before releases are promoted to **`main`**. Please target `staging` when opening a pull request (or the maintainer may retarget it during review).

## Summary
<!-- Briefly describe the bug fix or change and the motivation behind it. -->

## Testing
<!-- Describe how you tested this change (e.g., macOS version, VNC/RDP server tested against, unit tests). -->

## Checklist
- [ ] Builds cleanly with Xcode (`Chicken Fork` scheme)
- [ ] If user-facing UI strings were added or modified, `cotvnc/Resources/*.xcstrings` is updated for all 5 languages (`en`, `fr`, `it`, `ja`, `uk`)
