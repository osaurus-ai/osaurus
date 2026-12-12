import Foundation
import Testing

@testable import OsaurusCore

/// The credits display contract: 1 credit = 100 micro-USD ($1 = 10,000
/// credits). Micro-USD stays the wire/arithmetic unit; these formatters are
/// the only place credits exist.
@Suite
struct OsaurusRouterCreditsFormattingTests {
    @Test func wholeBalancesGroupThousands() {
        #expect(OsaurusRouter.formatMicroAsCredits("7250000") == "72,500 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("7000000") == "70,000 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("5000000") == "50,000 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("1234500") == "12,345 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("100000000000") == "1,000,000,000 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("12500") == "125 credits")
    }

    /// Balances predating the credit system can carry sub-credit residue,
    /// rendered as two decimals per the router integration guide.
    @Test func subCreditResidueRendersTwoDecimals() {
        #expect(OsaurusRouter.formatMicroAsCredits("7250037") == "72,500.37 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("150") == "1.50 credits")
    }

    @Test func singularCreditUsesSingularUnit() {
        #expect(OsaurusRouter.formatMicroAsCredits("100") == "1 credit")
    }

    /// Tiny legacy charges below one credit must not collapse to zero.
    @Test func nonZeroBelowOneCreditRendersLessThanOne() {
        #expect(OsaurusRouter.formatMicroAsCredits("99") == "<1 credit")
        #expect(OsaurusRouter.formatMicroAsCredits("1") == "<1 credit")
        #expect(OsaurusRouter.formatMicroAsCredits("-99") == "-<1 credit")
    }

    @Test func signIsPreservedForActivityRows() {
        #expect(OsaurusRouter.formatMicroAsCredits("-5000000") == "-50,000 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("+5000000") == "50,000 credits")
    }

    @Test func zeroAndGarbageRenderZeroCredits() {
        #expect(OsaurusRouter.formatMicroAsCredits("0") == "0 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("") == "0 credits")
        #expect(OsaurusRouter.formatMicroAsCredits("not-a-number") == "0 credits")
        #expect(OsaurusRouter.formatMicroAsCredits(" 200 ") == "2 credits")
    }

    /// Hero displays show the bare figure (unit renders separately as a
    /// caption) and drop sub-credit residue.
    @Test func heroValueDropsUnitAndResidue() {
        #expect(OsaurusRouter.formatMicroAsCreditsValue("21208579") == "212,085")
        #expect(OsaurusRouter.formatMicroAsCreditsValue("7250037") == "72,500")
        #expect(OsaurusRouter.formatMicroAsCreditsValue("100") == "1")
        #expect(OsaurusRouter.formatMicroAsCreditsValue("99") == "<1")
        #expect(OsaurusRouter.formatMicroAsCreditsValue("0") == "0")
        #expect(OsaurusRouter.formatMicroAsCreditsValue("-5000000") == "-50,000")
    }

    /// The composer chip abbreviates from 10,000 credits up so six-figure
    /// balances never truncate.
    @Test func compactBalanceAbbreviatesLargeAmounts() {
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("999900") == "9,999 credits")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("1000000") == "10K credits")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("5000000") == "50K credits")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("21208579") == "212.1K credits")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("125000000") == "1.25M credits")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("100000000000") == "1000M credits")
        // 999,950 credits would round to "1000.0K"; it promotes to the M tier.
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("99995000") == "1M credits")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("150") == "1 credit")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("50") == "<1 credit")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("0") == "0 credits")
        #expect(OsaurusRouter.formatMicroAsCreditsCompact("-21208579") == "-212.1K credits")
    }

    /// Cloud media costs only exist as USD doubles; they convert through
    /// micro-USD to the same credits display.
    @Test func usdDoubleConvertsToCredits() {
        #expect(OsaurusRouter.formatUSDAsCredits(5.0) == "50,000 credits")
        #expect(OsaurusRouter.formatUSDAsCredits(0.04) == "400 credits")
        #expect(OsaurusRouter.formatUSDAsCredits(0.0001) == "1 credit")
        #expect(OsaurusRouter.formatUSDAsCredits(0) == "0 credits")
        #expect(OsaurusRouter.formatUSDAsCredits(-1.0) == "-10,000 credits")
        #expect(OsaurusRouter.formatUSDAsCredits(.nan) == "0 credits")
        #expect(OsaurusRouter.formatUSDAsCredits(.infinity) == "0 credits")
    }

    /// Token rates arrive as micro-USD per million tokens; the picker shows
    /// credits per million tokens ($0.29/M = 290,000 micro = 2,900 credits).
    @Test func tokenRatesRenderAsCreditsPerMillionTokens() {
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 290_000) == "2.9K")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 290_000, compact: false) == "2,900")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 15_000_000) == "150K")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 1_150_000) == "11.5K")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 125_000_000) == "1.25M")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 99_995_000) == "1M")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 28_800) == "288")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 2_880) == "29")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 250) == "2.5")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 200) == "2")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 5) == "<0.1")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: 0) == "0")
        #expect(OsaurusRouter.formatCreditsPerMTok(micro: -10) == "0")
    }

    @Test func pickerItemsLabelTokenPricingOnlyWhenPriced() {
        let priced = ModelPickerItem(
            id: "osaurus/model", displayName: "model",
            source: .remote(providerName: "Osaurus", providerId: RemoteProviderManager.osaurusRouterProviderId),
            inputPriceMicroPerMTok: 290_000, outputPriceMicroPerMTok: 1_150_000
        )
        #expect(priced.tokenPriceSummary == "2.9K / 11.5K")
        #expect(priced.tokenPriceHelp == "Input 2,900 credits ($0.29) · Output 11,500 credits ($1.15) per 1M tokens")
        let local = ModelPickerItem(id: "local/model", displayName: "model", source: .local)
        #expect(local.tokenPriceSummary == nil)
        #expect(local.tokenPriceHelp == nil)
    }

    /// Credits prices carry their dollar equivalent; sub-cent rates never read as free.
    @Test func tokenRatesRenderTheirDollarEquivalent() {
        #expect(OsaurusRouter.formatUSDPerMTok(micro: 350_000) == "$0.35")
        #expect(OsaurusRouter.formatUSDPerMTok(micro: 13_800_000) == "$13.80")
        #expect(OsaurusRouter.formatUSDPerMTok(micro: 5_000) == "<$0.01")
        #expect(OsaurusRouter.formatUSDPerMTok(micro: 0) == "$0.00")
        #expect(OsaurusRouter.formatUSDEquivalent(0.04) == "$0.04")
    }

    /// The dollar formatter stays byte-for-byte unchanged for the Stripe
    /// top-up flow, the one place real money is displayed.
    @Test func dollarFormatterUnchangedForTopUpFlow() {
        #expect(OsaurusRouter.formatMicroUSD("7250000") == "$7.25")
        #expect(OsaurusRouter.formatMicroUSD("5000000") == "$5.00")
        #expect(OsaurusRouter.formatMicroUSD("-1230000") == "-$1.23")
    }
}
