import XCTest
@testable import Crispy

final class DeviceTuningTests: XCTestCase {
    func testProWith48MPCapturesFullAndDevelopsTo24ByDefault() {
        let t = CaptureTuning.make(sizes: [12, 24, 48], proRAW: true, requested: 0)
        XCTAssertEqual(t.source, .proRAW)
        XCTAssertEqual(t.captureMegapixels, 48)
        XCTAssertEqual(t.developMegapixels, 24)
        XCTAssertEqual(t.scaleFactor, Float((0.5).squareRoot()), accuracy: 0.001)
    }

    func testFullSizeWhenAsked() {
        let t = CaptureTuning.make(sizes: [12, 24, 48], proRAW: true, requested: 48)
        XCTAssertEqual(t.developMegapixels, 48)
        XCTAssertEqual(t.scaleFactor, 1)
    }

    func testTwelveUsesSmallProRAW() {
        let t = CaptureTuning.make(sizes: [12, 48], proRAW: true, requested: 12)
        XCTAssertEqual(t.captureMegapixels, 12)
        XCTAssertEqual(t.scaleFactor, 1)
    }

    func testNoProRAWUsesProcessedAtBestSize() {
        let t = CaptureTuning.make(sizes: [12, 24, 48], proRAW: false, requested: 0)
        XCTAssertEqual(t.source, .processed)
        XCTAssertEqual(t.captureMegapixels, 24)
        XCTAssertEqual(t.developMegapixels, 24)
        let old = CaptureTuning.make(sizes: [12], proRAW: false, requested: 0)
        XCTAssertEqual(old.captureMegapixels, 12)
    }

    func testRequestAboveSensorIsCapped() {
        let t = CaptureTuning.make(sizes: [12], proRAW: true, requested: 48)
        XCTAssertEqual(t.developMegapixels, 12)
        XCTAssertEqual(t.captureMegapixels, 12)
    }

    func testDeviceNames() {
        XCTAssertEqual(DeviceProfile(identifier: "iPhone19,2").name, "iPhone 18 Pro")
        XCTAssertEqual(DeviceProfile(identifier: "iPhone19,2").generation, 18)
        XCTAssertEqual(DeviceProfile(identifier: "iPhone16,1").name, "iPhone 15 Pro")
        XCTAssertEqual(DeviceProfile(identifier: "iPhone20,9").name, "iPhone 19 series")
        XCTAssertEqual(DeviceProfile(identifier: "arm64").name, "this device")
    }

    func testTimingText() {
        let t = ShotTiming(captured: 0.4, developed: 0.6, saved: 0.2)
        XCTAssertTrue(t.text.contains("1.2 s"))
    }
}
