//
//  AstrolabeIOSHostFactory.swift
//  astrolabe
//
//  Created by regulusleow on 2026/7/15.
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
        if let path = ProcessInfo.processInfo.environment["ASTROLABE_IOS_LLDB_DEBUG_APP"],
           let app = try? IOSLLDBDebugApp(path: path) {
            module = module.interactionProvider(try IOSLLDBInteractionProvider(debugApp: app))
        }
        return try module.build()
    }
}
