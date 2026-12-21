import Foundation

/// round-end-freeze-fix (Dec 20): the word sets of saved notes and Alexandria pages, built once and
/// kept, so a briefing no longer splits every note and page in the Project again after every turn.
///
/// Only how texts split is kept: each text's words (as vocabulary numbers), its lowercased form when a
/// word in it is outside ASCII, and each page's lines. No score, ranking or choice is ever stored here:
/// every briefing scores its own message, and its own corrected and forgotten notes, fresh.
///
/// A page is found by its ID and used only while its title and body are exactly the ones indexed; any
/// other text (a note, a line, a decisions entry) is found by its exact content. So a note or page
/// saved, edited, corrected or forgotten a moment ago is indexed again, on its own, the first time the
/// next briefing reads it, and nothing else is. Nothing is ever read from a text that has changed.
///
/// Matching is exactly the old rule (`Recall.matches`, `MemoryCapsule.score`): a short form must be a
/// whole word; a long form may appear anywhere, compared as Foundation's `contains` compares (whole
/// characters, canonically equivalent). Since a form is made of letters and digits, it can only appear
/// inside one word, so the words are searched instead of the whole text. Whenever a word has anything
/// outside ASCII, the text itself is still checked with `contains`, as before.
final class RecallIndex: @unchecked Sendable {
    static let shared = RecallIndex()

    /// One text's words. Immutable once made, so it is read without the lock.
    final class Text {
        /// Distinct vocabulary numbers of the words `Recall.prepare` splits the text into.
        let ids: [Int32]
        /// The text lowercased, kept only when one of its words is outside ASCII (those are checked
        /// with `contains` exactly as before); nil when every word is ASCII.
        let lowered: String?
        fileprivate var used = 0
        fileprivate init(ids: [Int32], lowered: String?) { self.ids = ids; self.lowered = lowered }
    }
    /// One page: its title and body as indexed, the whole text the old code searched
    /// (title, newline, body) and the body's lines as `Recall.passage` splits them.
    final class Page {
        let title: String
        let body: String
        let whole: Text
        let lines: [String]
        let lineTexts: [Text]
        fileprivate var used = 0
        fileprivate init(title: String, body: String, whole: Text, lines: [String], lineTexts: [Text]) {
            self.title = title; self.body = body; self.whole = whole; self.lines = lines; self.lineTexts = lineTexts
        }
    }

    private let lock = NSLock()
    // Vocabulary: every distinct word seen, numbered in order; it only grows.
    private var vocabulary: [String: Int32] = [:]
    private var wordBytes: [[UInt8]] = []
    private var wordASCII: [Bool] = []
    /// Each word outside ASCII, canonically decomposed (NFD): a form outside ASCII can be in a text only
    /// if its NFD bytes are inside one of the text's words' NFD bytes (see `matcher`).
    private var nonASCIIWords: [(id: Int32, nfd: [UInt8])] = []
    /// Every three-byte piece of every word, for finding the words a long form can appear in.
    private var trigrams: [UInt32: [Int32]] = [:]
    private var texts: [String: Text] = [:]
    private var pages: [UUID: Page] = [:]
    /// A corrected or forgotten note's words, as DailyPage.restates reads them: by its exact text and
    /// replacement (words only; whether a line restates it is decided fresh in every briefing).
    fileprivate struct ObsoleteKey: Hashable { let text: String; let replacement: String? }
    fileprivate final class ObsoleteWords {
        let terms: [String], changed: [String], context: [String]
        let needed: Int, useChanged: Bool
        var used = 0
        init(terms: [String], changed: [String], context: [String], needed: Int, useChanged: Bool) {
            self.terms = terms; self.changed = changed; self.context = context; self.needed = needed; self.useChanged = useChanged
        }
    }
    private var obsoleteWords: [ObsoleteKey: ObsoleteWords] = [:]
    private var generation = 0
    /// What the index did, for tests and receipts: texts and pages it had to split.
    private(set) var splitTexts = 0
    private(set) var splitPages = 0

    init() {}

    /// Briefings that have read the index (one session each).
    private(set) var sessions = 0
    /// Counts, for tests and receipts.
    var counts: (texts: Int, pages: Int, words: Int, splitTexts: Int, splitPages: Int, sessions: Int) {
        lock.lock(); defer { lock.unlock() }
        return (texts.count, pages.count, wordBytes.count, splitTexts, splitPages, sessions)
    }
    /// Everything, forgotten (tests only).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        vocabulary = [:]; wordBytes = []; wordASCII = []; nonASCIIWords = []; trigrams = [:]; texts = [:]; pages = [:]; obsoleteWords = [:]; splitTexts = 0; splitPages = 0; sessions = 0
    }

    /// One briefing's use of the index. Holds the lock until `end()`: briefings are prepared
    /// off the main thread, so one waiting for another never blocks the window.
    func session(obsolete: [DailyPage.Obsolete]) -> RecallSession {
        lock.lock()
        generation &+= 1; sessions += 1
        return RecallSession(index: self, obsolete: obsolete)
    }
    fileprivate func end() {
        // Keep the index near the size of what is read: texts and pages no briefing has read for a
        // while (an old version of an edited page, a forgotten note) are let go.
        let live = texts.values.reduce(0) { $0 + ($1.used == generation ? 1 : 0) }
        if texts.count > 4 * live + 20_000 { texts = texts.filter { $0.value.used >= generation - 8 } }
        let livePages = pages.values.reduce(0) { $0 + ($1.used == generation ? 1 : 0) }
        if pages.count > 2 * livePages + 500 { pages = pages.filter { $0.value.used >= generation - 8 } }
        if obsoleteWords.count > 5_000 { obsoleteWords = obsoleteWords.filter { $0.value.used >= generation - 8 } }
        liveMatchers = []
        lock.unlock()
    }

    // MARK: Words (lock held)

    private func id(_ word: String) -> Int32 {
        if let id = vocabulary[word] { return id }
        let id = Int32(wordBytes.count)
        vocabulary[word] = id
        let bytes = Array(word.utf8), ascii = bytes.allSatisfy { $0 < 0x80 }
        wordBytes.append(bytes); wordASCII.append(ascii)
        let nfd = ascii ? bytes : Array(word.decomposedStringWithCanonicalMapping.utf8)
        if !ascii { nonASCIIWords.append((id, nfd)) }
        // A matcher made earlier in this briefing never saw this word: it learns it now, before any
        // text holding it is read.
        for matcher in liveMatchers { matcher.add(id, word: word, bytes: bytes, ascii: ascii, nfd: nfd) }
        if bytes.count >= 3 {
            var seen = Set<UInt32>()
            for i in 0...(bytes.count - 3) {
                let key = UInt32(bytes[i]) << 16 | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2])
                if seen.insert(key).inserted { trigrams[key, default: []].append(id) }
            }
        }
        return id
    }
    fileprivate func text(_ string: String) -> Text {
        if let found = texts[string] { found.used = generation; return found }
        let made = split(string)
        made.used = generation
        texts[string] = made
        return made
    }
    private func split(_ string: String) -> Text {
        splitTexts += 1
        // Exactly Recall.prepare / MemoryCapsule.score: lowercased, split on anything not a letter or digit.
        let lowered = string.lowercased()
        var seen = Set<Int32>(), ids: [Int32] = [], ascii = true
        for word in lowered.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let value = String(word)
            let n = id(value)
            if seen.insert(n).inserted { ids.append(n); if !wordASCII[Int(n)] { ascii = false } }
        }
        return Text(ids: ids, lowered: ascii ? nil : lowered)
    }
    /// DailyPage.restates' reading of one old note (nil when it has no terms), worked out once.
    fileprivate func words(of old: DailyPage.Obsolete) -> ObsoleteWords? {
        let key = ObsoleteKey(text: old.text, replacement: old.replacement)
        if let found = obsoleteWords[key] { found.used = generation; return found.terms.isEmpty ? nil : found }
        let terms = MemoryCapsule.queryTerms(old.text)
        var changed: Set<String> = [], useChanged = false
        if !terms.isEmpty, let replacement = old.replacement {
            let prepared = Recall.prepare(replacement)
            changed = terms.filter { !MemoryCapsule.scores($0, in: prepared) }
            useChanged = !changed.isEmpty
        }
        let context = useChanged ? terms.subtracting(changed).filter { $0.count >= 4 } : []
        let made = ObsoleteWords(terms: Array(terms), changed: Array(changed), context: Array(context),
                                 needed: max(min(2, terms.count), (terms.count + 1) / 2), useChanged: useChanged)
        made.used = generation
        obsoleteWords[key] = made
        return terms.isEmpty ? nil : made
    }
    fileprivate func page(_ page: LibraryPage) -> Page {
        if let found = pages[page.id], found.title == page.title, found.body == page.body { found.used = generation; return found }
        splitPages += 1
        let lines = page.body.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        let made = Page(title: page.title, body: page.body, whole: split(page.title + "\n" + page.body), lines: lines, lineTexts: lines.map(text))
        made.used = generation; made.whole.used = generation
        pages[page.id] = made
        return made
    }

    // MARK: Forms

    /// One form to look for: a whole word, or anywhere (`substring`).
    struct Probe: Hashable { var form: String; var substring: Bool }
    /// Which words each probe is found in, for one set of probes.
    final class Matcher {
        let probes: [Probe]
        /// Word number → probes found in that word, certainly.
        fileprivate var sure: [Int32: [Int32]] = [:]
        /// Word number → probes whose bytes are in that word, which is outside ASCII: the text
        /// itself is checked with `contains`, as the old code did.
        fileprivate var check: [Int32: [Int32]] = [:]
        /// Probes outside ASCII that may appear anywhere: checked against every text with a word
        /// outside ASCII (a text whose words are all ASCII can't contain them).
        fileprivate var everywhere: [Int32] = []
        /// Whole-word probes by form, and ASCII probes that may appear anywhere by their bytes, so a
        /// word first seen after this matcher was made is matched the same way (see `id`).
        fileprivate var wordForms: [String: [Int32]] = [:]
        fileprivate var asciiForms: [[UInt8]: [Int32]] = [:]
        fileprivate var asciiLengths: [Int] = []
        /// Probes outside ASCII that may appear anywhere, by their NFD bytes.
        fileprivate var nonASCIIForms: [(n: Int32, nfd: [UInt8])] = []
        /// Scratch for `collect` (one thread at a time: the session holds the lock): which probes the
        /// text being read has, and which were already tried against it.
        private var marks: [UInt32], tried: [UInt32], stamp: UInt32 = 0
        fileprivate init(probes: [Probe]) {
            self.probes = probes
            marks = [UInt32](repeating: 0, count: probes.count); tried = marks
        }
        /// The probes found in `text`, each once (the same set `RecallIndex.found` gives). Until the next
        /// call, `has` answers for that text without building a set.
        fileprivate func collect(_ text: Text) -> [Int32] {
            stamp &+= 1
            if stamp == 0 { marks = [UInt32](repeating: 0, count: probes.count); tried = marks; stamp = 1 }
            var out: [Int32] = []
            for id in text.ids { if let list = sure[id] { for k in list where marks[Int(k)] != stamp { marks[Int(k)] = stamp; out.append(k) } } }
            if let lowered = text.lowered {
                func consider(_ k: Int32) {
                    guard marks[Int(k)] != stamp, tried[Int(k)] != stamp else { return }
                    tried[Int(k)] = stamp
                    if lowered.contains(probes[Int(k)].form) { marks[Int(k)] = stamp; out.append(k) }
                }
                for k in everywhere { consider(k) }
                for id in text.ids { if let list = check[id] { for k in list { consider(k) } } }
            }
            return out
        }
        fileprivate func has(_ k: Int32) -> Bool { marks[Int(k)] == stamp }
        /// A word added to the vocabulary after this matcher was made: exactly what `matcher` would
        /// have recorded for it had it been there.
        fileprivate func add(_ id: Int32, word: String, bytes: [UInt8], ascii: Bool, nfd: [UInt8]) {
            if let list = wordForms[word] { sure[id, default: []].append(contentsOf: list) }
            if !ascii { for form in nonASCIIForms where RecallIndex.contains(nfd, form.nfd) { check[id, default: []].append(form.n) } }
            guard !asciiForms.isEmpty else { return }
            var hits = Set<Int32>()
            for length in asciiLengths where length <= bytes.count {
                for start in 0...(bytes.count - length) {
                    if let list = asciiForms[Array(bytes[start..<(start + length)])] { hits.formUnion(list) }
                }
            }
            guard !hits.isEmpty else { return }
            if ascii { sure[id, default: []].append(contentsOf: hits.sorted()) } else { check[id, default: []].append(contentsOf: hits.sorted()) }
        }
    }
    /// The matchers of the briefing now reading the index (lock held), extended when a word is added.
    private var liveMatchers: [Matcher] = []
    fileprivate func matcher(_ probes: [Probe]) -> Matcher {
        let made = Matcher(probes: probes)
        defer {
            made.asciiLengths = Set(made.asciiForms.keys.map(\.count)).sorted()
            liveMatchers.append(made)
        }
        for (k, probe) in probes.enumerated() {
            let n = Int32(k)
            guard probe.substring else {
                // Recall.matches / MemoryCapsule.score: `words.contains(form)`.
                if let id = vocabulary[probe.form] { made.sure[id, default: []].append(n) }
                made.wordForms[probe.form, default: []].append(n)
                continue
            }
            let form = Array(probe.form.utf8)
            guard form.allSatisfy({ $0 < 0x80 }) else {
                // A form outside ASCII, made of letters and digits, can only appear inside one word, and a
                // text holds it (canonically) only if that word's NFD bytes hold the form's NFD bytes. Those
                // words' texts are then checked with `contains`, exactly as before. A form whose NFD is all
                // ASCII is still checked against every text with a word outside ASCII.
                let nfd = Array(probe.form.decomposedStringWithCanonicalMapping.utf8)
                guard !nfd.allSatisfy({ $0 < 0x80 }) else { made.everywhere.append(n); continue }
                made.nonASCIIForms.append((n, nfd))
                for word in nonASCIIWords where Self.contains(word.nfd, nfd) { made.check[word.id, default: []].append(n) }
                continue
            }
            made.asciiForms[form, default: []].append(n)
            func consider(_ id: Int32) {
                guard Self.contains(wordBytes[Int(id)], form) else { return }
                if wordASCII[Int(id)] { made.sure[id, default: []].append(n) } else { made.check[id, default: []].append(n) }
            }
            if form.count >= 3 {
                // Every word holding the form holds each of its three-byte pieces: the rarest one's
                // words are the only candidates.
                var best: [Int32]? = nil
                for i in 0...(form.count - 3) {
                    let key = UInt32(form[i]) << 16 | UInt32(form[i + 1]) << 8 | UInt32(form[i + 2])
                    guard let list = trigrams[key] else { best = []; break }
                    if best == nil || list.count < best!.count { best = list }
                }
                for id in best ?? [] { consider(id) }
            } else {
                for id in wordBytes.indices { consider(Int32(id)) }
            }
        }
        return made
    }
    fileprivate static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        guard haystack.count >= needle.count else { return false }
        let first = needle[0], last = haystack.count - needle.count
        var i = 0
        while i <= last {
            if haystack[i] == first {
                var j = 1
                while j < needle.count, haystack[i + j] == needle[j] { j += 1 }
                if j == needle.count { return true }
            }
            i += 1
        }
        return false
    }
    /// The probes found in `text`, exactly as `contains` / word membership would find them.
    fileprivate static func found(_ text: Text, _ matcher: Matcher) -> Set<Int32> { Set(matcher.collect(text)) }
}

/// One briefing's reading of the index: the message's terms, and the Project's corrected and
/// forgotten notes, are matched fresh here against the kept word sets. Used on one thread only.
final class RecallSession {
    private let index: RecallIndex
    private var ended = false
    private var restaters: [Restater] = []

    fileprivate init(index: RecallIndex, obsolete: [DailyPage.Obsolete]) {
        self.index = index
        restaters.append(Restater(index: index, obsolete: obsolete))
    }
    /// Lets the index go. Every briefing ends its session; nothing is read after.
    func end() { guard !ended else { return }; ended = true; index.end() }
    deinit { end() }

    func text(_ string: String) -> RecallIndex.Text { index.text(string) }
    func page(_ page: LibraryPage) -> RecallIndex.Page { index.page(page) }

    /// The checker for one list of corrected and forgotten notes (the session's own, or another a
    /// step of the same briefing uses), made once per briefing.
    func restater(_ obsolete: [DailyPage.Obsolete]) -> Restater {
        if let found = restaters.first(where: { $0.obsolete == obsolete }) { return found }
        let made = Restater(index: index, obsolete: obsolete)
        restaters.append(made)
        return made
    }
    var restater: Restater { restaters[0] }

    /// `obsolete.contains { DailyPage.restates(text, $0) }` for one list of corrected and forgotten
    /// notes (DailyPage.obsolete), from the kept word sets. Each note is read once per briefing.
    final class Restater {
        private struct Old {
            var terms: [Int32]
            var changed: [Int32]
            var context: [Int32]
            var needed: Int
            var useChanged: Bool
        }
        let obsolete: [DailyPage.Obsolete]
        private let index: RecallIndex
        private var olds: [Old] = []
        private var matcher: RecallIndex.Matcher
        /// Probe number → the old notes that have it as a term.
        private var owners: [[Int32]] = []
        /// Which old notes were already weighed for the text being read (scratch, no set per line).
        private var visited: [UInt32] = [], visit: UInt32 = 0
        /// Per text read in this briefing (the text is kept with its answer, so its identity can't be reused).
        private var known: [ObjectIdentifier: (text: RecallIndex.Text, restates: Bool)] = [:]

        fileprivate init(index: RecallIndex, obsolete: [DailyPage.Obsolete]) {
            self.index = index; self.obsolete = obsolete
            var probes: [RecallIndex.Probe] = [], number: [RecallIndex.Probe: Int32] = [:]
            func probe(_ term: String) -> Int32 {
                // MemoryCapsule.score's rule for one term.
                let value = RecallIndex.Probe(form: term, substring: term.count >= 4 || MemoryCapsule.isUncasedTerm(term))
                if let n = number[value] { return n }
                let n = Int32(probes.count); probes.append(value); number[value] = n
                return n
            }
            var olds: [Old] = [], ownersByProbe: [Int32: [Int32]] = [:]
            for old in obsolete {
                // DailyPage.restates, read once per briefing instead of once per line; each old note's
                // words are worked out once and kept with the index.
                guard let words = index.words(of: old) else { continue }
                let item = Old(terms: words.terms.map(probe), changed: words.changed.map(probe), context: words.context.map(probe),
                               needed: words.needed, useChanged: words.useChanged)
                let at = Int32(olds.count)
                olds.append(item)
                for n in Set(item.terms) { ownersByProbe[n, default: []].append(at) }
            }
            self.olds = olds
            owners = (0..<probes.count).map { ownersByProbe[Int32($0)] ?? [] }
            visited = [UInt32](repeating: 0, count: olds.count)
            matcher = index.matcher(probes)
        }
        func restatesAny(_ string: String) -> Bool { restatesAny(index.text(string)) }
        func restatesAny(_ text: RecallIndex.Text) -> Bool {
            if olds.isEmpty { return false }
            let key = ObjectIdentifier(text)
            if let answer = known[key] { return answer.restates }
            let found = matcher.collect(text)
            var result = false
            if !found.isEmpty {
                // Each old note sharing a word with the text, weighed once (the rule is unchanged).
                visit &+= 1
                if visit == 0 { visited = [UInt32](repeating: 0, count: olds.count); visit = 1 }
                let has = matcher.has
                search: for n in found {
                    for c in owners[Int(n)] where visited[Int(c)] != visit {
                        visited[Int(c)] = visit
                        let old = olds[Int(c)]
                        if old.useChanged {
                            if old.changed.contains(where: has) && (old.context.isEmpty || old.context.contains(where: has)) { result = true; break search }
                        } else {
                            var count = 0
                            for t in old.terms where has(t) { count += 1 }
                            if count >= old.needed { result = true; break search }
                        }
                    }
                }
            }
            known[key] = (text, result)
            return result
        }
        /// The skip rule every recall step shares: struck, or restating a corrected or forgotten note.
        func skip(_ line: String) -> Bool { DailyPage.isHeld(line) || restatesAny(line) }
        func skip(_ line: String, _ text: RecallIndex.Text) -> Bool { DailyPage.isHeld(line) || restatesAny(text) }
    }

    // MARK: A message's terms

    /// `Recall.terms` and `Recall.match` for one message, against kept word sets.
    final class Terms {
        let terms: Recall.Terms
        fileprivate let matcher: RecallIndex.Matcher
        /// Probe number → the term (index into `terms.words`) it is a form of.
        fileprivate let term: [Int]
        fileprivate var memo: [ObjectIdentifier: (text: RecallIndex.Text, words: [String])] = [:]
        fileprivate init(terms: Recall.Terms, matcher: RecallIndex.Matcher, term: [Int]) { self.terms = terms; self.matcher = matcher; self.term = term }
    }
    /// The words of `query` that `text` matches (Recall.matches, any form), in `words` order.
    func found(_ terms: Terms, in text: RecallIndex.Text) -> [String] {
        let key = ObjectIdentifier(text)
        if let known = terms.memo[key] { return known.words }
        var hit = [Bool](repeating: false, count: terms.terms.words.count)
        for n in terms.matcher.collect(text) { hit[terms.term[Int(n)]] = true }
        let words = terms.terms.words.indices.filter { hit[$0] }.map { terms.terms.words[$0] }
        terms.memo[key] = (text, words)
        return words
    }
    /// Recall.terms: the message's words, weighted against `corpus`.
    func terms(_ query: String, corpus: [RecallIndex.Text], commonShare: Double) -> Terms {
        let words = MemoryCapsule.queryTerms(query).sorted()
        var probes: [RecallIndex.Probe] = [], owner: [Int] = []
        for (i, word) in words.enumerated() {
            for form in Recall.variants(word) {
                probes.append(RecallIndex.Probe(form: form, substring: form.count >= 4 || form.lowercased() == form.uppercased())); owner.append(i)
            }
        }
        let made = Terms(terms: Recall.Terms(words: words, weight: [:], distinctive: []), matcher: index.matcher(probes), term: owner)
        var df = [Int](repeating: 0, count: words.count)
        // Each text counts once per word, however many of the word's forms it holds.
        var seen = [Int](repeating: -1, count: words.count)
        for (t, text) in corpus.enumerated() {
            for n in made.matcher.collect(text) {
                let i = owner[Int(n)]
                if seen[i] != t { seen[i] = t; df[i] += 1 }
            }
        }
        var weight: [String: Double] = [:], distinctive = Set<String>()
        let n = Double(max(corpus.count, 1))
        for (i, word) in words.enumerated() {
            let count = Double(df[i])
            let common = Recall.generic.contains(word) || (corpus.count >= 6 && count > max(2, n * commonShare))
            weight[word] = Recall.generic.contains(word) ? 0.1 : log(1 + n / max(count, 1))
            if !common { distinctive.insert(word) }
        }
        return Terms(terms: Recall.Terms(words: words, weight: weight, distinctive: distinctive), matcher: made.matcher, term: owner)
    }
    /// Recall.match against a kept text.
    func match(_ terms: Terms, in text: RecallIndex.Text) -> (score: Double, distinctive: Bool) {
        let found = found(terms, in: text)
        return (found.reduce(0) { $0 + (terms.terms.weight[$1] ?? 0) }, found.contains { terms.terms.distinctive.contains($0) })
    }
}
