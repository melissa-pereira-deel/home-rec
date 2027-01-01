//
//  BundledLicencesTests.swift
//  HomeRecTests
//
//  Sparkle's licence and the fonts' ask for their text to go with every copy,
//  so it has to be in the app, not only in the repository (BL-194). `Bundle.main`
//  is the built app here, as in `InfoPlistTests`.
//

import CoreText
import Foundation
import Testing

struct BundledLicencesTests {

    private func bundled(_ name: String) throws -> String {
        let url = try #require(Bundle.main.url(forResource: name, withExtension: nil), "\(name) is not in the app")
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test("The app carries its own licence, Sparkle's and the fonts'")
    func licencesAreInTheApp() throws {
        #expect(try bundled("LICENSE").contains("Apache License"))

        let notice = try bundled("NOTICE")
        #expect(notice.contains("Copyright (c) 2006-2013 Andy Matuschak."))
        #expect(notice.contains("Copyright 2003-2005 Colin Percival"), "Sparkle's own notices are missing")
        #expect(notice.contains("SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007"))
        #expect(notice.contains("5) The Font Software, modified or unmodified"), "the font licence is not whole")
    }

    /// Asked of the font files themselves, so a new or updated font cannot ship
    /// under another one's notice.
    @Test("Every font in the app is credited with the copyright line it carries")
    func fontsAreCredited() throws {
        let notice = try bundled("NOTICE")
        let fonts = try #require(Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil))
        try #require(!fonts.isEmpty)
        for font in fonts {
            let descriptors = CTFontManagerCreateFontDescriptorsFromURL(font as CFURL) as? [CTFontDescriptor]
            let descriptor = try #require(descriptors?.first)
            let copyright = try #require(
                CTFontCopyName(CTFontCreateWithFontDescriptor(descriptor, 0, nil), kCTFontCopyrightNameKey) as String?
            )
            #expect(notice.contains(copyright), "\(font.lastPathComponent) says: \(copyright)")
        }
    }
}
