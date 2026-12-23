import Foundation

/// Pure parser for the shared Grok / Cursor plan.
///
/// Follows the rules behind `grok usage`, so the card matches what the CLI
/// prints: one included-usage limit (weekly or monthly, depending on the plan)
/// plus pay-as-you-go spend. Inputs are the JSON bodies of three
/// `aiserver.v1.DashboardService` calls:
/// - `GetCurrentPeriodUsage` (required)
/// - `GetPlanInfo` — plan name, period, weekly reset
/// - `GetHardLimit` — pay-as-you-go cap
///
/// Protobuf JSON encodes int64 as strings and omits zero values, so numbers go
/// through `JSONNumber` and a missing field is not an error.
public enum CursorUsageParser {
    public static let payAsYouGoName = "Pay-as-you-go"

    /// `GetHardLimit` reports "no cap" as Int32.max dollars.
    private static let unlimitedHardLimitDollars: Double = 2_147_483_647

    public static func parse(usage: Data, plan: Data?, hardLimit: Data?) throws -> [UsageGroup] {
        guard let usage = object(usage) else {
            throw ServiceError.parseError("Invalid JSON from Cursor usage")
        }
        let plan = plan.flatMap(object)?["planInfo"] as? [String: Any]
        let hardLimit = hardLimit.flatMap(object)
        let spend = usage["spendLimitUsage"] as? [String: Any]
        let cycleEnd = date(ms: usage["billingCycleEnd"]) ?? date(ms: plan?["billingCycleEnd"])

        var limits = [includedLimit(usage["planUsage"] as? [String: Any], plan: plan, cycleEnd: cycleEnd)]
        if let row = payAsYouGoLimit(spend, hardLimit: hardLimit) {
            limits.append(row)
        }
        if let row = teamSpendLimit(spend) {
            limits.append(row)
        }

        let name = (plan?["planName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return [UsageGroup(name: name.map { "\($0) plan" } ?? "Plan", limits: limits)]
    }

    // MARK: - Rows

    private static func includedLimit(
        _ planUsage: [String: Any]?,
        plan: [String: Any]?,
        cycleEnd: Date?
    ) -> UsageLimit {
        let window = TimeFormatter.windowType(fromPeriodType: plan?["includedUsagePeriod"] as? String)
        let name: String
        var resetAt = cycleEnd
        switch window {
        case .weekly:
            name = "Weekly limit"
            resetAt = date(ms: plan?["includedUsageResetsAt"]) ?? cycleEnd
        case .monthly:
            name = "Monthly limit"
        default:
            name = "Included usage"
        }

        guard let percent = includedPercent(planUsage) else {
            return UsageLimit(
                name: name,
                percentUsed: 0,
                detail: "No usage data available",
                windowType: window,
                percentDisplay: .none
            )
        }
        return UsageLimit(
            name: name,
            percentUsed: min(max(percent / 100, 0), 1),
            resetAt: resetAt,
            windowType: window,
            percentDisplay: .used
        )
    }

    private static func includedPercent(_ planUsage: [String: Any]?) -> Double? {
        guard let planUsage else { return nil }
        if let total = JSONNumber.double(from: planUsage["totalPercentUsed"]) { return total }
        guard let limit = JSONNumber.double(from: planUsage["limit"]), limit > 0 else { return nil }
        return (JSONNumber.double(from: planUsage["includedSpend"]) ?? 0) / limit * 100
    }

    private enum SpendCap {
        case fixed(cents: Double)
        case noPersonalLimit
        case unlimited
        case disabled
        case unknown
    }

    private static func payAsYouGoLimit(
        _ spend: [String: Any]?,
        hardLimit: [String: Any]?
    ) -> UsageLimit? {
        let used = JSONNumber.double(from: spend?["individualUsed"]) ?? 0

        let detail: String
        switch spendCap(spend, hardLimit: hardLimit) {
        case .fixed(let cap):
            return UsageLimit(
                name: payAsYouGoName,
                percentUsed: min(used / cap, 1),
                detail: "\(formatCents(used)) / \(formatCents(cap))",
                windowType: .monthly,
                percentDisplay: .used
            )
        case .noPersonalLimit: detail = "\(formatCents(used)) · no personal limit"
        case .unlimited: detail = "\(formatCents(used)) · unlimited"
        case .disabled, .unknown:
            // Spend can outlive the setting (turned off mid-cycle).
            guard used > 0 else { return nil }
            detail = formatCents(used)
        }
        return UsageLimit(
            name: payAsYouGoName,
            percentUsed: 0,
            detail: detail,
            windowType: .monthly,
            percentDisplay: .none
        )
    }

    private static func spendCap(_ spend: [String: Any]?, hardLimit: [String: Any]?) -> SpendCap {
        let individual = JSONNumber.double(from: spend?["individualLimit"])
            .map { $0 > 0 ? SpendCap.fixed(cents: $0) : .disabled }
        let blocked = hardLimit?["noUsageBasedAllowed"] as? Bool ?? false
        let hardDollars = JSONNumber.double(from: hardLimit?["hardLimit"]) ?? 0

        if isTeam(spend) {
            // For a team the hard limit is the shared cap, not this user's.
            if let individual { return individual }
            if hardLimit != nil { return blocked || hardDollars <= 0 ? .disabled : .noPersonalLimit }
            let pooled = JSONNumber.double(from: spend?["pooledLimit"]) ?? 0
            return pooled > 0 ? .noPersonalLimit : .unknown
        }

        guard hardLimit != nil else { return individual ?? .unknown }
        if blocked || hardDollars <= 0 { return .disabled }
        if hardDollars >= unlimitedHardLimitDollars { return .unlimited }
        return .fixed(cents: hardDollars * 100)
    }

    /// Everyone's pay-as-you-go spend against the shared team cap. The CLI
    /// leaves this out, but it is what stops a member with no personal limit.
    private static func teamSpendLimit(_ spend: [String: Any]?) -> UsageLimit? {
        guard isTeam(spend),
              let cap = JSONNumber.double(from: spend?["pooledLimit"]), cap > 0 else { return nil }
        let used = JSONNumber.double(from: spend?["pooledUsed"]) ?? 0
        return UsageLimit(
            name: "Team spend",
            percentUsed: min(used / cap, 1),
            detail: "\(formatCents(used)) / \(formatCents(cap))",
            windowType: .monthly,
            percentDisplay: .used
        )
    }

    // MARK: - Helpers

    private static func isTeam(_ spend: [String: Any]?) -> Bool {
        spend?["limitType"] as? String == "team"
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func date(ms value: Any?) -> Date? {
        guard let ms = JSONNumber.double(from: value), ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// 1000000 → "$10,000", 12345 → "$123.45"
    static func formatCents(_ cents: Double) -> String {
        let wholeDollars = cents.truncatingRemainder(dividingBy: 100) == 0
        return (cents / 100).formatted(
            .currency(code: "USD")
                .precision(.fractionLength(wholeDollars ? 0 : 2))
                .locale(Locale(identifier: "en_US"))
        )
    }
}
