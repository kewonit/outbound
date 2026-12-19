import AppKit
import Combine
import OutboundCore
import SwiftUI

@main
@MainActor
enum OutboundApp {
    static let delegate = AppDelegate()
    /// When Outbound began, for the log line saying how soon each display's painting was up.
    static var launched: CFTimeInterval = 0

    static func main() {
        launched = CACurrentMediaTime()
        #if !APPSTORE
        // The renderer behind the site's pictures; the App Store copy is only the wallpaper.
        let arguments = CommandLine.arguments
        if Exporter.handles(arguments) { exit(Exporter.run(arguments)) }
        #endif
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var displays: DisplayManager!
    private var stills: StillWriter!
    private let preferences = Preferences()
    #if !APPSTORE
    private let license = LicenseController()
    private var updates: Updates!
    private var earlyLinks: [ActivationLink] = []
    #endif
    private var activation: ActivationWindow?
    private var gpu: GPU!
    private var settings: SettingsWindowController?
    private var stillsWereOn = false
    /// Whether the preferences have been applied once, at launch, when changes take effect at once rather than easing.
    private var preferencesApplied = false
    private var paintingTimer: Timer?
    /// What the painting on the desktop last showed: its place, its light, the world's moment, and when it was made.
    private var painted = (leg: -1, revision: -1, time: 0.0, at: -TimeInterval.infinity)
    /// A new painting was asked for, say for a new border or pace, but couldn't be made then.
    private var owesPainting = false
    private let sessionEnd = SessionEndWatch()
    /// The session is ending (logging out, restarting, shutting down), as the quit itself says.
    private var sessionEnding = false
    /// When the Mac last unlocked: the desktop picture shows through as the desktop fades back in, so it is left alone
    /// for a moment.
    private var unlockedAt = -TimeInterval.infinity
    private var signals: [DispatchSourceSignal] = []
    private var preferencesChanged: AnyCancellable?
    /// Outbound is quitting to open again at once, as when the GPU stopped taking its work, so the painting stays.
    private var relaunching = false

    private var world: World { displays.world }

    /// Whether this copy may fly. One from the App Store always may: the store sold it.
    private var unlocked: Bool {
        #if APPSTORE
        true
        #else
        license.unlocks
        #endif
    }

    #if APPSTORE
    private static let welcomedKey = "welcomed"
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        if isAlreadyRunning {
            NSApp.terminate(nil)
            return
        }
        // `kill` or `killall Outbound` quits properly too, so the user's own desktop picture comes back.
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
        do {
            gpu = try GPU()
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = String(localized: "Outbound could not start its renderer.")
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        gpu.onRevoked = { [weak self] in self?.gpuRevoked() }
        stills = StillWriter(gpu: gpu)
        // Opened over a painting the last run left on the desktop, as at login after a restart, the view carries on from
        // the moment it shows, so the desktop picture gives way to the same view rather than another part of the place.
        let now = CACurrentMediaTime()
        let resumed = stills.momentLeft(orNewest: DisplayManager.screenIsLocked)
            .flatMap { World(resuming: $0, at: now, light: preferences.light) }
        if resumed != nil { Log.display.info("Opening on the moment the painting on the desktop shows") }
        let world = resumed
            ?? World(place: Place.named(preferences.lastPlace) ?? .first, time: now, light: preferences.light)
        displays = DisplayManager(world: world, gpu: gpu, power: PowerMonitor(batteryMode: preferences.batteryMode))
        #if !APPSTORE
        updates = Updates()
        updates.isQuiet = { [weak self] in self?.displays.isQuiet ?? false }
        displays.onQuiet = { [weak self] in self?.updates.installIfQuiet() }
        #endif
        stillsWereOn = preferences.matchingStill
        applyPreferences()
        #if !APPSTORE
        if !LicenseController.isGated { displays.note = String(localized: "Development build") }
        #endif
        displays.running = unlocked
        displays.onReveal = { [weak self] in self?.refreshPainting(force: false) }
        displays.start()
        // Only Outbound's own windows need it, so it waits until the wallpapers' first frames are on their way.
        installMainMenu()
        // Launched while the Mac is locked, as an update installs, the painting on the lock screen stays as it is.
        // Otherwise the desktop picture becomes a painting as each wallpaper comes up over it, in place of any left
        // there by the last launch; with the painting off, that one goes back to the user's own picture.
        if displays.isLocked { lockChanged(true) }
        if !paintsDesktop { restorePictures() }
        displays.onLockChange = { [weak self] locked in self?.lockChanged(locked) }
        sessionEnd.onChange = { [weak self] ending in
            guard let self else { return }
            // A painting dropped on its way while the session was ending is made again once it carries on.
            if stills.setSessionEnding(ending) { painted.leg = -1 }
            displays.setSessionEnding(ending)
        }
        sessionEnd.start()
        // macOS keeps a picture for each desktop, so check each one as it comes into view, once it has settled.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // A painting on its way for the desktop just left never lands, and is made again.
                if self?.stills.desktopsMoved() == true { self?.painted.leg = -1 }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { self?.desktopChanged() }
            }
        }
        installStatusItem()
        observePreferences()
        paintingTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.displays.recheckLock()
                self?.refreshPainting(force: false)
            }
        }

        #if APPSTORE
        // Says where Outbound lives, once: it has no Dock icon, only the gull in the menu bar.
        if !UserDefaults.standard.bool(forKey: Self.welcomedKey) {
            UserDefaults.standard.set(true, forKey: Self.welcomedKey)
            showActivation()
        }
        #else
        license.onChange = { [weak self] unlocked in self?.licenseChanged(unlocked) }
        license.startCheckingIn()
        if license.awaitsCheck {
            // Only lapsed for want of a check, which usually comes as soon as the network is up.
            Task { [weak self] in
                await self?.license.checkBeforeAsking()
                guard let self, !license.unlocks else { return }
                showActivation()
                license.resumePurchase()
            }
        } else if !license.unlocks {
            showActivation()
            license.resumePurchase()
        }
        // Back from the browser after paying: ask about the purchase now rather than at the next tick.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.license.checkPurchaseNow() }
        }
        earlyLinks.forEach(handle)
        earlyLinks = []
        #endif
        #if DEBUG
        if ProcessInfo.processInfo.environment["OUTBOUND_EXERCISE"] != nil { exercise() }
        #endif
    }

    /// OUTBOUND_MEASURE=1 or OUTBOUND_EXERCISE=1 keeps it flying for the frame statistics in development builds:
    /// nobody touches the Mac meanwhile, so it must not rest.
    private var measuring: Bool {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return environment["OUTBOUND_MEASURE"] != nil || environment["OUTBOUND_EXERCISE"] != nil
        #else
        false
        #endif
    }

    #if DEBUG
    /// OUTBOUND_EXERCISE=1 brings on the heavy moments while the frame statistics run: the light moving on (a repaint
    /// wave) and a Fly To, forty seconds apart after twenty-five seconds of plain flying, then the bird chasing a
    /// pretend cursor for fifteen seconds and gliding off again.
    private func exercise() {
        let moments: [(TimeInterval, String, () -> Void)] = [
            (25, "repaint wave", { [weak self] in self?.world.repaint() }),
            (65, "Fly To", { [weak self] in
                guard let self else { return }
                let here = world.journey.leg(at: world.camera.y).place
                let next = Place.all[((Place.all.firstIndex { $0.id == here.id } ?? 0) + 1) % Place.all.count]
                fly(to: next)
            }),
            (85, "the bird chases", { [weak self] in
                guard let self else { return }
                let home = world.home, start = CACurrentMediaTime()
                world.isDesktop = { _ in true }
                world.pointer = {
                    let t = CACurrentMediaTime() - start
                    return CGPoint(x: home.midX + cos(t * 1.3) * home.width * 0.3, y: home.midY + sin(t * 1.7) * home.height * 0.3)
                }
            }),
            (100, "the bird glides", { [weak self] in
                self?.world.pointer = { NSEvent.mouseLocation }
                self?.world.isDesktop = { World.desktopIsUnder($0) }
            }),
        ]
        for (delay, name, action) in moments {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                Log.render.info("Exercise: \(name, privacy: .public)")
                action()
            }
        }
    }
    #endif

    /// Whether the desktop picture is a painting of the view while Outbound runs.
    private var paintsDesktop: Bool {
        preferences.matchingStill && unlocked
    }

    /// Keeps the painting on the desktop close to the view, so the moment it shows is never far behind: on a new place
    /// or a change of light or pace, after a Fly To or a pause, on a display or desktop showing an older one, and
    /// otherwise every five minutes while someone is watching it move. Never mid-sweep or while new light is still
    /// spreading over the ground, and only on displays in view: a full-screen app's desktop goes away with it, and a
    /// painting there would never be put back. With the painting off, puts back the user's own picture if that was
    /// asked for while the Mac was locked.
    ///
    /// Nothing changes once the Mac asks to shut down, restart or log out, until the answer is no. A new desktop picture
    /// then has macOS write it out again for the login window, and the Mac waits on that for about ten seconds before
    /// it powers off, with the screen held still all the while.
    private func refreshPainting(force: Bool) {
        guard !sessionEnd.ending else {
            owesPainting = owesPainting || force
            return
        }
        guard paintsDesktop else {
            if stills.owesRestore, CACurrentMediaTime() - unlockedAt > 3 { restorePictures() }
            return
        }
        let force = force || owesPainting
        guard !displays.isQuiet else {
            owesPainting = force
            return
        }
        let shown = displays.wallpapersInView
        // Looked at every time, so the Mac locking knows which paintings are on screen.
        let showsOneMoment = stills.showsOneMoment(shown)
        // Not of a gull half faded in or out: once it is all there or gone.
        guard !world.isSweeping, !world.birdIsFading, !shown.isEmpty, CACurrentMediaTime() - unlockedAt > 3 else {
            owesPainting = force
            return
        }
        let leg = world.journey.leg(at: world.camera.y).index
        let stale = world.time != painted.time && CACurrentMediaTime() - painted.at > 300
        let renewed = force || leg != painted.leg || world.revision != painted.revision || stale
        guard renewed || !showsOneMoment else { return }
        // Only a desktop come into view, or one showing something else: it gets the painting the others show. That
        // needs no GPU, so it needn't wait for the ground.
        if !renewed, stills.carry(shown) { return }
        // A new painting is made from each display's ground, so it waits until that is all there in the present light.
        guard !shown.contains(where: \.isRepainting) else {
            owesPainting = force
            return
        }
        painted = (leg, world.revision, world.time, CACurrentMediaTime())
        owesPainting = false
        stills.paint(shown, at: world.moment())
    }

    /// Another desktop is in view: it gets the painting the others show, unless it already shows it; with the painting
    /// turned off, one left there goes back to the user's own picture.
    private func desktopChanged() {
        if !paintsDesktop {
            restorePictures()
        } else {
            refreshPainting(force: false)
        }
    }

    /// The lock screen comes up showing the painting on the desktop before anyone is told the Mac is locking, and a
    /// change to it then shows as the lock screen settling twice. So nothing on it changes: the wallpapers go back,
    /// behind it, to the moment that painting shows, and carry on from there once the Mac unlocks, so the desktop
    /// comes back just as the lock screen left it.
    private func lockChanged(_ locked: Bool) {
        guard locked else {
            stills.unlock()
            unlockedAt = CACurrentMediaTime()
            return
        }
        // A painting dropped on its way is asked for again once the Mac unlocks.
        if stills.lock() { painted.leg = -1 }
        let wallpapers = displays.wallpapers.values
        guard paintsDesktop,
              let moment = wallpapers.compactMap({ stills.moment(givenTo: $0) }).max(by: { $0.time < $1.time })
        else { return }
        guard world.canRewind(to: moment) else {
            Log.display.info("Locked: the painting's moment is out of reach, so the view may change on unlocking")
            return
        }
        let back = world.time - moment.time
        world.rewind(to: moment)
        // Frames now ask for ground from that far back.
        gpu.paintBudget.rewind(by: back)
        wallpapers.forEach { $0.redraw() }
        Log.display.info("Locked: back \(String(format: "%.1f", back), privacy: .public) s to the painting's moment")
    }

    #if !APPSTORE
    private func licenseChanged(_ unlocked: Bool) {
        if unlocked {
            displays.running = true
            activation?.finish()
        } else {
            // While the wallpapers still cover the desktop, so the change never shows.
            restorePictures()
            displays.running = false
            showActivation()
        }
    }
    #endif

    /// Puts the user's own pictures back: on the desktops in view, leaving any painting that may still be on a desktop
    /// under a full-screen app, then on every desktop out of view where the system allows it, that one included. The
    /// App Store copy can't reach the system's wallpaper store, so its other desktops get theirs back as each is shown.
    private func restorePictures() {
        stills.restore(keeping: displays.occludedDisplays)
        #if !APPSTORE
        stills.restoreOtherDesktops()
        #endif
    }

    private func showActivation() {
        if activation == nil {
            #if APPSTORE
            let window = ActivationWindow(world: world, gpu: gpu)
            #else
            let window = ActivationWindow(license: license, world: world, gpu: gpu)
            #endif
            window.onDone = { [weak self] in self?.activation = nil }
            window.paperEdge = preferences.paperEdge
            activation = window
        }
        activation?.show()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Logging out, restarting and shutting down quit each app with an Apple event that says why. One cancelled
        // before reaching Outbound never gets here.
        sessionEnding = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard displays != nil else { return }
        preferences.lastPlace = world.journey.leg(at: world.camera.y).place.id
        // Leave the desktop as the user had it before Outbound. The painting stays while the Mac is locked or its
        // screens are asleep, as an update installs, and as the session ends, for the login window: a new desktop
        // picture then has macOS write it out again, and the Mac waits on that for about ten seconds before it powers
        // off. The next launch carries on from the painting, or puts the user's own picture back with it turned off.
        let keepsPainting = relaunching || sessionEnding || displays.isAsleep
        if !keepsPainting { restorePictures() }
    }

    /// The GPU takes no more of Outbound's work, after too much of it ran too long, so nothing it draws shows any more
    /// until it starts afresh. It opens again, painting in smaller pieces now, and the painting stays on the desktop
    /// meanwhile. At most once an hour; otherwise the menu says what happened.
    private func gpuRevoked() {
        // The App Store copy keeps to its sandbox, which needn't let it open itself again; the menu says to.
        #if !APPSTORE
        let key = "reopenedForGPU"
        let now = Date.now.timeIntervalSince1970
        guard now - UserDefaults.standard.double(forKey: key) > 3600 else { return }
        let reopen = Process()
        reopen.executableURL = URL(filePath: "/bin/sh")
        // Only once this copy has quit, or the new one would find it running and quit itself.
        reopen.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; "
            + "exec /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        guard (try? reopen.run()) != nil else { return }
        UserDefaults.standard.set(now, forKey: key)
        Log.render.error("Opening Outbound again, to paint in smaller pieces")
        relaunching = true
        NSApp.terminate(nil)
        #endif
    }

    // MARK: - Links from the thank-you page

    #if !APPSTORE
    func application(_ application: NSApplication, open urls: [URL]) {
        // Any web page can open these, so only the exact activation link is acted on.
        guard let link = urls.lazy.compactMap({ ActivationLink($0) }).last else {
            Log.license.info("Ignored a link that isn't an activation link")
            return
        }
        if displays == nil {
            earlyLinks.append(link)
        } else {
            handle(link)
        }
    }

    private func handle(_ link: ActivationLink) {
        let wasUnlocked = license.unlocks
        if !wasUnlocked { showActivation() }
        Task {
            let result = await license.claim(link.checkout) { email in
                let detail = email.map {
                    String(localized: "Outbound is already unlocked here with another key. The new one was bought with \($0).")
                } ?? String(localized: "Outbound is already unlocked here with another key.")
                return await Notice.show(String(localized: "Use your new key?"), detail: detail,
                                         buttons: [String(localized: "Use New Key"), String(localized: "Keep Current")]) == 0
            }
            Log.license.info("Activation link: \(String(describing: result), privacy: .public)")
            guard wasUnlocked || result == .alreadyActive else { return }
            switch result {
            case .alreadyActive: await Notice.show(String(localized: "Outbound is already unlocked."), detail: "")
            case .activated: await Notice.show(String(localized: "Outbound now uses your new key."), detail: "")
            case .failed where license.offersPortal:
                // On as many Macs as it allows: the portal frees one.
                let choice = await Notice.show(String(localized: "That purchase didn't unlock Outbound."), detail: license.message ?? "",
                                               buttons: [String(localized: "Open Customer Portal"), String(localized: "OK")])
                if choice == 0 { NSWorkspace.shared.open(Store.portalURL) }
            case .failed: await Notice.show(String(localized: "That purchase didn't unlock Outbound."), detail: license.message ?? "")
            case .waiting:
                await Notice.show(String(localized: "Still processing your purchase."), detail: String(localized: "Try again in a minute."))
            case .declined: break
            }
        }
    }
    #endif

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard displays != nil else { return false }
        if unlocked { openSettings() } else { showActivation() }
        return false
    }

    private var isAlreadyRunning: Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .contains { $0.processIdentifier != me }
    }

    // MARK: - Preferences

    private func observePreferences() {
        // Told just before a preference changes, so applied once it has.
        preferencesChanged = preferences.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.applyPreferences() }
        }
    }

    private func applyPreferences() {
        let journey = world.journey
        // Whether the painting looks different now, which a held flight would otherwise only show once it carries on.
        var looks = false
        if world.light != preferences.light {
            world.light = preferences.light
            looks = true
        }
        if journey.followsCalendar != preferences.followsCalendar {
            journey.followsCalendar = preferences.followsCalendar
            journey.refreshSeasons()
            world.seasonsChanged()
            looks = true
        }
        if journey.speed != preferences.pace.speed {
            journey.setSpeed(preferences.pace.speed, at: world.time)
            // A painting from before shows a moment the new pace never passed through.
            if stills != nil { refreshPainting(force: true) }
        }
        journey.staysPut = preferences.stay == .forever
        if preferences.stay != .forever { journey.legLength = Double(preferences.stay.rawValue) * 60 * preferences.pace.speed }
        // At launch it is straight from the first frame; later the sway slows to a stop, or picks up again.
        let driftChanged = journey.fliesStraight != preferences.fliesStraight
        journey.fliesStraight(preferences.fliesStraight, at: world.time, atOnce: !preferencesApplied)
        let order = preferences.placeOrder.compactMap(Place.named)
        if journey.skipped != preferences.skippedPlaces || journey.shuffles != preferences.shufflesPlaces
            || journey.order.map(\.id) != order.map(\.id) {
            journey.skipped = preferences.skippedPlaces
            journey.shuffles = preferences.shufflesPlaces
            journey.order = order
            // The places ahead that nobody has seen yet follow the new round. Not at launch: the run that made the
            // painting chose them under these same choices, and the desktop's size isn't known yet, so a place in the
            // painting could be taken for one beyond it.
            if preferencesApplied { world.placesChanged() }
        }
        world.followsPointer = preferences.followsPointer
        // The gull fades, unless the flight is held and no time passes for it to.
        let birdChanged = world.showsBird != preferences.showsBird
        world.showBird(preferences.showsBird, atOnce: world.isHeld || !preferencesApplied)
        displays.power.batteryMode = preferences.batteryMode
        displays.rest.after = measuring ? nil : preferences.away.seconds
        displays.pausesWhenHidden = preferences.pausesWhenHidden
        displays.showsPlaceName = preferences.showsPlaceName
        let edgeChanged = displays.paperEdge != preferences.paperEdge
        displays.paperEdge = preferences.paperEdge
        activation?.paperEdge = preferences.paperEdge
        if world.isHeld {
            // The light and the seasons are baked into the ground; the border and the gull are only drawn over it.
            if looks { displays.repaintHeld() } else if edgeChanged || birdChanged { displays.redrawHeld() }
        }
        if stills != nil {
            if stillsWereOn, !preferences.matchingStill { restorePictures() }
            // A painting from before the drift changed can't be gone back to as the Mac locks (see World.canRewind).
            if edgeChanged || preferences.matchingStill != stillsWereOn || birdChanged && world.isHeld
                || driftChanged && preferencesApplied {
                refreshPainting(force: true)
            } else if birdChanged {
                // Once the gull has faded in or out, or the painting would show it as it was for minutes.
                refreshPaintingAfterFade()
            }
        }
        stillsWereOn = preferences.matchingStill
        preferencesApplied = true
    }

    /// Makes a new painting once the gull has finished fading, which runs on the flight's time, so it can take a little
    /// longer than the fade just after the flight sets off. A hold finishes a fade at once.
    private func refreshPaintingAfterFade(tries: Int = 20) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.world.birdIsFading, tries > 0 { return self.refreshPaintingAfterFade(tries: tries - 1) }
                self.refreshPainting(force: true)
            }
        }
    }

    // MARK: - Menu

    /// Outbound shows no menu bar, but its windows still need the usual shortcuts, and they come from the main
    /// menu: without an Edit menu, Command-V does nothing in the key field.
    private func installMainMenu() {
        let app = NSMenu()
        app.addItem(withTitle: String(localized: "Quit Outbound"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: String(localized: "Edit"))
        edit.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = NSMenu(title: String(localized: "Window"))
        window.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let main = NSMenu()
        for menu in [app, edit, window] {
            main.addItem(submenu(menu.title, menu))
        }
        NSApp.mainMenu = main
    }

    private func installStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = .outboundGull
        let menu = NSMenu()
        menu.delegate = self
        // Items say for themselves whether they can be used, as Check for Updates does in development builds.
        menu.autoenablesItems = false
        statusItem.menu = menu
    }

    // The menu, most used first: where it is and where to go, then how the painting looks and moves, then what lies
    // over it, then the app. Settings that are set once, for battery and covered desktops, are in Settings.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard unlocked else {
            menu.addItem(item(String(localized: "Unlock Outbound…"), #selector(openActivation), symbol: "key"))
            menu.addItem(feedbackItem())
            menu.addItem(.separator())
            if let dev = devBuildItem() { menu.addItem(dev) }
            menu.addItem(quitItem())
            return
        }
        // Where it is, and why it holds still when the Mac, not anyone's choice, makes it.
        let leg = world.journey.leg(at: world.camera.y)
        menu.addItem(heading(leg.place.name))
        if let line = holdLine {
            let held = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            held.isEnabled = false
            mark(held, gpu.revoked ? "exclamationmark.triangle" : "pause.circle")
            menu.addItem(held)
        }

        // The places A to Z, to be found by name.
        let places = NSMenu()
        func destination(_ place: Place) -> NSMenuItem {
            let item = NSMenuItem(title: place.name, action: #selector(fly(_:)), keyEquivalent: "")
            item.representedObject = place.id
            item.target = self
            item.state = place.id == leg.place.id ? .on : .off
            return item
        }
        let byName = { (a: Place, b: Place) in a.name.localizedStandardCompare(b.name) == .orderedAscending }
        Place.all.sorted(by: byName).forEach { places.addItem(destination($0)) }
        if !Place.extended.isEmpty {
            places.addItem(.separator())
            places.addItem(heading(String(localized: "Extended Places")))
            Place.extended.sorted(by: byName).forEach { places.addItem(destination($0)) }
        }
        menu.addItem(submenu(String(localized: "Fly To"), places, symbol: "airplane"))
        menu.addItem(item(displays.isPaused ? String(localized: "Resume") : String(localized: "Pause"), #selector(togglePause),
                          symbol: displays.isPaused ? "play" : "pause"))
        menu.addItem(.separator())

        // How the painting looks and moves, each with the choice a new install starts on first.
        let preferences = preferences
        menu.addItem(choices(String(localized: "Light"), World.Light.allCases.map { ($0.title, $0) },
                             current: preferences.light, symbol: "sun.max") { preferences.light = $0 })
        menu.addItem(choices(String(localized: "Season"), [(String(localized: "At Its Best"), false),
                                                       (String(localized: "As It Is Today"), true)],
                             current: preferences.followsCalendar, symbol: "leaf") { preferences.followsCalendar = $0 })
        menu.addItem(choices(String(localized: "Speed"), Preferences.Pace.allCases.map { ($0.title, $0) },
                             current: preferences.pace, symbol: "speedometer") { preferences.pace = $0 })
        menu.addItem(choices(String(localized: "Next Place"), Preferences.Stay.allCases.map { ($0.title, $0) },
                             current: preferences.stay, symbol: "clock") { preferences.stay = $0 })
        menu.addItem(.separator())

        // What lies over the painting.
        let name = item(String(localized: "Place Name"), #selector(toggleShowsPlaceName), symbol: "mappin.and.ellipse")
        name.state = preferences.showsPlaceName ? .on : .off
        menu.addItem(name)
        let border = item(String(localized: "Painted Border"), #selector(toggleBorder), symbol: "paintbrush")
        border.state = preferences.paperEdge ? .on : .off
        menu.addItem(border)
        menu.addItem(.separator())

        menu.addItem(item(String(localized: "Settings…"), #selector(openSettings), key: ",", symbol: "gearshape"))
        // The App Store updates its own copy.
        #if !APPSTORE
        let check = item(String(localized: "Check for Updates…"), #selector(checkForUpdates), symbol: "arrow.triangle.2.circlepath")
        check.isEnabled = updates.canCheck
        menu.addItem(check)
        #endif
        menu.addItem(feedbackItem())
        menu.addItem(.separator())
        if let dev = devBuildItem() { menu.addItem(dev) }
        menu.addItem(quitItem())
    }

    /// An item that does something here.
    private func item(_ title: String, _ action: Selector, key: String = "", symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        mark(item, symbol)
        return item
    }

    /// A symbol before an item's title, from macOS 26, where AppKit puts one of its own on some items (a gear on
    /// Settings…) and the titles only line up when every item has one. Earlier menus have none, and line up as they are.
    private func mark(_ item: NSMenuItem, _ symbol: String) {
        if #available(macOS 26, *) { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    /// The place's name over the menu, as macOS heads a section, and in bold where it has no headings (macOS 13).
    private func heading(_ title: String) -> NSMenuItem {
        if #available(macOS 14, *) { return NSMenuItem.sectionHeader(title: title) }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0).bold])
        item.isEnabled = false
        return item
    }

    private func quitItem() -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Quit Outbound"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        mark(item, "power")
        return item
    }

    /// Why the painting holds still, when the Mac makes it rather than anyone choosing to: the GPU stopped taking its
    /// work, Low Power Mode is on, the Mac is hot, or it is on battery with the choice to hold still there.
    private var holdLine: String? {
        if gpu.revoked { return String(localized: "The GPU stopped the painting. Quit and reopen Outbound.") }
        switch displays.power.state.holdReason {
        case .lowPower: return String(localized: "Holding still in Low Power Mode")
        case .heat: return String(localized: "Holding still while the Mac cools down")
        case .battery: return String(localized: "Holding still on battery")
        case nil: return nil
        }
    }

    /// Just above Quit, whether or not Outbound is unlocked. It opens the feedback page in the browser.
    private func feedbackItem() -> NSMenuItem {
        item(String(localized: "Send Feedback…"), #selector(openFeedback), symbol: "envelope")
    }

    /// Which build this is, in one made with `scripts/build-app.sh dev`: its version, build number and commit, so test
    /// builds can be told apart. Shipped builds have none, and the line is never translated.
    private func devBuildItem() -> NSMenuItem? {
        guard let line = Self.devBuildLine(Bundle.main.infoDictionary) else { return nil }
        let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
        item.isEnabled = false
        mark(item, "hammer")
        return item
    }

    /// The line a dev build's Info.plist carries, and nil for any other build's.
    nonisolated static func devBuildLine(_ info: [String: Any]?) -> String? {
        guard let line = info?["OutboundDevBuild"] as? String, !line.isEmpty else { return nil }
        return line
    }

    private func submenu(_ title: String, _ submenu: NSMenu, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        if let symbol { mark(item, symbol) }
        return item
    }

    /// A submenu of choices, with a check on the current one.
    private func choices<Value: Equatable>(_ title: String, _ options: [(String, Value)], current: Value, symbol: String,
                                           choose: @escaping @MainActor (Value) -> Void) -> NSMenuItem {
        let menu = NSMenu()
        for (name, value) in options {
            let item = NSMenuItem(title: name, action: #selector(pick(_:)), keyEquivalent: "")
            item.target = self
            item.state = value == current ? .on : .off
            item.representedObject = Choice { choose(value) }
            menu.addItem(item)
        }
        return submenu(title, menu, symbol: symbol)
    }

    @objc private func pick(_ sender: NSMenuItem) {
        (sender.representedObject as? Choice)?.apply()
    }

    @objc private func fly(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let place = Place.named(id) else { return }
        fly(to: place)
    }

    private func fly(to place: Place) {
        // Held still, no time passes for the new place to sweep in, so it is there at once, painted as a still.
        let held = world.isHeld
        world.fly(to: place, atOnce: held)
        preferences.lastPlace = place.id
        if held { displays.repaintHeld() }
        // Once the new place has swept in.
        DispatchQueue.main.asyncAfter(deadline: .now() + (held ? 0 : Journey.sweepDuration) + 0.5) { [weak self] in
            self?.refreshPainting(force: true)
        }
    }

    @objc private func toggleBorder() {
        preferences.paperEdge.toggle()
    }

    @objc private func toggleShowsPlaceName() {
        preferences.showsPlaceName.toggle()
    }

    #if !APPSTORE
    @objc private func checkForUpdates() {
        updates.checkNow()
    }
    #endif

    @objc private func openActivation() {
        showActivation()
    }

    /// The feedback page in the browser, on the same site as the shop. Its address says which version of Outbound the
    /// message is about, and how the painting runs on this Mac (see `diagnostics`), and nothing else; from the App Store
    /// copy, also that the site should leave out its Buy button.
    @objc private func openFeedback() {
        #if APPSTORE
        let site = URL(string: "https://outbound.edbn.me")!
        #else
        let site = Store.shop.deletingLastPathComponent()
        #endif
        guard var page = URLComponents(url: site.appendingPathComponent("feedback"), resolvingAgainstBaseURL: false) else { return }
        var items: [URLQueryItem] = []
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            items.append(URLQueryItem(name: "app", value: version))
        }
        #if APPSTORE
        items.append(URLQueryItem(name: "from", value: "appstore"))
        #endif
        if displays != nil { items.append(URLQueryItem(name: "diag", value: diagnostics)) }
        if !items.isEmpty { page.queryItems = items }
        if let url = page.url { NSWorkspace.shared.open(url) }
    }

    /// One line about how the painting runs here, for the feedback page, as a painting that won't move can't be seen
    /// from anywhere else: the chip, macOS and how many displays, what holds the painting still, the last error the
    /// GPU gave, what painting the ground costs (GPU milliseconds a million texels) and the piece of work it is cut to.
    private var diagnostics: String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var brand = [UInt8](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &brand, &size, nil, 0)
        let chip = String(decoding: brand.prefix { $0 != 0 }, as: UTF8.self)
            .replacingOccurrences(of: "Apple ", with: "").replacingOccurrences(of: " ", with: "_")
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let holds = displays.holdNames
        var parts = ["chip=\(chip.isEmpty ? "unknown" : chip)", "os=\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                     "displays=\(displays.wallpapers.count)", "holds=\(holds.isEmpty ? "none" : holds.joined(separator: ","))"]
        if let reason = displays.power.state.holdReason { parts.append("power=\(reason)") }
        if let error = gpu.lastError { parts.append("gpu=\(error.name):\(error.count)") }
        parts.append("cost=\(Int(gpu.groundCost.millisecondsPerMillion.rounded()))")
        parts.append("piece=\(gpu.groundCost.texelsPerPiece / 1000)k")
        // Only what the page and the shop's server let through.
        let line = parts.joined(separator: " ").filter { $0.isASCII && ($0.isLetter || $0.isNumber || " =:,._-".contains($0)) }
        Log.display.info("Feedback diagnostics: \(line, privacy: .public)")
        return String(line.prefix(160))
    }

    @objc private func togglePause() {
        displays.isPaused.toggle()
        // The gull greys out while the world is paused.
        statusItem.button?.appearsDisabled = displays.isPaused
        if displays.isPaused { refreshPainting(force: true) }
    }

    @objc private func openSettings() {
        if settings == nil {
            #if APPSTORE
            settings = SettingsWindowController(preferences: preferences,
                                                sendFeedback: { [weak self] in self?.openFeedback() })
            #else
            settings = SettingsWindowController(preferences: preferences, license: license,
                                                canCheckForUpdates: updates.canCheck,
                                                checkForUpdates: { [weak self] in self?.checkForUpdates() },
                                                sendFeedback: { [weak self] in self?.openFeedback() })
            #endif
            settings?.window?.opensWhereTheUserIs()
            settings?.window?.center()
        }
        // Once the menu it was chosen from has closed.
        DispatchQueue.main.async { [weak self] in self?.settings?.window?.bringForward() }
    }
}

/// A menu item's choice, run when it is picked.
@MainActor
private final class Choice: NSObject {
    let apply: @MainActor () -> Void

    init(_ apply: @escaping @MainActor () -> Void) {
        self.apply = apply
    }
}

extension NSApplication {
    /// Brings Outbound's windows to the front, the way each version of macOS asks for it.
    func comeForward() {
        if #available(macOS 14, *) {
            activate()
        } else {
            activate(ignoringOtherApps: true)
        }
    }
}

extension NSWindow {
    /// Shows the window in front of every other app's windows. Outbound has no Dock icon, and since macOS 14
    /// the system can turn down its request to become the active app, which would leave the window behind the
    /// app in front; it comes to the front anyway, and takes the keyboard once Outbound is active.
    func bringForward() {
        NSApp.comeForward()
        makeKeyAndOrderFront(nil)
        orderFrontRegardless()
    }

    /// Opens on the desktop the user is looking at, even beside a full-screen app, rather than switching back to
    /// the one it was last open on.
    func opensWhereTheUserIs() {
        collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
    }
}

private extension NSFont {
    var bold: NSFont {
        NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask)
    }
}
