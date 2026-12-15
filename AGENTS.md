# Chicken Fork Project Rules

## Localization (Mandatory)
- Every new or modified user-facing UI string (labels, buttons, alerts, placeholders, tooltips, menu items, error messages) **must** be localized into all 5 supported languages: English (`en`), French (`fr`), Italian (`it`), Japanese (`ja`), and Ukrainian (`uk`).
- Add string entries in alphabetical order in `cotvnc/Resources/Localizable.xcstrings` (or the relevant `.xcstrings` catalog for XIB strings) and validate JSON integrity after editing:
  ```sh
  python3 -m json.tool cotvnc/Resources/Localizable.xcstrings > /dev/null
  ```

## Legacy Objective-C Headers
- Legacy headers in `cotvnc/Source/` do not use `NS_ASSUME_NONNULL_BEGIN` / `NS_ASSUME_NONNULL_END`. Do not add `nullable` or `_Nonnull` to individual methods in un-audited headers (triggers `-Wnullability-completeness` warnings).

## UI Layout Packing (Mandatory)
- Whenever UI elements are removed from any XIB, dialog, panel, or programmatic layout, always re-pack the remaining widgets and shrink container/window/minSize dimensions for the minimal horizontal and vertical layout — never leave empty vertical or horizontal dead space where removed controls used to sit.
