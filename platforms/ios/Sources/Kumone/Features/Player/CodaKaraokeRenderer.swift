// SPDX-License-Identifier: AGPL-3.0-only
// Adapted from Coda, Sources/Coda/Features/Player.
// Original Coda and MeloX attribution retained below.
// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Features/Player/Lyrics/Shared/LyricGlowTextRenderer.swift
// Adapted for integration with Coda. See ThirdPartyNotices/MeloX.md.
import Foundation

struct LyricTimingTextAttribute: Hashable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
    let syllableStartTime: TimeInterval
    let syllableEndTime: TimeInterval
    let characterIndex: Int
    let characterCount: Int
    let wordStartTime: TimeInterval
    let wordEndTime: TimeInterval
    let wordCharacterIndex: Int
    let wordCharacterCount: Int
    let usesWordTimingForLongTone: Bool
    let isWhitespace: Bool
}

enum LyricsLongSyllableDetectionMode { case word, character }


// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Features/Player/Lyrics/Shared/TimedLyricTextBuilder.swift
// Adapted for integration with Coda. See ThirdPartyNotices/MeloX.md.
import Foundation

@MainActor
enum TimedLyricTextBuilder {
    private static var cache: [[LyricSyllable]: [LyricTimingTextAttribute]] = [:]
    static func attributes(from syllables: [LyricSyllable]) -> [LyricTimingTextAttribute] {
        if let cached = cache[syllables] { return cached }
        let characters = timedCharacters(from: syllables)
        let words = wordTimings(for: characters, source: characters.map(\.text).joined())
        let result = characters.enumerated().map { index, character in
            let word = words[index]
            return LyricTimingTextAttribute(
                startTime: character.startTime, endTime: character.endTime,
                syllableStartTime: character.syllableStartTime, syllableEndTime: character.syllableEndTime,
                characterIndex: character.characterIndex, characterCount: character.characterCount,
                wordStartTime: word.startTime, wordEndTime: word.endTime,
                wordCharacterIndex: word.characterIndex, wordCharacterCount: word.characterCount,
                usesWordTimingForLongTone: word.usesWordTimingForLongTone, isWhitespace: character.isWhitespace)
        }
        if cache.count >= 256, let first = cache.keys.first { cache.removeValue(forKey: first) }
        cache[syllables] = result
        return result
    }
    private static func wordTimings(
        for characters: [TimedCharacter],
        source: String
    ) -> [WordTiming] {
        var result = characters.map { character in
            WordTiming(
                startTime: character.startTime,
                endTime: character.endTime,
                characterIndex: 0,
                characterCount: 1,
                usesWordTimingForLongTone: false
            )
        }

        for range in LyricWordSegmenter.blockRanges(in: source) {
            guard range.lowerBound >= characters.startIndex,
                  range.upperBound <= characters.endIndex,
                  range.lowerBound < range.upperBound else {
                continue
            }

            let timedIndices = range.filter {
                !characters[$0].isWhitespace
            }
            guard let startTime = timedIndices
                .map({ characters[$0].startTime })
                .min(),
                let endTime = timedIndices
                    .map({ characters[$0].endTime })
                    .max() else {
                continue
            }
            let characterPositions = Dictionary(
                uniqueKeysWithValues: timedIndices.enumerated().map {
                    ($0.element, $0.offset)
                }
            )
            let usesWordTimingForLongTone =
                timedIndices.count > 1
                    && timedIndices.allSatisfy {
                        characters[$0].isLatinLetter
                    }
            for index in range {
                result[index] = WordTiming(
                    startTime: startTime,
                    endTime: endTime,
                    characterIndex:
                        characterPositions[index]
                            ?? max(timedIndices.count - 1, 0),
                    characterCount: max(timedIndices.count, 1),
                    usesWordTimingForLongTone:
                        usesWordTimingForLongTone
                )
            }
        }
        return result
    }

    private static func timedCharacters(
        from syllables: [LyricSyllable]
    ) -> [TimedCharacter] {
        syllables.flatMap { syllable -> [TimedCharacter] in
            let characters = Array(syllable.text)
            guard !characters.isEmpty else { return [] }

            let duration = max(
                syllable.endTime - syllable.startTime,
                0
            )
            let characterDuration = duration / Double(characters.count)

            return characters.enumerated().map { entry in
                let startTime = syllable.startTime
                    + Double(entry.offset) * characterDuration
                let endTime = entry.offset == characters.count - 1
                    ? max(syllable.endTime, startTime)
                    : startTime + characterDuration
                return TimedCharacter(
                    text: String(entry.element),
                    startTime: startTime,
                    endTime: endTime,
                    syllableStartTime: syllable.startTime,
                    syllableEndTime: syllable.endTime,
                    characterIndex: entry.offset,
                    characterCount: characters.count
                )
            }
        }
    }


    struct WordTiming {
        let startTime: TimeInterval
        let endTime: TimeInterval
        let characterIndex: Int
        let characterCount: Int
        let usesWordTimingForLongTone: Bool
    }

    struct TimedCharacter {
        let text: String
        let startTime: TimeInterval
        let endTime: TimeInterval
        let syllableStartTime: TimeInterval
        let syllableEndTime: TimeInterval
        let characterIndex: Int
        let characterCount: Int

        var isLineBreak: Bool {
            text == "\n" || text == "\r" || text == "\r\n"
        }

        var isWhitespace: Bool {
            text.allSatisfy(\.isWhitespace)
        }

        var isLatinLetter: Bool {
            !text.isEmpty
                && text.unicodeScalars.allSatisfy { scalar in
                    (65...90).contains(scalar.value)
                        || (97...122).contains(scalar.value)
                }
        }
    }
}


// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/Lyrics/LyricWordSegmenter.swift
// Adapted for integration with Coda. See ThirdPartyNotices/MeloX.md.
import NaturalLanguage

/// Produces contiguous character ranges for lyric lift animation blocks.
/// Tokenizing each whitespace-delimited phrase separately keeps code-switched
/// lyrics covered when the system tokenizer changes languages within a line.
enum LyricWordSegmenter {
    static func blockRanges(in text: String) -> [Range<Int>] {
        guard !text.isEmpty else { return [] }

        let textLength = text.count
        let phraseRanges = nonWhitespaceRanges(in: text)
        let segmentedRanges = phraseRanges.flatMap {
            tokenRanges(in: text, phraseRange: $0)
        }
        guard !segmentedRanges.isEmpty else {
            return [0..<textLength]
        }

        return rangesCoveringWhitespace(
            between: segmentedRanges,
            textLength: textLength
        )
    }

    private static func nonWhitespaceRanges(
        in text: String
    ) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var phraseStart: String.Index?

        for index in text.indices {
            if text[index].isWhitespace {
                if let start = phraseStart {
                    result.append(start..<index)
                    phraseStart = nil
                }
            } else if phraseStart == nil {
                phraseStart = index
            }
        }

        if let phraseStart {
            result.append(phraseStart..<text.endIndex)
        }
        return result
    }

    private static func tokenRanges(
        in text: String,
        phraseRange: Range<String.Index>
    ) -> [Range<Int>] {
        let phrase = String(text[phraseRange])
        let phraseOffset = text.distance(
            from: text.startIndex,
            to: phraseRange.lowerBound
        )
        let phraseLength = phrase.count
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = phrase

        var rawRanges: [Range<Int>] = []
        tokenizer.enumerateTokens(
            in: phrase.startIndex..<phrase.endIndex
        ) { tokenRange, _ in
            let lowerBound = phrase.distance(
                from: phrase.startIndex,
                to: tokenRange.lowerBound
            )
            let upperBound = phrase.distance(
                from: phrase.startIndex,
                to: tokenRange.upperBound
            )
            if lowerBound < upperBound {
                rawRanges.append(
                    (phraseOffset + lowerBound)..<(phraseOffset + upperBound)
                )
            }
            return true
        }

        let phraseCharacterRange =
            phraseOffset..<(phraseOffset + phraseLength)
        return rangesCoveringPunctuation(
            between: rawRanges,
            phraseRange: phraseCharacterRange
        )
    }

    private static func rangesCoveringPunctuation(
        between tokenRanges: [Range<Int>],
        phraseRange: Range<Int>
    ) -> [Range<Int>] {
        let sortedRanges = tokenRanges
            .filter {
                $0.lowerBound >= phraseRange.lowerBound
                    && $0.upperBound <= phraseRange.upperBound
            }
            .sorted { $0.lowerBound < $1.lowerBound }
        guard let firstRange = sortedRanges.first else {
            return [phraseRange]
        }

        // NLTokenizer omits punctuation. Leading punctuation joins the first
        // word; punctuation between or after words joins the preceding word.
        var result = [
            phraseRange.lowerBound..<firstRange.upperBound
        ]
        for range in sortedRanges.dropFirst() {
            guard let previous = result.last,
                  range.lowerBound >= previous.upperBound else {
                continue
            }
            result[result.count - 1] =
                previous.lowerBound..<range.lowerBound
            result.append(range)
        }

        if let last = result.last {
            result[result.count - 1] =
                last.lowerBound..<phraseRange.upperBound
        }
        return result
    }

    private static func rangesCoveringWhitespace(
        between tokenRanges: [Range<Int>],
        textLength: Int
    ) -> [Range<Int>] {
        var result: [Range<Int>] = []

        for range in tokenRanges.sorted(by: {
            $0.lowerBound < $1.lowerBound
        }) {
            guard range.lowerBound < range.upperBound else { continue }

            if let previous = result.last {
                guard range.lowerBound >= previous.upperBound else {
                    continue
                }
                result[result.count - 1] =
                    previous.lowerBound..<range.lowerBound
                result.append(range)
            } else {
                result.append(0..<range.upperBound)
            }
        }

        if let last = result.last {
            result[result.count - 1] =
                last.lowerBound..<textLength
        }
        return result
    }
}


// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Features/Player/Lyrics/Shared/LyricLongToneEmphasis.swift
// Adapted for integration with Coda. See ThirdPartyNotices/MeloX.md.
import CoreGraphics
import Foundation
import SwiftUI

/// Produces the Apple Music-style long-tone emphasis for one lyric glyph.
///
/// Glyphs share the timing of their source syllable or word, but receive
/// staggered animation starts. The final glyph enters just after the first
/// glyph passes its peak, creating a continuous swell instead of a simultaneous
/// word-scale pulse.
enum LyricLongToneEmphasis {
    struct State {
        let isLongTone: Bool
        let envelope: Double
        let expansionAmount: Double
        let glowAmount: Double
        private let characterIndex: Int
        private let characterCount: Int

        init(
            isLongTone: Bool,
            envelope: Double,
            expansionAmount: Double,
            glowAmount: Double,
            characterIndex: Int,
            characterCount: Int
        ) {
            self.isLongTone = isLongTone
            self.envelope = envelope
            self.expansionAmount = expansionAmount
            self.glowAmount = glowAmount
            self.characterIndex = characterIndex
            self.characterCount = characterCount
        }

        static let inactive = State(
            isLongTone: false,
            envelope: 0,
            expansionAmount: 0,
            glowAmount: 0,
            characterIndex: 0,
            characterCount: 1
        )

        func expansionOffset(
            layoutDirection: LayoutDirection,
            glyphBounds: CGRect
        ) -> CGSize {
            guard envelope > 0, expansionAmount > 0 else {
                return .zero
            }

            let count = max(characterCount, 1)
            var index = min(max(characterIndex, 0), count - 1)
            if layoutDirection == .rightToLeft {
                index = count - index - 1
            }

            let distanceFromCenter = Double(count - 1) * 0.5
                - Double(index)
            let em = max(glyphBounds.height, 1)
            let intensity = CGFloat(envelope * expansionAmount)
            return CGSize(
                width: -intensity
                    * Metrics.horizontalOffsetRatio
                    * em
                    * CGFloat(distanceFromCenter),
                height: -intensity
                    * Metrics.verticalOffsetRatio
                    * em
            )
        }
    }

    static func state(
        playbackTime: TimeInterval,
        timing: LyricTimingTextAttribute,
        detectionMode: LyricsLongSyllableDetectionMode,
        durationThreshold: TimeInterval
    ) -> State {
        let group = timingGroup(
            for: timing,
            detectionMode: detectionMode
        )
        let duration = max(group.endTime - group.startTime, 0)
        guard qualifiesAsLongTone(
            timing: timing,
            duration: duration,
            durationThreshold: durationThreshold
        ) else {
            return .inactive
        }

        let count = max(group.characterCount, 1)
        let index = min(max(group.characterIndex, 0), count - 1)
        let staggerDelay: TimeInterval
        if count > 1 {
            staggerDelay = duration * Metrics.staggerSpanRatio * Double(index) / Double(count - 1)
        } else {
            staggerDelay = 0
        }

        let animationDuration = max(
            duration,
            Metrics.minimumAnimationDuration
        )
        let progress = (
            playbackTime - group.startTime - staggerDelay
        ) / animationDuration

        return State(
            isLongTone: true,
            envelope: emphasisEnvelope(progress),
            expansionAmount: expansionAmount(
                duration: duration,
                threshold: durationThreshold
            ),
            glowAmount: glowAmount(
                duration: duration,
                threshold: durationThreshold
            ),
            characterIndex: index,
            characterCount: count
        )
    }

    static func isLongTone(
        timing: LyricTimingTextAttribute,
        detectionMode: LyricsLongSyllableDetectionMode,
        durationThreshold: TimeInterval
    ) -> Bool {
        let group = timingGroup(
            for: timing,
            detectionMode: detectionMode
        )
        return qualifiesAsLongTone(
            timing: timing,
            duration: max(group.endTime - group.startTime, 0),
            durationThreshold: durationThreshold
        )
    }

    private static func qualifiesAsLongTone(
        timing: LyricTimingTextAttribute,
        duration: TimeInterval,
        durationThreshold: TimeInterval
    ) -> Bool {
        !timing.isWhitespace
            && duration >= max(durationThreshold, 0)
    }

    private static func timingGroup(
        for timing: LyricTimingTextAttribute,
        detectionMode: LyricsLongSyllableDetectionMode
    ) -> TimingGroup {
        if timing.usesWordTimingForLongTone {
            return TimingGroup(
                startTime: timing.wordStartTime,
                endTime: timing.wordEndTime,
                characterIndex: timing.wordCharacterIndex,
                characterCount: timing.wordCharacterCount
            )
        }

        return switch detectionMode {
        case .word:
            TimingGroup(
                startTime: timing.wordStartTime,
                endTime: timing.wordEndTime,
                characterIndex: timing.wordCharacterIndex,
                characterCount: timing.wordCharacterCount
            )
        case .character:
            TimingGroup(
                startTime: timing.syllableStartTime,
                endTime: timing.syllableEndTime,
                characterIndex: timing.characterIndex,
                characterCount: timing.characterCount
            )
        }
    }

    private static func emphasisEnvelope(_ value: Double) -> Double {
        let progress = unitProgress(value)
        if progress <= Metrics.peakProgress {
            return smootherStep(progress / Metrics.peakProgress)
        }
        return 1 - smootherStep(
            (progress - Metrics.peakProgress)
                / (1 - Metrics.peakProgress)
        )
    }

    private static func expansionAmount(
        duration: TimeInterval,
        threshold: TimeInterval
    ) -> Double {
        emphasisAmount(
            duration: duration,
            threshold: threshold,
            fullStrengthDuration: Metrics.fullExpansionDuration,
            minimumAmount: Metrics.minimumExpansionAmount,
            maximumAmount: Metrics.maximumExpansionAmount
        )
    }

    private static func glowAmount(
        duration: TimeInterval,
        threshold: TimeInterval
    ) -> Double {
        emphasisAmount(
            duration: duration,
            threshold: threshold,
            fullStrengthDuration: Metrics.fullGlowDuration,
            minimumAmount: Metrics.minimumGlowAmount,
            maximumAmount: Metrics.maximumGlowAmount
        )
    }

    private static func emphasisAmount(
        duration: TimeInterval,
        threshold: TimeInterval,
        fullStrengthDuration: TimeInterval,
        minimumAmount: Double,
        maximumAmount: Double
    ) -> Double {
        let minimumDuration = max(threshold, 0)
        let fullStrengthDuration = max(
            fullStrengthDuration,
            minimumDuration + 0.001
        )
        let progress = smootherStep(
            (duration - minimumDuration)
                / (fullStrengthDuration - minimumDuration)
        )
        return minimumAmount + (maximumAmount - minimumAmount) * progress
    }

    private static func smootherStep(_ value: Double) -> Double {
        let progress = unitProgress(value)
        return progress * progress * progress
            * (progress * (progress * 6 - 15) + 10)
    }

    private static func unitProgress(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}

private extension LyricLongToneEmphasis {
    struct TimingGroup {
        let startTime: TimeInterval
        let endTime: TimeInterval
        let characterIndex: Int
        let characterCount: Int
    }

    enum Metrics {
        static let minimumAnimationDuration: TimeInterval = 1
        static let staggerSpanRatio = 0.55
        static let peakProgress = 0.5
        static let fullExpansionDuration: TimeInterval = 2.8
        static let minimumExpansionAmount = 0.7
        static let maximumExpansionAmount = 1.0
        static let horizontalOffsetRatio: CGFloat = 0.03
        static let verticalOffsetRatio: CGFloat = 0.025
        static let fullGlowDuration: TimeInterval = 2.8
        static let minimumGlowAmount = 0.32
        static let maximumGlowAmount = 0.7
    }
}


// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Features/Player/Lyrics/Shared/LyricHighlightRevealProgress.swift
// Adapted for integration with Coda. See ThirdPartyNotices/MeloX.md.
import Foundation

/// Maps playback time to the horizontal lyric highlight front.
///
/// Regular glyphs track their timing continuously. A long-held glyph reveals
/// most of itself quickly, keeps drifting near its trailing edge, then completes
/// shortly before the next glyph. This avoids leaving a slow syllable visibly
/// split or frozen for most of its duration.
enum LyricHighlightRevealProgress {
    static func progress(
        playbackTime: TimeInterval,
        timing: LyricTimingTextAttribute,
        detectionMode: LyricsLongSyllableDetectionMode,
        durationThreshold: TimeInterval,
        lineFinishProgressAnimationDuration: TimeInterval? = nil
    ) -> Double {
        let finishDuration = resolvedFinishDuration(
            lineFinishProgressAnimationDuration
        )
        let duration = timing.endTime - timing.startTime
        let rawProgress = playedProgress(
            playbackTime: playbackTime,
            timing: timing,
            duration: duration
        )
        let regularProgress = smootherStep(rawProgress)
        guard duration > Metrics.attackDuration + finishDuration else {
            return regularProgress
        }

        guard LyricLongToneEmphasis.isLongTone(
            timing: timing,
            detectionMode: detectionMode,
            durationThreshold: durationThreshold
        ) else {
            return regularProgress
        }

        let elapsed = max(playbackTime - timing.startTime, 0)
        let attackProgress = smootherStep(
            elapsed / Metrics.attackDuration
        )
        let releaseStartTime = timing.endTime - finishDuration
        let releaseProgress = smootherStep(
            (playbackTime - releaseStartTime) / finishDuration
        )
        return unitProgress(
            Metrics.attackContribution * attackProgress
                + Metrics.continuousContribution * rawProgress
                + Metrics.releaseContribution * releaseProgress
        )
    }

    private static func resolvedFinishDuration(
        _ duration: TimeInterval?
    ) -> TimeInterval {
        guard let duration, duration.isFinite, duration > 0 else {
            return Metrics.releaseDuration
        }
        return duration
    }

    private static func playedProgress(
        playbackTime: TimeInterval,
        timing: LyricTimingTextAttribute,
        duration: TimeInterval
    ) -> Double {
        guard playbackTime >= timing.startTime else { return 0 }
        guard playbackTime < timing.endTime else { return 1 }
        guard duration > 0 else { return 1 }
        return unitProgress(
            (playbackTime - timing.startTime) / duration
        )
    }

    private static func smootherStep(_ value: Double) -> Double {
        let progress = unitProgress(value)
        return progress * progress * progress
            * (progress * (progress * 6 - 15) + 10)
    }

    private static func unitProgress(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}

private extension LyricHighlightRevealProgress {
    enum Metrics {
        static let attackDuration: TimeInterval = 0.3
        static let releaseDuration: TimeInterval = 0.16
        static let attackContribution = 0.82
        static let continuousContribution = 0.08
        static let releaseContribution = 0.1
    }
}


struct LyricSyllable: Hashable, Sendable { let text: String; let startTime: TimeInterval; let endTime: TimeInterval }

import CoreText
import SwiftUI

/// One Core Text frame supplies both the dim ink and the timed overlay.
/// Syllable clips use that frame's UTF-16 caret positions, including wrapped runs.
@MainActor
struct KaraokeGlyphRenderer {
    private struct Syllable {
        let range: NSRange
        let start: TimeInterval
        let end: TimeInterval
    }
    private struct Fragment {
        let rect: CGRect
        let rightToLeft: Bool
        let syllable: Int
        let advance: CGFloat
    }
    private var attributed: NSAttributedString?
    private var syllables: [Syllable] = []
    private var fragments: [Fragment] = []
    private var advances: [CGFloat] = []
    private var cachedBounds: CGRect = .null
    private var image: CGImage?
    private var imageRect: CGRect = .zero

    mutating func update(line: LyricLine, words: [LyricWord], segments: [RubySegment],
                         style: RubyAttributedString.Style) {
        attributed = RubyAttributedString.make(segments, style: style)
        cachedBounds = .null
        image = nil
        syllables = []
        let joined = words.map(\.text).joined()
        let leading = String(joined.prefix(while: \.isWhitespace)).utf16.count
        let offset: Int
        if joined == line.text {
            offset = 0
        } else if joined.trimmingCharacters(in: .whitespacesAndNewlines) == line.text {
            offset = leading
        } else {
            return // Preserve readable text when a provider's timed text does not match.
        }
        guard attributed?.string == line.text else { return }
        var cursor = 0
        let visible = NSRange(location: offset, length: line.text.utf16.count)
        for word in words {
            let length = word.text.utf16.count
            let range = NSIntersectionRange(NSRange(location: cursor, length: length), visible)
            if range.length > 0, word.start.isFinite, word.end.isFinite {
                syllables.append(Syllable(range: NSRange(location: range.location - offset, length: range.length),
                                          start: word.start, end: max(word.start, word.end)))
            }
            cursor += length
        }
    }

    mutating func draw(in bounds: CGRect, context: CGContext, at time: TimeInterval) {
        guard let attributed, bounds.width > 0, bounds.height > 0 else { return }
        if cachedBounds != bounds {
            cachedBounds = bounds
            makeLayout(attributed, bounds: bounds)
        }
        guard let image else {
            RubyAttributedString.draw(attributed, in: bounds, context: context)
            return
        }
        context.saveGState()
        context.setAlpha(syllables.isEmpty ? 1 : 0.28)
        context.draw(image, in: imageRect)
        context.restoreGState()
        guard !syllables.isEmpty, time.isFinite else { return }
        let clips = CGMutablePath()
        for fragment in fragments {
            let syllable = syllables[fragment.syllable]
            let progress: Double
            if time < syllable.start { progress = 0 }
            else if time >= syllable.end { progress = 1 }
            else { progress = (time - syllable.start) / (syllable.end - syllable.start) }
            let remaining = advances[fragment.syllable] * CGFloat(progress) - fragment.advance
            let width = min(fragment.rect.width, max(0, remaining))
            guard width > 0 else { continue }
            var rect = fragment.rect
            if fragment.rightToLeft { rect.origin.x = rect.maxX - width }
            rect.size.width = width
            clips.addRect(rect)
        }
        context.saveGState()
        context.addPath(clips)
        context.clip()
        context.draw(image, in: imageRect)
        context.restoreGState()
    }

    private mutating func makeLayout(_ string: NSAttributedString, bounds: CGRect) {
        image = nil
        fragments = []
        advances = Array(repeating: 0, count: syllables.count)
        let scale: CGFloat = 2
        let height = max(bounds.height, ceil(RubyAttributedString.fittedSize(string, width: bounds.width).height))
        let width = bounds.width
        guard width.isFinite, height.isFinite, width < 8192, height < 16384,
              let bitmap = CGContext(data: nil, width: Int(ceil(width * scale)), height: Int(ceil(height * scale)),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.textMatrix = .identity
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(string), CFRangeMake(0, 0),
            CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil), nil)
        CTFrameDraw(frame, bitmap)
        image = bitmap.makeImage()
        // Use the bitmap's actual pixel size so fractional bounds never stretch the ink.
        imageRect = CGRect(x: bounds.minX, y: bounds.maxY - height,
                           width: CGFloat(bitmap.width) / scale, height: CGFloat(bitmap.height) / scale)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
        var characterRanges: [NSRange] = []
        var cursor = 0
        for character in string.string {
            let length = String(character).utf16.count
            characterRanges.append(NSRange(location: cursor, length: length))
            cursor += length
        }
        for (index, line) in lines.enumerated() {
            let origin = origins[index]
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            let bottom = index == lines.count - 1 ? 0 : origin.y - descent
            let top = index == 0 ? height : origins[index - 1].y - lineDescent(lines[index - 1])
            let lineRange = CTLineGetStringRange(line)
            let visible = NSRange(location: lineRange.location, length: lineRange.length)
            for (syllableIndex, syllable) in syllables.enumerated() {
                for character in characterRanges {
                    let range = NSIntersectionRange(NSIntersectionRange(character, syllable.range), visible)
                    guard range.length > 0 else { continue }
                    let first = CTLineGetOffsetForStringIndex(line, range.location, nil)
                    let last = CTLineGetOffsetForStringIndex(line, NSMaxRange(range), nil)
                    let advance = abs(last - first)
                    guard advance > 0 else { continue }
                    let rect = CGRect(x: bounds.minX + origin.x + min(first, last),
                                      y: bounds.maxY - height + bottom,
                                      width: advance, height: max(0, top - bottom))
                    fragments.append(Fragment(rect: rect, rightToLeft: last < first,
                                              syllable: syllableIndex, advance: advances[syllableIndex]))
                    advances[syllableIndex] += advance
                }
            }
        }
    }

    private func lineDescent(_ line: CTLine) -> CGFloat {
        var descent: CGFloat = 0
        CTLineGetTypographicBounds(line, nil, &descent, nil)
        return descent
    }
}

/// Timing is absolute: pause and seek never leave an independent animation running.
enum KaraokeGlyphVisualState {
    struct State {
        let reveal: Double
        let lift: Double
        let emphasis: Double
        let glow: Double
    }

    static func state(timing: LyricTimingTextAttribute, at time: TimeInterval) -> State {
        guard !timing.isWhitespace else { return State(reveal: time >= timing.startTime ? 1 : 0, lift: 0, emphasis: 0, glow: 0) }
        let reveal = LyricHighlightRevealProgress.progress(playbackTime: time, timing: timing,
            detectionMode: .character, durationThreshold: 0.95)
        let progress = min(1, max(0, (time - timing.startTime) / max(0.001, timing.endTime - timing.startTime + 0.32)))
        let lift = progress * progress * (3 - 2 * progress)
        let emphasis = LyricLongToneEmphasis.state(playbackTime: time, timing: timing,
            detectionMode: .character, durationThreshold: 0.95)
        let attack = min(1, max(0, (time - timing.startTime) / 0.12))
        let tail = min(1, max(0, 1 - (time - timing.endTime) / 0.55))
        return State(reveal: reveal, lift: lift,
                     emphasis: emphasis.envelope * emphasis.expansionAmount,
                     glow: max(emphasis.envelope * emphasis.glowAmount, attack * tail * 0.48))
    }
}


import CoreText
import QuartzCore
import SwiftUI

/// Draws cached Core Text glyphs at display cadence. Reveal, glow, lift and
/// long-note emphasis never change the SwiftUI row's geometry.
struct KaraokeLyricLine: PlatformViewRepresentable {
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    var color: Color = .white
    var alignment: NSTextAlignment = .left
    var rounded: Bool = false
    @ObservedObject var lyricsCursor = PlayerService.shared.lyricsCursor
    /// The wipe only advances while this reads true; otherwise the line stays
    /// frozen exactly where it was.
    let playing: Bool

    #if os(macOS)
    func makeNSView(context: Context) -> KaraokeLineView {
        let view = KaraokeLineView()
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    playing: playing, syncRevision: lyricsCursor.syncRevision)
        return view
    }

    func updateNSView(_ view: KaraokeLineView, context: Context) {
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    playing: playing, syncRevision: lyricsCursor.syncRevision)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: KaraokeLineView, context: Context) -> CGSize? {
        KaraokeLineView.fittedSize(line: line, size: size, weight: weight,
                                   alignment: alignment, rounded: rounded,
                                   width: proposal.width)
    }
    #else
    func makeUIView(context: Context) -> KaraokeLineView {
        let view = KaraokeLineView()
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    playing: playing, syncRevision: lyricsCursor.syncRevision)
        return view
    }

    func updateUIView(_ view: KaraokeLineView, context: Context) {
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    playing: playing, syncRevision: lyricsCursor.syncRevision)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: KaraokeLineView, context: Context) -> CGSize? {
        KaraokeLineView.fittedSize(line: line, size: size, weight: weight,
                                   alignment: alignment, rounded: rounded,
                                   width: proposal.width)
    }
    #endif
}

/// Shared cached typography and animation invalidation for both native hosts.
@MainActor
private struct KaraokeLineContent {
    private var line: LyricLine?
    private var words: [LyricWord] = []
    private var style: RubyAttributedString.Style?
    private var lastQuantizedAlphas: [Int] = []
    private var renderer = KaraokeGlyphRenderer()
    private var timing: [LyricTimingTextAttribute] = []
    private var inputs: Inputs?

    /// Everything that shapes the cached typesetting. SwiftUI calls
    /// `updateUIView` on every parent invalidation; rebuilding the Core Text
    /// layout and glyph tiles there is what made line changes stutter.
    private struct Inputs: Equatable {
        let line: LyricLine
        let words: [LyricWord]
        let size: CGFloat
        let weight: Font.Weight
        let color: PlatformColor
        let alignment: NSTextAlignment
        let rounded: Bool
        let furigana: Bool
    }

    /// Returns false when nothing about the typesetting changed.
    @discardableResult
    mutating func update(line: LyricLine, words: [LyricWord], size: CGFloat,
                         weight: Font.Weight, color: PlatformColor,
                         alignment: NSTextAlignment, rounded: Bool) -> Bool {
        let next = Inputs(line: line, words: words, size: size, weight: weight, color: color,
                          alignment: alignment, rounded: rounded,
                          furigana: SettingsManager.shared.lyricsAnnotation == .furigana)
        guard next != inputs else { return false }
        inputs = next
        self.line = line
        self.words = words
        lastQuantizedAlphas = []
        style = RubyAttributedString.Style(
            size: size,
            weight: weight.platform,
            color: color,
            rubyColor: color.withAlphaComponent(color.cgColor.alpha * 0.72),
            rubyScale: 0.5,
            alignment: alignment,
            rounded: rounded
        )
        if let style {
            renderer.update(line: line, words: words, segments: Self.segments(for: line), style: style)
        }
        timing = TimedLyricTextBuilder.attributes(from: words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        })
        return true
    }

    mutating func draw(in bounds: CGRect, context: CGContext, at time: TimeInterval) {
        renderer.draw(in: bounds, context: context, at: time)
    }

    func measuredSize(width: CGFloat?) -> CGSize {
        guard let inputs else { return .zero }
        let fitted = Self.fittedSize(line: inputs.line, size: inputs.size, weight: inputs.weight,
                                    alignment: inputs.alignment, rounded: inputs.rounded,
                                    width: width.map { max(1, $0 - 16) })
        return CGSize(width: fitted.width + 16, height: fitted.height + 16)
    }

    /// Compare the actual syllable progress, including backward seeks.
    mutating func wipeHasMoved(at time: TimeInterval) -> Bool {
        guard line != nil, !words.isEmpty else { return false }
        guard time.isFinite else { return false }
        let quantized = words.map { word -> Int in
            guard word.start.isFinite, word.end.isFinite else { return 0 }
            let progress: Double
            if time < word.start { progress = 0 }
            else if time >= word.end { progress = 1 }
            else { progress = (time - word.start) / (word.end - word.start) }
            return Int((progress * 4096).rounded())
        }
        guard quantized != lastQuantizedAlphas else { return false }
        lastQuantizedAlphas = quantized
        return true
    }

    /// Measures the line without building glyph tiles. Results are cached:
    /// SwiftUI asks for the size several times per layout pass, and the lazy
    /// stack measures again whenever a row re-enters the viewport.
    static func fittedSize(line: LyricLine, size: CGFloat, weight: Font.Weight,
                           alignment: NSTextAlignment, rounded: Bool, width: CGFloat?) -> CGSize {
        let proposed = width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let segments = segments(for: line)
        let key = SizeKey(segments: segments, size: size, weight: weight, alignment: alignment,
                          rounded: rounded, width: proposed)
        if let cached = sizeCache[key] { return cached }
        let style = RubyAttributedString.Style(
            size: size, weight: weight.platform, color: .white, rubyColor: .white,
            rubyScale: 0.5, alignment: alignment, rounded: rounded
        )
        let attributed = RubyAttributedString.make(segments, style: style)
        let result: CGSize
        if let proposed {
            let fitted = RubyAttributedString.fittedSize(attributed, width: proposed)
            result = CGSize(width: proposed, height: ceil(fitted.height))
        } else {
            let fitted = RubyAttributedString.fittedSize(attributed, width: .greatestFiniteMagnitude)
            result = CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
        }
        if sizeCache.count >= 256 { sizeCache.removeAll(keepingCapacity: true) }
        sizeCache[key] = result
        return result
    }

    private struct SizeKey: Hashable {
        let segments: [RubySegment]
        let size: CGFloat
        let weight: Font.Weight
        let alignment: NSTextAlignment
        let rounded: Bool
        let width: CGFloat?
    }

    private static var sizeCache: [SizeKey: CGSize] = [:]

    /// The line's runs — the furigana segments when the reader has chosen
    /// them, else the plain text; the wipe rides either.
    private static func segments(for line: LyricLine) -> [RubySegment] {
        if SettingsManager.shared.lyricsAnnotation == .furigana, let furigana = line.furigana {
            return furigana
        }
        return [RubySegment(line.text)]
    }
}

#if os(macOS)
/// The host for a karaoke line: draws the line, and runs a display link that
/// redraws it at up to 30 fps while the wipe is advancing.
final class KaraokeLineView: NSView {
    private var content = KaraokeLineContent()
    private var playing = false
    private var syncRevision = 0
    private var displayLink: Timer?
    private var lastDraw: CFTimeInterval = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(line: LyricLine, words: [LyricWord], size: CGFloat,
                weight: Font.Weight, color: Color, alignment: NSTextAlignment,
                rounded: Bool, playing: Bool, syncRevision: Int) {
        let typesettingChanged = content.update(
            line: line, words: words, size: size, weight: weight,
            color: PlatformColor(color), alignment: alignment, rounded: rounded)
        let syncChanged = syncRevision != self.syncRevision
        self.syncRevision = syncRevision
        let playingChanged = playing != self.playing
        if playingChanged {
            self.playing = playing
            if playing {
                startDisplayLink()
            } else {
                stopDisplayLink()
            }
        }
        // A running display link already redraws whenever the wipe moves.
        if typesettingChanged || playingChanged || syncChanged || !playing { needsDisplay = true }
    }

    static func fittedSize(line: LyricLine, size: CGFloat, weight: Font.Weight,
                           alignment: NSTextAlignment, rounded: Bool,
                           width: CGFloat?) -> CGSize? {
        let fitted = KaraokeLineContent.fittedSize(line: line, size: size, weight: weight,
                                                   alignment: alignment, rounded: rounded,
                                                   width: width.map { max(1, $0 - 16) })
        return CGSize(width: fitted.width + 16, height: fitted.height + 16)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopDisplayLink()
        } else if playing {
            startDisplayLink()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        content.draw(in: bounds.insetBy(dx: 8, dy: 8), context: context, at: PlayerService.shared.lyricDisplayTime + SettingsManager.shared.effectiveLyricsOffset)
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        lastDraw = 0
        let link = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
        RunLoop.main.add(link, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func step() {
        let now = CACurrentMediaTime()
        // The drawing surface ticks independently of SwiftUI layout.
        guard now - lastDraw >= 1.0 / 30 else { return }
        guard content.wipeHasMoved(at: PlayerService.shared.lyricDisplayTime + SettingsManager.shared.effectiveLyricsOffset) else { return }
        lastDraw = now
        needsDisplay = true
    }
}
#else
/// The host for a karaoke line: draws the line, and runs a display link that
/// redraws it at up to 30 fps while the wipe is advancing.
@MainActor
private final class KaraokeLineLinkTarget: NSObject {
    weak var view: KaraokeLineView?
    @objc func step(_ link: CADisplayLink) { view?.step(link) }
}

final class KaraokeLineView: UIView {
    private var content = KaraokeLineContent()
    private var playing = false
    private var syncRevision = 0
    private var displayLink: CADisplayLink?
    private var lastDraw: CFTimeInterval = 0
    private let linkTarget = KaraokeLineLinkTarget()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentMode = .redraw
        NotificationCenter.default.addObserver(self, selector: #selector(suspendRendering),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumeRendering),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        displayLink?.invalidate()
    }

    @objc private func suspendRendering() { stopDisplayLink() }

    @objc private func resumeRendering() {
        // A display link may have missed an entire line while suspended.
        // Redraw even when playback is now paused or the wipe is unchanged.
        if playing { startDisplayLink() }
        setNeedsDisplay()
    }

    func update(line: LyricLine, words: [LyricWord], size: CGFloat,
                weight: Font.Weight, color: Color, alignment: NSTextAlignment,
                rounded: Bool, playing: Bool, syncRevision: Int) {
        let typesettingChanged = content.update(
            line: line, words: words, size: size, weight: weight,
            color: PlatformColor(color), alignment: alignment, rounded: rounded)
        let syncChanged = syncRevision != self.syncRevision
        self.syncRevision = syncRevision
        let playingChanged = playing != self.playing
        if playingChanged {
            self.playing = playing
            if playing {
                startDisplayLink()
            } else {
                stopDisplayLink()
            }
        }
        if typesettingChanged { invalidateIntrinsicContentSize() }
        // Parent updates also carry seeks while this row's display link is stopped.
        if typesettingChanged || playingChanged || syncChanged || !playing { setNeedsDisplay() }
    }

    static func fittedSize(line: LyricLine, size: CGFloat, weight: Font.Weight,
                           alignment: NSTextAlignment, rounded: Bool,
                           width: CGFloat?) -> CGSize? {
        let fitted = KaraokeLineContent.fittedSize(line: line, size: size, weight: weight,
                                                   alignment: alignment, rounded: rounded,
                                                   width: width.map { max(1, $0 - 16) })
        return CGSize(width: fitted.width + 16, height: fitted.height + 16)
    }

    override var intrinsicContentSize: CGSize {
        content.measuredSize(width: bounds.width > 0 ? bounds.width : nil)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        content.measuredSize(width: size.width > 0 && size.width.isFinite ? size.width : nil)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // iOS 15 does not call UIViewRepresentable.sizeThatFits.
        if bounds.width != measuredWidth {
            measuredWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }

    private var measuredWidth: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopDisplayLink()
        } else if playing {
            startDisplayLink()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.textMatrix = .identity
        // Core Text draws bottom-up; UIKit hands over a top-down context.
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        content.draw(in: bounds.insetBy(dx: 8, dy: 8), context: context, at: PlayerService.shared.lyricDisplayTime + SettingsManager.shared.effectiveLyricsOffset)
        context.restoreGState()
    }

    private func startDisplayLink() {
        guard displayLink == nil, window != nil,
              UIApplication.shared.applicationState != .background else { return }
        lastDraw = 0
        linkTarget.view = self
        let link = CADisplayLink(target: linkTarget, selector: #selector(KaraokeLineLinkTarget.step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    fileprivate func step(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        guard now - lastDraw >= 1.0 / 30 else { return }
        guard content.wipeHasMoved(at: PlayerService.shared.lyricDisplayTime + SettingsManager.shared.effectiveLyricsOffset) else { return }
        lastDraw = now
        setNeedsDisplay()
    }
}
#endif