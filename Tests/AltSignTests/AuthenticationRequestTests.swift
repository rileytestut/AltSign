import Foundation
import XCTest
@testable import AltSign

/// Exercise the request builders without an account, a network connection, or a live sign-in.
final class AuthenticationRequestTests: XCTestCase
{
    private let api = ALTAppleAPI.shared

    private func fixture(serial: String = "fixture-serial") -> ALTAnisetteData
    {
        ALTAnisetteData(machineID: "fixture-machine",
                        oneTimePassword: "fixture-otp",
                        localUserID: "fixture-user",
                        routingInfo: 1,
                        deviceUniqueIdentifier: "fixture-device",
                        deviceSerialNumber: serial,
                        deviceDescription: "fixture-description",
                        date: Date(timeIntervalSince1970: 0),
                        locale: Locale(identifier: "en_US"),
                        timeZone: TimeZone(secondsFromGMT: 0)!)
    }

    private func verificationRequest(_ data: ALTAnisetteData) -> URLRequest
    {
        self.api.makeTwoFactorCodeRequest(url: URL(string: "https://example.invalid/verify")!,
                                          dsid: "fixture", idmsToken: "fixture", anisetteData: data)
    }

    func testSignInAndVerificationUseTheSameNonemptyClientName() throws
    {
        let data = self.fixture()
        let client = self.api.makeClientDictionary(anisetteData: data)
        let request = try self.api.makeAuthenticationRequest(parameters: ["cpd": client], anisetteData: data)
        let body = try XCTUnwrap(request.httpBody)
        let plist = try PropertyListSerialization.propertyList(from: body, options: [], format: nil)
        let envelope = try XCTUnwrap(plist as? [String: Any])
        let parameters = try XCTUnwrap(envelope["Request"] as? [String: Any])
        let sentClient = try XCTUnwrap(parameters["cpd"] as? [String: Any])
        let name = try XCTUnwrap(sentClient["capp"] as? String)
        XCTAssertFalse(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Apple-Client-App-Name"), name)
        XCTAssertEqual(self.verificationRequest(data).value(forHTTPHeaderField: "X-Apple-Client-App-Name"), name)
    }

    func testSignInIncludesClientBundleIdentifier() throws
    {
        let request = try self.api.makeAuthenticationRequest(parameters: [:], anisetteData: self.fixture())
        let bundleID = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Apple-I-Client-Bundle-Id"))
        XCTAssertFalse(bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func testSignInAndVerificationUseTheCurrentDeviceMetadata() throws
    {
        for serial in ["fixture-1", "fixture-2"]
        {
            let data = self.fixture(serial: serial)
            let request = try self.api.makeAuthenticationRequest(parameters: [:], anisetteData: data)
            for step in [request, self.verificationRequest(data)]
            {
                XCTAssertEqual(step.value(forHTTPHeaderField: "X-Apple-I-SRL-NO"), serial)
                XCTAssertEqual(step.value(forHTTPHeaderField: "X-MMe-Client-Info"), data.deviceDescription)
            }
        }
    }
}
