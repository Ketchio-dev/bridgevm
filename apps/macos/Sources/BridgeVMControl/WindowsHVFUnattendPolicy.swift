import Foundation

enum WindowsHVFUnattendPolicy {
    /// The app's answer file with the Mac's time zone in place of UTC, so the
    /// Windows clock shows local time, and the Mac's region as UserLocale and
    /// SystemLocale, so formats and non-Unicode programs (Korean code page 949)
    /// match it. InputLocale and UILanguage stay as written: typed text arrives
    /// already composed, and the display language follows the Windows image.
    static func stageHostRegion(
        at destination: URL, timeZone: TimeZone = .current, locale: Locale = .current, repoRoot: URL
    ) {
        let template = repoRoot.appendingPathComponent("scripts/win-assets/unattend.xml")
        guard let text = try? String(contentsOf: template, encoding: .utf8) else { return }
        let zone = windowsTimeZone(for: timeZone.identifier)
        let name = windowsLocale(for: locale)
        let answer = text.replacingOccurrences(
            of: "<TimeZone>UTC</TimeZone>", with: "<TimeZone>\(zone)</TimeZone>")
            .replacingOccurrences(
                of: "<SystemLocale>en-US</SystemLocale>", with: "<SystemLocale>\(name)</SystemLocale>")
            .replacingOccurrences(
                of: "<UserLocale>en-US</UserLocale>", with: "<UserLocale>\(name)</UserLocale>")
        try? Data(answer.utf8).write(to: destination, options: .atomic)
    }

    /// Windows time zone ID for an IANA name; UTC for zones not in the table.
    static func windowsTimeZone(for identifier: String) -> String {
        WindowsTimeZones.byIANA[identifier] ?? "UTC"
    }

    /// Windows locale name for the Mac's region: the Mac's language there when
    /// Windows has that pair (fr_CA is fr-CA), else the region's main locale
    /// (en_KR is ko-KR: an app without a Korean localization sees the English
    /// language with the Korean region), else en-US for regions not in the table.
    static func windowsLocale(for locale: Locale) -> String {
        guard let region = locale.region?.identifier else { return "en-US" }
        if let language = locale.language.languageCode?.identifier,
           WindowsLocales.otherLanguages.contains("\(language)-\(region)") {
            return "\(language)-\(region)"
        }
        return WindowsLocales.byRegion[region] ?? "en-US"
    }
}

/// Windows locale names for the answer file's UserLocale and SystemLocale. Every
/// name has an ANSI code page, so it is valid as a SystemLocale: a name Windows
/// does not know would stop Setup, so regions outside the table stay en-US.
enum WindowsLocales {
    /// The main locale of a region (ISO 3166-1 code).
    static let byRegion: [String: String] = [
        "AE": "ar-AE", "AR": "es-AR", "AT": "de-AT", "AU": "en-AU", "BE": "nl-BE", "BG": "bg-BG",
        "BR": "pt-BR", "CA": "en-CA", "CH": "de-CH", "CL": "es-CL", "CN": "zh-CN", "CO": "es-CO",
        "CZ": "cs-CZ", "DE": "de-DE", "DK": "da-DK", "EE": "et-EE", "EG": "ar-EG", "ES": "es-ES",
        "FI": "fi-FI", "FR": "fr-FR", "GB": "en-GB", "GR": "el-GR", "HK": "zh-HK", "HR": "hr-HR",
        "HU": "hu-HU", "ID": "id-ID", "IE": "en-IE", "IL": "he-IL", "IN": "en-IN", "IS": "is-IS",
        "IT": "it-IT", "JP": "ja-JP", "KR": "ko-KR", "LT": "lt-LT", "LV": "lv-LV", "MO": "zh-MO",
        "MX": "es-MX", "MY": "ms-MY", "NL": "nl-NL", "NO": "nb-NO", "NZ": "en-NZ", "PE": "es-PE",
        "PH": "en-PH", "PL": "pl-PL", "PT": "pt-PT", "RO": "ro-RO", "RS": "sr-Latn-RS", "RU": "ru-RU",
        "SA": "ar-SA", "SE": "sv-SE", "SG": "en-SG", "SI": "sl-SI", "SK": "sk-SK", "TH": "th-TH",
        "TR": "tr-TR", "TW": "zh-TW", "UA": "uk-UA", "US": "en-US", "VN": "vi-VN", "ZA": "en-ZA"
    ]

    /// Other languages Windows has in one of those regions.
    static let otherLanguages: Set<String> = [
        "ca-ES", "es-US", "eu-ES", "fr-BE", "fr-CA", "fr-CH", "gl-ES", "it-CH", "zh-SG"
    ]
}
