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
