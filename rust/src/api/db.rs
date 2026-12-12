//! 曲库持久化：SQLite + FTS5 全文检索
//!
//! 表结构有版本号（`PRAGMA user_version`），升级时在 [`migrate`] 里追加一段，
//! 不要靠 `CREATE TABLE IF NOT EXISTS` 猜——它不会给老库补列。

use crate::api::model::Track;
use crate::scanner::{path_key, ScannedTrack};
use anyhow::{bail, Context};
use rusqlite::{params, Connection, Row};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};

/// 曲库结构版本。每次改表结构 +1，并在 [`migrate`] 里补升级逻辑。
const SCHEMA_VERSION: i32 = 13;

struct Database {
    path: String,
    conn: Connection,
}

/// 全局单例；`None` 表示尚未初始化或已 [`close_db`]。
static DB: OnceLock<Mutex<Option<Database>>> = OnceLock::new();

fn cell() -> &'static Mutex<Option<Database>> {
    DB.get_or_init(|| Mutex::new(None))
}

/// 取全局连接的锁，锁中毒也继续用。
///
/// 某个线程在持锁时 panic 会把锁标记成中毒。这里选 `into_inner()` 接着用：
/// 连接本身没坏（panic 传播出来时 rusqlite 会回滚未提交的事务），而把中毒
/// 当成「曲库永久不可用」会让应用只剩重启一条路——对一个播放器来说，
/// 继续读库明显好过废掉全部功能。
fn lock_db() -> std::sync::MutexGuard<'static, Option<Database>> {
    cell()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 曲库操作唯一入口：持有全局锁执行一次闭包。
///
/// 未初始化转成普通错误返回，避免在库代码里 panic。
pub(crate) fn with_conn<T>(
    f: impl FnOnce(&mut Connection) -> anyhow::Result<T>,
) -> anyhow::Result<T> {
    let mut guard = lock_db();
    let db = guard
        .as_mut()
        .ok_or_else(|| anyhow::anyhow!("曲库未初始化：请先调用 init_db(path)"))?;
    f(&mut db.conn)
}

/// 初始化数据库：建表 + FTS5 虚表 + 同步触发器，并按需升级结构。
///
/// 同一个路径重复调用是幂等的；换路径必须先 [`close_db`]，否则报错，
/// 避免「以为切了库、其实还在写旧库」。
pub fn init_db(path: String) -> anyhow::Result<()> {
    let mut guard = lock_db();

    if let Some(db) = guard.as_ref() {
        if db.path == path {
            return Ok(());
        }
        bail!("曲库已初始化为 {}，切换路径前请先调用 close_db()", db.path);
    }

    let mut conn = Connection::open(&path).with_context(|| format!("打开曲库失败: {path}"))?;
    conn.execute_batch("PRAGMA journal_mode = WAL;")?;
    // WAL 下 NORMAL 只在检查点刷盘：进程崩了不丢已提交事务（改动都落在 WAL 里），
    // 只有掉电 / 拔盘才可能丢最后一段。曲库全是能重建的派生数据，换来的是每次
    // 写事务少一次 fsync——扫描、播放计数、会话落库都走这条路径
    conn.execute_batch("PRAGMA synchronous = NORMAL;")?;
    // 歌单 / 收藏 / 历史用外键关联 tracks.path，删除曲目时要级联清理
    conn.execute_batch("PRAGMA foreign_keys = ON;")?;
    // 外部工具（备份脚本、DB 客户端）持写锁时等一会儿，而不是立刻 SQLITE_BUSY
    conn.execute_batch("PRAGMA busy_timeout = 5000;")?;
    backup_before_upgrade(&mut conn, &path);
    migrate(&mut conn)?;

    *guard = Some(Database { path, conn });
    Ok(())
}

/// 升级结构前把整个库复制成 `<path>.bak`。
///
/// 迁移里全是 `ALTER TABLE` / `UPDATE`，中途失败或新版有 bug 时数据是回不去的；
/// 有一份升级前的副本，用户改回旧版（或手工换回 .bak）就能回到原样。
/// 备份失败只记日志不阻断启动——打不开曲库比缺一份副本更糟。
fn backup_before_upgrade(conn: &mut Connection, path: &str) {
    let Ok(version) = conn.pragma_query_value(None, "user_version", |row| row.get::<_, i32>(0))
    else {
        return;
    };
    if version >= SCHEMA_VERSION {
        return;
    }
    let source = Path::new(path);
    if source.metadata().map(|meta| meta.len()).unwrap_or(0) == 0 {
        // 刚建的空库，没有可备份的东西
        return;
    }
    // WAL 里可能压着还没落盘的数据，先合并再复制，否则副本是残缺的
    let _ = conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
    let backup = PathBuf::from(format!("{path}.bak"));
    // 已经有一份「同一个旧版本」的备份就留着：迁移崩在中途后重跑时，
    // 那一份才是真正的升级前状态，别用半升级的库把它盖掉。
    if backup.exists() {
        let backup_version = Connection::open(&backup).ok().and_then(|conn| {
            conn.pragma_query_value(None, "user_version", |row| row.get::<_, i32>(0))
                .ok()
        });
        if backup_version == Some(version) {
            return;
        }
    }
    if let Err(error) = fs::copy(source, &backup) {
        eprintln!("升级前备份曲库失败（{}）：{error}", backup.display());
    }
}

/// 关闭曲库连接，释放文件句柄；之后可以再次 `init_db` 到别的路径。
///
/// 关闭前做两件收尾：`PRAGMA optimize` 让查询计划统计信息落盘、
/// `wal_checkpoint(TRUNCATE)` 把 WAL 合并回主库并清空——只关连接不 checkpoint，
/// 曲目数据会一直堆在 `-wal` 里（主库看着只有几 KB），任何「只拷主库」的备份
/// 都会丢数据。
pub fn close_db() -> anyhow::Result<()> {
    let mut guard = lock_db();
    if let Some(db) = guard.as_mut() {
        // 两条都是尽力而为：外部工具正持锁时 checkpoint 会返回 busy，不该让退出失败
        let _ = db.conn.execute_batch("PRAGMA optimize;");
        let _ = db.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
    }
    *guard = None;
    Ok(())
}

/// 封面缓存目录：与曲库文件同级（`<支持目录>/covers`）。
///
/// 让缓存跟着曲库走，扫描器不需要额外参数；换库路径时封面目录也随之切换。
pub(crate) fn covers_dir() -> anyhow::Result<PathBuf> {
    let guard = lock_db();
    let db = guard
        .as_ref()
        .ok_or_else(|| anyhow::anyhow!("曲库未初始化：请先调用 init_db(path)"))?;
    let parent = Path::new(&db.path)
        .parent()
        .unwrap_or_else(|| Path::new(""));
    Ok(parent.join("covers"))
}

/// 正在扫描的线程数（通常 0 或 1）。
///
/// 扫描是「先把封面落盘、最后才 upsert 入库」：这段窗口里封面文件已经存在，
/// 但还没有任何曲目引用它。若此时用户删曲目 / 清理缺失文件触发
/// [`prune_unused_covers`]，新封面会被当成残留删掉，扫描完就显示不出封面。
static SCANNING: AtomicUsize = AtomicUsize::new(0);

/// 在扫描期间执行 [`f`]，期间暂停封面回收；无论是正常返回、报错还是 panic，
/// 计数都会归位（见 [`ScanGuard`]）。
pub(crate) fn with_scanning<T>(f: impl FnOnce() -> anyhow::Result<T>) -> anyhow::Result<T> {
    let _guard = ScanGuard::enter();
    f()
}

/// 「扫描中」计数的作用域守卫：panic 展开时 `Drop` 仍会跑，
/// 不会把 `SCANNING` 永久留在 +1 上（那会让封面回收在本进程内永久停摆）。
struct ScanGuard;

impl ScanGuard {
    fn enter() -> Self {
        SCANNING.fetch_add(1, Ordering::SeqCst);
        ScanGuard
    }
}

impl Drop for ScanGuard {
    fn drop(&mut self) {
        SCANNING.fetch_sub(1, Ordering::SeqCst);
    }
}

/// 清掉没有被任何曲目引用的封面文件（换封面、删曲目后的残留）。
///
/// 只看曲库目录下的缓存文件；路径转不成 UTF-8 的文件不碰，避免误删。
///
/// 扫描进行中直接跳过：此时封面可能已落盘但尚未入库（见 [`SCANNING`]），
/// 回收交给扫描结束时那一次。
pub(crate) fn prune_unused_covers() -> anyhow::Result<i32> {
    if SCANNING.load(Ordering::SeqCst) > 0 {
        return Ok(0);
    }
    let dir = covers_dir()?;
    if !dir.is_dir() {
        return Ok(0);
    }

    let referenced: HashSet<String> = with_conn(|conn| {
        let mut stmt =
            conn.prepare_cached("SELECT cover_path FROM tracks WHERE cover_path <> ''")?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        Ok(rows.collect::<Result<HashSet<_>, _>>()?)
    })?;

    let mut removed = 0;
    for entry in fs::read_dir(&dir)? {
        let entry = entry?;
        if !entry.file_type()?.is_file() {
            continue;
        }
        let path = entry.path();
        let keep = match path.to_str() {
            Some(text) => referenced.contains(text),
            None => true,
        };
        if !keep && fs::remove_file(&path).is_ok() {
            removed += 1;
        }
    }
    Ok(removed)
}

const SCHEMA_V1: &str = r#"
CREATE TABLE IF NOT EXISTS tracks (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    path          TEXT    NOT NULL UNIQUE,
    title         TEXT    NOT NULL DEFAULT '',
    artist        TEXT    NOT NULL DEFAULT '',
    album         TEXT    NOT NULL DEFAULT '',
    duration_secs REAL    NOT NULL DEFAULT 0,
    track_num     INTEGER NOT NULL DEFAULT 0,
    added_at      INTEGER NOT NULL DEFAULT 0,
    file_mtime    INTEGER NOT NULL DEFAULT 0,
    file_size     INTEGER NOT NULL DEFAULT 0
);

CREATE VIRTUAL TABLE IF NOT EXISTS tracks_fts USING fts5 (
    title, artist, album,
    content = 'tracks',
    content_rowid = 'id'
);

CREATE TRIGGER IF NOT EXISTS tracks_ai AFTER INSERT ON tracks BEGIN
    INSERT INTO tracks_fts(rowid, title, artist, album)
    VALUES (new.id, new.title, new.artist, new.album);
END;

CREATE TRIGGER IF NOT EXISTS tracks_ad AFTER DELETE ON tracks BEGIN
    INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album)
    VALUES ('delete', old.id, old.title, old.artist, old.album);
END;

CREATE TRIGGER IF NOT EXISTS tracks_au AFTER UPDATE OF title, artist, album ON tracks BEGIN
    INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album)
    VALUES ('delete', old.id, old.title, old.artist, old.album);
    INSERT INTO tracks_fts(rowid, title, artist, album)
    VALUES (new.id, new.title, new.artist, new.album);
END;
"#;

/// v2：歌单 / 收藏 / 播放历史。
///
/// 都通过 `track_path` 关联 `tracks(path)`（该列有 UNIQUE 索引，可作外键目标），
/// `ON DELETE CASCADE` 保证曲目被清理时不留悬空引用。
///
/// - 歌单顺序按加入时间，手动排序在 v6 用 `position` 列接管；
/// - 歌单名忽略 ASCII 大小写唯一；
/// - 历史按曲目去重，累计 `play_count` 并记录最近播放时间。
const SCHEMA_V2: &str = r#"
CREATE TABLE IF NOT EXISTS playlists (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    name       TEXT    NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS playlists_name ON playlists(name COLLATE NOCASE);

CREATE TABLE IF NOT EXISTS playlist_items (
    playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
    track_path  TEXT    NOT NULL REFERENCES tracks(path) ON DELETE CASCADE,
    added_at    INTEGER NOT NULL,
    PRIMARY KEY (playlist_id, track_path)
);

CREATE INDEX IF NOT EXISTS playlist_items_track ON playlist_items(track_path);

CREATE TABLE IF NOT EXISTS favorites (
    track_path TEXT    NOT NULL PRIMARY KEY REFERENCES tracks(path) ON DELETE CASCADE,
    added_at   INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS play_history (
    track_path     TEXT    NOT NULL PRIMARY KEY REFERENCES tracks(path) ON DELETE CASCADE,
    last_played_at INTEGER NOT NULL,
    play_count     INTEGER NOT NULL DEFAULT 1
);

CREATE INDEX IF NOT EXISTS play_history_recent ON play_history(last_played_at DESC);
"#;

/// schema v4：听歌时长。
///
/// 按「曲目 × 本地日期」聚合，不记录每次播放，写放大可控；
/// `day` 是本地日期整数（如 `20261026`），热力图按它做范围扫描。
const SCHEMA_V4: &str = r#"
CREATE TABLE IF NOT EXISTS play_sessions (
    track_path TEXT    NOT NULL REFERENCES tracks(path) ON DELETE CASCADE,
    day        INTEGER NOT NULL,
    seconds    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (track_path, day)
);

CREATE INDEX IF NOT EXISTS play_sessions_day ON play_sessions(day DESC);
"#;

/// v7：被隐藏的曲目。
///
/// 「移除曲库」不再是真的删掉——记录搬到这里，下次扫描按路径跳过，
/// 否则删了又被扫描加回来，等于没删。元数据留快照，恢复时不用重新解析文件。
///
/// v8 起这张表不再使用：隐藏改成 `tracks.hidden` 标记位，见 [`migrate`]。
const SCHEMA_V7: &str = r#"
CREATE TABLE IF NOT EXISTS hidden_tracks (
    path          TEXT    PRIMARY KEY,
    title         TEXT    NOT NULL DEFAULT '',
    artist        TEXT    NOT NULL DEFAULT '',
    album         TEXT    NOT NULL DEFAULT '',
    duration_secs REAL    NOT NULL DEFAULT 0,
    hidden_at     INTEGER NOT NULL DEFAULT 0
);
"#;

/// v9：自定义艺术家 / 专辑封面。
///
/// 艺术家与专辑在库里都不是实体（由曲目聚合而来），所以这张表不挂外键，
/// 直接用「种类 + 名称 + 艺术家」做键。`artist` 对艺术家记录为空串——
/// 同一个艺术家若同时出现在两行，读的时候要取哪一行就成了运气问题。
///
/// 主键三元组而不是单列 key：`albumGroupKey` 用 `\u{0}` 连接艺术家与专辑，
/// 而 SQLite 的 TEXT 以 NUL 结尾，含 NUL 的键存进去会被截断，两位艺术家的
/// 同名专辑会撞成一行。拆成两列既避开这个坑，也方便直接查「这张专辑」。
const SCHEMA_V9: &str = r#"
CREATE TABLE IF NOT EXISTS cover_overrides (
    kind       TEXT    NOT NULL,
    name       TEXT    NOT NULL,
    artist     TEXT    NOT NULL DEFAULT '',
    path       TEXT    NOT NULL,
    updated_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (kind, name, artist)
);
"#;

/// schema v13：播放历史与终身统计拆开。
///
/// `play_history` 从「曲目累积表」收缩成「最近播放列表」，只留最近 100 首；
/// 累计播放次数搬到 `play_totals`——删历史只影响列表，排行榜与总览不受牵连。
const SCHEMA_V13: &str = r#"
CREATE TABLE IF NOT EXISTS play_totals (
    track_path     TEXT    NOT NULL PRIMARY KEY REFERENCES tracks(path) ON DELETE CASCADE,
    plays          INTEGER NOT NULL DEFAULT 0,
    last_played_at INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS play_totals_plays ON play_totals(plays DESC);
"#;

/// 依版本号升级库结构。老库（`user_version = 0`）可能已有表，需要逐列补。
fn migrate(conn: &mut Connection) -> anyhow::Result<()> {
    let version: i32 = conn.pragma_query_value(None, "user_version", |row| row.get(0))?;

    if version > SCHEMA_VERSION {
        bail!("曲库结构版本 {version} 高于当前程序支持的 {SCHEMA_VERSION}，请升级 Lamp Player");
    }

    if version >= SCHEMA_VERSION {
        return Ok(());
    }

    // 整段迁移放进一个事务：中途崩溃 / 断电整体回滚，不会留下「加了一半列、
    // 版本号还是旧的」半升级状态（那种库下次启动会重跑迁移，还会把升级前的
    // `.bak` 备份覆盖成半成品）。
    let tx = conn.transaction()?;

    if version < 1 {
        tx.execute_batch(SCHEMA_V1)?;
        // v1 之前建的库没有增量扫描需要的两列
        if !column_exists(&tx, "tracks", "file_mtime")? {
            tx.execute_batch(
                "ALTER TABLE tracks ADD COLUMN file_mtime INTEGER NOT NULL DEFAULT 0;",
            )?;
        }
        if !column_exists(&tx, "tracks", "file_size")? {
            tx.execute_batch(
                "ALTER TABLE tracks ADD COLUMN file_size INTEGER NOT NULL DEFAULT 0;",
            )?;
        }
        // 老库可能缺触发器或索引漂移，重建一次最省心（只发生在升级那一次）
        tx.execute_batch("INSERT INTO tracks_fts(tracks_fts) VALUES('rebuild');")?;
        tx.pragma_update(None, "user_version", 1)?;
    }

    if version < 2 {
        tx.execute_batch(SCHEMA_V2)?;
        tx.pragma_update(None, "user_version", 2)?;
    }

    if version < 3 {
        // v3：封面缓存路径。老库没有封面，把文件指纹清零，让下次扫描重新解析
        // 一遍（否则未变化的文件会被增量扫描跳过，封面永远补不上）。
        if !column_exists(&tx, "tracks", "cover_path")? {
            tx.execute_batch("ALTER TABLE tracks ADD COLUMN cover_path TEXT NOT NULL DEFAULT '';")?;
        }
        tx.execute_batch("UPDATE tracks SET file_mtime = 0, file_size = 0;")?;
        tx.pragma_update(None, "user_version", 3)?;
    }

    if version < 4 {
        tx.execute_batch(SCHEMA_V4)?;
        tx.pragma_update(None, "user_version", 4)?;
    }

    if version < 5 {
        // v5：ReplayGain 曲目增益。老库没有这个标签，清零即可；下次扫描会补。
        if !column_exists(&tx, "tracks", "replay_gain")? {
            tx.execute_batch("ALTER TABLE tracks ADD COLUMN replay_gain REAL NOT NULL DEFAULT 0;")?;
        }
        tx.pragma_update(None, "user_version", 5)?;
    }

    if version < 6 {
        // v6：歌单内手动排序。老库按原来的「加入时间 → rowid」回填一次 position，
        // 之后读写都认 position；added_at 只作为冲突时的兜底。
        //
        // 表可能不存在（早期库只建了 tracks），这时跳过即可，别让升级卡住。
        if table_exists(&tx, "playlist_items")? {
            if !column_exists(&tx, "playlist_items", "position")? {
                tx.execute_batch(
                    r#"
                    ALTER TABLE playlist_items
                        ADD COLUMN position INTEGER NOT NULL DEFAULT 0;
                    UPDATE playlist_items AS p
                       SET position = (
                           SELECT COUNT(*) - 1
                             FROM playlist_items AS x
                            WHERE x.playlist_id = p.playlist_id
                              AND (x.added_at < p.added_at
                                   OR (x.added_at = p.added_at AND x.rowid <= p.rowid))
                       );
                    "#,
                )?;
            }
            tx.execute_batch(
                "CREATE INDEX IF NOT EXISTS playlist_items_pos
                     ON playlist_items(playlist_id, position);",
            )?;
        }
        tx.pragma_update(None, "user_version", 6)?;
    }

    if version < 7 {
        tx.execute_batch(SCHEMA_V7)?;
        tx.pragma_update(None, "user_version", 7)?;
    }

    if version < 8 {
        // v8：隐藏从「搬走 + 删行」改成 `tracks.hidden` 标记位。
        //
        // v7 那套把元数据搬进 hidden_tracks、再从 tracks 删行，而歌单 / 收藏 /
        // 播放历史 / 听歌时长全部 `ON DELETE CASCADE` 挂在 tracks(path) 上：
        // 隐藏一首歌等于把它的用户数据一起删了，恢复只能还原一条空壳记录；
        // 正在播放的那首被隐藏后，连红心都点不动（写库时「曲目不在曲库」）。
        //
        // 现在行留着，只是打个标记：外键关系天然保住，恢复就是把标记翻回去。
        // 老库已隐藏的行还躺在 hidden_tracks 里，搬回 tracks 并置 hidden = 1；
        // 它们的关系数据在隐藏那一刻就被级联清了，找不回来（只能靠升级前的 .bak）。
        if !column_exists(&tx, "tracks", "hidden")? {
            tx.execute_batch("ALTER TABLE tracks ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;")?;
        }
        if !column_exists(&tx, "tracks", "hidden_at")? {
            tx.execute_batch(
                "ALTER TABLE tracks ADD COLUMN hidden_at INTEGER NOT NULL DEFAULT 0;",
            )?;
        }
        if table_exists(&tx, "hidden_tracks")? {
            // added_at 用隐藏时刻兜底：这些行的原入库时间早就随删行丢了
            tx.execute_batch(
                r#"
                INSERT INTO tracks
                    (path, title, artist, album, duration_secs, added_at, hidden, hidden_at)
                SELECT path, title, artist, album, duration_secs, hidden_at, 1, hidden_at
                  FROM hidden_tracks
                 WHERE true
                ON CONFLICT(path) DO UPDATE SET
                    hidden    = 1,
                    hidden_at = excluded.hidden_at;
                DROP TABLE hidden_tracks;
                "#,
            )?;
        }
        tx.execute_batch("CREATE INDEX IF NOT EXISTS tracks_hidden ON tracks(hidden);")?;
        tx.pragma_update(None, "user_version", 8)?;
    }

    if version < 9 {
        // v9：自定义封面。纯新增表，不碰既有数据；老库升级后所有封面的表现
        // 与升级前完全一致，直到有人手动指定一张。
        tx.execute_batch(SCHEMA_V9)?;
        tx.pragma_update(None, "user_version", 9)?;
    }

    if version < 10 {
        // v10：音质字段（码率 / 采样率 / 位深），供音乐库的音质分布统计用。
        // 老行的这几列是 0，而增量扫描按 mtime/size 命中会直接跳过它们，永远补不上，
        // 所以把指纹清零，让下次扫描重新解析一遍（与 v3 补封面的做法一致）。
        for (column, decl) in [
            ("audio_bitrate", "INTEGER NOT NULL DEFAULT 0"),
            ("sample_rate", "INTEGER NOT NULL DEFAULT 0"),
            ("bit_depth", "INTEGER NOT NULL DEFAULT 0"),
        ] {
            if !column_exists(&tx, "tracks", column)? {
                tx.execute_batch(&format!("ALTER TABLE tracks ADD COLUMN {column} {decl};"))?;
            }
        }
        tx.execute_batch("UPDATE tracks SET file_mtime = 0, file_size = 0;")?;
        tx.pragma_update(None, "user_version", 10)?;
    }

    if version < 11 {
        // v11：ReplayGain 的参考响度与峰值类型变成用户设置，曲库不能只存
        // 「某个 -18 LUFS 下的增益」。改存测量值：积分响度 + 采样峰值 + 真峰值，
        // 播放时按当前设置现算增益，改设置立刻生效、不用重跑整曲解码。
        //
        // 老行只有增益（标签值或按 -18 算的），这两组值留 0 = 未知：
        // 峰值未知就不做峰值限幅（与升级前一致），参考响度偏移仍然成立
        // （标签增益本身就是 -18 LUFS 参考下的结果）。
        for (column, decl) in [
            ("loudness_lufs", "REAL NOT NULL DEFAULT 0"),
            ("sample_peak", "REAL NOT NULL DEFAULT 0"),
            ("true_peak", "REAL NOT NULL DEFAULT 0"),
        ] {
            if !column_exists(&tx, "tracks", column)? {
                tx.execute_batch(&format!("ALTER TABLE tracks ADD COLUMN {column} {decl};"))?;
            }
        }
        tx.pragma_update(None, "user_version", 11)?;
    }

    if version < 12 {
        // v12：FTS 同步触发器从「任何列变了都重写」收窄到「只有索引列变了才重写」。
        //
        // `AFTER UPDATE` 不区分列，而 `hidden` / `hidden_at` / 响度测量值 /
        // 指纹这些列都不在索引里（过滤在查询侧 `WHERE t.hidden = 0`）：
        // 批量隐藏 N 首、全库补算 ReplayGain 都会白删白写 N 次全文索引。
        //
        // 触发器是 `CREATE TRIGGER IF NOT EXISTS` 建的，改定义不会自动生效，
        // 必须先 DROP 再按新的列谓词重建。
        tx.execute_batch(
            r#"
            DROP TRIGGER IF EXISTS tracks_au;
            CREATE TRIGGER tracks_au AFTER UPDATE OF title, artist, album ON tracks BEGIN
                INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album)
                VALUES ('delete', old.id, old.title, old.artist, old.album);
                INSERT INTO tracks_fts(rowid, title, artist, album)
                VALUES (new.id, new.title, new.artist, new.album);
            END;
            "#,
        )?;
        tx.pragma_update(None, "user_version", 12)?;
    }

    if version < 13 {
        // v13：统计与历史拆表（见 SCHEMA_V13）。老库的 `play_history` 是唯一的
        // 次数来源，先把次数搬进 `play_totals`，再把历史裁到最近 100 首；
        // `last_played_at = 0` 的行是旧版「清空历史」留下的，也在这里丢掉。
        tx.execute_batch(SCHEMA_V13)?;
        if table_exists(&tx, "play_history")? {
            tx.execute(
                r#"
                INSERT OR IGNORE INTO play_totals (track_path, plays, last_played_at)
                SELECT track_path, play_count, last_played_at FROM play_history
                "#,
                [],
            )?;
            tx.execute_batch(
                r#"
                DELETE FROM play_history
                 WHERE rowid NOT IN (
                    SELECT rowid FROM play_history
                     WHERE last_played_at > 0
                     ORDER BY last_played_at DESC, rowid DESC
                     LIMIT 100
                 );
                "#,
            )?;
        }
        tx.pragma_update(None, "user_version", 13)?;
    }

    tx.commit()?;
    Ok(())
}

/// 表是否存在：早期库里可能缺整张表，迁移要能跳过而不是报错
fn table_exists(conn: &Connection, table: &str) -> anyhow::Result<bool> {
    let count: i32 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?1",
        [table],
        |row| row.get(0),
    )?;
    Ok(count > 0)
}

fn column_exists(conn: &Connection, table: &str, column: &str) -> anyhow::Result<bool> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let name: String = row.get(1)?;
        if name.eq_ignore_ascii_case(column) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// FTS5 全文检索（歌名/歌手/专辑）。
///
/// 每个词都包成短语并做前缀匹配（`"周杰"*`），因此 `-`、`+`、`:`、引号
/// 等字符只会被当字面量，不会变成 FTS5 查询语法；空查询直接返回空列表。
pub fn search_tracks(query: String, limit: i32) -> anyhow::Result<Vec<Track>> {
    let limit = limit.clamp(1, 2000);
    let Some(fts_query) = fts_prefix_query(&query) else {
        return Ok(Vec::new());
    };

    let mut results = with_conn(|conn| {
        let mut stmt = conn.prepare_cached(
            r#"
            SELECT t.path, t.title, t.artist, t.album, t.duration_secs, t.track_num, t.added_at, t.cover_path, t.replay_gain,
                   t.file_size, t.audio_bitrate, t.sample_rate, t.bit_depth,
                   t.loudness_lufs, t.sample_peak, t.true_peak
            FROM tracks t
            JOIN tracks_fts f ON f.rowid = t.id
            WHERE t.hidden = 0 AND tracks_fts MATCH ?1
            ORDER BY bm25(tracks_fts), t.id
            LIMIT ?2
            "#,
        )?;
        let rows = stmt.query_map(params![fts_query, limit], row_to_track)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    })?;

    // FTS5 的 unicode61 不切分 CJK：「林间电台」整条是一个 token，
    // 所以「电台」这种词中间的子串用前缀查询永远搜不到。
    // 前缀没搜满时补一条子串匹配，命中结果按顺序追加在后面。
    if results.len() >= limit as usize {
        return Ok(results);
    }
    let extra = substring_search(&query, limit)?;
    let mut seen: HashSet<String> = results.iter().map(|track| track.path.clone()).collect();
    for track in extra {
        if seen.insert(track.path.clone()) {
            results.push(track);
            if results.len() >= limit as usize {
                break;
            }
        }
    }
    Ok(results)
}

/// 子串匹配兜底：补上 FTS 前缀查不到的情况（中文词中间、英文词中片段）。
///
/// 只扫 title / artist / album 的拼接串并用 `LIMIT` 截断，万级曲库也是毫秒级；
/// 多个词之间是 AND 关系，和搜索框的直觉一致。
fn substring_search(query: &str, limit: i32) -> anyhow::Result<Vec<Track>> {
    let terms: Vec<&str> = query
        .split_whitespace()
        .filter(|term| term.chars().any(char::is_alphanumeric))
        .collect();
    if terms.is_empty() {
        return Ok(Vec::new());
    }

    let fields = "(title || ' ' || COALESCE(artist, '') || ' ' || COALESCE(album, ''))";
    let mut sql = String::from(
        "SELECT path, title, artist, album, duration_secs, track_num, added_at, cover_path, replay_gain, \
         file_size, audio_bitrate, sample_rate, bit_depth, loudness_lufs, sample_peak, true_peak \
         FROM tracks WHERE hidden = 0 AND ",
    );
    for index in 0..terms.len() {
        if index > 0 {
            sql.push_str(" AND ");
        }
        sql.push_str(&format!("{fields} LIKE ?{} ESCAPE '\\'", index + 1));
    }
    sql.push_str(&format!(
        " ORDER BY title, artist, id LIMIT ?{}",
        terms.len() + 1
    ));

    let patterns: Vec<String> = terms
        .iter()
        .map(|term| format!("%{}%", escape_like(term)))
        .collect();

    with_conn(|conn| {
        let mut stmt = conn.prepare_cached(&sql)?;
        let mut values: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(patterns.len() + 1);
        for pattern in &patterns {
            values.push(pattern);
        }
        values.push(&limit);
        let rows = stmt.query_map(rusqlite::params_from_iter(values), row_to_track)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    })
}

/// 转义 LIKE 的通配符，否则用户输入的 `%` / `_` 会变成通配符
fn escape_like(text: &str) -> String {
    let mut escaped = String::with_capacity(text.len());
    for ch in text.chars() {
        if matches!(ch, '%' | '_' | '\\') {
            escaped.push('\\');
        }
        escaped.push(ch);
    }
    escaped
}

/// 把用户输入转成 FTS5 前缀查询；没有任何可检索词时返回 `None`。
fn fts_prefix_query(query: &str) -> Option<String> {
    let terms: Vec<String> = query
        .split_whitespace()
        .map(|term| term.replace('"', ""))
        .filter(|term| term.chars().any(char::is_alphanumeric))
        .map(|term| format!("\"{term}\"*"))
        .collect();
    (!terms.is_empty()).then(|| terms.join(" "))
}

/// 全量曲库（按歌手、专辑、曲号排序）
pub fn all_tracks() -> anyhow::Result<Vec<Track>> {
    with_conn(|conn| {
        let mut stmt = conn.prepare_cached(
            r#"
            SELECT path, title, artist, album, duration_secs, track_num, added_at, cover_path, replay_gain,
                   file_size, audio_bitrate, sample_rate, bit_depth,
                   loudness_lufs, sample_peak, true_peak
            FROM tracks
            WHERE hidden = 0
            ORDER BY artist, album, track_num, title
            "#,
        )?;
        let rows = stmt.query_map([], row_to_track)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    })
}

/// 批量写入/更新（按 path 去重），整个批次在一个事务里完成。
///
/// 不携带文件指纹的 mtime，因此不会覆盖扫描记录里的增量信息；
/// `file_size` 与音质三列（码率 / 采样率 / 位深）传 0 表示「调用方没带」，
/// 保留库里已有的值——写标签、换封面这类操作构造的 `Track` 不必逐列填全。
pub fn upsert_tracks(tracks: Vec<Track>) -> anyhow::Result<i32> {
    if tracks.is_empty() {
        return Ok(0);
    }
    let paths: Vec<&str> = tracks.iter().map(|t| t.path.as_str()).collect();

    with_conn(|conn| {
        let tx = conn.transaction()?;
        reconcile_paths(&tx, &paths)?;
        {
            let mut stmt = tx.prepare_cached(
                r#"
                INSERT INTO tracks
                    (path, title, artist, album, duration_secs, track_num, added_at, cover_path, replay_gain,
                     file_size, audio_bitrate, sample_rate, bit_depth)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, COALESCE(?8, ''), ?9, ?10, ?11, ?12, ?13)
                ON CONFLICT(path) DO UPDATE SET
                    title         = excluded.title,
                    artist        = excluded.artist,
                    album         = excluded.album,
                    duration_secs = excluded.duration_secs,
                    track_num     = excluded.track_num,
                    cover_path    = COALESCE(?8, tracks.cover_path),
                    -- 0 表示「文件里没有标签」：此时保留库里已有的增益，
                    -- 那可能是上次现场分析算出来的，重扫不该把它抹掉
                    replay_gain   = CASE
                        WHEN excluded.replay_gain <> 0 THEN excluded.replay_gain
                        ELSE tracks.replay_gain
                    END,
                    -- 音质字段同理：调用方没带（0）就保留库里已有的值
                    file_size     = CASE
                        WHEN excluded.file_size <> 0 THEN excluded.file_size
                        ELSE tracks.file_size
                    END,
                    audio_bitrate = CASE
                        WHEN excluded.audio_bitrate <> 0 THEN excluded.audio_bitrate
                        ELSE tracks.audio_bitrate
                    END,
                    sample_rate   = CASE
                        WHEN excluded.sample_rate <> 0 THEN excluded.sample_rate
                        ELSE tracks.sample_rate
                    END,
                    bit_depth     = CASE
                        WHEN excluded.bit_depth <> 0 THEN excluded.bit_depth
                        ELSE tracks.bit_depth
                    END
                "#,
            )?;
            for t in &tracks {
                stmt.execute(params![
                    t.path,
                    t.title,
                    t.artist.as_deref().unwrap_or(""),
                    t.album.as_deref().unwrap_or(""),
                    t.duration_secs,
                    t.track_num.unwrap_or(0),
                    t.added_at,
                    t.cover_path,
                    t.replay_gain,
                    t.file_size,
                    t.audio_bitrate,
                    t.sample_rate,
                    t.bit_depth
                ])?;
            }
        }
        tx.commit()?;
        Ok(tracks.len() as i32)
    })
}

/// 扫描链路专用写入：额外记录文件指纹，供下次增量扫描比对。
///
/// 路径归一化处理同 [`upsert_tracks`]。
pub(crate) fn upsert_scanned(items: &[ScannedTrack]) -> anyhow::Result<i32> {
    if items.is_empty() {
        return Ok(0);
    }
    let paths: Vec<&str> = items.iter().map(|item| item.track.path.as_str()).collect();

    with_conn(|conn| {
        let tx = conn.transaction()?;
        reconcile_paths(&tx, &paths)?;
        {
            let mut stmt = tx.prepare_cached(
                r#"
                INSERT INTO tracks
                    (path, title, artist, album, duration_secs, track_num, added_at, file_mtime, file_size,
                     cover_path, replay_gain, audio_bitrate, sample_rate, bit_depth)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, COALESCE(?10, ''), ?11, ?12, ?13, ?14)
                ON CONFLICT(path) DO UPDATE SET
                    title         = excluded.title,
                    artist        = excluded.artist,
                    album         = excluded.album,
                    duration_secs = excluded.duration_secs,
                    track_num     = excluded.track_num,
                    file_mtime    = excluded.file_mtime,
                    file_size     = excluded.file_size,
                    -- 重新解析失败（文件损坏、插件临时不可用）时不要把已有封面抹掉
                    cover_path    = CASE
                        WHEN excluded.cover_path <> '' THEN excluded.cover_path
                        ELSE tracks.cover_path
                    END,
                    -- 同上：文件没有标签时保留库里的增益（可能是现场分析算出的）
                    replay_gain   = CASE
                        WHEN excluded.replay_gain <> 0 THEN excluded.replay_gain
                        ELSE tracks.replay_gain
                    END,
                    -- 解析不出版本信息时（0）保留旧值，别把上次的结果清掉
                    audio_bitrate = CASE
                        WHEN excluded.audio_bitrate <> 0 THEN excluded.audio_bitrate
                        ELSE tracks.audio_bitrate
                    END,
                    sample_rate   = CASE
                        WHEN excluded.sample_rate <> 0 THEN excluded.sample_rate
                        ELSE tracks.sample_rate
                    END,
                    bit_depth     = CASE
                        WHEN excluded.bit_depth <> 0 THEN excluded.bit_depth
                        ELSE tracks.bit_depth
                    END
                "#,
            )?;
            for item in items {
                let t = &item.track;
                stmt.execute(params![
                    t.path,
                    t.title,
                    t.artist.as_deref().unwrap_or(""),
                    t.album.as_deref().unwrap_or(""),
                    t.duration_secs,
                    t.track_num.unwrap_or(0),
                    t.added_at,
                    item.mtime_ns,
                    item.size,
                    t.cover_path,
                    t.replay_gain,
                    t.audio_bitrate,
                    t.sample_rate,
                    t.bit_depth
                ])?;
            }
        }
        tx.commit()?;
        Ok(items.len() as i32)
    })
}

/// 把现场分析出的响度与峰值写回曲库，下次起播直接按当前设置算增益。
///
/// 与标签的 `replay_gain` 分开存：标签只有增益（隐含 -18 LUFS 参考、没有峰值），
/// 这三个测量值才是「换参考响度 / 换峰值类型立刻生效」的依据。
/// 写不进去（库没打开、曲目还没入库）只影响「下次还要再算一遍」，
/// 调用方按尽力而为处理。
pub(crate) fn store_loudness(
    path: &str,
    loudness_lufs: f64,
    sample_peak: f64,
    true_peak: f64,
) -> anyhow::Result<()> {
    if !loudness_lufs.is_finite() || !sample_peak.is_finite() || !true_peak.is_finite() {
        return Ok(());
    }
    with_conn(|conn| {
        conn.execute(
            "UPDATE tracks SET loudness_lufs = ?2, sample_peak = ?3, true_peak = ?4 WHERE path = ?1",
            params![path, loudness_lufs, sample_peak, true_peak],
        )?;
        Ok(())
    })
}

/// 已入库文件的指纹（path → (mtime_ns, size)），供扫描时跳过未变文件。
///
/// **隐藏曲目也要带上**：它们仍在 `tracks` 里，扫描会照常遍历到这些文件；
/// 指纹缺了就会被判成「新文件」重新解析一遍（标签 + 抽封面），每次扫描都白干。
pub(crate) fn file_signatures() -> anyhow::Result<HashMap<String, (i64, i64)>> {
    with_conn(|conn| {
        let mut stmt = conn.prepare_cached(
            "SELECT path, file_mtime, file_size FROM tracks WHERE file_mtime > 0",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, i64>(2)?,
            ))
        })?;
        let mut map = HashMap::new();
        for row in rows {
            let (path, mtime, size) = row?;
            // key 归一化，配合 scanner::path_key 的同口径比对
            map.insert(path_key(&path), (mtime, size));
        }
        Ok(map)
    })
}

/// 至少要有这么多曲目才启用「删除比例」保护（小库删几首是正常的）
const PRUNE_GUARD_MIN_TOTAL: usize = 10;

/// 一次清理超过这个比例就判定为「整块盘不可达」，拒绝删除
const PRUNE_GUARD_MAX_RATIO: f64 = 0.5;

/// 文件是否确实不存在。
///
/// `Path::exists()` 把「权限不足 / 共享断连 / IO 错误」也一并当成不存在，
/// 曲库不足 [`PRUNE_GUARD_MIN_TOTAL`] 首时删除比例保护不生效，会误删整批记录。
/// 这里只认 `NotFound`；其它错误按「还在」处理，宁可少删也不删错。
fn file_missing(path: &str) -> bool {
    match fs::metadata(path) {
        Ok(_) => false,
        Err(error) => error.kind() == std::io::ErrorKind::NotFound,
    }
}

/// 曲目路径所在的卷根（`E:/Music/a.mp3` → `E:/`，UNC → `//server/share`）。///
/// 用于判断「同一块盘的其它文件是否还在」：盘没挂载时整卷文件都 `exists()==false`，
/// 直接按缺失删除会把歌单/收藏/历史级联清空。
fn volume_root(path: &str) -> Option<String> {
    use std::path::Component;
    let mut components = Path::new(path).components();
    match components.next() {
        Some(Component::Prefix(prefix)) => {
            let mut root = prefix.as_os_str().to_string_lossy().to_string();
            if !root.ends_with(std::path::MAIN_SEPARATOR) {
                root.push(std::path::MAIN_SEPARATOR);
            }
            Some(root)
        }
        Some(Component::RootDir) => Some(std::path::MAIN_SEPARATOR.to_string()),
        _ => None,
    }
}

/// 已有封面路径指向的文件是否还在；不在就返回这些曲目的 path。
///
/// 封面缓存被清理、曲库搬家后，文件本身没变（mtime/size 一致）会被增量扫描
/// 跳过，封面就永远不会重新提取。扫描前先把这些曲目的指纹抹掉，强制重解析。
pub(crate) fn tracks_with_missing_covers() -> anyhow::Result<Vec<String>> {
    let rows: Vec<(String, String)> = with_conn(|conn| {
        let mut stmt =
            conn.prepare_cached("SELECT path, cover_path FROM tracks WHERE cover_path <> ''")?;
        let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    })?;
    // 与 `prune_missing_tracks` 同口径：只认「确实不存在」。
    // `Path::exists()` 把权限不足 / 杀软锁文件也当成不存在，一次扫描就会把
    // 这批曲目的指纹全清零、整批重新解析（这批正是有封面的那些）。
    Ok(collect_missing_covers(rows, &mut file_missing))
}

/// 从 (path, cover_path) 行里挑出封面文件确实不在的那些 path。
///
/// 按封面路径去重后再查盘：一张专辑封面通常被二十首共用，逐个 `metadata`
/// 等于「一首开一次文件」。10k 曲库实测这段 2.4 s，去重后按封面数算
/// （几百次）降到几十毫秒——每次扫描都要走这里，不能按曲目数花钱。
fn collect_missing_covers(
    rows: Vec<(String, String)>,
    is_missing: &mut dyn FnMut(&str) -> bool,
) -> Vec<String> {
    let mut decided: HashMap<String, bool> = HashMap::new();
    let mut out = Vec::new();
    for (path, cover) in rows {
        let missing = *decided
            .entry(cover)
            .or_insert_with_key(|cover| is_missing(cover));
        if missing {
            out.push(path);
        }
    }
    out
}

/// 清理已不存在的文件记录，返回删除数。
///
/// 磁盘检查在锁外完成，避免网络盘/大曲库把其它查询一起卡住；删除在单事务里。
///
/// 两道防护，避免「移动硬盘/网络盘没挂载」时把整个曲库删空（`delete_tracks`
/// 会级联清掉歌单、收藏、播放历史）：
/// 1. **卷根可达性**：某块盘的根目录都读不到时，该卷下的曲目一律不算缺失；
/// 2. **删除比例**：一次要删超过一半（且总数 ≥ 10）时判定为异常，直接报错不动库。
pub fn prune_missing_tracks() -> anyhow::Result<i32> {
    let rows: Vec<(i64, String)> = with_conn(|conn| {
        let mut stmt = conn.prepare_cached("SELECT id, path FROM tracks")?;
        let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    })?;

    let total = rows.len();
    let mut reachable: HashMap<String, bool> = HashMap::new();
    let mut missing: Vec<i64> = Vec::new();
    let mut skipped_volumes: HashSet<String> = HashSet::new();
    for (id, path) in &rows {
        // 只有「确实不存在」才算缺失：权限不足、共享断连、IO 错误都会被
        // `Path::exists()` 判成 false，那会误删整批记录（连带级联清收藏 / 歌单 / 历史）
        if !file_missing(path) {
            continue;
        }
        let Some(root) = volume_root(path) else {
            missing.push(*id);
            continue;
        };
        let ok = *reachable
            .entry(root.clone())
            .or_insert_with(|| Path::new(&root).exists());
        if ok {
            missing.push(*id);
        } else {
            skipped_volumes.insert(root);
        }
    }

    if !skipped_volumes.is_empty() {
        // 卷不可达：整体跳过这部分，只清理确认可达的盘上真正消失的文件
        let mut list: Vec<String> = skipped_volumes.into_iter().collect();
        list.sort();
        eprintln!(
            "prune_missing_tracks: 跳过不可达的卷 {}（疑似未挂载）",
            list.join(", ")
        );
    }

    if total >= PRUNE_GUARD_MIN_TOTAL && missing.len() as f64 > total as f64 * PRUNE_GUARD_MAX_RATIO
    {
        bail!(
            "检测到 {} / {} 首曲目同时缺失，疑似磁盘未挂载或权限异常，已跳过清理",
            missing.len(),
            total
        );
    }

    let deleted = delete_tracks(&missing)?;
    if deleted > 0 {
        let _ = prune_unused_covers();
    }
    Ok(deleted)
}

/// 清理某个目录下「本次扫描没看到」的记录（文件被删除/移走），返回删除数。
///
/// 比较基于 [`path_key`] 归一化后的 key：Windows 下库里的历史路径与本次扫描
/// 传入的目录只在大小写/斜杠上不同时，也要能清到，且边界要用分隔符挡住
/// 「`E:\Music` 误匹配 `E:\Music2`」这种情况。
///
/// 两道护栏和 [`prune_missing_tracks`] 同源：该目录下已有至少
/// [`PRUNE_GUARD_MIN_TOTAL`] 首记录，而本次一个文件都没扫到、或缺失比例超过
/// [`PRUNE_GUARD_MAX_RATIO`] 时，判为「目录被搬空 / 盘不可达」并返回错误，
/// 不删任何记录。删除会级联清掉收藏 / 歌单 / 历史，且没有回退点。
pub(crate) fn prune_tracks_under(folder: &Path, seen: &HashSet<String>) -> anyhow::Result<i32> {
    let folder_key = path_key(&folder.to_string_lossy());
    let prefix = folder_prefix(&folder_key, std::path::MAIN_SEPARATOR);

    let rows: Vec<(i64, String)> = with_conn(|conn| {
        let mut stmt = conn.prepare_cached("SELECT id, path FROM tracks")?;
        let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    })?;

    // 分母只用这个目录下的行，不能用全库：「用户真的删了某目录一半文件」
    // 在全库口径下会被当成磁盘异常拦死，而目录口径仍能挡住整块盘搬空。
    let mut under = 0usize;
    let mut stale: Vec<i64> = Vec::new();
    for (id, path) in rows {
        let key = path_key(&path);
        if !key.starts_with(&prefix) {
            continue;
        }
        under += 1;
        if !seen.contains(&key) {
            stale.push(id);
        }
    }

    // 空目录 / 大面积缺失先停手。`scan_folder` 的 `walk_errors == 0` 只挡住
    // 「读不到」，挡不住「目录还在但被搬空 / 挂载成了空壳」——那会把整个目录
    // 的记录连同收藏 / 歌单 / 历史一起硬删，而且没有回退点。
    //
    // 阈值与 [`prune_missing_tracks`] 一致：小库删几首是正常操作，不足
    // [`PRUNE_GUARD_MIN_TOTAL`] 首时不做比例保护，否则「删掉一个小文件夹里的
    // 最后一首」也会被当成磁盘异常拦下来。
    if under >= PRUNE_GUARD_MIN_TOTAL && seen.is_empty() {
        bail!(
            "目录 {} 下本次没有扫到任何音频文件，却已有 {under} 首记录，已跳过清理",
            folder.display()
        );
    }
    if under >= PRUNE_GUARD_MIN_TOTAL && stale.len() as f64 > under as f64 * PRUNE_GUARD_MAX_RATIO {
        bail!(
            "目录 {} 下 {} / {} 首曲目同时缺失，疑似目录被搬空或磁盘异常，已跳过清理",
            folder.display(),
            stale.len(),
            under
        );
    }

    let deleted = delete_tracks(&stale)?;
    if deleted > 0 {
        let _ = prune_unused_covers();
    }
    Ok(deleted)
}

/// 目录前缀：去掉末尾分隔符后统一补一个分隔符，
/// 既能匹配子文件，又挡住「`E:\Music` 误匹配 `E:\Music2`」。
///
/// `sep` 必须传 [`std::path::MAIN_SEPARATOR`]：`path_key` 在 Windows 下会把 `/`
/// 归一成 `\`，在其它平台保持 `/`；写死反斜杠会让非 Windows 的前缀永远失配。
fn folder_prefix(folder_key: &str, sep: char) -> String {
    let trimmed = folder_key.trim_end_matches(sep);
    format!("{trimmed}{sep}")
}

/// 合并「同一文件、不同字面路径」的历史行（大小写、`/` 与 `\` 差异）。
///
/// `path UNIQUE` 是按字节比较的：Windows 上老记录可能存成 `e:/music/a.mp3`，
/// 本次扫描写入的是 canonicalize 后的 `E:\Music\a.mp3`，不处理就会留下两条。
/// 这里一次读出库里的行（每批只扫一次，不是每首歌一次），按 [`path_key`]
/// 找到本批次涉及的孪生行。不能直接删旧行：歌单、收藏、历史都通过
/// `track_path` 外键级联到 `tracks`，直接删会把用户数据一起清掉。
/// 因此先把旧路径的引用迁移到新路径（歌单/收藏去重，历史合并播放次数），
/// 再删旧行；字面完全一致的行保留，交给 `ON CONFLICT(path)` 原地更新。
fn reconcile_paths(tx: &rusqlite::Transaction<'_>, paths: &[&str]) -> anyhow::Result<()> {
    let targets: HashMap<String, &str> = paths.iter().map(|path| (path_key(path), *path)).collect();
    if targets.is_empty() {
        return Ok(());
    }

    let stale: Vec<(String, String)> = {
        let mut stmt = tx.prepare_cached("SELECT path FROM tracks")?;
        let mut rows = stmt.query([])?;
        let mut stale = Vec::new();
        while let Some(row) = rows.next()? {
            let path: String = row.get(0)?;
            if let Some(target) = targets.get(&path_key(&path)) {
                if path.as_str() != *target {
                    stale.push((path, (*target).to_string()));
                }
            }
        }
        stale
    };

    for (old_path, target_path) in stale {
        merge_track_path(tx, &old_path, &target_path)?;
    }
    Ok(())
}

/// 把 `old_path` 的曲目和用户数据迁移到 `target_path`。
///
/// 先保证目标曲目行存在（复制旧行，保留 `added_at`），再迁移歌单/收藏/历史，
/// 最后删除旧行。调用方必须已在事务中，且 `old_path != target_path`。
fn merge_track_path(
    tx: &rusqlite::Transaction<'_>,
    old_path: &str,
    target_path: &str,
) -> anyhow::Result<()> {
    let target_exists: i64 = tx.query_row(
        "SELECT COUNT(*) FROM tracks WHERE path = ?1",
        [target_path],
        |row| row.get(0),
    )?;

    if target_exists == 0 {
        // 目标行可能尚未由本次 upsert 插入；先复制旧行，外键才允许挂引用。
        // 音质四列（大小 / 码率 / 采样率 / 位深）一起带走：漏掉的话换路径后
        // 评级会掉回「其他」，而下次扫描如果要按指纹命中，这三列不会补回来。
        // ReplayGain 的测量值同理：换路径不该把分析结果丢掉、逼着重算一遍。
        let copied = tx.execute(
            r#"
            INSERT INTO tracks
                (path, title, artist, album, duration_secs, track_num, added_at, file_mtime, file_size, audio_bitrate, sample_rate, bit_depth, cover_path, replay_gain, loudness_lufs, sample_peak, true_peak, hidden, hidden_at)
            SELECT ?1, title, artist, album, duration_secs, track_num, added_at, file_mtime, file_size, audio_bitrate, sample_rate, bit_depth, cover_path, replay_gain, loudness_lufs, sample_peak, true_peak, hidden, hidden_at
            FROM tracks
            WHERE path = ?2
            "#,
            params![target_path, old_path],
        )?;
        if copied == 0 {
            return Ok(());
        }
    }

    // 收藏：目标已有则保留目标的加入时间，只清掉旧路径。
    tx.execute(
        r#"
        INSERT OR IGNORE INTO favorites (track_path, added_at)
        SELECT ?1, added_at FROM favorites WHERE track_path = ?2
        "#,
        params![target_path, old_path],
    )?;
    tx.execute("DELETE FROM favorites WHERE track_path = ?1", [old_path])?;

    // 歌单：同一歌单里已经存在目标曲目时去重，否则把旧条目迁过去。
    tx.execute(
        r#"
        INSERT OR IGNORE INTO playlist_items (playlist_id, track_path, added_at, position)
        SELECT playlist_id, ?1, added_at, position FROM playlist_items WHERE track_path = ?2
        "#,
        params![target_path, old_path],
    )?;
    tx.execute(
        "DELETE FROM playlist_items WHERE track_path = ?1",
        [old_path],
    )?;

    // 历史：按曲目去重，保留较新的播放时间（次数已搬到 play_totals）。
    tx.execute(
        r#"
        INSERT INTO play_history (track_path, last_played_at, play_count)
        SELECT ?1, last_played_at, play_count FROM play_history WHERE track_path = ?2
        ON CONFLICT(track_path) DO UPDATE SET
            last_played_at = max(play_history.last_played_at, excluded.last_played_at),
            play_count     = play_history.play_count + excluded.play_count
        "#,
        params![target_path, old_path],
    )?;
    tx.execute("DELETE FROM play_history WHERE track_path = ?1", [old_path])?;

    // 终身次数：与历史分开，合并时要相加而不是二选一。
    tx.execute(
        r#"
        INSERT INTO play_totals (track_path, plays, last_played_at)
        SELECT ?1, plays, last_played_at FROM play_totals WHERE track_path = ?2
        ON CONFLICT(track_path) DO UPDATE SET
            plays          = play_totals.plays + excluded.plays,
            last_played_at = max(play_totals.last_played_at, excluded.last_played_at)
        "#,
        params![target_path, old_path],
    )?;
    tx.execute("DELETE FROM play_totals WHERE track_path = ?1", [old_path])?;

    // 听歌时长：按「曲目 × 日」聚合，同一天两边都有记录时要相加而不是二选一。
    // 漏了这张表，合并一次就把旧路径那一截时长连同热力图一起级联删掉。
    tx.execute(
        r#"
        INSERT INTO play_sessions (track_path, day, seconds)
        SELECT ?1, day, seconds FROM play_sessions WHERE track_path = ?2
        ON CONFLICT(track_path, day) DO UPDATE SET
            seconds = play_sessions.seconds + excluded.seconds
        "#,
        params![target_path, old_path],
    )?;
    tx.execute(
        "DELETE FROM play_sessions WHERE track_path = ?1",
        [old_path],
    )?;

    tx.execute("DELETE FROM tracks WHERE path = ?1", [old_path])?;
    Ok(())
}

/// 被隐藏的曲目：还在曲库里（收藏、歌单、播放历史都保留），只是列表里不显示。
pub struct HiddenTrack {
    pub path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration_secs: f64,
    /// 封面缓存路径（空字符串表示没有封面），列表里和普通曲目一样显示
    pub cover_path: String,
    /// 隐藏时刻（Unix 秒），用于列表排序
    pub hidden_at: i64,
}

fn now_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| i64::try_from(elapsed.as_secs()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

/// 隐藏曲目：只把 `tracks.hidden` 置位，行留在库里。
///
/// 与 `remove_tracks`（真删行）的区别是**记得住**：下次扫描不会又加回来，
/// 而且收藏 / 歌单 / 播放历史 / 听歌时长都挂在 `tracks(path)` 外键上，
/// 删行会被级联清空——隐藏不动行，这些用户数据原样保留，恢复时不用重建。
pub fn hide_tracks(paths: Vec<String>) -> anyhow::Result<i32> {
    if paths.is_empty() {
        return Ok(0);
    }
    let keys: HashSet<String> = paths.iter().map(|path| path_key(path)).collect();
    let hidden_at = now_secs();

    with_conn(|conn| {
        // 先按字面精确查（走 path 上的 UNIQUE 索引，命中最常见的调用），
        // 没命中的再退回 `path_key` 归一化比较——那一步要读全表，
        // 万首曲库时会在库锁里多待几十毫秒。
        let mut targets: Vec<String> = Vec::new();
        let mut missed = 0;
        for path in paths.iter().filter(|path| !path.is_empty()) {
            let hit: Option<String> = conn
                .query_row(
                    "SELECT path FROM tracks WHERE path = ?1 AND hidden = 0",
                    [path],
                    |row| row.get(0),
                )
                .ok();
            match hit {
                Some(found) => targets.push(found),
                None => missed += 1,
            }
        }
        if missed > 0 {
            let mut stmt = conn.prepare_cached("SELECT path FROM tracks WHERE hidden = 0")?;
            let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
            for row in rows {
                let path = row?;
                if targets.contains(&path) {
                    continue;
                }
                if keys.contains(&path_key(&path)) {
                    targets.push(path);
                }
            }
        }

        if targets.is_empty() {
            return Ok(0);
        }

        let tx = conn.transaction()?;
        let mut count = 0;
        for path in &targets {
            count += tx.execute(
                "UPDATE tracks SET hidden = 1, hidden_at = ?2 WHERE path = ?1",
                params![path, hidden_at],
            )?;
        }
        tx.commit()?;
        Ok(i32::try_from(count).unwrap_or(i32::MAX))
    })
}

/// 被隐藏的曲目列表（最近隐藏的在前）
pub fn hidden_tracks() -> anyhow::Result<Vec<HiddenTrack>> {
    with_conn(|conn| {
        let mut stmt = conn.prepare(
            "SELECT path, title, artist, album, duration_secs, cover_path, hidden_at
               FROM tracks
              WHERE hidden = 1
              ORDER BY hidden_at DESC, path",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(HiddenTrack {
                path: row.get(0)?,
                title: row.get(1)?,
                artist: row.get(2)?,
                album: row.get(3)?,
                duration_secs: row.get(4)?,
                cover_path: row.get(5)?,
                hidden_at: row.get(6)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    })
}

/// 恢复隐藏：把标记翻回去。
///
/// 行一直在库里，元数据、封面、文件指纹、收藏 / 歌单 / 历史都是原样，
/// 所以恢复之后立刻就能播放，也不需要在下次扫描时重新解析。
pub fn unhide_tracks(paths: Vec<String>) -> anyhow::Result<i32> {
    if paths.is_empty() {
        return Ok(0);
    }
    let keys: HashSet<String> = paths.iter().map(|path| path_key(path)).collect();

    with_conn(|conn| {
        let targets: Vec<String> = {
            let mut stmt = conn.prepare_cached("SELECT path FROM tracks WHERE hidden = 1")?;
            let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
            let mut found = Vec::new();
            for row in rows {
                let path = row?;
                if keys.contains(&path_key(&path)) {
                    found.push(path);
                }
            }
            found
        };

        if targets.is_empty() {
            return Ok(0);
        }

        let tx = conn.transaction()?;
        let mut count = 0;
        for path in &targets {
            count += tx.execute(
                "UPDATE tracks SET hidden = 0, hidden_at = 0 WHERE path = ?1",
                params![path],
            )?;
        }
        tx.commit()?;
        Ok(i32::try_from(count).unwrap_or(i32::MAX))
    })
}

/// 仅供集成测试读取隐藏集合（生产代码走 [`hidden_path_keys`]）
#[flutter_rust_bridge::frb(ignore)]
pub fn hidden_path_keys_for_test() -> anyhow::Result<HashSet<String>> {
    hidden_path_keys()
}

/// 被隐藏曲目的路径集合（`path_key` 归一化）
pub(crate) fn hidden_path_keys() -> anyhow::Result<HashSet<String>> {
    with_conn(|conn| {
        let mut stmt = conn.prepare_cached("SELECT path FROM tracks WHERE hidden = 1")?;
        let rows = stmt.query_map([], |row| row.get::<_, String>(0))?;
        let mut keys = HashSet::new();
        for row in rows {
            keys.insert(path_key(&row?));
        }
        Ok(keys)
    })
}

/// 按路径批量删除曲库记录，返回实际删除数。
///
/// 只删数据库里的记录，不动磁盘上的音频文件；歌单 / 收藏 / 播放历史通过外键
/// 级联清理。匹配用 [`path_key`] 归一化，调用方传大小写 / 分隔符变体也能删到
/// （否则会「删 0 条且不报错」）。
///
/// 界面上的「隐藏歌曲」不走这里（见 [`hide_tracks`]）：这条路径删掉的行
/// 下次扫描会重新加回来，且会连带清掉用户数据。
pub fn remove_tracks(paths: Vec<String>) -> anyhow::Result<i32> {
    if paths.is_empty() {
        return Ok(0);
    }
    let keys: HashSet<String> = paths.iter().map(|path| path_key(path)).collect();

    // path_key 是 Rust 侧算的，SQL 里没有同款函数：先取 (id, path) 再在内存里筛
    let ids: Vec<i64> = with_conn(|conn| {
        let mut stmt = conn.prepare_cached("SELECT id, path FROM tracks")?;
        let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get::<_, String>(1)?)))?;
        let rows = rows.collect::<Result<Vec<(i64, String)>, _>>()?;
        Ok(rows
            .into_iter()
            .filter(|(_, path)| keys.contains(&path_key(path)))
            .map(|(id, _)| id)
            .collect::<Vec<i64>>())
    })?;

    let deleted = delete_tracks(&ids)?;
    if deleted > 0 {
        // 曲目一删，它们的封面就没人引用了；不顺手回收的话 covers/ 会一直留到下次扫描
        let _ = prune_unused_covers();
    }
    Ok(deleted)
}

/// 按 id 批量删除，返回删除数。
///
/// 一条 `DELETE ... WHERE id IN (...)` 比逐条执行快一个数量级；SQLite 的变量
/// 数量有上限（默认 999），所以按 500 个一批分开执行。
fn delete_tracks(ids: &[i64]) -> anyhow::Result<i32> {
    if ids.is_empty() {
        return Ok(0);
    }

    let mut deleted = 0usize;
    with_conn(|conn| {
        let tx = conn.transaction()?;
        {
            for chunk in ids.chunks(500) {
                let placeholders = std::iter::repeat_n("?", chunk.len())
                    .collect::<Vec<_>>()
                    .join(",");
                let sql = format!("DELETE FROM tracks WHERE id IN ({placeholders})");
                let mut stmt = tx.prepare(&sql)?;
                let params: Vec<&dyn rusqlite::ToSql> =
                    chunk.iter().map(|id| id as &dyn rusqlite::ToSql).collect();
                deleted += stmt.execute(rusqlite::params_from_iter(params))?;
            }
        }
        tx.commit()?;
        Ok(())
    })?;
    Ok(deleted as i32)
}

pub(crate) fn row_to_track(row: &Row) -> rusqlite::Result<Track> {
    Ok(Track {
        path: row.get(0)?,
        title: row.get(1)?,
        artist: some_if_not_empty(row.get::<_, String>(2)?),
        album: some_if_not_empty(row.get::<_, String>(3)?),
        duration_secs: row.get(4)?,
        track_num: Some(row.get::<_, i32>(5)?).filter(|n| *n > 0),
        added_at: row.get(6)?,
        cover_path: some_if_not_empty(row.get::<_, String>(7)?),
        replay_gain: row.get(8)?,
        file_size: row.get(9)?,
        audio_bitrate: row.get(10)?,
        sample_rate: row.get(11)?,
        bit_depth: row.get(12)?,
        loudness_lufs: row.get(13)?,
        sample_peak: row.get(14)?,
        true_peak: row.get(15)?,
    })
}

fn some_if_not_empty(s: String) -> Option<String> {
    (!s.is_empty()).then_some(s)
}

#[cfg(test)]
mod tests {
    use super::{collect_missing_covers, folder_prefix, merge_track_path};
    use rusqlite::Connection;

    #[test]
    fn missing_covers_dedupes_by_cover_path() {
        // 一万首共用一张封面：只该查盘一次
        let rows: Vec<(String, String)> = (0..10_000)
            .map(|i| (format!("t{i}.flac"), "covers/a.png".to_string()))
            .collect();
        let mut calls = 0;
        let out = collect_missing_covers(rows, &mut |_| {
            calls += 1;
            true
        });
        assert_eq!(calls, 1, "同一张封面只查一次");
        assert_eq!(out.len(), 10_000);

        // 有存在的有缺失的：只返回缺失那几张封面对应的曲目，查盘次数按封面数算
        let rows = vec![
            ("a.flac".to_string(), "covers/have.png".to_string()),
            ("b.flac".to_string(), "covers/gone.png".to_string()),
            ("c.flac".to_string(), "covers/have.png".to_string()),
            ("d.flac".to_string(), "covers/gone.png".to_string()),
            ("e.flac".to_string(), String::new()),
        ];
        let mut calls = 0;
        let out = collect_missing_covers(rows, &mut |cover| {
            calls += 1;
            cover.contains("gone")
        });
        assert_eq!(calls, 3, "两张现有封面 + 一张空路径，各查一次");
        assert_eq!(out, vec!["b.flac".to_string(), "d.flac".to_string()]);
    }

    fn merge_fixture() -> Connection {
        let conn = Connection::open_in_memory().expect("内存库");
        conn.execute_batch(
            r#"
            PRAGMA foreign_keys = ON;
            CREATE TABLE tracks (
                path          TEXT PRIMARY KEY,
                title         TEXT NOT NULL DEFAULT '',
                artist        TEXT NOT NULL DEFAULT '',
                album         TEXT NOT NULL DEFAULT '',
                duration_secs REAL NOT NULL DEFAULT 0,
                track_num     INTEGER NOT NULL DEFAULT 0,
                added_at      INTEGER NOT NULL DEFAULT 0,
                file_mtime    INTEGER NOT NULL DEFAULT 0,
                file_size     INTEGER NOT NULL DEFAULT 0,
                audio_bitrate INTEGER NOT NULL DEFAULT 0,
                sample_rate   INTEGER NOT NULL DEFAULT 0,
                bit_depth     INTEGER NOT NULL DEFAULT 0,
                cover_path    TEXT NOT NULL DEFAULT '',
                replay_gain   REAL NOT NULL DEFAULT 0,
                loudness_lufs REAL NOT NULL DEFAULT 0,
                sample_peak   REAL NOT NULL DEFAULT 0,
                true_peak     REAL NOT NULL DEFAULT 0,
                hidden        INTEGER NOT NULL DEFAULT 0,
                hidden_at     INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE playlists (
                id         INTEGER PRIMARY KEY AUTOINCREMENT,
                name       TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            CREATE TABLE playlist_items (
                playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
                track_path  TEXT NOT NULL REFERENCES tracks(path) ON DELETE CASCADE,
                added_at    INTEGER NOT NULL,
                position    INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (playlist_id, track_path)
            );
            CREATE TABLE favorites (
                track_path TEXT PRIMARY KEY REFERENCES tracks(path) ON DELETE CASCADE,
                added_at   INTEGER NOT NULL
            );
            CREATE TABLE play_history (
                track_path     TEXT PRIMARY KEY REFERENCES tracks(path) ON DELETE CASCADE,
                last_played_at INTEGER NOT NULL,
                play_count     INTEGER NOT NULL DEFAULT 1
            );
            CREATE TABLE play_totals (
                track_path     TEXT PRIMARY KEY REFERENCES tracks(path) ON DELETE CASCADE,
                plays          INTEGER NOT NULL DEFAULT 0,
                last_played_at INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE play_sessions (
                track_path TEXT    NOT NULL REFERENCES tracks(path) ON DELETE CASCADE,
                day        INTEGER NOT NULL,
                seconds    INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (track_path, day)
            );
            "#,
        )
        .expect("建表");
        conn
    }

    #[test]
    fn merge_track_path_keeps_user_data_when_target_is_new() {
        let mut conn = merge_fixture();
        conn.execute(
            "INSERT INTO tracks (path, title, added_at, file_size, audio_bitrate, sample_rate, bit_depth)
             VALUES (?1, '旧标题', 42, 7340032, 1411, 44100, 16)",
            ["/music/Old.mp3"],
        )
        .expect("旧曲目");
        conn.execute(
            "INSERT INTO playlists (id, name, created_at, updated_at) VALUES (1, 'P', 1, 1)",
            [],
        )
        .expect("歌单");
        conn.execute(
            "INSERT INTO playlist_items (playlist_id, track_path, added_at)
             VALUES (1, '/music/Old.mp3', 10)",
            [],
        )
        .expect("歌单条目");
        conn.execute("INSERT INTO favorites VALUES ('/music/Old.mp3', 20)", [])
            .expect("收藏");
        conn.execute(
            "INSERT INTO play_history VALUES ('/music/Old.mp3', 100, 2)",
            [],
        )
        .expect("历史");
        conn.execute(
            "INSERT INTO play_totals VALUES ('/music/Old.mp3', 2, 100)",
            [],
        )
        .expect("终身次数");

        let tx = conn.transaction().expect("事务");
        merge_track_path(&tx, "/music/Old.mp3", "/music/new.mp3").expect("合并路径");
        tx.commit().expect("提交");

        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM tracks", [], |row| row.get(0))
            .expect("曲目数");
        assert_eq!(count, 1);
        let (title, added_at): (String, i64) = conn
            .query_row(
                "SELECT title, added_at FROM tracks WHERE path = ?1",
                ["/music/new.mp3"],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .expect("目标曲目");
        assert_eq!(title, "旧标题");
        assert_eq!(added_at, 42, "合并应保留原入库时间");

        let quality: (i64, i64, i64, i64) = conn
            .query_row(
                "SELECT file_size, audio_bitrate, sample_rate, bit_depth
                 FROM tracks WHERE path = ?1",
                ["/music/new.mp3"],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .expect("目标曲目音质列");
        assert_eq!(
            quality,
            (7340032, 1411, 44100, 16),
            "换路径后音质四列要跟着走，否则评级会掉回「其他」"
        );

        let favorite: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM favorites WHERE track_path = ?1",
                ["/music/new.mp3"],
                |row| row.get(0),
            )
            .expect("收藏");
        assert_eq!(favorite, 1);
        let item: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM playlist_items WHERE track_path = ?1",
                ["/music/new.mp3"],
                |row| row.get(0),
            )
            .expect("歌单条目");
        assert_eq!(item, 1);
        let history: (i64, i64) = conn
            .query_row(
                "SELECT last_played_at, play_count FROM play_history WHERE track_path = ?1",
                ["/music/new.mp3"],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .expect("历史");
        assert_eq!(history, (100, 2));

        let totals: (i64, i64) = conn
            .query_row(
                "SELECT plays, last_played_at FROM play_totals WHERE track_path = ?1",
                ["/music/new.mp3"],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .expect("终身次数");
        assert_eq!(totals, (2, 100), "终身次数也要跟着换路径");
    }

    #[test]
    fn merge_track_path_merges_duplicate_target_rows() {
        let mut conn = merge_fixture();
        conn.execute_batch(
            r#"
            INSERT INTO tracks (path, title, added_at)
            VALUES ('/music/Old.mp3', '旧', 1), ('/music/new.mp3', '新', 2);
            INSERT INTO playlists (id, name, created_at, updated_at) VALUES (1, 'P', 1, 1);
            INSERT INTO playlist_items (playlist_id, track_path, added_at) VALUES
                (1, '/music/Old.mp3', 10), (1, '/music/new.mp3', 20);
            INSERT INTO favorites VALUES
                ('/music/Old.mp3', 10), ('/music/new.mp3', 20);
            INSERT INTO play_history VALUES
                ('/music/Old.mp3', 100, 2), ('/music/new.mp3', 200, 3);
            INSERT INTO play_totals VALUES
                ('/music/Old.mp3', 2, 100), ('/music/new.mp3', 3, 200);
            "#,
        )
        .expect("准备数据");

        let tx = conn.transaction().expect("事务");
        merge_track_path(&tx, "/music/Old.mp3", "/music/new.mp3").expect("合并路径");
        tx.commit().expect("提交");

        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM tracks", [], |row| row.get(0))
            .expect("曲目数");
        assert_eq!(count, 1);

        let favorite: i64 = conn
            .query_row("SELECT COUNT(*) FROM favorites", [], |row| row.get(0))
            .expect("收藏数");
        assert_eq!(favorite, 1, "同一曲目只保留一条收藏");
        let item: i64 = conn
            .query_row("SELECT COUNT(*) FROM playlist_items", [], |row| row.get(0))
            .expect("歌单条目数");
        assert_eq!(item, 1, "同一歌单只保留一条");

        let (last, plays): (i64, i64) = conn
            .query_row(
                "SELECT last_played_at, play_count FROM play_history WHERE track_path = ?1",
                ["/music/new.mp3"],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .expect("历史");
        assert_eq!(last, 200, "保留较新的播放时间");
        assert_eq!(plays, 5, "播放次数应累加");

        let totals: (i64, i64) = conn
            .query_row(
                "SELECT plays, last_played_at FROM play_totals WHERE track_path = ?1",
                ["/music/new.mp3"],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .expect("终身次数");
        assert_eq!(totals, (5, 200), "终身次数相加、时间取较新的");
    }

    #[test]
    fn folder_prefix_uses_given_separator() {
        // 非 Windows 分支：旧实现写死 '\' 时这里会失败
        assert_eq!(folder_prefix("/music", '/'), "/music/");
        assert_eq!(folder_prefix("/", '/'), "/");

        // Windows 分支：末尾分隔符不重复，根目录也能用
        assert_eq!(folder_prefix("e:\\music", '\\'), "e:\\music\\");
        assert_eq!(folder_prefix("e:\\music\\", '\\'), "e:\\music\\");
        assert_eq!(folder_prefix("\\", '\\'), "\\");
    }

    /// 扫描窗口内封面已落盘但尚未入库：此时回收必须让路，否则会把新封面删掉。
    #[test]
    fn prune_unused_covers_is_paused_while_scanning() {
        use super::{close_db, init_db, prune_unused_covers, with_scanning};
        use std::time::{SystemTime, UNIX_EPOCH};

        let _guard = db_guard();
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!("lamp_prune_{}_{}", std::process::id(), nanos));
        let covers = dir.join("covers");
        std::fs::create_dir_all(&covers).expect("创建封面目录");
        let orphan = covers.join("orphan.jpg");
        std::fs::write(&orphan, b"cover").expect("写入封面");

        init_db(dir.join("library.db").to_string_lossy().into_owned()).expect("初始化曲库");

        {
            with_scanning(|| {
                assert_eq!(
                    prune_unused_covers().expect("扫描中回收"),
                    0,
                    "扫描期间不该删任何封面"
                );
                assert!(orphan.exists(), "扫描中未入库的新封面必须保留");
                Ok(())
            })
            .expect("扫描中执行");
        }

        assert_eq!(
            prune_unused_covers().expect("扫描结束后回收"),
            1,
            "扫描结束后才清理真正的残留"
        );
        assert!(!orphan.exists());

        close_db().expect("关闭曲库");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 在 `folder` 下插入 `count` 首曲目，返回归一化后的路径 key
    fn seed_tracks(folder: &str, count: usize) -> Vec<String> {
        use super::{path_key, with_conn};

        let sep = std::path::MAIN_SEPARATOR;
        let paths: Vec<String> = (0..count)
            .map(|i| format!("{folder}{sep}track_{i}.mp3"))
            .collect();
        with_conn(|conn| {
            let mut stmt =
                conn.prepare("INSERT INTO tracks (path, title, added_at) VALUES (?1, ?2, 1)")?;
            for (i, path) in paths.iter().enumerate() {
                stmt.execute((path, format!("曲目 {i}")))?;
            }
            Ok(())
        })
        .expect("插入曲目");
        paths.iter().map(|path| path_key(path)).collect()
    }

    fn track_count() -> usize {
        use super::with_conn;
        with_conn(|conn| {
            let mut stmt = conn.prepare("SELECT COUNT(*) FROM tracks")?;
            let count: i64 = stmt.query_row([], |row| row.get(0))?;
            Ok(usize::try_from(count).unwrap_or(0))
        })
        .expect("统计曲目")
    }

    /// 目录被搬空 / 挂载成空壳时，本次一个文件都扫不到；这时不能把整目录的行删掉
    #[test]
    fn prune_tracks_under_refuses_when_nothing_scanned() {
        use super::{close_db, init_db, prune_tracks_under};
        use std::collections::HashSet;

        let _guard = db_guard();
        let db = temp_path("prune_empty_seen");
        let folder = db.parent().expect("临时目录").join("music");
        std::fs::create_dir_all(&folder).expect("创建曲库目录");
        init_db(db.to_string_lossy().into_owned()).expect("初始化曲库");
        seed_tracks(&folder.to_string_lossy(), 10);

        let error = prune_tracks_under(&folder, &HashSet::new())
            .expect_err("一个文件都没扫到时必须拒绝清理");
        assert!(
            error.to_string().contains("没有扫到"),
            "错误信息要说明原因: {error}"
        );
        assert_eq!(track_count(), 10, "拒绝清理时不能删任何记录");

        close_db().expect("关闭曲库");
        let _ = std::fs::remove_dir_all(db.parent().expect("临时目录"));
    }

    /// 小目录（不足保护阈值）里删掉最后一首：属于正常操作，不能当成磁盘异常拦死
    #[test]
    fn prune_tracks_under_allows_small_folder_to_empty() {
        use super::{close_db, init_db, prune_tracks_under};
        use std::collections::HashSet;

        let _guard = db_guard();
        let db = temp_path("prune_small_empty");
        let folder = db.parent().expect("临时目录").join("music");
        std::fs::create_dir_all(&folder).expect("创建曲库目录");
        init_db(db.to_string_lossy().into_owned()).expect("初始化曲库");
        seed_tracks(&folder.to_string_lossy(), 1);

        assert_eq!(
            prune_tracks_under(&folder, &HashSet::new()).expect("小目录正常清理"),
            1
        );
        assert_eq!(track_count(), 0);

        close_db().expect("关闭曲库");
        let _ = std::fs::remove_dir_all(db.parent().expect("临时目录"));
    }

    /// 缺失比例超过一半时判定为磁盘异常，拒绝删除；正常的小批量删除仍照常生效
    #[test]
    fn prune_tracks_under_refuses_mass_deletion() {
        use super::{close_db, init_db, prune_tracks_under};
        use std::collections::HashSet;

        let _guard = db_guard();
        let db = temp_path("prune_mass_delete");
        let folder = db.parent().expect("临时目录").join("music");
        std::fs::create_dir_all(&folder).expect("创建曲库目录");
        init_db(db.to_string_lossy().into_owned()).expect("初始化曲库");
        let keys = seed_tracks(&folder.to_string_lossy(), 10);

        // 只剩 4 首在盘上：6/10 同时缺失，超过 50% 阈值
        let seen: HashSet<String> = keys.iter().take(4).cloned().collect();
        let error = prune_tracks_under(&folder, &seen).expect_err("大面积缺失时必须拒绝清理");
        assert!(
            error.to_string().contains("疑似目录被搬空"),
            "错误信息要说明原因: {error}"
        );
        assert_eq!(track_count(), 10, "拒绝清理时不能删任何记录");

        // 5/10 缺失不超阈值（严格大于才算异常），正常清理
        let seen: HashSet<String> = keys.iter().take(5).cloned().collect();
        assert_eq!(
            prune_tracks_under(&folder, &seen).expect("少量缺失正常清理"),
            5
        );
        assert_eq!(track_count(), 5, "只删掉确实缺失的那一半");

        close_db().expect("关闭曲库");
        let _ = std::fs::remove_dir_all(db.parent().expect("临时目录"));
    }

    /// panic 展开也必须把「扫描中」归位：一旦漏掉，封面回收在本进程内永久停摆
    #[test]
    fn scanning_flag_recovers_after_panic() {
        use std::sync::atomic::Ordering;
        let before = super::SCANNING.load(Ordering::SeqCst);
        let result =
            std::panic::catch_unwind(|| super::with_scanning::<()>(|| panic!("模拟扫描崩溃")));
        assert!(result.is_err(), "闭包里的 panic 应被 catch_unwind 接住");
        assert_eq!(
            super::SCANNING.load(Ordering::SeqCst),
            before,
            "panic 之后计数必须归位，否则封面回收永久停摆"
        );
    }

    /// 曲库是进程级单例：凡是要 `init_db` 的用例必须串行跑
    static DB_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn db_guard() -> std::sync::MutexGuard<'static, ()> {
        DB_TEST_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn temp_path(tag: &str) -> std::path::PathBuf {
        use std::time::{SystemTime, UNIX_EPOCH};
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|dur| dur.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!("lamp_{tag}_{}_{}", std::process::id(), nanos));
        std::fs::create_dir_all(&dir).expect("创建临时目录");
        dir.join("library.db")
    }

    /// 关闭曲库要把 WAL 合并回主库并截断：只关连接的话曲目数据一直压在
    /// `-wal` 里（主库看着只有几 KB），只拷主库的备份会丢数据。
    #[test]
    fn close_db_checkpoints_and_truncates_wal() {
        use super::{close_db, init_db, with_conn};

        let _guard = db_guard();
        let path = temp_path("close_wal");
        let path_text = path.to_string_lossy().into_owned();
        init_db(path_text.clone()).expect("初始化曲库");
        with_conn(|conn| {
            conn.execute(
                "INSERT INTO tracks (path, title) VALUES ('/music/a.mp3', '夜航')",
                [],
            )?;
            Ok(())
        })
        .expect("写入曲目");

        let wal = std::path::PathBuf::from(format!("{path_text}-wal"));
        assert!(
            wal.metadata().map(|meta| meta.len()).unwrap_or(0) > 0,
            "写入后 WAL 应非空"
        );

        close_db().expect("关闭曲库");
        assert_eq!(
            wal.metadata().map(|meta| meta.len()).unwrap_or(0),
            0,
            "关闭时应截断 WAL"
        );

        let conn = Connection::open(&path).expect("直接打开主库");
        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM tracks", [], |row| row.get(0))
            .expect("曲目数");
        assert_eq!(count, 1, "数据应已合并进主库");
        drop(conn);
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    /// 触发器收窄后：改标题这类索引列仍要同步 FTS，改 hidden 之类的列不该碰索引
    #[test]
    fn fts_trigger_watches_only_index_columns() {
        use super::{close_db, init_db, search_tracks, with_conn};

        let _guard = db_guard();
        let path = temp_path("fts_trigger");
        init_db(path.to_string_lossy().into_owned()).expect("初始化曲库");
        with_conn(|conn| {
            conn.execute(
                "INSERT INTO tracks (path, title, artist) VALUES ('/m/a.mp3', '夜航', '某人')",
                [],
            )?;
            let sql: String = conn.query_row(
                "SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = 'tracks_au'",
                [],
                |row| row.get(0),
            )?;
            assert!(
                sql.contains("UPDATE OF title, artist, album"),
                "触发器应只监听索引列，实际是：{sql}"
            );
            Ok(())
        })
        .expect("写入曲目并读触发器定义");

        assert!(
            !search_tracks("夜航".to_string(), 10)
                .expect("搜原名字")
                .is_empty(),
            "入库后应能搜到"
        );

        with_conn(|conn| {
            conn.execute(
                "UPDATE tracks SET title = '灯下' WHERE path = '/m/a.mp3'",
                [],
            )?;
            Ok(())
        })
        .expect("改标题");
        assert!(
            search_tracks("夜航".to_string(), 10)
                .expect("搜旧名字")
                .is_empty(),
            "改名后旧标题应从索引里消失"
        );
        assert!(
            !search_tracks("灯下".to_string(), 10)
                .expect("搜新名字")
                .is_empty(),
            "改名后新标题应立刻能搜到"
        );

        close_db().expect("关闭曲库");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    /// 结构升级前留一份 `.bak`：迁移中途失败或新版有 bug 时有回退点。
    #[test]
    fn upgrade_keeps_backup_of_previous_version() {
        use super::{close_db, init_db, with_conn};

        let _guard = db_guard();
        let path = temp_path("upgrade_bak");
        let path_text = path.to_string_lossy().into_owned();
        init_db(path_text.clone()).expect("初始化曲库");
        with_conn(|conn| {
            conn.execute(
                "INSERT INTO tracks (path, title) VALUES ('/music/b.mp3', '灯下')",
                [],
            )?;
            Ok(())
        })
        .expect("写入曲目");
        close_db().expect("关闭曲库");

        // 把版本号退回去，模拟旧版程序建的曲库
        {
            let conn = Connection::open(&path).expect("改版本号");
            conn.pragma_update(None, "user_version", 3).expect("写版本");
        }

        init_db(path_text.clone()).expect("重新初始化触发升级");
        let backup = std::path::PathBuf::from(format!("{path_text}.bak"));
        assert!(backup.is_file(), "升级前应留下 .bak");

        let conn = Connection::open(&backup).expect("打开备份");
        let version: i32 = conn
            .pragma_query_value(None, "user_version", |row| row.get(0))
            .expect("备份版本");
        let count: i64 = conn
            .query_row("SELECT COUNT(*) FROM tracks", [], |row| row.get(0))
            .expect("备份曲目数");
        assert_eq!(version, 3, "备份应是升级前的结构版本");
        assert_eq!(count, 1, "备份里应含升级前的数据");
        drop(conn);

        close_db().expect("关闭曲库");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    /// 现场算出的响度 / 峰值写进曲库后，重扫（文件仍没有标签）不能把它抹掉；
    /// 文件带标签时标签增益仍然优先。
    #[test]
    fn measured_loudness_survives_rescan_without_tag() {
        use super::{all_tracks, close_db, init_db, store_loudness, upsert_tracks};
        use crate::api::model::Track;

        let _guard = db_guard();
        let path = temp_path("auto_gain");
        init_db(path.to_string_lossy().into_owned()).expect("初始化曲库");

        let track = |gain: f64| Track {
            path: "/music/a.mp3".to_string(),
            title: "夜航".to_string(),
            artist: None,
            album: None,
            duration_secs: 180.0,
            track_num: None,
            added_at: 0,
            cover_path: None,
            replay_gain: gain,
            file_size: 0,
            audio_bitrate: 0,
            sample_rate: 0,
            bit_depth: 0,
            loudness_lufs: 0.0,
            sample_peak: 0.0,
            true_peak: 0.0,
        };

        upsert_tracks(vec![track(0.0)]).expect("首次入库");
        store_loudness("/music/a.mp3", -21.5, 0.82, 0.91).expect("写回测量值");
        let first = &all_tracks().expect("读曲库")[0];
        assert_eq!(first.loudness_lufs, -21.5);
        assert_eq!(first.sample_peak, 0.82);
        assert_eq!(first.true_peak, 0.91);

        // 重扫时文件仍然没有标签（增益 0）：库里量出来的值要留着
        upsert_tracks(vec![track(0.0)]).expect("重扫");
        let rescanned = &all_tracks().expect("读曲库")[0];
        assert_eq!(
            rescanned.loudness_lufs, -21.5,
            "没有标签的重扫不该清掉测量值"
        );
        assert_eq!(rescanned.sample_peak, 0.82);

        // 文件写了标签：标签增益是权威值，测量值也不受影响
        upsert_tracks(vec![track(-3.0)]).expect("重扫带标签");
        let tagged = &all_tracks().expect("读曲库")[0];
        assert_eq!(tagged.replay_gain, -3.0);
        assert_eq!(tagged.loudness_lufs, -21.5);

        close_db().expect("关闭曲库");
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }
}
