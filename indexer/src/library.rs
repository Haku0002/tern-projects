use crate::model::Assignment;
use anyhow::{bail, Context, Result};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Component, Path, PathBuf};

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "kebab-case", deny_unknown_fields)]
pub enum Request {
    Snapshot {
        view: String,
        per: i64,
        recent: i64,
        /// Scopes `recent` like Search's Worktree scope; absent keeps the global list.
        #[serde(default)]
        recent_cwd: Option<String>,
    },
    ProjectSave {
        id: Option<String>,
        name: String,
        icon: String,
        folders: Vec<String>,
        #[serde(default)]
        cwd: String,
    },
    ProjectRemove {
        id: String,
    },
    ChatUpdate {
        uid: String,
        pinned: Option<bool>,
        archived: Option<bool>,
        assignment: Option<Assignment>,
        #[serde(default)]
        title: Patch<Value>,
    },
    Archived {
        limit: i64,
        offset: i64,
    },
    SettingsUpdate {
        #[serde(default)]
        default_harness: Patch<Value>,
        icon_style: Option<String>,
    },
    Folders {
        path: String,
        cwd: String,
        offset: i64,
        limit: i64,
    },
    Harnesses,
    LaunchPlan {
        harness: String,
        project_id: Option<String>,
        cwd: Option<String>,
    },
    DeletePreview {
        uid: String,
    },
    Delete {
        uid: String,
        expected_source: String,
        expected_version: String,
    },
    SourceIgnore {
        path: String,
        #[serde(default)]
        cwd: String,
    },
    SourceUnignore {
        path: String,
    },
    SourceIgnores,
    Transcript {
        uid: String,
    },
}

// Option<Value> cannot distinguish an absent field from an explicit JSON null.
#[derive(Debug, Default)]
pub enum Patch<T> {
    #[default]
    Missing,
    Present(T),
}
impl<'de, T: Deserialize<'de>> Deserialize<'de> for Patch<T> {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        T::deserialize(d).map(Self::Present)
    }
}

#[derive(Debug, Serialize)]
pub struct Project {
    pub id: String,
    pub name: String,
    pub icon: String,
    pub folders: Vec<String>,
    pub created_ms: i64,
}
pub struct Library {
    pub conn: Connection,
}

pub fn path(db: &Path) -> PathBuf {
    db.parent().unwrap_or(Path::new(".")).join("library.sqlite")
}
pub fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}
pub fn id(s: &str) -> Result<i64> {
    let n = s.parse::<i64>().context("invalid project ID")?;
    anyhow::ensure!(n > 0 && n.to_string() == s, "invalid project ID");
    Ok(n)
}
impl Library {
    pub fn open(db: &Path) -> Result<Self> {
        let p = path(db);
        if let Some(parent) = p.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let _initialization = crate::db::initialization_lock(&p)?;
        let mut conn = Connection::open(&p).context("opening project library")?;
        conn.busy_timeout(std::time::Duration::from_millis(5000))?;
        conn.pragma_update(None, "foreign_keys", true)?;
        let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version < 4 {
            // Recheck under the write lock before initializing or migrating.
            let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
            if version == 0 {
                let tables: i64 = tx.query_row(
                    "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'",
                    [],
                    |r| r.get(0),
                )?;
                anyhow::ensure!(
                    tables == 0,
                    "unsupported library schema: unversioned nonempty database"
                );
                tx.execute_batch("
                    CREATE TABLE projects(id INTEGER PRIMARY KEY AUTOINCREMENT,name TEXT NOT NULL,icon TEXT NOT NULL,created_ms INTEGER NOT NULL);
                    CREATE TABLE project_folders(project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,position INTEGER NOT NULL,path TEXT NOT NULL,PRIMARY KEY(project_id,position),UNIQUE(project_id,path));
                    CREATE TABLE chat_state(uid TEXT PRIMARY KEY,assignment TEXT NOT NULL DEFAULT 'automatic',project_id INTEGER REFERENCES projects(id) ON DELETE SET NULL,pinned_ms INTEGER,archived_ms INTEGER,custom_title TEXT);
                    CREATE TABLE settings(key TEXT PRIMARY KEY,value TEXT NOT NULL);
                    CREATE TABLE project_chats(project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,uid TEXT NOT NULL,PRIMARY KEY(project_id,uid));
                    CREATE TABLE ignored_sources(path TEXT PRIMARY KEY,resolved TEXT NOT NULL);
                    PRAGMA user_version=4;")?;
            } else if (1..=3).contains(&version) {
                // Validate core tables before upgrading from any v1/v2/v3 variant.
                validate_core_tables(&tx)?;
                if !has_column(&tx, "chat_state", "custom_title")? {
                    tx.execute_batch("ALTER TABLE chat_state ADD COLUMN custom_title TEXT;")?;
                }
                tx.execute_batch(
                    "CREATE TABLE IF NOT EXISTS project_chats(
                        project_id INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                        uid TEXT NOT NULL,
                        PRIMARY KEY(project_id,uid)
                    );
                    CREATE TABLE IF NOT EXISTS ignored_sources(path TEXT PRIMARY KEY,resolved TEXT NOT NULL);
                    PRAGMA user_version=4;",
                )?;
            } else {
                anyhow::ensure!(
                    version == 4,
                    "unsupported library schema version {version}; library was not overwritten"
                );
            }
            validate_library(&tx)?;
            tx.commit()?;
        } else {
            anyhow::ensure!(
                version == 4,
                "unsupported library schema version {version}; library was not overwritten"
            );
            validate_library(&conn)?;
        }
        conn.pragma_update(None, "journal_mode", "WAL")?;
        let lib = Self { conn };
        lib.settings()?;
        Ok(lib)
    }
    pub fn projects(&self) -> Result<Vec<Project>> {
        let mut stmt = self
            .conn
            .prepare("SELECT id,name,icon,created_ms FROM projects ORDER BY created_ms DESC,id")?;
        let mut projects = stmt
            .query_map([], |r| {
                Ok(Project {
                    id: r.get::<_, i64>(0)?.to_string(),
                    name: r.get(1)?,
                    icon: r.get(2)?,
                    created_ms: r.get(3)?,
                    folders: vec![],
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let mut folders = self
            .conn
            .prepare("SELECT path FROM project_folders WHERE project_id=? ORDER BY position")?;
        for p in &mut projects {
            // Rows saved before folders were simplified hold the verbatim spelling;
            // read both spellings of one folder as that folder once.
            for folder in folders.query_map([id(&p.id)?], |r| r.get::<_, String>(0))? {
                let folder = simplified(folder?);
                if !p.folders.contains(&folder) {
                    p.folders.push(folder);
                }
            }
            anyhow::ensure!(
                !p.folders.is_empty(),
                "malformed library: project {} has no source folders",
                p.id
            );
        }
        Ok(projects)
    }
    pub fn project(&self, project_id: &str) -> Result<Project> {
        self.projects()?
            .into_iter()
            .find(|p| p.id == project_id)
            .context("project no longer exists")
    }
    pub fn settings(&self) -> Result<Value> {
        let get = |key: &str| -> Result<Option<Value>> {
            let raw: Option<String> = self
                .conn
                .query_row("SELECT value FROM settings WHERE key=?", [key], |r| {
                    r.get(0)
                })
                .optional()?;
            raw.map(|s| serde_json::from_str(&s).context("malformed library setting"))
                .transpose()
        };
        let default = get("default_harness")?.unwrap_or(Value::Null);
        validate_harness(&default)?;
        let style = get("icon_style")?.unwrap_or(json!("color"));
        anyhow::ensure!(
            style == "color" || style == "monochrome",
            "malformed icon_style setting"
        );
        Ok(json!({"default_harness":default,"icon_style":style}))
    }
    #[allow(clippy::too_many_arguments)]
    pub fn save_project(
        &mut self,
        project_id: Option<&str>,
        name: &str,
        icon: &str,
        folders: &[String],
        cwd: &str,
        home: &Path,
        index: &Connection,
    ) -> Result<Value> {
        let name = name.trim();
        anyhow::ensure!(!name.is_empty(), "Name: enter a project name");
        anyhow::ensure!(
            ["folder", "code", "terminal", "puzzle", "wrench", "rocket"].contains(&icon),
            "Icon: choose a supported icon"
        );
        anyhow::ensure!(
            !folders.is_empty(),
            "Source folders: at least one source folder is required"
        );
        let old = project_id.map(|i| self.project(i)).transpose()?;
        let mut paths = Vec::new();
        let mut seen = HashSet::new();
        for folder in folders {
            let expanded = expand(folder, cwd, home)?;
            // Editing must not force removal of a previously configured missing folder.
            let normalized = match readable_dir(&expanded) {
                Ok(p) => p,
                Err(e)
                    if old
                        .as_ref()
                        .is_some_and(|p| p.folders.iter().any(|s| Path::new(s) == expanded)) =>
                {
                    let _ = e;
                    simplified(lexical(&expanded))
                }
                Err(e) => return Err(e).context("Source folders"),
            };
            if seen.insert(normalized.clone()) {
                paths.push(normalized.to_string_lossy().into_owned());
            }
        }
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let project_id = if let Some(project_id) = project_id {
            let project_key = project_id;
            let project_id = id(project_key)?;
            // Re-read folders under the library write lock. Keep current chat
            // identities, not a live rule for an old path that may be reused.
            let old_folders = {
                let mut stmt = tx.prepare(
                    "SELECT path FROM project_folders WHERE project_id=? ORDER BY position",
                )?;
                let mut rows = Vec::new();
                for folder in stmt.query_map([project_id], |r| r.get::<_, String>(0))? {
                    let folder = simplified(folder?);
                    if !rows.contains(&folder) {
                        rows.push(folder);
                    }
                }
                rows
            };
            anyhow::ensure!(!old_folders.is_empty(), "project no longer exists");
            if old_folders.len() != paths.len()
                || old_folders.iter().any(|folder| !paths.contains(folder))
            {
                let mut previous = old.context("missing project before folder change")?;
                previous.folders = old_folders;
                let mut membership = Membership::new(vec![previous]);
                let mut sessions = index.prepare(
                    "SELECT s.uid,s.cwd FROM sessions s
                     LEFT JOIN library.chat_state cs ON cs.uid=s.uid
                     WHERE COALESCE(cs.assignment,'automatic')='automatic'",
                )?;
                let mut records = sessions.query([])?;
                let mut retain = tx.prepare(
                    "INSERT OR IGNORE INTO project_chats(project_id,uid) VALUES(?,?)",
                )?;
                while let Some(row) = records.next()? {
                    let uid: String = row.get(0)?;
                    let cwd: String = row.get(1)?;
                    if membership.matches(project_key, &uid, &cwd, "automatic", None) {
                        retain.execute(params![project_id, uid])?;
                    }
                }
            }
            tx.execute(
                "UPDATE projects SET name=?,icon=? WHERE id=?",
                params![name, icon, project_id],
            )?;
            tx.execute(
                "DELETE FROM project_folders WHERE project_id=?",
                [project_id],
            )?;
            project_id
        } else {
            tx.execute(
                "INSERT INTO projects(name,icon,created_ms) VALUES(?,?,?)",
                params![name, icon, now_ms()],
            )?;
            tx.last_insert_rowid()
        };
        for (position, folder) in paths.iter().enumerate() {
            tx.execute(
                "INSERT INTO project_folders(project_id,position,path) VALUES(?,?,?)",
                params![project_id, position as i64, folder],
            )?;
        }
        tx.commit()?;
        Ok(json!({"project":self.project(&project_id.to_string())?}))
    }
    pub fn membership(&self) -> Result<Membership> {
        let mut membership = Membership::new(self.projects()?);
        let mut stmt = self.conn.prepare("SELECT project_id,uid FROM project_chats")?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let project_id = row.get::<_, i64>(0)?.to_string();
            membership
                .retained
                .entry(project_id)
                .or_default()
                .insert(row.get(1)?);
        }
        Ok(membership)
    }
    pub fn remove_project(&mut self, project_id: &str) -> Result<Value> {
        self.project(project_id)?;
        let tx = self.conn.transaction()?;
        let project_id = id(project_id)?;
        tx.execute(
            "UPDATE chat_state SET assignment='automatic',project_id=NULL WHERE project_id=?",
            [project_id],
        )?;
        tx.execute("DELETE FROM projects WHERE id=?", [project_id])?;
        tx.commit()?;
        Ok(json!({"ok":true}))
    }
    pub fn custom_titles(&self) -> Result<HashMap<String, String>> {
        let mut stmt = self
            .conn
            .prepare("SELECT uid, custom_title FROM chat_state WHERE custom_title IS NOT NULL AND custom_title <> ''")?;
        let mut out = HashMap::new();
        for row in stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))? {
            let (uid, title) = row?;
            out.insert(uid, title);
        }
        Ok(out)
    }
    pub fn update_chat(
        &mut self,
        uid: &str,
        pinned: Option<bool>,
        archived: Option<bool>,
        assignment: Option<Assignment>,
        title: Patch<Value>,
    ) -> Result<(Value, Option<Option<String>>)> {
        anyhow::ensure!(!uid.is_empty(), "missing chat UID");
        let assigned = match &assignment {
            Some(a) => match a.mode.as_str() {
                "project" => Some(id(&self
                    .project(
                        a.project_id
                            .as_deref()
                            .context("assignment requires project_id")?,
                    )?
                    .id)?),
                "automatic" | "none" => {
                    anyhow::ensure!(
                        a.project_id.is_none(),
                        "only project assignments accept project_id"
                    );
                    None
                }
                _ => bail!("invalid assignment mode"),
            },
            None => None,
        };
        let new_title: Option<Option<String>> = match title {
            Patch::Missing => None,
            Patch::Present(Value::Null) => Some(None),
            Patch::Present(Value::String(s)) => {
                let cleaned = crate::text::one_line(&s, 120);
                anyhow::ensure!(!cleaned.is_empty(), "Title: enter a chat title");
                Some(Some(cleaned))
            }
            Patch::Present(_) => bail!("invalid chat title"),
        };
        let tx = self.conn.transaction()?;
        tx.execute("INSERT OR IGNORE INTO chat_state(uid) VALUES(?)", [uid])?;
        if let Some(pinned) = pinned {
            tx.execute("UPDATE chat_state SET pinned_ms=CASE WHEN ? THEN COALESCE(pinned_ms,?) ELSE NULL END WHERE uid=?", params![pinned,now_ms(),uid])?;
        }
        if let Some(archived) = archived {
            tx.execute("UPDATE chat_state SET archived_ms=CASE WHEN ? THEN COALESCE(archived_ms,?) ELSE NULL END WHERE uid=?", params![archived,now_ms(),uid])?;
        }
        if let Some(a) = assignment {
            tx.execute(
                "UPDATE chat_state SET assignment=?,project_id=? WHERE uid=?",
                params![a.mode, assigned, uid],
            )?;
        }
        if let Some(custom) = &new_title {
            tx.execute(
                "UPDATE chat_state SET custom_title=? WHERE uid=?",
                params![custom.as_deref(), uid],
            )?;
        }
        tx.commit()?;
        Ok((json!({"ok":true}), new_title))
    }
    pub fn update_settings(
        &mut self,
        default: Patch<Value>,
        style: Option<String>,
    ) -> Result<Value> {
        if let Patch::Present(v) = &default {
            validate_harness(v)?;
        }
        if let Some(style) = &style {
            anyhow::ensure!(
                style == "color" || style == "monochrome",
                "invalid icon style"
            );
        }
        let tx = self.conn.transaction()?;
        if let Patch::Present(v) = default {
            tx.execute("INSERT INTO settings(key,value) VALUES('default_harness',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [v.to_string()])?;
        }
        if let Some(style) = style {
            tx.execute("INSERT INTO settings(key,value) VALUES('icon_style',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [json!(style).to_string()])?;
        }
        tx.commit()?;
        Ok(json!({"settings":self.settings()?}))
    }
    /// `[{path}]`; each path is the exact identity `unignore_source` accepts.
    pub fn ignored_sources(&self) -> Result<Value> {
        let mut stmt = self
            .conn
            .prepare("SELECT path FROM ignored_sources ORDER BY path")?;
        let rules = stmt
            .query_map([], |r| Ok(json!({"path": r.get::<_, String>(0)?})))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(Value::Array(rules))
    }
    pub fn ignore_source(&mut self, value: &str, cwd: &str, home: &Path) -> Result<Value> {
        // Missing historical folders stay valid: no existence check.
        let path = expand(value, cwd, home).context("Source folder")?;
        anyhow::ensure!(path.is_absolute(), "Source folder: an absolute path is required");
        let path = path.to_string_lossy();
        self.conn.execute(
            "INSERT OR IGNORE INTO ignored_sources(path,resolved) VALUES(?,?)",
            params![&*path, &*normalized(&path).to_string_lossy()],
        )?;
        Ok(json!({"ignored_sources":self.ignored_sources()?}))
    }
    pub fn unignore_source(&mut self, path: &str) -> Result<Value> {
        let removed = self
            .conn
            .execute("DELETE FROM ignored_sources WHERE path=?", [path])?;
        anyhow::ensure!(removed == 1, "ignored source folder no longer exists");
        Ok(json!({"ignored_sources":self.ignored_sources()?}))
    }
    pub fn ignores(&self) -> Result<Ignores> {
        let mut stmt = self.conn.prepare("SELECT path,resolved FROM ignored_sources")?;
        let mut rows = stmt.query([])?;
        let mut rules = Vec::new();
        while let Some(row) = rows.next()? {
            let path: String = row.get(0)?;
            let resolved: String = row.get(1)?;
            rules.push(lexical(Path::new(&path)));
            rules.push(normalized(&path));
            rules.push(PathBuf::from(resolved));
        }
        rules.retain(|rule| rule.is_absolute());
        Ok(Ignores { rules, cache: HashMap::new() })
    }
}

fn validate_library(conn: &Connection) -> Result<()> {
    validate_schema(conn)?;
    let malformed: i64 = conn.query_row("SELECT count(*) FROM chat_state WHERE assignment NOT IN ('automatic','project','none') OR (assignment='project' AND project_id IS NULL) OR (assignment!='project' AND project_id IS NOT NULL)", [], |r| r.get(0))?;
    anyhow::ensure!(malformed == 0, "malformed library chat assignments");
    Ok(())
}

fn has_column(conn: &Connection, table: &str, col: &str) -> Result<bool> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let found = stmt
        .query_map([], |r| r.get::<_, String>(1))?
        .collect::<rusqlite::Result<Vec<_>>>()?
        .iter()
        .any(|c| c == col);
    Ok(found)
}

fn validate_core_tables(conn: &Connection) -> Result<()> {
    validate_tables(
        conn,
        &[
            (
                "projects",
                &[
                    ("id", "INTEGER", 1),
                    ("name", "TEXT", 0),
                    ("icon", "TEXT", 0),
                    ("created_ms", "INTEGER", 0),
                ],
            ),
            (
                "project_folders",
                &[
                    ("project_id", "INTEGER", 1),
                    ("position", "INTEGER", 2),
                    ("path", "TEXT", 0),
                ],
            ),
            ("settings", &[("key", "TEXT", 1), ("value", "TEXT", 0)]),
        ],
    )?;
    let mut stmt = conn.prepare("PRAGMA table_info(chat_state)")?;
    let cols: Vec<(String, String, i64)> = stmt
        .query_map([], |r| Ok((r.get(1)?, r.get(2)?, r.get(5)?)))?
        .collect::<rusqlite::Result<_>>()?;
    let core = [
        ("uid", "TEXT", 1),
        ("assignment", "TEXT", 0),
        ("project_id", "INTEGER", 0),
        ("pinned_ms", "INTEGER", 0),
        ("archived_ms", "INTEGER", 0),
    ];
    anyhow::ensure!(
        cols.len() >= core.len()
            && cols.iter().zip(core).all(|(a, e)| a.0 == e.0 && a.1.eq_ignore_ascii_case(e.1) && a.2 == e.2),
        "malformed library schema: unsupported chat_state columns or primary key"
    );
    Ok(())
}

fn validate_schema(conn: &Connection) -> Result<()> {
    validate_tables(
        conn,
        &[
            (
                "projects",
                &[
                    ("id", "INTEGER", 1),
                    ("name", "TEXT", 0),
                    ("icon", "TEXT", 0),
                    ("created_ms", "INTEGER", 0),
                ],
            ),
            (
                "project_folders",
                &[
                    ("project_id", "INTEGER", 1),
                    ("position", "INTEGER", 2),
                    ("path", "TEXT", 0),
                ],
            ),
            (
                "chat_state",
                &[
                    ("uid", "TEXT", 1),
                    ("assignment", "TEXT", 0),
                    ("project_id", "INTEGER", 0),
                    ("pinned_ms", "INTEGER", 0),
                    ("archived_ms", "INTEGER", 0),
                    ("custom_title", "TEXT", 0),
                ],
            ),
            ("settings", &[("key", "TEXT", 1), ("value", "TEXT", 0)]),
            ("project_chats", &[("project_id", "INTEGER", 1), ("uid", "TEXT", 2)]),
            ("ignored_sources", &[("path", "TEXT", 1), ("resolved", "TEXT", 0)]),
        ],
    )
}
type TableSpec<'a> = (&'a str, &'a [(&'a str, &'a str, i64)]);
fn validate_tables(conn: &Connection, tables: &[TableSpec<'_>]) -> Result<()> {
    for (table, expected) in tables {
        let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
        let columns = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(5)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        anyhow::ensure!(
            columns.len() == expected.len()
                && columns.iter().zip(*expected).all(|(actual, expected)| {
                    actual.0 == expected.0
                        && actual.1.eq_ignore_ascii_case(expected.1)
                        && actual.2 == expected.2
                }),
            "malformed library schema: unsupported {table} columns or primary key"
        );
    }
    let mut foreign_keys = conn.prepare("PRAGMA foreign_key_check")?;
    anyhow::ensure!(
        foreign_keys.query([])?.next()?.is_none(),
        "malformed library: invalid project references"
    );
    let malformed: i64 = conn.query_row(
        "SELECT count(*) FROM projects p WHERE trim(p.name)='' OR NOT EXISTS (SELECT 1 FROM project_folders f WHERE f.project_id=p.id AND f.position=0)",
        [], |r| r.get(0))?;
    anyhow::ensure!(
        malformed == 0,
        "malformed library: projects require a name and a Primary folder"
    );
    Ok(())
}
fn validate_harness(v: &Value) -> Result<()> {
    anyhow::ensure!(
        v.is_null()
            || v.as_str().is_some_and(
                |s| ["omp", "claude", "codex", "pi", "opencode", "cursor"].contains(&s)
            ),
        "invalid default harness"
    );
    Ok(())
}
pub fn lexical(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for c in path.components() {
        match c {
            Component::CurDir => {}
            Component::ParentDir => {
                if matches!(out.components().next_back(), Some(Component::Normal(_))) {
                    out.pop();
                }
            }
            _ => out.push(c.as_os_str()),
        }
    }
    out
}
/// `std::fs::canonicalize` without the Windows verbatim `\\?\` prefix whenever the
/// legacy spelling names the same file. Shells and harnesses reject verbatim working
/// directories (OMP derives its session directory from the cwd text).
pub fn canonical(path: &Path) -> std::io::Result<PathBuf> {
    std::fs::canonicalize(path).map(simplified)
}
/// Spell a path the way it is stored, launched and displayed: `\\?\C:\x` becomes
/// `C:\x` and `\\?\UNC\srv\share\x` becomes `\\srv\share\x`. Paths whose meaning
/// depends on verbatim parsing stay verbatim; other platforms are unchanged.
pub fn simplified<P: AsRef<Path> + From<String>>(path: P) -> P {
    legacy_spelling(path.as_ref()).map_or(path, P::from)
}
#[cfg(not(windows))]
pub fn legacy_spelling(_: &Path) -> Option<String> {
    None
}
/// The equivalent legacy spelling of a verbatim drive or UNC path, if any. Win32
/// parsing of the legacy form trims trailing dots and spaces, resolves `.` and `..`,
/// maps DOS device names and stops at `MAX_PATH`; any path it would reinterpret keeps
/// its prefix, as do roots without a legacy form such as `\\?\Volume{…}`.
#[cfg(windows)]
pub fn legacy_spelling(path: &Path) -> Option<String> {
    use std::path::Prefix;
    let text = path.to_str()?;
    let mut components = path.components();
    let Some(Component::Prefix(prefix)) = components.next() else {
        return None;
    };
    let (verbatim, legacy) = match prefix.kind() {
        // Without a root, `\\?\C:` would become the drive-relative `C:`.
        Prefix::VerbatimDisk(_) if components.clone().next() == Some(Component::RootDir) => {
            (r"\\?\", "")
        }
        Prefix::VerbatimUNC(server, share) if legacy_name(server) && legacy_name(share) => {
            (r"\\?\UNC\", r"\\")
        }
        _ => return None,
    };
    if !text.get(..verbatim.len())?.eq_ignore_ascii_case(verbatim) {
        return None;
    }
    for component in components {
        match component {
            Component::RootDir => {}
            Component::Normal(name) if legacy_name(name) => {}
            _ => return None,
        }
    }
    let rest = &text[verbatim.len()..];
    // Components hide the empty name in `a\\b`; the legacy form would drop it.
    (!rest.contains(r"\\") && legacy.len() + rest.encode_utf16().count() < 260)
        .then(|| [legacy, rest].concat())
}
#[cfg(windows)]
fn legacy_name(name: &std::ffi::OsStr) -> bool {
    const DEVICES: [&str; 32] = [
        "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", "COM0", "COM1", "COM2", "COM3", "COM4",
        "COM5", "COM6", "COM7", "COM8", "COM9", "COM¹", "COM²", "COM³", "LPT0", "LPT1", "LPT2",
        "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9", "LPT¹", "LPT²", "LPT³",
    ];
    let Some(name) = name.to_str() else {
        return false;
    };
    // `nul.txt` and `COM1 .log` still name devices.
    let stem = name.split('.').next().unwrap_or_default().trim_end_matches(' ');
    !name.is_empty()
        && name.encode_utf16().count() <= 255
        && !name.ends_with(['.', ' '])
        && !name.contains(|c: char| c < ' ' || r#"<>:"/\|?*"#.contains(c))
        && !DEVICES.iter().any(|device| stem.eq_ignore_ascii_case(device))
}
pub fn expand(value: &str, cwd: &str, home: &Path) -> Result<PathBuf> {
    anyhow::ensure!(!value.is_empty(), "enter a folder path");
    anyhow::ensure!(
        !value.contains(['\0', '\n', '\r']),
        "folder path contains a control character"
    );
    let path = if value == "~" {
        home.to_owned()
    } else if value.starts_with("~/") || value.starts_with("~\\") {
        home.join(&value[2..])
    } else {
        PathBuf::from(value)
    };
    let path = if path.is_absolute() {
        path
    } else {
        anyhow::ensure!(
            Path::new(cwd).is_absolute(),
            "a current working directory is required for relative paths"
        );
        Path::new(cwd).join(path)
    };
    Ok(simplified(lexical(&path)))
}
pub fn readable_dir(path: &Path) -> Result<PathBuf> {
    anyhow::ensure!(
        path.is_dir(),
        "not an existing directory: {}",
        path.display()
    );
    std::fs::read_dir(path).with_context(|| format!("cannot read directory {}", path.display()))?;
    canonical(path).with_context(|| format!("cannot resolve directory {}", path.display()))
}
pub fn folders(value: &str, cwd: &str, home: &Path, offset: i64, limit: i64) -> Result<Value> {
    anyhow::ensure!(
        offset >= 0 && (1..=100).contains(&limit),
        "invalid folder page"
    );
    let path = readable_dir(&expand(value, cwd, home)?)?;
    let mut entries = Vec::new();
    for entry in std::fs::read_dir(&path)? {
        let entry = entry?;
        if entry.path().is_dir() {
            entries.push((
                entry.file_name().to_string_lossy().into_owned(),
                entry.path(),
            ));
        }
    }
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    let total = entries.len();
    let entries: Vec<_> = entries
        .into_iter()
        .skip(offset as usize)
        .take(limit as usize)
        .map(|(name, path)| json!({"name":name,"path":path}))
        .collect();
    Ok(json!({"path":path,"parent":path.parent(),"entries":entries,"total":total}))
}

/// Source-folder ignore rules matched by path components against both the
/// recorded and the resolved form of a path.
pub struct Ignores {
    rules: Vec<PathBuf>,
    cache: HashMap<String, bool>,
}
impl Ignores {
    pub fn is_empty(&self) -> bool {
        self.rules.is_empty()
    }
    pub fn covers(&mut self, path: &str) -> bool {
        if let Some(&hit) = self.cache.get(path) {
            return hit;
        }
        let raw = lexical(Path::new(path));
        // Relative paths would resolve against this process's cwd.
        let hit = raw.is_absolute()
            && (self.rules.iter().any(|rule| raw.starts_with(rule)) || {
                let resolved = normalized(path);
                self.rules.iter().any(|rule| resolved.starts_with(rule))
            });
        self.cache.insert(path.to_owned(), hit);
        hit
    }
}

pub struct Membership {
    folders: HashMap<String, Vec<PathBuf>>,
    paths: HashMap<String, PathBuf>,
    retained: HashMap<String, HashSet<String>>,
    /// `uid\0cwd` -> projects an automatic chat belongs to.
    owners: HashMap<String, Vec<String>>,
}
fn normalized(path: &str) -> PathBuf {
    let path = resolved(path);
    #[cfg(windows)]
    {
        PathBuf::from(path.to_string_lossy().to_lowercase())
    }
    #[cfg(not(windows))]
    {
        path
    }
}
/// `path` with symlinks (and on Windows junctions and letter case) resolved, so aliases such
/// as /tmp and /private/tmp agree; spelled without the Windows verbatim prefix.
pub fn resolved(path: &str) -> PathBuf {
    canonical(Path::new(path)).unwrap_or_else(|_| {
        let path = simplified(lexical(Path::new(path)));
        if path.is_absolute() {
            // Transcripts keep the old cwd after a directory move. Resolve its
            // surviving parent so aliases such as /var and /private/var agree.
            for parent in path.ancestors().skip(1) {
                if let Ok(resolved) = canonical(parent) {
                    return resolved.join(
                        path.strip_prefix(parent).expect("ancestor is a path prefix"),
                    );
                }
            }
        }
        path
    })
}
impl Membership {
    pub fn new(projects: Vec<Project>) -> Self {
        let folders = projects
            .into_iter()
            .map(|p| (p.id, p.folders.iter().map(|f| normalized(f)).collect()))
            .collect();
        Self {
            folders,
            paths: HashMap::new(),
            retained: HashMap::new(),
            owners: HashMap::new(),
        }
    }
    pub fn matches(
        &mut self,
        project_id: &str,
        uid: &str,
        cwd: &str,
        assignment: &str,
        assigned: Option<i64>,
    ) -> bool {
        match assignment {
            "none" => false,
            "project" => project_id.parse::<i64>().ok() == assigned,
            _ => self.automatic(uid, cwd).iter().any(|p| p == project_id),
        }
    }
    /// An automatic chat belongs to the projects that retained it and to the project whose folder holds its
    /// cwd most specifically, so nested projects (`E:\Dev` and `E:\Dev\App`) don't both list it.
    fn automatic(&mut self, uid: &str, cwd: &str) -> &[String] {
        let key = format!("{uid}\0{cwd}");
        if !self.owners.contains_key(&key) {
            let path = self
                .paths
                .entry(cwd.to_owned())
                .or_insert_with(|| normalized(cwd));
            let mut out: Vec<String> = self
                .retained
                .iter()
                .filter(|(_, uids)| uids.contains(uid))
                .map(|(id, _)| id.clone())
                .collect();
            if path.is_absolute() {
                let mut best = 0;
                let mut hits: Vec<&String> = Vec::new();
                for (id, folders) in &self.folders {
                    let Some(depth) = folders
                        .iter()
                        .filter(|folder| path.starts_with(folder))
                        .map(|folder| folder.components().count())
                        .max()
                    else {
                        continue;
                    };
                    if depth > best {
                        best = depth;
                        hits.clear();
                    }
                    if depth == best {
                        hits.push(id);
                    }
                }
                for id in hits {
                    if !out.contains(id) {
                        out.push(id.clone());
                    }
                }
            }
            self.owners.insert(key.clone(), out);
        }
        &self.owners[&key]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(windows)]
    #[test]
    fn verbatim_paths_take_the_equivalent_legacy_spelling() {
        let longest = format!(r"\\?\C:\{}\{}", "a".repeat(200), "b".repeat(55));
        for (verbatim, legacy) in [
            (r"\\?\C:\Users\me\project", r"C:\Users\me\project"),
            (r"\\?\e:\Game Development\.config", r"e:\Game Development\.config"),
            (r"\\?\C:\", r"C:\"),
            (r"\\?\UNC\server\share\dir", r"\\server\share\dir"),
            (r"\\?\UNC\server\c$", r"\\server\c$"),
            (longest.as_str(), &longest[4..]),
        ] {
            assert_eq!(simplified(verbatim.to_owned()), legacy);
            assert_eq!(simplified(PathBuf::from(verbatim)), Path::new(legacy));
        }
    }

    #[cfg(windows)]
    #[test]
    fn verbatim_paths_without_an_equivalent_legacy_spelling_are_kept() {
        let too_long = format!(r"\\?\C:\{}\{}", "a".repeat(200), "b".repeat(56));
        for path in [
            too_long.as_str(),
            r"\\?\C:\trailing.",
            r"\\?\C:\trailing ",
            r"\\?\C:\dir\...",
            r"\\?\C:\CON",
            r"\\?\C:\dir\nul.txt",
            r"\\?\C:\com1 .log",
            r"\\?\C:\Lpt9",
            r"\\?\C:\CONIN$",
            r"\\?\C:\a\..\b",
            r"\\?\C:\a\.\b",
            r"\\?\C:\a\\b",
            r"\\?\C:\a/b",
            r"\\?\C:",
            r"\\?\UNC\server",
            r"\\?\UNC\server\share.\dir",
            r"\\?\Volume{0b8c7a2e-1111-2222-3333-444455556666}\dir",
            r"\\?\GLOBALROOT\Device\HarddiskVolume1\dir",
            r"\\.\C:\dir",
            r"C:\already\legacy",
            r"\\server\share\dir",
            r"relative\dir",
        ] {
            assert_eq!(simplified(path.to_owned()), path);
        }
    }

    #[cfg(not(windows))]
    #[test]
    fn non_windows_paths_are_never_rewritten() {
        for path in [r"\\?\C:\Users\me", "/tmp/project"] {
            assert_eq!(simplified(path.to_owned()), path);
        }
    }

    #[test]
    fn automatic_chats_belong_to_the_most_specific_project_only() {
        let tmp = tempfile::tempdir().unwrap();
        let outer = tmp.path().join("Dev");
        let inner = outer.join("App");
        std::fs::create_dir_all(inner.join("src")).unwrap();
        let project = |id: &str, folder: &Path| Project {
            id: id.into(),
            name: id.into(),
            icon: "folder".into(),
            folders: vec![folder.to_string_lossy().into_owned()],
            created_ms: 0,
        };
        let mut m = Membership::new(vec![project("1", &outer), project("2", &inner), project("3", &inner)]);
        let deep = inner.join("src").to_string_lossy().into_owned();
        let shallow = outer.to_string_lossy().into_owned();
        // Inside the nested project: listed there (and in its exact twin), not in the enclosing one.
        assert!(!m.matches("1", "u1", &deep, "automatic", None));
        assert!(m.matches("2", "u1", &deep, "automatic", None));
        assert!(m.matches("3", "u1", &deep, "automatic", None));
        // Outside it: only the enclosing project.
        assert!(m.matches("1", "u2", &shallow, "automatic", None));
        assert!(!m.matches("2", "u2", &shallow, "automatic", None));
        // Explicit and retained placement still win.
        assert!(m.matches("1", "u1", &deep, "project", Some(1)));
        m.retained.entry("1".into()).or_default().insert("u3".into());
        assert!(m.matches("1", "u3", &deep, "automatic", None));
        assert!(m.matches("2", "u3", &deep, "automatic", None));
    }
}
