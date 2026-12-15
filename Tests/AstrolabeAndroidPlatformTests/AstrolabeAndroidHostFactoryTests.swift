//
//  AstrolabeAndroidHostFactoryTests.swift
//  astrolabe
//
//  Created by regulusleow on 2026/7/22.
//

import AstrolabeAndroidPlatform
import XCTest

final class AstrolabeAndroidHostFactoryTests: XCTestCase {
    func testFactoryBuildsCompleteAndroidPlatformModule() throws {
        _ = try AstrolabeAndroidHostFactory.makePlatformModule()
    }
}
