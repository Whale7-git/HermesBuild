import Foundation

enum ChatFindHighlight {
    static func characterRanges(of query: String, in plain: String, limit: Int = 300) -> [Range<Int>] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.utf16.count <= 512, limit > 0, !plain.isEmpty else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(min(limit, 8))
        var searchStart = plain.startIndex
        while searchStart < plain.endIndex, ranges.count < limit {
            guard let match = plain.range(of: term, options: options, range: searchStart..<plain.endIndex)
            else { break }
            let aligned = graphemeAligned(match, in: plain)
            guard aligned.lowerBound < aligned.upperBound else { break }
            let lower = plain.distance(from: plain.startIndex, to: aligned.lowerBound)
            let upper = plain.distance(from: plain.startIndex, to: aligned.upperBound)
            if upper > lower { ranges.append(lower..<upper) }
            guard aligned.upperBound > searchStart else { break }
            searchStart = aligned.upperBound
        }
        return ranges
    }

    static func utf16Ranges(of query: String, in plain: String, limit: Int = 300) -> [NSRange] {
        characterRanges(of: query, in: plain, limit: limit).compactMap { value in
            guard let lower = plain.index(plain.startIndex, offsetBy: value.lowerBound, limitedBy: plain.endIndex),
                  let upper = plain.index(plain.startIndex, offsetBy: value.upperBound, limitedBy: plain.endIndex)
            else { return nil }
            return NSRange(lower..<upper, in: plain)
        }
    }

    private static func graphemeAligned(_ range: Range<String.Index>, in text: String)
        -> Range<String.Index> {
        var lower = range.lowerBound
        var upper = range.upperBound
        if lower < text.endIndex {
            let cluster = text.rangeOfComposedCharacterSequence(at: lower)
            if cluster.lowerBound < lower { lower = cluster.lowerBound }
        }
        if upper < text.endIndex {
            let cluster = text.rangeOfComposedCharacterSequence(at: upper)
            if cluster.lowerBound < upper { upper = cluster.upperBound }
        }
        return lower..<upper
    }
}
