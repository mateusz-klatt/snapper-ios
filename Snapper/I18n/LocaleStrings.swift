import Foundation

/// Force a catalog lookup against a SPECIFIC language regardless
/// of the system / process preferred-language list. Required
/// because ``String(localized:locale:)`` interprets ``locale:`` as
/// the FORMATTING locale only (numbers, dates, interpolation
/// inflection) — not as the lookup language for the catalog. To
/// switch the lookup language at runtime, we have to ask the
/// bundle for the lproj path directly and resolve through
/// ``NSLocalizedString``.
///
/// SwiftUI views can keep using ``Text(LocalizedStringKey(...))``
/// because ``.environment(\.locale)`` at the app root DOES drive
/// re-resolution there. ``LocaleStrings.localized`` is only for
/// places where a ``String`` value is required (accessibility
/// labels, `TextField` prompts that need a `String`-typed value,
/// `String.init(format:locale:_:)` templates).
enum LocaleStrings {

    /// Look up ``key`` in the catalog scoped to ``language``.
    /// Falls back to the default catalog (system preferred
    /// language) when the lproj bundle cannot be located; the
    /// fallback path is exercised only if the build pipeline drops
    /// the language's resources, which the catalog parity test
    /// catches at build time.
    static func localized(_ key: String, in language: CatalogLanguage) -> String {
        if let value = lookup(key, in: language.rawValue) {
            return value
        }
        if language != .en, let value = lookup(key, in: CatalogLanguage.en.rawValue) {
            return value
        }
        return key
    }

    /// Resolve a catalog miss to the English template while preserving
    /// an already-localized value verbatim.
    static func englishTemplateOnCatalogMiss(_ template: String, key: String) -> String {
        return template == key ? localized(key, in: .en) : template
    }

    /// Resolve ``key`` against a specific lproj folder. Returns ``nil``
    /// when either the resource path or the lookup itself misses
    /// (``NSLocalizedString`` echoes the key on miss, so we
    /// distinguish a real hit by comparing the result to the key).
    private static func lookup(_ key: String, in lang: String) -> String? {
        guard let path = Bundle.main.path(forResource: lang, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return nil
        }
        let value = NSLocalizedString(key, tableName: nil, bundle: bundle, value: key, comment: "")
        return value == key ? nil : value
    }

    /// Look up a raw-String display value under a catalog namespace.
    ///
    /// Used for ViewModel-level ``[String]`` tables (``alertTypes``,
    /// ``priorityValues``, ``orderTypes`` etc.) where the iOS surface
    /// keeps the API rawValue rather than decoding into a typed enum.
    /// ``namespace`` is the catalog hierarchy (e.g. ``"alerts.alertType"``);
    /// ``rawValue`` is the API rawValue (e.g. ``"order_fill_full"``).
    /// Falls back to the rawValue itself on catalog miss.
    static func localizedRawValue(
        _ rawValue: String,
        namespace: String,
        in language: CatalogLanguage
    ) -> String {
        let key = "\(namespace).\(rawValue)"
        let value = localized(key, in: language)
        return value == key ? rawValue : value
    }

    /// Look up a plural-variation catalog key with a count argument.
    ///
    /// Resolves the language-specific ``.stringsdict`` template via
    /// ``NSLocalizedString(_:tableName:bundle:value:comment:)`` against
    /// the lproj path for ``language``, then formats it with a
    /// ``Locale``-scoped ``String(format:locale:_)`` call so the CLDR
    /// plural rules of the LOOKUP language are honored — not the
    /// process locale (Polish needs ``one``/``few``/``many`` even when
    /// the system locale is English, otherwise the macro expansion
    /// asks the bundle for an EN ``other`` entry that does not exist
    /// in the PL stringsdict and returns ``(null)``).
    ///
    /// Falls back to the EN bundle when the requested language's
    /// resource path is missing; falls back to the key itself when the
    /// EN bundle is also missing.
    static func localizedPlural(_ key: String, count: Int, in language: CatalogLanguage) -> String {
        let bundle = resolveBundle(for: language)
        let template = NSLocalizedString(key, tableName: nil, bundle: bundle, value: key, comment: "")
        if template == key { return key }
        let locale = Locale(identifier: language.rawValue)
        return String(format: template, locale: locale, count)
    }

    /// Look up ``key`` and substitute positional ``args`` into its
    /// placeholders.
    ///
    /// Mirrors the backend ``snapper.i18n.catalog.render`` shared by
    /// the APNs sidecar and REST alert routes — used here for in-app
    /// re-localization of alert rows when the user changes the locale
    /// picker without a server round-trip.
    ///
    /// **Placeholder handling:** xcstrings templates use printf-style
    /// specifiers (``%@``, ``%lld``). The wire shape uses ``[String]``
    /// for ``loc_args`` regardless of which specifier the template
    /// declares (the only ``%lld`` slot in the alert catalog is a
    /// single-digit consecutive-warning threshold). To avoid passing
    /// a ``String`` to a ``%lld`` slot (would format the pointer
    /// address rather than a number), we normalize ``%lld``/``%d``
    /// to ``%@`` before formatting. For the current threshold values
    /// this is visually identical to the locale-aware integer render.
    ///
    /// **Catalog miss:** returns the ``key`` itself when neither the
    /// requested language nor EN has the key — callers compare to
    /// the key to detect this and fall back to ``alert.title`` /
    /// ``alert.body`` (the EN strings the server resolved).
    static func render(
        _ key: String,
        in language: CatalogLanguage,
        args: [String]
    ) -> String {
        let template = localized(key, in: language)
        if template == key { return key }
        let normalized = template
            .replacingOccurrences(of: "%lld", with: "%@")
            .replacingOccurrences(of: "%d", with: "%@")
        let requiredCount = requiredPlaceholderCount(in: normalized)
        if args.count < requiredCount { return key }
        if requiredCount == 0 { return template }
        let locale = Locale(identifier: language.rawValue)
        let cvargs: [CVarArg] = args.enumerated().map { index, value in
            localizedArgument(value, at: index, for: key, in: language) as NSString
        }
        return String(format: normalized, locale: locale, arguments: cvargs)
    }

    private static func requiredPlaceholderCount(in format: String) -> Int {
        var sequential = 0
        var maxPositional = 0
        var cursor = format.startIndex
        while cursor < format.endIndex {
            guard format[cursor] == "%" else {
                cursor = format.index(after: cursor)
                continue
            }
            let next = format.index(after: cursor)
            guard next < format.endIndex else { break }
            if format[next] == "%" {
                cursor = format.index(after: next)
                continue
            }
            if format[next] == "@" {
                sequential += 1
                cursor = format.index(after: next)
                continue
            }
            var digitEnd = next
            while digitEnd < format.endIndex, format[digitEnd].isWholeNumber {
                digitEnd = format.index(after: digitEnd)
            }
            if digitEnd > next,
               digitEnd < format.endIndex,
               format[digitEnd] == "$" {
                let spec = format.index(after: digitEnd)
                if spec < format.endIndex, format[spec] == "@",
                   let position = Int(format[next..<digitEnd]) {
                    maxPositional = max(maxPositional, position)
                    cursor = format.index(after: spec)
                    continue
                }
            }
            cursor = next
        }
        return max(sequential, maxPositional)
    }

    /// Localize only known semantic tokens at the documented argument
    /// positions. Wire values stay stable so changing the app language can
    /// re-render the same alert. Unknown tokens and venue error text remain
    /// verbatim, including values that resemble tokens in unrelated slots.
    private static func localizedArgument(
        _ value: String,
        at index: Int,
        for key: String,
        in language: CatalogLanguage
    ) -> String {
        if haltListSlots[key]?.contains(index) == true,
           let localizedList = localizeHaltRemainder(value, in: language) {
            return localizedList
        }
        let normalized = value.lowercased()
        let argumentKey: String?
        if index == 0, orderBodyKeys.contains(key) {
            argumentKey = [
                "buy": "alerts.argument.side.buy",
                "sell": "alerts.argument.side.sell"
            ][normalized]
        } else if index == 2, key == "alerts.body.critical_system_error" {
            argumentKey = [
                "healthy": "alerts.argument.status.healthy",
                "warning": "alerts.argument.status.warning",
                "error": "alerts.argument.status.error"
            ][normalized]
        } else if (index == 3 && reasonBodyKeys.contains(key)) || (index == 2 && key == "alerts.body.order_cancel_unknown") {
            argumentKey = [
                "unknown reason": "alerts.argument.reason.unknown",
                "ambiguous venue response": "alerts.argument.reason.ambiguous"
            ][normalized]
        } else if index == 2, key == "alerts.body.portfolio_drift_resolved_reason" {
            argumentKey = normalized == "matched" ? "alerts.argument.reason.matched" : nil
        } else if ((index == 0 || index == 1) && haltSlotZeroOneKeys.contains(key))
                    || ((index == 1 || index == 2) && haltSlotOneTwoKeys.contains(key)) {
            argumentKey = haltSummaryTokens[normalized]
        } else {
            argumentKey = nil
        }
        guard let argumentKey else { return value }
        let translated = localized(argumentKey, in: language)
        return translated == argumentKey ? value : translated
    }

    private static func localizeHaltRemainder(
        _ value: String,
        in language: CatalogLanguage
    ) -> String? {
        guard value.hasSuffix(" more)"),
              let openRange = value.range(of: "(+", options: .backwards) else {
            return nil
        }
        let countStart = openRange.upperBound
        let suffixStart = value.index(value.endIndex, offsetBy: -6)
        guard countStart < suffixStart else { return nil }
        let countSlice = value[countStart..<suffixStart]
        guard countSlice.allSatisfy(\.isWholeNumber) else { return nil }
        if openRange.lowerBound > value.startIndex {
            let before = value.index(before: openRange.lowerBound)
            guard value[before] == " " else { return nil }
            let moreTemplate = localized("alerts.argument.halt.more_count", in: language)
            guard moreTemplate != "alerts.argument.halt.more_count" else { return nil }
            let locale = Locale(identifier: language.rawValue)
            let more = String(format: moreTemplate, locale: locale, String(countSlice) as NSString)
            return "\(value[..<before]) \(more)"
        }
        let moreTemplate = localized("alerts.argument.halt.more_count", in: language)
        guard moreTemplate != "alerts.argument.halt.more_count" else { return nil }
        let locale = Locale(identifier: language.rawValue)
        return String(format: moreTemplate, locale: locale, String(countSlice) as NSString)
    }

    private static let haltListSlots: [String: Set<Int>] = [
        "alerts.body.live_halt_protection_known": [0, 1],
        "alerts.body.live_halt_protection_known_kept": [0, 1, 2],
        "alerts.body.live_halt_protection_incomplete": [1],
        "alerts.body.live_halt_protection_incomplete_kept": [1, 2],
        "alerts.body.live_halt_protection_partial": [0, 2],
        "alerts.body.live_halt_protection_partial_kept": [0, 2, 3]
    ]

    private static let haltSummaryTokens: [String: String] = [
        "none": "alerts.argument.halt.none",
        "none confirmed": "alerts.argument.halt.none_confirmed",
        "pending": "alerts.argument.halt.pending",
        "unknown": "alerts.argument.halt.unknown"
    ]

    private static let orderBodyKeys: Set<String> = [
        "alerts.body.order_fill_full",
        "alerts.body.order_fill_full_quoted",
        "alerts.body.order_rejected",
        "alerts.body.margin_warning",
        "alerts.body.order_unknown",
        "alerts.body.order_unknown_unresolved",
        "alerts.body.order_manual_check"
    ]

    private static let reasonBodyKeys: Set<String> = [
        "alerts.body.order_rejected",
        "alerts.body.margin_warning",
        "alerts.body.order_unknown",
        "alerts.body.order_unknown_unresolved"
    ]

    private static let haltSlotZeroOneKeys: Set<String> = [
        "alerts.body.live_halt_protection_known",
        "alerts.body.live_halt_protection_known_kept",
        "alerts.body.live_halt_protection_incomplete",
        "alerts.body.live_halt_protection_incomplete_kept"
    ]

    private static let haltSlotOneTwoKeys: Set<String> = [
        "alerts.body.live_halt_protection_partial",
        "alerts.body.live_halt_protection_partial_kept"
    ]

    /// Resolve a ``Bundle`` for ``language`` with the same fallback
    /// chain as ``localized(_:in:)`` — requested language -> EN ->
    /// main bundle. Public-private because ``localizedPlural`` needs to
    /// call ``NSLocalizedString`` directly (the format-string variant
    /// path) rather than going through ``lookup``.
    private static func resolveBundle(for language: CatalogLanguage) -> Bundle {
        if let path = Bundle.main.path(forResource: language.rawValue, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        if language != .en,
           let path = Bundle.main.path(forResource: CatalogLanguage.en.rawValue, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return .main
    }
}
