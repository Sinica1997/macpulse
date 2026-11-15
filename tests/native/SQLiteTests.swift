// SQLite 封装：事务、绑定与取值、表结构查询。
// 性能历史存储和旧数据迁移都建立在这一层之上，这里用临时目录里的数据库逐项确认它的约定。

import Foundation
import SQLite3

private func openDatabase(_ directory: URL, _ name: String = "test.db") throws -> SQLiteDatabase {
    try SQLiteDatabase(path: directory.appendingPathComponent(name).path)
}

private struct Interrupted: Error {}

func runSQLiteTests() {
    test("SQLite：事务正常结束时提交，另一个连接可以读到") {
        try withTemporaryDirectory { directory in
            let db = try openDatabase(directory)
            try db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
            try db.transaction {
                try db.prepare("INSERT INTO items(name) VALUES(?)").bind(1, "a").run()
                try db.prepare("INSERT INTO items(name) VALUES(?)").bind(1, "b").run()
            }
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 2)
            expectEqual(db.lastInsertRowID, 2)
            // 界面的查询走独立的只读连接：提交之后才看得到
            let reader = try SQLiteDatabase(path: db.path, readOnly: true)
            expectEqual(reader.scalarInt("SELECT count(*) FROM items"), 2)
        }
    }

    test("SQLite：事务中途出错时全部回滚，并把错误原样抛给调用方") {
        try withTemporaryDirectory { directory in
            let db = try openDatabase(directory)
            try db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
            var caught: Error?
            do {
                try db.transaction {
                    try db.prepare("INSERT INTO items(name) VALUES(?)").bind(1, "lost").run()
                    throw Interrupted()
                }
            } catch { caught = error }
            expect(caught is Interrupted, "得到 \(String(describing: caught))")
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 0)

            // 回滚之后没有遗留未结束的事务：同一个连接可以马上开始下一个
            try db.transaction { try db.prepare("INSERT INTO items(name) VALUES(?)").bind(1, "kept").run() }
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 1)

            // 语句本身失败（违反 NOT NULL）时，同一事务里已经执行的写入也一并撤销
            var failure: SQLiteError?
            do {
                try db.transaction {
                    try db.prepare("INSERT INTO items(name) VALUES(?)").bind(1, "half").run()
                    try db.prepare("INSERT INTO items(name) VALUES(?)").bindNull(1).run()
                }
            } catch { failure = error as? SQLiteError }
            expectEqual(failure.map { $0.code & 0xff }, SQLITE_CONSTRAINT)
            expect(failure?.description.contains("NOT NULL") == true, "错误说明：\(failure?.description ?? "无")")
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 1)
            expectEqual(db.scalarInt("SELECT count(*) FROM items WHERE name='half'"), 0)
        }
    }

    test("SQLite：整数、浮点、文本与二进制原样存取") {
        try withTemporaryDirectory { directory in
            let db = try openDatabase(directory)
            try db.exec("CREATE TABLE cells (id INTEGER PRIMARY KEY, i INTEGER, d REAL, t TEXT, b BLOB)")
            // 含 0 字节的二进制（压缩后的历史数据就是这样）不能被当作 C 字符串截断
            let blob = Data([0x00, 0xFF, 0x10, 0x00, 0x7F])
            let text = "中文、'单引号'、\"双引号\"、换行\n与四字节字符 𠮷"
            let insert = try db.prepare("INSERT INTO cells(i,d,t,b) VALUES(?,?,?,?)")
            try insert.bind(1, Int64.max).bind(2, 0.1 + 0.2).bind(3, text).bind(4, blob).run()
            try insert.bind(1, -42).bind(2, -1.5e300).bind(3, "").bind(4, Data()).run()

            let rows = try db.prepare("SELECT i,d,t,b FROM cells ORDER BY id")
            let first = try rows.step()
            expect(first)
            expectEqual(rows.int64(0), Int64.max)
            expectEqual(rows.double(1), 0.1 + 0.2, "浮点数按 8 字节保存，不经过十进制文本")
            expectEqual(rows.optionalDouble(1), 0.1 + 0.2)
            expectEqual(rows.text(2), text)
            expectEqual(rows.blob(3), blob)
            expect(!rows.isNull(0) && !rows.isNull(1) && !rows.isNull(2) && !rows.isNull(3))

            let second = try rows.step()
            expect(second)
            expectEqual(rows.int64(0), -42)
            expectEqual(rows.double(1), -1.5e300)
            expectEqual(rows.text(2), "", "空字符串不是 NULL")
            expect(!rows.isNull(2))
            expectEqual(rows.blob(3), Data())
            let third = try rows.step()
            expect(!third, "只有两行")
        }
    }

    test("SQLite：空值与非有限的可选数写成 NULL，读回时可以区分") {
        try withTemporaryDirectory { directory in
            let db = try openDatabase(directory)
            try db.exec("CREATE TABLE cells (id INTEGER PRIMARY KEY, i INTEGER, d REAL, t TEXT, b BLOB)")
            let insert = try db.prepare("INSERT INTO cells(i,d,t,b) VALUES(?,?,?,?)")
            let noNumber: Double? = nil, noText: String? = nil
            try insert.bind(1, 7).bind(2, noNumber).bind(3, noText).bindNull(4).run()
            // 事件的数值可能没有读数；NaN 与无穷大写不进 JSON，也不应进数据库
            let notANumber: Double? = .nan, infinite: Double? = .infinity, present: Double? = 2.5, name: String? = "有值"
            try insert.bind(1, 8).bind(2, notANumber).bind(3, name).run()
            try insert.bind(1, 9).bind(2, infinite).run()
            try insert.bind(1, 10).bind(2, present).run()

            let rows = try db.prepare("SELECT i,d,t,b FROM cells ORDER BY id")
            _ = try rows.step()
            expectEqual(rows.int64(0), 7)
            expect(rows.isNull(1) && rows.isNull(2) && rows.isNull(3))
            expect(rows.optionalDouble(1) == nil)
            expectEqual(rows.double(1), 0, "NULL 按数值读取时为 0，需要区分时用 optionalDouble")
            expect(rows.text(2) == nil)
            expectEqual(rows.blob(3), Data())
            _ = try rows.step()
            expect(rows.optionalDouble(1) == nil, "NaN 应写成 NULL")
            expectEqual(rows.text(2), "有值")
            _ = try rows.step()
            expect(rows.optionalDouble(1) == nil, "无穷大应写成 NULL")
            expect(rows.text(2) == nil, "上一次执行后绑定已清空，没有重新绑定的参数是 NULL")
            _ = try rows.step()
            expectEqual(rows.optionalDouble(1), 2.5)
        }
    }

    test("SQLite：语句执行后复位，可以换一组参数重复使用") {
        try withTemporaryDirectory { directory in
            let db = try openDatabase(directory)
            try db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, size REAL)")
            // 落盘时同一条 INSERT 要连续执行几百次
            let insert = try db.prepare("INSERT INTO items(name,size) VALUES(?,?)")
            for index in 1...200 { try insert.bind(1, "item-\(index)").bind(2, Double(index) / 4).run() }
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 200)
            expectEqual(db.lastInsertRowID, 200)
            expectEqual(db.scalarInt("SELECT count(*) FROM items WHERE name='item-200' AND size=50.0"), 1)

            let update = try db.prepare("UPDATE items SET size=0 WHERE id<=?")
            try update.bind(1, 30).run()
            expectEqual(db.changes, 30)

            // 查询语句 reset 之后从头再读
            let query = try db.prepare("SELECT name FROM items WHERE id=?")
            query.bind(1, 3)
            _ = try query.step()
            expectEqual(query.text(0), "item-3")
            query.reset()
            query.bind(1, 199)
            _ = try query.step()
            expectEqual(query.text(0), "item-199")
        }
    }

    test("SQLite：tableExists 与 columns(of:) 反映当前的表结构") {
        try withTemporaryDirectory { directory in
            let db = try openDatabase(directory)
            expect(!db.tableExists("items"))
            expectEqual(db.columns(of: "items"), [])
            try db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, size REAL)")
            expect(db.tableExists("items"))
            expectEqual(db.columns(of: "items"), ["id", "name", "size"])
            // 旧数据库升级时靠它判断要不要补列
            try db.exec("ALTER TABLE items ADD COLUMN note TEXT")
            expectEqual(db.columns(of: "items"), ["id", "name", "size", "note"])
            // 索引不是表
            try db.exec("CREATE INDEX items_name ON items(name)")
            expect(!db.tableExists("items_name"))
            // 表名按参数绑定，带引号的名字只是查不到，不会拼进 SQL
            expect(!db.tableExists("items' OR '1'='1"))
            try db.exec("DROP TABLE items")
            expect(!db.tableExists("items"))
            expectEqual(db.columns(of: "items"), [])
        }
    }

    test("SQLite：scalarInt 在没有行、值为空或语句无效时返回 nil") {
        try withTemporaryDirectory { directory in
            let db = try openDatabase(directory)
            try db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, size INTEGER)")
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 0)
            expect(db.scalarInt("SELECT max(size) FROM items") == nil, "空表的 max() 是 NULL")
            expect(db.scalarInt("SELECT size FROM items WHERE id=99") == nil)
            expect(db.scalarInt("SELECT size FROM missing") == nil)
            try db.exec("INSERT INTO items(size) VALUES(41); INSERT INTO items(size) VALUES(NULL); INSERT INTO items(size) VALUES(1)")
            expectEqual(db.scalarInt("SELECT max(size) FROM items"), 41)
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 3)
        }
    }

    test("SQLite：语法错误、缺表与约束冲突都以 SQLiteError 抛出") {
        try withTemporaryDirectory { directory in
            let db = try openDatabase(directory)
            try db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT UNIQUE)")
            var syntax: SQLiteError?
            do { _ = try db.prepare("SELEC 1") } catch { syntax = error as? SQLiteError }
            expectEqual(syntax?.code, SQLITE_ERROR)
            expect(syntax?.message.contains("syntax error") == true, "错误说明：\(syntax?.message ?? "无")")
            expect(syntax?.description.hasPrefix("SQLite 1: ") == true)

            var missing: SQLiteError?
            do { try db.exec("INSERT INTO missing VALUES(1)") } catch { missing = error as? SQLiteError }
            expect(missing?.message.contains("no such table") == true, "错误说明：\(missing?.message ?? "无")")

            let insert = try db.prepare("INSERT INTO items(name) VALUES(?)")
            try insert.bind(1, "same").run()
            var conflict: SQLiteError?
            do { try insert.bind(1, "same").run() } catch { conflict = error as? SQLiteError }
            expectEqual(conflict.map { $0.code & 0xff }, SQLITE_CONSTRAINT)
            // 出错的语句已经复位，换一个值还能继续用
            try insert.bind(1, "other").run()
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 2)
        }
    }

    test("SQLite：只读连接不能写入，也不会创建不存在的数据库") {
        try withTemporaryDirectory { directory in
            let path = directory.appendingPathComponent("absent.db").path
            var failure: SQLiteError?
            do { _ = try SQLiteDatabase(path: path, readOnly: true) } catch { failure = error as? SQLiteError }
            expectEqual(failure?.code, SQLITE_CANTOPEN)
            expect(!FileManager.default.fileExists(atPath: path), "只读打开不应留下空文件")

            let db = try openDatabase(directory)
            try db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO items(name) VALUES('a')")
            let reader = try SQLiteDatabase(path: db.path, readOnly: true)
            var denied: SQLiteError?
            do { try reader.exec("INSERT INTO items(name) VALUES('b')") } catch { denied = error as? SQLiteError }
            expectEqual(denied.map { $0.code & 0xff }, SQLITE_READONLY)
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 1)
            // 关闭可以重复调用
            reader.close()
            reader.close()
            expectEqual(db.scalarInt("SELECT count(*) FROM items"), 1)
        }
    }
}
