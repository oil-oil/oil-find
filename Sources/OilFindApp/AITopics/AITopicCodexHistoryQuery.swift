import Foundation
import SQLite3

struct AITopicCodexHistoryQuery {
    private let source: AITopicSQL
    private let ordinal: String
    private let updateIndex: String?

    init(source: AITopicSQL, hasUpdateOrdinal: Bool) {
        self.source = source
        ordinal = hasUpdateOrdinal ? "COALESCE(updated_at_ordinal,rollout_ordinal)" : "rollout_ordinal"
        updateIndex = hasUpdateOrdinal ? (try? Self.findUpdateIndex(source)) : nil
    }

    func messages(threadID: String, offset: Int64, upperBound: Int64) throws -> AITopicStatement {
        // Both bounds are inclusive. A rebuild uses -1 regardless of the previous cursor.
        let statement: AITopicStatement
        if let updateIndex, offset >= 0, upperBound >= offset, upperBound - offset < 256,
           let indexed = try? prepare(ordinal: "updated_at_ordinal", index: updateIndex) {
            statement = indexed
        } else {
            statement = try prepare(ordinal: ordinal)
        }
        statement.bind([threadID])
        sqlite3_bind_int64(statement.handle, 2, offset)
        return statement
    }

    private func prepare(ordinal: String, index: String? = nil) throws -> AITopicStatement {
        let indexedBy = index.map { " INDEXED BY " + $0 } ?? ""
        return try source.prepare("""
            SELECT item_id,item_json,\(ordinal) FROM thread_items\(indexedBy)
            WHERE thread_id=? AND \(ordinal)>=? AND item_type IN ('userMessage','agentMessage')
            ORDER BY rollout_ordinal
            """)
    }

    private static func findUpdateIndex(_ source: AITopicSQL) throws -> String? {
        for column in ["thread_id", "rollout_ordinal", "updated_at_ordinal"] {
            var type: UnsafePointer<CChar>?
            var collation: UnsafePointer<CChar>?
            var notNull: Int32 = 0
            guard sqlite3_table_column_metadata(source.db, "main", "thread_items", column,
                                               &type, &collation, &notNull, nil, nil) == SQLITE_OK,
                  let collation, String(cString: collation).uppercased() == "BINARY" else { return nil }
            // Direct comparison applies column affinity, while COALESCE does not.
            if column == "updated_at_ordinal" {
                guard notNull != 0, let type, String(cString: type).uppercased() == "INTEGER" else { return nil }
            }
        }

        // A different scan order must not change the order of equal rollout ordinals.
        let indexes = try source.prepare("""
            SELECT idx.name, second.name, second."notnull"
            FROM pragma_index_list('thread_items') AS idx
            JOIN pragma_index_xinfo(idx.name) AS first
                ON first.seqno=0 AND first.name='thread_id' AND first.coll='BINARY'
            JOIN pragma_index_xinfo(idx.name) AS ordering
                ON ordering.seqno=1 AND ordering.coll='BINARY'
            JOIN pragma_table_info('thread_items') AS second ON second.cid=ordering.cid
            WHERE idx.partial=0
              AND (second.name='updated_at_ordinal' OR (
                  second.name='rollout_ordinal' AND idx."unique"=1
                  AND NOT EXISTS (SELECT 1 FROM pragma_index_xinfo(idx.name) WHERE seqno>=2 AND key=1)
              ))
            ORDER BY idx.name
            """)
        var updateIndex: String?
        var uniqueRollout = false
        while try indexes.next() {
            if indexes.text(1) == "rollout_ordinal" {
                uniqueRollout = indexes.int(2) != 0
            } else if updateIndex == nil {
                updateIndex = "\"" + indexes.text(0).replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
        }
        return uniqueRollout ? updateIndex : nil
    }
}
