import SwiftUI

/// The numbers under a question about cloud helpers: what a yes will cover. They start at what
/// was asked for, and only the user moves them.
struct SwarmTermsView: View {
    let offer: SwarmOffer
    @State private var terms: SwarmTerms

    init(offer: SwarmOffer) {
        self.offer = offer
        _terms = State(initialValue: offer.terms)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            row("Helpers", "\(terms.helpers)") {
                Stepper("Helpers", value: $terms.helpers, in: 1...SwarmTerms.mostHelpers)
            }
            if offer.mostBoxes > 1 {
                row("Boxes at most", "\(terms.boxes)") {
                    Stepper("Boxes at most", value: $terms.boxes, in: 1...offer.mostBoxes)
                }
            }
            row("Dollars at most", CloudSettings.dollars(terms.dollars)) {
                Stepper("Dollars at most", onIncrement: { move(1) }, onDecrement: { move(-1) })
            }
        }
        .font(Typeface.body)
        .onChange(of: terms) { offer.terms = terms }
    }

    private func row(_ name: String, _ value: String, @ViewBuilder stepper: () -> some View) -> some View {
        HStack(spacing: Space.s) {
            Text(name)
            Spacer(minLength: Space.l)
            Text(value).monospacedDigit()
            stepper().labelsHidden()
        }
        .accessibilityElement(children: .contain)
    }

    /// In quarters of a dollar, from wherever it starts.
    private func move(_ steps: Double) {
        let step = SwarmTerms.dollarStep
        let next = steps > 0 ? (terms.dollars / step + 0.001).rounded(.down) * step + step : (terms.dollars / step - 0.001).rounded(.up) * step - step
        terms.dollars = SwarmTerms(helpers: 1, boxes: 1, dollars: next).within(boxes: 1, dollars: offer.mostDollars).dollars
    }
}
