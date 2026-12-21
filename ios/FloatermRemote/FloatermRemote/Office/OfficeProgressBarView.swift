import SwiftUI

/// Office top bar: one row per project — name, bar, pct% — scrolling sideways. Nothing when there are
/// no projects (old office.json, feature not set up, or every entry unusable).
struct OfficeProjectsBar: View {
    let projects: [OfficeProject]

    var body: some View {
        if !projects.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(projects.prefix(OfficeProgress.maxProjects).enumerated()), id: \.offset) { _, project in
                        HStack(spacing: 6) {
                            Text(verbatim: project.name)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            OfficeProgressTrack(fraction: project.fraction)
                                .frame(width: 60)
                            Text(verbatim: project.pctText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: "\(project.name) \(project.pctText)"))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(.bar)
        }
    }
}

/// A thin rounded progress track, filled to `fraction` (0…1).
struct OfficeProgressTrack: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.systemGray5))
                Capsule().fill(Color.accentColor)
                    .frame(width: geometry.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: 6)
    }
}
