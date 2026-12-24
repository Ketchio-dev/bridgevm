import Foundation

enum WindowsHVFUnattendPolicy {
    struct StagedAnswerFile {
        let path: String
        let sha256: String
    }

    static func stage(_ selectedPath: String, in bundlePath: String) -> StagedAnswerFile? {
        let source = URL(fileURLWithPath: selectedPath).standardizedFileURL
        guard source.path.hasPrefix("/"),
              let values = try? source.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= 1_048_576 else { return nil }
        let destination = bundlePath + "/metadata/windows-install-unattend.xml"
        guard VMLibrary.cloneOrCopyFile(from: source.path, to: destination),
              let sha256 = HvfWindowsInstallCacheIdentity.sha256File(destination) else { return nil }
        return StagedAnswerFile(path: destination, sha256: sha256)
    }

    /// The app's answer file with the Mac's time zone in place of UTC, so the
    /// Windows clock shows local time, and the Mac's region as UserLocale and
    /// SystemLocale, so formats and non-Unicode programs (Korean code page 949)
    /// match it. InputLocale and UILanguage stay as written: typed text arrives
    /// already composed, and the display language follows the Windows image.
    /// Its hash joins the install source cache key like any staged answer file.
    /// nil (the template's defaults) only when the template cannot be read or
    /// the copy cannot be written.
    static func stageHostRegion(
        in bundlePath: String, timeZone: TimeZone = .current, locale: Locale = .current, repoRoot: URL
    ) -> StagedAnswerFile? {
        let template = repoRoot.appendingPathComponent("scripts/win-assets/unattend.xml")
        guard let data = try? DurableFile.read(
                template, maximumBytes: 1_048_576),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let zone = windowsTimeZone(for: timeZone.identifier)
        let name = windowsLocale(for: locale)
        let answer = text.replacingOccurrences(
            of: "<TimeZone>UTC</TimeZone>", with: "<TimeZone>\(zone)</TimeZone>")
            .replacingOccurrences(
                of: "<SystemLocale>en-US</SystemLocale>", with: "<SystemLocale>\(name)</SystemLocale>")
            .replacingOccurrences(
                of: "<UserLocale>en-US</UserLocale>", with: "<UserLocale>\(name)</UserLocale>")
        let destination = bundlePath + "/metadata/windows-install-unattend.xml"
        guard (try? Data(answer.utf8).write(
                to: URL(fileURLWithPath: destination), options: .atomic)) != nil,
              let sha256 = HvfWindowsInstallCacheIdentity.sha256File(destination) else { return nil }
        return StagedAnswerFile(path: destination, sha256: sha256)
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
