# Dialog Audit v1.4.24

Scanned 85 Dart files under `lib/` on 2026-12-31.

- Bare `AlertDialog(` / `SimpleDialog(` / `showModalBottomSheet`: **0**
- Only dialog shell references (`OnlyDialogShell` / `OnlyAlertDialog` / `showOnlyModalSheet`): **0**

| File | Shell refs | Bare dialogs |
| --- | ---: | ---: |

All dialogs go through the Only dialog shell; no bare dialog remains.
