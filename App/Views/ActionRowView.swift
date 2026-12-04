import SwiftUI
import ZweiDomain

#if os(macOS)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

/// Compact row of folded emoji Reactions attached to a message, reply or Post.
struct ReactionPillsView: View {
    let emojis: [String]
    let alignment: HorizontalAlignment

    var body: some View {
        if !emojis.isEmpty {
            HStack(spacing: 4) {
                if alignment == .trailing { Spacer(minLength: 0) }
                ForEach(emojis, id: \.self) { emoji in
                    Text(emoji)
                        .font(.caption)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(ZweiTheme.surface, in: Capsule())
                        .overlay(Capsule().stroke(ZweiTheme.border, lineWidth: 1))
                }
                if alignment == .leading { Spacer(minLength: 0) }
            }
        }
    }
}

/// The action row under each message, reply and Post (§8 Chat 3): React, Copy, Show in Memory, Forget…,
/// and on Zwei's replies the Brain dot.
struct ActionRowView: View {
    let entry: SourceEntry
    let alignment: HorizontalAlignment
    let onReact: (String) -> Void
    let onShowInLibrary: () -> Void
    /// Opens the Forget preview for this entry. When `nil`, the slot stays reserved.
    var onForget: (() -> Void)? = nil
    /// Opens the Turn's calls sheet from the Brain dot's pop-up.
    var showCalls: (EntryID) -> Void = { _ in }
    @Binding var isPopoverOpen: Bool

    @State private var showingReactionPicker = false
    @State private var showingBrainPopover = false
    @State private var didCopy = false

    private static let quickReactions = ["👍", "❤️", "🎉", "👀", "😂", "🙏", "🔥", "✅"]

    var body: some View {
        HStack(spacing: 4) {
            if alignment == .trailing { Spacer(minLength: 0) }

            // 1. React
            Button {
                showingReactionPicker.toggle()
            } label: {
                actionIcon("face.smiling")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("React")
            .help("React")
            .popover(isPresented: $showingReactionPicker, arrowEdge: .bottom) {
                HStack(spacing: 6) {
                    ForEach(Self.quickReactions, id: \.self) { emoji in
                        Button {
                            onReact(emoji)
                            showingReactionPicker = false
                        } label: {
                            Text(emoji)
                                .font(.title3)
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("React with \(emoji)")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .presentationCompactAdaptation(.popover)
            }

            // 2. Copy
            Button {
                copyToPasteboard(entry.text)
                didCopy = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    didCopy = false
                }
            } label: {
                actionIcon(didCopy ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(didCopy ? AnyShapeStyle(ZweiTheme.green) : AnyShapeStyle(.tertiary))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy")
            .help("Copy")

            // 3. Show in Memory
            Button(action: onShowInLibrary) {
                actionIcon("books.vertical")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show in Memory")
            .help("Show in Memory")

            // 4. Forget… slot
            Button {
                onForget?()
            } label: {
                actionIcon("trash")
            }
            .buttonStyle(.plain)
            .disabled(onForget == nil)
            .opacity(onForget == nil ? 0.45 : 1)
            .accessibilityLabel("Forget…")
            .help("Forget…")

            // 5. Brain dot (on Zwei's replies only)
            if entry.kind == .reply, let brain = entry.author?.brain {
                BrainDotButton(
                    brain: brain,
                    model: entry.author?.model,
                    writtenAt: entry.writtenAt,
                    metadata: entry.turn,
                    turnID: entry.target,
                    showCalls: showCalls,
                    isPresented: $showingBrainPopover
                )
            }

            if alignment == .leading { Spacer(minLength: 0) }
        }
        .onChange(of: showingReactionPicker) { syncPopoverState() }
        .onChange(of: showingBrainPopover) { syncPopoverState() }
    }

    private func syncPopoverState() {
        isPopoverOpen = showingReactionPicker || showingBrainPopover
    }

    private func actionIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.tertiary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
    }

    private func copyToPasteboard(_ text: String) {
        #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
            UIPasteboard.general.string = text
        #endif
    }
}

/// Coloured Brain dot under each reply; tapping or clicking opens a pop-up with the Brain, origin, time, tokens,
/// estimated cost and "Show calls". A Private reply also names the on-device model that wrote it.
struct BrainDotButton: View {
    let brain: Brain
    /// The reply author's model id; shown for Private, whose model differs per device.
    var model: String? = nil
    let writtenAt: Date
    let metadata: TurnMetadata?
    let turnID: EntryID?
    let showCalls: (EntryID) -> Void
    @Binding var isPresented: Bool

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Circle()
                .fill(ZweiTheme.brainColor(brain))
                .frame(width: 8, height: 8)
                .opacity(0.55)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .help(accessibilityLabel)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(ZweiTheme.brainColor(brain))
                        .frame(width: 8, height: 8)
                    Text(brain.displayName)
                        .font(.callout.weight(.semibold))
                    if let label = metadata?.origin.label {
                        Text(label)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ZweiTheme.canvas, in: Capsule())
                            .overlay(Capsule().stroke(ZweiTheme.border, lineWidth: 1))
                    }
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    if brain == .private, let model {
                        GridRow {
                            Text("Model")
                                .foregroundStyle(.secondary)
                            Text(model)
                                .lineLimit(2)
                        }
                    }
                    GridRow {
                        Text("Time")
                            .foregroundStyle(.secondary)
                        Text(timeText)
                    }
                    GridRow {
                        Text("Tokens")
                            .foregroundStyle(.secondary)
                        Text(tokensText)
                    }
                    GridRow {
                        Text("Estimated cost")
                            .foregroundStyle(.secondary)
                        Text(costText)
                            .monospacedDigit()
                    }
                    if let placement = metadata?.corePlacement {
                        GridRow {
                            Text("Core")
                                .foregroundStyle(.secondary)
                            Text(placement.shortLabel)
                        }
                    }
                }
                .font(.caption)

                if let turnID {
                    Divider()
                    Button {
                        isPresented = false
                        showCalls(turnID)
                    } label: {
                        Label("Show calls", systemImage: "list.bullet.rectangle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ZweiTheme.accent)
                }
            }
            .padding(12)
            .frame(minWidth: 210, alignment: .leading)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var accessibilityLabel: String {
        if let label = metadata?.origin.label {
            return "\(brain.displayName), \(label)"
        }
        return brain.displayName
    }

    private var timeText: String {
        let clock = writtenAt.formatted(date: .omitted, time: .shortened)
        guard let ms = metadata?.durationMs else { return clock }
        let duration = ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)
        return "\(clock) · \(duration)"
    }

    private var tokensText: String {
        guard let metadata, (metadata.inputTokens != nil || metadata.outputTokens != nil) else { return "—" }
        let input = (metadata.inputTokens ?? 0).formatted()
        let output = (metadata.outputTokens ?? 0).formatted()
        if let cached = metadata.cachedTokens, cached > 0 {
            return "\(input) in · \(output) out (\(cached.formatted()) cached)"
        }
        return "\(input) in · \(output) out"
    }

    private var costText: String {
        if let cost = metadata?.estimatedCostUSD {
            return SpendFormatter.estimatedUSD(cost)
        }
        guard let metadata, (metadata.inputTokens != nil || metadata.outputTokens != nil) else {
            return "—"
        }
        let estimated = GeminiPricing.estimateCostUSD(
            brain: brain,
            inputTokens: metadata.inputTokens ?? 0,
            outputTokens: metadata.outputTokens ?? 0,
            cachedTokens: metadata.cachedTokens ?? 0
        )
        return SpendFormatter.estimatedUSD(estimated)
    }
}
