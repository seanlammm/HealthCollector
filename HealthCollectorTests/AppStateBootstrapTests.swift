import XCTest
import SwiftData
@testable import HealthCollector

@MainActor
final class AppStateBootstrapTests: XCTestCase {
    func testProductionInitializerDefersStorageAndExposesLoadingState() {
        let app = AppState()
        XCTAssertTrue(app.isLoadingStorage)
        XCTAssertNil(app.realContainer)
        XCTAssertNil(app.demoContainer)
        XCTAssertNil(app.container)
    }

    func testInjectedContainerStartsReady() throws {
        let schema = AppSchema.schema
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let app = AppState(testRealContainer: container)
        XCTAssertFalse(app.isLoadingStorage)
        XCTAssertTrue(app.container === container)
    }
}
