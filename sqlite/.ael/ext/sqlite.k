"""SQLite-specific AEL vocabulary: PRAGMA configs, on-disk formats, storage-layer operations, and public C API entry points."""
import ael

schema Pragma[comp: ael.ComponentRef, slug: str](ael.Config):
    """A SQLite PRAGMA (or compile-time SQLITE_* option) scoped to a connection, an attached database file, or the build."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "pragma"
    pragma_scope: "connection" | "database" | "compile_time" = "connection"
    # Persisted in the database header (e.g. auto_vacuum, page_size) rather than per-connection memory.
    persisted_in_header: bool = False

    check:
        set_at == "compile" if pragma_scope == "compile_time", "compile_time pragmas must declare set_at = \"compile\""
        set_at != "compile" if pragma_scope != "compile_time", "runtime pragmas cannot be set_at compile"
        pragma_scope == "database" if persisted_in_header, "only database-scoped pragmas can be persisted in the file header"

schema FileFormat[slug: str](ael.Interface):
    """Durable on-disk format with strict cross-version compatibility (database file, rollback journal, WAL, wal-index, changeset)."""
    id = slug
    subtype: str = "file_format"
    mechanism = "format"
    # Oldest SQLite release able to read files written in this format.
    min_reader_version: str
    # Magic bytes / header signature a reader validates before trusting content.
    magic: str
    # How corruption is detected (checksum, salt, header cross-check).
    integrity: str

    check:
        len(min_reader_version) > 0, "file format must declare min_reader_version"
        len(magic) > 0, "file format must declare the magic/header signature readers validate"
        len(integrity) > 0, "file format must declare how readers detect torn or corrupt content"

schema StorageOp[comp: ael.ComponentRef, slug: str](ael.Operation):
    """A pager/WAL/btree/VFS operation whose correctness depends on file locks and fsync ordering."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "storage_op"
    # Minimum lock the caller must hold (or the op acquires) on the database / WAL-index.
    lock: "none" | "shared" | "reserved" | "exclusive" | "wal_read" | "wal_write" | "wal_checkpoint" | "wal_recover"
    # Strongest persistence stage reached on success: in page cache only, journaled (undo/redo record written), or synced to media.
    durability: "none" | "cache" | "journaled" | "synced"
    # Ordered fsync / write barriers this op issues; empty means it issues none.
    sync_points?: [str]
    # True when a crash at any instruction leaves a state recovery restores to the last commit.
    crash_safe: bool = True
    # True for pure lock-release ops (cannot fail with BUSY).
    releases_only: bool = False

    check:
        len(sync_points or []) > 0 if durability == "synced", "synced durability must list the ordered fsync barriers it issues"
        len(when or []) > 0 if durability == "synced", "synced durability must be gated by PRAGMA synchronous/journal_mode (never overclaim under OFF)"
        len(errors or {}) > 0 if (lock != "none" and not releases_only), "lock-acquiring storage ops must declare their BUSY/IOERR outcomes"
        len(pre or []) > 0 if durability in ["journaled", "synced"], "durable storage ops must declare caller preconditions (lock/state)"

schema ApiEntry[comp: ael.ComponentRef, slug: str](ael.Operation):
    """A public sqlite3_* C API entry point covered by the ABI stability promise."""
    id = "${comp.id}::${slug}" if (comp and len(slug) > 0) else ""
    component: ael.ComponentRef = comp
    subtype: str = "c_api"
    # C symbol(s) exported from sqlite3.h.
    symbols: [str]
    # Which mutex serializes the call under SQLITE_THREADSAFE=1 (serialized) mode.
    serialized_by: "db_mutex" | "global_mutex" | "none" | "btree_mutex"
    # Result codes callers must handle.
    result_codes: [str]

    check:
        len(symbols) > 0, "API entries must name their exported sqlite3_* symbols"
        all s in symbols { s.startswith("sqlite3_") }, "API entry symbols must be public sqlite3_* names"
        len(result_codes) > 0, "API entries must declare the result codes callers must handle"
