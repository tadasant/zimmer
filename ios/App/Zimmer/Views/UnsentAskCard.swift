import SwiftUI
import ZimmerKit

/// The words of an *Ask Zimmer* shortcut run that started no session, over the board's Quick
/// Router bar: what was asked, why it did not go, and the two things to do about it. The newest
/// first; the next takes its place as each is dealt with. Never sent by itself: a run that got no
/// answer may have started its session, and only the person can tell.
struct UnsentAskCard: View {
    let unsent: UnsentAsks
    /// Asks whose words are in the bar's box: kept until they are sent, but not shown twice.
    let taken: [UUID]
    let use: (UnsentAsk) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var asks: [UnsentAsk] = []

    var body: some View {
        // A container that is always there, so the reads below run with nothing to show.
        VStack(spacing: 0) {
            if let ask = waiting.first { card(ask).padding(.bottom, 8) }
        }
        // Again while the board is up: a run iOS ended shows only once it is surely over, and an
        // answer that came late takes its words away.
        .task(id: scenePhase) {
            while scenePhase == .active, !Task.isCancelled {
                read()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .zimmerAskUnsent).receive(on: RunLoop.main)) { _ in read() }
    }

    private func card(_ ask: UnsentAsk) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(waiting.count > 1 ? "Not sent from your shortcut (\(waiting.count))" : "Not sent from your shortcut")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.danger)
                Spacer()
                Text(ask.askedAt, style: .relative)
                    .font(.caption)
                    .foregroundStyle(Theme.inkMute)
            }
            Text(verbatim: ask.words)
                .font(.subheadline)
                .foregroundStyle(Theme.ink)
                .lineLimit(3)
                .accessibilityIdentifier("unsent.words")
            if let reason = ask.reason {
                Text(verbatim: reason)
                    .font(.caption)
                    .foregroundStyle(Theme.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 20) {
                Button("Put in the box") {
                    use(ask)
                }
                .accessibilityIdentifier("unsent.use")
                Button("Discard", role: .destructive) {
                    unsent.remove(ask.id)
                    read()
                }
                .accessibilityIdentifier("unsent.discard")
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.borderless)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .themeCard(radius: Theme.smallRadius)
    }

    private var waiting: [UnsentAsk] { asks.filter { !taken.contains($0.id) } }

    private func read() {
        asks = unsent.toShow()
    }
}
