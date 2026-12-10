import XCTest
import DBKit
import NIOSSL
@testable import DBDriverPostgres

final class PostgresTLSTests: XCTestCase {

    func testTLSModesFollowLibpqSemantics() {
        XCTAssertNil(PostgresDriver.tlsConfiguration(for: .disable))
        XCTAssertEqual(PostgresDriver.tlsConfiguration(for: .prefer)?.certificateVerification, CertificateVerification.none)
        XCTAssertEqual(PostgresDriver.tlsConfiguration(for: .require)?.certificateVerification, CertificateVerification.none)
        XCTAssertEqual(PostgresDriver.tlsConfiguration(for: .verifyCA)?.certificateVerification, .noHostnameVerification)
        XCTAssertEqual(PostgresDriver.tlsConfiguration(for: .verifyFull)?.certificateVerification, .fullVerification)
    }

    // MARK: - Live server with a self-signed certificate

    /// Needs a server with `ssl=on`, a self-signed certificate and `hostssl`-only
    /// pg_hba. Set: TESSERA_PG_TLS_HOST, TESSERA_PG_TLS_PORT, TESSERA_PG_TLS_USER,
    /// TESSERA_PG_TLS_PASSWORD, TESSERA_PG_TLS_DB
    private func connect(_ mode: TLSMode) async throws -> PostgresDriver {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["TESSERA_PG_TLS_HOST"],
              let user = env["TESSERA_PG_TLS_USER"],
              let db = env["TESSERA_PG_TLS_DB"] else {
            throw XCTSkip("Set TESSERA_PG_TLS_* env vars to run the self-signed TLS tests")
        }
        let port = Int(env["TESSERA_PG_TLS_PORT"] ?? "5432") ?? 5432
        let profile = ConnectionProfile(name: "tls", kind: .postgres, host: host, port: port,
                                        database: db, username: user, tlsMode: mode)
        let secrets = Secrets(databasePassword: env["TESSERA_PG_TLS_PASSWORD"])
        let driver = PostgresDriver()
        let connect = Task {
            try await driver.connect(profile: profile, secrets: secrets,
                                     endpoint: NetworkEndpoint(host: host, port: port))
        }
        // A rejected handshake makes the pool retry instead of failing, so bound it.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            connect.cancel()
        }
        defer { watchdog.cancel() }
        try await connect.value
        return driver
    }

    func testRequireAcceptsSelfSignedCertificate() async throws {
        let driver = try await connect(.require)
        let result = try await driver.execute(
            "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()")
        await driver.close()
        XCTAssertEqual(result.rows.first?[0].text, "true")
    }

    func testPreferAcceptsSelfSignedCertificate() async throws {
        let driver = try await connect(.prefer)
        let result = try await driver.execute(
            "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()")
        await driver.close()
        XCTAssertEqual(result.rows.first?[0].text, "true")
    }

    func testVerifyFullRejectsSelfSignedCertificate() async throws {
        do {
            let driver = try await connect(.verifyFull)
            await driver.close()
            XCTFail("verify-full accepted a self-signed certificate")
        } catch is XCTSkip {
            throw XCTSkip("Set TESSERA_PG_TLS_* env vars to run the self-signed TLS tests")
        } catch {}
    }

    func testDisableIsRefusedByHostSSLOnlyServer() async throws {
        do {
            let driver = try await connect(.disable)
            await driver.close()
            XCTFail("plaintext connection accepted by a hostssl-only server")
        } catch is XCTSkip {
            throw XCTSkip("Set TESSERA_PG_TLS_* env vars to run the self-signed TLS tests")
        } catch {}
    }
}
