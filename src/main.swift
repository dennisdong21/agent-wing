import Cocoa
import IOKit.pwr_mgt
import CoreGraphics
import ApplicationServices
import QuartzCore
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import Darwin

private let APP_VERSION = "1.0.3"
private let APP_UPDATE_DATE = "2026-12-23"
private let PREVIEW_EVENT_MAGIC: Int64 = 0x41575052  // "AWPR"

// MARK: - Dynamic Localization Manager (Auto / English "Agent Wing" / 简体中文 "代理之翼")

enum AppLanguage: String {
    case auto = "auto"
    case en = "en"
    case zh = "zh"
}

final class LocalizationManager {
    static let shared = LocalizationManager()
    private let lock = NSLock()
    private var _language: AppLanguage

    private init() {
        if let forced = ProcessInfo.processInfo.environment["AGENT_WING_LANG"]?.lowercased() {
            if forced.hasPrefix("zh") {
                _language = .zh
                return
            } else if forced.hasPrefix("en") {
                _language = .en
                return
            }
        }
        if let saved = UserDefaults.standard.string(forKey: "appLanguage"),
           let parsed = AppLanguage(rawValue: saved) {
            _language = parsed
        } else {
            _language = .auto
        }
    }

    var language: AppLanguage {
        lock.lock()
        let v = _language
        lock.unlock()
        return v
    }

    func setLanguage(_ lang: AppLanguage) {
        lock.lock()
        _language = lang
        lock.unlock()
        UserDefaults.standard.set(lang.rawValue, forKey: "appLanguage")
    }

    var isZH: Bool {
        switch language {
        case .zh: return true
        case .en: return false
        case .auto: return (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("zh")
        }
    }
}

@inline(__always)
private func L(_ en: String, _ zh: String) -> String {
    return LocalizationManager.shared.isZH ? zh : en
}

@inline(__always)
private var appBrandName: String {
    return L("Agent Wing", "代理之翼")
}

// MARK: - UU Remote Guard

/// Adding or removing a display kills UU Remote's SCStream, and UURemoteServer does not recover by itself.
enum UURemoteGuard {
    private static var pendingRefresh: DispatchWorkItem?

    /// UURemoteServer holds this named power assertion only while a remote session is connected.
    static func sessionActive() -> Bool {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byPid = raw?.takeRetainedValue() as? [AnyHashable: [[String: Any]]] else { return false }
        return byPid.values.joined().contains { ($0["AssertName"] as? String) == "UURemote Disable Display Sleep" }
    }

    /// Call on the main thread after a display was added or removed. UURemoteService relaunches the server.
    static func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            p.arguments = ["-x", "UURemoteServer"]
            try? p.run()
            NSLog("[Agent Wing] display layout changed, UURemoteServer refreshed")
        }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }
}

// MARK: - Native 2x HiDPI Virtual Display Manager

final class HiDPIVirtualDisplayManager {
    private var virtualDisplay: CGVirtualDisplay?
    private var isCreating = false  // create() spins the run loop; block re-entry
    private var targetLogicalW: Int = 1440
    private var targetLogicalH: Int = 900
    var onReconfigured: ((CGRect) -> Void)?
    var onBoundsChanged: ((CGRect?) -> Void)?

    private func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }

    private func isValidVirtualBounds(_ b: CGRect) -> Bool {
        guard b.width >= 640 && b.height >= 440 else { return false }
        let mainB = CGDisplayBounds(CGMainDisplayID())
        let mid = CGPoint(x: b.midX, y: b.midY)
        return !mainB.contains(mid)
    }

    private func diagonalTargetOrigin(excluding displayID: CGDirectDisplayID) -> CGPoint {
        let others = onlineDisplays().filter { $0 != displayID }
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let maxRight = others.map { CGDisplayBounds($0).maxX }.max() ?? mainBounds.maxX
        let maxBottom = others.map { CGDisplayBounds($0).maxY }.max() ?? mainBounds.maxY
        return CGPoint(x: round(maxRight), y: round(maxBottom))
    }

    private func primaryLogicalSize() -> (Int, Int) {
        let mainID = CGMainDisplayID()
        if let m = CGDisplayCopyDisplayMode(mainID), m.width >= 800, m.height >= 600 {
            return (Int(m.width), Int(m.height))
        }
        return (1440, 900)
    }

    private func applyHiDPIMode(_ displayID: CGDirectDisplayID, w: Int, h: Int) -> Bool {
        let targetPW = w * 2
        let targetPH = h * 2
        let targetOrigin = diagonalTargetOrigin(excluding: displayID)
        let curBounds = CGDisplayBounds(displayID)
        let originMatches = abs(curBounds.origin.x - targetOrigin.x) <= 2.0 && abs(curBounds.origin.y - targetOrigin.y) <= 2.0

        let curMode = CGDisplayCopyDisplayMode(displayID)
        let modeMatches = (curMode?.width == w && curMode?.height == h && curMode?.pixelWidth == targetPW && curMode?.pixelHeight == targetPH)
        if modeMatches && originMatches {
            return true
        }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        if !modeMatches {
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode],
               let m = modes.first(where: { $0.width == w && $0.height == h && $0.pixelWidth == targetPW && $0.pixelHeight == targetPH }) {
                if CGConfigureDisplayWithDisplayMode(cfg, displayID, m, nil) != .success {
                    CGCancelDisplayConfiguration(cfg)
                    return false
                }
            }
        }
        // Place diagonally off the bottom-right corner of all active physical/primary displays (zero shared edge)
        CGConfigureDisplayOrigin(cfg, displayID, Int32(targetOrigin.x), Int32(targetOrigin.y))
        let ok = CGCompleteDisplayConfiguration(cfg, .forSession) == .success
        if ok {
            onBoundsChanged?(activeDisplayBounds())
        }
        return ok
    }

    func repositionDiagonalIfNeeded() {
        guard let did = activeDisplayID else {
            onBoundsChanged?(nil)
            return
        }
        _ = applyHiDPIMode(did, w: targetLogicalW, h: targetLogicalH)
        onBoundsChanged?(activeDisplayBounds())
    }

    func info() -> [String: Any]? {
        guard let vd = virtualDisplay, vd.displayID != 0, onlineDisplays().contains(vd.displayID) else {
            return nil
        }
        let did = vd.displayID
        let b = CGDisplayBounds(did)
        let mode = CGDisplayCopyDisplayMode(did)
        let lw = mode?.width ?? Int(b.width)
        let lh = mode?.height ?? Int(b.height)
        let pw = mode?.pixelWidth ?? lw
        let ph = mode?.pixelHeight ?? lh
        let scale = lw > 0 ? Double(pw) / Double(lw) : 1.0
        return [
            "display_id": Int(did),
            "name": "Agent Wing",
            "x": Double(b.origin.x),
            "y": Double(b.origin.y),
            "width": Double(b.size.width),
            "height": Double(b.size.height),
            "pixel_width": pw,
            "pixel_height": ph,
            "scale": scale,
            "hidpi": scale >= 1.9,
        ]
    }

    func create(width: Int? = nil, height: Int? = nil) -> [String: Any]? {
        let (pwDef, phDef) = primaryLogicalSize()
        let w = (width != nil && width! >= 800) ? width! : pwDef
        let h = (height != nil && height! >= 600) ? height! : phDef
        targetLogicalW = w
        targetLogicalH = h

        if let existing = info() {
            if let did = existing["display_id"] as? Int {
                _ = applyHiDPIMode(CGDirectDisplayID(did), w: w, h: h)
            }
            return info()
        }
        if isCreating { return info() }
        isCreating = true
        defer { isCreating = false }

        // WindowServer may hand virtual displays of different processes the same CGDisplayUnitNumber.
        // SCStream (used by UU Remote) routes by unit, so a clash streams the wrong screen.
        // Keep clashing displays alive as placeholders until a free unit is assigned, then drop them.
        let usedUnits = Set(onlineDisplays().map { CGDisplayUnitNumber($0) })
        var placeholders: [CGVirtualDisplay] = []
        for attempt in 0..<4 {
            guard let vd = createOne(w: w, h: h, serialNum: UInt32(1 + attempt)) else { break }
            virtualDisplay = vd
            let unit = CGDisplayUnitNumber(vd.displayID)
            if !usedUnits.contains(unit) {
                NSLog("[Agent Wing] virtual display id=%u unit=%u (placeholders=%d)", vd.displayID, unit, placeholders.count)
                break
            }
            NSLog("[Agent Wing] virtual display id=%u clashes on unit=%u, retry %d", vd.displayID, unit, attempt + 1)
            placeholders.append(vd)
        }
        guard let vd = virtualDisplay else { return nil }
        placeholders.removeAll()
        UURemoteGuard.scheduleRefresh()

        _ = applyHiDPIMode(vd.displayID, w: w, h: h)
        let settleDeadline = Date().addingTimeInterval(0.8)
        while !isValidVirtualBounds(CGDisplayBounds(vd.displayID)) && Date() < settleDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            _ = applyHiDPIMode(vd.displayID, w: w, h: h)
        }
        onBoundsChanged?(activeDisplayBounds())
        let did = vd.displayID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, self.virtualDisplay?.displayID == did else { return }
            _ = self.applyHiDPIMode(did, w: self.targetLogicalW, h: self.targetLogicalH)
            if let bounds = self.activeDisplayBounds() {
                self.onBoundsChanged?(bounds)
                self.onReconfigured?(bounds)
            }
        }
        return info()
    }

    private func createOne(w: Int, h: Int, serialNum: UInt32) -> CGVirtualDisplay? {
        let desc = CGVirtualDisplayDescriptor()
        desc.setDispatchQueue(DispatchQueue.main)
        desc.name = "Agent Wing"
        desc.maxPixelsWide = UInt32(max(3840, w * 2))
        desc.maxPixelsHigh = UInt32(max(2160, h * 2))
        desc.sizeInMillimeters = CGSize(width: 600, height: 375)
        desc.vendorID = 0x4157  // "AW"
        desc.productID = 0x5747 // "WG"
        desc.serialNum = serialNum

        let vd = CGVirtualDisplay(descriptor: desc)
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        let modeSpecs: [(Int, Int)] = [
            (w, h),
            (w * 2, h * 2),
            (1440, 900),
            (2880, 1800),
            (1280, 960),
            (2560, 1920),
            (1680, 1050),
            (1920, 1080),
        ]
        var seen = Set<String>()
        var cgModes: [CGVirtualDisplayMode] = []
        for (mw, mh) in modeSpecs {
            let key = "\(mw)x\(mh)"
            if seen.insert(key).inserted {
                cgModes.append(CGVirtualDisplayMode(width: UInt(mw), height: UInt(mh), refreshRate: 60))
            }
        }
        settings.modes = cgModes
        guard vd.apply(settings), vd.displayID != 0 else { return nil }

        let deadline = Date().addingTimeInterval(2.5)
        while !onlineDisplays().contains(vd.displayID) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        return vd
    }

    var activeDisplayID: CGDirectDisplayID? {
        guard let vd = virtualDisplay, vd.displayID != 0, onlineDisplays().contains(vd.displayID) else {
            return nil
        }
        return vd.displayID
    }

    func activeDisplayBounds() -> CGRect? {
        guard let did = activeDisplayID else { return nil }
        let b = CGDisplayBounds(did)
        return isValidVirtualBounds(b) ? b : nil
    }

    func remove() -> Bool {
        guard virtualDisplay != nil else { return false }
        if UURemoteGuard.sessionActive() {
            NSLog("[Agent Wing] UU Remote session active, keeping the virtual display")
            return false
        }
        virtualDisplay = nil
        onBoundsChanged?(nil)
        UURemoteGuard.scheduleRefresh()
        return true
    }
}

// MARK: - Physical Mouse Fence (Prevents Accidental Mouse Entry into Virtual Display)

final class VirtualDisplayMouseFence {
    private let lock = NSLock()
    private var vdBounds: CGRect? = nil
    private var allowedRects: [CGRect] = []
    private var lastSafePoint: CGPoint = CGPoint(x: 400, y: 400)
    private var bypassUntil: CFAbsoluteTime = 0
    private var enabled: Bool = true

    private var eventTap: CFMachPort? = nil
    private var runLoopSource: CFRunLoopSource? = nil

    var isActive: Bool {
        lock.lock()
        let active = (eventTap != nil) && enabled
        lock.unlock()
        return active
    }

    func start() {
        guard eventTap == nil else { return }
        guard AXIsProcessTrusted() else { return }
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
                let fence = Unmanaged<VirtualDisplayMouseFence>.fromOpaque(userInfo).takeUnretainedValue()
                return fence.handleEvent(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return
        }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        lock.lock()
        eventTap = tap
        runLoopSource = src
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let tap = eventTap
        let src = runLoopSource
        eventTap = nil
        runLoopSource = nil
        lock.unlock()
        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = src {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
    }

    func allowBypass(seconds: TimeInterval) {
        let until = CFAbsoluteTimeGetCurrent() + max(0.05, seconds)
        lock.lock()
        if until > bypassUntil { bypassUntil = until }
        lock.unlock()
    }

    func updateBounds(vdBounds newVD: CGRect?, vdDisplayID: CGDirectDisplayID?) {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        var allowed: [CGRect] = []
        for i in 0..<Int(n) {
            let d = ids[i]
            if let vid = vdDisplayID, d == vid { continue }
            let b = CGDisplayBounds(d)
            if b.width >= 320 && b.height >= 240 {
                allowed.append(b)
            }
        }
        if allowed.isEmpty {
            allowed = [CGDisplayBounds(CGMainDisplayID())]
        }
        let mainB = allowed[0]
        lock.lock()
        vdBounds = newVD
        allowedRects = allowed
        if !allowed.contains(where: { $0.contains(lastSafePoint) }) {
            lastSafePoint = CGPoint(x: mainB.midX, y: mainB.midY)
        }
        lock.unlock()
        if newVD != nil && eventTap == nil {
            DispatchQueue.main.async { [weak self] in self?.start() }
        }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap = tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Always allow synthetic events from Agent Wing preview forwarding or agent automation tools (cua-driver)
        if event.getIntegerValueField(.eventSourceUserData) == PREVIEW_EVENT_MAGIC {
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUnixProcessID) != 0 {
            return Unmanaged.passUnretained(event)
        }

        let now = CFAbsoluteTimeGetCurrent()
        let loc = event.location

        lock.lock()
        guard enabled, let vd = vdBounds else {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }
        if now < bypassUntil {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }
        if !vd.contains(loc) {
            if allowedRects.contains(where: { $0.contains(loc) }) {
                lastSafePoint = loc
            }
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }
        // Physical pointer crossed into virtual display — clamp cleanly back to the main/allowed display
        let targetRect = allowedRects.first(where: { $0.contains(lastSafePoint) }) ?? allowedRects.first ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let safeX = min(max(lastSafePoint.x, targetRect.minX + 2), targetRect.maxX - 2)
        let safeY = min(max(lastSafePoint.y, targetRect.minY + 2), targetRect.maxY - 2)
        let clamped = CGPoint(x: safeX, y: safeY)
        lastSafePoint = clamped
        lock.unlock()

        CGWarpMouseCursorPosition(clamped)
        return nil
    }
}

// MARK: - Pure Swift Native AX Window Manager (Zero External Dependencies)

struct VDisplayWindowInfo {
    let pid: Int32
    let windowID: Int
    let appName: String
    let title: String
    let bounds: CGRect
}

struct SavedRect: Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    init(_ r: CGRect) {
        self.x = Double(r.origin.x)
        self.y = Double(r.origin.y)
        self.width = Double(r.size.width)
        self.height = Double(r.size.height)
    }
}

struct VDisplayPersistentState: Codable {
    var stageActive: Bool = false
    var standbyChromeWindowID: Int? = nil
    var pinnedApps: [String] = []
    var userUnpinnedApps: [String] = []
    var savedWindowFrames: [String: SavedRect] = [:]  // "<pid>:<wid>" -> primary screen rect
    var savedAppFrames: [String: SavedRect] = [:]     // "<appName>" -> primary screen rect

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stageActive = try c.decodeIfPresent(Bool.self, forKey: .stageActive) ?? false
        standbyChromeWindowID = try c.decodeIfPresent(Int.self, forKey: .standbyChromeWindowID)
        pinnedApps = try c.decodeIfPresent([String].self, forKey: .pinnedApps) ?? []
        userUnpinnedApps = try c.decodeIfPresent([String].self, forKey: .userUnpinnedApps) ?? []
        savedWindowFrames = try c.decodeIfPresent([String: SavedRect].self, forKey: .savedWindowFrames) ?? [:]
        savedAppFrames = try c.decodeIfPresent([String: SavedRect].self, forKey: .savedAppFrames) ?? [:]
    }
}

final class NativeWindowManager {
    private let stateURL: URL
    private let lock = NSLock()
    private var state: VDisplayPersistentState

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("AgentWing", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.stateURL = dir.appendingPathComponent("vdisplay_state.json")
        if let data = try? Data(contentsOf: stateURL),
           let loaded = try? JSONDecoder().decode(VDisplayPersistentState.self, from: data) {
            self.state = loaded
        } else {
            self.state = VDisplayPersistentState()
        }
        // 2026-12-23: Do NOT auto-pin Gemini.app to the virtual display anymore (Gemini tasks run in Tart agent-vm).
        // Respect whatever pinnedApps the user explicitly configured.
    }

    private func saveLocked() {
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    var isStageActive: Bool {
        lock.lock()
        let v = state.stageActive
        lock.unlock()
        return v
    }

    func setStageActive(_ active: Bool) {
        lock.lock()
        state.stageActive = active
        saveLocked()
        lock.unlock()
    }

    var standbyChromeWindowID: Int? {
        lock.lock()
        let v = state.standbyChromeWindowID
        lock.unlock()
        return v
    }

    func isAppPinned(_ appName: String) -> Bool {
        lock.lock()
        let res = state.pinnedApps.contains(where: { $0.caseInsensitiveCompare(appName) == .orderedSame })
        lock.unlock()
        return res
    }

    func pinnedAppNames() -> [String] {
        lock.lock()
        let res = state.pinnedApps
        lock.unlock()
        return res
    }

    func setAppPinned(_ appName: String, pinned: Bool, userInitiated: Bool = false) {
        lock.lock()
        state.pinnedApps.removeAll(where: { $0.caseInsensitiveCompare(appName) == .orderedSame })
        if pinned {
            state.pinnedApps.append(appName)
            state.userUnpinnedApps.removeAll(where: { $0.caseInsensitiveCompare(appName) == .orderedSame })
        } else if userInitiated {
            if !state.userUnpinnedApps.contains(where: { $0.caseInsensitiveCompare(appName) == .orderedSame }) {
                state.userUnpinnedApps.append(appName)
            }
        }
        saveLocked()
        lock.unlock()
    }

    var pinnedAppsList: [String] {
        lock.lock()
        let list = state.pinnedApps
        lock.unlock()
        return list
    }

    func listAllNormalWindows() -> [VDisplayWindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let myPid = ProcessInfo.processInfo.processIdentifier
        var out: [VDisplayWindowInfo] = []
        for raw in list {
            guard let layer = raw[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pidNum = raw[kCGWindowOwnerPID as String] as? Int32, pidNum != myPid else { continue }
            guard let widNum = raw[kCGWindowNumber as String] as? Int else { continue }
            guard let bDict = raw[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary) else { continue }
            if rect.width < 120 || rect.height < 80 { continue }
            let owner = (raw[kCGWindowOwnerName as String] as? String) ?? ""
            if owner.isEmpty || owner == "Window Server" || owner == "Dock" || owner == "Control Center" || owner == "Agent Wing" {
                continue
            }
            let title = ((raw[kCGWindowName as String] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(VDisplayWindowInfo(pid: pidNum, windowID: widNum, appName: owner, title: title, bounds: rect))
        }
        return out
    }

    func scanWindowsOnDisplay(bounds vdBounds: CGRect) -> [VDisplayWindowInfo] {
        return listAllNormalWindows().filter { w in
            let cx = w.bounds.midX
            let cy = w.bounds.midY
            return cx >= vdBounds.minX - 20 && cx <= vdBounds.maxX + 40
                && cy >= vdBounds.minY - 40 && cy <= vdBounds.maxY + 40
        }
    }

    private func isOnVirtualDisplay(_ rect: CGRect, vdBounds: CGRect) -> Bool {
        let cx = rect.midX
        let cy = rect.midY
        return cx >= vdBounds.minX - 20 && cx <= vdBounds.maxX + 40
            && cy >= vdBounds.minY - 40 && cy <= vdBounds.maxY + 40
    }

    private func targetRectOnVirtualDisplay(_ vdBounds: CGRect, preserving original: CGRect?) -> CGRect {
        let marginX: CGFloat = 36
        let marginTop: CGFloat = 34
        let marginBottom: CGFloat = 24
        let maxW = max(640, vdBounds.width - marginX * 2)
        let maxH = max(440, vdBounds.height - marginTop - marginBottom)
        let w: CGFloat
        let h: CGFloat
        if let orig = original, (orig.width < 600 || orig.height < 420) {
            // Preserve compact dimensions for auxiliary sheets/popovers/dialogs instead of stretching them
            w = min(maxW, max(80, orig.width))
            h = min(maxH, max(40, orig.height))
        } else {
            w = min(maxW, max(720, original?.width ?? maxW))
            h = min(maxH, max(500, original?.height ?? maxH))
        }
        let x = vdBounds.minX + (vdBounds.width - w) / 2.0
        let y = vdBounds.minY + marginTop + max(0, (maxH - h) / 2.0)
        return CGRect(x: round(x), y: round(y), width: round(w), height: round(h))
    }

    private func fallbackRectOnPrimary(preserving current: CGRect) -> CGRect {
        let mainB = CGDisplayBounds(CGMainDisplayID())
        let maxW = max(640, mainB.width - 80)
        let maxH = max(460, mainB.height - 100)
        let w = min(maxW, max(720, current.width))
        let h = min(maxH, max(500, current.height))
        let x = mainB.minX + (mainB.width - w) / 2.0
        let y = mainB.minY + 48 + max(0, (maxH - h) / 2.0)
        return CGRect(x: round(x), y: round(y), width: round(w), height: round(h))
    }

    private func axWindows(for pid: Int32) -> [AXUIElement] {
        let appEl = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value)
        guard err == .success, let arr = value as? [AXUIElement] else { return [] }
        return arr
    }

    private func axWindowID(_ el: AXUIElement) -> Int? {
        var wid: CGWindowID = 0
        if _AXUIElementGetWindow(el, &wid) == .success, wid != 0 {
            return Int(wid)
        }
        return nil
    }

    private func axFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef, let sVal = sizeRef,
              CFGetTypeID(pVal) == AXValueGetTypeID(),
              CFGetTypeID(sVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(pVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sVal as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    @discardableResult
    private func setAXFrame(_ el: AXUIElement, to rect: CGRect) -> Bool {
        var pt = rect.origin
        var sz = rect.size
        guard let posVal = AXValueCreate(.cgPoint, &pt),
              let sizeVal = AXValueCreate(.cgSize, &sz) else { return false }
        // Set position -> size -> position to cross display boundaries reliably on macOS
        let e1 = AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, posVal)
        _ = AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sizeVal)
        let e2 = AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, posVal)
        return (e1 == .success || e2 == .success)
    }

    private func moveAXElement(_ el: AXUIElement, to dest: CGRect, vdBounds: CGRect, maxAttempts: Int = 3) -> Bool {
        for attempt in 0..<maxAttempts {
            _ = setAXFrame(el, to: dest)
            Thread.sleep(forTimeInterval: attempt == 0 ? 0.08 : 0.16)
            if let after = axFrame(el), isOnVirtualDisplay(after, vdBounds: vdBounds) {
                return true
            }
        }
        return false
    }

    private func findPIDs(for appName: String) -> [Int32] {
        let needle = appName.lowercased()
        let apps = NSWorkspace.shared.runningApplications
        var exact: [Int32] = []
        var partial: [Int32] = []
        for app in apps {
            let lname = (app.localizedName ?? "").lowercased()
            let bid = (app.bundleIdentifier ?? "").lowercased()
            if lname == needle || bid == needle {
                exact.append(app.processIdentifier)
            } else if !needle.isEmpty && (lname.contains(needle) || bid.contains(needle)) {
                partial.append(app.processIdentifier)
            }
        }
        return exact.isEmpty ? partial : exact
    }

    func moveWindowToVirtualDisplay(pid: Int32, windowID: Int?, appName: String, vdBounds: CGRect) -> (ok: Bool, moved: Int, error: String?) {
        guard AXIsProcessTrusted() else {
            return (false, 0, "Accessibility permission required to move windows")
        }
        let wins = axWindows(for: pid)
        if wins.isEmpty {
            return (false, 0, "No accessible windows found for pid \(pid)")
        }
        let targetEl: AXUIElement?
        if let wid = windowID {
            targetEl = wins.first(where: { axWindowID($0) == wid }) ?? wins.first
        } else {
            // Pick largest window
            targetEl = wins.max(by: { (axFrame($0)?.width ?? 0) * (axFrame($0)?.height ?? 0) < (axFrame($1)?.width ?? 0) * (axFrame($1)?.height ?? 0) })
        }
        guard let el = targetEl else {
            return (false, 0, "Target window not found")
        }
        let curFrame = axFrame(el)
        let resolvedWid = windowID ?? axWindowID(el) ?? 0
        if let cf = curFrame, !isOnVirtualDisplay(cf, vdBounds: vdBounds) {
            lock.lock()
            if resolvedWid != 0 {
                state.savedWindowFrames["\(pid):\(resolvedWid)"] = SavedRect(cf)
            }
            if !appName.isEmpty {
                state.savedAppFrames[appName] = SavedRect(cf)
            }
            saveLocked()
            lock.unlock()
        }
        let dest = targetRectOnVirtualDisplay(vdBounds, preserving: curFrame)
        let ok = moveAXElement(el, to: dest, vdBounds: vdBounds)
        return (ok, ok ? 1 : 0, ok ? nil : "Window did not land on virtual display after AX move")
    }

    func restoreWindowFromVirtualDisplay(pid: Int32, windowID: Int?, appName: String, vdBounds: CGRect?) -> (ok: Bool, restored: Int) {
        guard AXIsProcessTrusted() else { return (false, 0) }
        let wins = axWindows(for: pid)
        guard !wins.isEmpty else { return (false, 0) }
        let targetEl: AXUIElement?
        if let wid = windowID {
            targetEl = wins.first(where: { axWindowID($0) == wid })
        } else {
            targetEl = wins.first(where: { el in
                guard let f = axFrame(el), let vdb = vdBounds else { return true }
                return isOnVirtualDisplay(f, vdBounds: vdb)
            }) ?? wins.first
        }
        guard let el = targetEl, let curFrame = axFrame(el) else { return (false, 0) }
        let resolvedWid = windowID ?? axWindowID(el) ?? 0
        let key = "\(pid):\(resolvedWid)"

        lock.lock()
        let saved = state.savedWindowFrames[key] ?? (!appName.isEmpty ? state.savedAppFrames[appName] : nil)
        lock.unlock()

        let dest = saved?.cgRect ?? fallbackRectOnPrimary(preserving: curFrame)
        let ok = setAXFrame(el, to: dest)
        if ok {
            lock.lock()
            state.savedWindowFrames.removeValue(forKey: key)
            saveLocked()
            lock.unlock()
        }
        return (ok, ok ? 1 : 0)
    }

    private func isMenuBarStrip(_ rect: CGRect) -> Bool {
        return rect.minY < 34 && rect.height <= 36
    }

    func moveAppToVirtualDisplay(appName: String, vdBounds: CGRect, pin: Bool) -> (ok: Bool, moved: Int, error: String?) {
        if pin {
            setAppPinned(appName, pinned: true)
        }
        guard AXIsProcessTrusted() else {
            return (false, 0, "Accessibility permission required")
        }
        let pids = findPIDs(for: appName)
        guard !pids.isEmpty else {
            return (false, 0, "App '\(appName)' is not running")
        }
        var moved = 0
        var alreadyParked = 0
        for pid in pids {
            let wins = axWindows(for: pid)
            for el in wins {
                guard let cf = axFrame(el), cf.width >= 80, cf.height >= 40, !isMenuBarStrip(cf) else { continue }
                let wid = axWindowID(el) ?? 0
                if isOnVirtualDisplay(cf, vdBounds: vdBounds) {
                    if cf.width <= vdBounds.width + 20 && cf.height <= vdBounds.height + 20 {
                        alreadyParked += 1
                        continue
                    }
                } else {
                    lock.lock()
                    if wid != 0 && state.savedWindowFrames["\(pid):\(wid)"] == nil {
                        state.savedWindowFrames["\(pid):\(wid)"] = SavedRect(cf)
                    }
                    if cf.width >= 300 && cf.height >= 240 && state.savedAppFrames[appName] == nil {
                        state.savedAppFrames[appName] = SavedRect(cf)
                    }
                    saveLocked()
                    lock.unlock()
                }
                let dest = targetRectOnVirtualDisplay(vdBounds, preserving: cf)
                if moveAXElement(el, to: dest, vdBounds: vdBounds) {
                    moved += 1
                }
            }
        }
        let ok = (moved + alreadyParked) > 0
        return (ok, moved, ok ? nil : "Window(s) for '\(appName)' did not land on virtual display")
    }

    @discardableResult
    func enforcePinnedAppsOnVirtualDisplay(vdBounds: CGRect, targetAppName: String? = nil) -> Int {
        guard AXIsProcessTrusted() else { return 0 }
        let pinned = pinnedAppNames()
        guard !pinned.isEmpty else { return 0 }

        let candidates: [String]
        if let target = targetAppName {
            guard pinned.contains(where: { $0.caseInsensitiveCompare(target) == .orderedSame }) else { return 0 }
            candidates = [target]
        } else {
            candidates = pinned
        }

        // Fast CGWindowList pre-scan (<2ms) so idle ticks do zero AX IPC unless a pinned window escaped.
        var escapedApps = Set<String>()
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for raw in list {
                guard let layer = raw[kCGWindowLayer as String] as? Int, layer >= 0 && layer <= 105 else { continue }
                guard let owner = raw[kCGWindowOwnerName as String] as? String, !owner.isEmpty else { continue }
                guard let matched = candidates.first(where: { $0.caseInsensitiveCompare(owner) == .orderedSame }) else { continue }
                guard let bDict = raw[kCGWindowBounds as String] as? [String: Any],
                      let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary) else { continue }
                if rect.width < 80 || rect.height < 40 || isMenuBarStrip(rect) { continue }
                if !isOnVirtualDisplay(rect, vdBounds: vdBounds) {
                    escapedApps.insert(matched)
                }
            }
        }

        // If triggered directly by activation of a pinned app, still inspect its AX windows even if CGWindowList lagged.
        if let target = targetAppName {
            escapedApps.insert(target)
        }
        guard !escapedApps.isEmpty else { return 0 }

        var movedTotal = 0
        for appName in escapedApps {
            let pids = findPIDs(for: appName)
            for pid in pids {
                let wins = axWindows(for: pid)
                for el in wins {
                    guard let cf = axFrame(el), cf.width >= 80, cf.height >= 40, !isMenuBarStrip(cf) else { continue }
                    if isOnVirtualDisplay(cf, vdBounds: vdBounds) { continue }
                    let wid = axWindowID(el) ?? 0
                    lock.lock()
                    if wid != 0 && state.savedWindowFrames["\(pid):\(wid)"] == nil {
                        state.savedWindowFrames["\(pid):\(wid)"] = SavedRect(cf)
                    }
                    if cf.width >= 300 && cf.height >= 240 && state.savedAppFrames[appName] == nil {
                        state.savedAppFrames[appName] = SavedRect(cf)
                    }
                    saveLocked()
                    lock.unlock()
                    let dest = targetRectOnVirtualDisplay(vdBounds, preserving: cf)
                    if setAXFrame(el, to: dest) {
                        movedTotal += 1
                    }
                }
            }
        }
        return movedTotal
    }

    func restoreAppFromVirtualDisplay(appName: String, vdBounds: CGRect?, forceUnpin: Bool) -> (ok: Bool, restored: Int) {
        if !forceUnpin && isAppPinned(appName) {
            return (true, 0)
        }
        if forceUnpin {
            setAppPinned(appName, pinned: false, userInitiated: true)
        }
        guard AXIsProcessTrusted() else { return (false, 0) }
        let pids = findPIDs(for: appName)
        var restored = 0
        for pid in pids {
            let wins = axWindows(for: pid)
            for el in wins {
                guard let cf = axFrame(el) else { continue }
                if let vdb = vdBounds, !isOnVirtualDisplay(cf, vdBounds: vdb) {
                    continue
                }
                let wid = axWindowID(el) ?? 0
                let key = "\(pid):\(wid)"
                lock.lock()
                let saved = state.savedWindowFrames[key] ?? state.savedAppFrames[appName]
                lock.unlock()
                let dest = saved?.cgRect ?? fallbackRectOnPrimary(preserving: cf)
                if setAXFrame(el, to: dest) {
                    restored += 1
                    lock.lock()
                    state.savedWindowFrames.removeValue(forKey: key)
                    saveLocked()
                    lock.unlock()
                }
            }
        }
        return (true, restored)
    }

    func restoreAllWindowsFromVirtualDisplay(vdBounds: CGRect?) -> Int {
        guard let vdb = vdBounds else { return 0 }
        // Close dedicated standby Chrome window cleanly if it only holds blank/newtab pages
        if let sid = standbyChromeWindowID {
            _ = closeStandbyChromeWindowIfEmpty(windowID: sid)
        }
        let wins = scanWindowsOnDisplay(bounds: vdb)
        var restored = 0
        for w in wins {
            let r = restoreWindowFromVirtualDisplay(pid: w.pid, windowID: w.windowID, appName: w.appName, vdBounds: vdb)
            restored += r.restored
        }
        lock.lock()
        state.pinnedApps.removeAll()
        state.standbyChromeWindowID = nil
        saveLocked()
        lock.unlock()
        return restored
    }

    private func runAppleScript(_ source: String, args: [String] = []) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        if args.isEmpty {
            p.arguments = ["-e", source]
        } else {
            p.arguments = ["-e", source, "--"] + args
        }
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    private struct ChromeASWindow {
        let id: Int
        let bounds: CGRect
        let tabCount: Int
        let firstURL: String
    }

    private func listChromeAppleScriptWindows() -> [ChromeASWindow] {
        let script = """
        tell application "System Events"
            if not (exists process "Google Chrome") then return ""
        end tell
        tell application "Google Chrome"
            set out to ""
            repeat with w in windows
                try
                    set wid to id of w
                    set b to bounds of w
                    set tc to count of tabs of w
                    set u to ""
                    if tc > 0 then set u to URL of tab 1 of w
                    set out to out & wid & "|" & (item 1 of b) & "," & (item 2 of b) & "," & (item 3 of b) & "," & (item 4 of b) & "|" & tc & "|" & u & linefeed
                end try
            end repeat
            return out
        end tell
        """
        guard let raw = runAppleScript(script), !raw.isEmpty else { return [] }
        var out: [ChromeASWindow] = []
        for line in raw.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3, let wid = Int(parts[0].trimmingCharacters(in: .whitespaces)) else { continue }
            let nums = parts[1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard nums.count == 4 else { continue }
            let rect = CGRect(x: nums[0], y: nums[1], width: max(0, nums[2] - nums[0]), height: max(0, nums[3] - nums[1]))
            let tc = Int(parts[2].trimmingCharacters(in: .whitespaces)) ?? 0
            let u = parts.count > 3 ? parts[3] : ""
            out.append(ChromeASWindow(id: wid, bounds: rect, tabCount: tc, firstURL: u))
        }
        return out
    }

    private func positionChromeAppleScriptWindow(windowID: Int, vdBounds: CGRect) -> Bool {
        let x1 = Int(round(vdBounds.minX + 24))
        let y1 = Int(round(vdBounds.minY + 32))
        let x2 = Int(round(vdBounds.maxX - 24))
        let y2 = Int(round(vdBounds.maxY - 24))
        let script = """
        on run argv
            set targetID to item 1 of argv
            set x1 to (item 2 of argv) as integer
            set y1 to (item 3 of argv) as integer
            set x2 to (item 4 of argv) as integer
            set y2 to (item 5 of argv) as integer
            tell application "Google Chrome"
                repeat with w in windows
                    if ((id of w) as string) is targetID then
                        set bounds of w to {x1, y1, x2, y2}
                        delay 0.08
                        set b to bounds of w
                        return (item 1 of b as string) & "," & (item 2 of b as string) & "," & (item 3 of b as string) & "," & (item 4 of b as string)
                    end if
                end repeat
            end tell
            return ""
        end run
        """
        for attempt in 0..<2 {
            if let out = runAppleScript(script, args: [String(windowID), String(x1), String(y1), String(x2), String(y2)]) {
                let nums = out.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if nums.count == 4 {
                    let rect = CGRect(x: nums[0], y: nums[1], width: max(0, nums[2] - nums[0]), height: max(0, nums[3] - nums[1]))
                    if isOnVirtualDisplay(rect, vdBounds: vdBounds) {
                        return true
                    }
                }
            }
            if attempt == 0 {
                // Fallback: nudge matching about:blank Chrome window via AX if Chrome clamped AppleScript bounds
                let pids = findPIDs(for: "Google Chrome")
                let dest = CGRect(x: CGFloat(x1), y: CGFloat(y1), width: CGFloat(x2 - x1), height: CGFloat(y2 - y1))
                for pid in pids {
                    for el in axWindows(for: pid) {
                        var titleRef: CFTypeRef?
                        AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &titleRef)
                        let title = (titleRef as? String) ?? ""
                        if title.contains("about:blank") || title == "Google Chrome" {
                            if moveAXElement(el, to: dest, vdBounds: vdBounds) {
                                return true
                            }
                        }
                    }
                }
            }
        }
        return false
    }

    private func closeStandbyChromeWindowIfEmpty(windowID: Int) -> Bool {
        let script = """
        on run argv
            set targetID to item 1 of argv
            tell application "System Events"
                if not (exists process "Google Chrome") then return "closed"
            end tell
            tell application "Google Chrome"
                repeat with w in windows
                    if ((id of w) as string) is targetID then
                        set tCount to count of tabs of w
                        if tCount is 0 then
                            close w
                            return "closed"
                        else if tCount is 1 then
                            set u to URL of tab 1 of w
                            if u is "about:blank" or u starts with "chrome://newtab" or u is "" then
                                close w
                                return "closed"
                            end if
                        end if
                        return "kept"
                    end if
                end repeat
            end tell
            return "missing"
        end run
        """
        let res = runAppleScript(script, args: [String(windowID)])
        return res == "closed" || res == "missing"
    }

    /// Ensures a single dedicated standby Google Chrome window (tracked by real Chrome AppleScript/Extension windowId)
    /// sits on the virtual display, NEVER touching or relocating the user's primary-screen Chrome windows.
    func ensureStandbyChromeWindow(vdBounds: CGRect) -> [String: Any] {
        guard FileManager.default.fileExists(atPath: "/Applications/Google Chrome.app") else {
            return ["ok": false, "reason": "Google Chrome not installed"]
        }
        let asWindows = listChromeAppleScriptWindows()

        // 1. Reuse tracked Chrome window ID if still alive
        if let sid = standbyChromeWindowID, let match = asWindows.first(where: { $0.id == sid }) {
            if !isOnVirtualDisplay(match.bounds, vdBounds: vdBounds) || match.bounds.width > vdBounds.width + 20 || match.bounds.height > vdBounds.height + 20 {
                _ = positionChromeAppleScriptWindow(windowID: sid, vdBounds: vdBounds)
            }
            return ["ok": true, "window_id": sid, "reused": true]
        }

        // 2. Reuse any Chrome window already parked on the virtual display (saving its real Chrome window ID)
        if let onVD = asWindows.first(where: { isOnVirtualDisplay($0.bounds, vdBounds: vdBounds) }) {
            if onVD.bounds.width > vdBounds.width + 20 || onVD.bounds.height > vdBounds.height + 20 {
                _ = positionChromeAppleScriptWindow(windowID: onVD.id, vdBounds: vdBounds)
            }
            lock.lock()
            state.standbyChromeWindowID = onVD.id
            saveLocked()
            lock.unlock()
            return ["ok": true, "window_id": onVD.id, "reused": true]
        }

        // 3. Create one dedicated standby Chrome window cleanly on the virtual display (restore prior frontmost app/window immediately)
        let prevFrontApp = NSWorkspace.shared.frontmostApplication
        let prevIsChrome = (prevFrontApp?.bundleIdentifier == "com.google.Chrome")
        let x1 = Int(round(vdBounds.minX + 24))
        let y1 = Int(round(vdBounds.minY + 32))
        let x2 = Int(round(vdBounds.maxX - 24))
        let y2 = Int(round(vdBounds.maxY - 24))

        let script = """
        on run argv
            set x1 to (item 1 of argv) as integer
            set y1 to (item 2 of argv) as integer
            set x2 to (item 3 of argv) as integer
            set y2 to (item 4 of argv) as integer
            set restoreChrome to (item 5 of argv) is "1"
            tell application "Google Chrome"
                set origFrontID to ""
                if restoreChrome and (count of windows) > 0 then
                    set origFrontID to ((id of front window) as string)
                end if
                set w to make new window
                set URL of active tab of w to "about:blank"
                set bounds of w to {x1, y1, x2, y2}
                set newID to ((id of w) as string)
                if restoreChrome and origFrontID is not "" and origFrontID is not newID then
                    repeat with ow in windows
                        if ((id of ow) as string) is origFrontID then
                            set index of ow to 1
                            exit repeat
                        end if
                    end repeat
                end if
                return newID
            end tell
        end run
        """
        if let out = runAppleScript(script, args: [String(x1), String(y1), String(x2), String(y2), prevIsChrome ? "1" : "0"]), let wid = Int(out) {
            _ = positionChromeAppleScriptWindow(windowID: wid, vdBounds: vdBounds)
            if let prev = prevFrontApp, !prevIsChrome {
                let bid = prev.bundleIdentifier
                DispatchQueue.main.async {
                    if !prev.activate(options: .activateIgnoringOtherApps), let bid = bid {
                        _ = self.runAppleScript("tell application id \"\(bid)\" to activate")
                    }
                }
            }
            lock.lock()
            state.standbyChromeWindowID = wid
            saveLocked()
            lock.unlock()
            return ["ok": true, "window_id": wid, "created": true]
        }
        return ["ok": false, "reason": "Failed to create standby Chrome window (check Automation permission)"]
    }

    /// Opens a URL in a background tab inside an on-demand Chrome window on the virtual display,
    /// returning the real Chrome window_id and tab_id (compatible with Kimi WebBridge attach_tab).
    /// Creates a Chrome window directly with `url` (no persistent empty about:blank tab) if none exists on the virtual display.
    func openURLInStandbyChrome(url: String, vdBounds: CGRect) -> [String: Any] {
        guard FileManager.default.fileExists(atPath: "/Applications/Google Chrome.app") else {
            return ["ok": false, "error": "Google Chrome not installed"]
        }
        let asWindows = listChromeAppleScriptWindows()
        var existingWID: Int? = nil
        if let sid = standbyChromeWindowID, let match = asWindows.first(where: { $0.id == sid }) {
            if !isOnVirtualDisplay(match.bounds, vdBounds: vdBounds) || match.bounds.width > vdBounds.width + 20 || match.bounds.height > vdBounds.height + 20 {
                _ = positionChromeAppleScriptWindow(windowID: sid, vdBounds: vdBounds)
            }
            existingWID = sid
        } else if let onVD = asWindows.first(where: { isOnVirtualDisplay($0.bounds, vdBounds: vdBounds) }) {
            if onVD.bounds.width > vdBounds.width + 20 || onVD.bounds.height > vdBounds.height + 20 {
                _ = positionChromeAppleScriptWindow(windowID: onVD.id, vdBounds: vdBounds)
            }
            lock.lock()
            state.standbyChromeWindowID = onVD.id
            saveLocked()
            lock.unlock()
            existingWID = onVD.id
        }

        if let wid = existingWID {
            let prevFrontApp = NSWorkspace.shared.frontmostApplication
            let prevIsChrome = (prevFrontApp?.bundleIdentifier == "com.google.Chrome")
            let script = """
            on run argv
                set targetWID to item 1 of argv
                set targetURL to item 2 of argv
                set restoreChrome to (item 3 of argv) is "1"
                tell application "Google Chrome"
                    set origFrontID to ""
                    if restoreChrome and (count of windows) > 0 then
                        set origFrontID to ((id of front window) as string)
                    end if
                    repeat with w in windows
                        if ((id of w) as string) is targetWID then
                            if (count of tabs of w) is 1 then
                                set u1 to URL of tab 1 of w
                                if u1 is "about:blank" or u1 is "chrome://newtab/" or u1 is "" then
                                    set URL of tab 1 of w to targetURL
                                    return targetWID & "|" & ((id of tab 1 of w) as string) & "|0"
                                end if
                            end if
                            set t to make new tab at end of tabs of w with properties {URL:targetURL}
                            if restoreChrome and origFrontID is not "" and origFrontID is not targetWID then
                                repeat with ow in windows
                                    if ((id of ow) as string) is origFrontID then
                                        set index of ow to 1
                                        exit repeat
                                    end if
                                end repeat
                            end if
                            return targetWID & "|" & ((id of t) as string) & "|1"
                        end if
                    end repeat
                end tell
                return ""
            end run
            """
            if let out = runAppleScript(script, args: [String(wid), url, prevIsChrome ? "1" : "0"]), !out.isEmpty {
                let parts = out.split(separator: "|").map(String.init)
                if parts.count >= 2, let rWid = Int(parts[0]), let rTid = Int(parts[1]) {
                    let createdNewTab = (parts.count >= 3 && parts[2] == "1")
                    if createdNewTab, let prev = prevFrontApp, !prevIsChrome {
                        let bid = prev.bundleIdentifier
                        DispatchQueue.main.async {
                            if !prev.activate(options: .activateIgnoringOtherApps), let bid = bid {
                                _ = self.runAppleScript("tell application id \"\(bid)\" to activate")
                            }
                        }
                    }
                    return [
                        "ok": true,
                        "window_id": rWid,
                        "tab_id": rTid,
                        "url": url,
                        "reused_window": true,
                    ]
                }
            }
        }

        // Create a dedicated virtual-display Chrome window on demand directly with targetURL.
        // Snapshot & immediately restore prior frontmost app/window so the user's keyboard focus never stays on the virtual-display window.
        let prevFrontApp = NSWorkspace.shared.frontmostApplication
        let prevIsChrome = (prevFrontApp?.bundleIdentifier == "com.google.Chrome")
        let x1 = Int(round(vdBounds.minX + 24))
        let y1 = Int(round(vdBounds.minY + 32))
        let x2 = Int(round(vdBounds.maxX - 24))
        let y2 = Int(round(vdBounds.maxY - 24))
        let createScript = """
        on run argv
            set x1 to (item 1 of argv) as integer
            set y1 to (item 2 of argv) as integer
            set x2 to (item 3 of argv) as integer
            set y2 to (item 4 of argv) as integer
            set targetURL to item 5 of argv
            set restoreChrome to (item 6 of argv) is "1"
            tell application "Google Chrome"
                set origFrontID to ""
                if restoreChrome and (count of windows) > 0 then
                    set origFrontID to ((id of front window) as string)
                end if
                set w to make new window
                set URL of active tab of w to targetURL
                set bounds of w to {x1, y1, x2, y2}
                set newID to ((id of w) as string)
                set newTID to ((id of active tab of w) as string)
                if restoreChrome and origFrontID is not "" and origFrontID is not newID then
                    repeat with ow in windows
                        if ((id of ow) as string) is origFrontID then
                            set index of ow to 1
                            exit repeat
                        end if
                    end repeat
                end if
                return newID & "|" & newTID
            end tell
        end run
        """
        if let out = runAppleScript(createScript, args: [String(x1), String(y1), String(x2), String(y2), url, prevIsChrome ? "1" : "0"]), !out.isEmpty {
            let parts = out.split(separator: "|").map(String.init)
            if parts.count == 2, let rWid = Int(parts[0]), let rTid = Int(parts[1]) {
                _ = positionChromeAppleScriptWindow(windowID: rWid, vdBounds: vdBounds)
                if let prev = prevFrontApp, !prevIsChrome {
                    let bid = prev.bundleIdentifier
                    DispatchQueue.main.async {
                        if !prev.activate(options: .activateIgnoringOtherApps), let bid = bid {
                            _ = self.runAppleScript("tell application id \"\(bid)\" to activate")
                        }
                    }
                }
                lock.lock()
                state.standbyChromeWindowID = rWid
                saveLocked()
                lock.unlock()
                return [
                    "ok": true,
                    "window_id": rWid,
                    "tab_id": rTid,
                    "url": url,
                    "reused_window": false,
                ]
            }
        }
        return ["ok": false, "error": "Failed to open tab in on-demand virtual display Chrome window"]
    }

    /// Closes a specific tab inside the virtual-display Chrome window; closes the window completely
    /// when it was the last tab (strictly zero persistent empty `about:blank` window).
    func closeTabInStandbyChrome(tabID: Int) -> [String: Any] {
        guard let wid = standbyChromeWindowID else {
            return ["ok": false, "error": "No standby Chrome window tracked"]
        }
        let script = """
        on run argv
            set targetWID to item 1 of argv
            set targetTID to item 2 of argv
            tell application "System Events"
                if not (exists process "Google Chrome") then return "missing"
            end tell
            tell application "Google Chrome"
                repeat with w in windows
                    if ((id of w) as string) is targetWID then
                        set tCount to count of tabs of w
                        repeat with t in tabs of w
                            if ((id of t) as string) is targetTID then
                                if tCount > 1 then
                                    close t
                                    return "closed"
                                else
                                    close w
                                    return "window_closed"
                                end if
                            end if
                        end repeat
                        return "not_found"
                    end if
                end repeat
            end tell
            return "missing"
        end run
        """
        let res = runAppleScript(script, args: [String(wid), String(tabID)]) ?? "error"
        if res == "window_closed" || res == "missing" {
            lock.lock()
            if state.standbyChromeWindowID == wid {
                state.standbyChromeWindowID = nil
                saveLocked()
            }
            lock.unlock()
        }
        return [
            "ok": res == "closed" || res == "window_closed" || res == "not_found",
            "status": res,
            "window_id": wid,
            "tab_id": tabID,
        ]
    }
}

// MARK: - Data Models

enum LeaseMode: String, Codable {
    case foreground   // Main screen mouse/focus/scroll/capture
    case vdisplay     // Running on Agent Wing virtual display
    case background   // Background browser / CDP / AX read-only

    var displayLabel: String {
        switch self {
        case .foreground: return L("Main", "主屏")
        case .vdisplay: return L("Wing", "副屏")
        case .background: return L("Background", "后台")
        }
    }
}

struct TaskLease: Codable {
    let id: String
    var title: String
    var detail: String
    var source: String
    var targetApp: String
    var origin: String
    var mode: LeaseMode
    var startedAt: Double
    var updatedAt: Double
    var estSec: Double
    var ttlSec: Double
    var step: Int?
    var totalSteps: Int?
    var endedAt: Double?
    var recordedInHistory: Bool?

    var elapsedSec: Double {
        let ref = endedAt ?? Date().timeIntervalSince1970
        return max(0, ref - startedAt)
    }

    var remainingSec: Double { estSec - elapsedSec }

    var isExpired: Bool { Date().timeIntervalSince1970 - updatedAt > ttlSec }

    var priority: Int {
        switch mode {
        case .foreground: return 3
        case .vdisplay: return 2
        case .background: return 1
        }
    }

    var progressFraction: Double {
        if let s = step, let t = totalSteps, t > 0 {
            return min(1.0, max(0.0, Double(s) / Double(t)))
        }
        if estSec > 0 {
            return min(0.96, max(0.0, elapsedSec / estSec))
        }
        return 0.0
    }
}

struct HistoryEntry: Codable {
    let id: String
    let startedAt: Double
    let endedAt: Double
    let elapsedSec: Double
    let estSec: Double
    let mode: String
    let source: String
    let targetApp: String?
    let origin: String?
    let title: String
    let detail: String
    let step: Int?
    let totalSteps: Int?
    let status: String   // "done" | "expired"

    var resolvedApp: String {
        if let a = targetApp, !a.isEmpty { return a }
        return L("Unknown App", "未知应用")
    }

    var resolvedOrigin: String {
        if let o = origin, !o.isEmpty { return o }
        return source.isEmpty ? L("Unknown Origin", "未知来源") : source
    }
}

// MARK: - Persistent History Store

final class HistoryStore {
    private let fileURL: URL
    private let maxEntries = 500
    private var entries: [HistoryEntry] = []
    private let lock = NSLock()

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("AgentWing", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("history.jsonl")
        loadFromDisk()
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL),
              let content = String(data: data, encoding: .utf8) else { return }
        let dec = JSONDecoder()
        var loaded: [HistoryEntry] = []
        for line in content.components(separatedBy: .newlines) where !line.isEmpty {
            if let d = line.data(using: .utf8), let entry = try? dec.decode(HistoryEntry.self, from: d) {
                loaded.append(entry)
            }
        }
        if loaded.count > maxEntries {
            loaded = Array(loaded.suffix(maxEntries))
        }
        lock.lock()
        entries = loaded
        lock.unlock()
    }

    private static func normalizeTitleForEstimate(_ raw: String) -> String {
        var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: "（") { s = String(s[..<r.lowerBound]) }
        if let r = s.range(of: "(") { s = String(s[..<r.lowerBound]) }
        s = s.replacingOccurrences(of: #"[0-9]+"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func estimateForegroundDuration(targetApp: String, title: String, callerEst: Double) -> Double {
        let normApp = targetApp.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let normTitle = Self.normalizeTitleForEstimate(title)

        lock.lock()
        let snapshot = entries
        lock.unlock()

        let fg = snapshot.filter {
            $0.mode == LeaseMode.foreground.rawValue
                && $0.status == "completed"
                && $0.elapsedSec >= 0.3
                && $0.elapsedSec <= 120.0
        }

        let exact = fg.filter {
            let ea = ($0.targetApp ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let et = Self.normalizeTitleForEstimate($0.title)
            return ea == normApp && !normTitle.isEmpty && et == normTitle
        }
        let appOnly = fg.filter {
            let ea = ($0.targetApp ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            return !normApp.isEmpty && ea == normApp
        }

        let pool: [HistoryEntry]
        if exact.count >= 3 {
            pool = Array(exact.suffix(25))
        } else if appOnly.count >= 3 {
            pool = Array(appOnly.suffix(25))
        } else {
            pool = []
        }

        if pool.count >= 3 {
            let vals = pool.map { $0.elapsedSec }.sorted()
            let idx = min(vals.count - 1, max(0, Int(ceil(Double(vals.count) * 0.80)) - 1))
            let p80 = vals[idx]
            let buffered = ceil(p80 * 1.15)
            return min(90.0, max(2.0, buffered))
        }

        if callerEst > 0 {
            return min(90.0, max(3.0, ceil(callerEst * 1.25)))
        }
        return 6.0
    }

    func append(from lease: TaskLease, status: String) {
        let now = Date().timeIntervalSince1970
        let endTs = lease.endedAt ?? now
        let entry = HistoryEntry(
            id: lease.id,
            startedAt: lease.startedAt,
            endedAt: endTs,
            elapsedSec: max(0.1, endTs - lease.startedAt),
            estSec: lease.estSec,
            mode: lease.mode.rawValue,
            source: lease.source,
            targetApp: lease.targetApp,
            origin: lease.origin,
            title: lease.title,
            detail: lease.detail,
            step: lease.step,
            totalSteps: lease.totalSteps,
            status: status
        )
        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries = Array(entries.suffix(maxEntries))
            rewriteLocked()
        } else {
            appendLineLocked(entry)
        }
        lock.unlock()
    }

    private func appendLineLocked(_ entry: HistoryEntry) {
        let enc = JSONEncoder()
        guard let data = try? enc.encode(entry), var str = String(data: data, encoding: .utf8) else { return }
        str.append("\n")
        if let lineData = str.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: fileURL.path),
               let fh = try? FileHandle(forWritingTo: fileURL) {
                fh.seekToEndOfFile()
                fh.write(lineData)
                try? fh.close()
            } else {
                try? lineData.write(to: fileURL)
            }
        }
    }

    private func rewriteLocked() {
        let enc = JSONEncoder()
        var out = ""
        for e in entries {
            if let d = try? enc.encode(e), let s = String(data: d, encoding: .utf8) {
                out.append(s)
                out.append("\n")
            }
        }
        try? out.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    func list(limit: Int = 200) -> [HistoryEntry] {
        lock.lock()
        let copy = Array(entries.suffix(limit).reversed())
        lock.unlock()
        return copy
    }

    func count() -> Int {
        lock.lock()
        let c = entries.count
        lock.unlock()
        return c
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        try? "".write(to: fileURL, atomically: true, encoding: .utf8)
        lock.unlock()
    }

    var path: String { fileURL.path }
}

// MARK: - Native Activity History Window Controller (with Origin Inspector)

final class HistoryWindowController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private var window: NSWindow?
    private var tableView: NSTableView?
    private var summaryLabel: NSTextField?
    private var detailTextView: NSTextView?
    private let store: HistoryStore
    private var rows: [HistoryEntry] = []

    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        return df
    }()

    private let fullDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    init(store: HistoryStore) {
        self.store = store
    }

    func showWindow() {
        if window == nil {
            buildWindow()
        }
        reloadData()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    func reloadIfVisible() {
        guard let w = window, w.isVisible else { return }
        reloadData()
    }

    func rebuildForLanguageChange() {
        let wasVisible = window?.isVisible ?? false
        window?.orderOut(nil)
        window = nil
        tableView = nil
        summaryLabel = nil
        detailTextView = nil
        if wasVisible {
            showWindow()
        }
    }

    private func reloadData() {
        let prevSelected = tableView?.selectedRow ?? -1
        rows = store.list(limit: 300)
        tableView?.reloadData()
        summaryLabel?.stringValue = L(
            "\(rows.count) items",
            "共 \(rows.count) 条"
        )
        if !rows.isEmpty {
            let idx = (prevSelected >= 0 && prevSelected < rows.count) ? prevSelected : 0
            tableView?.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            updateDetailInspector(for: rows[idx])
        } else {
            detailTextView?.string = L("No activity yet.", "暂无操作记录。")
        }
    }

    private func updateDetailInspector(for entry: HistoryEntry) {
        let modeEnum = LeaseMode(rawValue: entry.mode) ?? .foreground
        let startStr = fullDateFormatter.string(from: Date(timeIntervalSince1970: entry.startedAt))
        let endStr = fullDateFormatter.string(from: Date(timeIntervalSince1970: entry.endedAt))
        let stepInfo = (entry.step != nil && entry.totalSteps != nil)
            ? L(" (\(entry.step!)/\(entry.totalSteps!))", "（\(entry.step!)/\(entry.totalSteps!)）")
            : ""
        let estInfo = entry.estSec > 0
            ? L(" / ~\(Int(round(entry.estSec)))s", " / 预计 \(Int(round(entry.estSec)))s")
            : ""
        let statusInfo = entry.status == "expired"
            ? L(" [expired]", " [超时]")
            : ""
        let text = L(
            """
            App:     \(entry.resolvedApp)   |   Mode: \(modeEnum.displayLabel)\(statusInfo)
            Source:  \(entry.resolvedOrigin)
            Task:    \(entry.title)\(stepInfo)\(entry.detail.isEmpty ? "" : " · " + entry.detail)
            Time:    \(startStr) → \(endStr) (\(String(format: "%.1f", entry.elapsedSec))s\(estInfo))
            """,
            """
            应用：\(entry.resolvedApp)   |   位置：\(modeEnum.displayLabel)\(statusInfo)
            来源：\(entry.resolvedOrigin)
            任务：\(entry.title)\(stepInfo)\(entry.detail.isEmpty ? "" : " · " + entry.detail)
            时间：\(startStr) → \(endStr)（用时 \(String(format: "%.1f", entry.elapsedSec))s\(estInfo)）
            """
        )
        detailTextView?.string = text
    }

    private func buildWindow() {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 540),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        w.title = L("Agent Wing — Activity Log", "代理之翼 · 操作记录")
        w.center()
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 700, height: 400)

        let root = NSView(frame: w.contentView!.bounds)
        root.autoresizingMask = [.width, .height]

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .bezelBorder

        let tv = NSTableView()
        tv.usesAlternatingRowBackgroundColors = true
        tv.rowHeight = 26
        tv.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tv.dataSource = self
        tv.delegate = self

        let cols: [(String, String, CGFloat, CGFloat)] = [
            ("time", L("Time", "时间"), 112, 96),
            ("app", L("App", "应用"), 122, 88),
            ("mode", L("Mode", "位置"), 84, 72),
            ("duration", L("Duration", "耗时"), 102, 84),
            ("task", L("Task", "任务"), 238, 150),
            ("origin", L("Source", "来源"), 190, 130),
        ]
        for (id, title, width, minW) in cols {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = minW
            tv.addTableColumn(col)
        }
        scroll.documentView = tv

        let detailTitle = NSTextField(labelWithString: L("Details", "详情"))
        detailTitle.translatesAutoresizingMaskIntoConstraints = false
        detailTitle.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        detailTitle.textColor = .secondaryLabelColor

        let detailScroll = NSScrollView()
        detailScroll.translatesAutoresizingMaskIntoConstraints = false
        detailScroll.hasVerticalScroller = true
        detailScroll.borderType = .bezelBorder

        let detailTV = NSTextView()
        detailTV.isEditable = false
        detailTV.isSelectable = true
        detailTV.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        detailTV.textContainerInset = NSSize(width: 8, height: 8)
        detailTV.autoresizingMask = [.width]
        detailScroll.documentView = detailTV

        let bottomBar = NSView()
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        let summary = NSTextField(labelWithString: L("0 records", "共记录 0 条"))
        summary.translatesAutoresizingMaskIntoConstraints = false
        summary.font = NSFont.systemFont(ofSize: 12)
        summary.textColor = .secondaryLabelColor

        let refreshBtn = NSButton(title: L("Refresh", "刷新"), target: self, action: #selector(onRefresh))
        refreshBtn.translatesAutoresizingMaskIntoConstraints = false
        refreshBtn.bezelStyle = .rounded

        let clearBtn = NSButton(title: L("Clear History", "清空历史"), target: self, action: #selector(onClear))
        clearBtn.translatesAutoresizingMaskIntoConstraints = false
        clearBtn.bezelStyle = .rounded

        let closeBtn = NSButton(title: L("Close", "关闭"), target: self, action: #selector(onClose))
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.bezelStyle = .rounded
        closeBtn.keyEquivalent = "\u{1b}"

        bottomBar.addSubview(summary)
        bottomBar.addSubview(refreshBtn)
        bottomBar.addSubview(clearBtn)
        bottomBar.addSubview(closeBtn)

        root.addSubview(scroll)
        root.addSubview(detailTitle)
        root.addSubview(detailScroll)
        root.addSubview(bottomBar)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: detailTitle.topAnchor, constant: -10),

            detailTitle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            detailTitle.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            detailTitle.bottomAnchor.constraint(equalTo: detailScroll.topAnchor, constant: -4),

            detailScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            detailScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            detailScroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -10),
            detailScroll.heightAnchor.constraint(equalToConstant: 102),

            bottomBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            bottomBar.heightAnchor.constraint(equalToConstant: 28),

            summary.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            summary.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            closeBtn.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),

            clearBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -8),
            clearBtn.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),

            refreshBtn.trailingAnchor.constraint(equalTo: clearBtn.leadingAnchor, constant: -8),
            refreshBtn.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor),
        ])

        w.contentView = root
        self.window = w
        self.tableView = tv
        self.summaryLabel = summary
        self.detailTextView = detailTV
    }

    @objc private func onRefresh() { reloadData() }
    @objc private func onClear() { store.clear(); reloadData() }
    @objc private func onClose() { window?.orderOut(nil) }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = tableView else { return }
        let r = tv.selectedRow
        if r >= 0 && r < rows.count {
            updateDetailInspector(for: rows[r])
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count, let colId = tableColumn?.identifier.rawValue else { return nil }
        let entry = rows[row]
        let cellId = NSUserInterfaceItemIdentifier("cell-\(colId)")
        let tf: NSTextField
        if let reused = tableView.makeView(withIdentifier: cellId, owner: self) as? NSTextField {
            tf = reused
        } else {
            tf = NSTextField(labelWithString: "")
            tf.identifier = cellId
            tf.lineBreakMode = .byTruncatingTail
            tf.font = (colId == "time" || colId == "duration")
                ? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                : NSFont.systemFont(ofSize: 12.5, weight: (colId == "mode" || colId == "app") ? .semibold : .regular)
        }

        switch colId {
        case "time":
            tf.stringValue = dateFormatter.string(from: Date(timeIntervalSince1970: entry.startedAt))
            tf.textColor = .secondaryLabelColor
        case "app":
            tf.stringValue = entry.resolvedApp
            tf.toolTip = entry.resolvedApp
            tf.textColor = .labelColor
        case "mode":
            let modeEnum = LeaseMode(rawValue: entry.mode) ?? .foreground
            tf.stringValue = modeEnum.displayLabel
            switch modeEnum {
            case .foreground: tf.textColor = NSColor(srgbRed: 0.95, green: 0.18, blue: 0.36, alpha: 1.0)
            case .vdisplay: tf.textColor = .systemBlue
            case .background: tf.textColor = .systemTeal
            }
        case "duration":
            let estPart = entry.estSec > 0 ? " / \(Int(round(entry.estSec)))s" : ""
            tf.stringValue = String(format: "%.1fs%@", entry.elapsedSec, estPart)
            tf.textColor = .labelColor
        case "task":
            var text = entry.title
            if let s = entry.step, let t = entry.totalSteps, t > 0 {
                text += " [\(s)/\(t)]"
            }
            if !entry.detail.isEmpty {
                text += " · \(entry.detail)"
            }
            tf.stringValue = text
            tf.toolTip = text
            tf.textColor = .labelColor
        case "origin":
            tf.stringValue = entry.resolvedOrigin
            tf.toolTip = entry.resolvedOrigin
            tf.textColor = .secondaryLabelColor
        default:
            tf.stringValue = ""
        }
        return tf
    }
}

// MARK: - Click-Through Liquid Frosted-Glass Floating HUD Panel

class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

class HUDWindowController: NSObject {
    private let panel: HUDPanel
    private let rootView: NSView
    private var glassBackingView: NSView!
    private var fallbackVisualEffectView: NSVisualEffectView?
    private let scrimView: NSView
    private let accentBar: NSView
    private let modePill: NSView
    private let modePillLabel: NSTextField
    private let badgeLabel: NSTextField
    private let timerLabel: NSTextField
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let durationLabel: NSTextField
    private let extraLabel: NSTextField
    private let progressTrack: NSView
    private let progressFill: NSView
    private var progressFillWidthConstraint: NSLayoutConstraint!

    private var isShown = false
    private var isPreviewingOpacity = false
    private var previewHideWorkItem: DispatchWorkItem?
    private var currentOpacity: Double = 0.72
    private let panelWidth: CGFloat = 412
    private let panelHeight: CGFloat = 136

    private func makeLegibleShadow() -> NSShadow {
        let s = NSShadow()
        s.shadowColor = NSColor.black.withAlphaComponent(0.55)
        s.shadowOffset = NSSize(width: 0, height: -0.5)
        s.shadowBlurRadius = 2.0
        return s
    }

    init(initialOpacity: Double = 0.72) {
        self.currentOpacity = min(1.0, max(0.15, initialOpacity))
        let rect = NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight)
        panel = HUDPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.sharingType = .readOnly
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0

        rootView = NSView(frame: rect)
        rootView.wantsLayer = true
        rootView.layer?.cornerRadius = 16
        rootView.layer?.masksToBounds = true
        rootView.layer?.borderWidth = 1.0
        rootView.layer?.borderColor = NSColor.white.withAlphaComponent(0.26).cgColor

        scrimView = NSView(frame: rect)
        scrimView.autoresizingMask = [.width, .height]
        scrimView.wantsLayer = true
        scrimView.layer?.cornerRadius = 16
        scrimView.layer?.masksToBounds = true

        let fgBarAccent = NSColor(srgbRed: 1.0, green: 0.28, blue: 0.46, alpha: 1.0)
        let fgPillAccent = NSColor(srgbRed: 0.86, green: 0.16, blue: 0.32, alpha: 1.0)
        accentBar = NSView()
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.wantsLayer = true
        accentBar.layer?.backgroundColor = fgBarAccent.cgColor

        modePill = NSView()
        modePill.translatesAutoresizingMaskIntoConstraints = false
        modePill.wantsLayer = true
        modePill.layer?.cornerRadius = 5.5
        modePill.layer?.backgroundColor = fgPillAccent.cgColor

        modePillLabel = NSTextField(labelWithString: "")
        modePillLabel.translatesAutoresizingMaskIntoConstraints = false
        modePillLabel.font = NSFont.systemFont(ofSize: 11, weight: .bold)
        modePillLabel.textColor = NSColor.white
        modePillLabel.setContentHuggingPriority(.required, for: .horizontal)
        modePillLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        badgeLabel = NSTextField(labelWithString: "")
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .bold)
        badgeLabel.textColor = NSColor.white
        badgeLabel.lineBreakMode = .byTruncatingTail
        badgeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        timerLabel = NSTextField(labelWithString: "")
        timerLabel.translatesAutoresizingMaskIntoConstraints = false
        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .bold)
        timerLabel.textColor = NSColor.white
        timerLabel.alignment = .right
        timerLabel.setContentHuggingPriority(.required, for: .horizontal)
        timerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel = NSTextField(labelWithString: "")
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = NSColor.white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        detailLabel = NSTextField(labelWithString: "")
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1

        durationLabel = NSTextField(labelWithString: "")
        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        durationLabel.textColor = NSColor.white.withAlphaComponent(0.86)
        durationLabel.lineBreakMode = .byTruncatingTail
        durationLabel.maximumNumberOfLines = 1

        extraLabel = NSTextField(labelWithString: "")
        extraLabel.translatesAutoresizingMaskIntoConstraints = false
        extraLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        extraLabel.textColor = NSColor.white.withAlphaComponent(0.88)
        extraLabel.alignment = .right

        progressTrack = NSView()
        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.wantsLayer = true
        progressTrack.layer?.cornerRadius = 3
        progressTrack.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.24).cgColor

        progressFill = NSView()
        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressFill.wantsLayer = true
        progressFill.layer?.cornerRadius = 3
        progressFill.layer?.backgroundColor = fgBarAccent.cgColor

        super.init()

        if #available(macOS 26.0, *) {
            let gv = NSGlassEffectView(frame: rect)
            gv.autoresizingMask = [.width, .height]
            gv.cornerRadius = 16
            gv.style = .regular
            gv.appearance = NSAppearance(named: .darkAqua)
            glassBackingView = gv
        } else {
            let vev = NSVisualEffectView(frame: rect)
            vev.autoresizingMask = [.width, .height]
            vev.material = .hudWindow
            vev.blendingMode = .behindWindow
            vev.state = .active
            vev.appearance = NSAppearance(named: .darkAqua)
            vev.wantsLayer = true
            vev.layer?.cornerRadius = 16
            vev.layer?.masksToBounds = true
            fallbackVisualEffectView = vev
            glassBackingView = vev
        }

        rootView.addSubview(glassBackingView)
        rootView.addSubview(scrimView)

        let textShadow = makeLegibleShadow()
        for lbl in [badgeLabel, timerLabel, titleLabel, detailLabel, durationLabel, extraLabel] {
            lbl.wantsLayer = true
            lbl.shadow = textShadow
        }

        rootView.addSubview(accentBar)
        rootView.addSubview(modePill)
        modePill.addSubview(modePillLabel)
        rootView.addSubview(badgeLabel)
        rootView.addSubview(timerLabel)
        rootView.addSubview(titleLabel)
        rootView.addSubview(detailLabel)
        rootView.addSubview(durationLabel)
        rootView.addSubview(extraLabel)
        rootView.addSubview(progressTrack)
        progressTrack.addSubview(progressFill)

        progressFillWidthConstraint = progressFill.widthAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: rootView.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 4.5),

            modePill.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 12),
            modePill.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 12),
            modePillLabel.leadingAnchor.constraint(equalTo: modePill.leadingAnchor, constant: 7),
            modePillLabel.trailingAnchor.constraint(equalTo: modePill.trailingAnchor, constant: -7),
            modePillLabel.topAnchor.constraint(equalTo: modePill.topAnchor, constant: 2.5),
            modePillLabel.bottomAnchor.constraint(equalTo: modePill.bottomAnchor, constant: -2.5),

            badgeLabel.leadingAnchor.constraint(equalTo: modePill.trailingAnchor, constant: 8),
            badgeLabel.centerYAnchor.constraint(equalTo: modePill.centerYAnchor),

            timerLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            timerLabel.centerYAnchor.constraint(equalTo: modePill.centerYAnchor),
            timerLabel.leadingAnchor.constraint(greaterThanOrEqualTo: badgeLabel.trailingAnchor, constant: 8),

            titleLabel.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            titleLabel.topAnchor.constraint(equalTo: modePill.bottomAnchor, constant: 7),

            detailLabel.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 12),
            detailLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4.5),

            durationLabel.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 12),
            durationLabel.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 4),

            extraLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            extraLabel.centerYAnchor.constraint(equalTo: durationLabel.centerYAnchor),
            extraLabel.leadingAnchor.constraint(greaterThanOrEqualTo: durationLabel.trailingAnchor, constant: 8),

            progressTrack.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 12),
            progressTrack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            progressTrack.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -12),
            progressTrack.heightAnchor.constraint(equalToConstant: 6),

            progressFill.leadingAnchor.constraint(equalTo: progressTrack.leadingAnchor),
            progressFill.topAnchor.constraint(equalTo: progressTrack.topAnchor),
            progressFill.bottomAnchor.constraint(equalTo: progressTrack.bottomAnchor),
            progressFillWidthConstraint,
        ])

        panel.contentView = rootView
        applyGlassAppearance()
        positionUnderAnchor(nil)
    }

    var currentFrame: NSRect { panel.frame }
    var currentWindowID: CGWindowID { CGWindowID(panel.windowNumber) }

    // Keep text and pill badges 100% opaque; opacity slider controls the glass/scrim backdrop only.
    private var targetPanelAlpha: CGFloat { 1.0 }

    private func applyGlassAppearance() {
        let op = min(1.0, max(0.15, currentOpacity))
        let norm = (op - 0.15) / 0.85
        let scrimAlpha = CGFloat(0.48 + norm * 0.46)
        let tintAlpha = CGFloat(0.20 + norm * 0.45)
        if #available(macOS 26.0, *), let gv = glassBackingView as? NSGlassEffectView {
            gv.style = .regular
            gv.tintColor = NSColor(srgbRed: 0.04, green: 0.05, blue: 0.08, alpha: tintAlpha)
        } else if let vev = fallbackVisualEffectView {
            vev.alphaValue = CGFloat(0.60 + norm * 0.40)
        }
        scrimView.layer?.backgroundColor = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.09, alpha: scrimAlpha).cgColor
        rootView.layer?.borderColor = NSColor.white.withAlphaComponent(CGFloat(0.22 + norm * 0.12)).cgColor
        if isShown {
            panel.alphaValue = targetPanelAlpha
        }
    }

    func setOpacity(_ opacity: Double) {
        currentOpacity = min(1.0, max(0.15, opacity))
        applyGlassAppearance()
    }

    func showOpacityPreview(anchorFrame: NSRect?) {
        previewHideWorkItem?.cancel()
        isPreviewingOpacity = true
        positionUnderAnchor(anchorFrame)

        let barAccent = NSColor(srgbRed: 0.26, green: 0.74, blue: 1.0, alpha: 1.0)
        let pillAccent = NSColor(srgbRed: 0.06, green: 0.48, blue: 0.92, alpha: 1.0)
        accentBar.layer?.backgroundColor = barAccent.cgColor
        modePill.layer?.backgroundColor = pillAccent.cgColor
        modePillLabel.stringValue = L("Preview", "预览")
        badgeLabel.textColor = NSColor.white
        progressFill.layer?.backgroundColor = barAccent.cgColor

        let pct = Int(round(currentOpacity * 100))
        badgeLabel.stringValue = L("Opacity Preview", "透明度预览")
        timerLabel.stringValue = "\(pct)%"
        timerLabel.textColor = .white
        titleLabel.stringValue = L("HUD Opacity: \(pct)%", "浮窗透明度：\(pct)%")
        detailLabel.stringValue = L(
            "Clicks pass through to windows underneath.",
            "鼠标可直接点穿背后窗口。"
        )
        durationLabel.stringValue = L("Auto-hides after adjustment", "松手后自动隐藏")
        extraLabel.stringValue = ""
        progressFillWidthConstraint.constant = max(14, (panelWidth - 30.5) * CGFloat(currentOpacity))
        applyGlassAppearance()
        show()

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isPreviewingOpacity else { return }
            self.isPreviewingOpacity = false
            self.hide()
        }
        previewHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
    }

    func setExcludeFromCapture(_ exclude: Bool) {
        panel.sharingType = exclude ? .none : .readOnly
    }

    private func primaryPhysicalScreen() -> NSScreen? {
        let mainID = CGMainDisplayID()
        return NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == mainID
        }) ?? NSScreen.screens.first
    }

    private func positionUnderAnchor(_ anchorFrame: NSRect?) {
        let targetScreen: NSScreen?
        if let anchor = anchorFrame {
            targetScreen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) ?? primaryPhysicalScreen()
        } else {
            targetScreen = primaryPhysicalScreen()
        }
        guard let screen = targetScreen else { return }
        let visible = screen.visibleFrame

        let x: CGFloat
        let y: CGFloat
        // On macOS 26+, hidden/suppressed NSStatusItems can report off-screen coordinates near y=0;
        // only anchor under the menu bar button when it actually sits inside the top menu bar strip.
        if let anchor = anchorFrame, anchor.width > 0, anchor.minY >= visible.maxY - 60 {
            let preferredX = anchor.minX - 6
            let minX = visible.minX + 10
            let maxX = visible.maxX - panelWidth - 10
            x = min(max(preferredX, minX), maxX)
            y = min(visible.maxY - panelHeight - 6, anchor.minY - panelHeight - 6)
        } else {
            x = visible.maxX - panelWidth - 14
            y = visible.maxY - panelHeight - 10
        }
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func update(visibleLeases: [TaskLease], muted: Bool, temporarilyHidden: Bool, anchorFrame: NSRect?) {
        guard !muted, !temporarilyHidden, let primary = visibleLeases.first else {
            if !isPreviewingOpacity || muted || temporarilyHidden {
                hide(instant: temporarilyHidden)
            }
            return
        }
        isPreviewingOpacity = false
        previewHideWorkItem?.cancel()

        positionUnderAnchor(anchorFrame)

        let barAccent: NSColor
        let pillAccent: NSColor
        let modeText = primary.mode.displayLabel
        switch primary.mode {
        case .foreground:
            barAccent = NSColor(srgbRed: 1.0, green: 0.28, blue: 0.46, alpha: 1.0)
            pillAccent = NSColor(srgbRed: 0.86, green: 0.16, blue: 0.32, alpha: 1.0)
        case .vdisplay:
            barAccent = NSColor(srgbRed: 0.26, green: 0.74, blue: 1.0, alpha: 1.0)
            pillAccent = NSColor(srgbRed: 0.06, green: 0.48, blue: 0.92, alpha: 1.0)
        case .background:
            barAccent = NSColor(srgbRed: 0.20, green: 0.86, blue: 0.78, alpha: 1.0)
            pillAccent = NSColor(srgbRed: 0.05, green: 0.56, blue: 0.52, alpha: 1.0)
        }

        accentBar.layer?.backgroundColor = barAccent.cgColor
        modePill.layer?.backgroundColor = pillAccent.cgColor
        modePillLabel.stringValue = modeText
        badgeLabel.textColor = NSColor.white
        progressFill.layer?.backgroundColor = barAccent.cgColor

        let appLabel = primary.targetApp.isEmpty ? L("Desktop", "桌面") : primary.targetApp
        badgeLabel.stringValue = appLabel

        let showEst = primary.mode == .foreground && primary.estSec > 0
        if showEst {
            if primary.remainingSec > 0 {
                timerLabel.stringValue = L(
                    "\(Int(ceil(primary.remainingSec)))s left",
                    "剩 \(Int(ceil(primary.remainingSec)))s"
                )
            } else {
                timerLabel.stringValue = L("Finishing…", "即将完成")
            }
            timerLabel.textColor = NSColor.white
        } else {
            timerLabel.stringValue = "\(Int(primary.elapsedSec))s"
            timerLabel.textColor = NSColor.white
        }

        titleLabel.stringValue = primary.title

        var stepParts: [String] = []
        if let s = primary.step, let t = primary.totalSteps, t > 0 {
            stepParts.append(L("Step \(s)/\(t)", "第 \(s)/\(t) 步"))
        }
        if !primary.detail.isEmpty {
            stepParts.append(primary.detail)
        } else if primary.mode == .vdisplay {
            stepParts.append(L("Running on virtual display", "在副屏运行中"))
        } else if primary.mode == .background {
            stepParts.append(L("Running in background", "在后台运行中"))
        } else {
            stepParts.append(L("Working in \(appLabel)", "正在操作 \(appLabel)"))
        }
        detailLabel.stringValue = stepParts.joined(separator: " · ")

        if showEst && primary.remainingSec > 0 {
            let estInt = Int(round(primary.estSec))
            let elapInt = Int(primary.elapsedSec)
            durationLabel.stringValue = L(
                "~\(estInt)s · \(elapInt)s elapsed",
                "约 \(estInt)s · 已用 \(elapInt)s"
            )
        } else {
            durationLabel.stringValue = L("\(Int(primary.elapsedSec))s elapsed", "已用 \(Int(primary.elapsedSec))s")
        }

        extraLabel.stringValue = visibleLeases.count > 1 ? L("+\(visibleLeases.count - 1) more", "+\(visibleLeases.count - 1) 项") : ""

        let trackWidth = panelWidth - 30.5
        let frac = primary.progressFraction
        progressFillWidthConstraint.constant = max(14, trackWidth * CGFloat(frac))

        show()
    }

    private func show() {
        panel.ignoresMouseEvents = true
        let targetAlpha = targetPanelAlpha
        if !isShown {
            isShown = true
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                panel.animator().alphaValue = targetAlpha
            }
        } else if !panel.isVisible {
            panel.orderFrontRegardless()
            panel.alphaValue = targetAlpha
        } else {
            panel.alphaValue = targetAlpha
        }
    }

    private func hide(instant: Bool = false) {
        if instant {
            isShown = false
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            return
        }
        guard isShown else { return }
        isShown = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.20
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            if self?.isShown == false {
                self?.panel.orderOut(nil)
            }
        })
    }
}

// MARK: - 2x Retina Virtual Display Live Preview Window (ScreenCaptureKit)

final class PreviewCanvasView: NSView {
    var displayBoundsProvider: (() -> CGRect?)?
    var onBeforeInjectInput: ((TimeInterval) -> Void)?
    var interactiveEnabled: Bool = true

    private let videoLayer = CALayer()
    private var videoAspect: CGFloat = 16.0 / 10.0

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.07, green: 0.09, blue: 0.13, alpha: 1.0).cgColor
        videoLayer.contentsGravity = .resizeAspect
        videoLayer.backgroundColor = NSColor.black.cgColor
        videoLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        videoLayer.minificationFilter = .trilinear
        videoLayer.magnificationFilter = .trilinear
        videoLayer.frame = bounds
        videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let sc = window?.backingScaleFactor ?? 2.0
        videoLayer.contentsScale = sc
        layer?.contentsScale = sc
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        if let sc = window?.backingScaleFactor {
            videoLayer.contentsScale = sc
        }
        CATransaction.commit()
    }

    func updateFrame(surface: IOSurfaceRef, width: Int, height: Int) {
        if width > 0 && height > 0 {
            videoAspect = CGFloat(width) / CGFloat(height)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = surface
        CATransaction.commit()
    }

    func clearFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        CATransaction.commit()
    }

    private func fittedVideoRect() -> CGRect {
        let bw = bounds.width
        let bh = bounds.height
        guard bw > 1, bh > 1, videoAspect > 0.1 else { return bounds }
        let viewAspect = bw / bh
        if viewAspect > videoAspect {
            let h = bh
            let w = h * videoAspect
            return CGRect(x: (bw - w) / 2.0, y: 0, width: w, height: h)
        } else {
            let w = bw
            let h = w / videoAspect
            return CGRect(x: 0, y: (bh - h) / 2.0, width: w, height: h)
        }
    }

    private func mapToVirtualDisplay(_ localPoint: NSPoint) -> CGPoint? {
        guard let vd = displayBoundsProvider?() else { return nil }
        let fit = fittedVideoRect()
        guard fit.width > 1, fit.height > 1, fit.contains(localPoint) else { return nil }
        let u = (localPoint.x - fit.minX) / fit.width
        let v = 1.0 - ((localPoint.y - fit.minY) / fit.height)
        return CGPoint(
            x: vd.origin.x + u * vd.size.width,
            y: vd.origin.y + v * vd.size.height
        )
    }

    private func cgModifiers(from flags: NSEvent.ModifierFlags) -> CGEventFlags {
        var out: CGEventFlags = []
        if flags.contains(.shift) { out.insert(.maskShift) }
        if flags.contains(.control) { out.insert(.maskControl) }
        if flags.contains(.option) { out.insert(.maskAlternate) }
        if flags.contains(.command) { out.insert(.maskCommand) }
        return out
    }

    private func liveHostCGPoint(from event: NSEvent) -> CGPoint {
        if let win = self.window {
            let screenPt = win.convertPoint(toScreen: event.locationInWindow)
            let primaryHeight = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == CGMainDisplayID()
            })?.frame.height ?? (NSScreen.main?.frame.height ?? 982.0)
            return CGPoint(x: screenPt.x, y: primaryHeight - screenPt.y)
        }
        return CGEvent(source: nil)?.location ?? CGPoint(x: 500, y: 500)
    }

    private func postSyntheticMouse(_ type: CGEventType, at pt: CGPoint, button: CGMouseButton = .left, clickState: Int64 = 1, mods: CGEventFlags = []) {
        if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: button) {
            ev.flags = mods
            if type == .leftMouseDown || type == .leftMouseUp || type == .rightMouseDown || type == .rightMouseUp {
                ev.setIntegerValueField(.mouseEventClickState, value: clickState)
            }
            ev.setIntegerValueField(.eventSourceUserData, value: PREVIEW_EVENT_MAGIC)
            ev.post(tap: .cghidEventTap)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard interactiveEnabled, let win = self.window else { super.mouseDown(with: event); return }
        let startLoc = convert(event.locationInWindow, from: nil)
        guard let startTarget = mapToVirtualDisplay(startLoc) else { return }
        let clickState = Int64(max(1, event.clickCount))
        let mods = cgModifiers(from: event.modifierFlags)

        // Track inside preview window without stranding physical cursor on virtual display.
        // Normal clicks (<5pt move) execute atomically on release -> zero lost mouseUp, zero cursor float.
        var didDrag = false
        var lastTarget = startTarget

        win.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration, mode: .eventTracking) { ev, stop in
            guard let ev = ev else { stop.pointee = true; return }
            let curLoc = self.convert(ev.locationInWindow, from: nil)
            let curTarget = self.mapToVirtualDisplay(curLoc) ?? lastTarget

            if ev.type == .leftMouseDragged {
                let dist = hypot(curLoc.x - startLoc.x, curLoc.y - startLoc.y)
                if !didDrag && dist >= 5.0 {
                    didDrag = true
                    self.onBeforeInjectInput?(0.65)
                    CGAssociateMouseAndMouseCursorPosition(0)
                    CGWarpMouseCursorPosition(startTarget)
                    self.postSyntheticMouse(.mouseMoved, at: startTarget, mods: mods)
                    self.postSyntheticMouse(.leftMouseDown, at: startTarget, clickState: clickState, mods: mods)
                }
                if didDrag {
                    lastTarget = curTarget
                    self.onBeforeInjectInput?(0.55)
                    CGWarpMouseCursorPosition(curTarget)
                    self.postSyntheticMouse(.leftMouseDragged, at: curTarget, mods: self.cgModifiers(from: ev.modifierFlags))
                }
            } else if ev.type == .leftMouseUp {
                let hostPt = self.liveHostCGPoint(from: ev)
                let upMods = self.cgModifiers(from: ev.modifierFlags)
                self.onBeforeInjectInput?(0.35)
                if didDrag {
                    CGWarpMouseCursorPosition(curTarget)
                    self.postSyntheticMouse(.leftMouseUp, at: curTarget, clickState: clickState, mods: upMods)
                    usleep(8_000)
                    CGWarpMouseCursorPosition(hostPt)
                    CGAssociateMouseAndMouseCursorPosition(1)
                } else {
                    CGAssociateMouseAndMouseCursorPosition(0)
                    CGWarpMouseCursorPosition(startTarget)
                    self.postSyntheticMouse(.mouseMoved, at: startTarget, mods: mods)
                    usleep(6_000)
                    self.postSyntheticMouse(.leftMouseDown, at: startTarget, clickState: clickState, mods: mods)
                    usleep(14_000)
                    self.postSyntheticMouse(.leftMouseUp, at: startTarget, clickState: clickState, mods: upMods)
                    usleep(6_000)
                    CGWarpMouseCursorPosition(hostPt)
                    CGAssociateMouseAndMouseCursorPosition(1)
                }
                stop.pointee = true
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard interactiveEnabled else { super.rightMouseDown(with: event); return }
        let loc = convert(event.locationInWindow, from: nil)
        guard let targetPt = mapToVirtualDisplay(loc) else { return }
        let hostPt = liveHostCGPoint(from: event)
        onBeforeInjectInput?(0.35)
        CGAssociateMouseAndMouseCursorPosition(0)
        CGWarpMouseCursorPosition(targetPt)
        postSyntheticMouse(.mouseMoved, at: targetPt, button: .right)
        usleep(5_000)
        postSyntheticMouse(.rightMouseDown, at: targetPt, button: .right)
        usleep(12_000)
        postSyntheticMouse(.rightMouseUp, at: targetPt, button: .right)
        usleep(5_000)
        CGWarpMouseCursorPosition(hostPt)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    override func scrollWheel(with event: NSEvent) {
        guard interactiveEnabled else { super.scrollWheel(with: event); return }
        let loc = convert(event.locationInWindow, from: nil)
        guard let targetPt = mapToVirtualDisplay(loc) else { return }
        let hostPt = liveHostCGPoint(from: event)
        onBeforeInjectInput?(0.25)
        CGAssociateMouseAndMouseCursorPosition(0)
        CGWarpMouseCursorPosition(targetPt)
        if let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(event.scrollingDeltaY), wheel2: Int32(event.scrollingDeltaX), wheel3: 0) {
            scroll.location = targetPt
            scroll.setIntegerValueField(.eventSourceUserData, value: PREVIEW_EVENT_MAGIC)
            scroll.post(tap: .cghidEventTap)
        }
        usleep(3_000)
        CGWarpMouseCursorPosition(hostPt)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "w") {
            super.keyDown(with: event)
            return
        }
        guard interactiveEnabled else { super.keyDown(with: event); return }
        let mods = cgModifiers(from: event.modifierFlags)
        if let kd = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(event.keyCode), keyDown: true),
           let ku = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(event.keyCode), keyDown: false) {
            kd.flags = mods
            ku.flags = mods
            kd.setIntegerValueField(.eventSourceUserData, value: PREVIEW_EVENT_MAGIC)
            ku.setIntegerValueField(.eventSourceUserData, value: PREVIEW_EVENT_MAGIC)
            kd.post(tap: .cghidEventTap)
            ku.post(tap: .cghidEventTap)
        }
    }
}

final class PreviewWindow: NSPanel {
    var onEscapeClose: (() -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onEscapeClose?() }
}

final class VirtualDisplayPreviewWindowController: NSObject, NSWindowDelegate, SCStreamOutput, SCStreamDelegate {
    private let vdisplayManager: HiDPIVirtualDisplayManager
    private let mouseFence: VirtualDisplayMouseFence
    private let onRestoreAll: () -> Void

    private var window: PreviewWindow?
    private var canvasView: PreviewCanvasView?
    private var statusLabel: NSTextField?
    private var permOverlay: NSView?
    private var permMessageLabel: NSTextField?
    private var pinBtn: NSButton?
    private var readOnlyBtn: NSButton?

    private var stream: SCStream?
    private let captureQueue = DispatchQueue(label: "io.agentwing.app.vdisplay-preview", qos: .userInteractive)
    private var previousApp: NSRunningApplication?
    private var isPinned: Bool = false
    private var isReadOnly: Bool = false

    var isVisible: Bool { window?.isVisible ?? false }

    init(vdisplayManager: HiDPIVirtualDisplayManager, mouseFence: VirtualDisplayMouseFence, onRestoreAll: @escaping () -> Void) {
        self.vdisplayManager = vdisplayManager
        self.mouseFence = mouseFence
        self.onRestoreAll = onRestoreAll
        super.init()
    }

    func toggle() {
        if isVisible { closePreview() } else { openPreview() }
    }

    private func primaryPhysicalScreen() -> NSScreen? {
        let mainID = CGMainDisplayID()
        return NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == mainID
        }) ?? NSScreen.screens.first
    }

    private func centerOnPrimaryScreen(_ win: NSWindow) {
        let mainVis = primaryPhysicalScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1352, height: 840)
        let cur = win.frame
        let w = min(max(cur.width, 640.0), mainVis.width * 0.85)
        let h = min(max(cur.height, 420.0), mainVis.height * 0.85)
        win.setFrame(NSRect(x: mainVis.midX - w / 2.0, y: mainVis.midY - h / 2.0, width: w, height: h), display: true)
    }

    func openPreview() {
        if let cur = NSWorkspace.shared.frontmostApplication,
           cur.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = cur
        }
        if vdisplayManager.activeDisplayID == nil {
            _ = vdisplayManager.create()
        }
        ensureWindow()
        guard let win = window else { return }
        if win.isMiniaturized {
            win.deminiaturize(nil)
        }
        if let mainVis = primaryPhysicalScreen()?.visibleFrame, !mainVis.intersects(win.frame) {
            centerOnPrimaryScreen(win)
        }
        let alreadyLive = win.isVisible && stream != nil
        win.orderFrontRegardless()
        syncInteractionMode(promptIfUntrusted: false)
        if !alreadyLive {
            startStream()
        }
    }

    func closePreview() {
        stopStream()
        window?.orderOut(nil)
        if let prev = previousApp, !prev.isTerminated {
            prev.activate(options: [])
        }
        previousApp = nil
    }

    func rebuildForLanguageChange() {
        let wasVisible = isVisible
        if wasVisible {
            stopStream()
        }
        window?.orderOut(nil)
        window = nil
        canvasView = nil
        statusLabel = nil
        permOverlay = nil
        permMessageLabel = nil
        pinBtn = nil
        readOnlyBtn = nil
        if wasVisible {
            openPreview()
        }
    }

    private func ensureWindow() {
        if window != nil { return }
        let mainVis = primaryPhysicalScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1352, height: 840)
        let w = min(960.0, mainVis.width * 0.70)
        let h = min(640.0, mainVis.height * 0.74)
        let frame = NSRect(x: mainVis.midX - w / 2.0, y: mainVis.midY - h / 2.0, width: w, height: h)
        let win = PreviewWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.becomesKeyOnlyIfNeeded = true
        win.hidesOnDeactivate = false
        win.isFloatingPanel = false
        win.title = L("Agent Wing — Virtual Display", "代理之翼 · 副屏画面")
        win.minSize = NSSize(width: 500, height: 340)
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace]
        win.delegate = self
        win.onEscapeClose = { [weak self] in self?.closePreview() }

        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.autoresizingMask = [.width, .height]

        let toolbar = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        let lbl = NSTextField(labelWithString: L("Connecting…", "正在连接副屏…"))
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        lbl.textColor = .secondaryLabelColor
        lbl.lineBreakMode = .byTruncatingTail
        statusLabel = lbl

        let pin = NSButton(title: L("Pin", "置顶"), target: self, action: #selector(togglePin))
        pin.translatesAutoresizingMaskIntoConstraints = false
        pin.setButtonType(.pushOnPushOff)
        pin.bezelStyle = .rounded
        pin.controlSize = .small
        pinBtn = pin

        let roBtn = NSButton(title: L("Read-only", "只读"), target: self, action: #selector(toggleReadOnly))
        roBtn.translatesAutoresizingMaskIntoConstraints = false
        roBtn.setButtonType(.pushOnPushOff)
        roBtn.bezelStyle = .rounded
        roBtn.controlSize = .small
        roBtn.state = isReadOnly ? .on : .off
        roBtn.toolTip = L(
            "Lock preview as view-only. Off by default so you can directly click, scroll, and type on the virtual display.",
            "按下后锁定为只读监看；默认关闭，打开即可直接用鼠标和键盘操控副屏。"
        )
        readOnlyBtn = roBtn

        let pullAll = NSButton(title: L("Pull All", "全部拉回"), target: self, action: #selector(restoreAllClicked))
        pullAll.translatesAutoresizingMaskIntoConstraints = false
        pullAll.bezelStyle = .rounded
        pullAll.controlSize = .small

        let closeB = NSButton(title: L("Close (Esc)", "关闭 (Esc)"), target: self, action: #selector(closeClicked))
        closeB.translatesAutoresizingMaskIntoConstraints = false
        closeB.bezelStyle = .rounded
        closeB.controlSize = .small

        toolbar.addSubview(lbl)
        toolbar.addSubview(pin)
        toolbar.addSubview(roBtn)
        toolbar.addSubview(pullAll)
        toolbar.addSubview(closeB)

        let canvas = PreviewCanvasView(frame: .zero)
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.displayBoundsProvider = { [weak self] in self?.vdisplayManager.activeDisplayBounds() }
        canvas.onBeforeInjectInput = { [weak self] sec in self?.mouseFence.allowBypass(seconds: sec) }
        canvas.interactiveEnabled = !isReadOnly && AXIsProcessTrusted()
        canvasView = canvas

        let overlay = NSView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.92).cgColor
        overlay.isHidden = true

        let msg = NSTextField(wrappingLabelWithString: L(
            "Screen Recording permission is required to preview the virtual display.\nEnable Agent Wing in System Settings and click Retry.",
            "需要「屏幕录制」权限才能预览虚拟副屏画面。\n请在系统设置中勾选「代理之翼 (Agent Wing)」，再点击重试连接。"
        ))
        msg.translatesAutoresizingMaskIntoConstraints = false
        msg.alignment = .center
        msg.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        msg.textColor = .white
        permMessageLabel = msg

        let openSetBtn = NSButton(title: L("Open System Settings → Screen Recording", "打开系统设置 → 屏幕录制"), target: self, action: #selector(openScreenRecordingSettings))
        openSetBtn.translatesAutoresizingMaskIntoConstraints = false
        openSetBtn.bezelStyle = .rounded

        let retryBtn = NSButton(title: L("Retry", "重试连接"), target: self, action: #selector(retryStream))
        retryBtn.translatesAutoresizingMaskIntoConstraints = false
        retryBtn.bezelStyle = .rounded

        overlay.addSubview(msg)
        overlay.addSubview(openSetBtn)
        overlay.addSubview(retryBtn)
        permOverlay = overlay

        root.addSubview(toolbar)
        root.addSubview(canvas)
        root.addSubview(overlay)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: root.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 38),

            lbl.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 12),
            lbl.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            lbl.trailingAnchor.constraint(lessThanOrEqualTo: pin.leadingAnchor, constant: -10),

            closeB.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -10),
            closeB.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            pullAll.trailingAnchor.constraint(equalTo: closeB.leadingAnchor, constant: -6),
            pullAll.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            roBtn.trailingAnchor.constraint(equalTo: pullAll.leadingAnchor, constant: -6),
            roBtn.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            pin.trailingAnchor.constraint(equalTo: roBtn.leadingAnchor, constant: -6),
            pin.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            canvas.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            overlay.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            overlay.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            msg.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            msg.centerYAnchor.constraint(equalTo: overlay.centerYAnchor, constant: -24),
            msg.widthAnchor.constraint(lessThanOrEqualToConstant: 440),

            openSetBtn.topAnchor.constraint(equalTo: msg.bottomAnchor, constant: 14),
            openSetBtn.trailingAnchor.constraint(equalTo: overlay.centerXAnchor, constant: -6),

            retryBtn.topAnchor.constraint(equalTo: msg.bottomAnchor, constant: 14),
            retryBtn.leadingAnchor.constraint(equalTo: overlay.centerXAnchor, constant: 6),
        ])

        win.contentView = root
        window = win
    }

    private func startStream() {
        stopStream()
        guard let targetDID = vdisplayManager.activeDisplayID else {
            showOverlay(L("Virtual display is not active yet. Enable Agent Wing Stage first.", "虚拟副屏尚未开启，请先开启「代理之翼 · 副屏待命」。"))
            return
        }
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        permOverlay?.isHidden = true
        statusLabel?.stringValue = L("Connecting to Agent Wing (ID \(targetDID))…", "正在连接代理之翼副屏 (ID \(targetDID))…")

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self = self else { return }
            if let error = error {
                DispatchQueue.main.async {
                    self.showOverlay(L(
                        "Cannot capture virtual display (Screen Recording permission required):\n\(error.localizedDescription)",
                        "无法采集虚拟副屏（需要「屏幕录制」权限）：\n\(error.localizedDescription)"
                    ))
                }
                return
            }
            guard let content = content,
                  let scDisp = content.displays.first(where: { $0.displayID == targetDID }) else {
                DispatchQueue.main.async {
                    self.showOverlay(L(
                        "Virtual display (ID \(targetDID)) not yet visible in ScreenCaptureKit. Click Retry.",
                        "未在 ScreenCaptureKit 中找到虚拟副屏 (ID \(targetDID))，请点击「重试连接」。"
                    ))
                }
                return
            }

            let filter = SCContentFilter(display: scDisp, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            let cgMode = CGDisplayCopyDisplayMode(targetDID)
            let pixW = max(scDisp.width * 2, cgMode?.pixelWidth ?? (scDisp.width * 2))
            let pixH = max(scDisp.height * 2, cgMode?.pixelHeight ?? (scDisp.height * 2))
            cfg.width = pixW
            cfg.height = pixH
            cfg.scalesToFit = false
            if #available(macOS 14.0, *) {
                cfg.captureResolution = .best
            }
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.showsCursor = true
            cfg.queueDepth = 4

            let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.captureQueue)
            } catch {
                DispatchQueue.main.async {
                    self.showOverlay(L("Failed to initialize preview stream: \(error.localizedDescription)", "初始化实时预览流失败：\(error.localizedDescription)"))
                }
                return
            }
            self.stream = newStream
            newStream.startCapture { [weak self] startErr in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    if let startErr = startErr {
                        self.showOverlay(L(
                            "Failed to start capture (check Screen Recording permission):\n\(startErr.localizedDescription)",
                            "启动预览失败（请检查屏幕录制权限）：\n\(startErr.localizedDescription)"
                        ))
                    } else {
                        self.permOverlay?.isHidden = true
                        let interactiveOn = self.canvasView?.interactiveEnabled ?? false
                        if interactiveOn {
                            self.statusLabel?.stringValue = L(
                                "Live Control · Agent Wing (\(scDisp.width)×\(scDisp.height) 2x · click/scroll/type directly)",
                                "实时操控 · 代理之翼副屏 (\(scDisp.width)×\(scDisp.height) 2x · 可直接点击/滚轮/输入)"
                            )
                        } else {
                            self.statusLabel?.stringValue = L(
                                "Read-only · Agent Wing (\(scDisp.width)×\(scDisp.height) 2x)",
                                "只读监看 · 代理之翼副屏 (\(scDisp.width)×\(scDisp.height) 2x)"
                            )
                        }
                    }
                }
            }
        }
    }

    private func stopStream() {
        if let s = stream {
            stream = nil
            s.stopCapture { _ in }
        }
        canvasView?.clearFrame()
    }

    private func showOverlay(_ text: String) {
        permMessageLabel?.stringValue = text
        permOverlay?.isHidden = false
        statusLabel?.stringValue = L("Preview unavailable", "预览未就绪")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else {
            return
        }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        DispatchQueue.main.async { [weak self] in
            self?.canvasView?.updateFrame(surface: surface, width: w, height: h)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isVisible else { return }
            self.showOverlay(L("Preview stream interrupted: \(error.localizedDescription)", "副屏流已中断：\(error.localizedDescription)"))
        }
    }

    func windowWillClose(_ notification: Notification) {
        stopStream()
        if let prev = previousApp, !prev.isTerminated {
            prev.activate(options: [])
        }
        previousApp = nil
    }

    @objc private func togglePin() {
        isPinned.toggle()
        pinBtn?.state = isPinned ? .on : .off
        window?.level = isPinned ? .floating : .normal
    }

    private func syncInteractionMode(promptIfUntrusted: Bool) {
        if isReadOnly {
            readOnlyBtn?.state = .on
            canvasView?.interactiveEnabled = false
            return
        }
        let trusted: Bool
        if promptIfUntrusted {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(opts)
        } else {
            trusted = AXIsProcessTrusted()
        }
        if !trusted {
            isReadOnly = true
            readOnlyBtn?.state = .on
            canvasView?.interactiveEnabled = false
            statusLabel?.stringValue = L(
                "Accessibility permission required for direct control: enable Agent Wing in System Settings.",
                "需要「辅助功能」权限才可直接操控副屏：请在系统设置勾选 Agent Wing。"
            )
            if promptIfUntrusted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        readOnlyBtn?.state = .off
        canvasView?.interactiveEnabled = true
        window?.makeFirstResponder(canvasView)
    }

    @objc private func toggleReadOnly() {
        isReadOnly.toggle()
        syncInteractionMode(promptIfUntrusted: !isReadOnly)
        if isReadOnly {
            statusLabel?.stringValue = L(
                "Read-only ON: view-only monitoring (click Read-only again to resume control)",
                "只读模式已开启：仅监看副屏（再次点击「只读」恢复鼠标键盘操控）"
            )
        } else if canvasView?.interactiveEnabled == true {
            statusLabel?.stringValue = L(
                "Direct Control ON: click, drag, scroll & type directly (Esc to close)",
                "实时操控已开启：可直接点击/拖拽/滚轮/输入操控副屏（按 Esc 关闭）"
            )
        }
    }

    @objc private func restoreAllClicked() {
        closePreview()
        onRestoreAll()
    }

    @objc private func closeClicked() { closePreview() }
    @objc private func retryStream() { startStream() }

    @objc private func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Local Loopback HTTP Server (Default 127.0.0.1:18765)

final class LocalHTTPServer {
    private let port: UInt16
    private var listenFD: Int32 = -1
    private let queue = DispatchQueue(label: "io.agentwing.app.http", qos: .userInitiated, attributes: .concurrent)
    private let handler: (String, String, Data) -> (Int, Data)

    init(port: UInt16, handler: @escaping (String, String, Data) -> (Int, Data)) {
        self.port = port
        self.handler = handler
    }

    func start() -> Bool {
        listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { return false }

        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(listenFD)
            listenFD = -1
            return false
        }
        guard Darwin.listen(listenFD, 64) == 0 else {
            Darwin.close(listenFD)
            listenFD = -1
            return false
        }

        queue.async { [weak self] in self?.acceptLoop() }
        return true
    }

    private func acceptLoop() {
        while listenFD >= 0 {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 { continue }
            queue.async { [weak self] in self?.handleClient(clientFD) }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        var headerEndIdx: Int? = nil
        var contentLength = 0

        while raw.count < 262144 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
            if headerEndIdx == nil, let range = raw.range(of: Data("\r\n\r\n".utf8)) {
                headerEndIdx = range.upperBound
                if let headerStr = String(data: raw.subdata(in: 0..<range.lowerBound), encoding: .utf8) {
                    for line in headerStr.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            contentLength = Int(val) ?? 0
                        }
                    }
                }
            }
            if let end = headerEndIdx, raw.count >= end + contentLength { break }
        }

        guard let end = headerEndIdx,
              let headerStr = String(data: raw.subdata(in: 0..<(end - 4)), encoding: .utf8) else { return }
        let firstLine = headerStr.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.components(separatedBy: " ")
        guard parts.count >= 2 else { return }
        let method = parts[0]
        let path = parts[1].components(separatedBy: "?").first ?? parts[1]
        let body = raw.count > end ? raw.subdata(in: end..<min(raw.count, end + contentLength)) : Data()

        let (status, respBody) = handler(method, path, body)
        let statusText = status == 200 ? "OK" : (status == 400 ? "Bad Request" : (status == 404 ? "Not Found" : "Error"))
        let respHeader = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(respBody.count)\r\nConnection: close\r\n\r\n"
        var out = Data(respHeader.utf8)
        out.append(respBody)
        out.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                _ = Darwin.send(fd, base, out.count, 0)
            }
        }
    }

    func stop() {
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
    }
}

// MARK: - Self-Update Manager (Detached launchd job for safe one-click Git pull + rebuild + restart)

struct UpdateCheckResult {
    let ok: Bool
    let fetchOK: Bool
    let localSHA: String
    let remoteSHA: String
    let buildSHA: String
    let behind: Int
    let ahead: Int
    let dirty: Bool
    let needsUpdate: Bool
    let remoteSubject: String
    let error: String?
}

final class UpdateManager {
    static let shared = UpdateManager()

    var buildCommit: String {
        (Bundle.main.object(forInfoDictionaryKey: "AgentWingBuildCommit") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "dev"
    }

    var buildDate: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "AgentWingBuildDate") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? APP_UPDATE_DATE : raw
    }

    func resolveRepoRoot() -> String? {
        let fm = FileManager.default
        if let configured = Bundle.main.object(forInfoDictionaryKey: "AgentWingRepoPath") as? String,
           !configured.isEmpty,
           fm.fileExists(atPath: (configured as NSString).appendingPathComponent("update.sh")) {
            return configured
        }
        let cliPath = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/agent-wing")
        if let dest = try? fm.destinationOfSymbolicLink(atPath: cliPath) {
            let parent = (dest as NSString).deletingLastPathComponent
            if fm.fileExists(atPath: (parent as NSString).appendingPathComponent("update.sh")) {
                return parent
            }
        }
        return nil
    }

    private func defaultEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let basePath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(basePath):\(existing)"
        } else {
            env["PATH"] = basePath
        }
        env["HOME"] = NSHomeDirectory()
        return env
    }

    func checkForUpdates(completion: @escaping (UpdateCheckResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = self.checkForUpdatesSync()
            DispatchQueue.main.async { completion(result) }
        }
    }

    func checkForUpdatesSync() -> UpdateCheckResult {
        guard let repo = resolveRepoRoot() else {
            return UpdateCheckResult(
                ok: false, fetchOK: false, localSHA: buildCommit, remoteSHA: buildCommit,
                buildSHA: buildCommit, behind: 0, ahead: 0, dirty: false, needsUpdate: false,
                remoteSubject: "", error: L("Source repository not found.", "未找到本地源码仓库路径。")
            )
        }
        let script = (repo as NSString).appendingPathComponent("update.sh")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script, "--check"]
        proc.environment = defaultEnv()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return UpdateCheckResult(
                ok: false, fetchOK: false, localSHA: buildCommit, remoteSHA: buildCommit,
                buildSHA: buildCommit, behind: 0, ahead: 0, dirty: false, needsUpdate: false,
                remoteSubject: "", error: error.localizedDescription
            )
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (obj["ok"] as? Bool) == true else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return UpdateCheckResult(
                ok: false, fetchOK: false, localSHA: buildCommit, remoteSHA: buildCommit,
                buildSHA: buildCommit, behind: 0, ahead: 0, dirty: false, needsUpdate: false,
                remoteSubject: "", error: errText.isEmpty ? L("Update check failed.", "检查更新失败。") : errText
            )
        }
        return UpdateCheckResult(
            ok: true,
            fetchOK: (obj["fetch_ok"] as? Bool) ?? true,
            localSHA: (obj["local_sha"] as? String) ?? buildCommit,
            remoteSHA: (obj["remote_sha"] as? String) ?? buildCommit,
            buildSHA: (obj["build_sha"] as? String) ?? buildCommit,
            behind: (obj["behind"] as? NSNumber)?.intValue ?? 0,
            ahead: (obj["ahead"] as? NSNumber)?.intValue ?? 0,
            dirty: (obj["dirty"] as? Bool) ?? false,
            needsUpdate: (obj["needs_update"] as? Bool) ?? false,
            remoteSubject: (obj["remote_subject"] as? String) ?? "",
            error: nil
        )
    }

    /// Launch update.sh in an independent one-shot LaunchAgent job (`io.agentwing.updater`)
    /// so `launchctl bootout io.agentwing.app` during reinstall never terminates the updater.
    func triggerOneClickUpdate(force: Bool = true) -> (ok: Bool, message: String) {
        guard let repo = resolveRepoRoot() else {
            return (false, L("Source repository not found.", "未找到本地源码仓库路径。"))
        }
        let script = (repo as NSString).appendingPathComponent("update.sh")
        let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AgentWing", isDirectory: true)
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let plistURL = supportDir.appendingPathComponent("io.agentwing.updater.plist")
        let uid = getuid()
        let argsXML = force
            ? "<string>/bin/bash</string><string>\(script)</string><string>--force</string>"
            : "<string>/bin/bash</string><string>\(script)</string>"
        let plistContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key><string>io.agentwing.updater</string>
          <key>ProgramArguments</key>
          <array>\(argsXML)</array>
          <key>EnvironmentVariables</key>
          <dict>
            <key>HOME</key><string>\(NSHomeDirectory())</string>
            <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
          </dict>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><false/>
          <key>StandardOutPath</key><string>/tmp/agent-wing-update.log</string>
          <key>StandardErrorPath</key><string>/tmp/agent-wing-update.log</string>
        </dict>
        </plist>
        """
        do {
            try plistContent.write(to: plistURL, atomically: true, encoding: .utf8)
        } catch {
            return (false, error.localizedDescription)
        }

        let bootout = Process()
        bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootout.arguments = ["bootout", "gui/\(uid)/io.agentwing.updater"]
        bootout.standardOutput = Pipe()
        bootout.standardError = Pipe()
        try? bootout.run()
        bootout.waitUntilExit()

        let bootstrap = Process()
        bootstrap.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootstrap.arguments = ["bootstrap", "gui/\(uid)", plistURL.path]
        let errPipe = Pipe()
        bootstrap.standardOutput = Pipe()
        bootstrap.standardError = errPipe
        do {
            try bootstrap.run()
            bootstrap.waitUntilExit()
            if bootstrap.terminationStatus == 0 {
                return (true, L("Updating in background — Agent Wing will restart automatically.", "正在后台拉取并重编，几秒后将自动重启…"))
            }
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (false, errText.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (false, error.localizedDescription)
        }
    }
}

// MARK: - Native Settings Window Controller (Live Language Switch + Preferences)

struct SettingsSnapshot {
    let language: AppLanguage
    let hudOpacity: Double
    let popupAllModes: Bool
    let muted: Bool
    let excludeFromCapture: Bool
    let autoParkEnabled: Bool
    let autoReturnEnabled: Bool
    let showMenuBarIcon: Bool
    let showDockIcon: Bool
    let menuBarHiddenBySystem: Bool
    let stageActive: Bool
    let port: UInt16
}

final class SettingsWindowController: NSObject {
    private var window: NSWindow?
    private var langSegment: NSSegmentedControl?
    private var opacitySlider: NSSlider?
    private var opacityValLabel: NSTextField?
    private var popupAllCheck: NSButton?
    private var muteCheck: NSButton?
    private var hideShareCheck: NSButton?
    private var autoParkCheck: NSButton?
    private var autoReturnCheck: NSButton?
    private var menuBarIconCheck: NSButton?
    private var dockIconCheck: NSButton?
    private var menuBarHintLabel: NSTextField?
    private var updateStatusLabel: NSTextField?
    private var checkUpdateBtn: NSButton?
    private var updateNowBtn: NSButton?
    private var isUpdating = false

    var snapshotProvider: (() -> SettingsSnapshot)?
    var onLanguageChanged: ((AppLanguage) -> Void)?
    var onOpacityChanged: ((Double) -> Void)?
    var onPopupAllChanged: ((Bool) -> Void)?
    var onMutedChanged: ((Bool) -> Void)?
    var onExcludeCaptureChanged: ((Bool) -> Void)?
    var onAutoParkChanged: ((Bool) -> Void)?
    var onAutoReturnChanged: ((Bool) -> Void)?
    var onShowMenuBarIconChanged: ((Bool) -> Void)?
    var onShowDockIconChanged: ((Bool) -> Void)?
    var onOpenPreview: (() -> Void)?
    var onToggleStage: (() -> Void)?
    var onOpenHistory: (() -> Void)?

    func showWindow() {
        if window == nil {
            buildWindow()
        } else {
            syncFromState()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    func rebuildForLanguageChange() {
        let wasVisible = window?.isVisible ?? false
        let prevOrigin = window?.frame.origin
        window?.orderOut(nil)
        window = nil
        if wasVisible {
            buildWindow()
            if let orig = prevOrigin {
                window?.setFrameOrigin(orig)
            }
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            window?.orderFrontRegardless()
        }
    }

    func syncIfVisible() {
        guard let w = window, w.isVisible else { return }
        syncFromState()
    }

    private func syncFromState() {
        guard let snap = snapshotProvider?() else { return }
        switch snap.language {
        case .auto: langSegment?.selectedSegment = 0
        case .zh: langSegment?.selectedSegment = 1
        case .en: langSegment?.selectedSegment = 2
        }
        opacitySlider?.doubleValue = snap.hudOpacity
        opacityValLabel?.stringValue = "\(Int(round(snap.hudOpacity * 100)))%"
        popupAllCheck?.state = snap.popupAllModes ? .on : .off
        muteCheck?.state = snap.muted ? .on : .off
        hideShareCheck?.state = snap.excludeFromCapture ? .on : .off
        autoParkCheck?.state = snap.autoParkEnabled ? .on : .off
        autoReturnCheck?.state = snap.autoReturnEnabled ? .on : .off
        menuBarIconCheck?.state = snap.showMenuBarIcon ? .on : .off
        dockIconCheck?.state = snap.showDockIcon ? .on : .off
        menuBarHintLabel?.isHidden = !snap.menuBarHiddenBySystem
    }

    private func makeSectionTitle(_ text: String) -> NSTextField {
        let tf = NSTextField(labelWithString: text)
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.font = NSFont.systemFont(ofSize: 12, weight: .bold)
        tf.textColor = .secondaryLabelColor
        return tf
    }

    private func makeDivider() -> NSBox {
        let box = NSBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.boxType = .separator
        return box
    }

    private func buildWindow() {
        let snap = snapshotProvider?() ?? SettingsSnapshot(
            language: LocalizationManager.shared.language,
            hudOpacity: 0.72,
            popupAllModes: true,
            muted: false,
            excludeFromCapture: false,
            autoParkEnabled: true,
            autoReturnEnabled: false,
            showMenuBarIcon: true,
            showDockIcon: true,
            menuBarHiddenBySystem: false,
            stageActive: false,
            port: 18765
        )

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 496, height: 742),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        w.title = L("Agent Wing — Settings", "代理之翼 · 设置")
        w.center()
        w.isReleasedWhenClosed = false

        let root = NSView(frame: w.contentView!.bounds)
        root.autoresizingMask = [.width, .height]

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown

        let brandLabel = NSTextField(labelWithString: L("Agent Wing", "代理之翼"))
        brandLabel.translatesAutoresizingMaskIntoConstraints = false
        brandLabel.font = NSFont.systemFont(ofSize: 20, weight: .bold)
        brandLabel.textColor = .labelColor

        let shaTag = UpdateManager.shared.buildCommit
        let dateTag = UpdateManager.shared.buildDate
        let verLabel = NSTextField(labelWithString: L(
            "Virtual display & HUD for macOS · v\(APP_VERSION) (\(dateTag) · \(shaTag))",
            "macOS 虚拟副屏与悬浮提示 · v\(APP_VERSION) (\(dateTag) · \(shaTag))"
        ))
        verLabel.translatesAutoresizingMaskIntoConstraints = false
        verLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        verLabel.textColor = .secondaryLabelColor

        let previewQuickBtn = NSButton(title: L("Virtual Display", "打开副屏画面"), target: self, action: #selector(onQuickPreview))
        previewQuickBtn.translatesAutoresizingMaskIntoConstraints = false
        previewQuickBtn.bezelStyle = .rounded
        previewQuickBtn.controlSize = .small

        let stageQuickBtn = NSButton(title: snap.stageActive ? L("Turn Off Display", "关闭副屏") : L("Enable Display", "开启副屏"), target: self, action: #selector(onQuickToggleStage))
        stageQuickBtn.translatesAutoresizingMaskIntoConstraints = false
        stageQuickBtn.bezelStyle = .rounded
        stageQuickBtn.controlSize = .small

        let histQuickBtn = NSButton(title: L("Activity Log", "操作记录"), target: self, action: #selector(onQuickHistory))
        histQuickBtn.translatesAutoresizingMaskIntoConstraints = false
        histQuickBtn.bezelStyle = .rounded
        histQuickBtn.controlSize = .small

        let div1 = makeDivider()

        let langSec = makeSectionTitle(L("Language", "语言"))
        let seg = NSSegmentedControl(
            labels: [L("System", "跟随系统"), "简体中文", "English"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(onLangSegmentChanged(_:))
        )
        seg.translatesAutoresizingMaskIntoConstraints = false
        seg.segmentStyle = .rounded
        switch snap.language {
        case .auto: seg.selectedSegment = 0
        case .zh: seg.selectedSegment = 1
        case .en: seg.selectedSegment = 2
        }
        self.langSegment = seg

        let langDesc = NSTextField(labelWithString: L(
            "Takes effect immediately.",
            "切换后立即生效，无需重启。"
        ))
        langDesc.translatesAutoresizingMaskIntoConstraints = false
        langDesc.font = NSFont.systemFont(ofSize: 11.5)
        langDesc.textColor = .secondaryLabelColor

        let div2 = makeDivider()

        let hudSec = makeSectionTitle(L("Floating HUD", "悬浮提示"))

        let opLabel = NSTextField(labelWithString: L("Opacity:", "透明度："))
        opLabel.translatesAutoresizingMaskIntoConstraints = false
        opLabel.font = NSFont.systemFont(ofSize: 13)

        let opVal = NSTextField(labelWithString: "\(Int(round(snap.hudOpacity * 100)))%")
        opVal.translatesAutoresizingMaskIntoConstraints = false
        opVal.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        opVal.alignment = .right
        self.opacityValLabel = opVal

        let opSlider = NSSlider(value: snap.hudOpacity, minValue: 0.15, maxValue: 1.0, target: self, action: #selector(onSliderChanged(_:)))
        opSlider.translatesAutoresizingMaskIntoConstraints = false
        opSlider.isContinuous = true
        self.opacitySlider = opSlider

        let cbAll = NSButton(
            checkboxWithTitle: L("Show HUD for all modes (Main, Wing & Background)", "显示所有模式（主屏、副屏与后台）"),
            target: self,
            action: #selector(onTogglePopupAll(_:))
        )
        cbAll.translatesAutoresizingMaskIntoConstraints = false
        cbAll.state = snap.popupAllModes ? .on : .off
        self.popupAllCheck = cbAll

        let cbMute = NSButton(
            checkboxWithTitle: L("Hide floating HUD (menu bar icon only)", "隐藏浮窗（仅保留菜单栏图标变色）"),
            target: self,
            action: #selector(onToggleMute(_:))
        )
        cbMute.translatesAutoresizingMaskIntoConstraints = false
        cbMute.state = snap.muted ? .on : .off
        self.muteCheck = cbMute

        let cbHideShare = NSButton(
            checkboxWithTitle: L("Hide HUD during screen sharing", "共享屏幕或远程桌面时隐藏浮窗"),
            target: self,
            action: #selector(onToggleHideShare(_:))
        )
        cbHideShare.translatesAutoresizingMaskIntoConstraints = false
        cbHideShare.state = snap.excludeFromCapture ? .on : .off
        self.hideShareCheck = cbHideShare

        let div3 = makeDivider()

        let vdSec = makeSectionTitle(L("Virtual Display", "虚拟副屏"))
        let cbPark = NSButton(
            checkboxWithTitle: L("Move apps to virtual display when controlled by an agent", "Agent 操控桌面应用时自动移到副屏"),
            target: self,
            action: #selector(onToggleAutoPark(_:))
        )
        cbPark.translatesAutoresizingMaskIntoConstraints = false
        cbPark.state = snap.autoParkEnabled ? .on : .off
        self.autoParkCheck = cbPark

        let cbReturn = NSButton(
            checkboxWithTitle: L("Return apps to main display after task finishes (off by default)", "任务结束后自动搬回主屏（默认关闭）"),
            target: self,
            action: #selector(onToggleAutoReturn(_:))
        )
        cbReturn.translatesAutoresizingMaskIntoConstraints = false
        cbReturn.state = snap.autoReturnEnabled ? .on : .off
        self.autoReturnCheck = cbReturn

        let cbMenuBar = NSButton(
            checkboxWithTitle: L("Show icon in menu bar", "在菜单栏显示图标"),
            target: self,
            action: #selector(onToggleShowMenuBar(_:))
        )
        cbMenuBar.translatesAutoresizingMaskIntoConstraints = false
        cbMenuBar.state = snap.showMenuBarIcon ? .on : .off
        self.menuBarIconCheck = cbMenuBar

        let cbDock = NSButton(
            checkboxWithTitle: L("Show icon in Dock", "在程序坞（Dock）显示图标"),
            target: self,
            action: #selector(onToggleShowDock(_:))
        )
        cbDock.translatesAutoresizingMaskIntoConstraints = false
        cbDock.state = snap.showDockIcon ? .on : .off
        self.dockIconCheck = cbDock

        let div4 = makeDivider()

        let permSec = makeSectionTitle(L("Permissions", "系统权限"))
        let axTrusted = AXIsProcessTrusted()
        let scTrusted = CGPreflightScreenCaptureAccess()

        let permStatus = NSTextField(labelWithString: L(
            "Accessibility: \(axTrusted ? "Granted" : "Not Granted")   ·   Screen Recording: \(scTrusted ? "Granted" : "Not Granted")",
            "辅助功能：\(axTrusted ? "已开启" : "未开启")   ·   屏幕录制：\(scTrusted ? "已开启" : "未开启")"
        ))
        permStatus.translatesAutoresizingMaskIntoConstraints = false
        permStatus.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        permStatus.textColor = (axTrusted && scTrusted) ? .systemGreen : .secondaryLabelColor

        let axBtn = NSButton(title: L("Accessibility…", "辅助功能…"), target: self, action: #selector(openAXSettings))
        axBtn.translatesAutoresizingMaskIntoConstraints = false
        axBtn.bezelStyle = .rounded
        axBtn.controlSize = .small

        let scBtn = NSButton(title: L("Screen Recording…", "屏幕录制…"), target: self, action: #selector(openSCSettings))
        scBtn.translatesAutoresizingMaskIntoConstraints = false
        scBtn.bezelStyle = .rounded
        scBtn.controlSize = .small

        let mbBtn = NSButton(title: L("Menu Bar…", "菜单栏显示…"), target: self, action: #selector(openMenuBarSettings))
        mbBtn.translatesAutoresizingMaskIntoConstraints = false
        mbBtn.bezelStyle = .rounded
        mbBtn.controlSize = .small

        let mbHint = NSTextField(labelWithString: L(
            "Hidden by macOS Menu Bar settings: click “Menu Bar…” above to enable Agent Wing.",
            "检测到系统菜单栏已隐藏本图标，请点上方「菜单栏显示…」打开「Agent Wing」开关。"
        ))
        mbHint.translatesAutoresizingMaskIntoConstraints = false
        mbHint.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        mbHint.textColor = .systemOrange
        mbHint.isHidden = !snap.menuBarHiddenBySystem
        self.menuBarHintLabel = mbHint

        let div5 = makeDivider()
        let updSec = makeSectionTitle(L("Software Update", "软件更新"))
        let updStatus = NSTextField(labelWithString: L(
            "Current build: v\(APP_VERSION) (\(dateTag) · \(shaTag)) · Pulls latest GitHub main & rebuilds",
            "当前构建：v\(APP_VERSION) (\(dateTag) · \(shaTag)) · 自动拉取 GitHub 最新版并保留签名重编"
        ))
        updStatus.translatesAutoresizingMaskIntoConstraints = false
        updStatus.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        updStatus.textColor = .secondaryLabelColor
        updStatus.lineBreakMode = .byTruncatingTail
        updStatus.maximumNumberOfLines = 1
        self.updateStatusLabel = updStatus

        let chkBtn = NSButton(title: L("Check for Updates", "检查更新"), target: self, action: #selector(onCheckUpdates))
        chkBtn.translatesAutoresizingMaskIntoConstraints = false
        chkBtn.bezelStyle = .rounded
        chkBtn.controlSize = .small
        self.checkUpdateBtn = chkBtn

        let nowBtn = NSButton(title: L("Update Now", "一键更新"), target: self, action: #selector(onUpdateNow))
        nowBtn.translatesAutoresizingMaskIntoConstraints = false
        nowBtn.bezelStyle = .rounded
        nowBtn.controlSize = .small
        nowBtn.bezelColor = .controlAccentColor
        self.updateNowBtn = nowBtn

        let apiFooter = NSTextField(labelWithString: "127.0.0.1:\(snap.port)")
        apiFooter.translatesAutoresizingMaskIntoConstraints = false
        apiFooter.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        apiFooter.textColor = .tertiaryLabelColor

        let closeBtn = NSButton(title: L("Done", "完成"), target: self, action: #selector(onClose))
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.bezelStyle = .rounded
        closeBtn.keyEquivalent = "\u{1b}"

        for v in [
            iconView, brandLabel, verLabel, previewQuickBtn, stageQuickBtn, histQuickBtn, div1,
            langSec, seg, langDesc, div2,
            hudSec, opLabel, opVal, opSlider, cbAll, cbMute, cbHideShare, div3,
            vdSec, cbPark, cbReturn, cbMenuBar, cbDock, div4,
            permSec, permStatus, axBtn, scBtn, mbBtn, mbHint,
            div5, updSec, updStatus, chkBtn, nowBtn,
            apiFooter, closeBtn,
        ] {
            root.addSubview(v)
        }

        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            iconView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            iconView.widthAnchor.constraint(equalToConstant: 44),
            iconView.heightAnchor.constraint(equalToConstant: 44),

            brandLabel.topAnchor.constraint(equalTo: iconView.topAnchor, constant: 1),
            brandLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),

            verLabel.topAnchor.constraint(equalTo: brandLabel.bottomAnchor, constant: 3),
            verLabel.leadingAnchor.constraint(equalTo: brandLabel.leadingAnchor),

            previewQuickBtn.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 12),
            previewQuickBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            stageQuickBtn.centerYAnchor.constraint(equalTo: previewQuickBtn.centerYAnchor),
            stageQuickBtn.leadingAnchor.constraint(equalTo: previewQuickBtn.trailingAnchor, constant: 8),

            histQuickBtn.centerYAnchor.constraint(equalTo: previewQuickBtn.centerYAnchor),
            histQuickBtn.leadingAnchor.constraint(equalTo: stageQuickBtn.trailingAnchor, constant: 8),

            div1.topAnchor.constraint(equalTo: previewQuickBtn.bottomAnchor, constant: 12),
            div1.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            div1.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            langSec.topAnchor.constraint(equalTo: div1.bottomAnchor, constant: 12),
            langSec.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            seg.topAnchor.constraint(equalTo: langSec.bottomAnchor, constant: 8),
            seg.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            seg.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),

            langDesc.topAnchor.constraint(equalTo: seg.bottomAnchor, constant: 6),
            langDesc.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            div2.topAnchor.constraint(equalTo: langDesc.bottomAnchor, constant: 12),
            div2.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            div2.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            hudSec.topAnchor.constraint(equalTo: div2.bottomAnchor, constant: 12),
            hudSec.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            opLabel.topAnchor.constraint(equalTo: hudSec.bottomAnchor, constant: 8),
            opLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            opVal.centerYAnchor.constraint(equalTo: opLabel.centerYAnchor),
            opVal.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),

            opSlider.topAnchor.constraint(equalTo: opLabel.bottomAnchor, constant: 6),
            opSlider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            opSlider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),

            cbAll.topAnchor.constraint(equalTo: opSlider.bottomAnchor, constant: 10),
            cbAll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            cbMute.topAnchor.constraint(equalTo: cbAll.bottomAnchor, constant: 8),
            cbMute.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            cbHideShare.topAnchor.constraint(equalTo: cbMute.bottomAnchor, constant: 8),
            cbHideShare.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            div3.topAnchor.constraint(equalTo: cbHideShare.bottomAnchor, constant: 12),
            div3.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            div3.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            vdSec.topAnchor.constraint(equalTo: div3.bottomAnchor, constant: 12),
            vdSec.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            cbPark.topAnchor.constraint(equalTo: vdSec.bottomAnchor, constant: 8),
            cbPark.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            cbReturn.topAnchor.constraint(equalTo: cbPark.bottomAnchor, constant: 8),
            cbReturn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            cbMenuBar.topAnchor.constraint(equalTo: cbReturn.bottomAnchor, constant: 8),
            cbMenuBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            cbDock.topAnchor.constraint(equalTo: cbMenuBar.bottomAnchor, constant: 8),
            cbDock.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            div4.topAnchor.constraint(equalTo: cbDock.bottomAnchor, constant: 12),
            div4.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            div4.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            permSec.topAnchor.constraint(equalTo: div4.bottomAnchor, constant: 12),
            permSec.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            permStatus.topAnchor.constraint(equalTo: permSec.bottomAnchor, constant: 6),
            permStatus.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            axBtn.topAnchor.constraint(equalTo: permStatus.bottomAnchor, constant: 8),
            axBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            scBtn.centerYAnchor.constraint(equalTo: axBtn.centerYAnchor),
            scBtn.leadingAnchor.constraint(equalTo: axBtn.trailingAnchor, constant: 8),

            mbBtn.centerYAnchor.constraint(equalTo: axBtn.centerYAnchor),
            mbBtn.leadingAnchor.constraint(equalTo: scBtn.trailingAnchor, constant: 8),

            mbHint.topAnchor.constraint(equalTo: axBtn.bottomAnchor, constant: 7),
            mbHint.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            mbHint.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),

            div5.topAnchor.constraint(equalTo: mbHint.bottomAnchor, constant: 10),
            div5.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            div5.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            updSec.topAnchor.constraint(equalTo: div5.bottomAnchor, constant: 10),
            updSec.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            updStatus.topAnchor.constraint(equalTo: updSec.bottomAnchor, constant: 6),
            updStatus.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            updStatus.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),

            chkBtn.topAnchor.constraint(equalTo: updStatus.bottomAnchor, constant: 8),
            chkBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),

            nowBtn.centerYAnchor.constraint(equalTo: chkBtn.centerYAnchor),
            nowBtn.leadingAnchor.constraint(equalTo: chkBtn.trailingAnchor, constant: 8),

            apiFooter.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            apiFooter.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

            closeBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            closeBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])

        w.contentView = root
        self.window = w
    }

    @objc private func onLangSegmentChanged(_ sender: NSSegmentedControl) {
        let lang: AppLanguage
        switch sender.selectedSegment {
        case 1: lang = .zh
        case 2: lang = .en
        default: lang = .auto
        }
        onLanguageChanged?(lang)
    }

    @objc private func onSliderChanged(_ sender: NSSlider) {
        let val = min(1.0, max(0.15, sender.doubleValue))
        opacityValLabel?.stringValue = "\(Int(round(val * 100)))%"
        onOpacityChanged?(val)
    }

    @objc private func onTogglePopupAll(_ sender: NSButton) {
        onPopupAllChanged?(sender.state == .on)
    }

    @objc private func onToggleMute(_ sender: NSButton) {
        onMutedChanged?(sender.state == .on)
    }

    @objc private func onToggleHideShare(_ sender: NSButton) {
        onExcludeCaptureChanged?(sender.state == .on)
    }

    @objc private func onToggleAutoPark(_ sender: NSButton) {
        onAutoParkChanged?(sender.state == .on)
    }

    @objc private func onToggleAutoReturn(_ sender: NSButton) {
        onAutoReturnChanged?(sender.state == .on)
    }

    @objc private func onToggleShowMenuBar(_ sender: NSButton) {
        onShowMenuBarIconChanged?(sender.state == .on)
    }

    @objc private func onToggleShowDock(_ sender: NSButton) {
        onShowDockIconChanged?(sender.state == .on)
    }

    @objc private func onQuickPreview() { onOpenPreview?() }
    @objc private func onQuickToggleStage() { onToggleStage?() }
    @objc private func onQuickHistory() { onOpenHistory?() }

    @objc private func openAXSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openSCSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openMenuBarSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func onCheckUpdates() {
        guard !isUpdating else { return }
        checkUpdateBtn?.isEnabled = false
        updateStatusLabel?.textColor = .secondaryLabelColor
        updateStatusLabel?.stringValue = L("Checking GitHub for updates…", "正在检查 GitHub 最新版本…")
        UpdateManager.shared.checkForUpdates { [weak self] res in
            guard let self = self else { return }
            self.checkUpdateBtn?.isEnabled = true
            if !res.ok {
                self.updateStatusLabel?.textColor = .systemOrange
                self.updateStatusLabel?.stringValue = res.error ?? L("Update check failed.", "检查更新失败。")
                return
            }
            if res.behind > 0 {
                self.updateStatusLabel?.textColor = .systemBlue
                self.updateStatusLabel?.stringValue = L(
                    "\(res.behind) new commit(s) available (\(res.remoteSHA)): \(res.remoteSubject)",
                    "发现 \(res.behind) 个新提交（\(res.remoteSHA)）：\(res.remoteSubject)"
                )
            } else if res.dirty || res.buildSHA != res.localSHA {
                self.updateStatusLabel?.textColor = .systemBlue
                self.updateStatusLabel?.stringValue = L(
                    "Local edits ready to rebuild (\(res.localSHA)). Click Update Now.",
                    "检测到本地新改动待重编（\(res.localSHA)），可点「一键更新」。"
                )
            } else {
                self.updateStatusLabel?.textColor = .systemGreen
                self.updateStatusLabel?.stringValue = L(
                    "Up to date (v\(APP_VERSION) · \(UpdateManager.shared.buildDate) · \(res.localSHA)).",
                    "已是最新版本（v\(APP_VERSION) · \(UpdateManager.shared.buildDate) · \(res.localSHA)）。"
                )
            }
        }
    }

    @objc private func onUpdateNow() {
        guard !isUpdating else { return }
        isUpdating = true
        checkUpdateBtn?.isEnabled = false
        updateNowBtn?.isEnabled = false
        updateStatusLabel?.textColor = .systemBlue
        updateStatusLabel?.stringValue = L(
            "Pulling & rebuilding in background… Agent Wing will restart automatically.",
            "正在后台拉取并重编，约 10 秒后将自动重启…"
        )
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = UpdateManager.shared.triggerOneClickUpdate(force: true)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !res.ok {
                    self.isUpdating = false
                    self.checkUpdateBtn?.isEnabled = true
                    self.updateNowBtn?.isEnabled = true
                    self.updateStatusLabel?.textColor = .systemRed
                    self.updateStatusLabel?.stringValue = L("Update failed: \(res.message)", "更新启动失败：\(res.message)")
                }
            }
        }
    }

    @objc private func onClose() { window?.orderOut(nil) }
}

// MARK: - App Delegate & State Orchestrator

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var hudController: HUDWindowController!
    private var historyStore: HistoryStore!
    private var historyWindowController: HistoryWindowController!
    private var settingsWindowController: SettingsWindowController!
    private var vdisplayManager: HiDPIVirtualDisplayManager!
    private var mouseFence: VirtualDisplayMouseFence!
    private var windowManager: NativeWindowManager!
    private var previewController: VirtualDisplayPreviewWindowController!
    private var screenObserver: NSObjectProtocol?
    private var httpServer: LocalHTTPServer!
    private var refreshTimer: Timer?
    private var cachedFrontApp: NSRunningApplication?
    private var cachedVDisplayWindows: [VDisplayWindowInfo] = []

    private var leases: [String: TaskLease] = [:]
    private var appHolds: [String: [String: Double]] = [:]     // appName -> [holdID: expireAt]
    private var pendingReturns: [String: Double] = [:]         // appName -> returnAt
    private var autoParkEnabled: Bool = true
    private var autoReturnEnabled: Bool = false
    private var showMenuBarIcon: Bool = true
    private var showDockIcon: Bool = true
    private var muted: Bool = false
    private var popupAllModes: Bool = true
    private var excludeFromCapture: Bool = false
    private var hudOpacity: Double = 0.72
    private var opacityValueLabel: NSTextField?
    private var hideUntil: Double = 0.0
    private let stateLock = NSLock()
    private let fenceQueue = DispatchQueue(label: "io.agentwing.vdisplay.fence", qos: .userInitiated)
    private var lastFenceCheckAt: Double = 0.0
    private var workspaceActivationObserver: NSObjectProtocol?
    private let listenPort: UInt16 = {
        if let raw = ProcessInfo.processInfo.environment["AGENT_WING_PORT"], let p = UInt16(raw), p >= 1024 {
            return p
        }
        return 18765
    }()

    private let shortTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UserDefaults.standard.object(forKey: "showMenuBarIcon") != nil {
            showMenuBarIcon = UserDefaults.standard.bool(forKey: "showMenuBarIcon")
        } else {
            showMenuBarIcon = true
        }
        if UserDefaults.standard.object(forKey: "showDockIcon") != nil {
            showDockIcon = UserDefaults.standard.bool(forKey: "showDockIcon")
        } else {
            showDockIcon = true
        }
        if !showMenuBarIcon && !showDockIcon {
            showDockIcon = true
        }
        NSApp.setActivationPolicy(showDockIcon ? .regular : .accessory)
        installMainMenu()

        historyStore = HistoryStore()
        historyWindowController = HistoryWindowController(store: historyStore)
        settingsWindowController = SettingsWindowController()
        vdisplayManager = HiDPIVirtualDisplayManager()
        mouseFence = VirtualDisplayMouseFence()
        windowManager = NativeWindowManager()
        vdisplayManager.onBoundsChanged = { [weak self] bounds in
            guard let self = self else { return }
            self.mouseFence.updateBounds(vdBounds: bounds, vdDisplayID: self.vdisplayManager.activeDisplayID)
        }
        vdisplayManager.onReconfigured = { [weak self] bounds in
            guard let self = self else { return }
            self.mouseFence.updateBounds(vdBounds: bounds, vdDisplayID: self.vdisplayManager.activeDisplayID)
            self.stateLock.lock()
            let held = Array(self.appHolds.keys)
            let en = self.autoParkEnabled
            self.stateLock.unlock()
            guard en else { return }
            var apps = Set(self.windowManager.pinnedAppsList)
            for a in held { apps.insert(a) }
            apps.remove("Google Chrome")
            guard !apps.isEmpty else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                for appName in apps {
                    _ = self.windowManager.moveAppToVirtualDisplay(appName: appName, vdBounds: bounds, pin: false)
                }
            }
        }
        mouseFence.start()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.vdisplayManager.repositionDiagonalIfNeeded()
        }
        previewController = VirtualDisplayPreviewWindowController(vdisplayManager: vdisplayManager, mouseFence: mouseFence) { [weak self] in
            self?.stageOffAll()
        }

        let savedOp = UserDefaults.standard.object(forKey: "hudOpacity") as? Double
        hudOpacity = min(1.0, max(0.15, savedOp ?? 0.72))
        if UserDefaults.standard.object(forKey: "autoParkEnabled") != nil {
            autoParkEnabled = UserDefaults.standard.bool(forKey: "autoParkEnabled")
        } else {
            autoParkEnabled = true
        }
        if UserDefaults.standard.object(forKey: "autoReturnEnabled") != nil {
            autoReturnEnabled = UserDefaults.standard.bool(forKey: "autoReturnEnabled")
        } else {
            autoReturnEnabled = false
        }
        if UserDefaults.standard.object(forKey: "hudMuted") != nil {
            muted = UserDefaults.standard.bool(forKey: "hudMuted")
        }
        if UserDefaults.standard.object(forKey: "popupAllModes") != nil {
            popupAllModes = UserDefaults.standard.bool(forKey: "popupAllModes")
        }
        if UserDefaults.standard.object(forKey: "excludeFromCapture") != nil {
            excludeFromCapture = UserDefaults.standard.bool(forKey: "excludeFromCapture")
        }
        hudController = HUDWindowController(initialOpacity: hudOpacity)
        hudController.setExcludeFromCapture(excludeFromCapture)

        settingsWindowController.snapshotProvider = { [weak self] in
            guard let self = self else {
                return SettingsSnapshot(language: .auto, hudOpacity: 0.72, popupAllModes: true, muted: false, excludeFromCapture: false, autoParkEnabled: true, autoReturnEnabled: false, showMenuBarIcon: true, showDockIcon: true, menuBarHiddenBySystem: false, stageActive: false, port: 18765)
            }
            let hiddenBySys = self.isMenuBarIconHiddenBySystem()
            self.stateLock.lock()
            let snap = SettingsSnapshot(
                language: LocalizationManager.shared.language,
                hudOpacity: self.hudOpacity,
                popupAllModes: self.popupAllModes,
                muted: self.muted,
                excludeFromCapture: self.excludeFromCapture,
                autoParkEnabled: self.autoParkEnabled,
                autoReturnEnabled: self.autoReturnEnabled,
                showMenuBarIcon: self.showMenuBarIcon,
                showDockIcon: self.showDockIcon,
                menuBarHiddenBySystem: hiddenBySys,
                stageActive: self.windowManager.isStageActive,
                port: self.listenPort
            )
            self.stateLock.unlock()
            return snap
        }
        settingsWindowController.onLanguageChanged = { [weak self] lang in
            self?.applyLanguageChange(lang)
        }
        settingsWindowController.onOpacityChanged = { [weak self] op in
            guard let self = self else { return }
            self.stateLock.lock(); self.hudOpacity = op; self.stateLock.unlock()
            UserDefaults.standard.set(op, forKey: "hudOpacity")
            self.hudController.setOpacity(op)
            self.hudController.showOpacityPreview(anchorFrame: self.statusItem?.button?.window?.frame)
        }
        settingsWindowController.onPopupAllChanged = { [weak self] on in
            guard let self = self else { return }
            self.stateLock.lock(); self.popupAllModes = on; self.stateLock.unlock()
            UserDefaults.standard.set(on, forKey: "popupAllModes")
            self.triggerUIRefresh()
        }
        settingsWindowController.onMutedChanged = { [weak self] on in
            guard let self = self else { return }
            self.stateLock.lock(); self.muted = on; self.stateLock.unlock()
            UserDefaults.standard.set(on, forKey: "hudMuted")
            self.triggerUIRefresh()
        }
        settingsWindowController.onExcludeCaptureChanged = { [weak self] on in
            guard let self = self else { return }
            self.stateLock.lock(); self.excludeFromCapture = on; self.stateLock.unlock()
            UserDefaults.standard.set(on, forKey: "excludeFromCapture")
            self.hudController.setExcludeFromCapture(on)
        }
        settingsWindowController.onAutoParkChanged = { [weak self] on in
            guard let self = self else { return }
            self.stateLock.lock(); self.autoParkEnabled = on; self.stateLock.unlock()
            UserDefaults.standard.set(on, forKey: "autoParkEnabled")
        }
        settingsWindowController.onAutoReturnChanged = { [weak self] on in
            guard let self = self else { return }
            self.stateLock.lock()
            self.autoReturnEnabled = on
            if !on { self.pendingReturns.removeAll() }
            self.stateLock.unlock()
            UserDefaults.standard.set(on, forKey: "autoReturnEnabled")
        }
        settingsWindowController.onShowMenuBarIconChanged = { [weak self] on in
            guard let self = self else { return }
            self.stateLock.lock()
            self.showMenuBarIcon = on
            var forceDock = false
            if !on && !self.showDockIcon {
                self.showDockIcon = true
                forceDock = true
            }
            self.stateLock.unlock()
            UserDefaults.standard.set(on, forKey: "showMenuBarIcon")
            if forceDock { UserDefaults.standard.set(true, forKey: "showDockIcon") }
            DispatchQueue.main.async {
                self.applyMenuBarIconVisibility(on)
                if forceDock { NSApp.setActivationPolicy(.regular) }
                self.settingsWindowController.syncIfVisible()
            }
        }
        settingsWindowController.onShowDockIconChanged = { [weak self] on in
            guard let self = self else { return }
            self.stateLock.lock()
            self.showDockIcon = on
            var forceMenuBar = false
            if !on && !self.showMenuBarIcon {
                self.showMenuBarIcon = true
                forceMenuBar = true
            }
            self.stateLock.unlock()
            UserDefaults.standard.set(on, forKey: "showDockIcon")
            if forceMenuBar { UserDefaults.standard.set(true, forKey: "showMenuBarIcon") }
            DispatchQueue.main.async {
                if forceMenuBar { self.applyMenuBarIconVisibility(true) }
                NSApp.setActivationPolicy(on ? .regular : .accessory)
                if on { NSApp.activate(ignoringOtherApps: true) }
                self.settingsWindowController.syncIfVisible()
            }
        }
        settingsWindowController.onOpenPreview = { [weak self] in
            self?.previewController.openPreview()
        }
        settingsWindowController.onToggleStage = { [weak self] in
            self?.toggleBackstage()
        }
        settingsWindowController.onOpenHistory = { [weak self] in
            self?.historyWindowController.showWindow()
        }

        applyMenuBarIconVisibility(showMenuBarIcon)

        httpServer = LocalHTTPServer(port: listenPort) { [weak self] method, path, body in
            guard let self = self else { return (500, Data("{\"ok\":false}".utf8)) }
            return self.handleHTTP(method: method, path: path, body: body)
        }
        if !httpServer.start() {
            NSLog("Agent Wing: port \(listenPort) already in use, exiting duplicate instance.")
            NSApp.terminate(nil)
            return
        }

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(refreshTimer!, forMode: .common)

        // Immediately snap escaped windows of pinned apps back onto virtual display on activation/reopen
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let appName = app.localizedName, !appName.isEmpty,
                  self.windowManager.isAppPinned(appName),
                  let vdb = self.vdisplayManager.activeDisplayBounds() else { return }
            self.fenceQueue.async { [weak self] in
                _ = self?.windowManager.enforcePinnedAppsOnVirtualDisplay(vdBounds: vdb, targetAppName: appName)
            }
            self.fenceQueue.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                _ = self?.windowManager.enforcePinnedAppsOnVirtualDisplay(vdBounds: vdb, targetAppName: appName)
            }
        }

        if windowManager.isStageActive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self else { return }
                _ = self.vdisplayManager.create()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                    guard let self = self, let vdb = self.vdisplayManager.activeDisplayBounds() else { return }
                    self.fenceQueue.async {
                        _ = self.windowManager.enforcePinnedAppsOnVirtualDisplay(vdBounds: vdb)
                    }
                }
            }
        }
    }

    private func isMenuBarIconHiddenBySystem() -> Bool {
        guard showMenuBarIcon else { return false }
        let check = { [weak self] () -> Bool in
            guard let self = self, let btnWin = self.statusItem?.button?.window else { return true }
            if btnWin.screen == nil { return true }
            let f = btnWin.frame
            if f.minY < 0 || f.height <= 0 { return true }
            return false
        }
        if Thread.isMainThread { return check() }
        return DispatchQueue.main.sync(execute: check)
    }

    private func applyMenuBarIconVisibility(_ visible: Bool) {
        if visible {
            if statusItem == nil {
                let posKey = "NSStatusItem Preferred Position Item-0"
                if UserDefaults.standard.object(forKey: posKey) == nil {
                    UserDefaults.standard.set(110.0, forKey: posKey)
                }
                let item = NSStatusBar.system.statusItem(withLength: 22.0)
                item.isVisible = true
                let menu = NSMenu()
                menu.delegate = self
                item.menu = menu
                statusItem = item
            } else {
                statusItem?.length = 22.0
                statusItem?.isVisible = true
            }
            updateStatusBarUI()
        } else if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        mouseFence?.stop()
        if let obs = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceActivationObserver = nil
        }
        _ = vdisplayManager?.remove()
        httpServer?.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        previewController.openPreview()
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        let prev = NSMenuItem(
            title: previewController.isVisible ? L("Close Virtual Display View", "关闭副屏画面") : L("Open Virtual Display View…", "打开副屏画面…"),
            action: #selector(toggleVDisplayPreview),
            keyEquivalent: ""
        )
        prev.target = self
        m.addItem(prev)

        let stage = NSMenuItem(
            title: windowManager.isStageActive ? L("Turn Off Virtual Display", "关闭虚拟副屏") : L("Enable Virtual Display", "开启虚拟副屏"),
            action: #selector(toggleBackstage),
            keyEquivalent: ""
        )
        stage.target = self
        m.addItem(stage)

        let hist = NSMenuItem(title: L("Activity Log…", "操作记录…"), action: #selector(openHistoryWindow), keyEquivalent: "")
        hist.target = self
        m.addItem(hist)

        let set = NSMenuItem(title: L("Settings…", "设置…"), action: #selector(openSettingsWindow), keyEquivalent: "")
        set.target = self
        m.addItem(set)
        return m
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: appBrandName)
        let setMi = NSMenuItem(title: L("Settings…", "设置…"), action: #selector(openSettingsWindow), keyEquivalent: ",")
        setMi.target = self
        appMenu.addItem(setMi)
        let prevMi = NSMenuItem(title: L("Virtual Display View", "副屏画面"), action: #selector(toggleVDisplayPreview), keyEquivalent: "p")
        prevMi.target = self
        appMenu.addItem(prevMi)
        let histMi = NSMenuItem(title: L("Activity Log", "操作记录"), action: #selector(openHistoryWindow), keyEquivalent: "h")
        histMi.target = self
        appMenu.addItem(histMi)
        appMenu.addItem(NSMenuItem.separator())
        let quitMi = NSMenuItem(title: L("Quit Agent Wing", "退出代理之翼"), action: #selector(quitApp), keyEquivalent: "q")
        quitMi.target = self
        appMenu.addItem(quitMi)
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        NSApp.mainMenu = mainMenu
    }

    private func pruneExpiredLocked() -> [TaskLease] {
        var expiredUnrecorded: [TaskLease] = []
        var kept: [String: TaskLease] = [:]
        for (k, v) in leases {
            if v.isExpired {
                if v.recordedInHistory != true {
                    expiredUnrecorded.append(v)
                }
            } else {
                kept[k] = v
            }
        }
        leases = kept
        return expiredUnrecorded
    }

    private func tick() {
        let now = Date().timeIntervalSince1970
        var appsToAutoReturn: [String] = []
        stateLock.lock()
        let beforeCount = leases.count
        let expired = pruneExpiredLocked()
        let snapshot = Array(leases.values)
        let isMuted = muted
        let allModes = popupAllModes
        let tempHidden = now < hideUntil

        for (app, holds) in appHolds {
            let alive = holds.filter { $0.value > now }
            if alive.isEmpty {
                appHolds.removeValue(forKey: app)
                if pendingReturns[app] == nil {
                    pendingReturns[app] = now + 2.0
                }
            } else if alive.count != holds.count {
                appHolds[app] = alive
            }
        }
        for (app, dueAt) in pendingReturns {
            if now >= dueAt && (appHolds[app]?.isEmpty ?? true) {
                appsToAutoReturn.append(app)
            }
        }
        for app in appsToAutoReturn {
            pendingReturns.removeValue(forKey: app)
        }
        let shouldAutoReturn = autoParkEnabled && autoReturnEnabled
        stateLock.unlock()

        if shouldAutoReturn && !appsToAutoReturn.isEmpty {
            let vdb = vdisplayManager.activeDisplayBounds()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                for app in appsToAutoReturn {
                    _ = self.windowManager.restoreAppFromVirtualDisplay(appName: app, vdBounds: vdb, forceUnpin: false)
                }
            }
        }

        if now - lastFenceCheckAt >= 0.8,
           let vdb = vdisplayManager.activeDisplayBounds(),
           !windowManager.pinnedAppNames().isEmpty {
            lastFenceCheckAt = now
            fenceQueue.async { [weak self] in
                _ = self?.windowManager.enforcePinnedAppsOnVirtualDisplay(vdBounds: vdb)
            }
        }

        for ex in expired {
            historyStore.append(from: ex, status: "expired")
        }
        if !expired.isEmpty {
            historyWindowController.reloadIfVisible()
        }

        if beforeCount > 0 || !snapshot.isEmpty || tempHidden {
            updateUI(snapshot: snapshot, muted: isMuted, popupAll: allModes, tempHidden: tempHidden)
        }
    }

    private func triggerUIRefresh(reloadHistory: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let now = Date().timeIntervalSince1970
            self.stateLock.lock()
            let expired = self.pruneExpiredLocked()
            let snapshot = Array(self.leases.values)
            let isMuted = self.muted
            let allModes = self.popupAllModes
            let tempHidden = now < self.hideUntil
            self.stateLock.unlock()

            for ex in expired {
                self.historyStore.append(from: ex, status: "expired")
            }
            if reloadHistory || !expired.isEmpty {
                self.historyWindowController.reloadIfVisible()
            }
            self.updateUI(snapshot: snapshot, muted: isMuted, popupAll: allModes, tempHidden: tempHidden)
        }
    }

    private func updateStatusBarUI() {
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        let snapshot = Array(leases.values)
        let isMuted = muted
        let allModes = popupAllModes
        let tempHidden = now < hideUntil
        stateLock.unlock()
        updateUI(snapshot: snapshot, muted: isMuted, popupAll: allModes, tempHidden: tempHidden)
    }

    private func makeStarIcon(color: NSColor?, muted: Bool) -> NSImage? {
        guard let base = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Agent Wing") else { return nil }
        // Fixed pointSize/weight and fixed 18x18 canvas prevent menu bar icon width changes or neighbor shifting.
        let baseCfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let configured: NSImage
        let isTemplate: Bool
        if let glowColor = color {
            let colorCfg = baseCfg.applying(NSImage.SymbolConfiguration(paletteColors: [glowColor, glowColor]))
            configured = base.withSymbolConfiguration(colorCfg) ?? base
            isTemplate = false
        } else {
            configured = base.withSymbolConfiguration(baseCfg) ?? base
            isTemplate = true
        }
        let canvasSize = NSSize(width: 18, height: 18)
        let fixed = NSImage(size: canvasSize, flipped: false) { rect in
            let symSize = configured.size
            let drawW = min(rect.width, symSize.width)
            let drawH = min(rect.height, symSize.height)
            let drawRect = NSRect(
                x: round((rect.width - drawW) / 2.0 * 2.0) / 2.0,
                y: round((rect.height - drawH) / 2.0 * 2.0) / 2.0,
                width: drawW,
                height: drawH
            )
            configured.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
        fixed.isTemplate = isTemplate
        return fixed
    }

    private func updateUI(snapshot: [TaskLease], muted: Bool, popupAll: Bool, tempHidden: Bool) {
        let sorted = snapshot.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.updatedAt > $1.updatedAt
        }
        let popupCandidates = popupAll ? sorted : sorted.filter { $0.mode == .foreground }

        let anchorFrame = statusItem?.button?.window?.frame
        hudController.update(visibleLeases: popupCandidates, muted: muted, temporarilyHidden: tempHidden, anchorFrame: anchorFrame)

        guard let btn = statusItem?.button else { return }
        if let primary = sorted.first {
            let starColor: NSColor
            switch primary.mode {
            case .foreground: starColor = NSColor(srgbRed: 0.98, green: 0.20, blue: 0.38, alpha: 1.0)
            case .vdisplay: starColor = NSColor(srgbRed: 0.16, green: 0.66, blue: 1.0, alpha: 1.0)
            case .background: starColor = NSColor(srgbRed: 0.14, green: 0.84, blue: 0.76, alpha: 1.0)
            }
            btn.image = makeStarIcon(color: starColor, muted: muted)
            btn.contentTintColor = starColor
            btn.title = ""
            let appLabel = primary.targetApp.isEmpty ? L("Desktop", "电脑") : primary.targetApp
            let muteTag = muted ? L(" (HUD Hidden)", "（已隐藏浮窗）") : ""
            btn.toolTip = "[\(primary.mode.displayLabel)] \(appLabel): \(primary.title)\(muteTag)"
        } else {
            btn.image = makeStarIcon(color: nil, muted: muted)
            btn.contentTintColor = nil
            btn.title = ""
            btn.toolTip = muted
                ? L("Agent Wing (HUD Hidden)", "代理之翼（仅菜单栏变色）")
                : L("Agent Wing (Idle)", "代理之翼（空闲）")
        }
    }

    private func applyLanguageChange(_ lang: AppLanguage) {
        LocalizationManager.shared.setLanguage(lang)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.installMainMenu()
            self.updateStatusBarUI()
            self.settingsWindowController.rebuildForLanguageChange()
            self.historyWindowController.rebuildForLanguageChange()
            self.previewController.rebuildForLanguageChange()
        }
    }

    // MARK: - Native Stage Actions

    private func performStageOn() -> [String: Any] {
        var displayInfo: [String: Any]? = nil
        var vdb: CGRect? = nil
        if Thread.isMainThread {
            displayInfo = vdisplayManager.create()
            vdb = vdisplayManager.activeDisplayBounds()
        } else {
            DispatchQueue.main.sync {
                displayInfo = self.vdisplayManager.create()
                vdb = self.vdisplayManager.activeDisplayBounds()
            }
        }
        guard let info = displayInfo, let bounds = vdb else {
            return ["ok": false, "error": "Failed to create 2x HiDPI virtual display"]
        }
        windowManager.setStageActive(true)
        return ["ok": true, "stage_active": true, "display": info, "standby_chrome": ["ok": true, "mode": "on_demand"]]
    }

    private func performStageOff() -> [String: Any] {
        var vdb: CGRect? = nil
        if Thread.isMainThread {
            previewController.closePreview()
            vdb = vdisplayManager.activeDisplayBounds()
        } else {
            DispatchQueue.main.sync {
                self.previewController.closePreview()
                vdb = self.vdisplayManager.activeDisplayBounds()
            }
        }
        let restored = windowManager.restoreAllWindowsFromVirtualDisplay(vdBounds: vdb)
        windowManager.setStageActive(false)
        stateLock.lock()
        appHolds.removeAll()
        pendingReturns.removeAll()
        stateLock.unlock()
        var removed = false
        if Thread.isMainThread {
            removed = vdisplayManager.remove()
        } else {
            DispatchQueue.main.sync {
                removed = self.vdisplayManager.remove()
            }
        }
        return ["ok": true, "stage_active": false, "restored_windows": restored, "removed_display": removed]
    }

    private func ensureVirtualDisplayReadyBounds() -> CGRect? {
        var createdNow = false
        var vdb: CGRect? = nil
        DispatchQueue.main.sync { [weak self] in
            guard let self = self else { return }
            if self.vdisplayManager.activeDisplayID == nil {
                if self.vdisplayManager.create() != nil {
                    createdNow = true
                }
            }
            if self.vdisplayManager.activeDisplayID != nil {
                if !self.windowManager.isStageActive {
                    self.windowManager.setStageActive(true)
                }
                vdb = self.vdisplayManager.activeDisplayBounds()
            }
        }
        if createdNow || vdb == nil {
            for _ in 0..<6 {
                Thread.sleep(forTimeInterval: 0.15)
                DispatchQueue.main.sync { [weak self] in
                    vdb = self?.vdisplayManager.activeDisplayBounds()
                }
                if vdb != nil { break }
            }
        }
        return vdb
    }

    // MARK: - Local HTTP API

    private func handleHTTP(method: String, path: String, body: Data) -> (Int, Data) {
        if method == "GET" && path == "/health" {
            stateLock.lock()
            let count = leases.count
            let isMuted = muted
            let allModes = popupAllModes
            let excl = excludeFromCapture
            let op = hudOpacity
            let autoOn = autoParkEnabled
            let autoRet = autoReturnEnabled
            stateLock.unlock()
            return (200, jsonBytes([
                "ok": true,
                "app": appBrandName,
                "language": LocalizationManager.shared.language.rawValue,
                "version": APP_VERSION,
                "update_date": UpdateManager.shared.buildDate,
                "build_commit": UpdateManager.shared.buildCommit,
                "port": Int(listenPort),
                "pid": ProcessInfo.processInfo.processIdentifier,
                "active": count,
                "muted": isMuted,
                "popup_all": allModes,
                "remote_visible": !excl,
                "hud_opacity": op,
                "auto_park_enabled": autoOn,
                "auto_return_enabled": autoRet,
                "stage_active": windowManager.isStageActive,
                "standby_chrome_window_id": windowManager.standbyChromeWindowID as Any,
                "mouse_fence_active": mouseFence.isActive,
                "accessibility_trusted": AXIsProcessTrusted(),
                "menu_bar_hidden_by_system": isMenuBarIconHiddenBySystem(),
                "history_count": historyStore.count(),
            ]))
        }

        if method == "GET" && path == "/status" {
            stateLock.lock()
            let expired = pruneExpiredLocked()
            let list = Array(leases.values).sorted { $0.startedAt < $1.startedAt }
            let isMuted = muted
            let allModes = popupAllModes
            let excl = excludeFromCapture
            let op = hudOpacity
            stateLock.unlock()
            for ex in expired { historyStore.append(from: ex, status: "expired") }
            let leasesData = (try? JSONEncoder().encode(list)) ?? Data("[]".utf8)
            let leasesObj = (try? JSONSerialization.jsonObject(with: leasesData)) ?? []
            return (200, jsonBytes([
                "ok": true,
                "muted": isMuted,
                "popup_all": allModes,
                "remote_visible": !excl,
                "hud_opacity": op,
                "stage_active": windowManager.isStageActive,
                "history_count": historyStore.count(),
                "leases": leasesObj,
            ]))
        }

        if method == "GET" && path == "/history" {
            let list = historyStore.list(limit: 200)
            let data = (try? JSONEncoder().encode(list)) ?? Data("[]".utf8)
            let obj = (try? JSONSerialization.jsonObject(with: data)) ?? []
            return (200, jsonBytes(["ok": true, "count": list.count, "path": historyStore.path, "history": obj]))
        }

        if method == "POST" && path == "/history/open" {
            DispatchQueue.main.async { [weak self] in self?.historyWindowController.showWindow() }
            return (200, jsonBytes(["ok": true]))
        }

        if method == "POST" && path == "/settings/open" {
            DispatchQueue.main.async { [weak self] in self?.settingsWindowController.showWindow() }
            return (200, jsonBytes(["ok": true]))
        }

        if method == "POST" && path == "/update/check" {
            let res = UpdateManager.shared.checkForUpdatesSync()
            return (200, jsonBytes([
                "ok": res.ok,
                "fetch_ok": res.fetchOK,
                "local_sha": res.localSHA,
                "remote_sha": res.remoteSHA,
                "build_sha": res.buildSHA,
                "behind": res.behind,
                "ahead": res.ahead,
                "dirty": res.dirty,
                "needs_update": res.needsUpdate,
                "remote_subject": res.remoteSubject,
                "error": res.error as Any,
            ]))
        }

        if method == "POST" && path == "/update/run" {
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let force = (obj["force"] as? Bool) ?? true
            let res = UpdateManager.shared.triggerOneClickUpdate(force: force)
            return (res.ok ? 200 : 500, jsonBytes(["ok": res.ok, "message": res.message]))
        }

        if method == "POST" && path == "/language" {
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let raw = obj["language"] as? String,
               let parsed = AppLanguage(rawValue: raw.lowercased()) {
                applyLanguageChange(parsed)
                return (200, jsonBytes(["ok": true, "language": parsed.rawValue, "brand": appBrandName]))
            }
            return (400, jsonBytes(["ok": false, "error": "language must be auto, en, or zh"]))
        }

        if method == "POST" && path == "/history/clear" {
            historyStore.clear()
            DispatchQueue.main.async { [weak self] in self?.historyWindowController.reloadIfVisible() }
            return (200, jsonBytes(["ok": true]))
        }

        if method == "GET" && path == "/vdisplay/info" {
            var res: [String: Any]? = nil
            DispatchQueue.main.sync { [weak self] in res = self?.vdisplayManager.info() }
            let mainB = CGDisplayBounds(CGMainDisplayID())
            let mainInfo: [String: Double] = [
                "x": Double(mainB.origin.x),
                "y": Double(mainB.origin.y),
                "width": Double(mainB.size.width),
                "height": Double(mainB.size.height),
            ]
            if let info = res {
                return (200, jsonBytes([
                    "ok": true,
                    "active": true,
                    "stage_active": windowManager.isStageActive,
                    "standby_chrome_window_id": windowManager.standbyChromeWindowID as Any,
                    "mouse_fence_active": mouseFence.isActive,
                    "pinned_apps": windowManager.pinnedAppNames(),
                    "main_display": mainInfo,
                    "display": info,
                ]))
            }
            return (200, jsonBytes([
                "ok": true,
                "active": false,
                "stage_active": windowManager.isStageActive,
                "pinned_apps": windowManager.pinnedAppNames(),
                "main_display": mainInfo,
            ]))
        }

        if method == "POST" && path == "/vdisplay/create" {
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let w = (obj["width"] as? NSNumber)?.intValue
            let h = (obj["height"] as? NSNumber)?.intValue
            var res: [String: Any]? = nil
            DispatchQueue.main.sync { [weak self] in res = self?.vdisplayManager.create(width: w, height: h) }
            if let info = res {
                return (200, jsonBytes(["ok": true, "display": info]))
            }
            return (500, jsonBytes(["ok": false, "error": "Failed to create 2x HiDPI virtual display"]))
        }

        if method == "POST" && path == "/vdisplay/remove" {
            var removed = false
            DispatchQueue.main.sync { [weak self] in
                self?.previewController.closePreview()
                removed = self?.vdisplayManager.remove() ?? false
            }
            return (200, jsonBytes(["ok": true, "removed": removed]))
        }

        if method == "POST" && path == "/vdisplay/stage-on" {
            return (200, jsonBytes(performStageOn()))
        }

        if method == "POST" && path == "/vdisplay/stage-off" {
            return (200, jsonBytes(performStageOff()))
        }

        if method == "POST" && path == "/vdisplay/ensure-chrome" {
            guard let bounds = ensureVirtualDisplayReadyBounds() else {
                return (500, jsonBytes(["ok": false, "error": "Virtual display unavailable"]))
            }
            let res = windowManager.ensureStandbyChromeWindow(vdBounds: bounds)
            return (200, jsonBytes(res))
        }

        if method == "POST" && path == "/vdisplay/open-url" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let urlStr = obj["url"] as? String, !urlStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing url"]))
            }
            guard let bounds = ensureVirtualDisplayReadyBounds() else {
                return (500, jsonBytes(["ok": false, "error": "Virtual display unavailable"]))
            }
            let res = windowManager.openURLInStandbyChrome(url: urlStr.trimmingCharacters(in: .whitespacesAndNewlines), vdBounds: bounds)
            let code = (res["ok"] as? Bool) == true ? 200 : 500
            return (code, jsonBytes(res))
        }

        if method == "POST" && path == "/vdisplay/close-tab" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let tabID = (obj["tab_id"] as? NSNumber)?.intValue else {
                return (400, jsonBytes(["ok": false, "error": "missing tab_id"]))
            }
            let res = windowManager.closeTabInStandbyChrome(tabID: tabID)
            let code = (res["ok"] as? Bool) == true ? 200 : 500
            return (code, jsonBytes(res))
        }

        if method == "POST" && path == "/vdisplay/preview" {
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let action = (obj["action"] as? String) ?? "toggle"
            var visible = false
            DispatchQueue.main.sync { [weak self] in
                guard let self = self else { return }
                switch action {
                case "open": self.previewController.openPreview()
                case "close": self.previewController.closePreview()
                default: self.previewController.toggle()
                }
                visible = self.previewController.isVisible
            }
            return (200, jsonBytes(["ok": true, "visible": visible]))
        }

        if method == "GET" && path == "/vdisplay/windows" {
            var listOut: [[String: Any]] = []
            DispatchQueue.main.sync { [weak self] in
                guard let self = self, let b = self.vdisplayManager.activeDisplayBounds() else { return }
                let wins = self.windowManager.scanWindowsOnDisplay(bounds: b)
                listOut = wins.map { w in
                    [
                        "pid": Int(w.pid),
                        "window_id": w.windowID,
                        "app_name": w.appName,
                        "title": w.title,
                        "bounds": [
                            "x": Double(w.bounds.origin.x),
                            "y": Double(w.bounds.origin.y),
                            "width": Double(w.bounds.size.width),
                            "height": Double(w.bounds.size.height),
                        ],
                    ]
                }
            }
            return (200, jsonBytes(["ok": true, "count": listOut.count, "windows": listOut]))
        }

        if method == "POST" && path == "/vdisplay/move-app" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let appName = obj["app"] as? String, !appName.isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing app"]))
            }
            let pin = (obj["pin"] as? Bool) ?? true
            guard let bounds = ensureVirtualDisplayReadyBounds() else {
                return (500, jsonBytes(["ok": false, "error": "Virtual display unavailable"]))
            }
            let r = windowManager.moveAppToVirtualDisplay(appName: appName, vdBounds: bounds, pin: pin)
            return (200, jsonBytes(["ok": r.ok, "app": appName, "moved": r.moved, "pinned": pin, "error": r.error as Any]))
        }

        if method == "POST" && path == "/vdisplay/restore-app" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let appName = obj["app"] as? String, !appName.isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing app"]))
            }
            let forceUnpin = (obj["unpin"] as? Bool) ?? true
            var vdb: CGRect? = nil
            DispatchQueue.main.sync { [weak self] in vdb = self?.vdisplayManager.activeDisplayBounds() }
            let r = windowManager.restoreAppFromVirtualDisplay(appName: appName, vdBounds: vdb, forceUnpin: forceUnpin)
            return (200, jsonBytes(["ok": r.ok, "app": appName, "restored": r.restored]))
        }

        if method == "POST" && path == "/vdisplay/move-window" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let pid = (obj["pid"] as? NSNumber)?.int32Value else {
                return (400, jsonBytes(["ok": false, "error": "missing pid"]))
            }
            let wid = (obj["window_id"] as? NSNumber)?.intValue
            let appName = (obj["app"] as? String) ?? ""
            guard let bounds = ensureVirtualDisplayReadyBounds() else {
                return (500, jsonBytes(["ok": false, "error": "Virtual display unavailable"]))
            }
            let r = windowManager.moveWindowToVirtualDisplay(pid: pid, windowID: wid, appName: appName, vdBounds: bounds)
            return (200, jsonBytes(["ok": r.ok, "moved": r.moved, "error": r.error as Any]))
        }

        if method == "POST" && path == "/vdisplay/restore-window" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let pid = (obj["pid"] as? NSNumber)?.int32Value else {
                return (400, jsonBytes(["ok": false, "error": "missing pid"]))
            }
            let wid = (obj["window_id"] as? NSNumber)?.intValue
            let appName = (obj["app"] as? String) ?? ""
            var vdb: CGRect? = nil
            DispatchQueue.main.sync { [weak self] in vdb = self?.vdisplayManager.activeDisplayBounds() }
            let r = windowManager.restoreWindowFromVirtualDisplay(pid: pid, windowID: wid, appName: appName, vdBounds: vdb)
            return (200, jsonBytes(["ok": r.ok, "restored": r.restored]))
        }

        if method == "GET" && path == "/vdisplay/auto-config" {
            stateLock.lock()
            let en = autoParkEnabled
            let ret = autoReturnEnabled
            let heldApps = Array(appHolds.keys)
            let pending = Array(pendingReturns.keys)
            stateLock.unlock()
            return (200, jsonBytes(["ok": true, "enabled": en, "auto_return_enabled": ret, "held_apps": heldApps, "pending_returns": pending]))
        }

        if method == "POST" && path == "/vdisplay/auto-config" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                return (400, jsonBytes(["ok": false, "error": "invalid json"]))
            }
            let newPark = obj["enabled"] as? Bool
            let newRet = obj["auto_return_enabled"] as? Bool
            if newPark == nil && newRet == nil {
                return (400, jsonBytes(["ok": false, "error": "missing enabled or auto_return_enabled boolean"]))
            }
            stateLock.lock()
            if let p = newPark { autoParkEnabled = p }
            if let r = newRet {
                autoReturnEnabled = r
                if !r { pendingReturns.removeAll() }
            }
            let curPark = autoParkEnabled
            let curRet = autoReturnEnabled
            stateLock.unlock()
            DispatchQueue.main.async {
                if let p = newPark { UserDefaults.standard.set(p, forKey: "autoParkEnabled") }
                if let r = newRet { UserDefaults.standard.set(r, forKey: "autoReturnEnabled") }
                self.settingsWindowController.syncIfVisible()
            }
            return (200, jsonBytes(["ok": true, "enabled": curPark, "auto_return_enabled": curRet]))
        }

        if method == "POST" && path == "/vdisplay/app-hold" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let appName = obj["app"] as? String, !appName.isEmpty,
                  let holdId = obj["id"] as? String, !holdId.isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing app or id"]))
            }
            let ttl = min(1800.0, max(5.0, (obj["ttl_sec"] as? NSNumber)?.doubleValue ?? 60.0))
            let autoMove = (obj["auto_move"] as? Bool) ?? true
            let shouldPin = (obj["pin"] as? Bool) ?? (appName.caseInsensitiveCompare("Gemini") == .orderedSame)
            let now = Date().timeIntervalSince1970
            stateLock.lock()
            var map = appHolds[appName] ?? [:]
            map[holdId] = now + ttl
            appHolds[appName] = map
            pendingReturns.removeValue(forKey: appName)
            let activeCount = map.count
            let en = autoParkEnabled
            stateLock.unlock()

            var parked = false
            if en && autoMove && appName.caseInsensitiveCompare("Google Chrome") != .orderedSame {
                if let bounds = ensureVirtualDisplayReadyBounds() {
                    let r = windowManager.moveAppToVirtualDisplay(appName: appName, vdBounds: bounds, pin: shouldPin)
                    parked = r.ok
                }
            }
            return (200, jsonBytes([
                "ok": true,
                "app": appName,
                "active_holds": activeCount,
                "auto_park_enabled": en,
                "parked": parked,
            ]))
        }

        if method == "POST" && path == "/vdisplay/app-release" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let appName = obj["app"] as? String, !appName.isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing app"]))
            }
            let holdId = (obj["id"] as? String) ?? ""
            let grace = min(120.0, max(0.0, (obj["grace_sec"] as? NSNumber)?.doubleValue ?? 10.0))
            let clearAll = (obj["clear_all"] as? Bool) ?? false
            let now = Date().timeIntervalSince1970
            stateLock.lock()
            if clearAll {
                appHolds.removeValue(forKey: appName)
                pendingReturns.removeValue(forKey: appName)
            } else {
                var map = appHolds[appName] ?? [:]
                if !holdId.isEmpty { map.removeValue(forKey: holdId) }
                let alive = map.filter { $0.value > now }
                if alive.isEmpty {
                    appHolds.removeValue(forKey: appName)
                    if grace > 0 {
                        pendingReturns[appName] = now + grace
                    } else {
                        pendingReturns[appName] = now
                    }
                } else {
                    appHolds[appName] = alive
                }
            }
            let remaining = appHolds[appName]?.count ?? 0
            stateLock.unlock()
            return (200, jsonBytes(["ok": true, "app": appName, "remaining_holds": remaining]))
        }

        if method == "POST" && path == "/hide-for-capture" {
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let ms = min(5000.0, max(100.0, (obj["duration_ms"] as? NSNumber)?.doubleValue ?? 800.0))
            stateLock.lock()
            hideUntil = Date().timeIntervalSince1970 + ms / 1000.0
            stateLock.unlock()
            DispatchQueue.main.sync { [weak self] in self?.updateStatusBarUI() }
            return (200, jsonBytes(["ok": true, "hidden_ms": ms]))
        }

        if method == "POST" && path == "/clear" {
            stateLock.lock()
            leases.removeAll()
            stateLock.unlock()
            triggerUIRefresh()
            return (200, jsonBytes(["ok": true]))
        }

        if method == "POST" && path == "/mute" {
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let m = obj["muted"] as? Bool {
                stateLock.lock()
                muted = m
                stateLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    UserDefaults.standard.set(m, forKey: "hudMuted")
                    self?.settingsWindowController.syncIfVisible()
                }
                triggerUIRefresh()
                return (200, jsonBytes(["ok": true, "muted": m]))
            }
            return (400, jsonBytes(["ok": false, "error": "missing muted bool"]))
        }

        if method == "POST" && path == "/opacity" {
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let raw = (obj["opacity"] as? NSNumber)?.doubleValue {
                let normalized = raw > 1.0 ? raw / 100.0 : raw
                let clamped = min(1.0, max(0.15, normalized))
                let preview = (obj["preview"] as? Bool) ?? false
                stateLock.lock()
                hudOpacity = clamped
                stateLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    UserDefaults.standard.set(clamped, forKey: "hudOpacity")
                    self.hudController.setOpacity(clamped)
                    if preview {
                        self.hudController.showOpacityPreview(anchorFrame: self.statusItem?.button?.window?.frame)
                    }
                }
                return (200, jsonBytes(["ok": true, "hud_opacity": clamped]))
            }
            return (400, jsonBytes(["ok": false, "error": "missing opacity number"]))
        }

        if method == "POST" && path == "/lease/start" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let id = obj["id"] as? String, !id.isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing id"]))
            }
            let now = Date().timeIntervalSince1970
            let title = (obj["title"] as? String) ?? L("Agent task running", "正在执行 Agent 任务")
            let detail = (obj["detail"] as? String) ?? ""
            let source = (obj["source"] as? String) ?? "Agent"
            let targetApp = (obj["target_app"] as? String) ?? ""
            let origin = (obj["origin"] as? String) ?? source
            let modeStr = (obj["mode"] as? String) ?? "foreground"
            let mode = LeaseMode(rawValue: modeStr) ?? .foreground
            let rawEst = (obj["est_sec"] as? NSNumber)?.doubleValue ?? 0.0
            let estSec: Double
            if mode == .foreground {
                estSec = historyStore.estimateForegroundDuration(targetApp: targetApp, title: title, callerEst: rawEst)
            } else {
                estSec = 0.0
            }
            let ttlSec = min(600.0, max(10.0, (obj["ttl_sec"] as? NSNumber)?.doubleValue ?? max(estSec + 25.0, 35.0)))
            let step = (obj["step"] as? NSNumber)?.intValue
            let totalSteps = (obj["total_steps"] as? NSNumber)?.intValue

            let lease = TaskLease(
                id: id,
                title: title,
                detail: detail,
                source: source,
                targetApp: targetApp,
                origin: origin,
                mode: mode,
                startedAt: now,
                updatedAt: now,
                estSec: estSec,
                ttlSec: ttlSec,
                step: step,
                totalSteps: totalSteps,
                endedAt: nil,
                recordedInHistory: false
            )
            stateLock.lock()
            leases[id] = lease
            stateLock.unlock()
            triggerUIRefresh()
            return (200, jsonBytes(["ok": true, "id": id]))
        }

        if method == "POST" && path == "/lease/update" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let id = obj["id"] as? String, !id.isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing id"]))
            }
            let now = Date().timeIntervalSince1970
            stateLock.lock()
            if var existing = leases[id] {
                if let t = obj["title"] as? String { existing.title = t }
                if let d = obj["detail"] as? String { existing.detail = d }
                if let a = obj["target_app"] as? String { existing.targetApp = a }
                if let o = obj["origin"] as? String { existing.origin = o }
                if let m = obj["mode"] as? String, let lm = LeaseMode(rawValue: m) {
                    let prevMode = existing.mode
                    existing.mode = lm
                    if lm != .foreground {
                        existing.estSec = 0.0
                    } else if prevMode != .foreground {
                        let reqEst = (obj["est_sec"] as? NSNumber)?.doubleValue ?? existing.estSec
                        existing.startedAt = now
                        existing.estSec = historyStore.estimateForegroundDuration(targetApp: existing.targetApp, title: existing.title, callerEst: reqEst)
                    }
                }
                if let e = (obj["est_sec"] as? NSNumber)?.doubleValue {
                    existing.estSec = (existing.mode == .foreground) ? e : 0.0
                }
                if let ttl = (obj["ttl_sec"] as? NSNumber)?.doubleValue { existing.ttlSec = min(600.0, max(10.0, ttl)) }
                if let s = (obj["step"] as? NSNumber)?.intValue { existing.step = s }
                if let ts = (obj["total_steps"] as? NSNumber)?.intValue { existing.totalSteps = ts }
                existing.updatedAt = now
                leases[id] = existing
                stateLock.unlock()
                triggerUIRefresh()
                return (200, jsonBytes(["ok": true, "id": id]))
            }
            stateLock.unlock()
            return (404, jsonBytes(["ok": false, "error": "lease not found"]))
        }

        if method == "POST" && path == "/lease/end" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let id = obj["id"] as? String, !id.isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing id"]))
            }
            let now = Date().timeIntervalSince1970
            var toRecord: TaskLease? = nil
            stateLock.lock()
            if var existing = leases.removeValue(forKey: id) {
                existing.endedAt = now
                existing.updatedAt = now
                if existing.recordedInHistory != true {
                    existing.recordedInHistory = true
                    toRecord = existing
                }
            }
            stateLock.unlock()
            if let rec = toRecord {
                historyStore.append(from: rec, status: "done")
            }
            triggerUIRefresh(reloadHistory: toRecord != nil)
            return (200, jsonBytes(["ok": true, "id": id]))
        }

        return (404, jsonBytes(["ok": false, "error": "not found"]))
    }

    private func jsonBytes(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    // MARK: - Menu Bar Dropdown

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        stateLock.lock()
        let expired = pruneExpiredLocked()
        let list = Array(leases.values).sorted { $0.startedAt < $1.startedAt }
        let isMuted = muted
        let allModes = popupAllModes
        let excl = excludeFromCapture
        let curOp = hudOpacity
        let autoParkOn = autoParkEnabled
        stateLock.unlock()

        for ex in expired { historyStore.append(from: ex, status: "expired") }

        let fgCount = list.filter { $0.mode == .foreground }.count
        let vdCount = list.filter { $0.mode == .vdisplay }.count
        let bgCount = list.filter { $0.mode == .background }.count

        let statusLine: String
        if fgCount > 0 {
            statusLine = L("Active on Main (\(fgCount))", "主屏运行中（\(fgCount)）")
        } else if vdCount > 0 {
            statusLine = L("Active on Wing (\(vdCount))", "副屏运行中（\(vdCount)）")
        } else if bgCount > 0 {
            statusLine = L("Background (\(bgCount))", "后台运行中（\(bgCount)）")
        } else {
            statusLine = L("Agent Wing · Idle", "代理之翼 · 空闲")
        }
        let headerItem = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        if !list.isEmpty {
            menu.addItem(NSMenuItem.separator())
            for item in list {
                let appPart = item.targetApp.isEmpty ? "" : "[\(item.targetApp)] "
                let timeStr: String
                if item.mode == .foreground && item.estSec > 0 && item.remainingSec > 0 {
                    let rem = Int(ceil(item.remainingSec))
                    timeStr = L("\(rem)s left", "剩 \(rem)s")
                } else {
                    timeStr = L("\(Int(item.elapsedSec))s", "已用 \(Int(item.elapsedSec))s")
                }
                let stepStr = (item.step != nil && item.totalSteps != nil) ? " (\(item.step!)/\(item.totalSteps!))" : ""
                let mi = NSMenuItem(title: "\(appPart)\(item.title)\(stepStr) · \(timeStr)", action: nil, keyEquivalent: "")
                mi.isEnabled = false
                menu.addItem(mi)
            }
        }

        menu.addItem(NSMenuItem.separator())

        let histCount = historyStore.count()
        let openHistItem = NSMenuItem(
            title: L("Activity Log… (\(histCount))", "操作记录…（\(histCount)）"),
            action: #selector(openHistoryWindow),
            keyEquivalent: "h"
        )
        openHistItem.target = self
        menu.addItem(openHistItem)

        let recentItem = NSMenuItem(title: L("Recent", "最近记录"), action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        let recentList = historyStore.list(limit: 10)
        if recentList.isEmpty {
            let emptyMi = NSMenuItem(title: L("No records yet", "暂无记录"), action: nil, keyEquivalent: "")
            emptyMi.isEnabled = false
            recentMenu.addItem(emptyMi)
        } else {
            for e in recentList {
                let t = shortTimeFormatter.string(from: Date(timeIntervalSince1970: e.startedAt))
                let durStr = String(format: "%.1fs", e.elapsedSec)
                let mi = NSMenuItem(title: "\(t) [\(e.resolvedApp)] \(e.title) (\(durStr))", action: #selector(openHistoryWindow), keyEquivalent: "")
                mi.target = self
                recentMenu.addItem(mi)
            }
        }
        recentItem.submenu = recentMenu
        menu.addItem(recentItem)

        menu.addItem(NSMenuItem.separator())

        let allPopupItem = NSMenuItem(
            title: L("Show HUD for All Modes", "显示所有模式（含副屏与后台）"),
            action: #selector(togglePopupAll),
            keyEquivalent: ""
        )
        allPopupItem.target = self
        allPopupItem.state = allModes ? .on : .off
        menu.addItem(allPopupItem)

        let muteItem = NSMenuItem(
            title: L("Hide Floating HUD (Menu Bar Only)", "隐藏浮窗（仅菜单栏变色）"),
            action: #selector(toggleMute),
            keyEquivalent: ""
        )
        muteItem.target = self
        muteItem.state = isMuted ? .on : .off
        menu.addItem(muteItem)

        let sliderContainer = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 46))
        let opTitle = NSTextField(labelWithString: L(
            "HUD Opacity: \(Int(round(curOp * 100)))%",
            "浮窗透明度：\(Int(round(curOp * 100)))%"
        ))
        opTitle.frame = NSRect(x: 18, y: 24, width: 224, height: 16)
        opTitle.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        opTitle.textColor = .labelColor
        self.opacityValueLabel = opTitle

        let slider = NSSlider(value: curOp, minValue: 0.15, maxValue: 1.0, target: self, action: #selector(onOpacitySliderChanged(_:)))
        slider.frame = NSRect(x: 18, y: 3, width: 224, height: 20)
        slider.isContinuous = true
        sliderContainer.addSubview(opTitle)
        sliderContainer.addSubview(slider)
        let sliderItem = NSMenuItem()
        sliderItem.view = sliderContainer
        menu.addItem(sliderItem)

        let opPresetsItem = NSMenuItem(title: L("Opacity Presets", "透明度预设"), action: nil, keyEquivalent: "")
        let opPresetsMenu = NSMenu()
        let presets: [(String, Int)] = [
            (L("15% · Minimal", "15% · 极透"), 15),
            (L("35% · Light", "35% · 轻透"), 35),
            (L("55% · Medium", "55% · 适中"), 55),
            (L("72% · Frosted (Default)", "72% · 深磨砂（默认）"), 72),
            (L("95% · Solid", "95% · 实色"), 95),
        ]
        for (label, pct) in presets {
            let pmi = NSMenuItem(title: label, action: #selector(onSelectOpacityPreset(_:)), keyEquivalent: "")
            pmi.target = self
            pmi.tag = pct
            pmi.state = abs(Int(round(curOp * 100)) - pct) <= 3 ? .on : .off
            opPresetsMenu.addItem(pmi)
        }
        opPresetsItem.submenu = opPresetsMenu
        menu.addItem(opPresetsItem)

        let exclItem = NSMenuItem(
            title: L("Hide During Screen Sharing", "共享屏幕时隐藏浮窗"),
            action: #selector(toggleExcludeCapture),
            keyEquivalent: ""
        )
        exclItem.target = self
        exclItem.state = excl ? .on : .off
        menu.addItem(exclItem)

        let clearItem = NSMenuItem(title: L("Clear Active Cards", "清空当前提示"), action: #selector(clearAll), keyEquivalent: "")
        clearItem.target = self
        clearItem.isEnabled = !list.isEmpty
        menu.addItem(clearItem)

        menu.addItem(NSMenuItem.separator())

        let previewOpen = previewController.isVisible
        let previewItem = NSMenuItem(
            title: previewOpen
                ? L("Close Virtual Display View", "关闭副屏画面")
                : L("Open Virtual Display View…", "打开副屏画面…"),
            action: #selector(toggleVDisplayPreview),
            keyEquivalent: "p"
        )
        previewItem.target = self
        previewItem.state = previewOpen ? .on : .off
        menu.addItem(previewItem)

        if let fa = NSWorkspace.shared.frontmostApplication,
           fa.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           let appName = fa.localizedName, !appName.isEmpty {
            cachedFrontApp = fa
            let moveFrontItem = NSMenuItem(
                title: L("Move \"\(appName)\" to Virtual Display", "把「\(appName)」移到副屏"),
                action: #selector(moveFrontmostAppToVDisplay),
                keyEquivalent: ""
            )
            moveFrontItem.target = self
            menu.addItem(moveFrontItem)
        } else {
            cachedFrontApp = nil
        }

        if let vdBounds = vdisplayManager.activeDisplayBounds() {
            cachedVDisplayWindows = windowManager.scanWindowsOnDisplay(bounds: vdBounds)
        } else {
            cachedVDisplayWindows = []
        }
        let vdWinsItem = NSMenuItem(
            title: L("Windows on Virtual Display (\(cachedVDisplayWindows.count))", "副屏里的窗口（\(cachedVDisplayWindows.count)）"),
            action: nil,
            keyEquivalent: ""
        )
        let vdWinsSub = NSMenu()
        if cachedVDisplayWindows.isEmpty {
            let emptyW = NSMenuItem(title: L("None", "暂无窗口"), action: nil, keyEquivalent: "")
            emptyW.isEnabled = false
            vdWinsSub.addItem(emptyW)
        } else {
            for (idx, w) in cachedVDisplayWindows.enumerated() {
                let shortTitle = w.title.isEmpty ? L("Window", "主窗口") : (w.title.count > 34 ? String(w.title.prefix(34)) + "…" : w.title)
                let mi = NSMenuItem(title: "\(w.appName) — \(shortTitle)", action: #selector(pullBackVDisplayWindow(_:)), keyEquivalent: "")
                mi.target = self
                mi.tag = idx
                vdWinsSub.addItem(mi)
            }
            vdWinsSub.addItem(NSMenuItem.separator())
            let pullAllSub = NSMenuItem(
                title: L("Pull All Back to Main Display", "全部拉回主屏"),
                action: #selector(pullBackAllVDisplayWindows),
                keyEquivalent: ""
            )
            pullAllSub.target = self
            vdWinsSub.addItem(pullAllSub)
        }
        vdWinsItem.submenu = vdWinsSub
        menu.addItem(vdWinsItem)

        let stageActive = windowManager.isStageActive
        let stageToggleItem = NSMenuItem(
            title: stageActive
                ? L("Virtual Display: On", "副屏待命：已开启")
                : L("Enable Virtual Display", "开启副屏待命"),
            action: #selector(toggleBackstage),
            keyEquivalent: "v"
        )
        stageToggleItem.target = self
        stageToggleItem.state = stageActive ? .on : .off
        menu.addItem(stageToggleItem)

        let autoParkItem = NSMenuItem(
            title: L("Auto-Move Apps When Controlled", "Agent 操控时自动移到副屏"),
            action: #selector(toggleAutoPark),
            keyEquivalent: ""
        )
        autoParkItem.target = self
        autoParkItem.state = autoParkOn ? .on : .off
        menu.addItem(autoParkItem)

        let ensureChromeItem = NSMenuItem(
            title: L("Ensure Standby Chrome Window", "确保副屏 Chrome 窗口就绪"),
            action: #selector(ensureChromeBackstage),
            keyEquivalent: ""
        )
        ensureChromeItem.target = self
        menu.addItem(ensureChromeItem)

        let restoreAllItem = NSMenuItem(
            title: L("Return All & Turn Off Display", "全部拉回主屏并关闭副屏"),
            action: #selector(stageOffAll),
            keyEquivalent: ""
        )
        restoreAllItem.target = self
        menu.addItem(restoreAllItem)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: L("Settings…", "设置…"), action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let demoItem = NSMenuItem(title: L("Test HUD (8s)", "测试浮窗（8 秒）"), action: #selector(runDemo), keyEquivalent: "")
        demoItem.target = self
        menu.addItem(demoItem)

        let quitItem = NSMenuItem(title: L("Quit Agent Wing", "退出代理之翼"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func openSettingsWindow() { settingsWindowController.showWindow() }

    @objc private func openHistoryWindow() { historyWindowController.showWindow() }

    @objc private func togglePopupAll() {
        stateLock.lock(); popupAllModes.toggle(); let val = popupAllModes; stateLock.unlock()
        UserDefaults.standard.set(val, forKey: "popupAllModes")
        settingsWindowController.syncIfVisible()
        triggerUIRefresh()
    }

    @objc private func toggleMute() {
        stateLock.lock(); muted.toggle(); let val = muted; stateLock.unlock()
        UserDefaults.standard.set(val, forKey: "hudMuted")
        settingsWindowController.syncIfVisible()
        triggerUIRefresh()
    }

    @objc private func onOpacitySliderChanged(_ sender: NSSlider) {
        let clamped = min(1.0, max(0.15, sender.doubleValue))
        stateLock.lock(); hudOpacity = clamped; stateLock.unlock()
        UserDefaults.standard.set(clamped, forKey: "hudOpacity")
        opacityValueLabel?.stringValue = L(
            "HUD Opacity: \(Int(round(clamped * 100)))%",
            "浮窗透明度：\(Int(round(clamped * 100)))%"
        )
        hudController.setOpacity(clamped)
        hudController.showOpacityPreview(anchorFrame: statusItem?.button?.window?.frame)
    }

    @objc private func onSelectOpacityPreset(_ sender: NSMenuItem) {
        let clamped = min(1.0, max(0.15, Double(sender.tag) / 100.0))
        stateLock.lock(); hudOpacity = clamped; stateLock.unlock()
        UserDefaults.standard.set(clamped, forKey: "hudOpacity")
        hudController.setOpacity(clamped)
        hudController.showOpacityPreview(anchorFrame: statusItem?.button?.window?.frame)
    }

    @objc private func toggleExcludeCapture() {
        stateLock.lock(); excludeFromCapture.toggle(); let val = excludeFromCapture; stateLock.unlock()
        UserDefaults.standard.set(val, forKey: "excludeFromCapture")
        settingsWindowController.syncIfVisible()
        hudController.setExcludeFromCapture(val)
    }

    @objc private func clearAll() {
        stateLock.lock(); leases.removeAll(); stateLock.unlock()
        triggerUIRefresh()
    }

    @objc private func toggleVDisplayPreview() { previewController.toggle() }

    @objc private func moveFrontmostAppToVDisplay() {
        guard let fa = cachedFrontApp else { return }
        let pid = fa.processIdentifier
        let name = fa.localizedName ?? ""
        if vdisplayManager.activeDisplayID == nil { _ = vdisplayManager.create() }
        guard let bounds = vdisplayManager.activeDisplayBounds() else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if name.caseInsensitiveCompare("Gemini") == .orderedSame {
                self?.windowManager.setAppPinned(name, pinned: true)
            }
            _ = self?.windowManager.moveWindowToVirtualDisplay(pid: pid, windowID: nil, appName: name, vdBounds: bounds)
        }
    }

    @objc private func pullBackVDisplayWindow(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0 && idx < cachedVDisplayWindows.count else { return }
        let w = cachedVDisplayWindows[idx]
        let vdb = vdisplayManager.activeDisplayBounds()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.windowManager.setAppPinned(w.appName, pinned: false, userInitiated: true)
            _ = self?.windowManager.restoreWindowFromVirtualDisplay(pid: w.pid, windowID: w.windowID, appName: w.appName, vdBounds: vdb)
        }
    }

    @objc private func pullBackAllVDisplayWindows() {
        let wins = cachedVDisplayWindows
        let vdb = vdisplayManager.activeDisplayBounds()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for w in wins {
                self?.windowManager.setAppPinned(w.appName, pinned: false, userInitiated: true)
                _ = self?.windowManager.restoreWindowFromVirtualDisplay(pid: w.pid, windowID: w.windowID, appName: w.appName, vdBounds: vdb)
            }
        }
    }

    @objc private func toggleBackstage() {
        let currentlyActive = windowManager.isStageActive
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            _ = currentlyActive ? self.performStageOff() : self.performStageOn()
        }
    }

    @objc private func toggleAutoPark() {
        stateLock.lock(); autoParkEnabled.toggle(); let val = autoParkEnabled; stateLock.unlock()
        UserDefaults.standard.set(val, forKey: "autoParkEnabled")
    }

    @objc private func ensureChromeBackstage() {
        if vdisplayManager.activeDisplayID == nil { _ = vdisplayManager.create() }
        guard let bounds = vdisplayManager.activeDisplayBounds() else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = self?.windowManager.ensureStandbyChromeWindow(vdBounds: bounds)
        }
    }

    @objc private func stageOffAll() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = self?.performStageOff()
        }
    }

    @objc private func runDemo() {
        let demoId = "demo-\(Int(Date().timeIntervalSince1970))"
        let now = Date().timeIntervalSince1970
        let lease = TaskLease(
            id: demoId,
            title: L("Reading API documentation", "查阅 API 文档"),
            detail: L("Opening reference pages", "打开文档页面"),
            source: L("Demo", "演示"),
            targetApp: "Google Chrome",
            origin: L("Built-in Test", "内置测试"),
            mode: .vdisplay,
            startedAt: now,
            updatedAt: now,
            estSec: 8.0,
            ttlSec: 30.0,
            step: 1,
            totalSteps: 3,
            endedAt: nil,
            recordedInHistory: false
        )
        stateLock.lock(); leases[demoId] = lease; stateLock.unlock()
        triggerUIRefresh()

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            if var cur = self.leases[demoId] {
                cur.step = 2
                cur.detail = L("Comparing response schemas", "核对接口返回字段")
                cur.updatedAt = Date().timeIntervalSince1970
                self.leases[demoId] = cur
            }
            self.stateLock.unlock()
            self.triggerUIRefresh()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.6) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            if var cur = self.leases[demoId] {
                cur.step = 3
                cur.detail = L("Writing summary notes", "写入整理笔记")
                cur.updatedAt = Date().timeIntervalSince1970
                self.leases[demoId] = cur
            }
            self.stateLock.unlock()
            self.triggerUIRefresh()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self = self else { return }
            let endTs = Date().timeIntervalSince1970
            var finished: TaskLease? = nil
            self.stateLock.lock()
            if var cur = self.leases.removeValue(forKey: demoId) {
                cur.endedAt = endTs
                cur.recordedInHistory = true
                finished = cur
            }
            self.stateLock.unlock()
            if let f = finished { self.historyStore.append(from: f, status: "done") }
            self.triggerUIRefresh(reloadHistory: true)
        }
    }

    @objc private func quitApp() { NSApp.terminate(nil) }
}

// MARK: - Main Entry

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
