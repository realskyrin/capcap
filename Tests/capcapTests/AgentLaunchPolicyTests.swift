import XCTest
@testable import capcap

final class AgentLaunchPolicyTests: XCTestCase {
    func testAllowsCallerAttributedLaunch() {
        XCTAssertEqual(AgentLaunchPolicy.evaluate(currentPID: 42, responsiblePID: 23), .callerAttributed)
    }

    func testRefusesSelfAttributedLaunch() {
        XCTAssertEqual(AgentLaunchPolicy.evaluate(currentPID: 42, responsiblePID: 42), .selfAttributed)
    }

    func testRefusesUnknownOrInvalidResponsibility() {
        XCTAssertEqual(AgentLaunchPolicy.evaluate(currentPID: 42, responsiblePID: nil), .unavailable)
        XCTAssertEqual(AgentLaunchPolicy.evaluate(currentPID: 42, responsiblePID: -1), .unavailable)
        XCTAssertEqual(AgentLaunchPolicy.evaluate(currentPID: 42, responsiblePID: 0), .unavailable)
        XCTAssertEqual(AgentLaunchPolicy.evaluate(currentPID: 42, responsiblePID: 1), .unavailable)
    }
}
