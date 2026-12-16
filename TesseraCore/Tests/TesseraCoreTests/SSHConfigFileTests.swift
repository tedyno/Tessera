import XCTest
@testable import DBKit

final class SSHConfigFileTests: XCTestCase {

    private let sample = """
        # comment
        Host bastion
            HostName bastion.example.com
            User deploy
            Port 2222
            IdentityFile ~/.ssh/id_bastion

        Host db-*
            User dbadmin
            IdentityFile ~/.ssh/id_shared

        Host *
            IdentityFile ~/.ssh/id_default
        """

    func testResolvesAllDirectives() {
        let blocks = SSHConfigFile.parse(sample)
        let resolved = SSHConfigFile.resolve("bastion", in: blocks)
        XCTAssertEqual(resolved.hostName, "bastion.example.com")
        XCTAssertEqual(resolved.user, "deploy")
        XCTAssertEqual(resolved.port, 2222)
        XCTAssertEqual(resolved.identityFile, "~/.ssh/id_bastion")
    }

    /// A wildcard block fills in what the alias itself didn't set, and an alias with
    /// no HostName resolves to itself — both match ssh's behaviour.
    func testWildcardFillsGapsAndAliasIsItsOwnHostname() {
        let blocks = SSHConfigFile.parse(sample)
        let resolved = SSHConfigFile.resolve("db-prod", in: blocks)
        XCTAssertEqual(resolved.hostName, "db-prod")
        XCTAssertEqual(resolved.user, "dbadmin")
        XCTAssertNil(resolved.port)
        XCTAssertEqual(resolved.identityFile, "~/.ssh/id_shared")
    }

    /// OpenSSH keeps the first value it obtains, so an earlier block wins.
    func testFirstValueWins() {
        let blocks = SSHConfigFile.parse("""
            Host a
                User first
            Host *
                User second
            """)
        XCTAssertEqual(SSHConfigFile.resolve("a", in: blocks).user, "first")
    }

    func testOnlyFirstIdentityFileIsUsed() {
        let blocks = SSHConfigFile.parse("""
            Host a
                IdentityFile ~/.ssh/one
                IdentityFile ~/.ssh/two
            """)
        XCTAssertEqual(SSHConfigFile.resolve("a", in: blocks).identityFile, "~/.ssh/one")
    }

    func testKeywordSyntaxVariants() {
        let blocks = SSHConfigFile.parse("""
            Host a
              HOSTNAME = quoted.example.com
              user\t tabbed
            """)
        let resolved = SSHConfigFile.resolve("a", in: blocks)
        XCTAssertEqual(resolved.hostName, "quoted.example.com")
        XCTAssertEqual(resolved.user, "tabbed")
    }

    func testIncludeIsExpandedInPlace() {
        let blocks = SSHConfigFile.parse("""
            Include work/*
            Host home
                HostName home.example.com
            """) { pattern in
            pattern == "work/*" ? ["Host office\n    HostName office.example.com"] : []
        }
        XCTAssertEqual(SSHConfigFile.resolve("office", in: blocks).hostName, "office.example.com")
        XCTAssertEqual(SSHConfigFile.resolve("home", in: blocks).hostName, "home.example.com")
    }

    /// What stands before the first `Host` is for every host.
    func testSettingsBeforeTheFirstHost() {
        let blocks = SSHConfigFile.parse("User everyone\nHost a\n  Port 2200\nHost b\n  User b")
        XCTAssertEqual(SSHConfigFile.resolve("a", in: blocks).user, "everyone")
        XCTAssertEqual(SSHConfigFile.resolve("a", in: blocks).port, 2200)
        XCTAssertEqual(SSHConfigFile.resolve("b", in: blocks).user, "everyone", "the first value wins")
    }

    func testFirstValueWinsWithinABlock() {
        let resolved = SSHConfigFile.resolve("a", in: SSHConfigFile.parse(
            "Host a\n HostName one\n HostName two\n User one\n User two\n Port 1\n Port 2"))
        XCTAssertEqual(resolved.hostName, "one")
        XCTAssertEqual(resolved.user, "one")
        XCTAssertEqual(resolved.port, 1)
    }

    /// A `Match` block used to pour its settings into the `Host` block above it.
    func testMatchBlocks() {
        let blocks = SSHConfigFile.parse("""
            Host web
                HostName web.example.com
            Match exec "test -f /tmp/vpn"
                HostName 10.0.0.1
                User vpn
            Match host *.example.com
                User company
            Match originalhost db,cache
                User data
            Match all
                Port 2222
            """)
        let web = SSHConfigFile.resolve("web", in: blocks)
        XCTAssertEqual(web.hostName, "web.example.com")
        XCTAssertEqual(web.user, "company")
        XCTAssertEqual(web.port, 2222)
        XCTAssertEqual(SSHConfigFile.resolve("cache", in: blocks).user, "data")
        XCTAssertNil(SSHConfigFile.resolve("other", in: blocks).user)
    }

    func testDirectivesAfterAnIncludeStillBelongToTheirHost() {
        let blocks = SSHConfigFile.parse("Host a\n  Include extra\n  User me\nHost b\n  User you") { _ in ["Port 2200"] }
        XCTAssertEqual(SSHConfigFile.resolve("a", in: blocks).user, "me")
        XCTAssertEqual(SSHConfigFile.resolve("a", in: blocks).port, 2200)
        XCTAssertNil(SSHConfigFile.resolve("b", in: blocks).port)
    }

    /// `Include config*` in a file called `config` used to run out of stack.
    func testAFileThatIncludesItself() {
        let text = "Include self\nHost a\n  User me"
        XCTAssertEqual(SSHConfigFile.resolve("a", in: SSHConfigFile.parse(text) { _ in [text] }).user, "me")
    }

    func testQuotesCommentsAndWindowsLineEndings() {
        let resolved = SSHConfigFile.resolve("a", in: SSHConfigFile.parse(
            "Host a # mine\r\n  IdentityFile \"~/My Keys/a=b\"\r\n  User me # really\r\n"))
        XCTAssertEqual(resolved.identityFile, "~/My Keys/a=b")
        XCTAssertEqual(resolved.user, "me")
        XCTAssertNil(SSHConfigFile.resolve("mine", in: SSHConfigFile.parse("Host a # mine\n User me")).user)
    }

    func testTokens() {
        let resolved = SSHConfigFile.resolve("db1", in: SSHConfigFile.parse("""
            Host db*
                HostName %h.example.com
                User root
                IdentityFile %d/.ssh/%r@%h-100%%
            """))
        XCTAssertEqual(resolved.hostName, "db1.example.com")
        XCTAssertEqual(resolved.identityFile, "\(NSHomeDirectory())/.ssh/root@db1.example.com-100%")
    }

    func testIdentityFileNone() {
        XCTAssertNil(SSHConfigFile.resolve("a", in: SSHConfigFile.parse("Host a\n IdentityFile none")).identityFile)
    }

    private func route(_ alias: String, _ text: String) -> [String] {
        let blocks = SSHConfigFile.parse(text)
        return SSHConfigFile.jumps(to: SSHConfigFile.resolve(alias, in: blocks), in: blocks)
            .map { "\($0.user ?? "-")@\($0.hostName):\($0.port ?? 22)" }
    }

    func testProxyJump() {
        let text = """
            Host bastion
                HostName bastion.example.com
                User jump
                Port 2222
            Host inner
                ProxyJump bastion
            Host db
                ProxyJump ops@inner:2022,ssh://[fd00::1]:23
            Host direct
                ProxyJump none
            Host *
                ProxyJump bastion
            """
        XCTAssertEqual(route("inner", text), ["jump@bastion.example.com:2222"])
        XCTAssertEqual(route("db", text), ["jump@bastion.example.com:2222", "ops@inner:2022", "-@fd00::1:23"])
        XCTAssertEqual(route("direct", text), [])
    }

    /// `Host *` sends the jump host through itself as well.
    func testJumpHostBehindItself() {
        XCTAssertEqual(route("a", "Host *\n ProxyJump b"), ["-@b:22"])
        XCTAssertEqual(route("b", "Host *\n ProxyJump b"), [])
        XCTAssertEqual(route("a", "Host a\n ProxyJump b\nHost b\n ProxyJump c\nHost c\n ProxyJump b"), ["-@c:22", "-@b:22"])
    }

    func testProxyCommand() {
        XCTAssertEqual(route("a", "Host a\n ProxyCommand ssh -q -W %h:%p -p 2222 me@bastion"), ["me@bastion:2222"])
        let other = SSHConfigFile.resolve("a", in: SSHConfigFile.parse("Host a\n ProxyCommand cloudflared access ssh --hostname %h"))
        XCTAssertEqual(other.proxy, .command("cloudflared access ssh --hostname %h"))
        XCTAssertEqual(route("a", "Host a\n ProxyCommand none"), [])
    }

    func testNegatedPatternExcludes() {
        XCTAssertTrue(SSHConfigFile.matches("db-prod", patterns: ["db-*"]))
        XCTAssertFalse(SSHConfigFile.matches("db-prod", patterns: ["db-*", "!db-prod"]))
    }

    func testGlob() {
        XCTAssertTrue(SSHConfigFile.glob("db-*", matches: "db-prod"))
        XCTAssertTrue(SSHConfigFile.glob("*", matches: "anything"))
        XCTAssertTrue(SSHConfigFile.glob("h?st", matches: "host"))
        XCTAssertFalse(SSHConfigFile.glob("db-*", matches: "web-prod"))
        XCTAssertFalse(SSHConfigFile.glob("h?st", matches: "haste"))
    }

    /// Only literal names are offered in the picker — wildcards aren't hosts.
    func testAliasesSkipWildcards() {
        XCTAssertEqual(SSHConfigFile.aliases(in: SSHConfigFile.parse(sample)), ["bastion"])
    }
}
