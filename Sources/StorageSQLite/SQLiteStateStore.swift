// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CSQLite
import EnginePorts
import Foundation
import RunJournal

public struct SQLiteOpenPolicy: Sendable {
    public var protectionClassFlag: Int32?
    /// ADR-R8: false on a system-scheduled wake. A four-second migration inside a
    /// thirty-second wake, retried on every wake, is a permanent outage that reads as a
    /// scheduling problem. The wake defers instead; the next foreground launch migrates.
    public var allowsSchemaMigration: Bool

    public init(
        allowsSchemaMigration: Bool = true,
        protectionClassFlag: Int32? = {
            #if os(iOS) || os(macOS)
            SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
            #else
            nil
            #endif
        }()
    ) {
        self.allowsSchemaMigration = allowsSchemaMigration
        self.protectionClassFlag = protectionClassFlag
    }
}

public enum StorageError: Error, Equatable, LocalizedError {
    case openFailed(String)
    case execFailed(String)
    case bindFailed
    /// ADR-R8: the store was opened by a caller that may not migrate, and the on-disk
    /// schema is not the expected one. Nothing was read and nothing is wrong.
    case migrationPending(onDisk: Int, expected: Int)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let message): "The export state store could not be opened (\(message))."
        case .execFailed(let message): "The export state store reported an error (\(message))."
        case .bindFailed: "The export state store could not bind a value."
        case let .migrationPending(onDisk, expected):
            "The export state store needs an upgrade from schema \(onDisk) to \(expected) on the next launch."
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One connection per instance. `transactionLock` is held from BEGIN to COMMIT, so two
/// tasks sharing an instance cannot interleave statements inside one transaction; the
/// handle is otherwise only written in `init` and `deinit` (#26).
public final class SQLiteStateStore: StateStore, @unchecked Sendable {
    fileprivate var db: OpaquePointer?
    private let policy: SQLiteOpenPolicy
    private let transactionLock = NSLock()
    /// The database file's folder with a trailing slash, or nil for a bare file name.
    /// Payload paths under it are kept relative. This relies on every scratch directory
    /// being under the store's folder, as `AppFiles.protectedPayloadDirectory(under:)`
    /// puts it; a payload elsewhere keeps its absolute path.
    private let directoryPrefix: String?
    /// `/<folder name>/`, to find where an absolute path from a moved container re-roots.
    private let movedContainerMarker: String

    public init(path: String, policy: SQLiteOpenPolicy = SQLiteOpenPolicy()) throws {
        self.policy = policy
        let directory = (path as NSString).deletingLastPathComponent
        directoryPrefix = directory.isEmpty ? nil : directory + "/"
        movedContainerMarker = "/" + (directory as NSString).lastPathComponent + "/"
        var flags: Int32 = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if let extra = policy.protectionClassFlag {
            flags |= extra
        }
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            throw StorageError.openFailed(String(cString: sqlite3_errmsg(handle)))
        }
        db = handle
        do {
            try configureAndMigrate(handle: handle)
        } catch {
            // A throwing initializer does not run `deinit`, so the handle is closed here.
            sqlite3_close(handle)
            db = nil
            throw error
        }
    }

    /// Several parts of the app open the store at once on a first launch. The busy
    /// timeout goes on before any statement so a second opener waits for the first
    /// instead of failing with "database is locked", and every schema change runs in one
    /// immediate transaction so openers take turns and an interrupted upgrade rolls back
    /// whole (#25).
    private func configureAndMigrate(handle: OpaquePointer) throws {
        sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds)
        try execRetryingWhileBusy("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=FULL;")
        try exec("PRAGMA journal_size_limit=4194304;")
        try exec("PRAGMA wal_autocheckpoint=1000;")
        // ADR-R8 phase R0: an integer compare, before any table is touched. A caller that
        // may not migrate has to learn this here rather than part-way through a migration.
        let onDisk = try Self.readUserVersion(db: handle)
        if !policy.allowsSchemaMigration, onDisk != Self.expectedSchemaVersion {
            throw StorageError.migrationPending(onDisk: onDisk, expected: Self.expectedSchemaVersion)
        }
        try exec("BEGIN IMMEDIATE;")
        do {
            try migrate()
            try addMissingColumns()
            try migrateDeliveryAudit()
            try migrateLedgerChain()
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private static let busyTimeoutMilliseconds: Int32 = 5000

    /// Changing the journal mode can return SQLITE_BUSY without consulting the busy
    /// handler while another connection is converting the same fresh file.
    private func execRetryingWhileBusy(_ sql: String) throws {
        let pauseMicroseconds: Int32 = 20_000
        var attemptsLeft = Self.busyTimeoutMilliseconds * 1000 / pauseMicroseconds
        while true {
            do {
                return try exec(sql)
            } catch let StorageError.execFailed(message)
                where message.contains("locked") || message.contains("busy") {
                guard attemptsLeft > 0 else { throw StorageError.execFailed(message) }
                attemptsLeft -= 1
                usleep(useconds_t(pauseMicroseconds))
            }
        }
    }

    /// Columns added after a table first shipped. `CREATE TABLE IF NOT EXISTS` in
    /// `migrate()` already carries them for a new store; an older store gets only the
    /// ones it lacks, and a failure is an error rather than something to skip.
    private static let addedColumns: [(table: String, column: String, definition: String)] = [
        ("pending_batches", "byte_count", "INTEGER NOT NULL DEFAULT 0"),
        ("pending_batches", "metric", "TEXT NOT NULL DEFAULT ''"),
        ("pending_batches", "created_at_epoch", "REAL"),
        ("pending_batches", "range_start_day", "TEXT"),
        ("pending_batches", "range_end_day", "TEXT"),
        ("pending_batches", "eviction_class", "TEXT NOT NULL DEFAULT 'normal'"),
        ("pending_batches", "range_time_zone", "TEXT"),
        ("gaps", "metric", "TEXT NOT NULL DEFAULT ''"),
        ("gaps", "range_start_day", "TEXT"),
        ("gaps", "range_end_day", "TEXT"),
        ("gaps", "expected_records", "INTEGER NOT NULL DEFAULT 0"),
        ("gaps", "range_time_zone", "TEXT"),
        ("journal", "trigger", "TEXT NOT NULL DEFAULT 'manual'"),
        ("journal", "samples_read", "INTEGER NOT NULL DEFAULT 0"),
        ("journal", "samples_committed", "INTEGER NOT NULL DEFAULT 0"),
        ("journal", "samples_acked", "INTEGER NOT NULL DEFAULT 0"),
        ("ledger", "sequence", "INTEGER NOT NULL DEFAULT 0"),
        ("ledger", "previous_hash", "TEXT NOT NULL DEFAULT ''"),
        ("ledger", "entry_hash", "TEXT NOT NULL DEFAULT ''"),
        ("ledger", "byte_count", "INTEGER NOT NULL DEFAULT 0"),
        ("ledger", "detail", "TEXT NOT NULL DEFAULT ''"),
        ("ledger", "wall_time_epoch", "REAL NOT NULL DEFAULT 0"),
        ("type_status", "generation", "INTEGER NOT NULL DEFAULT 1"),
        ("journal", "wall_time_epoch", "REAL NOT NULL DEFAULT 0"),
        ("journal", "error_class", "TEXT"),
        ("journal", "projected_at_epoch", "REAL"),
        ("journal", "history_facts", "TEXT"),
    ]

    private func addMissingColumns() throws {
        var existing: [String: Set<String>] = [:]
        for added in Self.addedColumns {
            if existing[added.table] == nil {
                existing[added.table] = try columnNames(of: added.table)
            }
            guard existing[added.table]?.contains(added.column) == false else { continue }
            try exec("ALTER TABLE \(added.table) ADD COLUMN \(added.column) \(added.definition);")
            existing[added.table]?.insert(added.column)
        }
    }

    private func columnNames(of table: String) throws -> Set<String> {
        let stmt = try prepare("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        var names: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = sqlite3_column_text(stmt, 1) {
                names.insert(String(cString: name))
            }
        }
        return names
    }

    /// v20: one audit row per destination. A single-column primary key meant the
    /// second sink to acknowledge a fan-out batch overwrote the first one's count.
    private func migrateDeliveryAudit() throws {
        let columns = try prepare("PRAGMA table_info(deliveries);")
        defer { sqlite3_finalize(columns) }
        var hasDestination = false
        while sqlite3_step(columns) == SQLITE_ROW {
            guard let name = sqlite3_column_text(columns, 1) else { continue }
            if String(cString: name) == "destination_id" { hasDestination = true }
        }
        guard !hasDestination else { return }
        try exec("""
            ALTER TABLE deliveries RENAME TO deliveries_pre_v20;
            CREATE TABLE deliveries (
                batch_id TEXT NOT NULL,
                destination_id TEXT NOT NULL DEFAULT '',
                accepted INTEGER NOT NULL,
                unconfirmed INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (batch_id, destination_id)
            );
            INSERT INTO deliveries (batch_id, destination_id, accepted)
                SELECT batch_id, '', accepted FROM deliveries_pre_v20;
            DROP TABLE deliveries_pre_v20;
            PRAGMA user_version = \(Self.expectedSchemaVersion);
            """)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private func migrate() throws {
        try exec("""
            CREATE TABLE IF NOT EXISTS journal (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                run_id TEXT NOT NULL,
                outcome TEXT NOT NULL,
                detail TEXT NOT NULL,
                trigger TEXT NOT NULL DEFAULT 'manual',
                samples_read INTEGER NOT NULL DEFAULT 0,
                samples_committed INTEGER NOT NULL DEFAULT 0,
                samples_acked INTEGER NOT NULL DEFAULT 0,
                wall_time_epoch REAL NOT NULL DEFAULT 0,
                error_class TEXT,
                projected_at_epoch REAL,
                history_facts TEXT
            );
            CREATE TABLE IF NOT EXISTS ledger (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                destination TEXT NOT NULL,
                sample_count INTEGER NOT NULL,
                outcome TEXT NOT NULL,
                sequence INTEGER NOT NULL DEFAULT 0,
                previous_hash TEXT NOT NULL DEFAULT '',
                entry_hash TEXT NOT NULL DEFAULT '',
                byte_count INTEGER NOT NULL DEFAULT 0,
                detail TEXT NOT NULL DEFAULT '',
                wall_time_epoch REAL NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS cursors (
                metric TEXT PRIMARY KEY,
                epoch INTEGER NOT NULL,
                anchor BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS census (
                metric TEXT NOT NULL,
                day TEXT NOT NULL,
                sample_count INTEGER NOT NULL,
                digest TEXT NOT NULL,
                PRIMARY KEY (metric, day)
            );
            CREATE TABLE IF NOT EXISTS dirty (
                metric TEXT NOT NULL,
                day TEXT NOT NULL,
                PRIMARY KEY (metric, day)
            );
            CREATE TABLE IF NOT EXISTS pending_batches (
                batch_id TEXT PRIMARY KEY,
                payload_url TEXT NOT NULL,
                expected_records INTEGER NOT NULL,
                byte_count INTEGER NOT NULL DEFAULT 0,
                metric TEXT NOT NULL DEFAULT '',
                created_at_epoch REAL,
                range_start_day TEXT,
                range_end_day TEXT,
                eviction_class TEXT NOT NULL DEFAULT 'normal',
                range_time_zone TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_pending_metric ON pending_batches (metric);
            CREATE TABLE IF NOT EXISTS deliveries (
                batch_id TEXT NOT NULL,
                destination_id TEXT NOT NULL DEFAULT '',
                accepted INTEGER NOT NULL,
                unconfirmed INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (batch_id, destination_id)
            );
            CREATE TABLE IF NOT EXISTS delivery_obligations (
                batch_id TEXT NOT NULL,
                destination_id TEXT NOT NULL,
                state TEXT NOT NULL,
                expected_records INTEGER NOT NULL,
                accepted_records INTEGER NOT NULL DEFAULT 0,
                unconfirmed_records INTEGER NOT NULL DEFAULT 0,
                attempt INTEGER NOT NULL DEFAULT 0,
                next_earliest_at REAL,
                scope_snapshot BLOB NOT NULL,
                scope_digest TEXT NOT NULL,
                PRIMARY KEY (batch_id, destination_id)
            );
            CREATE INDEX IF NOT EXISTS idx_delivery_obligations_due
                ON delivery_obligations (destination_id, state, next_earliest_at, batch_id);
            CREATE TABLE IF NOT EXISTS gaps (
                batch_id TEXT PRIMARY KEY,
                range_description TEXT NOT NULL,
                metric TEXT NOT NULL DEFAULT '',
                range_start_day TEXT,
                range_end_day TEXT,
                expected_records INTEGER NOT NULL DEFAULT 0,
                range_time_zone TEXT
            );
            CREATE TABLE IF NOT EXISTS emitted_index (
                uuid TEXT PRIMARY KEY,
                metric TEXT NOT NULL,
                day TEXT NOT NULL,
                digest TEXT NOT NULL,
                batch_id TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_emitted_metric_day ON emitted_index (metric, day);
            CREATE TABLE IF NOT EXISTS aggregate_emit (
                bucket_key TEXT PRIMARY KEY,
                emit_seq INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS type_status (
                metric TEXT PRIMARY KEY,
                disabled INTEGER NOT NULL,
                reason TEXT NOT NULL,
                generation INTEGER NOT NULL DEFAULT 1
            );
            CREATE TABLE IF NOT EXISTS backfill_checkpoints (
                job_id TEXT PRIMARY KEY,
                payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS anchor_holds (
                metric TEXT PRIMARY KEY,
                reason TEXT NOT NULL,
                detected_at_epoch REAL NOT NULL,
                observed_samples INTEGER NOT NULL DEFAULT 0,
                last_emitted_day TEXT,
                decision TEXT
            );
            CREATE TABLE IF NOT EXISTS destination_scopes (
                destination_id TEXT PRIMARY KEY,
                payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS freshness_latencies (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                run_id TEXT NOT NULL,
                destination_id TEXT NOT NULL,
                freshness_class TEXT NOT NULL,
                first_observed_at_epoch REAL NOT NULL,
                observation_latency_seconds REAL NOT NULL,
                delivery_latency_seconds REAL NOT NULL,
                recorded_at_epoch REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_freshness_destination_class
                ON freshness_latencies (destination_id, freshness_class, recorded_at_epoch);
            CREATE TABLE IF NOT EXISTS state_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS open_runs (
                destination_id TEXT NOT NULL,
                metric TEXT NOT NULL,
                phase TEXT NOT NULL,
                trigger TEXT NOT NULL,
                started_at_epoch REAL NOT NULL,
                samples_read INTEGER NOT NULL DEFAULT 0,
                samples_committed INTEGER NOT NULL DEFAULT 0,
                samples_acked INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (destination_id, metric)
            );
            PRAGMA user_version = \(Self.expectedSchemaVersion);
            """)
    }

    /// The version this build's `migrate()` leaves behind. Interpolated into the migration
    /// itself so the constant and the stamp cannot drift apart.
    public static let expectedSchemaVersion = 20

    /// Reads the stamp without opening the store proper, so a caller (or a test) can ask
    /// what is on disk without triggering the migration it is asking about.
    public static func onDiskSchemaVersion(path: String) throws -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db = handle
        else {
            throw StorageError.openFailed("schema version probe")
        }
        defer { sqlite3_close(db) }
        return try readUserVersion(db: db)
    }

    private static func readUserVersion(db: OpaquePointer) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK,
              let stmt
        else {
            throw StorageError.execFailed("user_version")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// ADR-R8: records the deferral without migrating. Binds only the three columns the
    /// journal table has carried in every schema version, because a schema we do not
    /// recognise is the whole reason we are here. A database with no journal table at all
    /// is a first-ever launch that a wake has nothing to say about, so it stays silent.
    public static func journalMigrationPending(
        path: String,
        runID: String,
        onDisk: Int,
        expected: Int = SQLiteStateStore.expectedSchemaVersion
    ) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db = handle
        else {
            throw StorageError.openFailed("migration-pending journal")
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "INSERT INTO journal (run_id, outcome, detail) VALUES (?, ?, ?);",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt else {
            return
        }
        defer { sqlite3_finalize(stmt) }
        let detail = "on-disk schema \(onDisk), expected \(expected); deferred to a foreground launch"
        sqlite3_bind_text(stmt, 1, runID, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, RunOutcome.migrationPending.description, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, detail, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw StorageError.execFailed("migration-pending journal insert")
        }
    }

    public func transact<T: Sendable>(
        _ body: (any StateTransaction) throws -> T
    ) async throws -> T {
        try transactionLock.withLock {
            try exec("BEGIN IMMEDIATE;")
            do {
                let tx = SQLiteTransaction(store: self)
                let result = try body(tx)
                try exec("COMMIT;")
                return result
            } catch {
                try? exec("ROLLBACK;")
                throw error
            }
        }
    }

    /// I6 Red: reclaim WAL pages without dropping live pending batches.
    public func checkpointWAL() throws {
        try transactionLock.withLock {
            try exec("PRAGMA wal_checkpoint(TRUNCATE);")
        }
    }

    public func wipe(atEpoch: TimeInterval) async throws {
        let urls = try await transact { try $0.wipe(atEpoch: atEpoch) }
        for path in urls {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    fileprivate func exec(_ sql: String) throws {
        guard let db else { throw StorageError.openFailed("closed") }
        var err: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(db, sql, nil, nil, &err)
        if let err {
            let message = String(cString: err)
            sqlite3_free(err)
            if status != SQLITE_OK { throw StorageError.execFailed(message) }
        } else if status != SQLITE_OK {
            throw StorageError.execFailed("sqlite status \(status)")
        }
    }

    /// iOS moves the app container on reinstall and on some updates, which changes every
    /// absolute path into it. A pending batch that kept the old path failed every run
    /// with "no such file" while its payload sat in the new container (#211). So a payload
    /// path under the store's folder is stored relative to it, tagged so it can't be
    /// mistaken for a relative path a caller stored itself.
    fileprivate func storedPayloadPath(_ path: String) -> String {
        guard let prefix = directoryPrefix, path.hasPrefix(prefix) else { return path }
        return Self.storeRelativeTag + path.dropFirst(prefix.count)
    }

    /// The path a stored payload path names now. A tagged path is joined to the store's
    /// folder. An absolute path from before paths were stored relative is re-rooted only
    /// when its file is gone and the same file exists under the store's folder (the
    /// container moved); a path that still exists, or names anything else, is kept.
    fileprivate func resolvedPayloadPath(_ stored: String) -> String {
        if stored.hasPrefix(Self.storeRelativeTag) {
            return (directoryPrefix ?? "") + stored.dropFirst(Self.storeRelativeTag.count)
        }
        guard let prefix = directoryPrefix, stored.hasPrefix("/"), !stored.hasPrefix(prefix),
              let range = stored.range(of: movedContainerMarker, options: .backwards)
        else { return stored }
        let moved = prefix + stored[range.upperBound...]
        let files = FileManager.default
        guard !files.fileExists(atPath: stored), files.fileExists(atPath: moved) else { return stored }
        return moved
    }

    private static let storeRelativeTag = "store:"

    fileprivate func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw StorageError.openFailed("closed") }
        var stmt: OpaquePointer?
        let status = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard status == SQLITE_OK, let stmt else {
            throw StorageError.execFailed(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func migrateLedgerChain() throws {
        let tx = SQLiteTransaction(store: self)
        let entries = try tx.loadLedger()
        guard entries.contains(where: { $0.sequence == 0 || $0.entryHash.isEmpty }) else {
            return
        }
        try exec("DELETE FROM ledger;")
        for entry in entries {
            try tx.appendLedger(
                EgressEntry(
                    destination: entry.destination,
                    sampleCount: entry.sampleCount,
                    outcomeKind: entry.outcomeKind,
                    byteCount: entry.byteCount,
                    detail: entry.detail,
                    wallTimeEpoch: entry.wallTimeEpoch
                )
            )
        }
    }

    #if DEBUG
    public func tamperLedgerSampleCountForTesting(sequence: Int, sampleCount: Int) throws {
        try exec(
            "UPDATE ledger SET sample_count = \(sampleCount) WHERE sequence = \(sequence);"
        )
    }
    #endif
}

private final class SQLiteTransaction: StateTransaction {
    /// The obligation states still owed a delivery: the SQL form of
    /// `DeliveryState.releasesObligation == false`.
    private static let owedStates = "('pending', 'inFlight', 'retryWaiting', 'blockedNeedsUser')"

    unowned let store: SQLiteStateStore

    init(store: SQLiteStateStore) {
        self.store = store
    }

    /// Every read of a stored payload path goes through here, so none misses the
    /// container-move resolution.
    private func payloadPath(_ stmt: OpaquePointer, _ column: Int32) -> String {
        store.resolvedPayloadPath(text(stmt, column))
    }

    /// A run's saved payload lives in the scratch folder too (`history-payloads`).
    private func resolvedFacts(_ facts: RunHistoryFacts) -> RunHistoryFacts {
        var facts = facts
        facts.payloadPath = facts.payloadPath.map(store.resolvedPayloadPath)
        return facts
    }

    func loadCursor(metric: MetricID) throws -> CursorSnapshot? {
        let stmt = try store.prepare("SELECT epoch, anchor FROM cursors WHERE metric = ? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        _ = sqlite3_column_int64(stmt, 0)
        let blob = blob(stmt, 1)
        let checkpoint = try CheckpointEnvelope.decoded(blob)
        return CursorSnapshot(
            metric: metric,
            epoch: checkpoint.epoch,
            anchorBlob: checkpoint.adapterAnchor
        )
    }

    func reserveBatchSequence(exporterID: String) throws -> Int {
        let key = "batchSequence:\(exporterID)"
        let prior = try loadStateMeta(key).flatMap(Int.init) ?? 0
        let (next, overflow) = prior.addingReportingOverflow(1)
        guard !overflow else { throw BatchSequenceError.exhausted }
        try upsertStateMeta(key, value: String(next))
        return next
    }

    func loadBackfillCheckpoint(jobID: String) throws -> Data? {
        let stmt = try store.prepare(
            "SELECT payload FROM backfill_checkpoints WHERE job_id = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, jobID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return blob(stmt, 0)
    }

    func upsertBackfillCheckpoint(jobID: String, bytes: Data) throws {
        let stmt = try store.prepare(
            "INSERT INTO backfill_checkpoints (job_id, payload) VALUES (?, ?) ON CONFLICT(job_id) DO UPDATE SET payload = excluded.payload;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, jobID)
        bindBlob(stmt, 2, bytes)
        try stepDone(stmt)
    }

    func enqueuePending(_ batch: PendingBatch) throws {
        let pending = try store.prepare(
            "INSERT INTO pending_batches (batch_id, payload_url, expected_records, byte_count, metric, created_at_epoch, range_start_day, range_end_day, eviction_class, range_time_zone) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
        )
        defer { sqlite3_finalize(pending) }
        bindText(pending, 1, batch.id.rawValue)
        bindText(pending, 2, store.storedPayloadPath(batch.payloadURL))
        sqlite3_bind_int64(pending, 3, sqlite3_int64(batch.expectedRecords))
        sqlite3_bind_int64(pending, 4, sqlite3_int64(batch.byteCount))
        bindText(pending, 5, batch.metric.rawValue)
        if let createdAtEpoch = batch.createdAtEpoch {
            sqlite3_bind_double(pending, 6, createdAtEpoch)
        } else {
            sqlite3_bind_null(pending, 6)
        }
        bindOptionalText(pending, 7, batch.rangeStartDay)
        bindOptionalText(pending, 8, batch.rangeEndDay)
        bindText(pending, 9, batch.evictionClass.rawValue)
        bindOptionalText(pending, 10, batch.rangeTimeZone)
        try stepDone(pending)
    }

    func commitBatch(_ batch: PendingBatch, advancing: CursorAdvance) throws {
        try enqueuePending(batch)
        try advanceCursor(advancing)
    }

    func enqueueFanout(
        _ batch: PendingBatch,
        destinations: [BatchDestination]
    ) throws {
        guard !destinations.isEmpty else { return }
        var destinationIDs: Set<DestinationID> = []
        for destination in destinations {
            guard destinationIDs.insert(destination.destinationID).inserted else {
                throw FanoutStateError.duplicateDestination(destination.destinationID)
            }
            guard destination.scopeSnapshot.destinationID == destination.destinationID.rawValue else {
                throw FanoutStateError.scopeDestinationMismatch(destination.destinationID)
            }
            guard destination.expectedRecords >= 0 else {
                throw FanoutStateError.negativeExpectedRecords(destination.destinationID)
            }
        }
        try enqueuePending(batch)
        let stmt = try store.prepare(
            "INSERT INTO delivery_obligations (batch_id, destination_id, state, expected_records, scope_snapshot, scope_digest) VALUES (?, ?, ?, ?, ?, ?);"
        )
        defer { sqlite3_finalize(stmt) }
        for destination in destinations {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            bindText(stmt, 1, batch.id.rawValue)
            bindText(stmt, 2, destination.destinationID.rawValue)
            bindText(stmt, 3, DeliveryState.pending.rawValue)
            sqlite3_bind_int64(stmt, 4, sqlite3_int64(destination.expectedRecords))
            bindBlob(stmt, 5, try JSONEncoder().encode(destination.scopeSnapshot))
            bindText(stmt, 6, destination.scopeDigest)
            try stepDone(stmt)
        }
    }

    func commitFanout(
        _ batch: PendingBatch,
        destinations: [BatchDestination],
        advancing: CursorAdvance
    ) throws {
        try enqueueFanout(batch, destinations: destinations)
        try advanceCursor(advancing)
    }

    private func advanceCursor(_ advancing: CursorAdvance) throws {
        let snap = advancing.snapshot
        let envelope = CheckpointEnvelope(
            tzDatabaseVersion: advancing.tzDatabaseVersion,
            epoch: snap.epoch,
            adapterAnchor: snap.anchorBlob
        )
        let stmt = try store.prepare(
            "INSERT INTO cursors (metric, epoch, anchor) VALUES (?, ?, ?) ON CONFLICT(metric) DO UPDATE SET epoch = excluded.epoch, anchor = excluded.anchor;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, snap.metric.rawValue)
        sqlite3_bind_int64(stmt, 2, sqlite3_int64(snap.epoch))
        bindBlob(stmt, 3, envelope.encoded())
        try stepDone(stmt)
    }

    func pendingDeliveries(
        destinationID: DestinationID,
        limit: Int
    ) throws -> [PendingDelivery] {
        guard limit > 0 else { return [] }
        let stmt = try store.prepare(
            """
            SELECT p.batch_id, p.payload_url, p.expected_records, p.byte_count,
                   p.metric, p.created_at_epoch, p.range_start_day, p.range_end_day,
                   p.eviction_class, d.expected_records, d.scope_snapshot,
                   d.scope_digest, d.attempt, d.state, d.next_earliest_at,
                   p.range_time_zone
            FROM delivery_obligations d
            JOIN pending_batches p ON p.batch_id = d.batch_id
            WHERE d.destination_id = ?
              AND d.state IN ('pending', 'retryWaiting')
            ORDER BY p.rowid
            LIMIT ?;
            """
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, destinationID.rawValue)
        sqlite3_bind_int64(stmt, 2, sqlite3_int64(limit))
        var deliveries: [PendingDelivery] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let batch = PendingBatch(
                id: BatchID(rawValue: text(stmt, 0)),
                payloadURL: payloadPath(stmt, 1),
                expectedRecords: Int(sqlite3_column_int64(stmt, 2)),
                byteCount: Int(sqlite3_column_int64(stmt, 3)),
                metric: MetricID(rawValue: text(stmt, 4)),
                createdAtEpoch: sqlite3_column_type(stmt, 5) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_double(stmt, 5),
                rangeStartDay: optionalText(stmt, 6),
                rangeEndDay: optionalText(stmt, 7),
                rangeTimeZone: optionalText(stmt, 15),
                evictionClass: QueueEvictionClass(rawValue: text(stmt, 8)) ?? .normal
            )
            deliveries.append(
                PendingDelivery(
                    id: DeliveryID(batchID: batch.id, destinationID: destinationID),
                    batch: batch,
                    expectedRecords: Int(sqlite3_column_int64(stmt, 9)),
                    scopeSnapshot: try JSONDecoder().decode(
                        DestinationExportScope.self,
                        from: blob(stmt, 10)
                    ),
                    scopeDigest: text(stmt, 11),
                    attempt: Int(sqlite3_column_int64(stmt, 12)),
                    state: DeliveryState(rawValue: text(stmt, 13)) ?? .blockedNeedsUser,
                    nextEarliestAt: sqlite3_column_type(stmt, 14) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_double(stmt, 14)
                )
            )
        }
        return deliveries
    }

    func hasDeliveryObligations(batchID: BatchID) throws -> Bool {
        let stmt = try store.prepare(
            "SELECT COUNT(*) FROM delivery_obligations WHERE batch_id = ?;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, batchID.rawValue)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        return sqlite3_column_int64(stmt, 0) > 0
    }

    func outstandingDestinations(batchID: BatchID) throws -> [String]? {
        let stmt = try store.prepare(
            "SELECT destination_id, state FROM delivery_obligations WHERE batch_id = ? ORDER BY destination_id;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, batchID.rawValue)
        var any = false
        var destinations: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            any = true
            guard let id = sqlite3_column_text(stmt, 0), let state = sqlite3_column_text(stmt, 1),
                  DeliveryState(rawValue: String(cString: state))?.releasesObligation == false
            else { continue }
            destinations.append(String(cString: id))
        }
        return any ? destinations : nil
    }

    func settleDelivery(
        _ receipt: DestinationDeliveryReceipt
    ) throws -> DeliverySettlement {
        let lookup = try store.prepare(
            "SELECT expected_records, state FROM delivery_obligations WHERE batch_id = ? AND destination_id = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(lookup) }
        bindText(lookup, 1, receipt.deliveryID.batchID.rawValue)
        bindText(lookup, 2, receipt.deliveryID.destinationID.rawValue)
        guard sqlite3_step(lookup) == SQLITE_ROW else {
            return DeliverySettlement(batchReleased: false)
        }
        let expected = Int(sqlite3_column_int64(lookup, 0))
        let prior = DeliveryState(rawValue: text(lookup, 1)) ?? .blockedNeedsUser
        guard !prior.releasesObligation else {
            return DeliverySettlement(batchReleased: false)
        }
        let state: DeliveryState
        if receipt.unconfirmed > 0,
           receipt.accepted + receipt.unconfirmed >= expected {
            state = .sentUnconfirmed
        } else if receipt.accepted >= expected {
            state = .acknowledged
        } else {
            return DeliverySettlement(batchReleased: false)
        }
        let update = try store.prepare(
            "UPDATE delivery_obligations SET state = ?, accepted_records = ?, unconfirmed_records = ? WHERE batch_id = ? AND destination_id = ?;"
        )
        defer { sqlite3_finalize(update) }
        bindText(update, 1, state.rawValue)
        sqlite3_bind_int64(update, 2, sqlite3_int64(receipt.accepted))
        sqlite3_bind_int64(update, 3, sqlite3_int64(receipt.unconfirmed))
        bindText(update, 4, receipt.deliveryID.batchID.rawValue)
        bindText(update, 5, receipt.deliveryID.destinationID.rawValue)
        try stepDone(update)

        let owed = try store.prepare(
            "SELECT COUNT(*) FROM delivery_obligations WHERE batch_id = ? AND state IN \(Self.owedStates);"
        )
        defer { sqlite3_finalize(owed) }
        bindText(owed, 1, receipt.deliveryID.batchID.rawValue)
        guard sqlite3_step(owed) == SQLITE_ROW,
              sqlite3_column_int64(owed, 0) == 0
        else {
            return DeliverySettlement(batchReleased: false)
        }
        let payload = try store.prepare(
            "SELECT payload_url FROM pending_batches WHERE batch_id = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(payload) }
        bindText(payload, 1, receipt.deliveryID.batchID.rawValue)
        guard sqlite3_step(payload) == SQLITE_ROW else {
            return DeliverySettlement(batchReleased: true)
        }
        let path = payloadPath(payload, 0)
        let delete = try store.prepare("DELETE FROM pending_batches WHERE batch_id = ?;")
        defer { sqlite3_finalize(delete) }
        bindText(delete, 1, receipt.deliveryID.batchID.rawValue)
        try stepDone(delete)
        return DeliverySettlement(batchReleased: true, payloadPathsToUnlink: [path])
    }

    func purgeDeliveries(destinationID: DestinationID) throws -> DeliverySettlement {
        let update = try store.prepare(
            "UPDATE delivery_obligations SET state = 'purged' WHERE destination_id = ? AND state IN \(Self.owedStates);"
        )
        defer { sqlite3_finalize(update) }
        bindText(update, 1, destinationID.rawValue)
        try stepDone(update)
        guard sqlite3_changes(store.db) > 0 else { return DeliverySettlement(batchReleased: false) }
        // The batches this destination no longer owes that nobody else is owed either.
        let released = """
            FROM pending_batches WHERE batch_id IN (
                SELECT batch_id FROM delivery_obligations WHERE destination_id = ?1 AND state = 'purged'
            ) AND NOT EXISTS (
                SELECT 1 FROM delivery_obligations o
                WHERE o.batch_id = pending_batches.batch_id AND o.state IN \(Self.owedStates)
            )
            """
        let select = try store.prepare("SELECT payload_url \(released) ORDER BY rowid;")
        defer { sqlite3_finalize(select) }
        bindText(select, 1, destinationID.rawValue)
        var paths: [String] = []
        while sqlite3_step(select) == SQLITE_ROW {
            paths.append(payloadPath(select, 0))
        }
        guard !paths.isEmpty else { return DeliverySettlement(batchReleased: false) }
        let delete = try store.prepare("DELETE \(released);")
        defer { sqlite3_finalize(delete) }
        bindText(delete, 1, destinationID.rawValue)
        try stepDone(delete)
        return DeliverySettlement(batchReleased: true, payloadPathsToUnlink: paths)
    }


    func pendingBatches() throws -> [PendingBatch] {
        let stmt = try store.prepare(
            "SELECT batch_id, payload_url, expected_records, byte_count, metric, created_at_epoch, range_start_day, range_end_day, eviction_class, range_time_zone FROM pending_batches ORDER BY rowid;"
        )
        defer { sqlite3_finalize(stmt) }
        var batches: [PendingBatch] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            batches.append(
                PendingBatch(
                    id: BatchID(rawValue: text(stmt, 0)),
                    payloadURL: payloadPath(stmt, 1),
                    expectedRecords: Int(sqlite3_column_int64(stmt, 2)),
                    byteCount: Int(sqlite3_column_int64(stmt, 3)),
                    metric: MetricID(rawValue: text(stmt, 4)),
                    createdAtEpoch: sqlite3_column_type(stmt, 5) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_double(stmt, 5),
                    rangeStartDay: optionalText(stmt, 6),
                    rangeEndDay: optionalText(stmt, 7),
                    rangeTimeZone: optionalText(stmt, 9),
                    evictionClass: QueueEvictionClass(rawValue: text(stmt, 8)) ?? .normal
                )
            )
        }
        return batches
    }

    func queuedBytes() throws -> Int {
        let stmt = try store.prepare("SELECT COALESCE(SUM(byte_count), 0) FROM pending_batches;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func loadGaps() throws -> [GapRecord] {
        let stmt = try store.prepare(
            "SELECT batch_id, range_description, metric, range_start_day, range_end_day, expected_records, range_time_zone FROM gaps ORDER BY rowid;"
        )
        defer { sqlite3_finalize(stmt) }
        var gaps: [GapRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            gaps.append(
                GapRecord(
                    batchID: BatchID(rawValue: text(stmt, 0)),
                    rangeDescription: text(stmt, 1),
                    metric: MetricID(rawValue: text(stmt, 2)),
                    rangeStartDay: optionalText(stmt, 3),
                    rangeEndDay: optionalText(stmt, 4),
                    rangeTimeZone: optionalText(stmt, 6),
                    expectedRecords: Int(sqlite3_column_int64(stmt, 5))
                )
            )
        }
        return gaps
    }

    func evict(_ batchID: BatchID, recording: GapRecord) throws {
        // The payload is going away, so nothing is owed for it any more. Leaving the
        // obligations behind would strand rows no destination can ever settle.
        let obligations = try store.prepare(
            "DELETE FROM delivery_obligations WHERE batch_id = ?;"
        )
        bindText(obligations, 1, batchID.rawValue)
        do {
            try stepDone(obligations)
            sqlite3_finalize(obligations)
        } catch {
            sqlite3_finalize(obligations)
            throw error
        }
        let delete = try store.prepare("DELETE FROM pending_batches WHERE batch_id = ?;")
        bindText(delete, 1, batchID.rawValue)
        do {
            try stepDone(delete)
            sqlite3_finalize(delete)
        } catch {
            sqlite3_finalize(delete)
            throw error
        }
        let stmt = try store.prepare(
            "INSERT INTO gaps (batch_id, range_description, metric, range_start_day, range_end_day, expected_records, range_time_zone) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(batch_id) DO UPDATE SET range_description = excluded.range_description, metric = excluded.metric, range_start_day = excluded.range_start_day, range_end_day = excluded.range_end_day, expected_records = excluded.expected_records, range_time_zone = excluded.range_time_zone;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, batchID.rawValue)
        bindText(stmt, 2, recording.rangeDescription)
        bindText(stmt, 3, recording.metric.rawValue)
        bindOptionalText(stmt, 4, recording.rangeStartDay)
        bindOptionalText(stmt, 5, recording.rangeEndDay)
        sqlite3_bind_int64(stmt, 6, sqlite3_int64(recording.expectedRecords))
        bindOptionalText(stmt, 7, recording.rangeTimeZone)
        try stepDone(stmt)
    }

    @discardableResult
    func recordDelivery(
        _ receipt: DeliveryReceipt,
        destinationID: DestinationID
    ) throws -> DeliverySettlement {
        let stmt = try store.prepare(
            """
            INSERT INTO deliveries (batch_id, destination_id, accepted, unconfirmed)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(batch_id, destination_id) DO UPDATE SET
                accepted = excluded.accepted,
                unconfirmed = excluded.unconfirmed;
            """
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, receipt.batchID.rawValue)
        bindText(stmt, 2, destinationID.rawValue)
        sqlite3_bind_int64(stmt, 3, sqlite3_int64(receipt.accepted))
        sqlite3_bind_int64(stmt, 4, sqlite3_int64(receipt.unconfirmed))
        try stepDone(stmt)
        guard receipt.unconfirmed == 0 else {
            return DeliverySettlement(batchReleased: false)
        }
        let owed = try store.prepare(
            "SELECT COUNT(*) FROM delivery_obligations WHERE batch_id = ?;"
        )
        defer { sqlite3_finalize(owed) }
        bindText(owed, 1, receipt.batchID.rawValue)
        if sqlite3_step(owed) == SQLITE_ROW, sqlite3_column_int64(owed, 0) > 0 {
            return DeliverySettlement(batchReleased: false)
        }
        let payload = try store.prepare(
            "SELECT payload_url FROM pending_batches WHERE batch_id = ? AND expected_records <= ? LIMIT 1;"
        )
        defer { sqlite3_finalize(payload) }
        bindText(payload, 1, receipt.batchID.rawValue)
        sqlite3_bind_int64(payload, 2, sqlite3_int64(receipt.accepted))
        guard sqlite3_step(payload) == SQLITE_ROW else {
            return DeliverySettlement(batchReleased: false)
        }
        let path = payloadPath(payload, 0)
        let delete = try store.prepare(
            "DELETE FROM pending_batches WHERE batch_id = ? AND expected_records <= ?;"
        )
        defer { sqlite3_finalize(delete) }
        bindText(delete, 1, receipt.batchID.rawValue)
        sqlite3_bind_int64(delete, 2, sqlite3_int64(receipt.accepted))
        try stepDone(delete)
        return DeliverySettlement(batchReleased: true, payloadPathsToUnlink: [path])
    }

    func deliveredAccepted() throws -> Int {
        // One read that fans out to N sinks is still one read. Coverage counts a
        // batch's best single destination, not the sum across destinations.
        let stmt = try store.prepare(
            """
            SELECT COALESCE(SUM(best), 0) FROM (
                SELECT MAX(accepted) AS best FROM deliveries GROUP BY batch_id
            );
            """
        )
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func deliveryAudit(batchID: BatchID) throws -> [DeliveryAuditRow] {
        let stmt = try store.prepare(
            """
            SELECT destination_id, accepted, unconfirmed FROM deliveries
            WHERE batch_id = ? ORDER BY destination_id;
            """
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, batchID.rawValue)
        var rows: [DeliveryAuditRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(
                DeliveryAuditRow(
                    deliveryID: DeliveryID(
                        batchID: batchID,
                        destinationID: DestinationID(rawValue: text(stmt, 0))
                    ),
                    accepted: Int(sqlite3_column_int64(stmt, 1)),
                    unconfirmed: Int(sqlite3_column_int64(stmt, 2))
                )
            )
        }
        return rows
    }

    func appendJournal(_ event: RunEvent) throws {
        let stmt = try store.prepare(
            "INSERT INTO journal (run_id, outcome, detail, trigger, samples_read, samples_committed, samples_acked, wall_time_epoch, error_class, projected_at_epoch, history_facts) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, event.runID.rawValue)
        bindText(stmt, 2, event.outcomeKind)
        bindText(stmt, 3, event.detail)
        bindText(stmt, 4, event.trigger.rawValue)
        sqlite3_bind_int64(stmt, 5, sqlite3_int64(event.samplesRead))
        sqlite3_bind_int64(stmt, 6, sqlite3_int64(event.samplesCommitted))
        sqlite3_bind_int64(stmt, 7, sqlite3_int64(event.samplesAcked))
        sqlite3_bind_double(stmt, 8, event.wallTimeEpoch)
        if let errorClass = event.errorClass {
            bindText(stmt, 9, errorClass)
        } else {
            sqlite3_bind_null(stmt, 9)
        }
        if let projected = event.projectedAtEpoch {
            sqlite3_bind_double(stmt, 10, projected)
        } else {
            sqlite3_bind_null(stmt, 10)
        }
        var facts = event.facts
        facts.payloadPath = facts.payloadPath.map(store.storedPayloadPath)
        bindOptionalText(stmt, 11, facts.jsonString())
        try stepDone(stmt)
        // OBS-02: enforced here because this is the one place every journal row goes
        // through. Six call sites across the engine append runs, census records, queue
        // expiries and type purges; a sweep any of them had to remember to call is a
        // sweep that eventually does not get called.
        _ = try pruneJournal(
            sinceEpoch: newestJournalEpoch() - JournalRetention.seconds,
            maximumRuns: JournalRetention.runs
        )
    }

    func upsertOpenRun(_ run: OpenRun) throws {
        let stmt = try store.prepare(
            """
            INSERT INTO open_runs (
                destination_id, metric, phase, trigger, started_at_epoch,
                samples_read, samples_committed, samples_acked
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(destination_id, metric) DO UPDATE SET
                phase = excluded.phase,
                trigger = excluded.trigger,
                started_at_epoch = excluded.started_at_epoch,
                samples_read = excluded.samples_read,
                samples_committed = excluded.samples_committed,
                samples_acked = excluded.samples_acked;
            """
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, run.destinationID)
        bindText(stmt, 2, run.metric.rawValue)
        bindText(stmt, 3, run.phase)
        bindText(stmt, 4, run.trigger.rawValue)
        sqlite3_bind_double(stmt, 5, run.startedAtEpoch)
        sqlite3_bind_int64(stmt, 6, sqlite3_int64(run.samplesRead))
        sqlite3_bind_int64(stmt, 7, sqlite3_int64(run.samplesCommitted))
        sqlite3_bind_int64(stmt, 8, sqlite3_int64(run.samplesAcked))
        try stepDone(stmt)
    }

    func loadOpenRuns() throws -> [OpenRun] {
        let stmt = try store.prepare(
            """
            SELECT destination_id, metric, phase, trigger, started_at_epoch,
                   samples_read, samples_committed, samples_acked
            FROM open_runs
            ORDER BY started_at_epoch, destination_id, metric;
            """
        )
        defer { sqlite3_finalize(stmt) }
        var rows: [OpenRun] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(
                OpenRun(
                    destinationID: text(stmt, 0),
                    metric: MetricID(rawValue: text(stmt, 1)),
                    phase: text(stmt, 2),
                    trigger: RunTrigger(rawValue: text(stmt, 3)) ?? .manual,
                    startedAtEpoch: sqlite3_column_double(stmt, 4),
                    samplesRead: Int(sqlite3_column_int64(stmt, 5)),
                    samplesCommitted: Int(sqlite3_column_int64(stmt, 6)),
                    samplesAcked: Int(sqlite3_column_int64(stmt, 7))
                )
            )
        }
        return rows
    }

    func closeOpenRun(destinationID: String, metric: MetricID) throws {
        let stmt = try store.prepare(
            "DELETE FROM open_runs WHERE destination_id = ? AND metric = ?;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, destinationID)
        bindText(stmt, 2, metric.rawValue)
        try stepDone(stmt)
    }

    func appendFreshnessLatency(_ observation: RunFreshnessLatency) throws {
        let stmt = try store.prepare(
            """
            INSERT INTO freshness_latencies (
                run_id, destination_id, freshness_class, first_observed_at_epoch,
                observation_latency_seconds, delivery_latency_seconds, recorded_at_epoch
            ) VALUES (?, ?, ?, ?, ?, ?, ?);
            """
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, observation.runID.rawValue)
        bindText(stmt, 2, observation.destinationID)
        bindText(stmt, 3, observation.freshnessClass.rawValue)
        sqlite3_bind_double(stmt, 4, observation.firstObservedAtEpoch)
        sqlite3_bind_double(stmt, 5, observation.observationLatencySeconds)
        sqlite3_bind_double(stmt, 6, observation.deliveryLatencySeconds)
        sqlite3_bind_double(stmt, 7, observation.recordedAtEpoch)
        try stepDone(stmt)

        let prune = try store.prepare(
            """
            DELETE FROM freshness_latencies
            WHERE destination_id = ? AND freshness_class = ?
              AND id NOT IN (
                SELECT id FROM freshness_latencies
                WHERE destination_id = ? AND freshness_class = ?
                ORDER BY id DESC LIMIT 10000
              );
            """
        )
        defer { sqlite3_finalize(prune) }
        bindText(prune, 1, observation.destinationID)
        bindText(prune, 2, observation.freshnessClass.rawValue)
        bindText(prune, 3, observation.destinationID)
        bindText(prune, 4, observation.freshnessClass.rawValue)
        try stepDone(prune)
    }

    func loadFreshnessLatencies(
        destinationID: String,
        freshnessClass: FreshnessClass
    ) throws -> [RunFreshnessLatency] {
        let stmt = try store.prepare(
            """
            SELECT run_id, first_observed_at_epoch, observation_latency_seconds,
                   delivery_latency_seconds, recorded_at_epoch
            FROM freshness_latencies
            WHERE destination_id = ? AND freshness_class = ?
            ORDER BY recorded_at_epoch, id;
            """
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, destinationID)
        bindText(stmt, 2, freshnessClass.rawValue)
        var observations: [RunFreshnessLatency] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let observation = RunFreshnessLatency(
                runID: RunID(rawValue: text(stmt, 0)),
                destinationID: destinationID,
                freshnessClass: freshnessClass,
                firstObservedAtEpoch: sqlite3_column_double(stmt, 1),
                observationLatencySeconds: sqlite3_column_double(stmt, 2),
                deliveryLatencySeconds: sqlite3_column_double(stmt, 3),
                recordedAtEpoch: sqlite3_column_double(stmt, 4)
            ) else {
                continue
            }
            observations.append(observation)
        }
        return observations
    }

    /// The table's own newest row rather than the wall clock: retention then stays
    /// deterministic under test and cannot be moved by a device whose clock jumped.
    private func newestJournalEpoch() throws -> TimeInterval {
        let stmt = try store.prepare("SELECT MAX(wall_time_epoch) FROM journal;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_double(stmt, 0)
    }

    func pruneJournal(sinceEpoch: TimeInterval, maximumRuns: Int) throws -> Int {
        var removed = 0

        let byAge = try store.prepare("DELETE FROM journal WHERE wall_time_epoch < ?;")
        defer { sqlite3_finalize(byAge) }
        sqlite3_bind_double(byAge, 1, sinceEpoch)
        try stepDone(byAge)
        removed += Int(sqlite3_changes(store.db))

        // `id` is the insertion order, so the newest rows are the highest ids. Offset
        // rather than a count keeps this one statement regardless of table size.
        let byCount = try store.prepare(
            """
            DELETE FROM journal WHERE id NOT IN (
                SELECT id FROM journal ORDER BY id DESC LIMIT ?
            );
            """
        )
        defer { sqlite3_finalize(byCount) }
        sqlite3_bind_int64(byCount, 1, sqlite3_int64(max(0, maximumRuns)))
        try stepDone(byCount)
        removed += Int(sqlite3_changes(store.db))

        return removed
    }

    func unprojectedJournal(limit: Int) throws -> [RunEvent] {
        let stmt = try store.prepare(
            "SELECT run_id, outcome, detail, trigger, samples_read, samples_committed, samples_acked, wall_time_epoch, error_class, projected_at_epoch, history_facts, id FROM journal WHERE projected_at_epoch IS NULL ORDER BY id LIMIT ?;"
        )
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, sqlite3_int64(max(0, limit)))
        return try readJournalRows(stmt)
    }

    func markJournalProjected(journalIDs: [Int64], atEpoch: TimeInterval) throws {
        let stmt = try store.prepare(
            "UPDATE journal SET projected_at_epoch = ? WHERE id = ? AND projected_at_epoch IS NULL;"
        )
        defer { sqlite3_finalize(stmt) }
        for journalID in journalIDs {
            sqlite3_reset(stmt)
            sqlite3_bind_double(stmt, 1, atEpoch)
            sqlite3_bind_int64(stmt, 2, journalID)
            try stepDone(stmt)
        }
    }

    func appendLedger(_ entry: EgressEntry) throws {
        let head = try ledgerHead()
        let sealed = LedgerChain.seal(
            entry,
            sequence: head.sequence + 1,
            previousHash: head.hash
        )
        let stmt = try store.prepare(
            "INSERT INTO ledger (destination, sample_count, outcome, sequence, previous_hash, entry_hash, byte_count, detail, wall_time_epoch) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sealed.destination)
        sqlite3_bind_int64(stmt, 2, sqlite3_int64(sealed.sampleCount))
        bindText(stmt, 3, sealed.outcomeKind)
        sqlite3_bind_int64(stmt, 4, sqlite3_int64(sealed.sequence))
        bindText(stmt, 5, sealed.previousHash)
        bindText(stmt, 6, sealed.entryHash)
        sqlite3_bind_int64(stmt, 7, sqlite3_int64(sealed.byteCount))
        bindText(stmt, 8, sealed.detail)
        sqlite3_bind_double(stmt, 9, sealed.wallTimeEpoch)
        try stepDone(stmt)
    }

    private func ledgerHead() throws -> (sequence: Int, hash: String) {
        let stmt = try store.prepare(
            "SELECT sequence, entry_hash FROM ledger ORDER BY id DESC LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return (0, LedgerChain.genesisHash)
        }
        return (Int(sqlite3_column_int64(stmt, 0)), text(stmt, 1))
    }

    func loadLedger() throws -> [EgressEntry] {
        let stmt = try store.prepare(
            "SELECT destination, sample_count, outcome, sequence, previous_hash, entry_hash, byte_count, detail, wall_time_epoch FROM ledger ORDER BY id;"
        )
        defer { sqlite3_finalize(stmt) }
        var entries: [EgressEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            entries.append(
                EgressEntry(
                    destination: text(stmt, 0),
                    sampleCount: Int(sqlite3_column_int64(stmt, 1)),
                    outcomeKind: text(stmt, 2),
                    byteCount: Int(sqlite3_column_int64(stmt, 6)),
                    detail: text(stmt, 7),
                    wallTimeEpoch: sqlite3_column_double(stmt, 8),
                    sequence: Int(sqlite3_column_int64(stmt, 3)),
                    previousHash: text(stmt, 4),
                    entryHash: text(stmt, 5)
                )
            )
        }
        return entries
    }

    func upsertCensus(_ row: CensusRow) throws {
        let stmt = try store.prepare(
            "INSERT INTO census (metric, day, sample_count, digest) VALUES (?, ?, ?, ?) ON CONFLICT(metric, day) DO UPDATE SET sample_count = excluded.sample_count, digest = excluded.digest;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, row.metric.rawValue)
        bindText(stmt, 2, row.day)
        sqlite3_bind_int64(stmt, 3, sqlite3_int64(row.sampleCount))
        bindText(stmt, 4, row.digest)
        try stepDone(stmt)
    }

    func loadCensus(metric: MetricID, day: String) throws -> CensusRow? {
        let stmt = try store.prepare(
            "SELECT sample_count, digest FROM census WHERE metric = ? AND day = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        bindText(stmt, 2, day)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let count = Int(sqlite3_column_int64(stmt, 0))
        let digest: String
        if let cStr = sqlite3_column_text(stmt, 1) {
            digest = String(cString: cStr)
        } else {
            digest = ""
        }
        return CensusRow(metric: metric, day: day, sampleCount: count, digest: digest)
    }

    func loadCensusDays(metric: MetricID) throws -> [String] {
        let stmt = try store.prepare(
            "SELECT day FROM census WHERE metric = ? ORDER BY day;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        var days: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            days.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return days
    }

    func markDirty(metric: MetricID, day: String) throws {
        let stmt = try store.prepare("INSERT OR IGNORE INTO dirty (metric, day) VALUES (?, ?);")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        bindText(stmt, 2, day)
        try stepDone(stmt)
    }

    func dirtyDays(metric: MetricID) throws -> [String] {
        let stmt = try store.prepare("SELECT day FROM dirty WHERE metric = ? ORDER BY day;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        var days: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            days.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return days
    }

    func clearDirty(metric: MetricID, day: String) throws {
        let stmt = try store.prepare("DELETE FROM dirty WHERE metric = ? AND day = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        bindText(stmt, 2, day)
        try stepDone(stmt)
    }

    func upsertEmittedIndex(_ row: EmittedIndexRow) throws {
        let stmt = try store.prepare(
            "INSERT INTO emitted_index (uuid, metric, day, digest, batch_id) VALUES (?, ?, ?, ?, ?) ON CONFLICT(uuid) DO UPDATE SET metric = excluded.metric, day = excluded.day, digest = excluded.digest, batch_id = excluded.batch_id;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, row.uuid)
        bindText(stmt, 2, row.metric.rawValue)
        bindText(stmt, 3, row.day)
        bindText(stmt, 4, row.digest)
        bindText(stmt, 5, row.batchID.rawValue)
        try stepDone(stmt)
    }

    func loadEmittedIndex(uuid: String) throws -> EmittedIndexRow? {
        let stmt = try store.prepare(
            "SELECT metric, day, digest, batch_id FROM emitted_index WHERE uuid = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, uuid)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return EmittedIndexRow(
            uuid: uuid,
            metric: MetricID(rawValue: text(stmt, 0)),
            day: text(stmt, 1),
            digest: text(stmt, 2),
            batchID: BatchID(rawValue: text(stmt, 3))
        )
    }

    func removeEmittedIndex(uuid: String) throws {
        let stmt = try store.prepare("DELETE FROM emitted_index WHERE uuid = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, uuid)
        try stepDone(stmt)
    }

    func loadEmittedIndex(metric: MetricID, day: String) throws -> [EmittedIndexRow] {
        let stmt = try store.prepare(
            "SELECT uuid, digest, batch_id FROM emitted_index WHERE metric = ? AND day = ? ORDER BY uuid;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        bindText(stmt, 2, day)
        var rows: [EmittedIndexRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(
                EmittedIndexRow(
                    uuid: text(stmt, 0),
                    metric: metric,
                    day: day,
                    digest: text(stmt, 1),
                    batchID: BatchID(rawValue: text(stmt, 2))
                )
            )
        }
        return rows
    }

    func latestEmittedDay(metric: MetricID) throws -> String? {
        let stmt = try store.prepare(
            "SELECT day FROM emitted_index WHERE metric = ? ORDER BY day DESC LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return text(stmt, 0)
    }

    func emittedIndexRowCount() throws -> Int {
        let stmt = try store.prepare("SELECT COUNT(*) FROM emitted_index;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func oldestEvictableEmittedDay(excluding metrics: Set<MetricID>) throws -> String? {
        try emittedIndexMinDay(excluding: metrics)
    }

    func emittedIndexMetrics(day: String, excluding metrics: Set<MetricID>) throws -> [MetricID] {
        let listed = metrics.sorted { $0.rawValue < $1.rawValue }
        let sql: String
        if listed.isEmpty {
            sql = "SELECT DISTINCT metric FROM emitted_index WHERE day = ? ORDER BY metric;"
        } else {
            let placeholders = Array(repeating: "?", count: listed.count).joined(separator: ",")
            sql = "SELECT DISTINCT metric FROM emitted_index WHERE day = ? AND metric NOT IN (\(placeholders)) ORDER BY metric;"
        }
        let stmt = try store.prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        for (offset, metric) in listed.enumerated() {
            bindText(stmt, Int32(offset + 2), metric.rawValue)
        }
        var ids: [MetricID] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(MetricID(rawValue: text(stmt, 0)))
        }
        return ids
    }

    func removeEmittedIndex(day: String, excluding metrics: Set<MetricID>) throws {
        let listed = metrics.sorted { $0.rawValue < $1.rawValue }
        let sql: String
        if listed.isEmpty {
            sql = "DELETE FROM emitted_index WHERE day = ?;"
        } else {
            let placeholders = Array(repeating: "?", count: listed.count).joined(separator: ",")
            sql = "DELETE FROM emitted_index WHERE day = ? AND metric NOT IN (\(placeholders));"
        }
        let stmt = try store.prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        for (offset, metric) in listed.enumerated() {
            bindText(stmt, Int32(offset + 2), metric.rawValue)
        }
        try stepDone(stmt)
    }

    func emittedIndexHorizonDay(excluding metrics: Set<MetricID>) throws -> String? {
        try emittedIndexMinDay(excluding: metrics)
    }

    func loadIndexHorizonDay() throws -> String? {
        try loadStateMeta("indexHorizonDay")
    }

    func upsertIndexHorizonDay(_ day: String) throws {
        try upsertStateMeta("indexHorizonDay", value: day)
    }

    func loadVerifiedThroughDay(metric: MetricID) throws -> String? {
        try loadStateMeta("verifiedThrough:\(metric.rawValue)")
    }

    func clampVerifiedThroughDay(metric: MetricID, horizonDay: String) throws {
        let key = "verifiedThrough:\(metric.rawValue)"
        if let current = try loadStateMeta(key) {
            try upsertStateMeta(key, value: current < horizonDay ? current : horizonDay)
        } else {
            try upsertStateMeta(key, value: horizonDay)
        }
    }

    private func emittedIndexMinDay(excluding metrics: Set<MetricID>) throws -> String? {
        let listed = metrics.sorted { $0.rawValue < $1.rawValue }
        let sql: String
        if listed.isEmpty {
            sql = "SELECT MIN(day) FROM emitted_index;"
        } else {
            let placeholders = Array(repeating: "?", count: listed.count).joined(separator: ",")
            sql = "SELECT MIN(day) FROM emitted_index WHERE metric NOT IN (\(placeholders));"
        }
        let stmt = try store.prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (offset, metric) in listed.enumerated() {
            bindText(stmt, Int32(offset + 1), metric.rawValue)
        }
        guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
            return nil
        }
        return text(stmt, 0)
    }

    private func loadStateMeta(_ key: String) throws -> String? {
        let stmt = try store.prepare("SELECT value FROM state_meta WHERE key = ? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return text(stmt, 0)
    }

    private func upsertStateMeta(_ key: String, value: String) throws {
        let stmt = try store.prepare(
            "INSERT INTO state_meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        bindText(stmt, 2, value)
        try stepDone(stmt)
    }

    func loadCurrentDaySent(destinationID: String, metric: MetricID) throws -> String? {
        try loadStateMeta("current_day:\(destinationID):\(metric.rawValue)")
    }

    func saveCurrentDaySent(destinationID: String, metric: MetricID, day: String) throws {
        try upsertStateMeta("current_day:\(destinationID):\(metric.rawValue)", value: day)
    }

    func pinDayZone(_ candidate: String) throws -> String {
        if let pinned = try loadStateMeta("day_zone") { return pinned }
        // Day labels written before the pin existed are UTC days.
        var hasDays = false
        for table in ["census", "emitted_index", "dirty", "pending_batches", "gaps", "backfill_checkpoints"] {
            let stmt = try store.prepare("SELECT 1 FROM \(table) LIMIT 1;")
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                hasDays = true
                break
            }
        }
        let pinned = hasDays ? "UTC" : candidate
        try upsertStateMeta("day_zone", value: pinned)
        return pinned
    }

    func repinDayZone(_ zone: String) throws {
        for table in ["cursors", "census", "dirty", "emitted_index", "backfill_checkpoints", "anchor_holds", "gaps"] {
            try store.exec("DELETE FROM \(table);")
        }
        try store.exec(
            "DELETE FROM state_meta WHERE key = 'indexHorizonDay' OR key LIKE 'verifiedThrough:%' OR key LIKE 'current_day:%';"
        )
        try upsertStateMeta("day_zone", value: zone)
    }

    func loadAggregateEmitSeq(bucketKey: String) throws -> Int? {
        let stmt = try store.prepare(
            "SELECT emit_seq FROM aggregate_emit WHERE bucket_key = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, bucketKey)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func upsertAggregateEmitSeq(bucketKey: String, emitSeq: Int) throws {
        let stmt = try store.prepare(
            "INSERT INTO aggregate_emit (bucket_key, emit_seq) VALUES (?, ?) ON CONFLICT(bucket_key) DO UPDATE SET emit_seq = excluded.emit_seq;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, bucketKey)
        sqlite3_bind_int64(stmt, 2, sqlite3_int64(emitSeq))
        try stepDone(stmt)
    }

    func loadJournal() throws -> [RunEvent] {
        let stmt = try store.prepare(
            "SELECT run_id, outcome, detail, trigger, samples_read, samples_committed, samples_acked, wall_time_epoch, error_class, projected_at_epoch, history_facts, id FROM journal ORDER BY id;"
        )
        defer { sqlite3_finalize(stmt) }
        return try readJournalRows(stmt)
    }

    private func readJournalRows(_ stmt: OpaquePointer) throws -> [RunEvent] {
        var events: [RunEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            events.append(
                RunEvent(
                    runID: RunID(rawValue: text(stmt, 0)),
                    outcomeKind: text(stmt, 1),
                    detail: text(stmt, 2),
                    trigger: RunTrigger(rawValue: text(stmt, 3)) ?? .manual,
                    samplesRead: Int(sqlite3_column_int64(stmt, 4)),
                    samplesCommitted: Int(sqlite3_column_int64(stmt, 5)),
                    samplesAcked: Int(sqlite3_column_int64(stmt, 6)),
                    wallTimeEpoch: sqlite3_column_double(stmt, 7),
                    errorClass: sqlite3_column_type(stmt, 8) == SQLITE_NULL
                        ? nil
                        : text(stmt, 8),
                    projectedAtEpoch: sqlite3_column_type(stmt, 9) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_double(stmt, 9),
                    facts: resolvedFacts(RunHistoryFacts.decode(
                        sqlite3_column_type(stmt, 10) == SQLITE_NULL
                            ? nil
                            : text(stmt, 10)
                    )),
                    journalID: sqlite3_column_int64(stmt, 11)
                )
            )
        }
        return events
    }

    func loadTypeStatus(metric: MetricID) throws -> TypeStatus? {
        let stmt = try store.prepare(
            "SELECT disabled, reason, generation FROM type_status WHERE metric = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return TypeStatus(
            metric: metric,
            disabled: sqlite3_column_int64(stmt, 0) != 0,
            reason: text(stmt, 1),
            generation: UInt32(clamping: sqlite3_column_int64(stmt, 2))
        )
    }

    func upsertTypeStatus(_ status: TypeStatus) throws {
        let stmt = try store.prepare(
            "INSERT INTO type_status (metric, disabled, reason, generation) VALUES (?, ?, ?, ?) ON CONFLICT(metric) DO UPDATE SET disabled = excluded.disabled, reason = excluded.reason, generation = excluded.generation;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, status.metric.rawValue)
        sqlite3_bind_int64(stmt, 2, status.disabled ? 1 : 0)
        bindText(stmt, 3, status.reason)
        sqlite3_bind_int64(stmt, 4, Int64(status.generation))
        try stepDone(stmt)
    }

    func loadAnchorHold(metric: MetricID) throws -> AnchorHold? {
        let stmt = try store.prepare(
            "SELECT reason, detected_at_epoch, observed_samples, last_emitted_day, decision FROM anchor_holds WHERE metric = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return hold(from: stmt, metric: metric)
    }

    func loadAnchorHolds() throws -> [AnchorHold] {
        let stmt = try store.prepare(
            "SELECT reason, detected_at_epoch, observed_samples, last_emitted_day, decision, metric FROM anchor_holds ORDER BY metric;"
        )
        defer { sqlite3_finalize(stmt) }
        var holds: [AnchorHold] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            holds.append(hold(from: stmt, metric: MetricID(rawValue: text(stmt, 5))))
        }
        return holds
    }

    private func hold(from stmt: OpaquePointer, metric: MetricID) -> AnchorHold {
        AnchorHold(
            metric: metric,
            // An unreadable reason still holds the metric. Forgetting why we stopped is
            // not a reason to start re-exporting again.
            reason: AnchorHold.Reason(rawValue: text(stmt, 0)) ?? .cursorLost,
            detectedAtEpoch: sqlite3_column_double(stmt, 1),
            observedSamples: Int(sqlite3_column_int64(stmt, 2)),
            lastEmittedDay: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : text(stmt, 3),
            decision: sqlite3_column_type(stmt, 4) == SQLITE_NULL
                ? nil
                : AnchorHold.Decision(rawValue: text(stmt, 4))
        )
    }

    func upsertAnchorHold(_ hold: AnchorHold) throws {
        let stmt = try store.prepare(
            "INSERT INTO anchor_holds (metric, reason, detected_at_epoch, observed_samples, last_emitted_day, decision) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(metric) DO UPDATE SET reason = excluded.reason, detected_at_epoch = excluded.detected_at_epoch, observed_samples = excluded.observed_samples, last_emitted_day = excluded.last_emitted_day, decision = excluded.decision;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, hold.metric.rawValue)
        bindText(stmt, 2, hold.reason.rawValue)
        sqlite3_bind_double(stmt, 3, hold.detectedAtEpoch)
        sqlite3_bind_int64(stmt, 4, Int64(hold.observedSamples))
        if let day = hold.lastEmittedDay {
            bindText(stmt, 5, day)
        } else {
            sqlite3_bind_null(stmt, 5)
        }
        if let decision = hold.decision {
            bindText(stmt, 6, decision.rawValue)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        try stepDone(stmt)
    }

    func clearAnchorHold(metric: MetricID) throws {
        let stmt = try store.prepare("DELETE FROM anchor_holds WHERE metric = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, metric.rawValue)
        try stepDone(stmt)
    }

    func loadDestinationScope(destinationID: String) throws -> DestinationExportScope? {
        let stmt = try store.prepare(
            "SELECT payload FROM destination_scopes WHERE destination_id = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, destinationID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        // SEC-16: bytes we cannot read grant nothing. Returning nil instead would read as
        // "never configured" and invite the app migration to write a default grant over a
        // scope somebody chose.
        let payload = blob(stmt, 0)
        if let stored = try? DestinationScopePayload.decoded(
            payload,
            destinationID: destinationID
        ) {
            return stored
        }
        return try DestinationExportScope(destinationID: destinationID)
    }

    func upsertDestinationScope(_ scope: DestinationExportScope) throws {
        let stmt = try store.prepare(
            "INSERT INTO destination_scopes (destination_id, payload) VALUES (?, ?) ON CONFLICT(destination_id) DO UPDATE SET payload = excluded.payload;"
        )
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, scope.destinationID)
        bindBlob(stmt, 2, try DestinationScopePayload.encoded(scope))
        try stepDone(stmt)
    }

    func loadDestinationBreaker(destinationID: String) throws -> Data? {
        guard let text = try loadStateMeta("breaker:\(destinationID)") else { return nil }
        return Data(text.utf8)
    }

    func upsertDestinationBreaker(destinationID: String, bytes: Data) throws {
        try upsertStateMeta("breaker:\(destinationID)", value: String(decoding: bytes, as: UTF8.self))
    }

    func purgeMetricState(metric: MetricID) throws {
        for table in ["cursors", "census", "dirty", "emitted_index", "anchor_holds"] {
            let stmt = try store.prepare("DELETE FROM \(table) WHERE metric = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, metric.rawValue)
            try stepDone(stmt)
        }
    }

    func wipe(atEpoch: TimeInterval) throws -> [String] {
        let stmt = try store.prepare("SELECT payload_url FROM pending_batches;")
        defer { sqlite3_finalize(stmt) }
        var urls: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            urls.append(payloadPath(stmt, 0))
        }
        let ledger = try loadLedger()
        let destroyedCount = ledger.count
        let previousHead = ledger.last?.entryHash ?? LedgerChain.genesisHash
        for table in [
            "journal", "ledger", "cursors", "census", "dirty", "pending_batches",
            "deliveries", "gaps", "emitted_index", "aggregate_emit", "type_status",
            "backfill_checkpoints", "anchor_holds", "destination_scopes",
            "freshness_latencies", "state_meta", "open_runs",
        ] {
            try store.exec("DELETE FROM \(table);")
        }
        try appendLedger(
            EgressEntry(
                destination: "local-device",
                sampleCount: 0,
                outcomeKind: "genesis_after_wipe",
                detail: "destroyed_count=\(destroyedCount) previous_head=\(previousHead)",
                wallTimeEpoch: atEpoch
            )
        )
        return urls
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
    }

    private func bindOptionalText(
        _ stmt: OpaquePointer,
        _ index: Int32,
        _ value: String?
    ) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindBlob(_ stmt: OpaquePointer, _ index: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(data.count), sqliteTransient)
        }
    }

    private func blob(_ stmt: OpaquePointer, _ index: Int32) -> Data {
        guard let ptr = sqlite3_column_blob(stmt, index) else { return Data() }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return Data(bytes: ptr, count: count)
    }

    private func text(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let value = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: value)
    }

    private func optionalText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return text(stmt, index)
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let status = sqlite3_step(stmt)
        guard status == SQLITE_DONE else {
            throw StorageError.execFailed("step \(status)")
        }
    }
}

/// One row, one scope: the document wrapper belongs to the preference file, not to a
/// table that already keys by destination.
private enum DestinationScopePayload {
    static func encoded(_ scope: DestinationExportScope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(scope)
    }

    static func decoded(_ data: Data, destinationID: String) throws -> DestinationExportScope {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let stored = try decoder.decode(DestinationExportScope.self, from: data)
        guard stored.destinationID == destinationID else {
            throw StorageError.execFailed("destination scope identity mismatch")
        }
        // The synthesised decoder skips the initialiser, so the interval check has to run
        // here: a range the type rejects is not one the row gets to keep.
        return try DestinationExportScope(
            destinationID: stored.destinationID,
            metrics: stored.metrics,
            startInclusive: stored.startInclusive,
            endExclusive: stored.endExclusive
        )
    }
}
