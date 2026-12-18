// ABOUTME: Activity & Jobs section of the orb controls (mockups/hermes-v003.html drawer): running and recent Hermes
// ABOUTME: background jobs with live progress, inline Steer (job.steer), one-click Cancel (job.cancel) and artifact chips.

import OpenDiveCore
import SwiftUI

/// Header toggle with a running-job count badge.
struct JobsIcon: View {
    let count: Int
    let active: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 11.5))
                    .foregroundStyle(active || hovering ? Theme.textPrimary : Theme.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(active ? Theme.surface3 : (hovering ? Color.white.opacity(0.08) : .clear)))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .frame(minWidth: 12, minHeight: 12)
                        .background(Circle().fill(LinearGradient(colors: [Theme.ok, Theme.hermesGold],
                                                                 startPoint: .topLeading, endPoint: .bottomTrailing)))
                        .offset(x: 3, y: -2)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(count > 0 ? "Activity & Jobs · \(count) running" : "Activity & Jobs")
    }
}

struct JobsDrawer: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Theme.hairline)
            if model.jobs.jobs.isEmpty {
                Text(emptyText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(model.jobs.jobs) { job in JobRow(model: model, job: job) }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 260)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.03)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("Activity & Jobs").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.textPrimary)
            if let summary = model.jobs.latestStatusSummary {
                Text(summary).font(.system(size: 11)).foregroundStyle(Theme.textMuted).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if !model.jobs.recent.isEmpty {
                Button("Clear") { model.clearCompletedJobs() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .help("Remove finished jobs from this list")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
    }

    private var emptyText: String {
        if !model.hermesBridge { return "Background jobs need a v1.4 daemon with the Hermes bridge." }
        if !model.settings.hermesEnabled { return "Hermes background jobs are off (Settings › Hermes & presence)." }
        return "No background jobs. Ask for research or a long task and Hermes runs it here while you keep working."
    }
}

private struct JobRow: View {
    @ObservedObject var model: AppModel
    let job: BackgroundJob
    @State private var steerDraft = ""
    @State private var steering = false
    @FocusState private var steerFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                JobStatusDot(status: job.status)
                Text(job.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Text(statusLabel).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(statusTint)
            }
            if let source = sourceLabel {
                Text(source).font(.system(size: 10.5)).foregroundStyle(Theme.textMuted)
            }
            if job.isActive {
                JobProgressBar(fraction: job.fraction)
            }
            if let line = detailLine {
                Text(line)
                    .font(.system(size: 11.5))
                    .foregroundStyle(job.status == .failed ? Theme.dangerText : Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let steer = job.lastSteer, job.isActive {
                (Text("Steered  ").foregroundColor(Theme.textMuted) + Text("\u{201C}\(steer)\u{201D}").foregroundColor(Theme.textSecondary))
                    .font(.system(size: 11))
                    .lineLimit(2)
            }
            if !job.artifactPaths.isEmpty { artifacts }
            if job.isActive { actions }
            if steering, job.steerable { steerField }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface1.opacity(job.isActive ? 0.9 : 0.55)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(job.isActive ? Theme.ok.opacity(0.22) : Theme.hairline, lineWidth: 1))
        .animation(Theme.quick, value: steering)
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if job.steerable {
                Button {
                    steering.toggle()
                    steerFocused = steering
                } label: {
                    Label("Steer", systemImage: "arrow.triangle.turn.up.right.diamond").font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.graphite(steering ? .accent : .standard, height: 24))
                .help("Send a follow-up instruction to this job without starting a new run")
            }
            Spacer(minLength: 0)
            if job.cancelRequested {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text("Cancelling…").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            } else if job.cancellable {
                Button { model.cancelJob(job.id) } label: {
                    Label("Cancel", systemImage: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.dangerText)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Capsule().fill(Theme.dangerSoft))
                        .overlay(Capsule().strokeBorder(Theme.dangerText.opacity(0.25), lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Cancel this background job (job.cancel)")
            }
        }
    }

    private var steerField: some View {
        HStack(spacing: 6) {
            TextField("", text: $steerDraft, prompt: Text("e.g. only docks under $300 with 140W PD").foregroundColor(Theme.textMuted))
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textPrimary)
                .focused($steerFocused)
                .onSubmit(sendSteer)
            Button(action: sendSteer) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(steerDraft.isEmpty ? Theme.textMuted : Color.black)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(steerDraft.isEmpty ? Color.white.opacity(0.06) : Theme.ok))
            }
            .buttonStyle(.plain)
            .disabled(steerDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            .help("Send (Return)")
        }
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .frame(height: 28)
        .background(Capsule().fill(Color.white.opacity(0.05)))
        .overlay(Capsule().strokeBorder(steerFocused ? Theme.ok.opacity(0.5) : Theme.hairline, lineWidth: 1))
    }

    private var artifacts: some View {
        // Wrapping is not needed for the typical 1–3 files; long names truncate in the middle.
        VStack(alignment: .leading, spacing: 4) {
            ForEach(job.artifactPaths, id: \.self) { path in
                Button { model.revealArtifact(path) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text").font(.system(size: 10))
                        Text((path as NSString).lastPathComponent).font(.system(size: 11, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(Theme.actText)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Capsule().fill(Theme.actSoft))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Reveal in Finder · \((path as NSString).abbreviatingWithTildeInPath)")
            }
        }
    }

    private func sendSteer() {
        guard model.steerJob(job.id, instruction: steerDraft) else { return }
        steerDraft = ""
        steering = false
    }

    private var detailLine: String? {
        switch job.status {
        case .completed: return job.summary ?? job.detail
        case .failed: return job.error ?? job.detail ?? "The job failed."
        case .cancelled: return job.detail ?? "Cancelled."
        default: return job.detail
        }
    }

    private var sourceLabel: String? {
        switch job.source {
        case .hermesCron: return "Hermes cron · autonomous"
        case .hermesCli: return "From Hermes CLI"
        case .hermesWebui: return "From Hermes WebUI"
        case .opendive, nil: return nil
        }
    }

    private var statusLabel: String {
        switch job.status {
        case .queued: return "queued"
        case .running: return "running"
        case .progress: return job.progressPct.map { "\(Int($0.rounded()))%" } ?? "working"
        case .steering: return "steering"
        case .needsInput: return "needs you"
        case .completed: return "done"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    private var statusTint: Color {
        switch job.status {
        case .completed: return Theme.ok
        case .failed: return Theme.dangerText
        case .cancelled: return Theme.textMuted
        case .needsInput: return Theme.guideText
        default: return Theme.hermesGold
        }
    }
}

private struct JobStatusDot: View {
    let status: JobStatus

    var body: some View {
        let color: Color = switch status {
        case .completed: Theme.ok
        case .failed: Theme.danger
        case .cancelled: Theme.textMuted
        case .needsInput: Theme.guide
        default: Theme.hermesGold
        }
        Circle().fill(color).frame(width: 7, height: 7)
            .shadow(color: color.opacity(status.isTerminal ? 0 : 0.8), radius: 3)
    }
}

/// Emerald → gold bar; indeterminate work shows a travelling highlight.
private struct JobProgressBar: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.07))
                if let fraction {
                    Capsule()
                        .fill(LinearGradient(colors: [Theme.ok, Theme.hermesGold], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(4, geo.size.width * fraction))
                        .animation(Theme.ease, value: fraction)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                        let t = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        Capsule()
                            .fill(LinearGradient(colors: [Theme.ok.opacity(0), Theme.ok, Theme.hermesGold, Theme.hermesGold.opacity(0)],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(width: geo.size.width * 0.35)
                            .offset(x: (geo.size.width * 1.35) * t - geo.size.width * 0.35)
                    }
                    .clipShape(Capsule())
                }
            }
        }
        .frame(height: 4)
    }
}
