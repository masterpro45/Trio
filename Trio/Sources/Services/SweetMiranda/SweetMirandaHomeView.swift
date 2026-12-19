import Charts
import LoopKit
import LoopKitUI
import SwiftUI
import Swinject

/// Sweet Miranda's home screen: the one she asked for.
///
/// It is a *skin*, not a second Trio. Every number on it is read from `Home.StateModel` —
/// the same state stock `HomeRootView` reads. The big button asks what she is eating first
/// (`SweetMiranda.EatView`), then opens Trio's own treatment screen with those carbs filled
/// in, the same way stock Home opens it (`showModal(for: .treatmentView)`), so carbs and
/// insulin go through Trio's real calculator and its real pump path. Nothing here computes a dose.
///
/// Stock `HomeRootView` is untouched; `SweetMirandaSkin.isEnabled` chooses between them in
/// `Screen.home`, so she can flip back to ordinary Trio at any time.
extension SweetMiranda {
    struct HomeView: BaseView {
        let resolver: Resolver

        @Environment(\.colorScheme) var colorScheme

        @State var state = Home.StateModel()
        @State private var showEat = false
        @State private var doseAfterEat = false
        @State private var showSettings = false
        @State private var showAlerts = false
        @State private var showSensor = false
        /// Activity Mode: Trio's own override preset, found by name.
        @State private var modePresets: [SweetMirandaMode: SMModePreset] = [:]
        @State private var confirmMode: SweetMirandaMode?
        /// Activity Mode's length wheel (15 min … 8 h); remembers her last pick.
        @State private var pickActivity = false
        @AppStorage("sweetMiranda.activity.lastMinutes") private var activityMinutes = 60
        @State private var modeMessage: String?
        @State private var modeBusy = false
        /// The mode button she is holding down (2 s starts it), and how far the fill has got.
        @State private var holdingMode: SweetMirandaMode?
        @State private var holdProgress: CGFloat = 0
        @ObservedObject private var dream = SweetMirandaDreamMode.shared
        private let dreamClock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
        /// Pod Keep Alive, re-read when she comes back to the screen (reading pump state each frame is wasteful).
        @State private var keepAliveLoopsWhenLocked: Bool?
        /// Alerts she closed with ✕. One comes back only after its problem went away and returned
        /// (next pod, next sensor…), so ✕ means "done, got it" for this time.
        @AppStorage("sweetMiranda.dismissedNudges") private var dismissedNudgesRaw = ""
        @ObservedObject private var foods = SweetMirandaFoodStore.shared
        /// Stock HomeRootView provides this to everything under it; Settings and Glucose Alarms
        /// read it from the environment and crash without it, so the skin provides its own.
        @State private var settingsSearchHighlight = SettingsSearchHighlight()

        @ObservedObject private var sensor = SweetMirandaSensorSession.shared

        var body: some View {
            ZStack {
                SweetMirandaPalette.ground.ignoresSafeArea()

                VStack(spacing: 0) {
                    header
                    if let run = SweetMirandaActivity.running(state.overrides) {
                        SweetMirandaActivityBanner(run: run)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 4)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    orbRow
                    if let nudge { nudgeBar(nudge) }
                    glucoseBlock
                    graphCard
                    statsRow
                    modesRow
                    Spacer(minLength: 8)
                    bottomBar
                }
            }
            .overlay {
                if SweetMirandaLuna.shared.isEnabled {
                    SweetMirandaLunaLayer(facts: lunaFacts)
                }
            }
            .onAppear {
                configureView()
                refreshDeviceFacts()
                scheduleChangeReminders()
            }
            .onChange(of: state.pumpExpiresAtDate) { _, _ in scheduleChangeReminders() }
            .onChange(of: state.cgmSensorExpiresAt) { _, _ in scheduleChangeReminders() }
            .preferredColorScheme(.dark)
            .sheet(isPresented: $showEat, onDismiss: openTreatmentsIfChosen) {
                SweetMiranda.EatView(
                    glucose: latest.map { Int($0.glucose) },
                    highLine: Int(truncating: state.highGlucose as NSNumber),
                    onDose: { meal in
                        SweetMirandaMealHandoff.put(meal)
                        doseAfterEat = true
                        showEat = false
                    },
                    onHome: { showEat = false }
                )
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack { Settings.RootView(resolver: resolver) }
            }
            .sheet(isPresented: $showAlerts) {
                NavigationStack { GlucoseAlerts.RootView(resolver: resolver) }
            }
            .sheet(isPresented: $showSensor) {
                NavigationStack { SweetMirandaSensorSessionView() }
            }
            // Trio's own pump screen (change pod, pod keep alive…), exactly as stock Home opens it.
            .sheet(isPresented: $state.shouldDisplayPumpSetupSheet, onDismiss: refreshDeviceFacts) {
                if let pumpManager = state.provider.apsManager.pumpManager {
                    PumpConfig.PumpSettingsView(
                        pumpManager: pumpManager,
                        bluetoothManager: state.provider.apsManager.bluetoothManager!,
                        completionDelegate: state,
                        setupDelegate: state
                    )
                } else if let pumpEntry = state.setupPumpEntry {
                    PumpConfig.PumpSetupView(
                        pumpEntry: pumpEntry,
                        pumpInitialSettings: state.pumpInitialSettings,
                        bluetoothManager: state.provider.apsManager.bluetoothManager!,
                        completionDelegate: state,
                        setupDelegate: state
                    )
                }
            }
            // Her Dexcom's own screen (change sensor / transmitter), exactly as stock Home opens it.
            .sheet(isPresented: $state.shouldDisplayCGMSetupSheet, onDismiss: refreshDeviceFacts) {
                switch state.cgmCurrent.type {
                case .nightscout,
                     .none,
                     .simulator,
                     .xdrip:
                    CGMSettings.CustomCGMOptionsView(
                        resolver: resolver,
                        state: state.cgmStateModel,
                        cgmCurrent: state.cgmCurrent,
                        deleteCGM: state.deleteCGM
                    )
                    .environment(settingsSearchHighlight)
                case .plugin:
                    if let fetchGlucoseManager = state.fetchGlucoseManager,
                       let cgmManager = fetchGlucoseManager.cgmManager,
                       state.cgmCurrent.type == fetchGlucoseManager.cgmGlucoseSourceType,
                       state.cgmCurrent.id == fetchGlucoseManager.cgmGlucosePluginId
                    {
                        CGMSettings.CGMSettingsView(
                            cgmManager: cgmManager,
                            bluetoothManager: state.provider.apsManager.bluetoothManager!,
                            unit: state.settingsManager.settings.units,
                            completionDelegate: state
                        )
                    } else {
                        CGMSettings.CGMSetupView(
                            CGMType: state.cgmCurrent,
                            bluetoothManager: state.provider.apsManager.bluetoothManager!,
                            unit: state.settingsManager.settings.units,
                            completionDelegate: state,
                            setupDelegate: state,
                            pluginCGMManager: state.pluginCGMManager
                        )
                    }
                }
            }
            // After the 2-second hold: how long? Activity = wheel (15-min steps to 8 h); Dream = short list.
            .sheet(isPresented: $pickActivity) {
                SweetMirandaActivityLengthPicker(
                    minutes: $activityMinutes,
                    summary: modeSummary(.activity),
                    onStart: { m in
                        pickActivity = false
                        startMode(.activity, minutes: m)
                    },
                    onCancel: { pickActivity = false }
                )
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                .presentationBackground(SweetMirandaPalette.ground)
                .environment(\.colorScheme, .dark)
            }
            .confirmationDialog(
                confirmMode.map { "Start \($0.presetName) — for how long?" } ?? "",
                isPresented: Binding(get: { confirmMode != nil }, set: { if !$0 { confirmMode = nil } }),
                titleVisibility: .visible,
                presenting: confirmMode
            ) { mode in
                ForEach(mode.choices, id: \.self) { minutes in
                    Button(SweetMirandaMode.choiceLabel(minutes)) { startMode(mode, minutes: minutes) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { mode in
                Text(modeSummary(mode))
            }
            .onReceive(dreamClock) { _ in
                tickDream()
                forgetSolvedNudges()
            }
            .alert(
                "Mode",
                isPresented: Binding(get: { modeMessage != nil }, set: { if !$0 { modeMessage = nil } }),
                actions: { Button("OK", role: .cancel) {} },
                message: { Text(modeMessage ?? "") }
            )
            .environment(settingsSearchHighlight)
        }

        // MARK: - Activity Mode + Dream Mode

        /// Her two mode buttons (Wilson 2026-09-27). Hold 2 seconds to start, then she picks how long;
        /// tap to stop. Activity Mode = Trio's own override preset (target 150, insulin unchanged, like
        /// Omnipod 5 Activity). Dream Mode = no insulin: Trio's own pod pause, resumed on time by
        /// `SweetMirandaDreamMode`. Nothing here computes a dose.
        private var modesRow: some View {
            HStack(spacing: 10) {
                ForEach(SweetMirandaMode.allCases) { modeButton($0) }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
        }

        private func isActive(_ mode: SweetMirandaMode) -> Bool {
            switch mode {
            case .activity: return state.overrides.contains { $0.enabled && mode.matches($0.name ?? "") }
            case .dream: return dream.isOn
            }
        }

        private func modeCaption(_ mode: SweetMirandaMode, active: Bool) -> String {
            if active {
                if mode == .dream, let back = dream.resumeAt {
                    return "No insulin · back \(back.formatted(date: .omitted, time: .shortened)) · tap to resume"
                }
                if mode == .activity, let run = SweetMirandaActivity.running(state.overrides) {
                    return "ON · ends \(run.end.formatted(date: .omitted, time: .shortened)) · tap to stop"
                }
                return "ON · tap to stop"
            }
            return holdingMode == mode ? "Keep holding…" : "hold 2 sec to start"
        }

        @ViewBuilder private func modeButton(_ mode: SweetMirandaMode) -> some View {
            let active = isActive(mode)
            let face = HStack(spacing: 9) {
                Image(systemName: mode.icon)
                    .font(.system(size: 18, weight: .bold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(mode.presetName)
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(modeCaption(mode, active: active))
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .opacity(0.85)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(active ? SweetMirandaPalette.ink : mode.tint)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(active ? mode.tint : mode.tint.opacity(0.14))
                        .shadow(color: active ? mode.tint.opacity(0.6) : .clear, radius: 10)
                    GeometryReader { geo in
                        RoundedRectangle(cornerRadius: 18)
                            .fill(mode.tint.opacity(0.35))
                            .frame(width: geo.size.width * (holdingMode == mode ? holdProgress : 0))
                    }
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 18))
            .opacity(modeBusy ? 0.6 : 1)
            .allowsHitTesting(!modeBusy)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(mode.presetName + (active ? ", on" : "")))

            if active {
                face
                    .onTapGesture { endMode(mode) }
                    .accessibilityAction { endMode(mode) }
            } else {
                face
                    .onLongPressGesture(minimumDuration: 2, maximumDistance: 40) {
                        holdingMode = nil
                        holdProgress = 0
                        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                        if mode == .activity { pickActivity = true } else { confirmMode = mode }
                    } onPressingChanged: { pressing in
                        holdingMode = pressing ? mode : nil
                        withAnimation(pressing ? .linear(duration: 2) : .easeOut(duration: 0.2)) {
                            holdProgress = pressing ? 1 : 0
                        }
                    }
                    .accessibilityAction { if mode == .activity { pickActivity = true } else { confirmMode = mode } }
            }
        }

        private func modeSummary(_ mode: SweetMirandaMode) -> String {
            switch mode {
            case .activity:
                guard let p = modePresets[.activity] else {
                    return "Target \(SweetMirandaActivity.defaultTarget) mg/dL · insulin unchanged. Ends by itself — 8 hours at most. Tap it again any time to stop."
                }
                var parts = ["Insulin \(Int(p.percentage.rounded()))%"]
                if let t = p.target, t > 0 { parts.append("target \(t) mg/dL") }
                return parts.joined(separator: " · ") + ". Ends by itself — 8 hours at most. Tap it again any time to stop."
            case .dream:
                return "Your pod gives NO insulin until the time is up — then insulin turns back on by itself. Tap Dream Mode any time to turn insulin back on sooner."
            }
        }

        private func startMode(_ mode: SweetMirandaMode, minutes: Int) {
            modeBusy = true
            Task { @MainActor in
                defer { modeBusy = false }
                do {
                    switch mode {
                    case .activity:
                        guard let manager = resolver.resolve(AdjustmentManager.self) else { return }
                        let id = try await SweetMirandaActivity.prepare(resolver: resolver, minutes: minutes)
                        try await manager.activateOverride(.presetID(id), source: .app, waitForUpload: false)
                        SweetMirandaActivity
                            .note(
                                "Activity Mode on \(min(max(minutes, SweetMirandaActivity.stepMinutes), SweetMirandaActivity.maxMinutes))"
                            )
                        await loadModePresets()
                    case .dream:
                        guard let aps = resolver.resolve(APSManager.self) else { return }
                        try await dream.start(minutes: minutes, apsManager: aps)
                    }
                } catch {
                    modeMessage = "Couldn't start \(mode.presetName): \(error.localizedDescription)"
                }
            }
        }

        private func endMode(_ mode: SweetMirandaMode) {
            modeBusy = true
            Task { @MainActor in
                defer { modeBusy = false }
                do {
                    switch mode {
                    case .activity:
                        guard let manager = resolver.resolve(AdjustmentManager.self) else { return }
                        try await manager.cancelOverride(source: .app, waitForUpload: false)
                        SweetMirandaActivity.note("Activity Mode off stopped")
                    case .dream:
                        guard let aps = resolver.resolve(APSManager.self) else { return }
                        try await dream.stop(apsManager: aps)
                    }
                } catch AdjustmentError.nothingActive {
                } catch {
                    modeMessage = mode == .dream
                        ?
                        "Insulin is still paused — couldn't reach your pod: \(error.localizedDescription). Try again, or resume from the pod screen."
                        : "Couldn't stop \(mode.presetName): \(error.localizedDescription)"
                }
            }
        }

        /// Foreground check every 30 s; in the background every new G6 reading does the same
        /// (`BaseSweetMirandaSyncManager`).
        private func tickDream() {
            if let storage = resolver.resolve(OverrideStorage.self), let manager = resolver.resolve(AdjustmentManager.self) {
                Task { @MainActor in await SweetMirandaActivity.enforceLimit(storage: storage, manager: manager) }
            }
            guard dream.isOn, let aps = resolver.resolve(APSManager.self) else { return }
            Task { @MainActor in await dream.tick(apsManager: aps) }
        }

        @MainActor private func loadModePresets() async {
            guard let storage = resolver.resolve(OverrideStorage.self),
                  let ids = try? await storage.fetchForOverridePresets() else { return }
            let context = CoreDataStack.shared.persistentContainer.viewContext
            var found: [SweetMirandaMode: SMModePreset] = [:]
            for objectID in ids {
                guard let o = try? context.existingObject(with: objectID) as? OverrideStored,
                      let name = o.name, let id = o.id else { continue }
                for mode in SweetMirandaMode.allCases
                    where found[mode] == nil && mode.matches(name)
                {
                    found[mode] = SMModePreset(
                        id: id,
                        name: name,
                        percentage: o.percentage,
                        target: o.target as Decimal?,
                        minutes: o.duration as Decimal?,
                        indefinite: o.indefinite
                    )
                }
            }
            modePresets = found
        }

        /// Pod Keep Alive and her food list: things that live outside Home.StateModel.
        private func refreshDeviceFacts() {
            keepAliveLoopsWhenLocked = SweetMirandaPodKeepAlive
                .loopsWhenLocked(resolver.resolve(DeviceDataManager.self)?.pumpManager)
            forgetSolvedNudges()
            let nightscout = resolver.resolve(NightscoutManager.self)
            Task { await SweetMirandaFoodStore.shared.refresh(nightscout: nightscout) }
            Task { await loadModePresets() }
        }

        /// A CGM Trio talks to itself (her G6 since 2026-09-27) reports its own sensor age; the
        /// hand-entered date is only for a CGM that can't (Nightscout as the source).
        private var cgmKnowsSensorAge: Bool {
            resolver.resolve(FetchGlucoseManager.self)?.cgmManager != nil
        }

        /// Days left on the sensor: from the CGM when it knows, else from the date she entered.
        /// `cgmSensorExpiresAt` already prefers the CGM and falls back to her date.
        private var sensorDaysLeft: Int? {
            if let expires = state.cgmSensorExpiresAt {
                return max(0, Int((expires.timeIntervalSinceNow / 86400).rounded(.up)))
            }
            return sensor.daysRemaining
        }

        /// The sensor circle: her Dexcom's own screen (the one stock Home opens from the glucose
        /// circle — start / stop / change sensor, transmitter) when Trio talks to the CGM itself,
        /// else her date screen.
        private func openSensor() {
            if cgmKnowsSensorAge {
                state.shouldDisplayCGMSetupSheet = true
            } else {
                showSensor = true
            }
        }

        /// The pod circles open Trio's pump screen, the same tap as the pump on stock Home.
        private func openPump() {
            if state.pumpDisplayState == nil {
                state.showModal(for: .pumpConfigDirect)
            } else {
                state.shouldDisplayPumpSetupSheet = true
            }
        }

        /// Trio's own carb + bolus screen, opened exactly as stock Home opens it, so it closes
        /// itself after a bolus and carries the app's environment. The skin is the door; the
        /// maths is Trio's.
        private func openTreatmentsIfChosen() {
            guard doseAfterEat else { return }
            doseAfterEat = false
            state.showModal(for: .treatmentView)
        }

        // MARK: - Header

        private var header: some View {
            HStack(spacing: 8) {
                SweetMirandaBubbleName(text: "Miranda")
                SweetMirandaPaw()

                Spacer()

                if state.isLooping {
                    Text("looping")
                        .font(.system(size: 10, weight: .bold))
                        .kerning(0.8)
                        .foregroundStyle(SweetMirandaPalette.mint)
                }

                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(SweetMirandaPalette.muted)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Settings")
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
        }

        // MARK: - Orbs

        private var orbRow: some View {
            HStack(spacing: 10) {
                Button(action: openPump) {
                    SweetMirandaOrb(
                        value: reservoirOrbValue,
                        maximum: Self.podCapacity,
                        label: reservoirLabel,
                        caption: String(localized: "UNITS LEFT")
                    )
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Opens the pump settings"))
                Button(action: openPump) {
                    SweetMirandaOrb(
                        value: podHoursLeft ?? 0,
                        maximum: 80,
                        label: podHoursLeft.map { "\(Int($0.rounded()))h" } ?? "—",
                        caption: String(localized: "POD HOURS")
                    )
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Opens the pump settings to change the pod"))
                Button(action: openSensor) {
                    SweetMirandaOrb(
                        value: Double(sensorDaysLeft ?? 0),
                        maximum: sensor.lifetimeDays,
                        label: sensorDaysLeft.map { "\($0)d" } ?? "—",
                        caption: String(localized: "SENSOR DAYS"),
                        state: cgmKnowsSensorAge ? nil : sensor.progressState()
                    )
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(
                    cgmKnowsSensorAge ? "Opens your Dexcom to change the sensor" :
                        "Set the day you put your sensor on"
                ))
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }

        /// Omnipod pods hold at most 200 U.
        private static let podCapacity: Double = 200

        /// Omnipod only measures the reservoir once it is at or below 50 U; above that the pump
        /// manager reports the 0xDEADBEEF sentinel, which stock Trio shows as "50+ U".
        private var reservoirIsAboveFifty: Bool { state.reservoir == 0xDEAD_BEEF }

        /// A real, measured amount (0…200 U), or nil when the pod has not reported one.
        private var reservoirUnits: Double? {
            guard let r = state.reservoir, !reservoirIsAboveFifty else { return nil }
            let units = Double(truncating: r as NSNumber)
            return (0 ... Self.podCapacity).contains(units) ? units : nil
        }

        private var reservoirLabel: String {
            if reservoirIsAboveFifty { return "50+" }
            return reservoirUnits.map { String(Int($0.rounded())) } ?? "—"
        }

        private var reservoirOrbValue: Double {
            if reservoirIsAboveFifty { return Self.podCapacity }
            return reservoirUnits ?? 0
        }

        private var podHoursLeft: Double? {
            guard let expires = state.pumpExpiresAtDate else { return nil }
            let remaining = expires.timeIntervalSince(Date())
            return remaining > 0 ? remaining / 3600 : 0
        }

        // MARK: - Luna

        /// Omnipod pods run 72 h and her G6 sensors 10 days, so the expiry dates the screen already
        /// shows give the change times back. Only used for "did this happen in the last 90 minutes",
        /// so a constant offset is exactly right.
        private static let podLife: TimeInterval = 72 * 3600
        private static let sensorLife: TimeInterval = 10 * 86400

        /// Everything Luna is allowed to notice. Read-only, and nothing from the dosing path.
        private var lunaFacts: SweetMirandaLunaFacts {
            var facts = SweetMirandaLunaFacts()
            facts.readings = state.glucoseFromPersistence.compactMap { g in
                guard let d = g.date, g.glucose > 0 else { return nil }
                return (date: d, value: Int(g.glucose))
            }
            facts.low = Int(truncating: state.lowGlucose as NSNumber)
            facts.high = Int(truncating: state.highGlucose as NSNumber)
            // Her own boluses, not the loop's micro-boluses: "you took care of that yourself".
            facts.lastBolus = state.insulinFromPersistence
                .filter { ($0.bolus?.isSMB == false) && (($0.bolus?.amount.map { Double(truncating: $0) } ?? 0) > 0) }
                .compactMap(\.timestamp)
                .max()
            facts.lastCarbs = state.carbsFromPersistence.filter { $0.carbs > 0 }.compactMap(\.date).max()
            facts.podChanged = state.pumpExpiresAtDate?.addingTimeInterval(-Self.podLife)
            facts.sensorChanged = state.cgmSensorExpiresAt?.addingTimeInterval(-Self.sensorLife)
            return facts
        }

        /// Luna's 9 pm bark on the evening a pod or sensor runs out (`SweetMirandaReminders`).
        private func scheduleChangeReminders() {
            SweetMirandaReminders.refresh(
                podExpires: state.pumpExpiresAtDate,
                sensorExpires: state.cgmSensorExpiresAt
            )
        }

        // MARK: - Nudge

        /// One line, only when something genuinely needs her to do something today.
        private enum NudgeKind: String, CaseIterable {
            case podEnding
            case keepAlive
            case sensorEnding
            case podLow
            case sensorDate
        }

        /// Every alert that applies right now, most important first.
        private var nudges: [(kind: NudgeKind, text: String)] {
            var out: [(kind: NudgeKind, text: String)] = []
            if let hours = podHoursLeft, hours <= 8 {
                out.append((.podEnding, String(
                    format: String(localized: "Pod runs out in %d hours — grab a new one"),
                    Int(hours.rounded())
                )))
            }
            // Only matters without a CGM heartbeat: her G6 wakes Trio with the phone locked (2026-09-27).
            if keepAliveLoopsWhenLocked == false, !cgmKnowsSensorAge {
                out
                    .append((
                        .keepAlive,
                        String(localized: "Trio only loops while it's open. Ask Dad to set Pod Keep Alive to Silent Tune")
                    ))
            }
            if let days = sensorDaysLeft, days <= 1 {
                out.append((.sensorEnding, String(localized: "Sensor ends tomorrow — pack a new one")))
            }
            if let units = reservoirUnits, units <= 20 {
                out.append((.podLow, String(
                    format: String(localized: "Only %d units left in the pod"),
                    Int(units.rounded())
                )))
            }
            if sensor.startedAt == nil, !cgmKnowsSensorAge {
                out.append((.sensorDate, String(localized: "Tell Trio when you put your sensor on: tap the sensor circle")))
            }
            return out
        }

        private var dismissedNudges: Set<String> {
            Set(dismissedNudgesRaw.split(separator: ",").map(String.init))
        }

        /// The first alert she hasn't closed.
        private var nudge: (kind: NudgeKind, text: String)? {
            nudges.first { !dismissedNudges.contains($0.kind.rawValue) }
        }

        /// A closed alert whose problem has gone away is forgotten, so it shows again next time.
        private func forgetSolvedNudges() {
            let live = Set(nudges.map(\.kind.rawValue))
            let kept = dismissedNudges.intersection(live)
            if kept != dismissedNudges { dismissedNudgesRaw = kept.sorted().joined(separator: ",") }
        }

        private func dismissNudge(_ kind: NudgeKind) {
            withAnimation(.easeOut(duration: 0.2)) {
                dismissedNudgesRaw = dismissedNudges.union([kind.rawValue]).sorted().joined(separator: ",")
            }
        }

        private func nudgeBar(_ item: (kind: NudgeKind, text: String)) -> some View {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(SweetMirandaPalette.amber)
                Text(item.text)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SweetMirandaPalette.amber.opacity(0.95))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { dismissNudge(item.kind) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(SweetMirandaPalette.amber.opacity(0.8))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close this alert")
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .padding(.vertical, 10)
            .background(SweetMirandaPalette.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 20)
            .padding(.top, 10)
        }

        // MARK: - The number

        private var latest: GlucoseStored? { state.glucoseFromPersistence.last }

        private var glucoseTint: Color {
            guard let value = latest?.glucose else { return SweetMirandaPalette.muted }
            return SweetMirandaPalette.glucoseColor(Int(value), low: state.lowGlucose, high: state.highGlucose)
        }

        private var glucoseBlock: some View {
            HStack(alignment: .bottom, spacing: 12) {
                Text(latest.map { String(Int($0.glucose)) } ?? "—")
                    .font(.custom(SweetMirandaPalette.display, size: 88).weight(.heavy))
                    .foregroundStyle(glucoseTint)
                    .contentTransition(.numericText())
                    .animation(.easeInOut, value: latest?.glucose)

                VStack(alignment: .leading, spacing: 2) {
                    if let symbol = latest?.directionEnum?.symbol {
                        Text(symbol)
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(glucoseTint)
                    }
                    Text(state.units.rawValue)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SweetMirandaPalette.muted)
                }
                .padding(.bottom, 10)

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text(rangeWord)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(glucoseTint)
                    Text(ageText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SweetMirandaPalette.muted)
                }
                .padding(.bottom, 12)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
        }

        private var rangeWord: String {
            guard let value = latest?.glucose else { return "" }
            let v = Decimal(Int(value))
            if v < state.lowGlucose { return String(localized: "Low") }
            if v > state.highGlucose { return String(localized: "High") }
            return String(localized: "In range")
        }

        private var ageText: String {
            guard let date = latest?.date else { return "" }
            let minutes = Int(Date().timeIntervalSince(date) / 60)
            if minutes < 2 { return String(localized: "just now") }
            return String(format: String(localized: "%d min ago"), minutes)
        }

        // MARK: - Graph

        /// One dose on the trace: a bolus she (or the loop) gave, or carbs she typed in.
        /// Display only — it reports what the pump already did and never computes a dose.
        private struct TraceDose: Identifiable {
            /// `bolus` = insulin with carbs typed beside it · `correction` = insulin with no carbs
            /// (a correction, or a meal whose carbs were never typed) · `microBolus` = Trio's own SMB.
            enum Kind { case bolus, correction, microBolus, carbs }
            let id: String
            let kind: Kind
            let at: Date
            let value: Double
        }

        /// A bolus counts as "with carbs" when carbs were typed within this many seconds of it.
        /// 🔁 MIRRORED in WilHQ sweetmiranda.html `withCarbs()` (±15 min) — change both or the two
        /// graphs disagree. Measured 11/19: hand boluses with carbs land 0–5 min apart, none 5–20.
        static let mealPairWindow: TimeInterval = 15 * 60

        /// Her boluses and micro-boluses in the same three hours the line covers, drawn the way
        /// WilHQ draws them: pink bar + round cap = insulin with carbs, blue bar + diamond cap =
        /// insulin with no carbs, thin lilac bars = Trio's own micro-boluses, each labelled in units.
        private func traceBoluses(since cutoff: Date) -> [TraceDose] {
            // carbs from a little before the window too, so a bolus at the left edge still pairs
            let carbTimes = state.carbsFromPersistence.compactMap { entry -> Date? in
                guard !entry.isFPU, entry.carbs > 0, let at = entry.date,
                      at >= cutoff.addingTimeInterval(-Self.mealPairWindow) else { return nil }
                return at
            }
            return state.insulinFromPersistence.compactMap { event in
                guard let bolus = event.bolus,
                      let at = event.timestamp, at >= cutoff
                else { return nil }
                let units = Double(truncating: bolus.amount ?? 0)
                guard units > 0 else { return nil }
                return TraceDose(
                    id: event.id ?? "\(at.timeIntervalSince1970)-bolus",
                    kind: bolus.isSMB ? .microBolus
                        : carbTimes.contains { abs($0.timeIntervalSince(at)) <= Self.mealPairWindow } ? .bolus
                        : .correction,
                    at: at,
                    value: units
                )
            }
        }

        /// Carbs typed into the calculator, as gold bubbles riding above the line — the same
        /// shape WilHQ uses, so her phone and the dashboard tell one story.
        private func traceCarbs(since cutoff: Date) -> [TraceDose] {
            state.carbsFromPersistence.compactMap { entry in
                guard let at = entry.date, at >= cutoff, entry.carbs > 0, !entry.isFPU else { return nil }
                return TraceDose(
                    id: entry.id?.uuidString ?? "\(at.timeIntervalSince1970)-carb",
                    kind: .carbs,
                    at: at,
                    value: Double(entry.carbs)
                )
            }
        }

        /// Her last three hours, drawn with a shadowed line under the real one so it reads with
        /// depth rather than as a flat sparkline, plus a dose lane along the bottom.
        private var graphCard: some View {
            let cutoff = Date().addingTimeInterval(-3 * 3600)
            let points = state.glucoseFromPersistence
                .compactMap { g -> (Date, Int)? in
                    guard let d = g.date, d >= cutoff, g.glucose > 0 else { return nil }
                    return (d, Int(g.glucose))
                }
            let boluses = traceBoluses(since: cutoff)
            let carbs = traceCarbs(since: cutoff)
            let lane = doseLane(points.map(\.1), boluses: boluses)

            return VStack(spacing: 0) {
                if points.count >= 2 {
                    Chart {
                        RectangleMark(
                            yStart: .value("low", Int(truncating: state.lowGlucose as NSNumber)),
                            yEnd: .value("high", Int(truncating: state.highGlucose as NSNumber))
                        )
                        .foregroundStyle(SweetMirandaPalette.mint.opacity(0.11))

                        // the dose lane's own floor, so the bars read as sitting on a shelf
                        RuleMark(y: .value("lane", lane.top))
                            .lineStyle(StrokeStyle(lineWidth: 1))
                            .foregroundStyle(SweetMirandaPalette.muted.opacity(0.22))

                        // depth pass: the same curve, offset and dark
                        ForEach(points, id: \.0) { point in
                            LineMark(
                                x: .value("time", point.0),
                                y: .value("depth", point.1 - 6),
                                series: .value("s", "depth")
                            )
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 9, lineCap: .round))
                            .foregroundStyle(SweetMirandaPalette.pinkDeep.opacity(0.45))
                        }

                        ForEach(points, id: \.0) { point in
                            LineMark(
                                x: .value("time", point.0),
                                y: .value("glucose", point.1),
                                series: .value("s", "glucose")
                            )
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 5, lineCap: .round))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [SweetMirandaPalette.lilac, SweetMirandaPalette.pink],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                        }

                        // every bolus: a bar up from the lane floor, tallest = the biggest dose.
                        // Insulin she gives also wears a cap — round = carbs typed with it, diamond = no carbs —
                        // so the two read apart by shape as well as colour (same marks as WilHQ's trace).
                        ForEach(boluses) { dose in
                            let micro = dose.kind == .microBolus
                            let tint = doseTint(dose.kind)
                            BarMark(
                                x: .value("time", dose.at, unit: .second),
                                yStart: .value("from", lane.floor),
                                yEnd: .value("to", lane.height(for: dose.value)),
                                width: .fixed(micro ? 4 : 7)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                            .foregroundStyle(tint)
                            .annotation(position: .top, spacing: 1) {
                                if micro, dose.value >= 0.3 { doseLabel(dose.value, tint) }
                            }
                        }

                        ForEach(boluses.filter { $0.kind != .microBolus }) { dose in
                            let tint = doseTint(dose.kind)
                            PointMark(
                                x: .value("time", dose.at, unit: .second),
                                y: .value("cap", lane.capY(for: dose.value))
                            )
                            .symbol(dose.kind == .bolus ? .circle : .diamond)
                            .symbolSize(dose.kind == .bolus ? 70 : 85)
                            .foregroundStyle(tint)
                            .annotation(position: .top, spacing: 0) {
                                if dose.value >= 0.25 { doseLabel(dose.value, tint) }
                            }
                        }

                        // carbs she typed in, gold, sized by grams, above the line
                        ForEach(carbs) { dose in
                            PointMark(
                                x: .value("time", dose.at, unit: .second),
                                y: .value("carbs", carbY(dose, points: points, lane: lane))
                            )
                            .symbolSize(min(430, 300 + dose.value * 2.2))
                            .foregroundStyle(SweetMirandaPalette.amber)
                            .annotation(position: .overlay) {
                                Text("\(Int(dose.value.rounded()))")
                                    .font(.system(size: 10, weight: .heavy, design: .rounded))
                                    .foregroundStyle(SweetMirandaPalette.ink)
                                    .fixedSize()
                            }
                        }

                        if let last = points.last {
                            PointMark(x: .value("time", last.0), y: .value("glucose", last.1))
                                .symbolSize(150)
                                .foregroundStyle(SweetMirandaPalette.pink)
                        }
                    }
                    .chartXScale(domain: cutoff ... Date().addingTimeInterval(5 * 60))
                    .chartYScale(domain: lane.floor ... lane.ceiling)
                    .chartXAxis(.hidden)
                    .chartYAxis {
                        AxisMarks(values: [
                            Int(truncating: state.lowGlucose as NSNumber),
                            Int(truncating: state.highGlucose as NSNumber)
                        ]) {
                            AxisValueLabel()
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(SweetMirandaPalette.muted)
                        }
                    }
                    // Activity Mode's banner takes ~64 pt at the top; the chart gives back 40 of them so
                    // nothing is pushed under the clock or off the bottom (390-pt phone, measured 11/11).
                    .frame(height: SweetMirandaActivity.running(state.overrides) == nil ? 176 : 136)
                    .padding(.horizontal, 6)
                    .padding(.top, 12)
                    .padding(.bottom, 6)

                    doseKey(boluses: boluses, carbs: carbs)
                } else {
                    Text("Waiting for readings…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SweetMirandaPalette.muted)
                        .frame(height: 150)
                }
            }
            .background(SweetMirandaPalette.card, in: RoundedRectangle(cornerRadius: 24))
            .padding(.horizontal, 20)
            .padding(.top, 12)
        }

        /// What each mark on the trace means, in her words. Only names what is actually there.
        private func doseKey(boluses: [TraceDose], carbs: [TraceDose]) -> some View {
            let hasBolus = boluses.contains { $0.kind == .bolus }
            let hasCorrection = boluses.contains { $0.kind == .correction }
            let hasMicro = boluses.contains { $0.kind == .microBolus }

            return HStack(spacing: 10) {
                if hasBolus { keyChip("With carbs", SweetMirandaPalette.pink, cap: .circle) }
                if hasCorrection { keyChip("No carbs", SweetMirandaPalette.sky, cap: .diamond) }
                if hasMicro { keyChip("Trio's drops", SweetMirandaPalette.lilac) }
                if !carbs.isEmpty { keyChip("Carbs", SweetMirandaPalette.amber) }
                if !hasBolus, !hasCorrection, !hasMicro, carbs.isEmpty {
                    Text("No insulin or carbs in the last 3 hours")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(SweetMirandaPalette.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }

        private enum KeyCap { case none, circle, diamond }

        /// The key's swatch draws the same shape as the mark on the trace: a bar, with the cap on top.
        private func keyChip(_ label: String, _ tint: Color, cap: KeyCap = .none) -> some View {
            HStack(spacing: 5) {
                VStack(spacing: 1) {
                    switch cap {
                    case .circle: Circle().fill(tint).frame(width: 6, height: 6)
                    case .diamond: Rectangle().fill(tint).frame(width: 5, height: 5).rotationEffect(.degrees(45))
                        .frame(width: 7, height: 7)
                    case .none: EmptyView()
                    }
                    RoundedRectangle(cornerRadius: 2)
                        .fill(tint)
                        .frame(width: 7, height: cap == .none ? 11 : 8)
                }
                Text(label)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(SweetMirandaPalette.muted)
            }
        }

        private func doseTint(_ kind: TraceDose.Kind) -> Color {
            switch kind {
            case .bolus: return SweetMirandaPalette.pink
            case .correction: return SweetMirandaPalette.sky
            case .microBolus: return SweetMirandaPalette.lilac
            case .carbs: return SweetMirandaPalette.amber
            }
        }

        private func doseLabel(_ units: Double, _ tint: Color) -> some View {
            Text(units < 1 ? String(format: "%.2f", units) : String(format: "%.1f", units))
                .font(.system(size: 9, weight: .heavy, design: .rounded))
                .foregroundStyle(tint)
                .fixedSize()
        }

        /// The bottom quarter of the chart is the dose lane, so the bars never cross her line.
        /// Heights are relative to the biggest bolus in view — same as WilHQ's trace.
        private struct DoseLane {
            let floor: Int
            let top: Int
            let ceiling: Int
            let biggest: Double

            /// Square-root scale on purpose: a 0.35 U micro-bolus beside a 5.4 U meal dose is a
            /// 2-pixel speck on a straight scale. The tallest bar is still the biggest dose.
            func height(for units: Double) -> Int {
                let span = Double(top - floor)
                let frac = biggest > 0 ? min(1, (units / biggest).squareRoot()) : 0
                // 0.72 (was 0.84) leaves headroom for the round / diamond cap and its label
                return floor + max(Int((span * 0.16).rounded()), Int((span * 0.72 * frac).rounded()))
            }

            /// Where the cap sits: just above the bar's top.
            func capY(for units: Double) -> Int {
                height(for: units) + max(3, Int((Double(top - floor) * 0.1).rounded()))
            }
        }

        private func doseLane(_ values: [Int], boluses: [TraceDose]) -> DoseLane {
            let low = min(values.min() ?? 70, 70) - 15
            let high = max(values.max() ?? 180, 180) + 20
            let span = max(60, high - max(0, low))
            let laneSpan = Int((Double(span) * 0.3).rounded())
            let laneFloor = max(0, low) - laneSpan
            return DoseLane(
                floor: laneFloor,
                top: max(0, low),
                ceiling: high + Int((Double(span) * 0.12).rounded()), // room for the carb bubbles

                biggest: max(2, boluses.map(\.value).max() ?? 0)
            )
        }

        /// Carb bubbles ride above the reading nearest in time, clamped inside the chart.
        private func carbY(_ dose: TraceDose, points: [(Date, Int)], lane: DoseLane) -> Int {
            guard let nearest = points.min(by: {
                abs($0.0.timeIntervalSince(dose.at)) < abs($1.0.timeIntervalSince(dose.at))
            }) else { return lane.ceiling - 20 }
            return min(lane.ceiling - 14, nearest.1 + 26)
        }

        // MARK: - Stats

        private var statsRow: some View {
            HStack(spacing: 10) {
                statTile(
                    value: iobText,
                    caption: String(localized: "INSULIN ON BOARD"),
                    tint: SweetMirandaPalette.text,
                    background: SweetMirandaPalette.card
                )
                statTile(
                    value: cobText,
                    caption: String(localized: "CARBS LEFT"),
                    tint: SweetMirandaPalette.text,
                    background: SweetMirandaPalette.card
                )
                statTile(
                    value: targetText,
                    caption: String(localized: "TARGET"),
                    tint: SweetMirandaPalette.mint,
                    background: SweetMirandaPalette.mint.opacity(0.13)
                )
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
        }

        private var iobText: String {
            String(format: "%.1f U", Double(truncating: state.currentIOB as NSNumber))
        }

        private var cobText: String {
            let cob = state.enactedAndNonEnactedDeterminations.first?.cob ?? 0
            return "\(Int(cob)) g"
        }

        /// The running override's target (Activity Mode's 150) when one is on, else her profile target.
        private var targetText: String {
            if let t = state.overrides.first(where: { $0.enabled })?.target, t.intValue > 0 {
                return "\(t.intValue)"
            }
            return "\(Int(truncating: state.currentGlucoseTarget as NSNumber))"
        }

        private func statTile(value: String, caption: String, tint: Color, background: Color) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.custom(SweetMirandaPalette.display, size: 21).weight(.heavy))
                    .foregroundStyle(tint)
                Text(caption)
                    .font(.system(size: 9, weight: .bold))
                    .kerning(0.4)
                    .foregroundStyle(SweetMirandaPalette.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(background, in: RoundedRectangle(cornerRadius: 18))
        }

        // MARK: - Bottom bar

        private var bottomBar: some View {
            HStack(spacing: 10) {
                Button {
                    refreshDeviceFacts()
                    showEat = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "fork.knife")
                            .font(.system(size: 18, weight: .bold))
                        Text("EAT + DOSE")
                            .font(.system(size: 20, weight: .heavy, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(SweetMirandaPalette.ink)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 68)
                    .background {
                        RoundedRectangle(cornerRadius: 26)
                            .fill(SweetMirandaPalette.pink)
                            .shadow(color: SweetMirandaPalette.pinkDeep, radius: 0, y: 6)
                            .shadow(color: SweetMirandaPalette.pink.opacity(0.32), radius: 14, y: 12)
                    }
                }
                .accessibilityLabel("Add carbs and dose insulin")

                squareButton(
                    icon: "bell.fill",
                    caption: String(localized: "ALERTS"),
                    tint: SweetMirandaPalette.pinkSoft,
                    badge: state.alarm != nil
                ) { showAlerts = true }

                squareButton(
                    icon: "chart.bar.fill",
                    caption: String(localized: "HISTORY"),
                    tint: SweetMirandaPalette.lilac,
                    badge: false
                ) { state.showModal(for: .statistics) }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
            .padding(.top, 12)
        }

        private func squareButton(
            icon: String,
            caption: String,
            tint: Color,
            badge: Bool,
            action: @escaping () -> Void
        ) -> some View {
            Button(action: action) {
                VStack(spacing: 3) {
                    Image(systemName: icon)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(caption)
                        .font(.system(size: 9, weight: .bold))
                        .kerning(0.4)
                        .foregroundStyle(SweetMirandaPalette.muted)
                }
                .frame(width: 68, height: 68)
                .background(SweetMirandaPalette.cardStrong, in: RoundedRectangle(cornerRadius: 24))
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle()
                            .fill(SweetMirandaPalette.amber)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(SweetMirandaPalette.ground, lineWidth: 2))
                            .offset(x: -12, y: 12)
                    }
                }
            }
            .accessibilityLabel(caption)
        }
    }
}

// MARK: - Eat first

/// Carbs from her Eat screen, handed to Trio's treatment screen and taken exactly once.
/// A handoff older than two minutes is dropped, so a stale meal can never pre-fill a
/// treatment screen opened later from somewhere else.
enum SweetMirandaMealHandoff {
    struct Meal {
        let carbs: Decimal
        let note: String
        let at: Date
    }

    private static var pending: Meal?
    private static let lock = NSLock()

    static func put(_ meal: Meal) {
        lock.lock()
        pending = meal
        lock.unlock()
    }

    static func take(now: Date = Date()) -> Meal? {
        lock.lock()
        defer { lock.unlock() }
        guard let meal = pending else { return nil }
        pending = nil
        return now.timeIntervalSince(meal.at) <= 120 ? meal : nil
    }
}

/// One food on her list, with its carbs for ONE serving as written.
struct SweetMirandaFood: Identifiable, Hashable, Codable {
    let id: String
    let emoji: String
    let name: String
    let serving: String
    let carbs: Int
    var favorite: Bool = true
    var sort: Int = 100
}

/// Her food list. Edited in WilHQ (Sweet Miranda ▸ Foods, table `sm_foods`), copied by the Odysseus
/// bridge into Nightscout's food collection (category "Sweet Miranda"), read here. The last good
/// list is kept on the phone for when she is offline; the built-in ten are the fallback before the
/// first download. Only carbs travel on to Trio's calculator.
final class SweetMirandaFoodStore: ObservableObject {
    static let shared = SweetMirandaFoodStore()

    @Published private(set) var foods: [SweetMirandaFood]
    private let cacheKey = "sweetMiranda.foods.cache"

    init() {
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode([SweetMirandaFood].self, from: data), !cached.isEmpty
        {
            foods = cached
        } else {
            foods = SweetMirandaFoods.favorites
        }
    }

    func refresh(nightscout: NightscoutManager?) async {
        guard let nightscout else { return }
        let docs = await nightscout.sweetMirandaFetchFoods()
        let list = docs.compactMap(Self.food(from:)).sorted {
            ($0.favorite ? 0 : 1, $0.sort, $0.name) < ($1.favorite ? 0 : 1, $1.sort, $1.name)
        }
        guard !list.isEmpty else { return }
        await MainActor.run {
            guard list != self.foods else { return }
            self.foods = list
            if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: self.cacheKey) }
        }
    }

    /// One Nightscout food document written by the bridge; anything malformed is skipped.
    static func food(from d: [String: Any]) -> SweetMirandaFood? {
        guard (d["category"] as? String) == "Sweet Miranda",
              let name = (d["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              let carbs = (d["carbs"] as? NSNumber)?.doubleValue, carbs >= 0, carbs <= 250
        else { return nil }
        return SweetMirandaFood(
            id: (d["smFoodId"] as? String) ?? (d["_id"] as? String) ?? name,
            emoji: (d["smEmoji"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "🍽️",
            name: name,
            serving: (d["smServing"] as? String) ?? "1 serving",
            carbs: Int(carbs.rounded()),
            favorite: (d["smFavorite"] as? Bool) ?? true,
            sort: (d["smSort"] as? NSNumber)?.intValue ?? 100
        )
    }
}

enum SweetMirandaFoods {
    /// Carbs per serving from USDA FoodData Central, rounded to the gram. A stand-in until the
    /// WilHQ food list feeds this; change values only from a nutrition source.
    static let favorites: [SweetMirandaFood] = [
        .init(id: "green-grapes", emoji: "🍇", name: "Green grapes", serving: "1 cup (151 g)", carbs: 27),
        .init(id: "banana", emoji: "🍌", name: "Banana", serving: "1 medium (118 g)", carbs: 27),
        .init(id: "apple", emoji: "🍎", name: "Apple", serving: "1 medium (182 g)", carbs: 25),
        .init(id: "strawberries", emoji: "🍓", name: "Strawberries", serving: "1 cup halves (152 g)", carbs: 12),
        .init(id: "blueberries", emoji: "🫐", name: "Blueberries", serving: "1 cup (148 g)", carbs: 21),
        .init(id: "orange", emoji: "🍊", name: "Orange", serving: "1 medium (131 g)", carbs: 15),
        .init(id: "clementine", emoji: "🍊", name: "Clementine", serving: "1 fruit (74 g)", carbs: 9),
        .init(id: "watermelon", emoji: "🍉", name: "Watermelon", serving: "1 cup diced (152 g)", carbs: 12),
        .init(id: "pineapple", emoji: "🍍", name: "Pineapple", serving: "1 cup chunks (165 g)", carbs: 22),
        .init(id: "mango", emoji: "🥭", name: "Mango", serving: "1 cup pieces (165 g)", carbs: 25)
    ]
}

extension SweetMiranda {
    /// "How many carbs are you eating?" — typed by hand, picked from her favourites, or both.
    /// It only collects grams; the dose is worked out by Trio's treatment screen afterwards.
    /// Dosing with no food is still possible, but deliberately a few steps away.
    struct EatView: View {
        let glucose: Int?
        let highLine: Int
        let onDose: (SweetMirandaMealHandoff.Meal) -> Void
        let onHome: () -> Void

        @State private var typedCarbs = 0
        /// What the field actually shows. Empty when the number is 0, so the grey "0" is a
        /// placeholder she types over instead of a digit that stays in front of hers —
        /// tapping in and typing 32 gave "032" (Wilson 2026-10-08). Trio's own fields already
        /// do this (`TextFieldWithToolBar.isZeroCleared`); hers was a plain SwiftUI TextField.
        @State private var typedText = ""
        @State private var counts: [String: Int] = [:]
        @State private var showCorrection = false
        @State private var search = ""
        @ObservedObject private var store = SweetMirandaFoodStore.shared

        private var shownFoods: [SweetMirandaFood] {
            let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
            return q.isEmpty ? store.foods : store.foods.filter { $0.name.localizedCaseInsensitiveContains(q) }
        }

        @FocusState private var typing: Bool

        private static let maxTyped = 250

        private var favoritesCarbs: Int {
            store.foods.reduce(0) { $0 + $1.carbs * (counts[$1.id] ?? 0) }
        }

        private var total: Int { typedCarbs + favoritesCarbs }

        /// Saved with the carbs so the data says what she ate, not just how much.
        private var note: String {
            var parts = store.foods.compactMap { food -> String? in
                guard let n = counts[food.id], n > 0 else { return nil }
                return n == 1 ? food.name : "\(n)× \(food.name)"
            }
            if typedCarbs > 0 { parts.append("\(typedCarbs) g typed") }
            return parts.joined(separator: ", ")
        }

        var body: some View {
            NavigationStack {
                ZStack(alignment: .bottom) {
                    SweetMirandaPalette.ground.ignoresSafeArea()

                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Text("How many carbs are you eating?")
                                .font(.system(size: 26, weight: .heavy, design: .rounded))
                                .foregroundStyle(SweetMirandaPalette.text)
                                .fixedSize(horizontal: false, vertical: true)

                            typedCard
                            favoritesCard
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 190)
                    }
                    .scrollDismissesKeyboard(.interactively)

                    bottomActions
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onHome) {
                            Label("Home", systemImage: "house.fill")
                                .labelStyle(.titleAndIcon)
                                .foregroundStyle(SweetMirandaPalette.pinkSoft)
                        }
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Done") { typing = false }
                    }
                }
                .toolbarBackground(SweetMirandaPalette.ground, for: .navigationBar)
                .navigationDestination(isPresented: $showCorrection) {
                    SweetMiranda.CorrectionGateView(
                        glucose: glucose,
                        highLine: highLine,
                        onContinue: {
                            onDose(.init(carbs: 0, note: "Correction, no food", at: Date()))
                        },
                        onBackToFood: { showCorrection = false }
                    )
                }
            }
            .preferredColorScheme(.dark)
        }

        // MARK: typed

        private var typedCard: some View {
            VStack(alignment: .leading, spacing: 10) {
                Text("TYPE IT")
                    .font(.system(size: 11, weight: .bold))
                    .kerning(0.6)
                    .foregroundStyle(SweetMirandaPalette.muted)
                HStack(spacing: 12) {
                    stepButton("minus") { setTyped(typedCarbs - 5) }
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        TextField("0", text: $typedText)
                            .keyboardType(.numberPad)
                            .focused($typing)
                            .multilineTextAlignment(.center)
                            .font(.system(size: 44, weight: .heavy, design: .rounded))
                            .foregroundStyle(SweetMirandaPalette.text)
                            .onChange(of: typedText) { _, new in
                                // Digits only, no leading zero to carry, capped at maxTyped.
                                let digits = String(new.filter(\.isNumber).prefix(4))
                                let value = min(Int(digits) ?? 0, Self.maxTyped)
                                let shown = digits.isEmpty ? "" : String(value)
                                if typedText != shown { typedText = shown }
                                typedCarbs = value
                            }
                        Text("g")
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                            .foregroundStyle(SweetMirandaPalette.muted)
                    }
                    .frame(maxWidth: .infinity)
                    stepButton("plus") { setTyped(typedCarbs + 5) }
                }
            }
            .padding(16)
            .background(SweetMirandaPalette.card, in: RoundedRectangle(cornerRadius: 24))
        }

        /// The one place the number changes from a button, so the field and the total never drift.
        private func setTyped(_ value: Int) {
            let v = min(max(0, value), Self.maxTyped)
            typedCarbs = v
            typedText = v == 0 ? "" : String(v)
        }

        private func stepButton(_ icon: String, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .heavy))
                    .foregroundStyle(SweetMirandaPalette.ink)
                    .frame(width: 52, height: 52)
                    .background(SweetMirandaPalette.pinkSoft, in: Circle())
            }
            .buttonStyle(.plain)
        }

        // MARK: favourites

        private var favoritesCard: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text("OR PICK YOUR FAVORITES")
                    .font(.system(size: 11, weight: .bold))
                    .kerning(0.6)
                    .foregroundStyle(SweetMirandaPalette.muted)
                    .padding(.bottom, 6)
                if store.foods.count > 10 {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(SweetMirandaPalette.muted)
                        TextField("Find a food", text: $search)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .foregroundStyle(SweetMirandaPalette.text)
                    }
                    .padding(10)
                    .background(SweetMirandaPalette.cardStrong, in: RoundedRectangle(cornerRadius: 14))
                    .padding(.bottom, 6)
                }
                ForEach(shownFoods) { food in
                    foodRow(food)
                    if food.id != shownFoods.last?.id {
                        Divider().overlay(Color.white.opacity(0.06))
                    }
                }
                Text("Carbs per serving from her WilHQ food list. Check the label when it's packaged.")
                    .font(.system(size: 11))
                    .foregroundStyle(SweetMirandaPalette.muted)
                    .padding(.top, 8)
            }
            .padding(16)
            .background(SweetMirandaPalette.card, in: RoundedRectangle(cornerRadius: 24))
        }

        private func foodRow(_ food: SweetMirandaFood) -> some View {
            let n = counts[food.id] ?? 0
            return HStack(spacing: 12) {
                Text(food.emoji)
                    .font(.system(size: 28))
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text(food.name)
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(SweetMirandaPalette.text)
                    Text("\(food.serving) · \(food.carbs) g")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SweetMirandaPalette.muted)
                }
                Spacer(minLength: 4)
                if n > 0 {
                    Button { counts[food.id] = n - 1 } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(SweetMirandaPalette.muted)
                    }
                    .buttonStyle(.plain)
                    Text("\(n)")
                        .font(.system(size: 18, weight: .heavy, design: .rounded))
                        .foregroundStyle(SweetMirandaPalette.pink)
                        .frame(minWidth: 18)
                }
                Button { counts[food.id] = min(9, n + 1) } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(SweetMirandaPalette.pink)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add \(food.name)")
            }
            .padding(.vertical, 6)
        }

        // MARK: bottom

        private var bottomActions: some View {
            VStack(spacing: 12) {
                Button {
                    typing = false
                    onDose(.init(carbs: Decimal(total), note: note, at: Date()))
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "drop.fill")
                        Text(total > 0 ? "DOSE FOR \(total) g" : "ADD CARBS TO DOSE")
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .font(.system(size: 20, weight: .heavy, design: .rounded))
                    .foregroundStyle(total > 0 ? SweetMirandaPalette.ink : SweetMirandaPalette.pinkSoft)
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .background {
                        RoundedRectangle(cornerRadius: 24)
                            .fill(total > 0 ? SweetMirandaPalette.pink : SweetMirandaPalette.pinkDeep)
                            .shadow(color: SweetMirandaPalette.pinkDeep, radius: 0, y: total > 0 ? 5 : 0)
                    }
                }
                .buttonStyle(.plain)
                .disabled(total == 0)

                Button {
                    typing = false
                    showCorrection = true
                } label: {
                    Text("I'm high, no food. Just a correction")
                        .font(.system(size: 14, weight: .semibold))
                        .underline()
                        .foregroundStyle(SweetMirandaPalette.muted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 12)
            .background {
                SweetMirandaPalette.ground
                    .ignoresSafeArea(edges: .bottom)
                    .shadow(color: .black.opacity(0.6), radius: 12, y: -6)
            }
        }
    }

    /// Dosing with no carbs, on purpose a little harder: it says why food data matters, shows
    /// her glucose next to her high line, and needs a two-second hold.
    struct CorrectionGateView: View {
        let glucose: Int?
        let highLine: Int
        let onContinue: () -> Void
        let onBackToFood: () -> Void

        @State private var holding = false
        @State private var progress: CGFloat = 0

        private var isHigh: Bool { (glucose ?? 0) > highLine }

        private var message: String {
            guard glucose != nil else {
                return "There's no glucose reading right now. Check your sensor, or do a fingerstick, before any correction."
            }
            return isHigh
                ?
                "Only for when you're NOT eating. If any food is coming, go back and add it. Carbs help Trio and your doctor learn what works."
                : "You're not above your high line right now. If you're eating, go back and add your carbs instead."
        }

        var body: some View {
            ZStack {
                SweetMirandaPalette.ground.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 18) {
                    Text("Correction only?")
                        .font(.system(size: 28, weight: .heavy, design: .rounded))
                        .foregroundStyle(SweetMirandaPalette.text)

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let glucose {
                            Text(String(glucose))
                                .font(.system(size: 56, weight: .heavy, design: .rounded))
                                .foregroundStyle(isHigh ? SweetMirandaPalette.amber : SweetMirandaPalette.mint)
                            Text("mg/dL · your high line is \(highLine)")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(SweetMirandaPalette.muted)
                        } else {
                            Text("No reading")
                                .font(.system(size: 32, weight: .heavy, design: .rounded))
                                .foregroundStyle(SweetMirandaPalette.amber)
                        }
                    }

                    Text(message)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(SweetMirandaPalette.text.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)

                    Button(action: onBackToFood) {
                        Text("I'm eating, add carbs")
                            .font(.system(size: 18, weight: .heavy, design: .rounded))
                            .foregroundStyle(SweetMirandaPalette.ink)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .background(SweetMirandaPalette.pink, in: RoundedRectangle(cornerRadius: 22))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    holdButton
                }
                .padding(20)
            }
            .navigationBarBackButtonHidden(false)
            .preferredColorScheme(.dark)
        }

        /// Two seconds of holding, then Trio's treatment screen opens with no carbs.
        private var holdButton: some View {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 20)
                    .fill(SweetMirandaPalette.cardStrong)
                GeometryReader { geo in
                    RoundedRectangle(cornerRadius: 20)
                        .fill(SweetMirandaPalette.amber.opacity(0.35))
                        .frame(width: geo.size.width * progress)
                }
                Text(holding ? "Keep holding…" : "Hold 2 seconds for a correction")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(SweetMirandaPalette.text)
                    .frame(maxWidth: .infinity)
            }
            .frame(height: 58)
            .contentShape(RoundedRectangle(cornerRadius: 20))
            .onLongPressGesture(minimumDuration: 2, maximumDistance: 40) {
                progress = 1
                onContinue()
            } onPressingChanged: { pressing in
                holding = pressing
                withAnimation(pressing ? .linear(duration: 2) : .easeOut(duration: 0.2)) {
                    progress = pressing ? 1 : 0
                }
            }
            .accessibilityLabel("Hold for two seconds to open a correction with no carbs")
        }
    }
}

// MARK: - Activity Mode + Dream Mode

/// Her two mode buttons. Wilson 2026-09-27 (build 15): Activity Mode = target 150, insulin unchanged
/// (Omnipod 5 Activity); Dream Mode = no insulin, for swimming, hard exercise or a low on the way.
/// Both start with a 2-second hold, then she picks how long.
enum SweetMirandaMode: String, CaseIterable, Identifiable, Hashable {
    case activity
    case dream

    var id: String { rawValue }
    var presetName: String { self == .activity ? "Activity Mode" : "Dream Mode" }
    /// Activity: any Trio override preset whose name contains one of these (case-insensitive) is hers.
    var keywords: [String] { self == .activity ? ["activity", "sport", "exercise"] : [] }
    var icon: String { self == .activity ? "figure.run" : "moon.zzz.fill" }
    var tint: Color { self == .activity ? SweetMirandaPalette.mint : SweetMirandaPalette.lilac }
    /// Minutes she can pick after the hold. Activity: every 15 min up to 8 h (wheel picker), and NO
    /// "until I stop it" (Wilson 2026-11-11 — one left on for 23 days held her target at 150 around
    /// the clock; he first said 3 h, then "do 8 hours, max").
    /// Dream never runs past 2 h.
    var choices: [Int] { self == .activity ? SweetMirandaActivity.choices : SweetMirandaDreamMode.choices }

    func matches(_ name: String) -> Bool { keywords.contains { name.localizedCaseInsensitiveContains($0) } }

    static func choiceLabel(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        switch (h, m) {
        case (0, _): return "\(m) minutes"
        case (1, 0): return "1 hour"
        case (_, 0): return "\(h) hours"
        default: return "\(h) h \(m) min"
        }
    }
}

/// Activity Mode runs Trio's own override preset, so it shows in Trio ▸ Adjustments, on the chart
/// and in Nightscout like any override. A preset her parents made (name has activity / sport /
/// exercise) keeps their numbers; if the phone has none, it is created once with Wilson's numbers.
enum SweetMirandaActivity {
    /// Wilson 2026-09-27: target 150 mg/dL, insulin unchanged — like Omnipod 5 Activity.
    static let defaultTarget: Decimal = 150

    /// Activity Mode never runs longer than this (8 h) — not from her button, not from Trio's own
    /// Adjustments screen, not from a remote. `enforceLimit` stops anything that tries.
    static let maxMinutes = 480
    static let stepMinutes = 15
    static let choices = Array(stride(from: stepMinutes, through: maxMinutes, by: stepMinutes))

    /// Posts a Nightscout note (set by `SweetMirandaSyncManager.start()`, which owns the uploader),
    /// so WilHQ can show Luna running on the parents' loop screen while it is on.
    static var postNote: ((String) -> Void)?
    static func note(_ text: String) { postNote?("Sweet Miranda: \(text)") }

    /// Returns the preset id after writing the length she picked onto it (15 min … 8 h, never open-ended).
    @MainActor static func prepare(resolver: Resolver, minutes: Int) async throws -> String {
        let minutes = min(max(minutes, stepMinutes), maxMinutes)
        guard let storage = resolver.resolve(OverrideStorage.self) else { throw SMModeError.unavailable }
        if try await preset(storage) == nil {
            try await storage.storeOverride(override: Override(
                name: SweetMirandaMode.activity.presetName,
                enabled: false,
                date: Date(),
                duration: Decimal(minutes),
                indefinite: false,
                percentage: 100,
                smbIsOff: false,
                isPreset: true,
                id: UUID().uuidString,
                overrideTarget: true,
                target: defaultTarget,
                advancedSettings: false,
                isfAndCr: true,
                isf: true,
                cr: true,
                smbIsScheduledOff: false,
                start: 0,
                end: 0,
                smbMinutes: 0,
                uamMinutes: 0
            ))
        }
        guard let row = try await preset(storage), let id = row.id else { throw SMModeError.unavailable }
        row.indefinite = false
        row.duration = NSDecimalNumber(value: minutes)
        let context = CoreDataStack.shared.persistentContainer.viewContext
        if context.hasChanges { try context.save() }
        return id
    }

    /// The Activity Mode running right now: when it started and when it ends (never past 8 h).
    struct Running: Equatable {
        let start: Date
        let end: Date
        /// The override as stored asks for longer than 8 h (or "until stopped").
        let overLimit: Bool
    }

    @MainActor static func running(_ overrides: [OverrideStored]) -> Running? {
        guard let o = overrides.first(where: { $0.enabled && SweetMirandaMode.activity.matches($0.name ?? "") }),
              let start = o.date else { return nil }
        let raw = o.indefinite ? Int.max : (o.duration?.intValue ?? Int.max)
        let asked = raw > 0 ? raw : Int.max
        let minutes = min(asked, maxMinutes)
        return Running(start: start, end: start.addingTimeInterval(TimeInterval(minutes * 60)), overLimit: asked > maxMinutes)
    }

    private static var enforcing = false
    private static var lastEnforce = Date.distantPast

    /// Stops Activity Mode when the time she picked is up (never later than 8 hours), however it was
    /// started (her button, Trio's own Adjustments screen, a remote, or an old "until I stop it").
    ///
    /// 🪤 Trio does NOT end a timed override by itself: `NSPredicate.lastActiveOverride` keeps any
    /// enabled override "active" for a whole day, and the algorithm reads only `enabled`. Before
    /// 1.0.25 this check acted only past 8 h, so every 2–6 h Activity Mode in December kept her
    /// target at 150 until someone tapped stop (12/07: 6 h 26 min past the time she picked).
    /// Safe to call as often as you like; it only looks once a minute. It never starts anything
    /// and never touches a dose.
    @MainActor static func enforceLimit(storage: OverrideStorage, manager: AdjustmentManager) async {
        guard !enforcing, Date().timeIntervalSince(lastEnforce) > 55 else { return }
        enforcing = true
        lastEnforce = Date()
        defer { enforcing = false }
        guard let id = try? await storage.fetchLatestActiveOverride() else { return }
        let context = CoreDataStack.shared.persistentContainer.viewContext
        guard let o = try? context.existingObject(with: id) as? OverrideStored,
              o.enabled, SweetMirandaMode.activity.matches(o.name ?? ""),
              let start = o.date else { return }
        let asked = o.indefinite ? Int.max : (o.duration?.intValue ?? Int.max)
        // A duration of 0 is not a length anyone picked — treat it like "until stopped" (8 h cap).
        let picked = asked > 0 ? asked : Int.max
        let limit = min(picked, maxMinutes)
        guard Date().timeIntervalSince(start) >= TimeInterval(limit * 60) else { return }
        let why = picked > maxMinutes ? "8-hour limit" : "time up"
        do {
            try await manager.cancelOverride(source: .app, waitForUpload: false)
            debug(.apsManager, "SweetMiranda: Activity Mode stopped, \(why) after \(limit) min (started \(start))")
            note("Activity Mode off \(why)")
        } catch {
            debug(.apsManager, "SweetMiranda: couldn't stop Activity Mode at its limit: \(error)")
        }
    }

    @MainActor private static func preset(_ storage: OverrideStorage) async throws -> OverrideStored? {
        let context = CoreDataStack.shared.persistentContainer.viewContext
        for objectID in try await storage.fetchForOverridePresets() {
            if let o = try? context.existingObject(with: objectID) as? OverrideStored,
               SweetMirandaMode.activity.matches(o.name ?? "")
            {
                return o
            }
        }
        return nil
    }
}

enum SMModeError: LocalizedError {
    case unavailable
    case alreadyPaused
    case noPod

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Trio isn't ready yet — try again in a moment."
        case .alreadyPaused: return "Your pod is already paused. Resume it from the pod screen first."
        case .noPod: return "No pod is connected."
        }
    }
}

/// Dream Mode: no insulin for a time she picks (30 min / 1 h / 2 h — never longer), then insulin
/// comes back by itself. It is Trio's own pod pause (`APSManager.suspendDelivery`), because an
/// override can't go below 40 %. The end time is kept on the phone; every new G6 reading (every
/// 5 min, phone locked or not) and the open home screen check it and resume the pod on time,
/// retrying on the next reading if the pod can't be reached. The Odysseus watchdog WhatsApps Wilson
/// if the pod stays paused past the longest choice. It never sends anything to her.
final class SweetMirandaDreamMode: ObservableObject {
    static let shared = SweetMirandaDreamMode()
    static let choices = [30, 60, 120]
    static let maxMinutes = 120

    @Published private(set) var resumeAt: Date?
    private var startedAt: Date?
    private var resuming = false

    /// Posts a Nightscout note. Set by `SweetMirandaSyncManager.start()`, which owns the uploader.
    /// A pod pause reaches Nightscout only as a bare `PumpSuspend`, which a pod change looks exactly
    /// like — these notes are what let the WilHQ trace say "Dream Mode" and mean it.
    var postNote: ((String) -> Void)?

    private func note(_ text: String) {
        postNote?("Sweet Miranda: \(text)")
    }

    private enum Key {
        static let resumeAt = "sweetMiranda.dream.resumeAt"
        static let startedAt = "sweetMiranda.dream.startedAt"
    }

    private init() {
        let d = UserDefaults.standard
        resumeAt = d.object(forKey: Key.resumeAt) as? Date
        startedAt = d.object(forKey: Key.startedAt) as? Date
    }

    var isOn: Bool { resumeAt != nil }

    @MainActor func start(minutes: Int, apsManager: APSManager) async throws {
        guard !apsManager.isSuspended else { throw SMModeError.alreadyPaused }
        let m = min(max(minutes, 1), Self.maxMinutes)
        try await Self.pump(apsManager) { $0.suspendDelivery(completion: $1) }
        let now = Date()
        remember(started: now, resume: now.addingTimeInterval(TimeInterval(m * 60)))
        debug(.apsManager, "SweetMiranda: Dream Mode on — pod paused for \(m) min")
        note("Dream Mode on \(m)")
    }

    @MainActor func stop(apsManager: APSManager) async throws {
        try await Self.pump(apsManager) { $0.resumeDelivery(completion: $1) }
        remember(started: nil, resume: nil)
        debug(.apsManager, "SweetMiranda: Dream Mode off — insulin resumed by her")
        note("Dream Mode off stopped")
    }

    /// Resume the pod once the time is up. Safe to call as often as you like.
    @MainActor func tick(apsManager: APSManager) async {
        guard let resumeAt, !resuming else { return }
        // Resumed some other way (pod screen, new pod): forget Dream Mode. The grace keeps a
        // just-started pause from being cleared before the pump reports "suspended".
        if !apsManager.isSuspended, let startedAt, Date().timeIntervalSince(startedAt) > 180 {
            remember(started: nil, resume: nil)
            note("Dream Mode off elsewhere")
            return
        }
        guard Date() >= resumeAt else { return }
        resuming = true
        defer { resuming = false }
        do {
            try await Self.pump(apsManager) { $0.resumeDelivery(completion: $1) }
            remember(started: nil, resume: nil)
            debug(.apsManager, "SweetMiranda: Dream Mode time up — insulin resumed")
            note("Dream Mode off time up")
        } catch {
            // Keep the end time: the next glucose reading tries again.
            debug(.apsManager, "SweetMiranda: Dream Mode resume failed, will retry: \(error)")
        }
    }

    /// The pod's own suspend / resume (LoopKit `PumpManager`), the same calls Trio's pump screen makes.
    private static func pump(
        _ apsManager: APSManager,
        _ command: @escaping (PumpManagerUI, @escaping (Error?) -> Void) -> Void
    ) async throws {
        guard let pumpManager = apsManager.pumpManager else { throw SMModeError.noPod }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            command(pumpManager) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    @MainActor private func remember(started: Date?, resume: Date?) {
        startedAt = started
        resumeAt = resume
        let d = UserDefaults.standard
        d.set(started, forKey: Key.startedAt)
        d.set(resume, forKey: Key.resumeAt)
    }
}

/// What a Trio override preset does, for the "Start …?" question.
struct SMModePreset {
    let id: String
    let name: String
    let percentage: Double
    let target: Decimal?
    let minutes: Decimal?
    let indefinite: Bool
}

// MARK: - Her name

/// Luna's paw print after her name, in the same glossy pink as the letters.
struct SweetMirandaPaw: View {
    var body: some View {
        ZStack {
            Image(systemName: "pawprint.fill")
                .font(.system(size: 22, weight: .black))
                .foregroundStyle(SweetMirandaPalette.pinkDeep)
                .offset(x: 1.2, y: 2.4)
            Image(systemName: "pawprint.fill")
                .font(.system(size: 22, weight: .black))
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color(red: 1.0, green: 0.80, blue: 0.91), SweetMirandaPalette.pink],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
        .rotationEffect(.degrees(-18))
        .shadow(color: SweetMirandaPalette.pink.opacity(0.55), radius: 8, y: 2)
        .padding(.leading, -2)
        .accessibilityHidden(true)
    }
}

/// Her name in bubbly pink 3-D letters: a darker extruded side, a glossy pink face, a white
/// shine on the upper half and a soft glow.
struct SweetMirandaBubbleName: View {
    let text: String

    private var font: Font { .system(size: 30, weight: .black, design: .rounded) }

    var body: some View {
        ZStack {
            ForEach(Array((1 ... 4).reversed()), id: \.self) { i in
                Text(text)
                    .font(font)
                    .foregroundStyle(SweetMirandaPalette.pinkDeep)
                    .offset(x: CGFloat(i) * 0.6, y: CGFloat(i) * 1.2)
            }
            Text(text)
                .font(font)
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color(red: 1.0, green: 0.80, blue: 0.91), SweetMirandaPalette.pink],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            Text(text)
                .font(font)
                .foregroundStyle(
                    LinearGradient(colors: [.white.opacity(0.8), .white.opacity(0)], startPoint: .top, endPoint: .center)
                )
        }
        .shadow(color: SweetMirandaPalette.pink.opacity(0.55), radius: 10, y: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(text))
    }
}

// MARK: - Luna running = Activity Mode is on

/// Wilson 2026-11-11: "a 3D animation of Luna running that shows activity mode … so this won't
/// happen again." Sits at the top of her home screen whenever Activity Mode is on: Luna (the same
/// 3D dog as the desktop pet, pre-rendered from its SceneKit model — 16 frames in `luna_run`)
/// runs on a moving track, with when it ends and a bar that empties toward the end. Display only.
struct SweetMirandaActivityBanner: View {
    let run: SweetMirandaActivity.Running

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { ctx in
            let now = ctx.date
            let total = max(run.end.timeIntervalSince(run.start), 60)
            let left = max(run.end.timeIntervalSince(now), 0)
            HStack(spacing: 12) {
                SweetMirandaLunaRunner(height: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Activity Mode is on")
                        .font(.system(size: 15, weight: .heavy, design: .rounded))
                        .foregroundStyle(SweetMirandaPalette.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text("Target 150 · ends \(run.end.formatted(date: .omitted, time: .shortened)) · \(Self.left(left))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SweetMirandaPalette.ink.opacity(0.75))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(SweetMirandaPalette.ink.opacity(0.15))
                            Capsule().fill(SweetMirandaPalette.ink.opacity(0.55))
                                .frame(width: geo.size.width * CGFloat(left / total))
                        }
                    }
                    .frame(height: 6)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 18)
                    .fill(SweetMirandaPalette.mint)
                    .shadow(color: SweetMirandaPalette.mint.opacity(0.55), radius: 10)
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("Activity Mode is on. Ends \(run.end.formatted(date: .omitted, time: .shortened))."))
        }
    }

    static func left(_ seconds: TimeInterval) -> String {
        let m = Int((seconds / 60).rounded(.up))
        if m <= 0 { return "ending now" }
        if m < 60 { return "\(m) min left" }
        return m % 60 == 0 ? "\(m / 60) h left" : "\(m / 60) h \(m % 60) min left"
    }
}

/// Luna running in place on a scrolling track. 16-frame sprite sheet `luna_run` (254×240 px per
/// frame); Reduce Motion shows her standing still on the first frame.
struct SweetMirandaLunaRunner: View {
    var height: CGFloat = 58
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let frames = 16
    private static let aspect: CGFloat = 254.0 / 240.0
    /// Frames per second — one stride ≈ 0.7 s, a happy trot rather than a sprint.
    private static let fps = 22.0

    var body: some View {
        let w = height * Self.aspect
        TimelineView(.animation(minimumInterval: 1.0 / Self.fps, paused: reduceMotion)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let i = reduceMotion ? 0 : Int(t * Self.fps) % Self.frames
            ZStack(alignment: .bottom) {
                // the ground slides backwards under her
                Canvas { g, size in
                    let shift = reduceMotion ? 0 : CGFloat((t * 46).truncatingRemainder(dividingBy: 16))
                    var x = -shift
                    while x < size.width {
                        g.fill(
                            Path(roundedRect: CGRect(x: x, y: size.height - 3, width: 8, height: 2.5), cornerRadius: 1.2),
                            with: .color(SweetMirandaPalette.ink.opacity(0.35))
                        )
                        x += 16
                    }
                }
                Image("luna_run")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: w * CGFloat(Self.frames), height: height)
                    .offset(x: -CGFloat(i) * w)
                    .frame(width: w, height: height, alignment: .leading)
                    .clipped()
            }
            .frame(width: w + 8, height: height)
        }
        .accessibilityHidden(true)
    }
}

/// Activity Mode's "for how long?" — one wheel, 15 minutes to 8 hours in 15-minute steps, nothing
/// open-ended (Wilson 2026-11-11). Remembers her last pick. Starting it is the only action here.
struct SweetMirandaActivityLengthPicker: View {
    @Binding var minutes: Int
    let summary: String
    let onStart: (Int) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                SweetMirandaLunaRunner(height: 46)
                Text("Activity Mode — for how long?")
                    .font(.system(size: 18, weight: .heavy, design: .rounded))
                    .foregroundStyle(SweetMirandaPalette.mint)
                Spacer(minLength: 0)
            }
            Picker("How long", selection: $minutes) {
                ForEach(SweetMirandaActivity.choices, id: \.self) { m in
                    Text(SweetMirandaMode.choiceLabel(m))
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .tag(m)
                }
            }
            .pickerStyle(.wheel)
            .frame(height: 140)
            .onAppear {
                if !SweetMirandaActivity.choices.contains(minutes) { minutes = 60 }
            }
            Text(summary)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SweetMirandaPalette.muted)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Cancel", role: .cancel, action: onCancel)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(RoundedRectangle(cornerRadius: 14).fill(SweetMirandaPalette.muted.opacity(0.18)))
                Button {
                    onStart(minutes)
                } label: {
                    Text("Start · \(SweetMirandaMode.choiceLabel(minutes))")
                        .font(.system(size: 16, weight: .heavy, design: .rounded))
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .foregroundStyle(SweetMirandaPalette.ink)
                        .background(RoundedRectangle(cornerRadius: 14).fill(SweetMirandaPalette.mint))
                }
            }
        }
        .padding(20)
        .background(SweetMirandaPalette.ground.ignoresSafeArea())
    }
}
