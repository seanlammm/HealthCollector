import XCTest
@testable import HealthCollector

final class ExportSampleCountPresentationTests: XCTestCase {
    func testReadFailureIsNotRenderedAsZero() {
        let failure = ExportSampleCountPresentation(count: nil, error: "读取本地样本计数失败")
        XCTAssertEqual(failure, .failure)
        XCTAssertEqual(failure.text, "读取失败")
        XCTAssertNotEqual(failure.text, "0")
        XCTAssertTrue(failure.isFailure)
        XCTAssertFalse(failure.isLoading)
    }

    func testRealZeroCountIsStillZero() {
        let zero = ExportSampleCountPresentation(count: 0, error: nil)
        XCTAssertEqual(zero, .value(0))
        XCTAssertEqual(zero.text, "0")
        XCTAssertFalse(zero.isFailure)
    }

    func testLoadingIsDistinctFromFailure() {
        let loading = ExportSampleCountPresentation(count: nil, error: nil)
        XCTAssertEqual(loading, .loading)
        XCTAssertEqual(loading.text, "读取中…")
        XCTAssertTrue(loading.isLoading)
        XCTAssertFalse(loading.isFailure)
    }
}
