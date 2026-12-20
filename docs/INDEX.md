# Projects documentation

```text
tern-projects/
├── plugin.toml             Tern package and panel registration
├── host.luau               Host entry and backend initialization
├── window.luau             Placement, sidebar control and authenticated routes
├── styles.css              Panel and dialog styles
├── blocks/panel.luau       Projects, search, settings and editor requests
├── lib/                    Editor, input, picker, display, storage and CLI helpers
├── indexer/
│   ├── Cargo.toml          Rust CLI build and dependencies
│   ├── src/                Index, library, transcript, launch and deletion operations
│   │   └── adapters/       Per-harness history readers
│   └── tests/              Isolated CLI integration tests
├── scripts/                Release build and Luau checks
├── README.md               Installation and user features
├── CHANGELOG.md            Changes to the fork
├── CONTRIBUTING.md         Development workflow
├── AGENTS.md               Architecture and invariants
└── docs/
    ├── INDEX.md            This tree and documentation map
    ├── DECISIONS.md        Active and superseded decisions
    ├── LOG.md              Engineering milestones
    ├── adding-a-harness.md Adapter guide
    ├── screenshots/        UI examples
    └── wiki/project-editor.md  Project drafts and source folders
```

Paths are relative to the repository root.

| Module | Documentation | Status |
| --- | --- | --- |
| `plugin.toml`, `host.luau`, `lib/backend.luau`, `lib/cli.luau` | `AGENTS.md`, `CONTRIBUTING.md` | ACTIVE |
| `window.luau`, `lib/resume.luau`, `lib/store.luau` | `AGENTS.md`, `README.md` | ACTIVE |
| `blocks/panel.luau`, `styles.css`, `lib/project-editor.luau`, `lib/picker.luau`, `lib/input.luau`, `lib/textfield.luau`, `lib/ui.luau`, `lib/fmt.luau` | `docs/wiki/project-editor.md`, `README.md` | ACTIVE |
| `indexer/Cargo.toml`, `indexer/src/`, `indexer/tests/`, `scripts/` | `AGENTS.md`, `CONTRIBUTING.md` | ACTIVE |
| `indexer/src/adapters/` | `docs/adding-a-harness.md` | ACTIVE |
| `docs/screenshots/` | `README.md` | ACTIVE |
