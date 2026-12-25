// ARToronto: pick a scale at launch. CITY (Toronto or Kitchener lots + zoning), ART (STREET and BODY), PET (Firepearl), SCAN (Scan.swift).
import SwiftUI
import RealityKit
import ARKit
import Combine
import UniformTypeIdentifiers

final class AppState: ObservableObject {
    enum Scale: String, CaseIterable { case city = "CITY", art = "ART", pet = "PET", scan = "SCAN" }
    enum Mode: String, CaseIterable { case city = "CITY", street = "STREET", body = "BODY", pet = "PET" }
    enum Pick { case site, avatar, splat, fit, stuffy }

    /// nil = the launch chooser is showing and no AR session runs.
    @Published var scale: Scale?
    @Published var mode = Mode.street
    @Published var panelOpen = true
    var runMode: ((Mode) -> Void)?
    var pauseAll: (() -> Void)?

    let city = CityLayer()
    @Published var cityText = "CITY"
    @Published var pointText = "nothing yet"
    @Published var cityLines = true
    @Published var cityBlocks = true
    @Published var cardLines: [String] = []
    @Published var cardColour = UIColor.white
    @Published var cityBadge = "WAITING FOR GPS"
    @Published var cityBadgeLevel = 0
    /// FIT: Skyewriter's Downtown fourplex test-fitted on the lot you point at (Fit.swift).
    let fit = FitLayer()
    @Published var fitOn = false
    @Published var fitText = "off"
    @Published var fitChoice: FitChoice?
    @Published var fitSetback: Float = 4.5
    /// SELECT / DESELECT: the assembled site's line ("" = nothing selected) and its lot count.
    @Published var siteText = ""
    @Published var siteCount = 0
    /// NIGHT (GPS + compass) and PINS: placing the lots by hand when Apple can't localize (City.swift).
    @Published var cityNight = false
    @Published var pinPrompt = ""
    @Published var pinStep = CityLayer.PinStep.none
    @Published var pinCount = 0

    @Published var tracking = "starting…"
    @Published var trailing = false
    @Published var trailCount = 0
    @Published var lastChakra = ""
    @Published var crawling = false
    @Published var site = "none"
    @Published var follower = true
    @Published var heart = true
    var clearRequests = 0

    @Published var body = "looking for a person…"
    @Published var placement = BlockFigure.Placement.beside
    @Published var size: Float = 1
    @Published var occlude = true

    @Published var avatar = "none"
    @Published var wear = true

    @Published var picking = false
    var pick = Pick.site
    @Published var liveFPS = 1.0

    @Published var procession = true
    @Published var siteVisible = UserDefaults.standard.object(forKey: "siteVisible") as? Bool ?? true {
        didSet { UserDefaults.standard.set(siteVisible, forKey: "siteVisible") }
    }
    @Published var capturedWalk = true
    @Published var procCount = 5
    @Published var procSpacing: Float = 1.5
    @Published var procSpeed: Float = 0.9
    @Published var walkText = "none (GO, walk, STOP with a site loaded)"
    @Published var occlusion = ""
    var avatarModel: AvatarModel?
    var avatarVersion = 0
    var walkPoints: [SIMD3<Float>] = []

    struct Loupe {
        let image: CGImage
        let scale: CGFloat
        let tap: CGPoint
        let origin: SIMD3<Float>
        let d0: SIMD3<Float>
        let dx: SIMD3<Float>
        let dy: SIMD3<Float>
    }
    @Published var loupe: Loupe?
    @Published var loupeOffset = CGSize.zero

    let placer = SitePlacer()
    let figure = BlockFigure()
    let walker = Walker()
    let look = LookClient()
    let splat = SplatProbe()
    @Published var splatText = ""
    @Published var splatVisible = UserDefaults.standard.object(forKey: "splatVisible") as? Bool ?? true {
        didSet { UserDefaults.standard.set(splatVisible, forKey: "splatVisible") }
    }
    /// A scanned stuffy the figure can wear instead of the avatar and block head (Stuffy.swift).
    let stuffy = StuffyLayer()
    @Published var stuffyName = ""
    @Published var stuffyText = ""
    @Published var stuffyOn = UserDefaults.standard.bool(forKey: "stuffyOn") {
        didSet { UserDefaults.standard.set(stuffyOn, forKey: "stuffyOn"); stuffy.on = stuffyOn; if !stuffyOn { stuffy.hide() } }
    }
    let dragon = Dragon()
    @Published var dragonMode = Dragon.Mode(rawValue: UserDefaults.standard.string(forKey: "dragonMode") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(dragonMode.rawValue, forKey: "dragonMode") }
    }
    @Published var dragonText = ""
    @Published var dragonTalks = UserDefaults.standard.object(forKey: "dragonTalks") as? Bool ?? true {
        didSet { UserDefaults.standard.set(dragonTalks, forKey: "dragonTalks") }
    }
    @Published var dragonVoice = UserDefaults.standard.object(forKey: "dragonVoice") as? Bool ?? true {
        didSet { UserDefaults.standard.set(dragonVoice, forKey: "dragonVoice") }
    }
    @Published var dragonSounds = UserDefaults.standard.object(forKey: "dragonSounds") as? Bool ?? true {
        didSet { UserDefaults.standard.set(dragonSounds, forKey: "dragonSounds") }
    }
    var fireRequests = 0
    let sky = SkyLink()
    let surfaces = Surfaces()
    @Published var surfacesText = ""
    @Published var skyConnectOpen = false
    weak var arView: ARView?
    var siteFile: SiteFile?
    var forgetWalk = false
}

struct ContentView: View {
    @StateObject private var state = AppState()
    @State private var skyAddress = ""
    @State private var skyPin = ""

    var body: some View {
        ZStack(alignment: .bottom) {
            ARViewContainer(state: state).ignoresSafeArea()

            if state.scale == .city {
                Reticle().frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea().allowsHitTesting(false)
            }

            if state.scale == nil {
                ScaleChooser { choose($0) }
            } else if state.scale == .scan {
                // SCAN runs its own AR session (Scan.swift); the main one is paused underneath.
                ScanView(look: state.look) { changeScale() }
            } else {
            // Everything sits at the bottom, controls lowest, so the upper screen is clear for looking
            // (David, 2026-11-29). Top to bottom: lot card, badge, HUD, LOOK bar + panel toggle, controls.
            VStack(alignment: .trailing, spacing: 8) {
                if state.scale == .city {
                    VStack(spacing: 6) {
                        if !state.cardLines.isEmpty {
                            LotCard(lines: state.cardLines, colour: Color(uiColor: state.cardColour))
                        }
                        PlacementBadge(text: state.cityBadge, level: state.cityBadgeLevel)
                    }
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                }
                if state.mode == .body && !state.body.hasPrefix("tracked") {
                    Text("Looking for a person. Show them head to toe, 2 to 4 m away.")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.black.opacity(0.55), in: Capsule())
                        .frame(maxWidth: .infinity)
                        .allowsHitTesting(false)
                }
                if state.panelOpen { hud }
                HStack(alignment: .top, spacing: 8) {
                    LookBar(look: state.look, app: "artoronto", fps: state.liveFPS, info: lookInfo) { done in
                        if let v = state.arView {
                            v.snapshot(saveToHDR: false) { image in
                                state.splat.captureOverlay { overlay in
                                    state.stuffy.captureOverlay { worn in
                                        done(SplatProbe.compose(SplatProbe.compose(image, overlay), worn))
                                    }
                                }
                            }
                        } else { done(nil) }
                    }
                    if !state.panelOpen && state.scale == .pet && state.dragonMode != .off {
                        TalkButton(sky: state.sky, compact: true, begin: beginTalk, end: endTalk)
                    }
                    Button { state.panelOpen.toggle() } label: {
                        Image(systemName: state.panelOpen ? "chevron.down" : "slider.horizontal.3")
                            .font(.system(size: 17, weight: .bold))
                            .frame(width: 44, height: 44)
                            .foregroundStyle(.white)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                }
                if state.panelOpen { controls }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 2)
            }

            if let loupe = state.loupe {
                LoupeView(loupe: loupe, offset: $state.loupeOffset) { set in
                    if set {
                        let o = state.loupeOffset
                        let d = loupe.d0 + loupe.dx * Float(o.width) + loupe.dy * Float(o.height)
                        state.placer.nudgeTap(origin: loupe.origin, direction: simd_normalize(d))
                    }
                    state.loupe = nil
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 70)
            }
        }
        .fileImporter(isPresented: $state.picking, allowedContentTypes: [.json, .data, .item]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let saved: URL
            switch state.pick {
            case .site: saved = Self.savedSite
            case .avatar: saved = Self.savedAvatar
            case .splat: saved = Self.savedSplat
            case .fit: saved = FitLayer.savedModel
            case .stuffy: saved = Self.savedStuffy
            }
            try? FileManager.default.removeItem(at: saved)
            let from = (try? FileManager.default.copyItem(at: url, to: saved)) != nil ? saved : url
            switch state.pick {
            case .site: loadSite(from: from)
            case .avatar: loadAvatar(from: from, label: url.lastPathComponent)
            case .splat:
                UserDefaults.standard.set(url.lastPathComponent, forKey: "splatName")
                state.splat.load(url: from, label: url.lastPathComponent)
            case .fit: state.fit.modelReplaced()
            case .stuffy: loadStuffy(from: from, wear: true)
            }
        }
        .alert("Connect Firepearl to Sky", isPresented: $state.skyConnectOpen) {
            TextField("Sky's web address", text: $skyAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField("PIN", text: $skyPin)
                .keyboardType(.numberPad)
            Button("Connect") {
                state.sky.connect(server: skyAddress, pin: skyPin) { ok in
                    if ok { state.dragon.reply("I'm awake! Hi \(FirepearlVoice.friend)!", action: "hop") }
                }
                skyPin = ""
            }
            Button("Cancel", role: .cancel) { skyPin = "" }
        } message: {
            Text("Sky is Firepearl's mind. Type the address and PIN once; the phone remembers.")
        }
        .onAppear {
            let fm = FileManager.default
            if fm.fileExists(atPath: Self.savedAvatar.path) { loadAvatar(from: Self.savedAvatar, label: "last avatar") }
            if fm.fileExists(atPath: Self.savedSite.path) { loadSite(from: Self.savedSite) }
            if fm.fileExists(atPath: Self.savedSplat.path) {
                state.splat.load(url: Self.savedSplat, label: UserDefaults.standard.string(forKey: "splatName") ?? "last splat")
            }
            if let url = StuffyLayer.find() { loadStuffy(from: url, wear: state.stuffyOn) }
        }
    }

    private func choose(_ s: AppState.Scale) {
        if s == .scan {
            state.pauseAll?()
            state.scale = .scan
            return
        }
        let m: AppState.Mode = s == .city ? .city : (s == .pet ? .pet : .street)
        state.mode = m
        state.scale = s
        state.panelOpen = true
        state.runMode?(m)
    }

    private func changeScale() {
        state.pauseAll?()
        state.scale = nil
    }

    @ViewBuilder private var controls: some View {
        switch state.scale {
        case .city: cityControls
        case .pet: petControls
        default: artControls
        }
    }

    private var cityControls: some View {
        VStack(spacing: 8) {
            if !state.pinPrompt.isEmpty {
                Text(state.pinPrompt)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.yellow.opacity(state.pinStep == .none ? 0.0 : 0.35), in: RoundedRectangle(cornerRadius: 10))
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 8) {
                if state.pinStep == .none {
                    button(state.cityNight ? "🌙 NIGHT ✓" : "🌙 NIGHT", state.cityNight ? .purple : .gray) {
                        if state.cityNight { state.city.apple() } else { state.city.night() }
                    }
                    button(state.pinCount > 0 ? "📌 PIN \(state.pinCount)" : "📌 PIN", state.pinCount > 0 ? .yellow : .gray,
                           text: state.pinCount > 0 ? .black : .white) { state.city.beginPin() }
                } else {
                    if state.pinStep == .world {
                        button("I'M HERE", .yellow, text: .black) { state.city.pinHere() }
                    }
                    button("CANCEL", .gray) { state.city.cancelPin() }
                }
            }
            if state.fitOn {
                HStack(spacing: 8) {
                    Text(String(format: "setback %.2f m", state.fitSetback))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                    Slider(value: $state.fitSetback, in: 0...12, step: 0.25)
                }
                .padding(6)
                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                // Skyewriter's stack: storeys (cycles 1-4), bays, foundation, porch type. FIT picks them for
                // the site (most floors under the HT, most bays the frontage takes); these change them.
                if let c = state.fitChoice {
                    HStack(spacing: 6) {
                        button("\(c.storeys) ST ↻", .indigo) { state.fit.cycleStoreys() }
                        button("− BAY", .gray) { state.fit.addBay(-1) }
                        button("\(c.bays) BAY +", .gray) { state.fit.addBay(1) }
                        button(c.foundation == "basement" ? "BSMT" : "GRADE", .brown) { state.fit.toggleFoundation() }
                        button(c.foundation == "basement" ? "PCH \(c.porch)" : "NO PCH", .teal) { state.fit.cyclePorch() }
                    }
                }
            }
            HStack(spacing: 8) {
                button(state.siteCount > 0 ? "＋ SELECT \(state.siteCount)" : "＋ SELECT", state.siteCount > 0 ? .white : .gray,
                       text: state.siteCount > 0 ? .black : .white) { state.city.select() }
                button("－ DESELECT", .gray) { state.city.deselect() }
                button(state.fitOn ? "🏠 FIT ✓" : "🏠 FIT", state.fitOn ? .green : .gray) { state.fit.toggle() }
            }
            HStack(spacing: 8) {
                menu
                button(state.cityBlocks ? "BLOCKS ✓" : "BLOCKS ✗", state.cityBlocks ? .orange : .gray) { state.cityBlocks.toggle() }
                button(state.cityLines ? "LINES ✓" : "LINES ✗", state.cityLines ? .teal : .gray) { state.cityLines.toggle() }
                button("RESYNC ⟳", .blue) { state.city.resync() }
            }
        }
    }

    private var petControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                menu
                button("🐉 \(state.dragonMode.rawValue)", state.dragonMode == .off ? .gray : .orange) {
                    let all = Dragon.Mode.allCases
                    state.dragonMode = all[(all.firstIndex(of: state.dragonMode)! + 1) % all.count]
                }
                button("🔥 FIRE", .red) { state.fireRequests += 1 }
            }
            if state.dragonMode != .off {
                TalkButton(sky: state.sky, begin: beginTalk, end: endTalk)
            }
        }
    }

    private var artControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                menu
                if state.mode == .street {
                    button(state.trailing ? "STOP" : "GO", state.trailing ? .red : .green) { state.trailing.toggle() }
                    button("CLEAR", .gray) {
                        state.trailing = false
                        state.clearRequests += 1
                    }
                } else {
                    button(state.placement.rawValue, .orange) {
                        state.placement = state.placement == .beside ? .on : .beside
                    }
                    button(sizeText, .teal) {
                        state.size = state.size == 1 ? 2 : (state.size == 2 ? 0.5 : 1)
                    }
                }
            }
            HStack(spacing: 8) {
                if state.mode == .street {
                    button("SITE ⇩", .red) { state.pick = .site; state.picking = true }
                    button("NUDGE ✛", .yellow, text: .black) { state.placer.startNudge() }
                    button(state.follower ? "FOLLOW ✓" : "FOLLOW ✗", state.follower ? .pink : .gray) { state.follower.toggle() }
                } else {
                    button(state.occlude ? "OCCLUDE ✓" : "OCCLUDE ✗", state.occlude ? .purple : .gray) { state.occlude.toggle() }
                    button("AVATAR ⇩", .indigo) { state.pick = .avatar; state.picking = true }
                    button(state.wear ? "WEAR ✓" : "WEAR ✗", state.wear ? .pink : .gray) { state.wear.toggle() }
                }
            }
            // Two separate buttons: worn needs BODY (it finds a person), following is STREET (it follows the phone).
            // One button for both left her standing beside the person (David, 2026-12-12).
            HStack(spacing: 8) {
                button("🧸 WEAR \(stuffyTitle) \(worn ? "✓" : "✗")", worn ? .brown : .gray) { useStuffy(on: !worn, as: .body) }
                button("🧸 \(stuffyTitle) FOLLOWS \(follows ? "✓" : "✗")", follows ? .brown : .gray) { useStuffy(on: !follows, as: .street) }
            }
            if state.mode == .street {
                HStack(spacing: 8) {
                    button(state.heart ? "💚 CIRCLE ✓" : "💚 CIRCLE ✗", state.heart ? .green : .gray) { state.heart.toggle() }
                    button(state.splatVisible ? "👤 GUY ✓" : "👤 GUY ✗", state.splatVisible ? .indigo : .gray) { state.splatVisible.toggle() }
                }
            }
        }
    }

    private var menu: some View {
        Menu {
            switch state.scale {
            case .city: cityMenu
            case .pet: petMenu
            default: artMenu
            }
            Button("Change scale…") { changeScale() }
            Menu("More") {
                Picker("LIVE frames", selection: $state.liveFPS) {
                    Text("LIVE 0.5 / s").tag(0.5)
                    Text("LIVE 1 / s").tag(1.0)
                    Text("LIVE 2 / s").tag(2.0)
                }
            }
        } label: {
            Text("☰ \(state.mode.rawValue)")
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 36)
                .foregroundStyle(.white)
                .background(Color.blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        }
        .menuOrder(.priority)   // first items nearest the button, so the scale's own items need no scroll
    }

    // Kept short so it opens without scrolling: the HUD republishes many times a second, which rebuilds
    // this menu and snaps a scrolled menu back to where it opened, so David couldn't reach the last
    // item, "Load fourplex from Files…" (2026-11-29). The menu opens upward from the button with the
    // first items nearest it (.priority), so the fourplex goes first. BLOCKS and LINES are buttons,
    // so their toggles are gone from here, as is the one-city picker.
    @ViewBuilder private var cityMenu: some View {
        Menu("Fourplex (FIT)") {
            Button("Load fourplex from Files…") { state.pick = .fit; state.picking = true }
            Button("Fetch fourplex from the studio") { state.fit.prefetch() }
            Button("Setback back to 4.5 m") { state.fitSetback = 4.5 }
        }
        Menu("Night / pins") {
            Button(state.cityNight ? "Back to Apple localization" : "NIGHT: place by GPS + compass") {
                if state.cityNight { state.city.apple() } else { state.city.night() }
            }
            Button("PIN a lot corner") { state.city.beginPin() }
            Button("Clear pins") { state.city.clearPins() }
        }
        Button("Clear the selected site") { state.city.clearSelection() }
        Button("Resync: re-localize and reload here") { state.city.resync() }
        Button("Reload lots around me") { state.city.reload() }
    }

    @ViewBuilder private var petMenu: some View {
        Picker("Firepearl", selection: $state.dragonMode) {
            ForEach(Dragon.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        Button("Breathe fire 🔥") { state.fireRequests += 1 }
        Button("Connect to Sky…") { openSkyConnect() }
        Button("Disconnect from Sky") { state.sky.disconnect() }
        Toggle("Talks", isOn: $state.dragonTalks)
        Toggle("Purrs and chirps", isOn: $state.dragonSounds)
        Toggle("Dragon voice", isOn: $state.dragonVoice)
    }

    @ViewBuilder private var artMenu: some View {
            Picker("Mode", selection: $state.mode) {
                ForEach([AppState.Mode.street, .body], id: \.self) { Text($0.rawValue).tag($0) }
            }
            Menu("Splat") {
                Button("Place splat here") { state.splat.replace() }
                Button("Load splat…") { state.pick = .splat; state.picking = true }
                Toggle("Splat visible", isOn: $state.splatVisible)
            }
            Menu("Procession") {
                Toggle("Procession", isOn: $state.procession)
                Toggle("Captured walk (CMU)", isOn: $state.capturedWalk)
                Picker("Figures", selection: $state.procCount) {
                    ForEach([1, 3, 5, 8], id: \.self) { Text("\($0) figures").tag($0) }
                }
                Picker("Spacing", selection: $state.procSpacing) {
                    ForEach([Float(1.0), 1.5, 2.0, 3.0], id: \.self) { Text(String(format: "%.1f m apart", $0)).tag($0) }
                }
                Picker("Speed", selection: $state.procSpeed) {
                    ForEach([Float(0.6), 0.9, 1.2], id: \.self) { Text(String(format: "%.1f m/s", $0)).tag($0) }
                }
                Button("Forget saved walk") { state.walkPoints = []; state.walkText = "cleared"; state.clearRequests += 1; state.forgetWalk = true }
            }
            Menu("Figure") {
                Toggle("Figure follows me", isOn: $state.follower)
                Toggle("Wear avatar", isOn: $state.wear)
                Button("Load avatar…") { state.pick = .avatar; state.picking = true }
                Button("Load stuffy…") { state.pick = .stuffy; state.picking = true }
            }
            Menu("Site") {
                Toggle("Show site (box, lot line, peak)", isOn: $state.siteVisible)
                Button("Load site…") { state.pick = .site; state.picking = true }
                Button("Reset nudge") { state.placer.resetNudge() }
            }
            Toggle("Green circle (heart)", isOn: $state.heart)
    }

    private var hud: some View {
        VStack(alignment: .leading, spacing: 2) {
            if state.mode == .city {
                Text("tracking: \(state.tracking)")
                Text("city: \(state.cityText)")
                Text("pointing: \(state.pointText)")
                if !state.siteText.isEmpty { Text("site: \(state.siteText)") }
                Text("fit: \(state.fitText)")
            } else if state.mode == .pet {
                Text("tracking: \(state.tracking)")
            } else if state.mode == .street {
                Text("tracking: \(state.tracking)")
                Text("caterpillar: \(state.trailCount) · \(streetText)")
                Text("site: \(state.site)")
                Text("walk: \(state.walkText)")
                if !state.occlusion.isEmpty { Text("occlusion: \(state.occlusion)") }
            } else {
                Text(ARBodyTrackingConfiguration.isSupported ? "body: \(state.body)" : "body tracking not supported on this phone")
            }
            if state.mode == .pet {
                if !state.dragonText.isEmpty { Text("Firepearl: \(state.dragonText)") }
                if !state.surfacesText.isEmpty && state.dragonMode != .off { Text("surfaces: \(state.surfacesText)") }
            }
            if state.scale == .art {
                Text("avatar: \(state.avatar)")
                if !state.stuffyText.isEmpty { Text("stuffy: \(state.stuffyText)") }
                if !state.splatText.isEmpty { Text("splat: \(state.splatText)") }
            }
            Text("ARToronto · build \(BuildInfo.label)")
        }
        .font(.system(size: 10, design: .monospaced))
        .foregroundStyle(.white)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var streetText: String {
        if state.trailing { return "growing \(state.lastChakra)" }
        if state.crawling { return "crawling" }
        if state.trailCount > 0 { return "resting (8+ to crawl)" }
        return "press GO and walk"
    }

    private var stuffyTitle: String { state.stuffyName.isEmpty ? "STUFFY" : state.stuffyName.uppercased() }
    private var stuffyShown: Bool { state.stuffyOn && !state.stuffyName.isEmpty }
    private var worn: Bool { stuffyShown && state.mode == .body && state.placement == .on }
    private var follows: Bool { stuffyShown && state.mode == .street && state.follower }

    /// BODY: on the person the phone finds. STREET: the figure that follows the phone.
    private func useStuffy(on: Bool, as mode: AppState.Mode) {
        guard on else { state.stuffyOn = false; return }
        if mode == .body { state.placement = .on; state.size = 1 } else { state.follower = true }
        state.mode = mode
        if state.stuffy.loaded { state.stuffyOn = true; return }
        if let url = StuffyLayer.find() { loadStuffy(from: url, wear: true) } else { state.pick = .stuffy; state.picking = true }
    }

    private func loadStuffy(from url: URL, wear: Bool) {
        state.stuffy.load(url: url) { ok in
            state.stuffyName = state.stuffy.name
            if ok { state.stuffyOn = wear }
        }
    }

    private var sizeText: String {
        state.size == 2 ? "SIZE 2×" : (state.size == 0.5 ? "SIZE ½×" : "SIZE 1×")
    }

    private func lookInfo() -> [String: String] {
        ["scale": state.scale?.rawValue ?? "none", "city": state.cityText, "pointing": state.pointText,
         "fit": state.fitText, "setback": String(format: "%.2f", state.fitSetback),
         "stack": state.fitChoice.map { "\($0.bays) bays x \($0.storeys) st \($0.foundation), porch \($0.porch)" } ?? "fourplex",
         // named selected because the key site is the ART scale's site file below, and a dictionary
         // literal with a repeated key stops the app at runtime (builds 52-54 crashed on LOOK in CITY)
         "selected": state.siteText, "night": "\(state.cityNight)", "pins": "\(state.pinCount)", "pinPrompt": state.pinPrompt,
         "mode": state.mode.rawValue, "tracking": state.tracking, "site": state.site,
         "caterpillar": "\(state.trailCount) · \(streetText)", "follower": "\(state.follower)",
         "body": state.body, "placement": state.placement.rawValue, "size": "\(state.size)",
         "occlude": "\(state.occlude)", "wear": "\(state.wear)", "avatar": state.avatar, "stuffy": "\(state.stuffyOn) \(state.stuffyText)",
         "walk": state.walkText, "occlusion": state.occlusion, "splat": state.splatText,
         "dragon": "\(state.dragonMode.rawValue) · \(state.dragonText)", "sky": state.sky.status,
         "build": BuildInfo.label]
    }

    private func button(_ title: String, _ color: Color, text: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: 36)
                .foregroundStyle(text)
                .background(color.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private static var savedSite: URL { documents.appendingPathComponent("site.json") }
    private static var savedAvatar: URL { documents.appendingPathComponent("avatar.gltf") }
    private static var savedSplat: URL { documents.appendingPathComponent("probe.splat") }
    private static var savedStuffy: URL { documents.appendingPathComponent("costume.stuffy") }

    private func openSkyConnect() {
        skyAddress = state.sky.server
        skyPin = ""
        state.skyConnectOpen = true
    }

    private func beginTalk() {
        guard state.sky.connected else {
            if !state.skyConnectOpen { openSkyConnect() }
            return
        }
        state.sky.startListening()
        state.dragon.listening = true
    }

    private func endTalk() {
        guard state.sky.listening else { return }
        state.sky.stopListening { words in
            state.dragon.listening = false
            guard !words.isEmpty else {
                state.dragon.reply("Hmm? I didn't hear anything.", action: nil)
                return
            }
            state.dragon.thinking = true
            state.sky.send(words) { reply, action in
                state.dragon.reply(reply ?? "I can't reach my mind right now. Try again in a moment!", action: action)
            }
        }
    }

    private func loadSite(from url: URL) {
        do {
            let site = try JSONDecoder().decode(SiteFile.self, from: Data(contentsOf: url))
            state.siteFile = site
            state.site = site.name
            if state.scale == .art && state.mode == .street { state.placer.load(site) }
        } catch {
            state.site = "couldn't read \(url.lastPathComponent)"
        }
    }

    private func loadAvatar(from url: URL, label: String) {
        do {
            let model = try AvatarModel.load(url: url)
            state.figure.dress(with: model)
            state.walker.useSkeleton(from: model)
            state.avatarModel = model
            state.avatarVersion += 1
            let n = state.figure.wornPartCount
            state.avatar = n > 0 ? "\(label) · \(n) parts" : "\(label): no body parts found"
        } catch {
            state.avatar = "couldn't read \(label)"
        }
    }
}

struct ARViewContainer: UIViewRepresentable {
    let state: AppState

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeUIView(context: Context) -> ARView {
        let arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        let c = context.coordinator
        c.arView = arView
        state.arView = arView
        arView.session.delegate = c

        let heartAnchor = AnchorEntity(world: SIMD3<Float>(0, 0, -1.5))
        let heart = Coordinator.makeHeart()
        heartAnchor.addChild(heart)
        arView.scene.addAnchor(heartAnchor)
        c.heartAnchor = heartAnchor
        c.heart = heart
        arView.scene.addAnchor(c.caterpillar.root)
        arView.scene.addAnchor(state.dragon.root)
        if let a = state.figure.root as? AnchorEntity { arView.scene.addAnchor(a) }

        state.placer.onStatus = { text in DispatchQueue.main.async { if state.site != text { state.site = text } } }
        state.placer.onRestart = { state.trailing = false; state.clearRequests += 1 }
        state.placer.onAnchor = { anchor in
            c.procession.root.removeFromParent()
            anchor.addChild(c.procession.root)
            c.loadWalk()
        }
        state.placer.onOcclusion = { text in DispatchQueue.main.async { if state.occlusion != text { state.occlusion = text } } }
        state.city.arView = arView
        state.city.onStatus = { text in DispatchQueue.main.async { if state.cityText != text { state.cityText = text } } }
        state.city.onPoint = { text in DispatchQueue.main.async { if state.pointText != text { state.pointText = text } } }
        state.city.onCard = { lines, colour in
            DispatchQueue.main.async { state.cardLines = lines; if let colour { state.cardColour = colour } }
        }
        state.city.onBadge = { text, level in DispatchQueue.main.async { state.cityBadge = text; state.cityBadgeLevel = level } }
        state.fit.city = state.city
        state.fit.look = state.look
        state.fit.onStatus = { text in
            DispatchQueue.main.async { state.fitText = text; if state.fitOn != state.fit.on { state.fitOn = state.fit.on } }
        }
        state.fit.onChoice = { c in DispatchQueue.main.async { state.fitChoice = c } }
        // the building (fourplex, skins, layouts) comes down whenever the studio is in reach
        state.look.onFound = { state.fit.prefetch() }
        if state.look.state == "studio found" { state.fit.prefetch() } else { state.fit.report() }   // found before this ran
        state.city.onReset = { state.fit.clear() }
        state.city.onPin = { text, step, count in
            DispatchQueue.main.async { state.pinPrompt = text; state.pinStep = step; state.pinCount = count }
        }
        state.city.onNight = { night in DispatchQueue.main.async { state.cityNight = night } }
        state.city.onSelection = { text, count in
            DispatchQueue.main.async {
                state.siteText = text
                state.siteCount = count
                state.fit.retarget()
            }
        }
        state.runMode = { [weak c] m in c?.run(m) }
        state.pauseAll = { [weak c] in c?.pause() }
        state.splat.arView = arView
        state.splat.onStatus = { text in DispatchQueue.main.async { if state.splatText != text { state.splatText = text } } }
        state.stuffy.arView = arView
        state.stuffy.on = state.stuffyOn
        state.stuffy.onStatus = { text in DispatchQueue.main.async { if state.stuffyText != text { state.stuffyText = text } } }
        state.figure.costume = state.stuffy
        arView.renderCallbacks.postProcess = { ctx in
            state.splat.postProcess(ctx)      // copies the camera picture first, then any placed splat
            state.stuffy.postProcess(ctx)
        }
        state.placer.arView = arView
        state.placer.onNudged = { [weak arView] in
            arView?.snapshot(saveToHDR: false) { image in
                state.look.send(kind: "look", app: "artoronto", note: "auto: nudge result",
                                info: ["mode": state.mode.rawValue, "site": state.site, "build": BuildInfo.label],
                                image: image, maxWidth: 1290)
            }
        }

        c.updates = arView.scene.subscribe(to: SceneEvents.Update.self) { event in
            c.update(deltaTime: event.deltaTime)
        }
        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.handleTap(_:)))
        arView.addGestureRecognizer(tap)
        let stroke = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.handleStroke(_:)))
        stroke.maximumNumberOfTouches = 1
        arView.addGestureRecognizer(stroke)
        return arView
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    final class Coordinator: NSObject, ARSessionDelegate {
        let state: AppState
        weak var arView: ARView?
        var heartAnchor: AnchorEntity?
        var heart: Entity?
        var updates: Cancellable?
        let caterpillar = Caterpillar()
        let procession = Procession()
        private var builtCount = -1
        private var builtVersion = -1
        private var lastWalkPoint: SIMD3<Float>?
        private var mode: AppState.Mode?
        private var time: Double = 0
        private var lastDrop: SIMD3<Float>?
        private var handledClears = 0
        private var wasTrailing = false
        private var lastHud: CFTimeInterval = 0
        private var lastBodyLog: CFTimeInterval = 0
        private var handledFire = 0
        private var floorCache: (y: Float, at: Double) = (0, -1)
        private var bodyLeader: (floor: SIMD3<Float>, head: SIMD3<Float>, at: Double)?
        private var lastDragonText = ""
        private static let phoneHeight: Float = 1.4
        private static let dropBelowPhone: Float = 0.35
        private static let maxSegments = 800

        init(state: AppState) { self.state = state }

        var figure: BlockFigure { state.figure }
        var walker: Walker { state.walker }

        func run(_ m: AppState.Mode) {
            guard let arView else { return }
            mode = m
            appLog.notice("app: mode \(m.rawValue, privacy: .public)")
            if m != .city { state.city.stop() }
            if m != .street { state.placer.stop() }
            figure.reset()
            walker.clear()
            caterpillar.clear()
            state.dragon.reset()
            state.dragon.surfaces = state.surfaces
            state.surfaces.clear()
            bodyLeader = nil
            lastDrop = nil
            state.trailing = false
            state.trailCount = 0
            state.crawling = false
            switch m {
            case .city:
                state.city.start()
            case .pet:
                let config = ARWorldTrackingConfiguration()
                config.planeDetection = [.horizontal]
                config.worldAlignment = .gravity
                // the LiDAR room mesh lets furniture hide Firepearl behind it
                if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                    config.sceneReconstruction = .mesh
                    arView.environment.sceneUnderstanding.options.insert(.occlusion)
                }
                arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
            case .body:
                guard ARBodyTrackingConfiguration.isSupported else { return }
                let config = ARBodyTrackingConfiguration()
                config.automaticSkeletonScaleEstimationEnabled = true
                config.planeDetection = [.horizontal]
                arView.environment.sceneUnderstanding.options.remove(.occlusion)
                arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
                state.body = "looking for a person…"
            case .street:
                if let site = state.siteFile {
                    state.placer.load(site)
                } else {
                    let config = ARWorldTrackingConfiguration()
                    config.planeDetection = [.horizontal]
                    config.worldAlignment = .gravity
                    // the LiDAR room mesh lets furniture hide Firepearl (and anything else) behind it
                    if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                        config.sceneReconstruction = .mesh
                        arView.environment.sceneUnderstanding.options.insert(.occlusion)
                    }
                    arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
                }
            }
        }

        /// Back to the launch chooser: stop every layer and the AR session.
        func pause() {
            mode = nil
            state.city.stop()
            state.placer.stop()
            figure.reset()
            walker.clear()
            caterpillar.clear()
            state.dragon.reset()
            state.trailing = false
            state.trailCount = 0
            state.crawling = false
            arView?.session.pause()
        }

        func update(deltaTime dt: Double) {
            time += dt
            // nil = the chooser; SCAN has its own session, so this one stays paused
            guard let scale = state.scale, scale != .scan else { return }
            if mode != state.mode { run(state.mode) }
            figure.wear = state.wear
            heart?.isEnabled = mode == .street && state.heart
            beat()
            updateDragon(dt: Float(dt))
            if mode != .street { state.splat.visible = false }
            if mode == .city, let frame = arView?.session.currentFrame {
                state.city.linesVisible = state.cityLines
                state.city.blocksVisible = state.cityBlocks
                state.fit.setback = state.fitSetback
                state.city.tick(camera: frame.camera.transform, light: frame.lightEstimate.map { Float($0.ambientIntensity) })
            }
            guard mode == .street, let frame = arView?.session.currentFrame else { return }

            if state.clearRequests != handledClears {
                handledClears = state.clearRequests
                caterpillar.clear()
                lastDrop = nil
                state.trailCount = 0
                state.lastChakra = ""
                state.crawling = false
            }
            if wasTrailing && !state.trailing {
                caterpillar.startCrawling()
                state.crawling = caterpillar.crawling
                finishWalk()
            } else if !wasTrailing && state.trailing {
                state.walkPoints = []
                lastWalkPoint = nil
                caterpillar.stopCrawling()
                state.crawling = false
                lastDrop = caterpillar.path.last
            }
            wasTrailing = state.trailing

            let c = frame.camera.transform.columns.3
            let cam = SIMD3<Float>(c.x, c.y, c.z)
            if case .normal = frame.camera.trackingState {
                walker.record(floor: SIMD3(cam.x, cam.y - Self.phoneHeight, cam.z))
                if state.trailing { recordWalk(camera: cam, frame: frame) }
                if state.trailing, caterpillar.count < Self.maxSegments {
                    let p = SIMD3<Float>(cam.x, cam.y - Self.dropBelowPhone, cam.z)
                    if lastDrop == nil || simd_distance(lastDrop!, p) >= Caterpillar.spacing {
                        state.lastChakra = caterpillar.grow(at: p)
                        state.trailCount = caterpillar.count
                        lastDrop = p
                    }
                }
            }
            caterpillar.update(time: time, deltaTime: dt)
            updateProcession(dt: Float(dt))
            state.placer.nudgeTick(camera: cam)
            state.splat.visible = state.splatVisible
            state.placer.siteVisible = state.siteVisible
            if state.placer.onSite != wasOnSite {
                wasOnSite = state.placer.onSite
                if wasOnSite { state.splat.moveToWalk() }
            }
            if state.splat.needsPlacement { placeSplat(camera: cam) }
            state.splat.sync()

            if state.follower, let pose = walker.step(dt: Float(dt), camera: cam) {
                figure.update(walker: pose.joints, headMatrix: pose.head)
            } else if !state.follower {
                figure.root.isEnabled = false
                state.stuffy.hide()
            }
        }

        private func updateDragon(dt: Float) {
            let fire = state.fireRequests != handledFire
            handledFire = state.fireRequests
            guard let frame = arView?.session.currentFrame else { return }
            let t = frame.camera.transform
            let cam = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let fwd = -SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z)
            var leaderFloor: SIMD3<Float>, leaderHead: SIMD3<Float>, viewer: SIMD3<Float>?
            if mode == .body, let b = bodyLeader, time - b.at < 1.5 {
                leaderFloor = b.floor; leaderHead = b.head; viewer = cam
            } else {
                if time - floorCache.at > 0.3 {
                    floorCache = (state.surfaces.floor(below: cam) ?? floorBelow(cam), time)
                    let text = state.surfaces.summary(floorY: state.surfaces.floor(below: cam))
                    if text != state.surfacesText { DispatchQueue.main.async { self.state.surfacesText = text } }
                }
                leaderFloor = SIMD3(cam.x, floorCache.y, cam.z); leaderHead = cam; viewer = nil
            }
            state.dragon.voice.talks = state.dragonTalks
            state.dragon.voice.sounds = state.dragonSounds
            state.dragon.voice.dragonVoice = state.dragonVoice
            state.dragon.update(dt: dt, mode: mode == .pet ? state.dragonMode : .off, leaderFloor: leaderFloor, leaderHead: leaderHead,
                                viewer: viewer, camera: cam, cameraForward: fwd, fire: fire)
            let text = state.dragon.status
            if text != lastDragonText {
                lastDragonText = text
                DispatchQueue.main.async { self.state.dragonText = text }
            }
        }

        private var splatAnchor: AnchorEntity?
        private var wasOnSite = false

        private func placeSplat(camera cam: SIMD3<Float>) {
            guard let arView, let frame = arView.session.currentFrame else { return }
            let holder = state.splat.holder
            holder.removeFromParent()
            if let a = splatAnchor { arView.scene.removeAnchor(a); splatAnchor = nil }
            let onWalk = !state.splat.inFront && state.placer.onSite && procession.start != nil && procession.root.isAnchored
            if state.splat.figures > 1, onWalk {
                procession.root.addChild(holder)
                holder.transform = Transform()
                state.splat.arrange(along: { self.procession.frame(at: $0) })
            } else if onWalk, let start = procession.start {
                procession.root.addChild(holder)
                holder.position = start.point
                holder.orientation = simd_quatf(from: SIMD3(0, 0, -1), to: start.direction)
                state.splat.note("placed at the start of the saved walk")
            } else {
                var fwd = -SIMD3<Float>(frame.camera.transform.columns.2.x, 0, frame.camera.transform.columns.2.z)
                fwd = simd_length(fwd) > 1e-4 ? simd_normalize(fwd) : SIMD3(0, 0, -1)
                var p = cam + fwd * 2.5
                p.y = floorBelow(cam)
                let a = AnchorEntity(world: p)
                arView.scene.addAnchor(a)
                a.addChild(holder)
                holder.orientation = simd_quatf(from: SIMD3(0, 0, -1), to: -fwd)
                splatAnchor = a
                let wait = state.siteFile != nil && !state.placer.onSite ? " (moves to the walk once the site localizes)" : ""
                if state.splat.figures > 1 {
                    holder.orientation = simd_quatf(from: SIMD3(0, 0, -1), to: fwd)
                    state.splat.arrange(along: { s in (SIMD3<Float>(0, 0, -s), SIMD3<Float>(0, 0, -1)) })
                    state.splat.note(String(format: "%d figures in a line from 2.5 m ahead%@", state.splat.figures, wait))
                } else {
                    state.splat.note("placed 2.5 m in front of you" + wait)
                }
            }
            state.splat.placed(onWalk: onWalk)
        }

        private func walkKey() -> String { "walk:" + (state.siteFile?.name ?? "") }

        private func floorBelow(_ cam: SIMD3<Float>) -> Float {
            guard let session = arView?.session else { return cam.y - Self.phoneHeight }
            let q = ARRaycastQuery(origin: cam, direction: SIMD3(0, -1, 0), allowing: .estimatedPlane, alignment: .horizontal)
            if let hit = session.raycast(q).first {
                let y = hit.worldTransform.columns.3.y
                if cam.y - y > 0.4 && cam.y - y < 2.4 { return y }
            }
            return cam.y - Self.phoneHeight
        }

        private func recordWalk(camera cam: SIMD3<Float>, frame: ARFrame) {
            guard state.siteFile != nil else { return }
            let floor = SIMD3<Float>(cam.x, floorBelow(cam), cam.z)
            if let last = lastWalkPoint, simd_distance(last, floor) < 0.1 { return }
            lastWalkPoint = floor
            if let local = state.placer.toSite(floor) { state.walkPoints.append(local) }
            state.walkText = String(format: "recording · %d points", state.walkPoints.count)
        }

        private func finishWalk() {
            guard state.siteFile != nil, state.walkPoints.count >= 10 else { return }
            procession.setPath(state.walkPoints)
            let flat = state.walkPoints.flatMap { [Double($0.x), Double($0.y), Double($0.z)] }
            UserDefaults.standard.set(flat, forKey: walkKey())
            state.walkText = String(format: "%.1f m saved to the site", procession.length)
        }

        func loadWalk() {
            let flat = UserDefaults.standard.array(forKey: walkKey()) as? [Double] ?? []
            guard flat.count >= 30 else { return }
            var pts: [SIMD3<Float>] = []
            var i = 0
            while i + 2 < flat.count { pts.append(SIMD3(Float(flat[i]), Float(flat[i + 1]), Float(flat[i + 2]))); i += 3 }
            state.walkPoints = pts
            procession.setPath(pts)
            DispatchQueue.main.async {
                self.state.walkText = String(format: "%.1f m, restored from last time", self.procession.length)
            }
        }

        private func updateProcession(dt: Float) {
            if state.forgetWalk {
                state.forgetWalk = false
                UserDefaults.standard.removeObject(forKey: walkKey())
                procession.clear()
            }
            procession.root.isEnabled = state.procession
            guard state.procession else { return }
            if builtCount != state.procCount || builtVersion != state.avatarVersion {
                procession.count = state.procCount
                procession.rebuild(model: state.avatarModel)
                builtCount = state.procCount
                builtVersion = state.avatarVersion
            }
            procession.gait.captured = state.capturedWalk
            walker.captured = state.capturedWalk
            procession.spacing = state.procSpacing
            procession.speed = state.procSpeed
            procession.update(dt: dt, wear: state.wear)
        }

        func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
            state.surfaces.update(anchors)
        }

        func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
            state.surfaces.update(anchors)
            guard mode == .body, let body = anchors.compactMap({ $0 as? ARBodyAnchor }).first else { return }
            figure.placement = state.placement
            figure.size = state.size
            figure.occlude = state.occlude
            var right = SIMD3<Float>(1, 0, 0)
            var camPos = SIMD3<Float>(0, 0, 0)
            if let cam = session.currentFrame?.camera.transform {
                right = SIMD3<Float>(cam.columns.0.x, cam.columns.0.y, cam.columns.0.z)
                camPos = SIMD3<Float>(cam.columns.3.x, cam.columns.3.y, cam.columns.3.z)
            }
            figure.cameraPosition = camPos
            figure.depthScale = 1
            figure.update(from: body, cameraRight: right)
            if body.isTracked {
                var feet: [Float] = []
                for name in ["left_toes_joint", "right_toes_joint", "left_foot_joint", "right_foot_joint"] {
                    if let m = body.skeleton.modelTransform(for: ARSkeleton.JointName(rawValue: name)) {
                        feet.append((body.transform * m).columns.3.y)
                    }
                }
                let hips = body.transform.columns.3
                var head = SIMD3<Float>(hips.x, hips.y + 0.6, hips.z)
                if let m = body.skeleton.modelTransform(for: .head) {
                    let w = (body.transform * m).columns.3
                    head = SIMD3(w.x, w.y, w.z)
                }
                let floorY = (feet.min() ?? hips.y - 0.9) - 0.03
                bodyLeader = (SIMD3(hips.x, floorY, hips.z), head, time)
            }

            let now = CACurrentMediaTime()
            guard now - lastHud > 0.2 else { return }
            lastHud = now
            let hips = SIMD3<Float>(body.transform.columns.3.x, body.transform.columns.3.y, body.transform.columns.3.z)
            let text = body.isTracked
                ? String(format: "tracked · scale %.2f · %.2f m", body.estimatedScaleFactor, simd_distance(hips, camPos))
                : "lost, step back into view"
            DispatchQueue.main.async { self.state.body = text }
            if now - lastBodyLog > 1 {
                lastBodyLog = now
                appLog.notice("app: body \(text, privacy: .public) placement \(self.state.placement.rawValue, privacy: .public) hips \(hips.debugDescription, privacy: .public) camera \(camPos.debugDescription, privacy: .public)")
            }
        }

        func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
            state.surfaces.remove(anchors)
            if mode == .body, anchors.contains(where: { $0 is ARBodyAnchor }) {
                figure.reset()
                DispatchQueue.main.async { self.state.body = "looking for a person…" }
            }
        }

        func session(_ session: ARSession, didChange geoTrackingStatus: ARGeoTrackingStatus) {
            if mode == .city { state.city.geoTrackingChanged(geoTrackingStatus) } else { state.placer.geoTrackingChanged(geoTrackingStatus) }
        }

        func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
            let text: String
            switch camera.trackingState {
            case .normal: text = "normal"
            case .notAvailable: text = "not available"
            case .limited(let reason):
                switch reason {
                case .initializing: text = "limited (initializing)"
                case .excessiveMotion: text = "limited (moving too fast)"
                case .insufficientFeatures: text = "limited (too few features)"
                case .relocalizing: text = "limited (relocalizing)"
                @unknown default: text = "limited"
                }
            }
            DispatchQueue.main.async { if self.state.tracking != text { self.state.tracking = text } }
        }

        /// Is this screen point on Firepearl? Tested against a circle about her body, sized by her distance.
        private func touchesDragon(_ pt: CGPoint) -> Bool {
            guard let arView, let c = state.dragon.touchCentre(), let cam = arView.session.currentFrame?.camera else { return false }
            let right = SIMD3<Float>(cam.transform.columns.0.x, cam.transform.columns.0.y, cam.transform.columns.0.z)
            guard let a = arView.project(c), let b = arView.project(c + right * 0.24) else { return false }
            let r = max(hypot(b.x - a.x, b.y - a.y), 36)
            return hypot(pt.x - a.x, pt.y - a.y) < r
        }

        private var lastStroke: CGPoint?

        @objc func handleStroke(_ g: UIPanGestureRecognizer) {
            guard let arView else { return }
            let pt = g.location(in: arView)
            switch g.state {
            case .began:
                lastStroke = pt
            case .changed:
                if let last = lastStroke, touchesDragon(pt) {
                    state.dragon.pet(Float(hypot(pt.x - last.x, pt.y - last.y)) / 120)
                }
                lastStroke = pt
            default:
                lastStroke = nil
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let arView else { return }
            if !state.placer.nudging, touchesDragon(gesture.location(in: arView)) {
                state.dragon.boop()
                return
            }
            if mode == .city {
                // while pinning, a tap marks the spot (on the drawing, then in the street)
                if state.city.pinStep != .none { state.city.pinTap(at: gesture.location(in: arView)) }
                return
            }
            guard mode == .street else { return }
            if state.placer.nudging {
                let p = gesture.location(in: arView)
                guard let r0 = arView.ray(through: p),
                      let rx = arView.ray(through: CGPoint(x: p.x + 1, y: p.y)),
                      let ry = arView.ray(through: CGPoint(x: p.x, y: p.y + 1)) else { return }
                let d0 = simd_normalize(r0.direction)
                let dx = simd_normalize(rx.direction) - d0
                let dy = simd_normalize(ry.direction) - d0
                arView.snapshot(saveToHDR: false) { image in
                    guard let image, let cg = image.cgImage else {
                        self.state.placer.nudgeTap(origin: r0.origin, direction: d0)
                        return
                    }
                    self.state.loupeOffset = .zero
                    self.state.loupe = AppState.Loupe(image: cg, scale: CGFloat(cg.width) / max(arView.bounds.width, 1), tap: p,
                                                      origin: r0.origin, d0: d0, dx: dx, dy: dy)
                }
                return
            }
            guard let heartAnchor, let camera = arView.session.currentFrame?.camera else { return }
            var offset = matrix_identity_float4x4
            offset.columns.3.z = -1.5
            heartAnchor.transform = Transform(matrix: camera.transform * offset)
            heartAnchor.orientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        }

        static func makeHeart() -> Entity {
            let heart = Entity()
            let group = ModelSortGroup(depthPass: nil)
            let inner = shell(culling: .front, opacity: 0.30)
            inner.components.set(ModelSortGroupComponent(group: group, order: 0))
            let outer = shell(culling: .back, opacity: 0.40)
            outer.components.set(ModelSortGroupComponent(group: group, order: 1))
            heart.addChild(inner)
            heart.addChild(outer)
            return heart
        }

        private static func shell(culling: PhysicallyBasedMaterial.FaceCulling, opacity: Float) -> ModelEntity {
            var material = PhysicallyBasedMaterial()
            let green = UIColor(red: 0.20, green: 0.85, blue: 0.45, alpha: 1)
            material.baseColor = .init(tint: green)
            material.emissiveColor = .init(color: green)
            material.emissiveIntensity = 0.6
            material.blending = .transparent(opacity: .init(floatLiteral: opacity))
            material.faceCulling = culling
            return ModelEntity(mesh: .generateSphere(radius: 0.5), materials: [material])
        }

        private func beat() {
            let phase = (time * 72.0 / 60).truncatingRemainder(dividingBy: 1)
            let lub = exp(-pow((phase - 0.10) / 0.05, 2))
            let dub = 0.6 * exp(-pow((phase - 0.30) / 0.05, 2))
            heart?.scale = SIMD3<Float>(repeating: Float(1 + 0.08 * (lub + dub)))
        }
    }
}

/// The launch screen: which scale are we testing?
struct ScaleChooser: View {
    let choose: (AppState.Scale) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                Text("ARToronto").font(.system(size: 32, weight: .heavy, design: .rounded))
                Text("Which scale are we testing?").font(.system(size: 17, weight: .semibold, design: .rounded)).opacity(0.85)
                option("CITY", "Toronto or Kitchener lots and zoning around you. Point the phone at a property.", .blue) { choose(.city) }
                option("ART", "Follow, the guy, the green circle, the dragon trail.", .pink) { choose(.art) }
                option("PET", "Firepearl.", .orange) { choose(.pet) }
                option("SCAN", "Scan a person, a stuffy or a thing: photos + LiDAR for the studio to build.", .green) { choose(.scan) }
                Text("build \(BuildInfo.label)").font(.system(size: 11, design: .monospaced)).opacity(0.6)
            }
            .foregroundStyle(.white)
            .padding(24)
        }
    }

    private func option(_ title: String, _ detail: String, _ colour: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 24, weight: .heavy, design: .rounded))
                Text(detail).font(.system(size: 13, design: .rounded)).multilineTextAlignment(.leading).opacity(0.9)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .foregroundStyle(.white)
            .background(colour.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
        }
    }
}

/// CITY: whether the lots are pinned to the street. Green = Apple localized (picking on);
/// amber = still localizing (picking off); orange = GPS + compass only (approximate); red = none.
struct PlacementBadge: View {
    let text: String
    let level: Int

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(colour).frame(width: 10, height: 10)
            Text(text).font(.system(size: 13, weight: .heavy, design: .rounded)).lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .foregroundStyle(.white)
        .background(colour.opacity(0.35), in: Capsule())
        .overlay(Capsule().stroke(colour, lineWidth: 1.5))
        .background(.black.opacity(0.35), in: Capsule())
    }

    private var colour: Color {
        switch level {
        case 2: return .green
        case 1: return .yellow
        case 3: return .orange
        case 4: return .red
        default: return .gray
        }
    }
}

/// CITY: the observed lot's zoning, flat on the screen (address, zone, height, distance).
struct LotCard: View {
    let lines: [String]
    let colour: Color

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 3).fill(colour).frame(width: 6)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                    Text(line)
                        .font(i == 0 ? .system(size: 18, weight: .heavy, design: .rounded)
                                     : .system(size: 14, weight: i == 1 ? .semibold : .regular, design: .monospaced))
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                }
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .foregroundStyle(.white)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(colour.opacity(0.8), lineWidth: 1.5))
    }
}

/// CITY: the cross at the centre of the screen is the line of sight that picks a lot.
struct Reticle: View {
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.9), lineWidth: 2).frame(width: 34, height: 34)
            Rectangle().fill(Color.white.opacity(0.9)).frame(width: 2, height: 14)
            Rectangle().fill(Color.white.opacity(0.9)).frame(width: 14, height: 2)
        }
        .shadow(color: .black.opacity(0.6), radius: 2)
    }
}

struct LoupeView: View {
    let loupe: AppState.Loupe
    @Binding var offset: CGSize
    let done: (Bool) -> Void
    @State private var base = CGSize.zero
    private let span: CGFloat = 80
    private let zoom: CGFloat = 3

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                if let crop = crop() {
                    Image(decorative: crop, scale: loupe.scale)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: span * zoom, height: span * zoom)
                }
                Rectangle().fill(Color.yellow).frame(width: 1.5, height: 34)
                Rectangle().fill(Color.yellow).frame(width: 34, height: 1.5)
            }
            .frame(width: span * zoom, height: span * zoom)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.yellow, lineWidth: 2))
            .gesture(DragGesture()
                .onChanged { g in
                    offset = CGSize(width: base.width - g.translation.width / zoom,
                                    height: base.height - g.translation.height / zoom)
                }
                .onEnded { _ in base = offset })
            Text("drag to put the cross on the peak").font(.system(size: 11)).foregroundStyle(.white)
            HStack(spacing: 10) {
                Button { done(false) } label: {
                    Text("CANCEL").font(.system(size: 13, weight: .bold, design: .rounded))
                        .frame(width: 100, height: 36).foregroundStyle(.white)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                }
                Button { done(true) } label: {
                    Text("SET").font(.system(size: 14, weight: .heavy, design: .rounded))
                        .frame(width: 100, height: 36).foregroundStyle(.black)
                        .background(Color.yellow, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .padding(10)
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 16))
        .onAppear { base = offset }
    }

    private func crop() -> CGImage? {
        let s = loupe.scale
        let cx = (loupe.tap.x + offset.width) * s, cy = (loupe.tap.y + offset.height) * s
        let half = span * s / 2
        let r = CGRect(x: cx - half, y: cy - half, width: half * 2, height: half * 2)
            .intersection(CGRect(x: 0, y: 0, width: loupe.image.width, height: loupe.image.height))
        return r.isEmpty ? nil : loupe.image.cropping(to: r.integral)
    }
}

/// Hold to talk to Firepearl; her mind (Sky) answers through her voice.
struct TalkButton: View {
    @ObservedObject var sky: SkyLink
    var compact = false
    let begin: () -> Void
    let end: () -> Void

    var body: some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: 40)
                .foregroundStyle(.white)
                .background((sky.listening ? Color.red : Color.orange).opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !sky.listening && !sky.busy { begin() } }
                    .onEnded { _ in end() })
            if !compact && !sky.status.isEmpty {
                Text(sky.status)
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(2)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var label: String {
        if compact {
            if sky.listening { return "👂 LISTENING…" }
            if sky.busy { return "💭 THINKING…" }
            return "🎤 FIREPEARL"
        }
        if sky.listening { return "👂 LISTENING… let go to send" }
        if sky.busy { return "💭 FIREPEARL IS THINKING…" }
        return sky.connected ? "🎤 HOLD TO TALK TO FIREPEARL" : "🎤 CONNECT FIREPEARL TO SKY"
    }
}