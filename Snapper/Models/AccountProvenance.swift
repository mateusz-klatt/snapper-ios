import Foundation

/// Pure derivations behind the "Provenance" footer of an
/// ``AccountCard``: catalog keys for the server's component, valuation,
/// reconciliation and numeric-source tokens, the source-observation
/// label, and the exact-decimal rendering of venue balances.
///
/// Unknown tokens map to ``nil`` so the view shows the raw server
/// value verbatim instead of guessing a label.
enum AccountProvenance {

    /// Catalog key for a balance, position or account component status.
    static func componentStatusKey(_ status: String) -> String? {
        switch status {
        case "observed": return "accounts.provenance.status.observed"
        case "unobserved": return "accounts.provenance.status.unobserved"
        case "error": return "accounts.provenance.status.error"
        case "simulated": return "accounts.status.simulated"
        case "stale": return "accounts.status.stale"
        case "clock_error": return "accounts.status.clockError"
        case "corrupt": return "accounts.status.corrupt"
        case "unsupported": return "accounts.status.unsupported"
        case "not_applicable": return "accounts.status.notApplicable"
        case "unknown": return "accounts.status.unknown"
        default: return nil
        }
    }

    /// Catalog key for the account's valuation status.
    static func valuationStatusKey(_ status: String) -> String? {
        switch status {
        case "native_only": return "accounts.provenance.valuationStatus.native_only"
        default: return componentStatusKey(status)
        }
    }

    /// Catalog key for the server-effective reconciliation status. The
    /// freshness outcomes (stale, clock error, corrupt) share the
    /// component labels used by the truth badge.
    static func reconciliationStatusKey(_ status: PortfolioReconciliationEffectiveStatus) -> String {
        switch status {
        case .matched, .mismatched, .incomplete, .unsupported, .error:
            return "accounts.provenance.reconciliationStatus.\(status.rawValue)"
        case .stale: return "accounts.status.stale"
        case .clockError: return "accounts.status.clockError"
        case .corrupt: return "accounts.status.corrupt"
        }
    }

    /// Catalog key for the latest reconciliation evaluation outcome.
    static func evaluationStatusKey(_ status: PortfolioReconciliationEvaluationStatus) -> String {
        switch status {
        case .matched, .mismatched, .incomplete, .unsupported:
            return "accounts.provenance.reconciliationStatus.\(status.rawValue)"
        case .error:
            return "accounts.provenance.status.error"
        }
    }

    /// Catalog key for a balance's numeric provenance.
    static func numericSourceKey(_ value: String) -> String? {
        switch value {
        case "venue_raw", "legacy_float":
            return "accounts.provenance.numericSourceValue.\(value)"
        default:
            return nil
        }
    }

    /// Verbatim label for a source observation id (``#123``), or
    /// ``nil`` when the payload has no recorded source observation.
    static func sourceObservationLabel(_ id: Int?) -> String? {
        return id.map { "#\($0)" }
    }

    /// The most significant digits, and the most fraction digits, an
    /// exact venue value may carry and still render faithfully.
    /// ``Decimal`` holds a 38-digit significand, and the display never
    /// prints more than 38 fraction digits.
    static let maxExactDigits = 38

    /// The display string for one venue balance amount.
    ///
    /// An exact decimal string from the venue always wins over the
    /// rounded numeric field. A supplied but malformed exact value
    /// yields ``nil`` (rendered as "no value") and never falls back to
    /// the rounded number, so a corrupt payload cannot pass for an
    /// exact one. Without an exact value the numeric field is
    /// formatted with 2 to 8 fraction digits.
    ///
    /// Exact values follow Android's rule: trailing fraction zeros are
    /// stripped, then at least two fraction digits are shown, and no
    /// other digit is ever rounded away. ``"0"`` and ``"-0"`` render
    /// as ``0.00`` (zero carries no sign), ``"-1.50"`` as ``-1.50`` and
    /// ``"1.2300"`` as ``1.23``. Only separators and grouping follow
    /// the locale. A value that cannot be shown digit for digit (more
    /// than ``maxExactDigits`` significant digits, more than
    /// ``maxExactDigits`` fraction digits, such as ``1e-40``, or an
    /// exponent outside ``Decimal``'s range, such as ``1e200``) yields
    /// ``nil`` instead of a rounded or truncated figure.
    static func balanceAmount(exact: String?, numeric: Double?, locale: AppLocale) -> String? {
        guard let exact else {
            return numeric.map { formatNumber($0, locale: locale) }
        }
        guard let decimal = parseExactDecimal(exact) else { return nil }
        let fractionDigits = max(2, -Int(decimal.exponent))
        return decimal.formatted(
            .number
                .precision(.fractionLength(2...fractionDigits))
                .locale(locale.westernDigitsLocale)
        )
    }

    /// Strictly parses a plain or scientific decimal string that can be
    /// displayed exactly. Anything beyond an optional sign, digits, one
    /// decimal point and an optional exponent is rejected, and so is a
    /// well-formed value that ``Decimal`` or the display would round
    /// (see ``balanceAmount(exact:numeric:locale:)``). Zero, in any
    /// spelling, parses to an unsigned ``Decimal.zero``.
    static func parseExactDecimal(_ value: String) -> Decimal? {
        let pattern = #"^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$"#
        guard value.range(of: pattern, options: .regularExpression) != nil,
              let shape = significandShape(value) else { return nil }
        if shape.digits == 0 { return .zero }
        guard shape.digits <= maxExactDigits,
              -shape.exponent <= maxExactDigits,
              let decimal = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              Int(decimal.exponent) == shape.exponent else { return nil }
        return decimal
    }

    /// The count of significant digits and the power of ten of the last
    /// one for a string already matched by ``parseExactDecimal(_:)``:
    /// ``"0.01200e3"`` has 2 digits (``12``) with exponent ``0``. Zero
    /// has 0 digits. Returns ``nil`` when the written exponent does not
    /// fit in an ``Int``.
    static func significandShape(_ value: String) -> (digits: Int, exponent: Int)? {
        let parts = value.lowercased().split(separator: "e", omittingEmptySubsequences: false)
        guard let written = parts.count == 2 ? Int(parts[1]) : 0 else { return nil }
        let mantissa = parts[0].filter { $0 != "+" && $0 != "-" }
        let fraction = mantissa.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first ?? ""
        let allDigits = mantissa.filter { $0 != "." }
        let leading = allDigits.drop { $0 == "0" }
        let significant = leading.reversed().drop { $0 == "0" }
        let trailingZeros = leading.count - significant.count
        let (exponent, overflow) = written.subtractingReportingOverflow(fraction.count - trailingZeros)
        guard !overflow else { return nil }
        return (significant.count, exponent)
    }

    /// Locale-aware decimal with 2 to 8 fraction digits, matching the
    /// balance and position tables.
    static func formatNumber(_ value: Double, locale: AppLocale) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale.westernDigitsLocale
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 8
        return formatter.string(from: NSNumber(value: value)) ?? "0.00"
    }
}
