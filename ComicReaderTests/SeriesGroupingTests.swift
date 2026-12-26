//
//  SeriesGroupingTests.swift
//  ComicReaderTests
//
//  Which series a comic belongs to, and how the library folds into stacks.
//

import XCTest
@testable import ComicReader

@MainActor
final class SeriesGroupingTests: XCTestCase {

    private func book(_ title: String, series: String? = nil, number: String? = nil,
                      path: String? = nil) -> ComicBook {
        let book = ComicBook(title: title, fileName: "x.cbz", pageCount: 1, coverName: nil)
        book.series = series
        book.issueNumber = number
        book.sourceRelativePath = path
        return book
    }

    func testSeriesFromFileName() {
        let expected: [String: String?] = [
            "Asterix 05": "Asterix",
            "Asterix #5 (1966)": "Asterix",
            "Asterix #5": "Asterix",
            "Asterix_05_(Digital)": "Asterix",
            "Asterix T05 - Le Tour de Gaule": "Asterix",
            "Asterix - Tome 5 - Le Tour de Gaule": "Asterix",
            "Asterix - 05 - Tour de France": "Asterix",
            "Asterix Vol. 5": "Asterix",
            "Asterix 05: Tour": "Asterix",
            "Spider-Man 2099 01": "Spider-Man 2099",
            "Die Abrafaxe 12.5": "Die Abrafaxe",
            "Lustiges Taschenbuch Band 100": "Lustiges Taschenbuch",
            "Et 5": "Et",
            "1900": nil,
            "05 - Asterix": nil,
            "Watchmen": nil,
            "R2D2": nil,
            "The 3 Musketeers": nil,
        ]
        for (title, series) in expected {
            XCTAssertEqual(SeriesGrouping.seriesName(fromTitle: title), series, title)
        }
    }

    func testMetadataWinsThenFileNameThenFolder() {
        XCTAssertEqual(SeriesGrouping.seriesName(of: book("Foo 1", series: "Topolino", path: "Bar/Foo 1.cbz")), "Topolino")
        XCTAssertEqual(SeriesGrouping.seriesName(of: book("Foo 1", path: "Bar/Foo 1.cbz")), "Foo")
        XCTAssertEqual(SeriesGrouping.seriesName(of: book("1900", path: "Disney/Topolino/1900.cbz")), "Topolino")
        XCTAssertNil(SeriesGrouping.seriesName(of: book("1900", path: "1900.cbz")))
        XCTAssertNil(SeriesGrouping.seriesName(of: book("Watchmen")))
    }

    /// Stacks stand where their first comic stood, hold their comics in issue order, and a lone
    /// comic of a series stays a comic.
    func testGrouping() {
        let ten = book("a", series: "Topolino", number: "10")
        let lone = book("Asterix 05")
        let two = book("b", series: "Topolino", number: "2")
        let three = book("c", series: "topolino", number: "3")
        let plain = book("Watchmen")
        let (items, stacks) = SeriesGrouping.group([lone, ten, plain, two, three])

        XCTAssertEqual(items.map(\.id), [lone.id, two.id, plain.id])
        XCTAssertEqual(items[1].books.map(\.id), [two.id, three.id, ten.id])
        guard case .series = items[1], case .comic = items[0] else { return XCTFail("wrong kinds") }
        XCTAssertEqual(stacks.count, 2, "a series of one is still reachable by key")
    }
}
