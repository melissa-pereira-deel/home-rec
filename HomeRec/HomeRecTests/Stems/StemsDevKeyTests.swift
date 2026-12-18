//
//  StemsDevKeyTests.swift
//  HomeRecTests
//
//  The Debug-only developer switch is proven absent from Release by searching
//  the built binary for its key (`scripts/check-release-binary.sh`). That
//  search only works for a key longer than 15 UTF-8 bytes: Swift stores a
//  string of 15 bytes or fewer inside the value itself, and under `-O` builds
//  it from immediates in code, so its bytes never appear contiguously and the
//  search passes even when Release reads the key. This pins the length here,
//  in the Debug suite, so a rename that shortens the key fails long before a
//  Release build is cut.
//

import Testing
@testable import HomeRec

#if DEBUG
struct StemsDevKeyTests {

    @Test("The developer switch's key is long enough for the Release binary search to see it")
    func devKeyIsLongerThanASmallString() {
        #expect(StemsFeature.devEnabledDefaultsKey.utf8.count > 15)
    }
}
#endif
