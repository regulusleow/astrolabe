//
//  AstrolabeIOSHostFactory.swift
//  astrolabe
//
//  Created by 轩辕十四 on 2026/7/15.
//

import AstrolabeCLI
import AstrolabeIOSInspection
import AstrolabeIOSScreenshot
import Foundation

package enum AstrolabeIOSHostFactory {
    package static func makeCommandRunner() throws -> CLICommandRunner {
        try CLICommandRunner(platformModules: [makePlatformModule()])
    }

    package static func makePlatformModule() throws -> HostPlatformModule {
        let provider = AstrolabeIOSRuntimeProvider()
        var module = HostPlatformModuleBuilder(provider: provider)
            .applicationDiscovery(provider)
            .appDiscoveryDiagnostics(provider)
            .hierarchyCapture(provider)
            .nodeDetail(provider)
            .patchCatalog(provider)
            .attributePatching(provider)
            .screenshotOptionsBuilder(IOSSystemScreenshotCaptureOptionsBuilder())
            .screenshotProvider(IOSSystemScreenshotProvider())
            .screenInspectionBuilder(ScreenInspectionBuilder(
                qualityPolicy: UIKitScreenInspectionTargetQualityPolicy()
            ))
            .semanticRoleClassifier(UIKitNodeSemanticRoleClassifier())
            .nodeDetailSemanticMapper(UIKitNodeDetailAttributeSemanticMapper())
            .nodeDetailIssueInterpreter(UIKitNodeDetailSemanticIssueInterpreter())
            .visualDiffIssueInterpreter(UIKitVisualDiffIssueInterpreter())
            .namedMaskResolver(IOSSystemScreenshotNamedMaskResolver())
        let environment = ProcessInfo.processInfo.environment
        let debugApps = Dictionary(uniqueKeysWithValues: [InteractionDeviceKind.physical, .virtual].compactMap { kind in
            environment[kind.iosLLDBDebugAppEnvironmentKey]
                .flatMap { try? IOSLLDBDebugApp(path: $0, deviceKind: kind) }
                .map { (kind, $0) }
        })
        if !debugApps.isEmpty {
            module = module.interactionProvider(try IOSLLDBInteractionProvider(debugApps: debugApps))
        }
        return try module.build()
    }
}
