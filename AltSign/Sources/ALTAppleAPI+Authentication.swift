//
//  ALTAppleAPI+Authentication.swift
//  AltSign
//
//  Created by Riley Testut on 8/15/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

import Foundation

@_exported import CAltSign
import CAltSign.Private

// Don't follow redirects for GrandSlam requests so an unexpected redirect surfaces as an HTTP error.
private final class AuthenticationSessionDelegate: NSObject, URLSessionTaskDelegate
{
    static let shared = AuthenticationSessionDelegate()
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void)
    {
        completionHandler(nil)
    }
}

public extension ALTAppleAPIError
{
    static func unknown(statusCode: Int? = nil, failure: String? = nil, userInfo: [String: Any] = [:], sourceFile: String = #fileID, sourceLine: UInt = #line) -> ALTAppleAPIError
    {
        var userInfo = userInfo
        userInfo[ALTSourceFileErrorKey] = sourceFile
        userInfo[ALTSourceLineErrorKey] = sourceLine
        
        if let failure
        {
            userInfo[NSLocalizedFailureErrorKey] = failure
        }
        
        if let statusCode
        {
            userInfo[ALTHTTPStatusCode] = statusCode
            userInfo[NSLocalizedFailureReasonErrorKey] = String(format: NSLocalizedString("Apple's authentication servers returned an error (HTTP %d).", comment: ""), statusCode)
            
            if statusCode == 503
            {
                userInfo[NSLocalizedRecoverySuggestionErrorKey] = NSLocalizedString("This is most likely a problem on Apple's end, or you may have been rate limited. Please wait and try again later.", comment: "")
            }
            else if statusCode >= 300
            {
                userInfo[NSLocalizedRecoverySuggestionErrorKey] = NSLocalizedString("This is most likely a problem on Apple's end, not with your Apple ID or password.", comment: "")
            }
        }
        
        let error = ALTAppleAPIError(.unknown, userInfo: userInfo)
        return error
    }
}

public extension ALTAppleAPI
{
    @objc func authenticate(appleID unsanitizedAppleID: String,
                            password: String,
                            anisetteData: ALTAnisetteData,
                            verificationHandler: ((@escaping (String?) -> Void) -> Void)?,
                            completionHandler: @escaping (ALTAccount?, ALTAppleAPISession?, Error?) -> Void)
    {
        // Authenticating only works with lowercase email address, even if Apple ID contains capital letters.
        let sanitizedAppleID = unsanitizedAppleID.lowercased()
        
        do
        {
            let context = GSAContext(username: sanitizedAppleID, password: password)
            guard let publicKey = context.start() else { throw ALTAppleAPIError(.authenticationHandshakeFailed) }
            
            func beginAuthentication(using anisetteData: ALTAnisetteData, hasResynchronized: Bool = false)
            {
                let clientDictionary = self.makeClientDictionary(anisetteData: anisetteData)
                let parameters = [
                    "A2k": publicKey,
                    "cpd": clientDictionary,
                    "ps": ["s2k", "s2k_fo"],
                    "o": "init",
                    "u": sanitizedAppleID
                ] as [String: Any]
            
                self.sendAuthenticationRequest(parameters: parameters, anisetteData: anisetteData) { (result) in
                    do
                    {
                        let responseDictionary = try result.get()
                        if let status = responseDictionary["Status"] as? [String: Any], status["hsc"] as? Int == 434
                        {
                            guard !hasResynchronized, let resync = self.anisetteDataResyncHandler else { throw ALTAppleAPIError(.invalidAnisetteData) }
                            let sim = (status["X-Apple-I-MD-DATA"] as? String) ??
                                      (status["X-Apple-I-MD-DATA"] as? Data)?.base64EncodedString()
                            guard let sim, !sim.isEmpty else { throw ALTAppleAPIError(.invalidAnisetteData) }
                            resync(sim) { data, error in
                                guard let data else { return completionHandler(nil, nil, error ?? ALTAppleAPIError(.invalidAnisetteData)) }
                                // Same SRP context and A2k; all later steps use the resynchronized cpd.
                                beginAuthentication(using: data, hasResynchronized: true)
                            }
                            return
                        }

                        guard let c = responseDictionary["c"] as? String,
                              let salt = responseDictionary["s"] as? Data,
                              let iterations = responseDictionary["i"] as? Int,
                              let serverPublicKey = responseDictionary["B"] as? Data
                        else { throw URLError(.badServerResponse) }
                    
                        context.salt = salt
                        context.serverPublicKey = serverPublicKey
                    
                        let sp = responseDictionary["sp"] as? String
                        let isHexadecimal = (sp == "s2k_fo")                    
                    
                        guard let verificationMessage = context.makeVerificationMessage(iterations: iterations, isHexadecimal: isHexadecimal) else {
                            throw ALTAppleAPIError(.authenticationHandshakeFailed)
                        }
                    
                        let parameters = [
                            "c": c,
                            "cpd": clientDictionary,
                            "M1": verificationMessage,
                            "o": "complete",
                            "u": sanitizedAppleID
                        ] as [String: Any]
                    
                        self.sendAuthenticationRequest(parameters: parameters, anisetteData: anisetteData) { (result) in
                            do
                            {
                                let responseDictionary = try result.get()
                            
                                guard let serverVerificationMessage = responseDictionary["M2"] as? Data,
                                      let serverDictionary = responseDictionary["spd"] as? Data,
                                      let statusDictionary = responseDictionary["Status"] as? [String: Any]
                                else { throw URLError(.badServerResponse) }
                            
                                guard context.verifyServerVerificationMessage(serverVerificationMessage) else { throw ALTAppleAPIError(.authenticationHandshakeFailed) }
                                guard let decryptedData = serverDictionary.decryptedCBC(context: context) else { throw ALTAppleAPIError(.authenticationHandshakeFailed) }
                            
                                guard let decryptedDictionary = try PropertyListSerialization.propertyList(from: decryptedData, format: nil) as? [String: Any],
                                      let dsid = decryptedDictionary["adsid"] as? String,
                                      let idmsToken = decryptedDictionary["GsIdmsToken"] as? String
                                else { throw URLError(.badServerResponse) }
                            
                                context.dsid = dsid
                            
                                func signInAgain()
                                {
                                    self.refreshAnisetteData(anisetteData) { (result) in
                                        switch result
                                        {
                                        case .failure(let error): completionHandler(nil, nil, error)
                                        case .success(let anisetteData):
                                            // Apple already accepted a verification code, so fail rather than prompt again if it asks for another one.
                                            self.authenticate(appleID: unsanitizedAppleID, password: password, anisetteData: anisetteData, verificationHandler: nil) { (account, session, error) in
                                                if let error = error as? ALTAppleAPIError, error.code == .requiresTwoFactorAuthentication
                                                {
                                                    completionHandler(nil, nil, ALTAppleAPIError.unknown(failure: NSLocalizedString("Could not complete two-factor authentication.", comment: ""),
                                                                                                         userInfo: [NSLocalizedFailureReasonErrorKey: NSLocalizedString("Apple accepted the verification code but didn't finish signing in.", comment: "")]))
                                                }
                                                else
                                                {
                                                    completionHandler(account, session, error)
                                                }
                                            }
                                        }
                                    }
                                }
                            
                                // Since October 2026 Apple often sends the code to trusted devices on its own.
                                // It then answers with hsc 409 and no "au" value instead of "trustedDeviceSecondaryAuth".
                                let authType = statusDictionary["au"] as? String
                                let isCodeAlreadySent = (authType ?? "").isEmpty && statusDictionary["hsc"] as? Int == 409
                            
                                switch isCodeAlreadySent ? "trustedDeviceSecondaryAuth" : authType
                                {
                                case "trustedDeviceSecondaryAuth":
                                    guard let verificationHandler = verificationHandler else { throw ALTAppleAPIError(.requiresTwoFactorAuthentication) }
                                
                                    self.requestTrustedDeviceTwoFactorCode(dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData, isCodeAlreadySent: isCodeAlreadySent, verificationHandler: verificationHandler) { (result) in
                                        switch result
                                        {
                                        case .failure(let error): completionHandler(nil, nil, error)
                                        case .success: signInAgain()
                                        }
                                    }
                                
                                case "secondaryAuth":
                                    guard let verificationHandler = verificationHandler else { throw ALTAppleAPIError(.requiresTwoFactorAuthentication) }
                                
                                    self.requestSMSTwoFactorCode(dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData, verificationHandler: verificationHandler) { (result) in
                                        switch result
                                        {
                                        case .failure(let error): completionHandler(nil, nil, error)
                                        case .success: signInAgain()
                                        }
                                    }
                                
                                default:
                                    guard let sessionKey = decryptedDictionary["sk"] as? Data,
                                          let c = decryptedDictionary["c"] as? Data
                                    else { throw URLError(.badServerResponse) }
                                
                                    context.sessionKey = sessionKey
                                
                                    let app = "com.apple.gs.xcode.auth"
                                    guard let checksum = context.makeChecksum(appName: app) else { throw ALTAppleAPIError(.authenticationHandshakeFailed) }
                                
                                    self.refreshAnisetteData(anisetteData) { (result) in
                                        let anisetteData: ALTAnisetteData
                                        do { anisetteData = try result.get() }
                                        catch { return completionHandler(nil, nil, error) }
                                    
                                        let parameters = [
                                            "app": [app],
                                            "c": c,
                                            "checksum": checksum,
                                            "cpd": self.makeClientDictionary(anisetteData: anisetteData),
                                            "o": "apptokens",
                                            "t": idmsToken,
                                            "u": dsid
                                        ] as [String: Any]
                                    
                                        self.fetchAuthToken(app: app, parameters: parameters, context: context, anisetteData: anisetteData) { (result) in
                                            switch result
                                            {
                                            case .failure(let error): completionHandler(nil, nil, error)
                                            case .success(let token):
                                            
                                                let session = ALTAppleAPISession(dsid: dsid, authToken: token, anisetteData: anisetteData)
                                                self.fetchAccount(session: session) { (result) in
                                                    switch result
                                                    {
                                                    case .failure(let error): completionHandler(nil, nil, error)
                                                    case .success(let account): completionHandler(account, session, nil)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            catch
                            {
                                completionHandler(nil, nil, error)
                            }
                        }
                    }
                    catch
                    {
                        completionHandler(nil, nil, error)
                    }
                }
            }
            
            beginAuthentication(using: anisetteData)
        }
        catch
        {
            completionHandler(nil, nil, error)
        }
    }
}

private extension ALTAppleAPI
{
    func makeClientDictionary(anisetteData: ALTAnisetteData) -> [String: Any]
    {
        let clientDictionary = [
            "bootstrap": "true",
            "capp": "Xcode",
            "icscrec": "true",
            "pbe": "false",
            "prkgen": "true",
            "svct": "iCloud",
            "loc": "en_US",
            "X-Apple-I-MD": anisetteData.oneTimePassword,
            "X-Apple-I-MD-M": anisetteData.machineID,
            "X-Mme-Device-Id": anisetteData.deviceUniqueIdentifier,
        ] as [String: Any]
        
        return clientDictionary
    }
    
    func refreshAnisetteData(_ anisetteData: ALTAnisetteData, completionHandler: @escaping (Result<ALTAnisetteData, Error>) -> Void)
    {
        guard let anisetteDataRefreshHandler = self.anisetteDataRefreshHandler else { return completionHandler(.success(anisetteData)) }
        
        anisetteDataRefreshHandler { (anisetteData, error) in
            if let anisetteData = anisetteData
            {
                completionHandler(.success(anisetteData))
            }
            else
            {
                completionHandler(.failure(error ?? ALTAppleAPIError.unknown()))
            }
        }
    }
    
    func fetchAuthToken(app: String, parameters: [String: Any], context: GSAContext, anisetteData: ALTAnisetteData, completionHandler: @escaping (Result<String, Error>) -> Void)
    {
        self.sendAuthenticationRequest(parameters: parameters, anisetteData: anisetteData) { (result) in
            do
            {
                let responseDictionary = try result.get()
                
                guard let encryptedToken = responseDictionary["et"] as? Data else { throw URLError(.badServerResponse) }
                guard let token = encryptedToken.decryptedGCM(context: context) else { throw ALTAppleAPIError(.authenticationHandshakeFailed) }
                
                guard let tokensDictionary = try PropertyListSerialization.propertyList(from: token, format: nil) as? [String: Any] else {
                    throw URLError(.badServerResponse)
                }
                
                guard let appTokens = tokensDictionary["t"] as? [String: Any],
                      let tokens = appTokens[app] as? [String: Any],
                      let authToken = tokens["token"] as? String
                else { throw URLError(.badServerResponse) }
                
                completionHandler(.success(authToken))
            }
            catch
            {
                completionHandler(.failure(error))
            }
        }
    }
    
    func requestTrustedDeviceTwoFactorCodeUsingCodes(dsid: String,
                                           idmsToken: String,
                                           anisetteData: ALTAnisetteData,
                                           isCodeAlreadySent: Bool,
                                           verificationHandler: @escaping (@escaping (String?) -> Void) -> Void,
                                           completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        let requestURL = URL(string: "https://gsa.apple.com/auth/verify/trusteddevice")!
        let verifyURL = URL(string: "https://gsa.apple.com/grandslam/GsService2/validate")!
        
        func responseHandler(verificationCode: String?)
        {
            guard let verificationCode = verificationCode else { return completionHandler(.failure(ALTAppleAPIError(.requiresTwoFactorAuthentication))) }
            
            // Typing the code can take longer than the one-time password stays valid, so fetch fresh anisette data first.
            self.refreshAnisetteData(anisetteData) { (result) in
                do
                {
                    let anisetteData = try result.get()
                    
                    var request = self.makeTwoFactorCodeRequest(url: verifyURL, dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData)
                    request.allHTTPHeaderFields?["security-code"] = verificationCode
                    
                    self.sendGSARequest(request) { (result) in
                        do
                        {
                            let (data, httpResponse) = try result.get()
                            
                            guard (200 ..< 300).contains(httpResponse.statusCode) else { throw ALTAppleAPIError.unknown(statusCode: httpResponse.statusCode) }
                            
                            guard let responseDictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                                throw URLError(.badServerResponse)
                            }
                            
                            let errorCode = responseDictionary["ec"] as? Int ?? 0
                            guard errorCode != 0 else { return completionHandler(.success(())) }
                            
                            switch errorCode
                            {
                            case -21669: throw ALTAppleAPIError(.incorrectVerificationCode)
                            default:
                                guard let errorDescription = responseDictionary["em"] as? String else { throw ALTAppleAPIError.unknown() }
                                
                                let localizedDescription = errorDescription + " (\(errorCode))"
                                throw NSError(domain: ALTUnderlyingAppleAPIErrorDomain, code: errorCode, userInfo: [NSLocalizedDescriptionKey: localizedDescription])
                            }
                        }
                        catch
                        {
                            completionHandler(.failure(error))
                        }
                    }
                }
                catch
                {
                    completionHandler(.failure(error))
                }
            }
        }
        
        guard !isCodeAlreadySent else {
            // Asking for another code here would make the one Apple already sent stop working.
            return verificationHandler(responseHandler)
        }
        
        let request = self.makeTwoFactorCodeRequest(url: requestURL, dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData)
        
        self.sendGSARequest(request) { (result) in
            do
            {
                let (_, response) = try result.get()
                guard (200 ..< 300).contains(response.statusCode) else {
                    throw ALTAppleAPIError.unknown(statusCode: response.statusCode, failure: NSLocalizedString("Could not request a verification code from Apple.", comment: ""))
                }
                
                verificationHandler(responseHandler)
            }
            catch
            {
                completionHandler(.failure(error))
            }
        }
    }
    
    func requestSMSTwoFactorCodeUsingCodes(dsid: String,
                                 idmsToken: String,
                                 anisetteData: ALTAnisetteData,
                                 verificationHandler: @escaping (@escaping (String?) -> Void) -> Void,
                                 completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        let requestURL = URL(string: "https://gsa.apple.com/auth/verify/phone")!
        let verifyURL = URL(string: "https://gsa.apple.com/auth/verify/phone/securitycode")!

        var request = self.makeTwoFactorCodeRequest(url: requestURL, dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do
        {
            let bodyJSON = [
                "phoneNumber": ["id": 1],
                "mode": "sms"
            ] as [String : Any]
            
            let bodyData = try JSONSerialization.data(withJSONObject: bodyJSON)
            request.httpBody = bodyData
        }
        catch
        {
            completionHandler(.failure(error))
            return
        }
        
        self.sendGSARequest(request) { (result) in
            do
            {
                let (_, response) = try result.get()
                guard (200 ..< 300).contains(response.statusCode) else {
                    throw ALTAppleAPIError.unknown(statusCode: response.statusCode, failure: NSLocalizedString("Could not request an SMS verification code from Apple.", comment: ""))
                }
                
                func responseHandler(verificationCode: String?)
                {
                    do
                    {
                        guard let verificationCode = verificationCode else { throw ALTAppleAPIError(.requiresTwoFactorAuthentication) }
                        
                        var request = self.makeTwoFactorCodeRequest(url: verifyURL, dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData)
                        request.httpMethod = "POST"
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        request.setValue("application/json", forHTTPHeaderField: "Accept")
                        
                        let bodyJSON = [
                            "securityCode": ["code": verificationCode],
                            "phoneNumber": ["id": 1],
                            "mode": "sms"
                        ] as [String : Any]
                        
                        let bodyData = try JSONSerialization.data(withJSONObject: bodyJSON)
                        request.httpBody = bodyData
                        
                        self.sendGSARequest(request) { (result) in
                            do
                            {
                                let (_, httpResponse) = try result.get()
                                
                                guard httpResponse.statusCode == 200,
                                      httpResponse.allHeaderFields.keys.contains("X-Apple-PE-Token") // PE token is included in headers if we sent correct verification code.
                                else { throw ALTAppleAPIError(.incorrectVerificationCode) }
                                
                                completionHandler(.success(()))
                            }
                            catch
                            {
                                completionHandler(.failure(error))
                            }
                        }
                    }
                    catch
                    {
                        completionHandler(.failure(error))
                    }
                }
                
                verificationHandler(responseHandler)
            }
            catch
            {
                completionHandler(.failure(error))
            }
        }
    }
    
    func fetchAccount(session: ALTAppleAPISession, completionHandler: @escaping (Result<ALTAccount, Error>) -> Void)
    {
        let url = URL(string: "viewDeveloper.action", relativeTo: self.baseURL)!
        
        self.sendRequest(with: url, additionalParameters: nil, session: session, team: nil) { (responseDictionary, requestError) in
            do
            {
                guard let responseDictionary = responseDictionary else { throw requestError ?? ALTAppleAPIError.unknown() }
                
                guard let account = try self.processResponse(responseDictionary, parseHandler: { () -> Any? in
                    guard let dictionary = responseDictionary["developer"] as? [String: Any] else { return nil }
                    let account = ALTAccount(responseDictionary: dictionary)
                    return account
                }, resultCodeHandler: nil) as? ALTAccount else {
                    throw ALTAppleAPIError.unknown()
                }
                
                completionHandler(.success(account))
            }
            catch
            {
                completionHandler(.failure(error))
            }
        }
    }
}

private extension ALTAppleAPI
{
    // GrandSlam rejects most requests with HTTP 503 when the User-Agent has no Darwin version.
    var userAgent: String { self.authenticationUserAgent ?? "akd/1.0 CFNetwork/808.1.4 Darwin/16.7.0" }
    
    func sendGSARequest(_ request: URLRequest, completionHandler: @escaping (Result<(Data, HTTPURLResponse), Error>) -> Void)
    {
        // Create a new session, and limit the maximum connections to just one at a time.
        // Otherwise, Apple's servers may reject connections with more than 2 requests.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        
        let session = URLSession(configuration: configuration, delegate: AuthenticationSessionDelegate.shared, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        
        let dataTask = session.dataTask(with: request) { (data, response, error) in
            do
            {
                guard let data = data, let httpResponse = response as? HTTPURLResponse else { throw error ?? ALTAppleAPIError.unknown() }
                
                #if LOG_GSA
                // Only log the response, NOT the request, because request headers contain the identity token and anisette data.
                let body = String(data: data, encoding: .utf8) ?? "<\(data.count) bytes>"
                print("GSA Request Body:", body)
                #endif
                
                completionHandler(.success((data, httpResponse)))
            }
            catch
            {
                completionHandler(.failure(error))
            }
        }
        
        dataTask.resume()
    }
    
    func sendAuthenticationRequest(parameters requestParameters: [String: Any], anisetteData: ALTAnisetteData, completionHandler: @escaping (Result<[String: Any], Error>) -> Void)
    {
        do
        {
            let requestURL = URL(string: "https://gsa.apple.com/grandslam/GsService2")!
            
            let parameters = [
                "Header": ["Version": "1.0.1"],
                "Request": requestParameters
            ]
            
            let httpHeaders = [
                "Content-Type": "text/x-xml-plist",
                "X-MMe-Client-Info": anisetteData.deviceDescription,
                "Accept": "text/x-xml-plist",
                "X-Xcode-Version": "27.0 (27A5218g)",
                "X-Apple-App-Info": "com.apple.gs.xcode.auth",
                "X-Apple-Client-App-Name": "Xcode",
                "X-Apple-I-Client-Bundle-Id": "com.apple.dt.Xcode",
                "X-Apple-I-SRL-NO": anisetteData.deviceSerialNumber,
                "Connection": "close",
                "User-Agent": self.userAgent
            ]
            
            let bodyData = try PropertyListSerialization.data(fromPropertyList: parameters, format: .xml, options: 0)
            
            var request = URLRequest(url: requestURL)
            request.httpMethod = "POST"
            request.httpBody = bodyData
            httpHeaders.forEach { request.addValue($0.value, forHTTPHeaderField: $0.key) }
            
            self.sendGSARequest(request) { (result) in
                do
                {
                    let (data, httpResponse) = try result.get()
                    
                    // GSA answers rejected clients with an HTML error page (e.g. 503), which would otherwise surface as a plist parsing error.
                    guard (200 ..< 300).contains(httpResponse.statusCode) else { throw ALTAppleAPIError.unknown(statusCode: httpResponse.statusCode) }
                    
                    guard let responseDictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                          let dictionary = responseDictionary["Response"] as? [String: Any],
                          let status = dictionary["Status"] as? [String: Any]
                    else { throw URLError(.badServerResponse) }
                                        
                    // hsc 434 is a protocol resync, handled once by the original init.
                    if status["hsc"] as? Int == 434 { return completionHandler(.success(dictionary)) }
                    let errorCode = status["ec"] as? Int ?? 0
                    guard errorCode != 0 else { return completionHandler(.success(dictionary)) }
                    
                    switch errorCode
                    {
                    case -20101, -22406: throw ALTAppleAPIError(.incorrectCredentials)
                    case -22421: throw ALTAppleAPIError(.invalidAnisetteData)
                    default:
                        guard let errorDescription = status["em"] as? String else { throw ALTAppleAPIError.unknown() }
                        
                        let localizedDescription = errorDescription + " (\(errorCode))"
                        throw NSError(domain: ALTUnderlyingAppleAPIErrorDomain, code: errorCode, userInfo: [NSLocalizedDescriptionKey: localizedDescription])
                    }
                }
                catch
                {
                    completionHandler(.failure(error))
                }
            }
        }
        catch
        {
            completionHandler(.failure(error))
        }
    }
    
    func makeTwoFactorCodeRequest(url: URL,
                                  dsid: String,
                                  idmsToken: String,
                                  anisetteData: ALTAnisetteData) -> URLRequest
    {
        let identityToken = dsid + ":" + idmsToken
        
        let identityTokenData = identityToken.data(using: .utf8)!
        let encodedIdentityToken = identityTokenData.base64EncodedString()
        
        let httpHeaders = [
            "Accept": "text/x-xml-plist",
            "X-Xcode-Version": "27.0 (27A5218g)",
            "Connection": "close",
            "Accept-Language": "en-us",
            "Content-Type": "text/x-xml-plist",
            "User-Agent": self.userAgent,
            "X-Apple-App-Info": "com.apple.gs.xcode.auth",
            "X-Apple-Client-App-Name": "Xcode",
            "X-Apple-I-SRL-NO": anisetteData.deviceSerialNumber,
            "X-Apple-Identity-Token": encodedIdentityToken,
            "X-Apple-I-MD-M": anisetteData.machineID,
            "X-Apple-I-MD": anisetteData.oneTimePassword,
            "X-Apple-I-MD-LU": anisetteData.localUserID,
            "X-Apple-I-MD-RINFO": "\(anisetteData.routingInfo)",
            "X-Mme-Device-Id": anisetteData.deviceUniqueIdentifier,
            "X-MMe-Client-Info": anisetteData.deviceDescription,
            "X-Apple-I-Client-Time": self.dateFormatter.string(from: anisetteData.date),
            "X-Apple-Locale": anisetteData.locale.identifier,
            "X-Apple-I-TimeZone": anisetteData.timeZone.abbreviation() ?? "PST"
        ]
        
        var request = URLRequest(url: url)
        httpHeaders.forEach { request.addValue($0.value, forHTTPHeaderField: $0.key) }
        
        return request
    }
}

// MARK: - Security keys -

private extension ALTAppleAPI
{
    func requestTrustedDeviceTwoFactorCode(dsid: String,
                                           idmsToken: String,
                                           anisetteData: ALTAnisetteData,
                                           isCodeAlreadySent: Bool,
                                           verificationHandler: @escaping (@escaping (String?) -> Void) -> Void,
                                           completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        // Apple already pushed a code to the trusted devices, so this isn't a security-key account.
        guard !isCodeAlreadySent else {
            return self.requestTrustedDeviceTwoFactorCodeUsingCodes(dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData, isCodeAlreadySent: isCodeAlreadySent, verificationHandler: verificationHandler, completionHandler: completionHandler)
        }
        
        self.verifyWithSecurityKeyIfRequired(dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData) { (result) in
            switch result
            {
            case .failure(let error): completionHandler(.failure(error))
            case .success(true): completionHandler(.success(()))
            case .success(false): self.requestTrustedDeviceTwoFactorCodeUsingCodes(dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData, isCodeAlreadySent: isCodeAlreadySent, verificationHandler: verificationHandler, completionHandler: completionHandler)
            }
        }
    }
    
    func requestSMSTwoFactorCode(dsid: String,
                                 idmsToken: String,
                                 anisetteData: ALTAnisetteData,
                                 verificationHandler: @escaping (@escaping (String?) -> Void) -> Void,
                                 completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        // Accounts protected with security keys have no trusted phone numbers (Apple refuses SMS with HTTP 405), so check for them first.
        self.verifyWithSecurityKeyIfRequired(dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData) { (result) in
            switch result
            {
            case .failure(let error): completionHandler(.failure(error))
            case .success(true): completionHandler(.success(()))
            case .success(false): self.requestSMSTwoFactorCodeUsingCodes(dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData, verificationHandler: verificationHandler, completionHandler: completionHandler)
            }
        }
    }
    
    /// Completes two-factor authentication with a USB security key if the account uses security keys.
    /// Returns false when the account doesn't use them, so the caller falls back to verification codes.
    func verifyWithSecurityKeyIfRequired(dsid: String, idmsToken: String, anisetteData: ALTAnisetteData, completionHandler: @escaping (Result<Bool, Error>) -> Void)
    {
        let authURL = URL(string: "https://gsa.apple.com/auth")!
        let verifyURL = URL(string: "https://gsa.apple.com/auth/verify/security/key")!
        
        var request = self.makeTwoFactorCodeRequest(url: authURL, dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        
        self.sendGSARequest(request) { (result) in
            guard case .success(let (data, response)) = result, (200 ..< 300).contains(response.statusCode),
                  let authInfo = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let challenge = SecurityKeyChallenge(authInfo: authInfo)
            else { return completionHandler(.success(false)) }
            
            // Apple ties the verification to this /auth session.
            var continuationHeaders: [String: String] = [:]
            for name in ["scnt", "X-Apple-ID-Session-Id"]
            {
                if let value = response.value(forHTTPHeaderField: name) { continuationHeaders[name] = value }
            }
            
            DispatchQueue.global(qos: .userInitiated).async {
                do
                {
                    let assertion = try SecurityKeySigner.sign(challenge) {
                        DispatchQueue.main.async {
                            NotificationCenter.default.post(name: .ALTSecurityKeyTouchRequired, object: nil, userInfo: ["keyNames": challenge.keyNames])
                        }
                    }
                    
                    // Touching the key can take longer than the one-time password stays valid, so fetch fresh anisette data first.
                    self.refreshAnisetteData(anisetteData) { (result) in
                        do
                        {
                            let anisetteData = try result.get()
                            
                            var request = self.makeTwoFactorCodeRequest(url: verifyURL, dsid: dsid, idmsToken: idmsToken, anisetteData: anisetteData)
                            request.httpMethod = "POST"
                            request.setValue("application/json", forHTTPHeaderField: "Accept")
                            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                            request.setValue(SecurityKeyChallenge.origin, forHTTPHeaderField: "Origin")
                            request.setValue(SecurityKeyChallenge.origin + "/auth", forHTTPHeaderField: "Referer")
                            for (name, value) in continuationHeaders { request.setValue(value, forHTTPHeaderField: name) }
                            request.httpBody = try JSONSerialization.data(withJSONObject: assertion.payload(for: challenge))
                            
                            self.sendGSARequest(request) { (result) in
                                do
                                {
                                    let (_, response) = try result.get()
                                    guard (200 ..< 300).contains(response.statusCode) else {
                                        throw ALTAppleAPIError.unknown(statusCode: response.statusCode, failure: NSLocalizedString("Apple didn't accept the security key.", comment: ""))
                                    }
                                    
                                    completionHandler(.success(true))
                                }
                                catch
                                {
                                    completionHandler(.failure(error))
                                }
                            }
                        }
                        catch
                        {
                            completionHandler(.failure(error))
                        }
                    }
                }
                catch
                {
                    completionHandler(.failure(error))
                }
            }
        }
    }
}
