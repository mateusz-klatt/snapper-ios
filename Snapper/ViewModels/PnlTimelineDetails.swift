import Foundation

/// One "How to read this" caveat for the equity plane of a P&L series.
///
/// Each case maps to one catalog key; the associated values are the
/// verbatim server tokens (currency code, rate plane) or counts that
/// the localized template interpolates.
enum PnlEquityHonestyNote: Hashable, Sendable {
    case spotOnly
    case flowsUnadjusted
    case restatedFrom(String)
    case pricedOn(String)
    case conversionWithheld(Int)
    case drawdownConverted

    /// Catalog key of the note's localized template.
    var key: String {
        switch self {
        case .spotOnly: return "positions.timeline.equity.honesty.spotOnly"
        case .flowsUnadjusted: return "positions.timeline.equity.honesty.flowsUnadjusted"
        case .restatedFrom: return "positions.timeline.equity.honesty.restatedFrom"
        case .pricedOn: return "positions.timeline.equity.honesty.pricedOn"
        case .conversionWithheld: return "positions.timeline.equity.honesty.conversionWithheld"
        case .drawdownConverted: return "positions.timeline.equity.honesty.drawdownConverted"
        }
    }

    /// The note resolved in ``language``. Templates with a placeholder
    /// are formatted with ``locale`` so counts keep Western digits.
    func text(language: CatalogLanguage, locale: Locale) -> String {
        let template = LocaleStrings.localized(key, in: language)
        switch self {
        case .restatedFrom(let currency), .pricedOn(let currency):
            return String(format: template, locale: locale, currency)
        case .conversionWithheld(let minutes):
            return String(format: template, locale: locale, minutes)
        case .spotOnly, .flowsUnadjusted, .drawdownConverted:
            return template
        }
    }
}

/// Pure derivations for the equity, calculation-history and provenance
/// sections of the P&L timeline. Kept free of view state so the same
/// rules can be asserted directly in unit tests.
enum PnlTimelineDetails {

    /// The latest point that carries any equity-plane value (equity,
    /// cash, position value, or drawdown). Mirrors the web
    /// ``latestSampledPoint``: the trailing point can be entirely
    /// withheld while an earlier one still holds the last proven
    /// figures, and those must not be hidden behind "Withheld".
    static func latestSampledPoint(_ points: [PnlTimelinePointData]) -> PnlTimelinePointData? {
        return points.last { point in
            point.equity != nil || point.cash != nil || point.positionValue != nil || point.drawdown != nil
        }
    }

    /// The deepest drawdown across the loaded window, or ``nil`` when
    /// no point carries a proven drawdown.
    static func maxDrawdown(_ points: [PnlTimelinePointData]) -> Double? {
        return points.compactMap(\.drawdown).max()
    }

    /// The caveats that apply to the equity plane, in display order.
    /// Dropped-minute counts appear only when at least one minute was
    /// dropped, so a clean conversion shows no warning.
    static func honestyNotes(_ coverage: PnlEquityCoverageData) -> [PnlEquityHonestyNote] {
        var notes: [PnlEquityHonestyNote] = []
        if coverage.venueScope == "spot_only" {
            notes.append(.spotOnly)
        }
        if coverage.externalFlowsAdjusted == false {
            notes.append(.flowsUnadjusted)
        }
        if let convertedFrom = coverage.convertedFrom {
            notes.append(.restatedFrom(convertedFrom))
        }
        if let rateSource = coverage.conversionRateSource {
            notes.append(.pricedOn(rateSource))
        }
        if coverage.conversionWithheldMinutes > 0 {
            notes.append(.conversionWithheld(coverage.conversionWithheldMinutes))
        }
        if coverage.drawdownWithheldReason != nil {
            notes.append(.drawdownConverted)
        }
        return notes
    }

    /// Whether the drawdown carries the "not flow-adjusted" caveat.
    static func showsFlowsCaveat(_ coverage: PnlEquityCoverageData) -> Bool {
        return coverage.externalFlowsAdjusted == false
    }

    /// Verbatim sampling metadata: valuation basis, sampler version and
    /// the first and last sampled minutes, joined with `` · ``. Absent
    /// parts are skipped; ``nil`` when nothing is known.
    static func coverageBasisLine(
        _ coverage: PnlEquityCoverageData,
        formatDate: (Date) -> String
    ) -> String? {
        let parts = [
            coverage.valuationBasis,
            coverage.sampleCalcVersion,
            coverage.firstMinute.map(formatDate),
            coverage.lastMinute.map(formatDate),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Catalog key for the execution-history status.
    static func executionHistoryStatusKey(_ status: PnlExecutionHistoryStatus) -> String {
        return "positions.timeline.executionHistory.statuses.\(status.rawValue)"
    }

    /// Catalog key for an operator correction reason.
    static func correctionReasonKey(_ reason: PnlExecutionCorrectionReason) -> String {
        return "positions.timeline.executionHistory.reasons.\(reason.rawValue)"
    }

    /// Verbatim scope label for a correction: ``exchange #sequence``.
    static func correctionScopeLabel(_ correction: PnlExecutionCorrectionData) -> String {
        return "\(correction.exchange) #\(correction.scopeSequence)"
    }

    /// Verbatim FX rate-source line:
    /// ``SOURCE → VALUATION · BASE/QUOTE@exchange``.
    static func rateSourceLabel(_ source: PnlFxRateSourceData) -> String {
        return "\(source.sourceCurrency) → \(source.valuationCurrency) · "
            + "\(source.baseCurrency)/\(source.quoteCurrency)@\(source.exchange)"
    }
}
