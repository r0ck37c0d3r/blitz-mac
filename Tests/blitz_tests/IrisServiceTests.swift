import Foundation
import Testing
@testable import Blitz

@Test func irisServiceAcceptsOnlyAppStoreConnectIrisURLs() {
    let accepted = [
        "https://appstoreconnect.apple.com/iris/v1/apps/1/resolutionCenterThreads",
        "https://appstoreconnect.apple.com/iris/v1/resolutionCenterThreads/2/resolutionCenterMessages?cursor=abc&limit=50",
        "https://APPSTORECONNECT.apple.com:443/iris/v1/apps",
    ]
    for url in accepted {
        #expect(IrisService.validatedURL(url) != nil, "\(url)")
    }

    let rejected = [
        "https://example.com/iris/v1/apps",
        "http://appstoreconnect.apple.com/iris/v1/apps",
        "https://appstoreconnect.apple.com.example.com/iris/v1/apps",
        "https://user:pass@appstoreconnect.apple.com/iris/v1/apps",
        "https://appstoreconnect.apple.com:8443/iris/v1/apps",
        "https://appstoreconnect.apple.com/olympus/v1/session",
        "https://appstoreconnect.apple.com/iris/../olympus/v1/session",
        "https://api.appstoreconnect.apple.com/iris/v1/apps",
        "/iris/v1/apps",
        "",
    ]
    for url in rejected {
        #expect(IrisService.validatedURL(url) == nil, "\(url)")
    }
}

@Test func irisRedirectGuardRefusesRedirectsOffTheIrisPath() async throws {
    func redirect(to target: String) -> URLRequest {
        var request = URLRequest(url: URL(string: target)!)
        request.setValue("session=secret", forHTTPHeaderField: "Cookie")
        return request
    }
    let refused = [
        "https://example.com/iris/v1/apps",
        "https://appstoreconnect.apple.com/olympus/v1/session",
        "https://appstoreconnect.apple.com/",
        "http://appstoreconnect.apple.com/iris/v1/apps",
        "https://idmsa.apple.com/iris/v1/apps",
    ]
    for target in refused {
        #expect(IrisRedirectGuard.allowedRedirect(redirect(to: target)) == nil, "\(target)")
    }
    let allowed = redirect(to: "https://appstoreconnect.apple.com/iris/v1/apps?cursor=x")
    #expect(IrisRedirectGuard.allowedRedirect(allowed) == allowed)

    // The delegate method URLSession calls gives the same answer.
    let guardDelegate = IrisRedirectGuard()
    let session = URLSession(configuration: .ephemeral)
    let task = session.dataTask(with: URL(string: "https://appstoreconnect.apple.com/iris/v1/apps")!)
    let response = HTTPURLResponse(
        url: URL(string: "https://appstoreconnect.apple.com/iris/v1/apps")!,
        statusCode: 302, httpVersion: nil, headerFields: nil)!
    let followed = await guardDelegate.urlSession(
        session, task: task, willPerformHTTPRedirection: response,
        newRequest: redirect(to: "https://example.com/iris/v1/apps"))
    #expect(followed == nil)
    session.invalidateAndCancel()
}

@Test func irisServiceGetOnceRefusesURLsOutsideIris() async {
    #expect(await IrisService.getOnce("https://example.com/iris/v1/apps", cookieHeader: "a=b") == nil)
    #expect(await IrisService.getOnce("https://appstoreconnect.apple.com/olympus/v1/session", cookieHeader: "a=b") == nil)
}
