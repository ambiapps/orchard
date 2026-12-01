import Foundation
import os
import Testing
@testable import Orchard

@MainActor
struct SharingTests {
    private let commit = String(repeating: "a", count: 40)

    /// A fake built app in `directory`.
    private func makeApp(in directory: TemporaryDirectory, bundleID: String = "com.example.app") throws -> BuiltProduct {
        try directory.makeDirectories("Products/App.app")
        let app = directory.url.appendingPathComponent("Products/App.app")
        try #require(NSDictionary(dictionary: ["CFBundleIdentifier": bundleID])
            .write(to: app.appendingPathComponent("Info.plist"), atomically: true))
        try directory.write("Products/App.app/binary", "contents")
        return BuiltProduct(appURL: app, bundleIdentifier: bundleID)
    }

    private func get(_ path: String, token: String? = "secret", method: String = "GET") -> HTTPRequest {
        HTTPRequest(method: method, path: path, headers: token.map { ["authorization": "Bearer \($0)"] } ?? [:])
    }

    /// Access that lets in the token "secret".
    private func approving(_ token: String = "secret") -> ClientAccess {
        ClientAccess(approved: [ApprovedClient(name: "Client", tokenHash: ClientAccess.hash(token))])
    }

    // MARK: Link

    @Test func linkIsTheBuildersAddress() throws {
        let link = try #require(BuilderLink(" http://office-mac.local:9000/ \n"))
        #expect(link.baseURL.absoluteString == "http://office-mac.local:9000")
        #expect(BuilderLink(BuilderLink.string(host: "mac.local", port: 8642)) == BuilderLink("mac.local"))
    }

    /// Links from 1.0.15 and earlier end in the builder's shared token, which no longer lets anyone in.
    @Test func anOldLinksTokenIsIgnored() throws {
        #expect(BuilderLink("http://office-mac.local:8642/#4f1c") == BuilderLink("office-mac.local"))
    }

    @Test func linkWithoutSchemeOrPortGetsTheDefaults() throws {
        let link = try #require(BuilderLink("office-mac.tailnet.ts.net"))
        #expect(link.baseURL.absoluteString == "http://office-mac.tailnet.ts.net:\(BuilderLink.defaultPort)")
    }

    @Test func linkNeedsAHost() {
        #expect(BuilderLink("") == nil)
        #expect(BuilderLink("http://") == nil)
        #expect(BuilderLink("ftp://office-mac.local") == nil)
        #expect(BuilderLink.newToken() != BuilderLink.newToken())
    }

    // MARK: Approval

    @Test func aNewClientWaitsForItsCode() throws {
        let access = ClientAccess()
        let code = ClientAccess.code(forToken: "t")
        #expect(access.check(token: "t", name: "Ada's Mac", address: "10.0.0.2") == .pending)
        #expect(access.check(token: "t", name: "Ada's Mac") == .pending)
        let request = try #require(access.pairingRequests.first)
        #expect(access.pairingRequests.count == 1)
        #expect(request.name == "Ada's Mac")
        #expect(request.code == code)
        #expect(ClientIdentity(token: "t", name: "Ada's Mac").code == code)
        let wrong = code == "000000" ? "111111" : "000000"
        #expect(!access.approve(request.id, code: wrong))
        #expect(access.check(token: "t", name: "Ada's Mac") == .pending)
        #expect(access.approve(request.id, code: ClientIdentity.format(code)))
        #expect(access.pairingRequests.isEmpty)
        #expect(access.check(token: "t", name: nil) == .allowed)
        #expect(access.approvedClients.map(\.name) == ["Ada's Mac"])
        #expect(access.approvedClients.first?.tokenHash != "t")
        #expect(access.check(token: "other", name: nil) == .refused)
    }

    @Test func aRequestNeedsATokenAndAName() {
        let access = ClientAccess()
        #expect(access.check(token: nil, name: "Mac") == .refused)
        #expect(access.check(token: "", name: "Mac") == .refused)
        #expect(access.check(token: "t", name: " ") == .refused)
        #expect(access.pairingRequests.isEmpty)
    }

    @Test func aDeclinedClientStaysDeclinedAndARemovedOneAsksAgain() throws {
        let access = ClientAccess()
        _ = access.check(token: "no", name: "Stranger")
        access.decline(try #require(access.pairingRequests.first).id)
        #expect(access.check(token: "no", name: "Stranger") == .declined)
        #expect(access.pairingRequests.isEmpty)
        // Saved declines survive a relaunch.
        #expect(ClientAccess(declined: access.declinedTokens).check(token: "no", name: "Stranger") == .declined)

        _ = access.check(token: "yes", name: "Ada's Mac")
        #expect(access.approve(try #require(access.pairingRequests.first).id, code: ClientAccess.code(forToken: "yes")))
        access.remove(try #require(access.approvedClients.first).id)
        #expect(access.check(token: "yes", name: "Ada's Mac") == .pending)
    }

    @Test func oldAndExcessRequestsAreDropped() {
        let access = ClientAccess()
        let start = Date()
        _ = access.check(token: "gone", name: "Gone", now: start)
        for index in 0..<ClientAccess.maxRequests {
            _ = access.check(token: "t\(index)", name: "Mac \(index)", address: "10.0.0.\(index)",
                             now: start.addingTimeInterval(ClientAccess.requestLifetime + 1 + Double(index)))
        }
        #expect(!access.pairingRequests.contains { $0.name == "Gone" })
        #expect(access.pairingRequests.count == ClientAccess.maxRequests)
        _ = access.check(token: "new", name: "New", now: start.addingTimeInterval(ClientAccess.requestLifetime + 20))
        #expect(access.pairingRequests.count == ClientAccess.maxRequests)
        #expect(access.pairingRequests.contains { $0.name == "New" })
        #expect(!access.pairingRequests.contains { $0.name == "Mac 0" })
        access.prune(now: start.addingTimeInterval(1000))
        #expect(access.pairingRequests.isEmpty)
    }

    /// A Mac sending request after request can't push other Macs' requests out.
    @Test func oneAddressKeepsFewRequests() {
        let access = ClientAccess()
        _ = access.check(token: "real", name: "Ada's Mac", address: "10.0.0.2")
        for index in 0..<50 {
            _ = access.check(token: "spam\(index)", name: "Ada's Mac", address: "10.0.0.66")
        }
        #expect(access.pairingRequests.filter { $0.address == "10.0.0.66" }.count == ClientAccess.maxRequestsPerAddress)
        #expect(access.pairingRequests.contains { $0.address == "10.0.0.2" })
    }

    @Test func codesAreSixDigitsAndDifferByToken() {
        let codes = (0..<50).map { _ in ClientIdentity.new(name: "Mac").code }
        #expect(codes.allSatisfy { $0.count == 6 && $0.allSatisfy(\.isNumber) })
        #expect(Set(codes).count > 40)
        #expect(ClientIdentity.format("012345") == "012 345")
    }

    // MARK: HTTP

    @Test func parsesARequestHead() {
        let head = "GET /v1/builds?x=1 HTTP/1.1\r\nHost: mac:8642\r\nAuthorization:  Bearer secret"
        #expect(HTTPRequest.parse(Data(head.utf8)) == HTTPRequest(
            method: "GET", path: "/v1/builds", headers: ["host": "mac:8642", "authorization": "Bearer secret"]))
        #expect(HTTPRequest.parse(Data("hello".utf8)) == nil)
    }

    @Test func everyRequestNeedsTheToken() throws {
        let root = try TemporaryDirectory()
        let service = BuildService(name: "Builder", access: approving(), root: root.url, deviceSupport: nil)
        #expect(service.response(to: get("/v1/builds", token: nil)).status == 401)
        #expect(service.response(to: get("/v1/builds", token: "wrong")).status == 401)
        #expect(service.response(to: get("/v1/builds")).status == 200)
        #expect(service.response(to: get("/v1/builds", method: "POST")).status == 405)
        #expect(service.response(to: get("/v1/device-support.pkg")).status == 404)
        #expect(service.response(to: get("/etc/passwd")).status == 404)
    }

    @Test func onlyTheCurrentBuildCanBeDownloaded() async throws {
        let root = try TemporaryDirectory()
        let pipeline = PipelineConfig(name: "App")
        let product = try makeApp(in: root)
        let service = BuildService(name: "Builder", access: approving(), root: root.url, deviceSupport: nil)
        let first = try await SharedBuilds.publish(product, platform: .iOS, commit: commit, subject: "One",
                                                   pipeline: pipeline, root: root.url)
        func path(_ build: SharedBuild) -> String { "/v1/builds/\(pipeline.id.uuidString)/\(build.id.uuidString).zip" }
        let archive = SharedBuilds.directory(pipeline: pipeline.id, root: root.url)
            .appendingPathComponent("\(first.id.uuidString).zip")
        #expect(service.response(to: get(path(first))).body == .file(archive))
        #expect(service.response(to: get("/v1/builds/\(pipeline.id.uuidString)/../../secret.zip")).status == 404)

        // The same commit built again is a new build; the old one is gone.
        let second = try await SharedBuilds.publish(product, platform: .iOS, commit: commit, subject: "One",
                                                    pipeline: pipeline, root: root.url)
        #expect(second.id != first.id)
        #expect(service.response(to: get(path(first))).status == 404)
        #expect(service.response(to: get(path(second))).status == 200)
        #expect(SharedBuilds.catalog(root: root.url) == [SharedPipeline(id: pipeline.id, name: "App", builds: [second])])
    }

    /// Clients see a builder's pipelines before their first build.
    @Test func pipelinesAreListedBeforeTheyHaveABuild() async throws {
        let root = try TemporaryDirectory()
        let built = PipelineConfig(name: "Built")
        let waiting = PipelineConfig(name: "Waiting")
        let build = try await SharedBuilds.publish(try makeApp(in: root), platform: .iOS, commit: commit,
                                                   subject: nil, pipeline: built, root: root.url)
        SharedBuilds.list([.init(id: waiting.id, name: "Waiting"), .init(id: built.id, name: "Renamed")],
                          root: root.url)
        #expect(SharedBuilds.catalog(root: root.url) == [
            SharedPipeline(id: built.id, name: "Renamed", builds: [build]),
            SharedPipeline(id: waiting.id, name: "Waiting", builds: []),
        ])
        SharedBuilds.removeAll(root: root.url)
        #expect(SharedBuilds.catalog(root: root.url).isEmpty)
    }

    @Test func buildsOfPlatformsNoLongerBuiltAreRemoved() async throws {
        let root = try TemporaryDirectory()
        let pipeline = PipelineConfig(name: "App")
        let product = try makeApp(in: root)
        let iOS = try await SharedBuilds.publish(product, platform: .iOS, commit: commit, subject: nil,
                                                 pipeline: pipeline, root: root.url)
        let tvOS = try await SharedBuilds.publish(product, platform: .tvOS, commit: commit, subject: nil,
                                                  pipeline: pipeline, root: root.url)
        SharedBuilds.remove(pipeline: pipeline.id, keeping: [.iOS], root: root.url)
        #expect(SharedBuilds.catalog(root: root.url).first?.builds == [iOS])
        #expect(SharedBuilds.archive(pipeline: pipeline.id, build: tvOS.id, root: root.url) == nil)
        #expect(SharedBuilds.archive(pipeline: pipeline.id, build: iOS.id, root: root.url) != nil)
        SharedBuilds.removeAll(root: root.url)
        #expect(SharedBuilds.catalog(root: root.url).isEmpty)
    }

    // MARK: Branches clients ask for

    @Test func branchBuildsAreSharedOnlyWhileBranchesAreOffered() async throws {
        let root = try TemporaryDirectory()
        let pipeline = PipelineConfig(name: "App")
        let product = try makeApp(in: root)
        let service = BuildService(name: "Builder", access: approving(), root: root.url, deviceSupport: nil)
        let own = try await SharedBuilds.publish(product, platform: .iOS, commit: commit, subject: nil,
                                                 pipeline: pipeline, root: root.url)
        let head = String(repeating: "c", count: 40)
        let build = try await SharedBuilds.publish(product, platform: .iOS, commit: head, subject: "Onboarding",
                                                   branch: "ada/onboarding", pipeline: pipeline, root: root.url)
        // Not listed until branches are offered and its head is done building.
        #expect(SharedBuilds.catalog(root: root.url) == [SharedPipeline(id: pipeline.id, name: "App", builds: [own])])
        SharedBuilds.listBranches(.init(branch: "main", available: ["ada/onboarding", "dark-mode"]),
                                  pipeline: pipeline.id, root: root.url)
        #expect(SharedBuilds.catalog(root: root.url).first?.branchBuilds == [])
        try SharedBuilds.finishBranch("ada/onboarding", commit: head, pipeline: pipeline.id, root: root.url)

        #expect(SharedBuilds.catalog(root: root.url) == [SharedPipeline(
            id: pipeline.id, name: "App", builds: [own], branch: "main", branches: ["ada/onboarding", "dark-mode"],
            branchBuilds: [SharedBranch(name: "ada/onboarding", commit: head, builds: [build])], queue: [], failedBranches: [:])])
        #expect(SharedBuilds.builtBranches(pipeline: pipeline.id, root: root.url) == ["ada/onboarding": head])
        func path(_ build: SharedBuild) -> String { "/v1/builds/\(pipeline.id.uuidString)/\(build.id.uuidString).zip" }
        #expect(service.response(to: get(path(build))).status == 200)

        // Pruning the pipeline's own platforms leaves branches alone.
        SharedBuilds.remove(pipeline: pipeline.id, keeping: [.tvOS], root: root.url)
        #expect(SharedBuilds.archive(pipeline: pipeline.id, build: build.id, root: root.url) != nil)

        // A branch nobody asks for any more loses its builds, but branches are still offered.
        SharedBuilds.removeBranchBuilds(pipeline: pipeline.id, keeping: ["dark-mode"], root: root.url)
        #expect(service.response(to: get(path(build))).status == 404)
        #expect(SharedBuilds.branchList(pipeline: pipeline.id, root: root.url) != nil)

        try await SharedBuilds.publish(product, platform: .iOS, commit: head, subject: nil,
                                       branch: "dark-mode", pipeline: pipeline, root: root.url)
        SharedBuilds.removeAll(root: root.url)
        #expect(SharedBuilds.catalog(root: root.url).isEmpty)
        #expect(SharedBuilds.branchList(pipeline: pipeline.id, root: root.url) == nil)
    }

    /// On a disk that ignores case, two branches that differ only in case keep their own builds.
    @Test func branchesThatDifferInCaseAreKeptApart() async throws {
        let root = try TemporaryDirectory()
        let pipeline = PipelineConfig(name: "App")
        let product = try makeApp(in: root)
        let lower = try await SharedBuilds.publish(product, platform: .iOS, commit: commit, subject: nil,
                                                   branch: "feature", pipeline: pipeline, root: root.url)
        let upper = try await SharedBuilds.publish(product, platform: .iOS, commit: commit, subject: nil,
                                                   branch: "Feature", pipeline: pipeline, root: root.url)
        #expect(SharedBuilds.archive(pipeline: pipeline.id, build: lower.id, root: root.url) != nil)
        #expect(SharedBuilds.archive(pipeline: pipeline.id, build: upper.id, root: root.url) != nil)
    }

    /// A client that chose the branch the builder now follows gets the builder's own builds.
    @Test func aChosenBranchThatTheBuilderFollowsUsesItsBuilds() {
        let build = SharedBuild(platform: .iOS, commit: commit, bundleIdentifier: "com.example.app")
        let shared = SharedPipeline(id: UUID(), name: "App", builds: [build], branch: "develop", branches: ["main"],
                                    branchBuilds: [])
        var config = PipelineConfig(name: "App", remoteID: shared.id)
        config.remoteBranch = "develop"
        #expect(PipelineRunner(config: config).chosenBuilds(of: shared) == [build])
        config.remoteBranch = "main"
        #expect(PipelineRunner(config: config).chosenBuilds(of: shared).isEmpty)
    }

    @Test func aBranchRequestNeedsAnApprovedClientAndABuilderThatOffersBranches() async throws {
        let root = try TemporaryDirectory()
        var service = BuildService(name: "Builder", access: approving(), root: root.url, deviceSupport: nil)
        let body = try JSONEncoder().encode(BranchRequest(pipeline: UUID(), branch: "dark-mode"))
        func post(token: String = "secret") -> HTTPRequest {
            var request = get("/v1/branches", token: token, method: "POST")
            request.body = body
            return request
        }
        func result(_ response: HTTPResponse) throws -> BranchRequestResult {
            guard case .data(let data) = response.body else { throw BuilderError.badArchive }
            return try JSONDecoder().decode(BranchRequestResult.self, from: data)
        }
        #expect(await service.respond(to: post(token: "stranger")).status == 401)
        #expect(try result(await service.respond(to: post())) == .unavailable)
        service.requestBranch = { request, client in
            request.branch == "dark-mode" && client == "A client" ? .accepted : .unavailable
        }
        #expect(try result(await service.respond(to: post())) == .accepted)
    }

    /// Asking for a branch only works for one the remote has, while the pipeline offers them;
    /// turning that off deletes what was shared. A branch's failed build doesn't make the
    /// pipeline red.
    @Test func aBuilderTakesRequestsForItsBranches() async throws {
        let root = try TemporaryDirectory()
        var config = PipelineConfig(name: "App")
        config.branch = "main"
        config.sharesBranches = true
        let runner = PipelineRunner(config: config, sharedRoot: root.url)
        #expect(await runner.requestBranch("dark-mode") == .unavailable)
        runner.sharesBuilds = true
        runner.availableBranches = ["dark-mode"]
        // A disabled pipeline wouldn't build it.
        #expect(await runner.requestBranch("dark-mode").status == .unavailable)
        runner.config.isEnabled = true
        #expect(await runner.requestBranch("dark-mode") == .accepted)
        #expect(runner.branchRequests["dark-mode"] != nil)
        // Clients see it in line.
        #expect(runner.branchQueue == ["dark-mode"])
        #expect(SharedBuilds.branchList(pipeline: config.id, root: root.url)?.queue == ["dark-mode"])
        #expect(await runner.requestBranch("main") == .accepted)
        #expect(runner.branchRequests["main"] == nil)
        #expect(await runner.requestBranch("nope").status == .unknownBranch)

        try await SharedBuilds.publish(try makeApp(in: root), platform: .iOS, commit: commit, subject: nil,
                                       branch: "dark-mode", pipeline: config, root: root.url)
        try SharedBuilds.finishBranch("dark-mode", commit: commit, pipeline: config.id, root: root.url)
        var own = RunRecord(commit: commit)
        own.outcome = .succeeded
        var failed = RunRecord(commit: commit)
        failed.branch = "dark-mode"
        failed.outcome = .failed("Build failed")
        runner.runs = [failed, own]
        #expect(runner.lastRun?.id == own.id)

        runner.config.isEnabled = false
        runner.config.sharesBranches = false
        #expect(runner.branchRequests.isEmpty)
        #expect(SharedBuilds.builtBranches(pipeline: config.id, root: root.url).isEmpty)
    }

    // MARK: Server and client

    /// A builder serving `root` on a free port, and a client connected to it.
    private func startServer(root: URL, token: String = "secret", access: ClientAccess? = nil,
                             requestBranch: (@Sendable (BranchRequest, String) async -> BranchRequestResult)? = nil)
    async throws -> (BuildServer, BuilderClient) {
        var service = BuildService(name: "Office Mac", access: access ?? approving(), root: root, deviceSupport: nil)
        service.requestBranch = requestBranch
        let server = try BuildServer(service: service, port: 0)
        let port = try await server.start()
        let link = try #require(BuilderLink("http://127.0.0.1:\(port)"))
        return (server, BuilderClient(link: link, identity: ClientIdentity(token: token, name: "Client")))
    }

    @Test func clientDownloadsWhatTheBuilderBuilt() async throws {
        let root = try TemporaryDirectory()
        let pipeline = PipelineConfig(name: "App")
        let build = try await SharedBuilds.publish(try makeApp(in: root), platform: .iOS, commit: commit,
                                                   subject: "One", pipeline: pipeline, root: root.url)
        let (server, client) = try await startServer(root: root.url)
        defer { server.stop() }

        let catalog = try await client.catalog()
        #expect(catalog.builder == "Office Mac")
        #expect(catalog.pipelines == [SharedPipeline(id: pipeline.id, name: "App", builds: [build])])
        #expect(build.size > 0)

        let downloads = try TemporaryDirectory()
        let zip = downloads.url.appendingPathComponent("iOS.zip")
        let progress = OSAllocatedUnfairLock(initialState: [Double]())
        try await client.download(build, pipeline: pipeline.id, to: zip) { fraction in
            progress.withLock { $0.append(fraction) }
        }
        let reported = progress.withLock { $0 }
        #expect(reported.last == 1)
        #expect(reported == reported.sorted())
        let product = try await SharedBuilds.unpack(zip, into: downloads.url.appendingPathComponent("iOS"))
        #expect(product.bundleIdentifier == "com.example.app")
        #expect(try String(contentsOf: product.appURL.appendingPathComponent("binary"), encoding: .utf8) == "contents")
    }

    @Test func aClientGetsBuildsOnceTheBuilderEntersItsCode() async throws {
        let root = try TemporaryDirectory()
        let access = ClientAccess()
        let (server, unknown) = try await startServer(root: root.url, token: "new", access: access)
        defer { server.stop() }
        var client = unknown
        client.identity = ClientIdentity(token: "new", name: "César's MacBook")
        await #expect(throws: BuilderError.awaitingApproval) { try await client.catalog() }
        let request = try #require(access.pairingRequests.first)
        #expect(request.name == "César's MacBook")
        #expect(request.code == client.identity.code)
        #expect(request.address == "127.0.0.1")
        #expect(access.approve(request.id, code: ClientIdentity.format(client.identity.code)))
        #expect(try await client.catalog().builder == "Office Mac")
    }

    @Test func aDeclinedClientIsRefused() async throws {
        let root = try TemporaryDirectory()
        let access = ClientAccess()
        let (server, client) = try await startServer(root: root.url, token: "wrong", access: access)
        defer { server.stop() }
        await #expect(throws: BuilderError.awaitingApproval) { try await client.catalog() }
        access.decline(try #require(access.pairingRequests.first).id)
        await #expect(throws: BuilderError.declined) { try await client.catalog() }
    }

    /// A builder on 1.0.15 or earlier answers 401 to every client; that isn't a decline.
    @Test func aRefusalWithoutADeclineIsUnauthorized() async throws {
        let root = try TemporaryDirectory()
        let (server, unnamed) = try await startServer(root: root.url, token: "x", access: ClientAccess())
        defer { server.stop() }
        var client = unnamed
        client.identity.name = ""
        await #expect(throws: BuilderError.unauthorized) { try await client.catalog() }
    }

    // MARK: Client pipeline

    @Test func remotePipelineInstallsEachNewBuildOnce() async throws {
        let builderRoot = try TemporaryDirectory()
        let clientRoot = try TemporaryDirectory()
        let shared = PipelineConfig(name: "App")
        let product = try makeApp(in: builderRoot)
        try await SharedBuilds.publish(product, platform: .macOS, commit: commit, subject: "One",
                                       pipeline: shared, root: builderRoot.url)
        let (server, client) = try await startServer(root: builderRoot.url)
        defer { server.stop() }

        let installed = Installed()
        let runner = PipelineRunner(
            config: PipelineConfig(name: "App", devices: [.thisMac], remoteID: shared.id),
            sharedRoot: clientRoot.url,
            deployer: { product, _, _ in await installed.add(product) })
        runner.builder = client

        await runner.check(force: false)
        #expect(runner.lastError == nil)
        #expect(runner.runs.count == 1)
        #expect(runner.runs.first?.outcome == .succeeded)
        #expect(runner.runs.first?.subject == "One")
        #expect(runner.config.lastDeployedCommit == commit)
        let first = try #require(await installed.products.first)
        #expect(first.bundleIdentifier == "com.example.app")
        #expect(first.appURL.resolvingSymlinksInPath().path.hasPrefix(clientRoot.url.path), "\(first.appURL.path)")

        // Nothing new on the builder: nothing is installed.
        await runner.check(force: false)
        #expect(await installed.products.count == 1)

        // The same commit, built again (say, with a new provisioning profile), is a new build.
        try await SharedBuilds.publish(product, platform: .macOS, commit: commit, subject: "One",
                                       pipeline: shared, root: builderRoot.url)
        await runner.check(force: false)
        #expect(await installed.products.count == 2)
        #expect(runner.runs.count == 2)
    }

    /// A branch just chosen shows its place in the queue after the first check, and a build
    /// the builder failed shows as such instead of nothing.
    @Test func remotePipelineShowsWhatTheBuilderDoesWithItsBranch() async throws {
        let builderRoot = try TemporaryDirectory()
        let clientRoot = try TemporaryDirectory()
        let shared = PipelineConfig(name: "App")
        let product = try makeApp(in: builderRoot)
        try await SharedBuilds.publish(product, platform: .macOS, commit: commit, subject: "Main",
                                       pipeline: shared, root: builderRoot.url)
        SharedBuilds.listBranches(.init(branch: "main", available: ["dark-mode"], queue: ["main"]),
                                  pipeline: shared.id, root: builderRoot.url)
        let head = String(repeating: "d", count: 40)
        let fails = OSAllocatedUnfairLock(initialState: false)
        let root = builderRoot.url
        let (server, client) = try await startServer(root: builderRoot.url) { request, _ in
            // As the builder does: the branch goes in line when asked for, and out when it failed.
            let list: SharedBuilds.BranchList = fails.withLock { $0 }
                ? .init(branch: "main", available: ["dark-mode"], queue: [], failed: ["dark-mode": head])
                : .init(branch: "main", available: ["dark-mode"], queue: ["main", "dark-mode"])
            SharedBuilds.listBranches(list, pipeline: shared.id, root: root)
            return .accepted
        }
        defer { server.stop() }

        var config = PipelineConfig(name: "App", devices: [.thisMac], remoteID: shared.id)
        config.remoteBranch = "dark-mode"
        let runner = PipelineRunner(config: config, sharedRoot: clientRoot.url, deployer: { _, _, _ in })
        runner.builder = client

        await runner.check(force: false)
        #expect(runner.buildsAhead == 1)
        #expect(runner.branchStatus == "1 build ahead")

        fails.withLock { $0 = true }
        await runner.check(force: false)
        #expect(runner.buildsAhead == nil)
        #expect(runner.failedBranchCommit == head)
        #expect(runner.branchStatus == "Build of \(head.shortSHA) failed on the builder")
        #expect(runner.lastError == nil)

        // The head built, but only for another platform.
        try await SharedBuilds.publish(product, platform: .iOS, commit: head, subject: "Dark",
                                       branch: "dark-mode", pipeline: shared, root: root)
        try SharedBuilds.finishBranch("dark-mode", commit: head, pipeline: shared.id, root: root)
        SharedBuilds.listBranches(.init(branch: "main", available: ["dark-mode"], queue: []),
                                  pipeline: shared.id, root: root)
        fails.withLock { $0 = false }
        runner.remote = SharedBuilds.catalog(root: root).first
        runner.remote?.queue = []
        #expect(runner.failedBranchCommit == head)
        #expect(runner.statusLabel == "Build failed")
    }

    /// A client that picks a branch asks the builder for it on every check and installs that
    /// branch's builds; picking the builder's own branch again installs that one.
    @Test func remotePipelineInstallsTheBranchItChose() async throws {
        let builderRoot = try TemporaryDirectory()
        let clientRoot = try TemporaryDirectory()
        let shared = PipelineConfig(name: "App")
        let product = try makeApp(in: builderRoot)
        try await SharedBuilds.publish(product, platform: .macOS, commit: commit, subject: "Main",
                                       pipeline: shared, root: builderRoot.url)
        SharedBuilds.listBranches(.init(branch: "main", available: ["dark-mode"], queue: ["main", "dark-mode"]),
                                  pipeline: shared.id, root: builderRoot.url)
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let (server, client) = try await startServer(root: builderRoot.url) { request, _ in
            asked.withLock { $0.append(request.branch) }
            return request.branch == "dark-mode" ? .accepted : BranchRequestResult(status: .unknownBranch)
        }
        defer { server.stop() }

        let installed = Installed()
        var config = PipelineConfig(name: "App", devices: [.thisMac], remoteID: shared.id)
        config.remoteBranch = "dark-mode"
        let runner = PipelineRunner(config: config, sharedRoot: clientRoot.url,
                                    deployer: { product, _, _ in await installed.add(product) })
        runner.builder = client

        // Asked for, not built yet.
        await runner.check(force: false)
        #expect(asked.withLock { $0 } == ["dark-mode"])
        #expect(runner.lastError == nil)
        #expect(runner.isWaitingForBuild)
        #expect(runner.buildsAhead == 1)
        #expect(await installed.products.isEmpty)

        let head = String(repeating: "d", count: 40)
        try await SharedBuilds.publish(product, platform: .macOS, commit: head, subject: "Dark",
                                       branch: "dark-mode", pipeline: shared, root: builderRoot.url)
        try SharedBuilds.finishBranch("dark-mode", commit: head, pipeline: shared.id, root: builderRoot.url)
        await runner.check(force: false)
        #expect(runner.runs.first?.subject == "Dark")
        #expect(runner.config.lastDeployedCommit == head)
        #expect(await installed.products.count == 1)

        runner.config.remoteBranch = nil
        #expect(runner.buildsAhead == 0)
        await runner.check(force: false)
        #expect(runner.config.lastDeployedCommit == commit)
        #expect(await installed.products.count == 2)
        #expect(asked.withLock { $0 }.count == 2)

        runner.config.remoteBranch = "gone"
        await runner.check(force: false)
        #expect(runner.lastError == BuilderError.unknownBranch("gone").errorDescription)
    }

    /// A builder that doesn't build other branches (or runs 1.0.21 or earlier) says so.
    @Test func aBuilderThatDoesNotBuildBranchesSaysSo() async throws {
        let root = try TemporaryDirectory()
        let (server, client) = try await startServer(root: root.url)
        defer { server.stop() }
        #expect(try await client.requestBranch(BranchRequest(pipeline: UUID(), branch: "x")).status == .unavailable)
    }

    /// The builder publishes platforms minutes apart; one platform's new build mustn't
    /// reinstall the other's.
    @Test func eachPlatformIsFollowedByItself() async throws {
        let builderRoot = try TemporaryDirectory()
        let clientRoot = try TemporaryDirectory()
        let shared = PipelineConfig(name: "App")
        let product = try makeApp(in: builderRoot)
        for platform in [BuildPlatform.macOS, .iOS] {
            try await SharedBuilds.publish(product, platform: platform, commit: commit, subject: nil,
                                           pipeline: shared, root: builderRoot.url)
        }
        let (server, client) = try await startServer(root: builderRoot.url)
        defer { server.stop() }
        let phone = Device(id: "phone", name: "iPhone", model: "iPhone", kind: .physical, platform: .iOS,
                           osVersion: "26.0", udid: "00008140-000000000000001E")
        let installed = Installed()
        let runner = PipelineRunner(
            config: PipelineConfig(name: "App", devices: [.thisMac, phone], remoteID: shared.id),
            sharedRoot: clientRoot.url,
            deployer: { _, device, _ in await installed.add(device) })
        runner.builder = client

        await runner.check(force: false)
        #expect(await installed.devices.sorted() == ["iPhone", Device.thisMac.name].sorted())

        let newCommit = String(repeating: "b", count: 40)
        try await SharedBuilds.publish(product, platform: .iOS, commit: newCommit, subject: nil,
                                       pipeline: shared, root: builderRoot.url)
        await runner.check(force: false)
        #expect(await installed.devices.filter { $0 == "iPhone" }.count == 2)
        #expect(await installed.devices.filter { $0 == Device.thisMac.name }.count == 1)
        #expect(runner.runs.first?.commit == newCommit)
        #expect(runner.runs.first?.outcome == .succeeded)
        #expect(runner.runs.first?.deviceOutcomes.keys.sorted() == ["phone"])
    }

    @Test func aPipelineWithoutDevicesOnlyRunsOnABuilder() async {
        let runner = PipelineRunner(
            config: PipelineConfig(repoPath: "/nowhere", branch: "main", scheme: "App", alsoBuilds: .iOS),
            deployer: { _, _, _ in })
        await runner.check(force: true)
        #expect(runner.lastError == "Choose at least one device")
        #expect(runner.runs.isEmpty)
    }

    /// A host may have no devices of its own, and needn't pick a platform: it builds every
    /// platform the scheme supports.
    @Test func aBuilderWithoutDevicesOrPlatformsStillChecks() async {
        let runner = PipelineRunner(
            config: PipelineConfig(repoPath: "/nowhere", branch: "main", scheme: "App"),
            deployer: { _, _, _ in })
        runner.sharesBuilds = true
        #expect(runner.missingSetup == nil)
        await runner.check(force: true)
        // It got as far as asking git for the branch head.
        #expect(runner.lastError != nil)
        #expect(runner.lastError != "Choose at least one device")
        #expect(runner.log.contains { $0.text.hasPrefix("Couldn't check main") })
    }

    @Test func remotePipelineWaitsForTheBuildersFirstBuild() async throws {
        let builderRoot = try TemporaryDirectory()
        let shared = PipelineConfig(name: "App")
        SharedBuilds.list([.init(id: shared.id, name: "App")], root: builderRoot.url)
        let (server, client) = try await startServer(root: builderRoot.url)
        defer { server.stop() }
        let installed = Installed()
        let clientRoot = try TemporaryDirectory()
        let runner = PipelineRunner(config: PipelineConfig(devices: [.thisMac], remoteID: shared.id),
                                    sharedRoot: clientRoot.url,
                                    deployer: { product, _, _ in await installed.add(product) })
        await runner.check(force: false)
        #expect(runner.lastError == BuilderError.notConnected.errorDescription)
        #expect(!runner.isWaitingForBuild)

        // The builder has the pipeline, but no build: that's waiting, not an error.
        runner.builder = client
        await runner.check(force: false)
        await runner.check(force: false)
        #expect(runner.lastError == nil)
        #expect(runner.isWaitingForBuild)
        #expect(runner.statusLabel == "No build yet")
        #expect(runner.log.filter { $0.text == "Waiting for Office Mac to build this pipeline" }.count == 1)
        #expect(runner.runs.isEmpty)

        // A build for a platform none of the devices has is still waiting.
        let product = try makeApp(in: builderRoot)
        try await SharedBuilds.publish(product, platform: .iOS, commit: commit, subject: nil,
                                       pipeline: shared, root: builderRoot.url)
        await runner.check(force: false)
        #expect(runner.isWaitingForBuild)

        try await SharedBuilds.publish(product, platform: .macOS, commit: commit, subject: nil,
                                       pipeline: shared, root: builderRoot.url)
        await runner.check(force: false)
        #expect(!runner.isWaitingForBuild)
        #expect(await installed.products.count == 1)
        #expect(runner.statusLabel == "Disabled")
    }

    @Test func aPipelineTheBuilderDroppedIsAnError() async throws {
        let builderRoot = try TemporaryDirectory()
        let (server, client) = try await startServer(root: builderRoot.url)
        defer { server.stop() }
        let runner = PipelineRunner(config: PipelineConfig(devices: [.thisMac], remoteID: UUID()),
                                    deployer: { _, _, _ in })
        runner.builder = client
        await runner.check(force: false)
        #expect(runner.lastError == BuilderError.notShared.errorDescription)
        #expect(!runner.isWaitingForBuild)
    }

    private actor Installed {
        private(set) var products: [BuiltProduct] = []
        func add(_ product: BuiltProduct) { products.append(product) }
        private(set) var devices: [String] = []
        func add(_ device: Device) { devices.append(device.name) }
    }

    // MARK: Store

    private let office = BuilderLink("office-mac.local/#token")!
    private let studio = BuilderLink("studio.local/#other")!

    @Test func builderPipelinesAreAddedOnce() throws {
        let store = makeTestStore(pipelines: 0)
        #expect(store.builderLinks == [""])
        store.builderLinks = ["office-mac.local/#token"]
        #expect(store.builderStatus(for: store.builderLinks[0]) == .connecting)
        let shared = SharedPipeline(id: UUID(), name: "Flightradar24", builds: [])
        let catalog = BuildCatalog(builder: "Office Mac", hasDeviceSupport: true, pipelines: [shared])
        store.sync(with: .success(catalog), from: office)
        store.sync(with: .success(catalog), from: office)
        #expect(store.pipelines.map(\.config.name) == ["Flightradar24"])
        let runner = store.pipelines[0]
        #expect(runner.config.remoteID == shared.id)
        #expect(runner.config.isEnabled == false)
        #expect(runner.config.builderLabel == "Office Mac")
        #expect(runner.builder == store.client(for: office))
        #expect(runner.isWaitingForBuild)
        #expect(store.builderStatus(for: store.builderLinks[0]) == .connected(name: "Office Mac", pipelines: 1))
        #expect(store.builderHasDeviceSupport)

        // One the user deleted stays deleted, until its builder is removed and added again.
        store.remove(runner)
        store.sync(with: .success(catalog), from: office)
        #expect(store.pipelines.isEmpty)
        store.removeBuilderLink(at: 0)
        #expect(store.builderLinks == [""])
        #expect(store.builderStatus(for: "") == .none)
        #expect(!store.builderHasDeviceSupport)
        store.builderLinks = ["office-mac.local/#token"]
        store.sync(with: .success(catalog), from: office)
        #expect(store.pipelines.count == 1)
    }

    @Test func eachBuilderHasItsOwnPipelines() throws {
        let store = makeTestStore(pipelines: 0)
        store.builderLinks = ["office-mac.local/#token", "studio.local/#other"]
        let app = SharedPipeline(id: UUID(), name: "App", builds: [])
        let build = SharedBuild(platform: .iOS, commit: commit, bundleIdentifier: "com.example.app")
        let other = SharedPipeline(id: UUID(), name: "App", builds: [build])
        store.sync(with: .success(BuildCatalog(builder: "Office Mac", hasDeviceSupport: false, pipelines: [app])),
                   from: office)
        store.sync(with: .success(BuildCatalog(builder: "Studio", hasDeviceSupport: true, pipelines: [other])),
                   from: studio)
        #expect(store.pipelines.map(\.config.builderLabel) == ["Office Mac", "Studio"])
        #expect(store.pipelines.map(\.builder) == [store.client(for: office), store.client(for: studio)])
        #expect(store.pipelines.map(\.isWaitingForBuild) == [true, false])
        #expect(store.pipelines[1].remoteBuilds == [build])
        #expect(store.builderStatus(for: "studio.local/#other") == .connected(name: "Studio", pipelines: 1))

        // One builder failing says nothing about the other.
        store.sync(with: .failure(BuilderError.unauthorized), from: office)
        #expect(store.builderStatus(for: "office-mac.local/#token") == .failed(BuilderError.unauthorized.errorDescription!))
        #expect(store.builderStatus(for: "studio.local/#other") == .connected(name: "Studio", pipelines: 1))

        // A failed builder's pipelines don't claim to be waiting for a build.
        #expect(store.pipelines.map(\.isWaitingForBuild) == [false, false])

        // Removing a builder keeps its pipelines, which then have nowhere to get builds from,
        // and doesn't bring back a pipeline of the other builder that was deleted here.
        store.remove(store.pipelines[1])
        store.removeBuilderLink(at: 0)
        store.sync(with: .success(BuildCatalog(builder: "Studio", hasDeviceSupport: true, pipelines: [other])),
                   from: studio)
        #expect(store.pipelines.count == 1)
        store.sync(with: .success(BuildCatalog(builder: "Studio", hasDeviceSupport: true,
                                               pipelines: [other, SharedPipeline(id: UUID(), name: "New", builds: [])])),
                   from: studio)
        #expect(store.pipelines.count == 2)
        #expect(store.pipelines[0].builder == nil)
        #expect(store.pipelines[1].builder == store.client(for: studio))
        // An answer that was on its way from the removed builder is ignored.
        store.sync(with: .success(BuildCatalog(builder: "Office Mac", hasDeviceSupport: false, pipelines: [])),
                   from: office)
        #expect(store.builderStatus(for: "office-mac.local/#token") == .connecting)
    }

    /// A pipeline follows its builder to a new address (say, its Tailscale name), and one saved
    /// before 1.0.15 finds out which builder it's on.
    @Test func aPipelineFollowsItsBuilderToANewAddress() throws {
        let store = makeTestStore(pipelines: 0)
        store.builderLinks = ["office-mac.local/#token"]
        let shared = SharedPipeline(id: UUID(), name: "App", builds: [])
        let catalog = BuildCatalog(builder: "Office Mac", hasDeviceSupport: false, pipelines: [shared])
        store.sync(with: .success(catalog), from: office)
        let runner = store.pipelines[0]

        runner.config.builderURL = nil
        store.builderLinks = ["office-mac.local/#token"]
        store.sync(with: .success(catalog), from: office)
        #expect(runner.config.builderURL == office.baseURL.absoluteString)

        let moved = try #require(BuilderLink("100.64.0.7/#token"))
        store.builderLinks = ["100.64.0.7/#token"]
        #expect(runner.builder == nil)
        store.sync(with: .success(catalog), from: moved)
        #expect(store.pipelines.count == 1)
        #expect(runner.builder == store.client(for: moved))
    }

    @Test func theLinkOfEarlierVersionsIsKept() throws {
        let name = "OrchardTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("office-mac.local/#token", forKey: "builderLink")
        let store = AppStore(defaults: defaults, discoversDevices: false)
        #expect(store.builderLinks == ["office-mac.local/#token"])
        #expect(store.builders == [office])
        store.builderLinks.append("")
        store.builderLinks[1] = "studio.local/#other"
        #expect(defaults.stringArray(forKey: "builderLinks") == ["office-mac.local/#token", "studio.local/#other"])
    }

    @Test func aBadLinkIsReported() {
        let store = makeTestStore(pipelines: 0)
        store.builderLinks = ["ftp://office-mac.local"]
        #expect(store.builderStatus(for: "ftp://office-mac.local") == .invalidLink)
        #expect(store.builders.isEmpty)
    }

    @Test func aClientShowsItsCodeUntilApproved() throws {
        let store = makeTestStore(pipelines: 0)
        store.builderLinks = ["office-mac.local", "studio.local"]
        let identity = store.builderIdentity
        #expect(store.client(for: office).identity == identity)
        store.sync(with: .failure(BuilderError.awaitingApproval), from: office)
        #expect(store.builderStatus(for: "office-mac.local") == .awaitingApproval(code: identity.code))

        // Correcting the host name keeps the token, and so the approval.
        store.builderLinks = ["office-mac.tailnet.ts.net", "studio.local"]
        #expect(store.builderIdentity == identity)

        // A plain 401 is an older builder, not a decline.
        store.sync(with: .failure(BuilderError.unauthorized), from: studio)
        #expect(store.builderStatus(for: "studio.local") == .failed(BuilderError.unauthorized.errorDescription!))
        store.sync(with: .failure(BuilderError.declined), from: studio)
        #expect(store.builderStatus(for: "studio.local") == .declined)
        store.requestApprovalAgain()
        #expect(store.builderIdentity.token != identity.token)
        #expect(store.client(for: studio).identity == store.builderIdentity)
        #expect(store.builderStatus(for: "studio.local") == .connecting)
    }

    @Test func theBuilderApprovesWithTheCode() throws {
        let store = makeTestStore(pipelines: 0)
        #expect(store.clientAccess.check(token: "t", name: "Ada's Mac") == .pending)
        store.accessChanged(newRequest: nil)
        let request = try #require(store.pairingRequests.first)
        #expect(!store.approve(request, code: request.code == "000000" ? "111111" : "000000"))
        #expect(store.approvedClients.isEmpty)
        #expect(store.approve(request, code: request.code))
        #expect(store.pairingRequests.isEmpty)
        #expect(store.approvedClients.map(\.name) == ["Ada's Mac"])
        store.removeClient(store.approvedClients[0])
        #expect(store.approvedClients.isEmpty)
    }

    /// Approved clients are saved, so a builder that relaunches still knows them.
    @Test func approvedClientsAreSaved() throws {
        let suite = "OrchardTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(defaults: defaults, discoversDevices: false)
        _ = store.clientAccess.check(token: "t", name: "Ada's Mac")
        store.accessChanged(newRequest: nil)
        let request = try #require(store.pairingRequests.first)
        #expect(store.approve(request, code: request.code))
        let relaunched = AppStore(defaults: defaults, discoversDevices: false)
        #expect(relaunched.approvedClients.map(\.name) == ["Ada's Mac"])
        #expect(relaunched.clientAccess.check(token: "t", name: nil) == .allowed)
    }

    // MARK: Config

    @Test func aRemotePipelineNeedsOnlyDevices() {
        var config = PipelineConfig(remoteID: UUID())
        #expect(config.missingSetup(sharesBuilds: true) == "Choose at least one device")
        config.devices = [.thisMac]
        #expect(config.missingSetup(sharesBuilds: false) == nil)
    }

    @Test func aBuilderCanBuildWithoutDevices() {
        var config = PipelineConfig(repoPath: "/repo", branch: "main", scheme: "App")
        #expect(config.missingSetup(sharesBuilds: false) == "Choose at least one device")
        #expect(config.missingSetup(sharesBuilds: true) == nil)
        config.alsoBuilds = .iOS
        // "Also build for" only counts on a builder.
        #expect(config.missingSetup(sharesBuilds: false) == "Choose at least one device")
        #expect(config.missingSetup(sharesBuilds: true) == nil)
        #expect(config.buildPlatforms == [.iOS])
        config.devices = [.thisMac]
        #expect(config.buildPlatforms == [.iOS, .macOS])
    }

    @Test func timingsSavedBeforeDownloadsDecode() throws {
        let old = #"{"checkout":3,"build":250,"deploy":39}"#
        let timings = try JSONDecoder().decode(RunTimings.self, from: Data(old.utf8))
        #expect(timings.summary(total: 292) == "4m 52s (checkout 3s, build 4m 10s, deploy 39s)")
        #expect(RunTimings(download: 12, deploy: 5).phases == ["download 12s", "deploy 5s"])
    }

    // MARK: Device support

    @Test func devicectlComesFromXcodeOrThePackage() throws {
        let directory = try TemporaryDirectory()
        try directory.makeDirectories("Xcode.app/Contents/Developer/usr/bin", "CommandLineTools/usr/bin", "CoreDevice")
        try directory.write("Xcode.app/Contents/Developer/usr/bin/devicectl", "")
        try directory.write("CoreDevice/devicectl", "")
        let xcode = directory.url.appendingPathComponent("Xcode.app/Contents/Developer")
        let commandLineTools = directory.url.appendingPathComponent("CommandLineTools")
        let standalone = directory.url.appendingPathComponent("CoreDevice/devicectl").path
        #expect(DeviceSupport.tool(developerDirectory: xcode, standalonePath: standalone) == .xcode)
        #expect(DeviceSupport.tool(developerDirectory: commandLineTools, standalonePath: standalone) == .standalone)
        #expect(DeviceSupport.tool(developerDirectory: nil, standalonePath: standalone) == .standalone)
        #expect(DeviceSupport.tool(developerDirectory: nil, standalonePath: standalone + "-missing") == nil)

        #expect(DeviceSupport.package(developerDirectory: xcode) == nil)
        try directory.makeDirectories("Xcode.app/Contents/Resources/Packages")
        try directory.write("Xcode.app/Contents/Resources/Packages/XcodeSystemResources.pkg", "")
        #expect(DeviceSupport.package(developerDirectory: xcode)?.lastPathComponent == "XcodeSystemResources.pkg")
    }

    @Test func onlyApplesOwnPackagesAreInstalled() {
        #expect(DeviceSupport.isAppleSoftware(signature: """
            Package "XcodeSystemResources.pkg":
               Status: signed Apple Software
               Signed with a trusted timestamp on: 2026-10-16 10:58:38 +0000
            """))
        #expect(!DeviceSupport.isAppleSoftware(signature: """
            Package "Other.pkg":
               Status: signed by a developer certificate issued by Apple for distribution
            """))
        #expect(!DeviceSupport.isAppleSoftware(signature: "Status: no signature"))
        #expect(!DeviceSupport.isAppleSoftware(signature: ""))
    }
}
