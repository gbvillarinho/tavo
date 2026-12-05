import Foundation
import Testing
import TavoKit

@Suite("Variable resolution")
struct VariableResolutionTests {
    static func noSecrets(_: SecretRef) -> SecretLookup { .missing }

    func context(
        environment: [VariableBinding] = [], collection: [VariableBinding] = [], globals: [VariableBinding] = [],
        temporary: [VariableDefinition] = [], overrides: [UUID: String] = [:], dynamic: DynamicValues? = nil
    ) -> VariableContext {
        let envID = UUID()
        let snapshot = CollectionSnapshot(
            root: URL(fileURLWithPath: "/tmp/c"), manifest: CollectionManifest(name: "C", variables: collection),
            manifestRestriction: nil, manifestFingerprint: Fingerprint(Data()), folders: [], requests: [],
            environments: [EnvironmentEntry(document: EnvironmentDocument(id: envID, name: "Staging", variables: environment),
                                            relativePath: "environments/staging.env.json", restriction: nil, fingerprint: Fingerprint(Data()))],
            issues: []
        )
        return .assemble(collection: snapshot, environmentID: envID, overrides: overrides, globals: globals, temporary: temporary, dynamic: dynamic)
    }

    func literal(_ name: String, _ value: String, enabled: Bool = true) -> VariableBinding {
        VariableBinding(name: name, value: .literal(value), enabled: enabled)
    }

    // MARK: Precedence

    @Test func higherScopesWinInOrder() {
        let all = context(
            environment: [literal("v", "environment")], collection: [literal("v", "collection")], globals: [literal("v", "global")],
            temporary: [VariableDefinition(name: "v", value: .text("temporary"), source: .temporary)]
        )
        #expect(all.resolve("{{v}}", secrets: Self.noSecrets).text == "temporary")
        #expect(context(environment: [literal("v", "environment")], collection: [literal("v", "collection")], globals: [literal("v", "global")])
            .resolve("{{v}}", secrets: Self.noSecrets).text == "environment")
        #expect(context(collection: [literal("v", "collection")], globals: [literal("v", "global")]).resolve("{{v}}", secrets: Self.noSecrets).text == "collection")
        #expect(context(globals: [literal("v", "global")]).resolve("{{v}}", secrets: Self.noSecrets).text == "global")
    }

    @Test func aLocalOverrideReplacesItsBindingWhereItSits() {
        let shared = literal("host", "shared.example")
        let resolved = context(environment: [shared], globals: [literal("host", "global")], overrides: [shared.id: "localhost"])
        #expect(resolved.resolve("{{host}}", secrets: Self.noSecrets).text == "localhost")
        // It doesn't jump over a higher scope.
        let lower = literal("host", "collection")
        let shadowed = context(environment: [literal("host", "environment")], collection: [lower], overrides: [lower.id: "local"])
        #expect(shadowed.resolve("{{host}}", secrets: Self.noSecrets).text == "environment")
    }

    @Test func disabledBindingsAreIgnoredAndEmptyIsAValue() {
        let resolved = context(environment: [literal("a", "off", enabled: false), literal("b", "")], collection: [literal("a", "on")])
        #expect(resolved.resolve("[{{a}}][{{b}}]", secrets: Self.noSecrets) .text == "[on][]")
        #expect(resolved.resolve("{{b}}", secrets: Self.noSecrets).problems.isEmpty)
    }

    @Test func theFirstEnabledDuplicateInAScopeWins() {
        let resolved = context(environment: [literal("a", "first"), literal("a", "second")])
        #expect(resolved.resolve("{{a}}", secrets: Self.noSecrets).text == "first")
    }

    // MARK: Problems

    @Test func missingDisabledAndSecretProblemsAreDistinct() {
        let secret = VariableBinding(name: "token", value: .secret)
        let resolved = context(environment: [literal("off", "x", enabled: false), secret], globals: [literal("token", "global-fallback")])
        #expect(resolved.resolve("{{nope}}", secrets: Self.noSecrets).problems == [.undefined("nope")])
        #expect(resolved.resolve("{{off}}", secrets: Self.noSecrets).problems == [.disabled("off")])
        // A selected secret with no value shadows the global one instead of falling through.
        let missing = resolved.resolve("{{token}}", secrets: Self.noSecrets)
        #expect(missing.problems == [.secretMissing("token", .environment("Staging"))])
        #expect(missing.text == "{{token}}")
        #expect(resolved.resolve("{{token}}") { _ in .unavailable("locked") }.problems == [.secretUnavailable("token", reason: "locked")])
    }

    @Test func aSelectedEnvironmentThatNoLongerExistsIsAProblem() {
        let snapshot = CollectionSnapshot(root: URL(fileURLWithPath: "/tmp/c"), manifest: CollectionManifest(name: "C"), manifestRestriction: nil,
                                          manifestFingerprint: Fingerprint(Data()), folders: [], requests: [], environments: [], issues: [])
        let resolved = VariableContext.assemble(collection: snapshot, environmentID: UUID(), globals: [])
        #expect(resolved.resolve("plain", secrets: Self.noSecrets).problems == [VariableProblem.environmentMissing])
    }

    @Test func nestedValuesResolveAgainstTheWholeContext() {
        let resolved = context(environment: [literal("url", "{{scheme}}://{{host}}")], collection: [literal("scheme", "https")], globals: [literal("host", "api.test")])
        let result = resolved.resolve("{{url}}/v1", secrets: Self.noSecrets)
        #expect(result.text == "https://api.test/v1")
        #expect(result.references == ["url"])
    }

    @Test func cyclesAreReportedNotLooped() {
        let resolved = context(environment: [literal("a", "{{b}}"), literal("b", "x{{a}}"), literal("self", "{{self}}")])
        #expect(resolved.resolve("{{a}}", secrets: Self.noSecrets).problems == [.cycle(["a", "b", "a"])])
        #expect(resolved.resolve("{{self}}", secrets: Self.noSecrets).problems == [.cycle(["self", "self"])])
    }

    @Test func depthAndSizeAreBounded() {
        let chain = (0...40).map { literal("v\($0)", $0 == 40 ? "end" : "{{v\($0 + 1)}}") }
        #expect(context(environment: chain).resolve("{{v0}}", secrets: Self.noSecrets).problems.contains(.tooDeep("v32")))

        // Each level doubles: without a cap this would be 2^30 bytes.
        let doubling = (0...30).map { literal("d\($0)", $0 == 30 ? "xx" : "{{d\($0 + 1)}}{{d\($0 + 1)}}") }
        let result = context(environment: doubling).resolve("{{d0}}", secrets: Self.noSecrets)
        #expect(result.problems.contains { if case .tooLarge = $0 { true } else { false } })
        #expect(result.text.utf8.count <= 2 * VariableContext.maxExpandedBytes)
    }

    // MARK: Syntax

    @Test("Text that is not a reference stays as written", arguments: [
        ("\\{{name}}", "{{name}}"),
        ("{{ name }}", "{{ name }}"),
        ("{{}}", "{{}}"),
        ("{{9lives}}", "{{9lives}}"),
        ("{{{name}}}", "{value}"),
        ("{\"a\":{{name}}}", "{\"a\":value}"),
        ("{{nämé}}", "{{nämé}}"),
        ("¿{{name}}✓", "¿value✓"),
    ])
    func syntax(input: String, expected: String) {
        #expect(context(environment: [literal("name", "value")]).resolve(input, secrets: Self.noSecrets).text == expected)
    }

    @Test func namesMayContainDotsAndHyphens() {
        let resolved = context(environment: [literal("api.v1-url", "ok")])
        #expect(resolved.resolve("{{api.v1-url}}", secrets: Self.noSecrets).text == "ok")
    }

    @Test func dynamicValuesAreOnePerSnapshotAndShownAsWrittenInPreviews() throws {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let uuid = try #require(UUID(uuidString: "0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F"))
        let frozen = context(dynamic: DynamicValues(now: now, uuid: uuid))
        #expect(frozen.resolve("{{$uuid}} {{$uuid}} {{$timestamp}} {{$isoTimestamp}}", secrets: Self.noSecrets).text
            == "0b6f2c1e-3d8a-4e5b-9c7d-1a2b3c4d5e6f 0b6f2c1e-3d8a-4e5b-9c7d-1a2b3c4d5e6f 1765000000 2025-12-06T05:46:40Z")
        #expect(context().resolve("{{$uuid}}", secrets: Self.noSecrets).text == "{{$uuid}}")
        #expect(context().resolve("{{$nope}}", secrets: Self.noSecrets).problems == [.unknownDynamic("nope")])
    }

    // MARK: Secrets

    @Test func secretDerivedValuesAreMaskedButSent() {
        let secret = VariableBinding(name: "token", value: .secret)
        let resolved = context(environment: [secret, literal("auth", "Bearer {{token}}")])
        let result = resolved.resolve("{{auth}}") { ref in ref.binding == secret.id ? .value("s3cr3t") : .missing }
        #expect(result.text == "Bearer s3cr3t")
        #expect(result.display == "Bearer \(VariableContext.mask)")
        #expect(result.containsSecret)

        let preview = resolved.resolve("{{auth}}") { _ in .hidden }
        #expect(!preview.text.contains("s3cr3t"))
        #expect(preview.problems.isEmpty)
    }

    @Test func secretValuesAreNotExpandedFurther() {
        let resolved = context(environment: [literal("x", "expanded")], temporary: [VariableDefinition(name: "s", value: .secretText("{{x}}"), source: .temporary)])
        #expect(resolved.resolve("{{s}}", secrets: Self.noSecrets).text == "{{x}}")
    }
}
