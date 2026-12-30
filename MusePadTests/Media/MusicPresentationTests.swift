import XCTest
@testable import MusePad

final class MusicPresentationTests: XCTestCase {
    func testExplicitPauseEndsMotionBeforeTheMusicPlayerAcknowledgesIt() {
        var card = MusicPresentation()
        XCTAssertTrue(card.update(song: 1, playing: true, at: 0).motion)
        XCTAssertTrue(card.update(song: 1, playing: false, at: 3.99).motion)
        XCTAssertFalse(card.update(song: 1, playing: false, at: 4).motion)
        XCTAssertTrue(card.update(song: 1, playing: true, at: 6).motion)
        card.pause(at: 6.1)
        XCTAssertFalse(card.update(song: 1, playing: true, at: 6.11).motion)
        XCTAssertFalse(card.update(song: 1, playing: false, at: 6.2).motion)
        card.play()
        XCTAssertTrue(card.update(song: 1, playing: true, at: 6.3).resumed)
    }

    func testARepeatedPhoneObservationRestartsTheQuietPeriodWithoutAutoFocus() {
        var card = MusicPresentation()
        card.phone(active: true, at: 1)
        XCTAssertFalse(card.update(song: 1, playing: true, at: 2).motion)
        card.phone(active: false, at: 3)
        card.phone(active: true, at: 4)
        card.phone(active: false, at: 6)
        XCTAssertFalse(card.update(song: 1, playing: true, at: 8.9).allowAutomaticFocus)
        XCTAssertFalse(card.update(song: 1, playing: true, at: 11.9).motion)
        XCTAssertTrue(card.update(song: 1, playing: true, at: 12).resumed)
        XCTAssertFalse(card.update(song: 1, playing: true, at: 12.2).resumed)
    }

    func testNewTrackCanStartAfterThreeSecondsWithoutWaitingSix() {
        var card = MusicPresentation()
        card.phone(active: true, at: 0)
        card.phone(active: false, at: 1)
        XCTAssertFalse(card.update(song: 3, playing: true, at: 3).motion)
        XCTAssertTrue(card.update(song: 4, playing: true, at: 4.01).resumed)
    }

    func testPausedPriorityEndsOnlyOnceSoAReopenedCardRemainsAvailable() {
        var card = MusicPresentation()
        _ = card.update(song: 1, playing: false, at: 1)
        XCTAssertFalse(card.update(song: 1, playing: false, at: 120.9).relinquishFocus)
        XCTAssertTrue(card.update(song: 1, playing: false, at: 121).relinquishFocus)
        XCTAssertFalse(card.update(song: 1, playing: false, at: 122).relinquishFocus)
        XCTAssertTrue(card.update(song: 1, playing: true, at: 123).resumed)
    }

    func testPlayerClockUsesReportedSpeedAndResetsOnSeekAndNewItem() {
        var clock = MusicPlayhead()
        for speed in [1.0, 1.5, 2.0] {
            clock.observe(position: 4, rate: speed, playing: true, at: 0)
            XCTAssertEqual(clock.displayed(at: 0.5, duration: 30), 4 + speed * 0.5)
            clock.observe(position: 25, rate: speed, playing: false, at: 1)
            XCTAssertEqual(clock.displayed(at: 2, duration: 30), 25)
            clock.observe(position: 0, rate: speed, playing: true, at: 3)
            XCTAssertEqual(clock.displayed(at: 3, duration: 60), 0)
        }
        clock.observe(position: .nan, rate: 2, playing: true, at: 5)
        XCTAssertNil(clock.displayed(at: 5.2, duration: 20))
    }
}

extension MusicPresentationTests {
    func testNoSelectionHidesAllMetadataEvenWhenThePlayerStillReportsAnOldValue() {
        let labels = MusicCardLabels(selected: false, playing: false, title: "Old song", artist: "Artist",
                                     queueIndex: 1, queueCount: 2)
        XCTAssertFalse(labels.hasSelection)
        XCTAssertNil(labels.title)
        XCTAssertNil(labels.artist)
        XCTAssertNil(labels.queueIndex)
    }

    func testMissingTitleSaysPlayingInEachLanguageAndEmptyArtistsAndUnknownIndexesStayHidden() {
        for (language, title) in [(CabinLanguage.english, "Playing"), (.japanese, "再生中"),
                                  (.simplified, "正在播放"), (.traditional, "播放中")] {
            let labels = MusicCardLabels(selected: true, playing: true, title: " ", artist: "  ",
                                         queueIndex: nil, queueCount: 0, language: language)
            XCTAssertTrue(labels.hasSelection)
            XCTAssertEqual(labels.title, title)
            XCTAssertNil(labels.artist)
            XCTAssertNil(labels.queueIndex)
        }
        let known = MusicCardLabels(selected: true, playing: true, title: "Original", artist: nil,
                                    queueIndex: 5, queueCount: 4)
        XCTAssertEqual(known.title, "Original")
        XCTAssertNil(known.artist)
        XCTAssertNil(known.queueIndex)
    }
}
