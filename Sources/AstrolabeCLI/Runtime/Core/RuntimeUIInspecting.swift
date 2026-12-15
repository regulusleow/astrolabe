//
//  RuntimeUIInspecting.swift
//  astrolabe
//
//  Created by regulusleow on 2026/7/10.
//

import AstrolabeProtocol
import Foundation

package enum RuntimeUIPlatform: String, Encodable, Hashable {
    case ios
    case android
    case macos
}

package enum RuntimeUICapability: String, Encodable, Hashable {
    case appDiscovery
    case hierarchy
    case nodeDetail
    case attributePatchDiscovery
    case attributePatching
}

package struct RuntimeUIProviderDescriptor {
    /// Stable Provider identifier used to distinguish platforms or runtime data implementations.
    package let identifier: String

    /// Platform inspected by the Provider.
    package let platform: RuntimeUIPlatform

    /// Runtime UI capabilities currently provided by the Provider.
    package let capabilities: Set<RuntimeUICapability>

    package init(
        identifier: String,
        platform: RuntimeUIPlatform,
        capabilities: Set<RuntimeUICapability>
    ) {
        self.identifier = identifier
        self.platform = platform
        self.capabilities = capabilities
    }
}

package struct RuntimeNodeDetailBatch {
    /// Node details indexed by requested OID.
    package let detailsByOID: [String: [String: Any]]

    /// Failure descriptions indexed by requested OID.
    package let failuresByOID: [String: String]
}

package protocol RuntimeUIPlatformResolving {
    func platform(for appId: String) throws -> RuntimeUIPlatform
}

package protocol RuntimeUIProviderTargeting {
    var descriptor: RuntimeUIProviderDescriptor { get }
    func canHandle(appId: String) -> Bool
}

package protocol RuntimeUIProviderLifecycle {
    func close()
}

package protocol RuntimeApplicationDiscovering {
    func fetchApps() throws -> [InspectableAppRecord]
}

package protocol RuntimeUIHierarchyCapturing {
    func fetchHierarchy(appId: String) throws -> [String: Any]
    func fetchHierarchy(appId: String, semanticCapture: RuntimeSemanticCaptureOptions?) throws -> [String: Any]
}

extension RuntimeUIHierarchyCapturing {
    package func fetchHierarchy(appId: String, semanticCapture: RuntimeSemanticCaptureOptions?) throws -> [String: Any] {
        guard semanticCapture == nil else {
            throw RuntimeError(code: .capabilityUnavailable, message: "Semantic inspection unavailable", recoverySuggestion: "Use a Runtime advertising semanticInspection")
        }
        return try fetchHierarchy(appId: appId)
    }
}

package protocol RuntimeUINodeDetailProviding {
    /// Validate an exact bare node through a request-only native detail read when the Runtime supports semantics.
    func preflightNativeNode(appId: String, oid: String) throws
    func fetchNodeDetail(appId: String, oid: String) throws -> [String: Any]
    func fetchNodeDetail(appId: String, oid: String, runtimeSnapshotID: String) throws -> [String: Any]
    func fetchNodeDetails(appId: String, oids: [String]) throws -> RuntimeNodeDetailBatch
}

extension RuntimeUINodeDetailProviding {
    package func preflightNativeNode(appId: String, oid: String) throws {}

    package func fetchNodeDetail(appId: String, oid: String, runtimeSnapshotID: String) throws -> [String: Any] {
        throw RuntimeError(code: .capabilityUnavailable, message: "Frozen semantic detail unavailable", recoverySuggestion: "Use a Runtime advertising semanticInspection")
    }

    package func fetchNodeDetails(
        appId: String,
        oids: [String]
    ) throws -> RuntimeNodeDetailBatch {
        var detailsByOID = [String: [String: Any]]()
        var failuresByOID = [String: String]()
        for oid in oids {
            do {
                detailsByOID[oid] = try fetchNodeDetail(appId: appId, oid: oid)
            } catch {
                failuresByOID[oid] = String(describing: error)
            }
        }
        return RuntimeNodeDetailBatch(
            detailsByOID: detailsByOID,
            failuresByOID: failuresByOID
        )
    }
}

package protocol RuntimeUIPatchCatalogProviding {
    func fetchPatchableAttributeCatalog(
        appId: String
    ) throws -> RuntimePatchableAttributesPayload
}

package protocol RuntimeUIAttributePatching {
    func applyAttributePatch(
        appId: String,
        oid: String,
        attributeIdentifier: String,
        value: RuntimeAttributeValue
    ) throws -> [String: Any]
    func fetchAttributePatches(appId: String) throws -> [String: Any]
    func revertAttributePatch(appId: String, patchID: String) throws -> [String: Any]
    func clearAttributePatches(appId: String) throws -> [String: Any]
}

package protocol RuntimeUIAppDiscoveryDiagnosing {
    func appDiscoveryDiagnostics() -> [RuntimeAppDiscoveryDiagnostic]
}

package protocol RuntimeUIInspecting:
    RuntimeUIPlatformResolving,
    RuntimeApplicationDiscovering,
    RuntimeUIAppDiscoveryDiagnosing,
    RuntimeUIHierarchyCapturing,
    RuntimeUINodeDetailProviding,
    RuntimeUIPatchCatalogProviding,
    RuntimeUIAttributePatching {}
