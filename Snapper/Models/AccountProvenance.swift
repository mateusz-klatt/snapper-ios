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

    /// The display string for one venue balance amount.
    ///
    /// An exact decimal string from the venue always wins over the
    /// rounded numeric field. A supplied but malformed exact value
    /// yields ``nil`` (rendered as "no value") and never falls back to
    /// the rounded number, so a corrupt payload cannot pass for an
    /// exact one. Without an exact value the numeric field is
    /// formatted with 2 to 8 fraction digits.
    static func balanceAmount(exact: String?, numeric: Double?, locale: AppLocale) -> String? {
        guard let exact else {
            return numeric.map { formatNumber($0, locale: locale) }
        }
        guard let decimal = parseExactDecimal(exact) else { return nil }
        let fractionDigits = min(max(2, -Int(decimal.exponent)), 38)
        return decimal.formatted(
            .number
                .precision(.fractionLength(2...fractionDigits))
                .locale(locale.westernDigitsLocale)
        )
    }

    /// Strictly parses a plain or scientific decimal string. Anything
    /// beyond an optional sign, digits, one decimal point and an
    /// optional exponent is rejected.
    static func parseExactDecimal(_ value: String) -> Decimal? {
        let pattern = #"^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$"#
        guard value.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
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
