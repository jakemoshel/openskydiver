import AppKit
import SkydriftClient
import SwiftUI

/// Tasks by day; each action with its six clocks (See, Send, Think, Act, App, Check).
struct HistoryView: View {
    @ObservedObject var state: AppState
    @State private var selection: String?
    @State private var query = ""

    private var filtered: [TaskRecord] {
        query.isEmpty ? state.tasks : state.tasks.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    struct DayBounds {
        let todayStart: Date
        let tomorrowStart: Date
        let yesterdayStart: Date

        init(now: Date = Date(), calendar: Calendar = .current) {
            let today = calendar.startOfDay(for: now)
            self.todayStart = today
            self.tomorrowStart = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)
            self.yesterdayStart = calendar.date(byAdding: .day, value: -1, to: today) ?? today.addingTimeInterval(-86_400)
        }

        func label(for date: Date) -> String {
            if date >= todayStart && date < tomorrowStart { return "Today" }
            if date >= yesterdayStart && date < todayStart { return "Yesterday" }
            return "Earlier"
        }
    }

    static func groupByDay(_ tasks: [TaskRecord], now: Date = Date(), calendar: Calendar = .current) -> [(String, [TaskRecord])] {
        let bounds = DayBounds(now: now, calendar: calendar)
        var today: [TaskRecord] = []
        var yesterday: [TaskRecord] = []
        var earlier: [TaskRecord] = []
        for task in tasks {
            let d = task.started
            if d >= bounds.todayStart && d < bounds.tomorrowStart {
                today.append(task)
            } else if d >= bounds.yesterdayStart && d < bounds.todayStart {
                yesterday.append(task)
            } else {
                earlier.append(task)
            }
        }
        var result: [(String, [TaskRecord])] = []
        if !today.isEmpty { result.append(("Today", today)) }
        if !yesterday.isEmpty { result.append(("Yesterday", yesterday)) }
        if !earlier.isEmpty { result.append(("Earlier", earlier)) }
        return result
    }

    private static func day(_ date: Date) -> String {
        DayBounds().label(for: date)
    }

    private var groups: [(String, [TaskRecord])] {
        Self.groupByDay(filtered)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(groups, id: \.0) { day, tasks in
                    Section(day) { ForEach(tasks) { row($0).tag($0.id) } }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Sky.raised)
            .searchable(text: $query, placement: .sidebar, prompt: "Search tasks")
            .navigationTitle("Tasks")
            .navigationSplitViewColumnWidth(min: 200, ideal: 250)
        } detail: {
            if let task = filtered.first(where: { $0.id == selection }) ?? filtered.first {
                detail(task)
            } else {
                ContentUnavailableView(query.isEmpty ? "No tasks yet" : "No matching tasks",
                                       systemImage: query.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Sky.panel)
            }
        }
        .tint(Sky.live)
        .frame(width: 780, height: 520)
    }

    private func row(_ t: TaskRecord) -> some View {
        HStack(spacing: Sky.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).font(Sky.body).lineLimit(1)
                Text("\(t.started.formatted(date: .omitted, time: .shortened)), \(t.state)").font(Sky.small).foregroundStyle(Sky.ink2)
            }
            Spacer()
            if let s = t.duration { Text(Self.seconds(s)).font(Sky.data).foregroundStyle(Sky.ink2) }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private static func seconds(_ s: Double) -> String { String(format: s < 10 ? "%.1f s" : "%.0f s", s) }

    private func detail(_ t: TaskRecord) -> some View {
        let longest = max(1, t.steps.map(\.totalMs).max() ?? 1)
        return ScrollView {
            VStack(alignment: .leading, spacing: Sky.Space.m) {
                HStack {
                    Label(t.state.capitalized, systemImage: t.state == "done" ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(Sky.live).font(Sky.strong)
                    Spacer()
                    Text(t.mode.capitalized).font(Sky.data).foregroundStyle(Sky.ink2)
                }
                Text(t.title).font(Sky.title).foregroundStyle(Sky.ink).accessibilityAddTraits(.isHeader)
                Text("\(Self.day(t.started)) \(t.started.formatted(date: .omitted, time: .shortened)), \(t.steps.count) actions\(t.duration.map { ", " + Self.seconds($0) } ?? "")")
                    .font(Sky.small).foregroundStyle(Sky.ink2)
                if !t.notes.isEmpty { Text(t.notes.joined(separator: " ")).font(Sky.body).foregroundStyle(Sky.ink).textSelection(.enabled) }
                if !t.steps.isEmpty {
                    HStack {
                        Text("Actions").font(Sky.strong).accessibilityAddTraits(.isHeader)
                        Spacer()
                        CopyButton(text: t.steps.map { "\($0.line)\t\(String(format: "%.0f ms", $0.totalMs))" }.joined(separator: "\n"), title: "Copy log")
                            .buttonStyle(SkyButton())
                    }
                    VStack(spacing: 0) {
                        ForEach(t.steps) { step in
                            if step.id != t.steps.first?.id { Hairline() }
                            StepRow(step: step, longest: longest)
                                .padding(.horizontal, Sky.Space.m)
                        }
                    }
                    .skyCard()
                }
            }
            .padding(Sky.Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Sky.panel)
    }
}

private struct StepRow: View {
    static let clocks = ["See", "Send", "Think", "Act", "App", "Check"]
    private static let width: CGFloat = 180
    let step: Step
    let longest: Double

    private var clockText: String { zip(Self.clocks, step.clocks).map { "\($0) \(Int($1)) ms" }.joined(separator: ", ") }

    var body: some View {
        HStack(spacing: Sky.Space.m) {
            Image(systemName: step.ok ? "checkmark" : "xmark").font(Sky.small).foregroundStyle(step.ok ? Sky.live : Sky.ink).frame(width: Sky.Space.m)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.text).font(Sky.body).foregroundStyle(Sky.ink).lineLimit(1)
                Text(step.line).font(Sky.small.monospaced()).foregroundStyle(Sky.ink2).lineLimit(1)
            }
            Spacer(minLength: 0)
            // One Line per action, broken where one clock ends and the next begins.
            HStack(spacing: 1.5) {
                ForEach(Array(step.clocks.enumerated()), id: \.offset) { i, ms in
                    if ms > 0 { Rectangle().fill(i == 2 ? Sky.live : Sky.ink2).frame(width: max(1, ms / longest * Self.width), height: Sky.lineWidth) }
                }
            }
            .frame(width: Self.width, alignment: .leading)
            Text("\(Int(step.totalMs)) ms").font(Sky.data).foregroundStyle(Sky.ink).frame(width: 60, alignment: .trailing)
        }
        .padding(.vertical, Sky.Space.s)
        .help(clockText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(step.text), \(step.ok ? "done" : "failed"). \(clockText)")
    }
}
