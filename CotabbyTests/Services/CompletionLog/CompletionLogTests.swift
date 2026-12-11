import Combine
import ImageIO
import XCTest
@testable import Cotabby

/// The completion log keeps the last 100 requests (repeats counted, not stored twice), keeps older
/// ones that know what the user typed next (thinned with age), keeps saved ones forever, and fills
/// in what the user typed after each recorded point.
@MainActor
final class CompletionLogTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func test_identicalRequestsAreCountedNotStoredTwice() async {
        let store = CompletionLogStore(directory: directory)
        store.add(record(prompt: "Hello", key: "a"), screenshot: nil)
        store.add(record(prompt: "Hello", key: "a"), screenshot: nil)
        store.add(record(prompt: "Other", key: "b"), screenshot: nil)
        XCTAssertEqual(store.records.count, 2)
        XCTAssertEqual(store.records.first { $0.dedupeKey == "a" }?.seenCount, 2)
    }

    func test_recentRecordsArePrunedButSavedOnesStay() async throws {
        let store = CompletionLogStore(directory: directory)
        let savedID = store.add(record(prompt: "keep me", key: "saved"), screenshot: nil)
        store.update(savedID) { $0.saved = true }
        for index in 0..<(CompletionLogStore.recentLimit + 5) {
            store.add(record(prompt: "p\(index)", key: "k\(index)"), screenshot: nil)
        }
        XCTAssertEqual(store.records.filter { !$0.saved }.count, CompletionLogStore.recentLimit)
        XCTAssertNotNil(store.record(withID: savedID))

        await store.flush()
        let reloaded = CompletionLogStore(directory: directory)
        XCTAssertEqual(reloaded.records.count, CompletionLogStore.recentLimit + 1)
        XCTAssertTrue(try XCTUnwrap(reloaded.record(withID: savedID)).saved)
    }

    /// A record leaving the recent window stays (in `kept/`, with its screen capture) only when it
    /// knows what the user typed next, since only those can serve as evaluation examples.
    func test_recordsLeavingTheRecentWindowAreKeptOnlyWithWhatTheUserTypedNext() async throws {
        let store = CompletionLogStore(directory: directory)
        let withReference = store.add(record(prompt: "See you at the", key: "ref"), screenshot: try tinyImage())
        store.update(withReference) { $0.outcome.typedNext = " office tomorrow." }
        let withoutReference = store.add(record(prompt: "Thanks for", key: "none"), screenshot: nil)
        for index in 0..<CompletionLogStore.recentLimit {
            store.add(record(prompt: "p\(index)", key: "k\(index)"), screenshot: nil)
        }

        let kept = try XCTUnwrap(store.record(withID: withReference))
        XCTAssertEqual(kept.folder, .kept)
        XCTAssertNil(store.record(withID: withoutReference))
        XCTAssertEqual(store.records.filter { $0.folder == .recent }.count, CompletionLogStore.recentLimit)

        await store.flush()
        let reloaded = CompletionLogStore(directory: directory)
        let reloadedKept = try XCTUnwrap(reloaded.record(withID: withReference), "a kept record survives a reload")
        let image = try XCTUnwrap(reloaded.imageURL(for: reloadedKept))
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path), "a kept record keeps its screen capture")
        XCTAssertEqual(image.pathExtension, "heic")
    }

    /// Among records equally far apart, an old one goes before a recent one: the gap it leaves is
    /// small next to its age. Ages in hours, newest first; the newest and oldest always stay.
    func test_thinningDropsTheRecordMostCrowdedForItsAge() {
        let now = Date()
        let dates = [1.0, 2, 3, 50, 100, 101, 102].map { now.addingTimeInterval(-$0 * 3600) }
        XCTAssertEqual(CompletionLogStore.thinningIndex(dates, now: now), 5)
        XCTAssertNil(CompletionLogStore.thinningIndex(Array(dates.prefix(2)), now: now))
    }

    /// Thinning an hourly record of two months down to 200 keeps the last day dense and still
    /// reaches back to the oldest weeks, instead of keeping only the newest 200 hours.
    func test_thinningSpreadsKeptRecordsOverTime() {
        let now = Date()
        var dates = (1...(60 * 24)).map { now.addingTimeInterval(-Double($0) * 3600) }
        while dates.count > 200, let index = CompletionLogStore.thinningIndex(dates, now: now) {
            dates.remove(at: index)
        }
        let ageInDays = dates.map { now.timeIntervalSince($0) / 86400 }
        XCTAssertGreaterThan(ageInDays.filter { $0 <= 1 }.count, 20)
        XCTAssertGreaterThan(ageInDays.filter { $0 > 30 }.count, 10)
    }

    /// Captures are stored as HEIC no wider than 3200 pixels, small enough to keep a thousand.
    func test_capturesAreStoredAsHEICAtMost3200PixelsWide() throws {
        let stored = try XCTUnwrap(CompletionLogStore.imageData(try tinyImage(width: 4000, height: 20)))
        XCTAssertEqual(stored.fileExtension, "heic")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(stored.data as CFData, nil))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width, 3200)
    }

    /// Screen text is held steady while the user types, so the log stores the capture that text was
    /// made from, not the newest one; a request may carry a shortened prefix of the text.
    func test_captureMemoryFindsTheCaptureARequestsScreenTextCameFrom() throws {
        let memory = ScreenCaptureMemory()
        let image = try tinyImage()
        let geometry = CompletionRecord.ScreenGeometry(focusBounds: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1))
        memory.remember(.init(fieldKey: "field", screenText: "older thread text", image: image, geometry: geometry))
        memory.remember(.init(fieldKey: "field", screenText: "newer thread text", image: image, geometry: .init()))
        XCTAssertEqual(memory.capture(for: "field", screenText: "older thread")?.geometry, geometry)
        XCTAssertEqual(memory.capture(for: "field", screenText: "something else")?.screenText, "newer thread text")
        XCTAssertNil(memory.capture(for: "other field", screenText: "older thread"))
    }

    func test_continuationWaitsForEnoughTextAndRejectsEditedText() {
        XCTAssertEqual(CompletionContinuation.after("Thanks for", in: "Thanks for the"), .waiting(" the"))
        XCTAssertEqual(CompletionContinuation.after("Thanks for", in: "Thanks for the update."), .complete(" the update."))
        XCTAssertEqual(CompletionContinuation.after("Thanks for", in: "Thanks fo"), .diverged)
        // Not before the user has written past the suggestion: " day." taken with Tab may still be
        // deleted, and one more word after a longer suggestion is still part of moving on.
        XCTAssertEqual(CompletionContinuation.after("by end of", in: "by end of day.", suggestionLength: 5), .waiting(" day."))
        XCTAssertEqual(CompletionContinuation.after("by end of", in: "by end of day. Thanks", suggestionLength: 5),
                       .waiting(" day. Thanks"))
        XCTAssertEqual(CompletionContinuation.after("by end of", in: "by end of day. Thanks a lot", suggestionLength: 5),
                       .complete(" day. Thanks a lot"))
    }

    func testPinyinCardRecordsItsKeysReadingAndConfirmedOutcomeByIdentity() throws {
        let store = CompletionLogStore(directory: directory)
        let recorder = CompletionLogRecorder(store: store, focusPublisher: Empty().eraseToAnyPublisher(), defaults: Self.recordingDefaults())
        let raw = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "正文")
        let context = FocusedInputContext(snapshot: raw, generation: 1)
        let request = SuggestionRequestFactory.buildRequest(context: context, settings: CotabbyTestFixtures.settingsSnapshot(),
                                                            configuration: .standard).request
        let result = SuggestionResult(generation: 1, rawText: "检查一下。", text: "检查一下。", latency: 0.1)
        let details = CompletionRecord.Pinyin(keys: "jmiayixw", scheme: .sogouShuangpin, reading: .chinese, matched: "检查一下", nextTab: "检查一下。")
        let first = try XCTUnwrap(recorder.recordPinyin(request, result: result, search: details, hiddenReason: nil))
        let second = try XCTUnwrap(recorder.recordPinyin(request, result: result, search: details, hiddenReason: nil))
        recorder.endPinyinRecord(first, context: context, accepted: nil, reason: "Composition ended")
        recorder.endPinyinRecord(second, context: context, accepted: "检查一下。", reason: "Inserted")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(store.record(withID: first)?.outcome.hiddenBy, "Composition ended")
        XCTAssertEqual(store.record(withID: second)?.outcome.acceptedText, "检查一下。")
        XCTAssertEqual(store.record(withID: second)?.output.shown, result.text)
        XCTAssertEqual(store.record(withID: second)?.pinyin, details)
        XCTAssertEqual(store.record(withID: second)?.prompt, request.prompt)
    }

    func test_recorderStoresTheRequestAndWhatTheUserTypedNext() async throws {
        let store = CompletionLogStore(directory: directory)
        let defaults = Self.recordingDefaults()
        let focus = PassthroughSubject<FocusSnapshot, Never>()
        let recorder = CompletionLogRecorder(
            store: store, focusPublisher: focus.eraseToAnyPublisher(), defaults: defaults, modelName: { "m.gguf" }
        )
        let typed = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "See you at the")
        let request = SuggestionRequestFactory.buildRequest(
            context: FocusedInputContext(snapshot: typed, generation: 1),
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard
        ).request
        var result = SuggestionResult(generation: 1, rawText: " office", text: " office", latency: 0.05)
        result.trace = GenerationTrace(tokens: [.init(text: " office", probability: 0.4)], stopReason: "low_certainty")

        let session = ActiveSuggestionSession(
            baseContext: FocusedInputContext(snapshot: typed, generation: 1), fullText: " office", latency: 0.05
        )
        recorder.record(request, result: result, shown: session, hiddenReason: nil)
        recorder.noteAccepted(" office", from: session)
        focus.send(CotabbyTestFixtures.focusSnapshot(for: CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "See you at the office tomorrow.")))

        let saved = try XCTUnwrap(store.records.first)
        XCTAssertEqual(saved.prompt, request.prompt)
        XCTAssertEqual(saved.output.shown, " office")
        XCTAssertEqual(saved.output.trace?.stopReason, "low_certainty")
        XCTAssertEqual(saved.settings.model, "m.gguf")
        XCTAssertEqual(saved.outcome.acceptedText, " office")
        XCTAssertEqual(saved.outcome.takenCharacters, 7)
        XCTAssertEqual(saved.outcome.typedNext, " office tomorrow.")

        recorder.noteHidden("Overlay hidden because typing invalidated the current suggestion.")
        XCTAssertNil(try XCTUnwrap(store.records.first).outcome.hiddenBy, "an accepted suggestion did not go away unused")

        recorder.flagLatest()
        XCTAssertTrue(try XCTUnwrap(store.records.first).saved)
    }

    /// Typing fast records a completion at nearly every keystroke. Each one learns what was typed
    /// after it, not only the newest: an earlier one used to stay "not yet known" for good.
    func test_everyRecordWhileTypingLearnsWhatWasTypedAfterIt() throws {
        let store = CompletionLogStore(directory: directory)
        let focus = PassthroughSubject<FocusSnapshot, Never>()
        let recorder = CompletionLogRecorder(
            store: store, focusPublisher: focus.eraseToAnyPublisher(), defaults: Self.recordingDefaults()
        )
        func record(after text: String, suggestion: String) {
            let context = FocusedInputContext(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: text), generation: 1)
            let request = SuggestionRequestFactory.buildRequest(
                context: context, settings: CotabbyTestFixtures.settingsSnapshot(), configuration: .standard
            ).request
            recorder.record(request, result: SuggestionResult(generation: 1, rawText: suggestion, text: suggestion, latency: 0.05),
                            shown: ActiveSuggestionSession(baseContext: context, fullText: suggestion, latency: 0.05), hiddenReason: nil)
        }
        func type(_ text: String) {
            focus.send(CotabbyTestFixtures.focusSnapshot(for: CotabbyTestFixtures.focusedInputSnapshot(precedingText: text)))
        }

        record(after: "typing fast in this co", suggestion: "nversation")
        type("typing fast in this com")
        record(after: "typing fast in this com", suggestion: "mand")
        type("typing fast in this composer. I'll check it later.")

        let typedNext = Dictionary(uniqueKeysWithValues: store.records.map { ($0.output.shown, $0.outcome.typedNext) })
        XCTAssertEqual(typedNext["nversation"], "mposer. I'll check it later.")
        XCTAssertEqual(typedNext["mand"], "poser. I'll check it later.")
    }

    /// Suggestions are taken a word at a time, so each Tab unit is judged on its own: taken with
    /// Tab or typed the same is accepted (leading spaces aside), the first unit the user went on
    /// differently from and everything after it is rejected, and what lies past what they have
    /// typed so far is not known yet. A word that runs on ("I" before "I'm") is rejected; typing
    /// that stops right at a word's end leaves it open. Nothing shown has no parts.
    func test_partsJudgeEachUnitOfTheSuggestionAgainstWhatCameNext() {
        typealias Outcome = CompletionRecord.PartOutcome
        func parts(shown: String?, displayed: String? = nil, taken: Int? = nil, accepted: String = "", typed: String?) -> [String] {
            var item = record(prompt: "See you at the", key: "k")
            item.output.shown = shown
            item.outcome.displayedText = displayed
            item.outcome.takenCharacters = taken
            item.outcome.acceptedText = accepted
            item.outcome.typedNext = typed
            return item.parts.map { part in
                let mark = switch part.outcome {
                case .accepted: "+"
                case .removed: "x"
                case .rejected: "-"
                case .unknown: "?"
                }
                return mark + part.text
            }
        }
        XCTAssertEqual(parts(shown: " office tomorrow", typed: " office tomorrow."), ["+ office ", "+tomorrow"])
        XCTAssertEqual(parts(shown: " office", typed: "office tomorrow."), ["+ office"])
        XCTAssertEqual(parts(shown: " office at noon", typed: " office tomorrow."), ["+ office ", "-at ", "-noon"])
        XCTAssertEqual(parts(shown: " office at noon", accepted: " office ", typed: nil), ["+ office ", "?at ", "?noon"])
        XCTAssertEqual(parts(shown: " office at noon", typed: " office at"), ["+ office ", "?at ", "?noon"])
        XCTAssertEqual(parts(shown: " I will", typed: " I'm on my way."), ["- I ", "-will"])
        XCTAssertEqual(parts(shown: " office", typed: " offices nearby."), ["- office"])
        XCTAssertEqual(parts(shown: " report, and then", typed: " report. Then we"), ["- report, ", "-and ", "-then"])
        XCTAssertEqual(parts(shown: nil, typed: " office tomorrow."), [])
        // What the user took counts from the suggestion's caret, typing and Tab alike ("d" typed,
        // " of" typed, " day" accepted); an older record knows only the Tab text, which may not
        // start there, and a word it merely begins with ("d" of "day") is not taken.
        XCTAssertEqual(parts(shown: " of day.", displayed: "d of day. I'll", taken: 10, accepted: "day. ", typed: nil),
                       ["+d ", "+of ", "+day. ", "?I'll"])
        XCTAssertEqual(parts(shown: " of day.", displayed: "d of day. I'll", accepted: "day. ", typed: nil),
                       ["?d ", "?of ", "?day. ", "?I'll"])
        // Words revealed after the first ghost (lookahead, refills) are judged too.
        XCTAssertEqual(parts(shown: " office", displayed: " office tomorrow at", typed: " office tomorrow, I think"),
                       ["+ office ", "-tomorrow ", "-at"])
        // Judged after the fact by the text the user kept: a word taken and then deleted is
        // removed, not accepted, and so is every taken word after where the kept text parts.
        XCTAssertEqual(parts(shown: " set the defaults", taken: 17, typed: " set the it to work again."),
                       ["+ set ", "+the ", "xdefaults"])
        XCTAssertEqual(parts(shown: " set the defaults", taken: 5, typed: " sit there for now."), ["x set ", "-the ", "-defaults"])
    }

    /// A word taken with Tab and deleted right after does not count as kept: the record waits for
    /// the text the user keeps until they have written past the suggestion, judges each piece by
    /// it, and reports what the Tab presses saved.
    func test_aTabbedWordDeletedRightAfterIsNotKept() throws {
        let store = CompletionLogStore(directory: directory)
        let focus = PassthroughSubject<FocusSnapshot, Never>()
        let recorder = CompletionLogRecorder(
            store: store, focusPublisher: focus.eraseToAnyPublisher(), defaults: Self.recordingDefaults()
        )
        var judged: [TabKeystrokeSavings] = []
        recorder.onTabsJudged = { savings, _, _ in judged.append(savings) }
        let snapshot = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "I've already manually")
        let context = FocusedInputContext(snapshot: snapshot, generation: 1)
        let request = SuggestionRequestFactory.buildRequest(
            context: context, settings: CotabbyTestFixtures.settingsSnapshot(), configuration: .standard
        ).request
        let suggestion = " set the defaults"
        let session = ActiveSuggestionSession(baseContext: context, fullText: suggestion, latency: 0.05)
        recorder.record(request, result: SuggestionResult(generation: 1, rawText: suggestion, text: suggestion, latency: 0.05),
                        shown: session, hiddenReason: nil)
        func type(_ text: String) {
            focus.send(CotabbyTestFixtures.focusSnapshot(for: CotabbyTestFixtures.focusedInputSnapshot(precedingText: text)))
        }

        recorder.noteAccepted(" set", from: session)
        recorder.noteAccepted(" the", from: session.withConsumedCharacters(4))
        recorder.noteAccepted(" defaults", from: session.withConsumedCharacters(8))
        type("I've already manually set the defaults")
        type("I've already manually set the")
        XCTAssertNil(try XCTUnwrap(store.records.first).outcome.typedNext, "nothing past the suggestion yet")
        type("I've already manually set the it to work again.")

        let saved = try XCTUnwrap(store.records.first)
        XCTAssertEqual(saved.outcome.typedNext, " set the it to work again.")
        XCTAssertEqual(saved.outcome.tabbedSpans?.count, 3)
        XCTAssertEqual(saved.parts.map(\.outcome), [.accepted, .accepted, .removed])
        // " set the " kept: 9 characters for 3 presses, the last one's word deleted.
        let expected = TabKeystrokeSavings(tabPresses: 3, keptTabPresses: 2, keptCharacters: 9)
        XCTAssertEqual(judged, [expected])
        XCTAssertEqual(saved.tabSavings, expected)
    }

    /// Tab presses are judged with debug recording off too (nothing is stored), and a suggestion
    /// the user finished and then sent is judged by the last text seen before the field cleared.
    func test_tabsAreJudgedWithoutRecordingAndWhenTheMessageIsSent() {
        let store = CompletionLogStore(directory: directory)
        let focus = PassthroughSubject<FocusSnapshot, Never>()
        let recorder = CompletionLogRecorder(
            store: store, focusPublisher: focus.eraseToAnyPublisher(), defaults: IsolatedUserDefaults.make()
        )
        var judged: [TabKeystrokeSavings] = []
        recorder.onTabsJudged = { savings, _, _ in judged.append(savings) }
        let context = FocusedInputContext(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Thanks,"), generation: 1)
        let request = SuggestionRequestFactory.buildRequest(
            context: context, settings: CotabbyTestFixtures.settingsSnapshot(), configuration: .standard
        ).request
        let session = ActiveSuggestionSession(baseContext: context, fullText: " see you", latency: 0.05)
        recorder.record(request, result: SuggestionResult(generation: 1, rawText: " see you", text: " see you", latency: 0.05),
                        shown: session, hiddenReason: nil)
        recorder.noteAccepted(" see", from: session)
        recorder.noteAccepted(" you", from: session.withConsumedCharacters(4))
        for text in ["Thanks, see you", ""] {
            focus.send(CotabbyTestFixtures.focusSnapshot(for: CotabbyTestFixtures.focusedInputSnapshot(precedingText: text)))
        }

        XCTAssertTrue(store.records.isEmpty)
        XCTAssertEqual(judged, [TabKeystrokeSavings(tabPresses: 2, keptTabPresses: 2, keptCharacters: 8)])
        XCTAssertEqual(judged.first?.keystrokesSaved, 8)
    }

    /// A suggestion can appear only after the user typed a few more letters: the model's answer is
    /// rebased past them and its session starts at the later caret. Its Tab presses still go to the
    /// record of its request, placed after those letters, and are judged.
    func test_tabsOnASuggestionShownPastItsRequestsCaretAreJudged() throws {
        let store = CompletionLogStore(directory: directory)
        let focus = PassthroughSubject<FocusSnapshot, Never>()
        let recorder = CompletionLogRecorder(
            store: store, focusPublisher: focus.eraseToAnyPublisher(), defaults: Self.recordingDefaults()
        )
        var judged: [TabKeystrokeSavings] = []
        recorder.onTabsJudged = { savings, _, _ in judged.append(savings) }
        let requested = FocusedInputContext(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "See you at the off"), generation: 1)
        let request = SuggestionRequestFactory.buildRequest(
            context: requested, settings: CotabbyTestFixtures.settingsSnapshot(), configuration: .standard
        ).request
        let shownAt = FocusedInputContext(snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "See you at the offi"), generation: 2)
        let session = ActiveSuggestionSession(baseContext: shownAt, fullText: "ce tomorrow", latency: 0.05)
        recorder.record(request, result: SuggestionResult(generation: 1, rawText: "ice tomorrow", text: "ice tomorrow", latency: 0.05),
                        shown: session, hiddenReason: nil)
        recorder.noteAccepted("ce", from: session)
        focus.send(CotabbyTestFixtures.focusSnapshot(for: CotabbyTestFixtures.focusedInputSnapshot(
            precedingText: "See you at the office later. Thanks a lot")))

        let saved = try XCTUnwrap(store.records.first)
        XCTAssertEqual(saved.output.shown, "ce tomorrow")
        XCTAssertEqual(saved.outcome.displayedText, "ice tomorrow")
        XCTAssertEqual(saved.outcome.tabbedSpans, [CompletionRecord.Span(start: 1, end: 3)])
        XCTAssertEqual(saved.outcome.takenCharacters, 3)
        XCTAssertEqual(judged, [TabKeystrokeSavings(tabPresses: 1, keptTabPresses: 1, keptCharacters: 2)])
    }

    /// The record keeps how far its suggestion reached on screen (only growth, and only for the
    /// suggestion it was made for) and each refill with what it added and how long it took.
    func test_recorderKeepsWhatWasDisplayedAndEachRefill() throws {
        let store = CompletionLogStore(directory: directory)
        let recorder = CompletionLogRecorder(
            store: store, focusPublisher: Empty().eraseToAnyPublisher(), defaults: Self.recordingDefaults()
        )
        let context = FocusedInputContext(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "See you at the"), generation: 1
        )
        let request = SuggestionRequestFactory.buildRequest(
            context: context, settings: CotabbyTestFixtures.settingsSnapshot(), configuration: .standard
        ).request
        let session = ActiveSuggestionSession(baseContext: context, fullText: " office tomorrow at noon", latency: 0.05)
        recorder.record(request, result: SuggestionResult(generation: 1, rawText: " office", text: " office", latency: 0.05),
                        shown: ActiveSuggestionSession(baseContext: context, fullText: " office", latency: 0.05), hiddenReason: nil)

        recorder.noteDisplayed(session)
        recorder.noteDisplayed(session.withConsumedCharacters(7))
        let other = FocusedInputContext(
            snapshot: CotabbyTestFixtures.focusedInputSnapshot(precedingText: "Something else entirely"), generation: 2
        )
        recorder.noteDisplayed(ActiveSuggestionSession(baseContext: other, fullText: " more words than before here", latency: 0.05))
        recorder.noteRefill(added: " today", latency: 0.042, resumedInPlace: true)
        recorder.noteRefill(added: nil, latency: nil, resumedInPlace: false)

        let saved = try XCTUnwrap(store.records.first)
        XCTAssertEqual(saved.outcome.displayedText, " office tomorrow at noon")
        XCTAssertEqual(saved.outcome.takenCharacters, 7, "typing through \" office\" took it")
        XCTAssertEqual(saved.outcome.refillParts, [
            .init(text: " today", milliseconds: 42, resumedInPlace: true),
            .init(text: nil, milliseconds: nil, resumedInPlace: false)
        ])
    }

    func test_aShownSuggestionThatGoesAwayRecordsWhyAndHowLong() throws {
        let store = CompletionLogStore(directory: directory)
        var now = Date()
        let recorder = CompletionLogRecorder(
            store: store, focusPublisher: Empty().eraseToAnyPublisher(), defaults: Self.recordingDefaults(),
            clock: { now }
        )
        let typed = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "See you at the")
        let request = SuggestionRequestFactory.buildRequest(
            context: FocusedInputContext(snapshot: typed, generation: 1),
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard
        ).request
        recorder.record(request, result: SuggestionResult(generation: 1, rawText: " office", text: " office", latency: 0.05),
                        shown: ActiveSuggestionSession(baseContext: FocusedInputContext(snapshot: typed, generation: 1),
                                                       fullText: " office", latency: 0.05), hiddenReason: nil)
        now = now.addingTimeInterval(0.25)
        recorder.noteHidden("Overlay hidden because screen context was invalidated.")
        recorder.noteHidden("a later hide is not the reason")

        let outcome = try XCTUnwrap(store.records.first).outcome
        XCTAssertEqual(outcome.hiddenBy, "Overlay hidden because screen context was invalidated.")
        XCTAssertEqual(outcome.visibleMilliseconds, 250)
    }

    /// Defaults with debug recording on, which a fresh install has off.
    private static func recordingDefaults() -> UserDefaults {
        let defaults = IsolatedUserDefaults.make()
        defaults.set(true, forKey: CotabbyDebugOptions.recordingDefaultsKey)
        return defaults
    }

    func test_nothingIsRecordedWhenRecordingIsOff() {
        let store = CompletionLogStore(directory: directory)
        let defaults = IsolatedUserDefaults.make()
        defaults.set(false, forKey: CotabbyDebugOptions.recordingDefaultsKey)
        let recorder = CompletionLogRecorder(store: store, focusPublisher: Empty().eraseToAnyPublisher(), defaults: defaults)
        let typed = CotabbyTestFixtures.focusedInputSnapshot(precedingText: "See you at the")
        let request = SuggestionRequestFactory.buildRequest(
            context: FocusedInputContext(snapshot: typed, generation: 1),
            settings: CotabbyTestFixtures.settingsSnapshot(),
            configuration: .standard
        ).request
        recorder.record(request, result: SuggestionResult(generation: 1, rawText: "", text: "", latency: 0),
                        shown: nil, hiddenReason: nil)
        XCTAssertTrue(store.records.isEmpty)
    }

    private func tinyImage(width: Int = 16, height: Int = 16) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }

    private func record(prompt: String, key: String) -> CompletionRecord {
        CompletionRecord(
            id: UUID().uuidString, dedupeKey: key, createdAt: Date(), lastSeenAt: Date(),
            applicationName: "Mail", bundleIdentifier: "com.apple.mail", windowTitle: nil, prompt: prompt,
            inputs: .init(typedText: prompt, textAfterCaret: ""),
            settings: .init(model: nil, temperature: 0.1, topK: 20, topP: 0.7, minP: 0.08, repetitionPenalty: 1, maxTokens: 10),
            output: .init(raw: "", shown: nil, hiddenReason: nil, latencyMilliseconds: 10, trace: nil)
        )
    }
}
