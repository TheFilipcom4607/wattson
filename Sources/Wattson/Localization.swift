import Foundation

/// What the app's translations need beyond `String(localized:)`.
///
/// The English text in the source is the key. Translations live in
/// `Resources/<language>.lproj`, which `build.sh` copies into the bundle, so a
/// bare `swift build` binary has none and speaks English.
enum L10n {

    /// Holds this process to English, whatever the system is set to.
    ///
    /// For the command line. `--dump` is what gets attached to a bug report,
    /// `--json` is an interface somebody scripts against, and `--selftest`
    /// compares against the English wording — none of which may change with the
    /// language of the Mac they are run on. Has to come before the first string
    /// is looked up: the bundle settles on a language once.
    static func useEnglish() {
        let domain = UserDefaults.argumentDomain
        var arguments = UserDefaults.standard.volatileDomain(forName: domain)
        arguments["AppleLanguages"] = ["en"]
        UserDefaults.standard.setVolatileDomain(arguments, forName: domain)
    }

    /// The wording for a value that is an identifier first and a label second:
    /// a device's type, a port's name, a state macOS describes in its own words.
    ///
    /// Those are compared, sorted and exported as they are, so they stay English
    /// in the model and are only translated here, on the way to the screen. Kept
    /// in a table of their own, `Hardware.strings`, because the keys are not in
    /// the source to be found. One with no entry is shown as it came.
    static func hardware(_ raw: String) -> String {
        Bundle.main.localizedString(forKey: raw, value: raw, table: "Hardware")
    }

    /// Between the items of a list: ", " in English, "、" in Chinese.
    static var listSeparator: String {
        String(localized: "list.separator", defaultValue: ", ",
               comment: "Between the items of a list")
    }

    /// Between a statement and what qualifies it. Chinese has no spaced dash.
    static var clauseSeparator: String {
        String(localized: "clause.separator", defaultValue: " — ",
               comment: "Between a statement and the clause that qualifies it")
    }
}
