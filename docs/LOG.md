# Engineering log

## 2026-12-20 — Project source folders

- Restored the solid `--card` surface in `styles.css` (upstream #20). Updated `lib/project-editor.luau`, `lib/picker.luau`, `blocks/panel.luau` and `window.luau` for Windows directory selection, path copying and focused paste. Source paths resolve through the existing `folders` request. Updated `CHANGELOG.md`, `AGENTS.md` and the documentation map.
- `scripts/check-luau.py` passed for 13 runtime files with Luau 0.751. Installed and reloaded the plugin in Tern 0.9.60. Verified Create/Edit dialog contrast in dark mode with glass, Windows directory selection and cancellation, duplicates, copy, real Windows Ctrl+V of a quoted Unicode path containing spaces and `&`, Ctrl+C, manual path entry, invalid paths and recovery. Cancelled the drafts without saving; all 18 pre-existing panes remained after closing the test window.

## 2026-12-20 — Pre-push review

- Fixed stale duplicate-folder errors after manual addition or removal and forwarded platform paste shortcuts during initial loading in `blocks/panel.luau` and `lib/project-editor.luau`.
- All 13 runtime files compiled. Temporary Luau checks passed for Windows, macOS and Linux key handling; only Windows was exercised on a real desktop. Tern 0.9.61 verified duplicate recovery both ways, native picker selection/cancellation, Ctrl+C/V, multiline rejection, drive-root recovery and manual entry. The plugin was ready after reload; all 18 original panes remained.
