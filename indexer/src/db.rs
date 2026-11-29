use anyhow::Context;
use rusqlite::{params, Connection, OpenFlags, TransactionBehavior};
use std::path::Path;

/// 2: session cwd and Git roots never use the Windows verbatim `\\?\` spelling.
/// 3: forked chats prefix `[Fork] ` onto unrenamed titles.
/// 4: OMP forks without a message of their own are not listed.
/// 5: linear OMP in-session rewind chains collapse into one chat.
pub const SCHEMA_VERSION: i64 = 5;
/// Oldest `user_version` whose SQLite table DDL matches `SCHEMA_VERSION`. Content-only schema bumps
/// keep the existing populated cache readable while `index` rebuilds into a staging DB and swaps atomically.
pub const COMPATIBLE_SCHEMA_MIN: i64 = 2;

/// Serialize first-open journal changes as well as transactional schema creation.
/// SQLite's journal-mode transition can return BUSY without invoking its busy handler.
pub fn initialization_lock(path: &Path) -> anyhow::Result<std::fs::File> {
    let lock_path = path.with_extension("init.lock");
    let lock = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(&lock_path)
        .with_context(|| format!("opening initialization lock {}", lock_path.display()))?;
    fs2::FileExt::lock_exclusive(&lock)
        .with_context(|| format!("locking database initialization {}", path.display()))?;
    Ok(lock)
}

/// Open (or create) the index DB, running migrations as needed.
pub fn open(path: &Path) -> anyhow::Result<Connection> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("creating db parent dir {}", parent.display()))?;
    }
    let _initialization = initialization_lock(path)?;
    let mut conn =
        Connection::open(path).with_context(|| format!("opening db at {}", path.display()))?;

    conn.busy_timeout(std::time::Duration::from_millis(5000))?;
    conn.execute_batch("PRAGMA journal_mode=WAL;")?;

    let user_version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;

    if user_version != SCHEMA_VERSION {
        let keep_compatible = user_version >= COMPATIBLE_SCHEMA_MIN
            && user_version < SCHEMA_VERSION
            && has_compatible_tables(&conn);
        if !keep_compatible {
            migrate(&mut conn)?;
        }
    }

    Ok(conn)
}

fn has_compatible_tables(conn: &Connection) -> bool {
    conn.query_row(
        "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('sources','sessions','sessions_fts')",
        [],
        |r| r.get::<_, i64>(0),
    )
    .is_ok_and(|n| n == 3)
}

/// True when the index DB holds an older compatible schema version awaiting an atomic full rebuild.
pub fn needs_rebuild(conn: &Connection) -> anyhow::Result<bool> {
    let user_version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    Ok(user_version != SCHEMA_VERSION)
}

/// Atomically replaces `conn`'s cached tables (`sources`, `sessions`, `sessions_fts`) from `staged_path`
/// and bumps `user_version` to `SCHEMA_VERSION` in one `IMMEDIATE` transaction so concurrent WAL readers
/// never observe an empty or half-populated cache.
pub fn swap_from_staged(conn: &mut Connection, staged_path: &Path) -> anyhow::Result<()> {
    let staged = staged_path.to_string_lossy();
    let _ = conn.execute_batch("PRAGMA temp_store = MEMORY;");
    conn.execute("ATTACH DATABASE ?1 AS staged", params![staged.as_ref()])
        .with_context(|| format!("attaching staged rebuild DB {}", staged_path.display()))?;
    let res: anyhow::Result<()> = (|| {
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch(
            "
            DELETE FROM main.sessions_fts;
            DELETE FROM main.sessions;
            DELETE FROM main.sources;
            INSERT INTO main.sources(source, agent, version)
                SELECT source, agent, version FROM staged.sources;
            INSERT INTO main.sessions(
                rowid, uid, agent, id, source, title, cwd, project_root, worktree_root,
                branch, model, created_ms, updated_ms, messages, last_assistant, resume
            )
                SELECT rowid, uid, agent, id, source, title, cwd, project_root, worktree_root,
                       branch, model, created_ms, updated_ms, messages, last_assistant, resume
                FROM staged.sessions;
            INSERT INTO main.sessions_fts(rowid, title, body)
                SELECT rowid, title, body FROM staged.sessions_fts;
        ",
        )?;
        tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
        tx.commit()?;
        Ok(())
    })();
    let _ = conn.execute_batch("DETACH DATABASE staged;");
    res
}

/// Open read-only for a helper DB (e.g. agent stores).
pub fn open_readonly(path: &Path) -> anyhow::Result<Connection> {
    Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .with_context(|| format!("opening read-only db at {}", path.display()))
}

fn migrate(conn: &mut Connection) -> anyhow::Result<()> {
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    // An opener may have migrated while we waited. Never recreate its live cache.
    let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version == SCHEMA_VERSION {
        tx.commit()?;
        return Ok(());
    }
    tx.execute_batch(
        "
        DROP TABLE IF EXISTS sessions_fts;
        DROP TABLE IF EXISTS sessions;
        DROP TABLE IF EXISTS sources;
        CREATE TABLE sources(source TEXT PRIMARY KEY, agent TEXT NOT NULL, version TEXT NOT NULL);
        CREATE TABLE sessions(
            rowid INTEGER PRIMARY KEY,
            uid TEXT NOT NULL UNIQUE,
            agent TEXT NOT NULL,
            id TEXT NOT NULL,
            source TEXT NOT NULL,
            title TEXT NOT NULL,
            cwd TEXT NOT NULL,
            project_root TEXT NOT NULL,
            worktree_root TEXT NOT NULL,
            branch TEXT,
            model TEXT,
            created_ms INTEGER NOT NULL,
            updated_ms INTEGER NOT NULL,
            messages INTEGER NOT NULL,
            last_assistant TEXT NOT NULL,
            resume TEXT NOT NULL
        );
        CREATE INDEX sessions_updated ON sessions(updated_ms DESC);
        CREATE INDEX sessions_project ON sessions(project_root, updated_ms DESC);
        CREATE INDEX sessions_source ON sessions(source);
        CREATE VIRTUAL TABLE sessions_fts USING fts5(
            title, body,
            tokenize='unicode61 remove_diacritics 2'
        );
    ",
    )?;
    tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    tx.commit()?;
    Ok(())
}

/// Check whether `uid` already exists in sessions.
pub fn get_source_version(conn: &Connection, source: &str) -> Option<String> {
    conn.query_row(
        "SELECT version FROM sources WHERE source = ?1",
        params![source],
        |r| r.get(0),
    )
    .ok()
}

pub struct UpsertData<'a> {
    pub uid: &'a str,
    pub agent: &'a str,
    pub id: &'a str,
    pub source: &'a str,
    pub title: &'a str,
    pub cwd: &'a str,
    pub fts_title: Option<&'a str>,
    pub project_root: &'a str,
    pub worktree_root: &'a str,
    pub branch: Option<&'a str>,
    pub model: Option<&'a str>,
    pub created_ms: i64,
    pub updated_ms: i64,
    pub messages: i64,
    pub last_assistant: &'a str,
    pub resume_json: &'a str,
    pub body: &'a str,
    pub source_version: &'a str,
}

pub fn upsert_session(conn: &Connection, d: &UpsertData<'_>) -> anyhow::Result<()> {
    // One row per source: a source now indexed under another uid (an OMP file that joined a chain, whose
    // uid is the chain's first session) drops its old row.
    let moved: Vec<i64> = conn
        .prepare("SELECT rowid FROM sessions WHERE source = ?1 AND uid <> ?2")?
        .query_map(params![d.source, d.uid], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    for rowid in moved {
        conn.execute("DELETE FROM sessions_fts WHERE rowid = ?1", params![rowid])?;
        conn.execute("DELETE FROM sessions WHERE rowid = ?1", params![rowid])?;
    }
    // Delete old FTS row if the session already exists.
    let old_rowid: Option<i64> = conn
        .query_row(
            "SELECT rowid FROM sessions WHERE uid = ?1",
            params![d.uid],
            |r| r.get(0),
        )
        .ok();
    if let Some(rowid) = old_rowid {
        conn.execute("DELETE FROM sessions_fts WHERE rowid = ?1", params![rowid])?;
    }

    conn.execute(
        "INSERT INTO sessions(uid,agent,id,source,title,cwd,project_root,worktree_root,branch,model,
            created_ms,updated_ms,messages,last_assistant,resume)
         VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15)
         ON CONFLICT(uid) DO UPDATE SET
            agent=excluded.agent, id=excluded.id, source=excluded.source,
            title=excluded.title, cwd=excluded.cwd, project_root=excluded.project_root,
            worktree_root=excluded.worktree_root, branch=excluded.branch, model=excluded.model,
            created_ms=excluded.created_ms, updated_ms=excluded.updated_ms,
            messages=excluded.messages, last_assistant=excluded.last_assistant,
            resume=excluded.resume",
        params![
            d.uid, d.agent, d.id, d.source, d.title, d.cwd,
            d.project_root, d.worktree_root, d.branch, d.model,
            d.created_ms, d.updated_ms, d.messages, d.last_assistant, d.resume_json
        ],
    )?;

    let new_rowid: i64 = conn.query_row(
        "SELECT rowid FROM sessions WHERE uid = ?1",
        params![d.uid],
        |r| r.get(0),
    )?;

    conn.execute(
        "INSERT INTO sessions_fts(rowid, title, body) VALUES(?1, ?2, ?3)",
        params![new_rowid, d.fts_title.unwrap_or(d.title), d.body],
    )?;

    conn.execute(
        "INSERT INTO sources(source, agent, version) VALUES(?1,?2,?3)
         ON CONFLICT(source) DO UPDATE SET agent=excluded.agent, version=excluded.version",
        params![d.source, d.agent, d.source_version],
    )?;

    Ok(())
}

/// Delete a session by source (used when parse returns None or source is gone).
pub fn delete_by_source(conn: &Connection, source: &str) -> anyhow::Result<()> {
    let rowid: Option<i64> = conn
        .query_row(
            "SELECT rowid FROM sessions WHERE source = ?1",
            params![source],
            |r| r.get(0),
        )
        .ok();
    if let Some(rowid) = rowid {
        conn.execute("DELETE FROM sessions_fts WHERE rowid = ?1", params![rowid])?;
        conn.execute("DELETE FROM sessions WHERE rowid = ?1", params![rowid])?;
    }
    Ok(())
}

/// Upsert a source record without a session (parse returned None).
pub fn upsert_source_only(
    conn: &Connection,
    source: &str,
    agent: &str,
    version: &str,
) -> anyhow::Result<()> {
    conn.execute(
        "INSERT INTO sources(source, agent, version) VALUES(?1,?2,?3)
         ON CONFLICT(source) DO UPDATE SET agent=excluded.agent, version=excluded.version",
        params![source, agent, version],
    )?;
    Ok(())
}


/// Update a single row's FTS5 title to match `custom_title` (or revert to `sessions.title` when `None`).
pub fn sync_fts_title(db_path: &Path, uid: &str, custom_title: Option<&str>) -> anyhow::Result<()> {
    if !db_path.is_file() {
        return Ok(());
    }
    let mut conn = open(db_path)?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let row: Option<(i64, String)> = tx
        .query_row(
            "SELECT rowid, title FROM sessions WHERE uid = ?1",
            params![uid],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .ok();
    if let Some((rowid, original_title)) = row {
        let effective = custom_title.filter(|t| !t.is_empty()).unwrap_or(&original_title);
        tx.execute(
            "UPDATE sessions_fts SET title = ?1 WHERE rowid = ?2",
            params![effective, rowid],
        )?;
    }
    tx.commit()?;
    Ok(())
}
/// Remove all sources (and their sessions) for `agent` whose source is not in `live`.
pub fn remove_stale(conn: &Connection, agent: &str, live: &[String]) -> anyhow::Result<usize> {
    // Get all sources for this agent.
    let mut stmt = conn.prepare("SELECT source FROM sources WHERE agent = ?1")?;
    let all_sources: Vec<String> = stmt
        .query_map(params![agent], |r| r.get(0))?
        .flatten()
        .collect();

    let live_set: std::collections::HashSet<&str> = live.iter().map(String::as_str).collect();
    let mut removed = 0usize;
    for src in &all_sources {
        if !live_set.contains(src.as_str()) {
            delete_by_source(conn, src)?;
            conn.execute("DELETE FROM sources WHERE source = ?1", params![src])?;
            removed += 1;
        }
    }
    Ok(removed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_migration_preserves_cache_committed_by_another_opener() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("index.sqlite");
        let mut waiting = Connection::open(&path).unwrap();
        let initial_version: i64 = waiting
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(initial_version, 0);

        // The first opener finishes initialization and indexes a chat before the
        // stale opener enters migrate(). Its source and search rows must survive.
        let first = open(&path).unwrap();
        upsert_source_only(&first, "chat.jsonl", "omp", "v1").unwrap();
        first
            .execute(
                "INSERT INTO sessions_fts(title, body) VALUES('First chat', 'migration sentinel')",
                [],
            )
            .unwrap();
        migrate(&mut waiting).unwrap();

        assert_eq!(
            get_source_version(&waiting, "chat.jsonl").as_deref(),
            Some("v1")
        );
        let title: String = waiting
            .query_row(
                "SELECT title FROM sessions_fts WHERE sessions_fts MATCH 'sentinel'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(title, "First chat");
    }

    #[test]
    fn failed_migration_rolls_back_partial_schema_changes() {
        let mut conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "
            CREATE VIRTUAL TABLE sessions_fts USING fts5(title, body);
            INSERT INTO sessions_fts VALUES('Existing chat', 'rollback sentinel');
            CREATE VIEW sources AS SELECT 1;
        ",
        )
        .unwrap();

        // DROP TABLE sources cannot drop a view. Earlier DDL must roll back too.
        assert!(migrate(&mut conn).is_err());
        let title: String = conn
            .query_row(
                "SELECT title FROM sessions_fts WHERE sessions_fts MATCH 'sentinel'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(title, "Existing chat");
        let version: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();
        assert_eq!(version, 0);
    }

    #[test]
    fn compatible_schema_bump_preserves_cache_for_readers_until_atomic_swap() {
        let dir = tempfile::tempdir().unwrap();
        let live_path = dir.path().join("index.sqlite");
        let staged_path = dir.path().join("index.rebuild.sqlite");

        // Seed a populated cache and downgrade user_version to an older compatible version (e.g. 4).
        {
            let conn = open(&live_path).unwrap();
            upsert_session(
                &conn,
                &UpsertData {
                    uid: "omp:old",
                    agent: "omp",
                    id: "old",
                    source: "omp:old.jsonl",
                    title: "Old Cached Chat",
                    cwd: "E:\\work",
                    fts_title: None,
                    project_root: "E:\\work",
                    worktree_root: "E:\\work",
                    branch: None,
                    model: None,
                    created_ms: 1,
                    updated_ms: 1,
                    messages: 1,
                    last_assistant: "hi",
                    resume_json: "{}",
                    body: "old searchable body",
                    source_version: "1:1",
                },
            )
            .unwrap();
            conn.pragma_update(None, "user_version", COMPATIBLE_SCHEMA_MIN)
                .unwrap();
        }

        // Opening as a reader must NOT wipe the compatible cache before rebuild finishes.
        let mut reader = open(&live_path).unwrap();
        assert!(needs_rebuild(&reader).unwrap());
        let old_title: String = reader
            .query_row("SELECT title FROM sessions WHERE uid='omp:old'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(old_title, "Old Cached Chat");
        let old_fts: String = reader
            .query_row(
                "SELECT s.title FROM sessions s JOIN sessions_fts f ON f.rowid=s.rowid WHERE sessions_fts MATCH 'old'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(old_fts, "Old Cached Chat");

        // Build the replacement in a staging DB, checkpoint it, then atomically swap into live.
        {
            let staged = open(&staged_path).unwrap();
            upsert_session(
                &staged,
                &UpsertData {
                    uid: "omp:new",
                    agent: "omp",
                    id: "new",
                    source: "omp:new.jsonl",
                    title: "Fresh Rebuilt Chat",
                    cwd: "E:\\work",
                    fts_title: None,
                    project_root: "E:\\work",
                    worktree_root: "E:\\work",
                    branch: None,
                    model: None,
                    created_ms: 2,
                    updated_ms: 2,
                    messages: 2,
                    last_assistant: "yo",
                    resume_json: "{}",
                    body: "fresh rebuilt body",
                    source_version: "2:2",
                },
            )
            .unwrap();
            let _ = staged.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }
        swap_from_staged(&mut reader, &staged_path).unwrap();

        assert!(!needs_rebuild(&reader).unwrap());
        let count: i64 = reader
            .query_row("SELECT count(*) FROM sessions", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count, 1);
        let new_fts: String = reader
            .query_row(
                "SELECT s.title FROM sessions s JOIN sessions_fts f ON f.rowid=s.rowid WHERE sessions_fts MATCH 'rebuilt'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(new_fts, "Fresh Rebuilt Chat");
    }
}
