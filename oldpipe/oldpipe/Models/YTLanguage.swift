import Foundation

// MARK: - YTLanguage
// How YouTube words its lists in each language Settings > Language offers. Search, channel pages
// and a video's suggestions are asked for in that language (YoutubeAPI.webClient), so their titles
// come translated when the creator or YouTube translated them, and every count and date comes in
// that language too: "67 M de vues", "il y a 6 jours", "vor 6 Tagen", "6 giorni fa". Titles are
// shown as they come. Dates have to be READ, though: the Home feed sorts on them and the app
// writes them again as they age (Video.displayPublished). And the suggestions list writes its
// count bare ("83 M"), so the word the other lists put after it is added back.
//
// The tables below were generated rather than written: the same videos were asked of YouTube in
// English and in each language on 2026-12-23 (channel pages, suggestions, search sorted by date
// or views), every English date read by the English rules (Video.ageSeconds), and the word after
// the number in the other language took its unit. Each word was seen at least once; the few that
// YouTube never wrote in ~1,500 dates per language (seconds, "1 minute") are marked "by hand".
// YouTube never writes "1 week" either: it counts days up to 13, then weeks.
enum YTLanguage {

    private static let year: Double = 31_536_000
    private static let month: Double = 2_592_000
    private static let week: Double = 604_800
    private static let day: Double = 86_400
    private static let hour: Double = 3_600
    private static let minute: Double = 60
    private static let second: Double = 1

    // The word after the number, lowercased, without its trailing dot ("Std." → "std"), and the
    // unit it stands for. The suggestions list's short forms are in here too ("j", "gg", "sett").
    private static let units: [String: [String: Double]] = [
        "fr": ["an": year, "ans": year, "a": year,
               "mois": month, "m": month,
               "semaines": week,
               "jours": day, "jour": day, "j": day,
               "heures": hour, "heure": hour, "h": hour,
               "minutes": minute,
               "secondes": second, "seconde": second],                          // seconds by hand
        "es": ["años": year, "año": year, "a": year,
               "meses": month, "mes": month, "m": month,
               "semanas": week, "sem": week,
               "días": day, "día": day, "d": day,
               "horas": hour, "hora": hour, "h": hour,
               "minutos": minute,
               "segundos": second, "segundo": second],
        "pt": ["anos": year, "ano": year,
               "meses": month, "mês": month,
               "semanas": week, "sem": week,
               "dias": day, "dia": day,
               "horas": hour, "hora": hour, "h": hour,
               "minutos": minute,
               "segundos": second, "segundo": second],
        "de": ["jahren": year, "jahr": year,
               "monaten": month, "monat": month,
               "wochen": week,
               "tagen": day, "tag": day,
               "stunden": hour, "stunde": hour, "std": hour,
               "minuten": minute,
               "sekunden": second, "sekunde": second],
        "it": ["anni": year, "anno": year,
               "mesi": month, "mese": month,
               "settimane": week, "sett": week,
               "giorni": day, "giorno": day, "gg": day, "g": day,
               "ore": hour, "ora": hour, "h": hour,
               "minuti": minute, "minuto": minute,                                // "minuto" by hand
               "secondi": second, "secondo": second]
    ]

    // How a recomputed date is written, singular and plural, "%d" for the number: the long forms
    // YouTube writes in its channel pages and search. No week singular: weeks start at 2.
    private static let templates: [String: [(unit: Double, one: String, many: String)]] = [
        "fr": [(year, "il y a %d an", "il y a %d ans"), (month, "il y a %d mois", "il y a %d mois"),
               (week, "", "il y a %d semaines"), (day, "il y a %d jour", "il y a %d jours"),
               (hour, "il y a %d heure", "il y a %d heures"),
               (minute, "il y a %d minute", "il y a %d minutes")],                // "1 minute" by hand
        "es": [(year, "hace %d año", "hace %d años"), (month, "hace %d mes", "hace %d meses"),
               (week, "", "hace %d semanas"), (day, "hace %d día", "hace %d días"),
               (hour, "hace %d hora", "hace %d horas"),
               (minute, "hace %d minuto", "hace %d minutos")],
        "pt": [(year, "há %d ano", "há %d anos"), (month, "há %d mês", "há %d meses"),
               (week, "", "há %d semanas"), (day, "há %d dia", "há %d dias"),
               (hour, "há %d hora", "há %d horas"),
               (minute, "há %d minuto", "há %d minutos")],
        "de": [(year, "vor %d Jahr", "vor %d Jahren"), (month, "vor %d Monat", "vor %d Monaten"),
               (week, "", "vor %d Wochen"), (day, "vor %d Tag", "vor %d Tagen"),
               (hour, "vor %d Stunde", "vor %d Stunden"),
               (minute, "vor %d Minute", "vor %d Minuten")],
        "it": [(year, "%d anno fa", "%d anni fa"), (month, "%d mese fa", "%d mesi fa"),
               (week, "", "%d settimane fa"), (day, "%d giorno fa", "%d giorni fa"),
               (hour, "%d ora fa", "%d ore fa"),
               (minute, "%d minuto fa", "%d minuti fa")]
    ]

    // What follows a view count, by the magnitude written after its number: "" for a plain
    // number ("5 409 vues", "200.229 Aufrufe"), and French, Spanish, Portuguese and Italian say
    // "de"/"di" after a million but not after a thousand ("67 M de vues", "200 k vues").
    private static let viewWords: [String: [String: String]] = [
        "fr": ["": "\u{00A0}vues", "k": "\u{00A0}vues", "M": " de vues", "Md": " de vues"],
        // Spanish has no billions: "9215 M de visualizaciones".
        "es": ["": " visualizaciones", "K": " visualizaciones", "M": " de visualizaciones"],
        "pt": ["": " visualizações", "mil": " visualizações", "mi": " de visualizações",
               "bi": " de visualizações"],
        "de": ["": " Aufrufe", "Mio.": " Aufrufe", "Mrd.": " Aufrufe"],
        "it": ["": " visualizzazioni", "K": " visualizzazioni", "Mln": " di visualizzazioni",
               "Mld": " visualizzazioni"]
    ]

    // The language requests are made in: Settings > Language, if it is one these tables know.
    static var current: String {
        let l = AppSettings.language
        return AppSettings.languageChoices.contains(l) ? l : "en"
    }

    // MARK: Reading a date

    // Age in seconds of a relative date written in `lang` ("il y a 6 jours", "vor 16 Std.",
    // "Diffusé il y a 3 mois"); .infinity when it is not one. Text in English is read by the
    // English rules whatever `lang` is, so a list fetched before the language changed still reads.
    static func age(of text: String, in lang: String) -> Double {
        if lang != "en", let table = units[lang], let (n, word) = numberAndWord(text) {
            if let unit = table[word] ?? unitByPrefix(word, in: table) { return Double(n) * unit }
        }
        return Video.ageSeconds(text)
    }

    // The first number in the text and the word straight after it: "il y a 1 j" → (1, "j").
    private static func numberAndWord(_ text: String) -> (Int, String)? {
        var digits = ""
        var word = ""
        var pastNumber = false
        for ch in text.lowercased() {
            if !pastNumber {
                if ch.isNumber { digits.append(ch); continue }
                if digits.isEmpty { continue }
                pastNumber = true
            }
            if word.isEmpty && (ch == " " || ch == "\u{00A0}" || ch == "\u{202F}") { continue }
            guard ch.isLetter else { break }
            word.append(ch)
        }
        // A date's number is small; a long run of digits is something else, and would overflow
        // Int on 32-bit armv7.
        guard !digits.isEmpty, digits.count <= 4, let n = Int(digits), !word.isEmpty else { return nil }
        return (n, word)
    }

    // A form not in the table, read by the words it starts or is the start of ("sem" in French,
    // "min" anywhere, a German "Wo."). Only when every such word means the same unit: in Spanish
    // "s" could be weeks or seconds, so it is read as nothing.
    private static func unitByPrefix(_ word: String, in table: [String: Double]) -> Double? {
        var found: Double? = nil
        for (key, unit) in table where key.hasPrefix(word) || (key.count >= 3 && word.hasPrefix(key)) {
            if let f = found, f != unit { return nil }
            found = unit
        }
        return found
    }

    // MARK: Writing a date

    // "3 days ago" in `lang`, from an absolute time. Days run to 13 and weeks start at 2, as on
    // YouTube. English keeps "just now" for the first minute; the others say "1 minute".
    static func relative(from ts: Double, in lang: String) -> String {
        let age = Date().timeIntervalSince1970 - ts
        let (unit, n) = rounded(age)
        guard lang != "en", let forms = templates[lang] else {
            guard unit > 0 else { return "just now" }
            let names: [Double: String] = [year: "year", month: "month", week: "week",
                                           day: "day", hour: "hour", minute: "minute"]
            let name = names[unit] ?? "minute"
            return "\(n) \(name)\(n == 1 ? "" : "s") ago"
        }
        let u = unit > 0 ? unit : minute
        let count = unit > 0 ? n : 1
        guard let f = forms.first(where: { $0.unit == u }) else { return "" }
        let template = count == 1 && !f.one.isEmpty ? f.one : f.many
        return template.replacingOccurrences(of: "%d", with: String(count))
    }

    // The unit a date of this age is written in, and how many; unit 0 under a minute.
    private static func rounded(_ age: Double) -> (Double, Int) {
        let steps: [(unit: Double, from: Double)] = [
            (year, year), (month, month), (week, 14 * day), (day, day), (hour, hour), (minute, minute)
        ]
        for s in steps where age >= s.from {
            return (s.unit, Int(min(age / s.unit, 1e6)))
        }
        return (0, 0)
    }

    // MARK: View counts

    // A count written bare ("83 M", "292.749", "209M" — the suggestions list), with the word the
    // other lists write after it: "83 M de vues", "292.749 Aufrufe", "209M views". Anything else
    // comes back as it was, including a magnitude these tables have not seen.
    static func viewsLabel(_ text: String, in lang: String) -> String {
        guard let magnitude = bareMagnitude(text) else { return text }
        if lang == "en" || viewWords[lang] == nil { return text + " views" }
        guard let word = viewWords[lang]?[magnitude] else { return text }
        return text + word
    }

    // "83 M", "292.749": a count and nothing else. In French that is not a date, though "m"
    // after a number is a month there ("il y a 9 m.").
    static func isBareCount(_ text: String) -> Bool {
        return bareMagnitude(text) != nil
    }

    // The magnitude after a bare count's number ("M", "Mio.", "mil", "" for none), or nil when
    // the text is not just a count. The number may carry decimal and thousands marks, including
    // the narrow spaces French writes between groups.
    private static func bareMagnitude(_ text: String) -> String? {
        let chars = Array(text)
        guard let first = chars.first, first.isNumber else { return nil }
        let spaces: Set<Character> = [" ", "\u{00A0}", "\u{202F}"]
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let nextIsDigit = i + 1 < chars.count && chars[i + 1].isNumber
            if c.isNumber || ((c == "." || c == "," || spaces.contains(c)) && nextIsDigit && chars[i - 1].isNumber) {
                i += 1
            } else {
                break
            }
        }
        while i < chars.count, spaces.contains(chars[i]) { i += 1 }
        let rest = String(chars[i...])
        guard rest.count <= 4, !rest.contains(where: { $0.isNumber || spaces.contains($0) }) else { return nil }
        return rest
    }
}
