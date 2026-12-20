# Project editor

`lib/project-editor.luau` owns the unsaved Create/Edit project draft, focus order and folder browser model. `blocks/panel.luau` owns requests. Only **Create project** or **Save changes** commits the draft. The first source folder is primary.

- `styles.css` supplies a solid card color for dialogs, selected glyphs and primary button text, including when the window uses glass.
- On Windows **Select folder…** opens `FolderBrowserDialog` asynchronously through PowerShell. The starting folder is data, not script text. Cancellation leaves the draft unchanged. Only a response for the same live draft may append a canonical path returned by the backend's `folders` request.
- **Enter path…** (elsewhere **Add folder…**) uses `lib/picker.luau`. The browser lists folders and filters partial names. An absolute paste replaces the initial location and resolves the entire folder before confirmation. Explorer quotes are removed on Windows. Both separators are recognized there; `C:/` is a root, `C:` is not.
- Clipboard shortcuts (`Ctrl+V` or `Cmd+V`) and the paste button use Tern's clipboard. The window checks the authenticated panel and focus before dispatching Paste. Clipboard text is not a URL parameter.
- A duplicate selection leaves the draft unchanged. Adding a different source or removing a folder clears the previous error.
