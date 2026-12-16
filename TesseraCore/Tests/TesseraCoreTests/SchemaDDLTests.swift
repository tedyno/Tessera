import XCTest
@testable import DBKit

final class SchemaDDLTests: XCTestCase {

    func testQuotingPerEngine() {
        XCTAssertEqual(SchemaDDL.quote("order", for: .postgres), "\"order\"")
        XCTAssertEqual(SchemaDDL.quote("order", for: .mysql), "`order`")
        XCTAssertEqual(SchemaDDL.quote("we\"ird", for: .postgres), "\"we\"\"ird\"")
    }

    func testQualifiedNameSkipsSchemaOnMySQL() {
        XCTAssertEqual(SchemaDDL.qualified(schema: "public", table: "t", for: .postgres), "\"public\".\"t\"")
        XCTAssertEqual(SchemaDDL.qualified(schema: "shop", table: "t", for: .mysql), "`t`")
    }

    func testAddColumnWithDefaultAndNotNull() {
        let column = SchemaDDL.ColumnSpec(name: "total", dataType: "numeric(10,2)",
                                          isNullable: false, defaultValue: "0")
        XCTAssertEqual(
            SchemaDDL.addColumn(column, schema: "public", table: "orders", for: .postgres),
            "ALTER TABLE \"public\".\"orders\" ADD COLUMN \"total\" numeric(10,2) DEFAULT 0 NOT NULL;")
    }

    func testDropAndRenameColumn() {
        XCTAssertEqual(SchemaDDL.dropColumn("note", schema: nil, table: "t", for: .mysql),
                       "ALTER TABLE `t` DROP COLUMN `note`;")
        XCTAssertEqual(SchemaDDL.renameColumn(from: "a", to: "b", schema: nil, table: "t", for: .postgres),
                       "ALTER TABLE \"t\" RENAME COLUMN \"a\" TO \"b\";")
    }

    func testChangeColumnOnPostgres() {
        XCTAssertEqual(SchemaDDL.changeColumnType("qty", to: "int", schema: nil, table: "t", for: .postgres),
                       "ALTER TABLE \"t\" ALTER COLUMN \"qty\" TYPE int;")
        XCTAssertEqual(SchemaDDL.setColumnNullability("a", isNullable: false, schema: nil, table: "t", for: .postgres),
                       "ALTER TABLE \"t\" ALTER COLUMN \"a\" SET NOT NULL;")
        XCTAssertEqual(SchemaDDL.setColumnNullability("a", isNullable: true, schema: nil, table: "t", for: .postgres),
                       "ALTER TABLE \"t\" ALTER COLUMN \"a\" DROP NOT NULL;")
    }

    private let created = """
        CREATE TABLE `t` (
          `id` int unsigned NOT NULL AUTO_INCREMENT COMMENT 'a, b) NOT NULL',
          `price` decimal(10,2) NOT NULL DEFAULT '0.00',
          `name` varchar(20) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT NULL,
          `kind` enum('a','b') COLLATE utf8mb4_bin NOT NULL DEFAULT 'a',
          `seen` timestamp NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP,
          `sum` int GENERATED ALWAYS AS ((`id` + 1)) VIRTUAL /*!80023 INVISIBLE */,
          `we``ird` text,
          PRIMARY KEY (`id`),
          KEY `price` (`price`)
        ) ENGINE=InnoDB
        """

    private func modified(_ column: String, type: String? = nil, nullable: Bool? = nil) -> String? {
        MySQLColumnDefinition(createTable: created, column: column, syntax: .mysql)?.modified(type: type, isNullable: nullable)
    }

    func testMySQLColumnKeepsEverythingElse() {
        XCTAssertEqual(modified("id", type: "bigint unsigned"),
                       "bigint unsigned NOT NULL AUTO_INCREMENT COMMENT 'a, b) NOT NULL'")
        XCTAssertEqual(modified("price", nullable: true), "decimal(10,2) NULL DEFAULT '0.00'")
        XCTAssertEqual(modified("name", type: "varchar(50)"),
                       "varchar(50) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NULL DEFAULT NULL")
        XCTAssertEqual(modified("name", nullable: false),
                       "varchar(20) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL", "DEFAULT NULL contradicts it")
        XCTAssertEqual(modified("name", type: "int"), "int NULL DEFAULT NULL", "a number has no collation")
        XCTAssertEqual(modified("kind", type: "enum('a','b','c')"),
                       "enum('a','b','c') COLLATE utf8mb4_bin NOT NULL DEFAULT 'a'")
        XCTAssertEqual(modified("seen", type: "datetime"), "datetime NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP")
        XCTAssertEqual(modified("sum", type: "bigint"),
                       "bigint NULL GENERATED ALWAYS AS ((`id` + 1)) VIRTUAL /*!80023 INVISIBLE */")
        XCTAssertEqual(modified("we`ird", nullable: false), "text NOT NULL")
        XCTAssertNil(modified("missing"))
    }

    func testMySQLNeedsTheCurrentDefinition() {
        let current = MySQLColumnDefinition(createTable: created, column: "price", syntax: .mysql)
        XCTAssertEqual(SchemaDDL.changeColumnType("price", to: "int", current: current, schema: nil, table: "t", for: .mysql),
                       "ALTER TABLE `t` MODIFY COLUMN `price` int NOT NULL DEFAULT '0.00';")
        XCTAssertNil(SchemaDDL.changeColumnType("price", to: "int", schema: nil, table: "t", for: .mariadb))
        XCTAssertNil(SchemaDDL.setColumnNullability("price", isNullable: true, schema: nil, table: "t", for: .mysql))
    }

    func testColumnTypeQueryQuotesNames() {
        let sql = SchemaDDL.columnTypeQuery("it's", table: "T", schema: "s")
        XCTAssertTrue(sql.contains(#"'"s"."T"'::regclass"#), sql)
        XCTAssertTrue(sql.contains("attname = 'it''s'"), sql)
    }

    func testDropView() {
        XCTAssertEqual(SchemaDDL.dropView(name: "v", schema: "s", isMaterialized: false, for: .postgres), #"DROP VIEW "s"."v";"#)
        XCTAssertEqual(SchemaDDL.dropView(name: "v", schema: "s", isMaterialized: true, for: .postgres),
                       #"DROP MATERIALIZED VIEW "s"."v";"#)
    }

    func testIndexes() {
        XCTAssertEqual(
            SchemaDDL.createIndex(name: "idx_a", columns: ["a", "b"], unique: true,
                                  schema: "public", table: "t", for: .postgres),
            "CREATE UNIQUE INDEX \"idx_a\" ON \"public\".\"t\" (\"a\", \"b\");")
        XCTAssertEqual(SchemaDDL.dropIndex(name: "idx_a", schema: nil, table: "t", for: .mysql),
                       "ALTER TABLE `t` DROP INDEX `idx_a`;")
        XCTAssertEqual(SchemaDDL.dropIndex(name: "idx_a", schema: "public", table: "t", for: .postgres),
                       "DROP INDEX \"public\".\"idx_a\";")
    }

    func testCreateTableWithPrimaryKey() {
        let sql = SchemaDDL.createTable(
            name: "items", schema: "public",
            columns: [SchemaDDL.ColumnSpec(name: "id", dataType: "serial", isNullable: false),
                      SchemaDDL.ColumnSpec(name: "name", dataType: "text")],
            primaryKey: ["id"], for: .postgres)
        XCTAssertTrue(sql.hasPrefix("CREATE TABLE \"public\".\"items\" ("))
        XCTAssertTrue(sql.contains("\"id\" serial NOT NULL"))
        XCTAssertTrue(sql.contains("PRIMARY KEY (\"id\")"))
    }

    func testDropRenameTruncateTable() {
        XCTAssertEqual(SchemaDDL.dropTable(name: "t", schema: nil, ifExists: true, for: .postgres),
                       "DROP TABLE IF EXISTS \"t\";")
        XCTAssertEqual(SchemaDDL.renameTable(from: "a", to: "b", schema: nil, for: .mysql),
                       "RENAME TABLE `a` TO `b`;")
        XCTAssertEqual(SchemaDDL.truncateTable(name: "t", schema: "public", for: .postgres),
                       "TRUNCATE TABLE \"public\".\"t\";")
    }

    func testMariaDBFollowsMySQL() {
        XCTAssertEqual(SchemaDDL.quote("order", for: .mariadb), "`order`")
        XCTAssertEqual(SchemaDDL.qualified(schema: "shop", table: "t", for: .mariadb), "`t`")
        XCTAssertEqual(SchemaDDL.renameTable(from: "a", to: "b", schema: nil, for: .mariadb),
                       "RENAME TABLE `a` TO `b`;")
        XCTAssertEqual(SchemaDDL.dropIndex(name: "idx_a", schema: nil, table: "t", for: .mariadb),
                       "ALTER TABLE `t` DROP INDEX `idx_a`;")
    }

    func testSQLiteDialectDDL() {
        // Single namespace: never schema-qualified, even when one is passed.
        XCTAssertEqual(SchemaDDL.qualified(schema: "main", table: "t", for: .sqlite), "\"t\"")
        XCTAssertEqual(SchemaDDL.renameTable(from: "a", to: "b", schema: nil, for: .sqlite),
                       "ALTER TABLE \"a\" RENAME TO \"b\";")
        XCTAssertEqual(SchemaDDL.dropIndex(name: "idx_a", schema: "main", table: "t", for: .sqlite),
                       "DROP INDEX \"idx_a\";")
        // No TRUNCATE statement — DELETE FROM is the SQLite idiom.
        XCTAssertEqual(SchemaDDL.truncateTable(name: "t", schema: nil, for: .sqlite),
                       "DELETE FROM \"t\";")
    }

    func testSQLiteUnsupportedOperations() {
        XCTAssertFalse(SchemaDDL.supports(.changeColumnType, for: .sqlite))
        XCTAssertFalse(SchemaDDL.supports(.setNullability, for: .sqlite))
        XCTAssertTrue(SchemaDDL.supports(.addColumn, for: .sqlite))
        XCTAssertTrue(SchemaDDL.supports(.renameColumn, for: .sqlite))
        XCTAssertTrue(SchemaDDL.supports(.changeColumnType, for: .postgres))
        XCTAssertTrue(SchemaDDL.supports(.setNullability, for: .mariadb))
    }
}
