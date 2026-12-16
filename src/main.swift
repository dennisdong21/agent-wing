import Cocoa
import CoreGraphics
import ApplicationServices
import QuartzCore
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import Darwin

// MARK: - Localization Helper (Auto EN / ZH with AGENT_WING_LANG override)

private let isZHLocale: Bool = {
    if let forced = ProcessInfo.processInfo.environment["AGENT_WING_LANG"]?.lowercased() {
        if forced.hasPrefix("zh") { return true }
        if forced.hasPrefix("en") { return false }
    }
    return (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("zh")
}()

@inline(__always)
private func L(_ en: String, _ zh: String) -> String {
    return isZHLocale ? zh : en
}

// MARK: - Native 2x HiDPI Virtual Display Manager

final class HiDPIVirtualDisplayManager {
    private var virtualDisplay: CGVirtualDisplay?
    private var targetLogicalW: Int = 1440
    private var targetLogicalH: Int = 900

    private func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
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
        if let cur = CGDisplayCopyDisplayMode(displayID),
           cur.width == w && cur.height == h && cur.pixelWidth == targetPW && cur.pixelHeight == targetPH {
            return true
        }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode],
              let m = modes.first(where: { $0.width == w && $0.height == h && $0.pixelWidth == targetPW && $0.pixelHeight == targetPH }) else {
            return false
        }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        guard CGConfigureDisplayWithDisplayMode(cfg, displayID, m, nil) == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        // Place cleanly to the right of the physical primary display
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        CGConfigureDisplayOrigin(cfg, displayID, Int32(mainBounds.maxX), 0)
        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success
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

        let desc = CGVirtualDisplayDescriptor()
        desc.setDispatchQueue(DispatchQueue.main)
        desc.name = "Agent Wing"
        desc.maxPixelsWide = UInt32(max(3840, w * 2))
        desc.maxPixelsHigh = UInt32(max(2160, h * 2))
        desc.sizeInMillimeters = CGSize(width: 600, height: 375)
        desc.vendorID = 0x4157  // "AW"
        desc.productID = 0x5747 // "WG"
        desc.serialNum = 1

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
        virtualDisplay = vd

        let deadline = Date().addingTimeInterval(2.5)
        while !onlineDisplays().contains(vd.displayID) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        _ = applyHiDPIMode(vd.displayID, w: w, h: h)
        let did = vd.displayID
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, self.virtualDisplay?.displayID == did else { return }
            _ = self.applyHiDPIMode(did, w: self.targetLogicalW, h: self.targetLogicalH)
        }
        return info()
    }

    var activeDisplayID: CGDirectDisplayID? {
        guard let vd = virtualDisplay, vd.displayID != 0, onlineDisplays().contains(vd.displayID) else {
            return nil
        }
        return vd.displayID
    }

    func activeDisplayBounds() -> CGRect? {
        guard let did = activeDisplayID else { return nil }
        return CGDisplayBounds(did)
    }

    func remove() -> Bool {
        guard virtualDisplay != nil else { return false }
        virtualDisplay = nil
        return true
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
    var savedWindowFrames: [String: SavedRect] = [:]  // "<pid>:<wid>" -> primary screen rect
    var savedAppFrames: [String: SavedRect] = [:]     // "<appName>" -> primary screen rect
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

    func setAppPinned(_ appName: String, pinned: Bool) {
        lock.lock()
        state.pinnedApps.removeAll(where: { $0.caseInsensitiveCompare(appName) == .orderedSame })
        if pinned {
            state.pinnedApps.append(appName)
        }
        saveLocked()
        lock.unlock()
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
        let w = min(maxW, max(720, original?.width ?? maxW))
        let h = min(maxH, max(500, original?.height ?? maxH))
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
        let ok = setAXFrame(el, to: dest)
        return (ok, ok ? 1 : 0, ok ? nil : "Failed to set AX window frame")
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
        for pid in pids {
            let wins = axWindows(for: pid)
            for el in wins {
                guard let cf = axFrame(el), cf.width >= 160, cf.height >= 120 else { continue }
                let wid = axWindowID(el) ?? 0
                if !isOnVirtualDisplay(cf, vdBounds: vdBounds) {
                    lock.lock()
                    if wid != 0 {
                        state.savedWindowFrames["\(pid):\(wid)"] = SavedRect(cf)
                    }
                    state.savedAppFrames[appName] = SavedRect(cf)
                    saveLocked()
                    lock.unlock()
                }
                let dest = targetRectOnVirtualDisplay(vdBounds, preserving: cf)
                if setAXFrame(el, to: dest) {
                    moved += 1
                }
            }
        }
        return (moved > 0, moved, moved > 0 ? nil : "No windows moved for '\(appName)'")
    }

    func restoreAppFromVirtualDisplay(appName: String, vdBounds: CGRect?, forceUnpin: Bool) -> (ok: Bool, restored: Int) {
        if !forceUnpin && isAppPinned(appName) {
            return (true, 0)
        }
        if forceUnpin {
            setAppPinned(appName, pinned: false)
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
        let wins = scanWindowsOnDisplay(bounds: vdb)
        var restored = 0
        let standbyID = standbyChromeWindowID
        for w in wins {
            // If this is the dedicated standby Chrome window and it only holds blank/newtab pages, close it cleanly instead of cluttering main screen
            if let sid = standbyID, w.windowID == sid && w.appName == "Google Chrome" {
                if closeStandbyChromeWindowIfEmpty(windowID: sid) {
                    continue
                }
            }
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

    private func runAppleScript(_ source: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", source]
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

    private func closeStandbyChromeWindowIfEmpty(windowID: Int) -> Bool {
        let script = """
        tell application "System Events"
            if not (exists process "Google Chrome") then return "closed"
        end tell
        tell application "Google Chrome"
            repeat with w in windows
                if (id of w) is \(windowID) then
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
        """
        let res = runAppleScript(script)
        return res == "closed" || res == "missing"
    }

    /// Ensures a single dedicated standby Google Chrome window sits on the virtual display,
    /// NEVER touching or relocating the user's primary-screen Chrome windows.
    func ensureStandbyChromeWindow(vdBounds: CGRect) -> [String: Any] {
        guard FileManager.default.fileExists(atPath: "/Applications/Google Chrome.app") else {
            return ["ok": false, "reason": "Google Chrome not installed"]
        }
        let chromeWindows = listAllNormalWindows().filter { $0.appName == "Google Chrome" }

        // 1. Reuse tracked standby window if still alive
        if let sid = standbyChromeWindowID, let match = chromeWindows.first(where: { $0.windowID == sid }) {
            if !isOnVirtualDisplay(match.bounds, vdBounds: vdBounds) {
                _ = moveWindowToVirtualDisplay(pid: match.pid, windowID: match.windowID, appName: "Google Chrome", vdBounds: vdBounds)
            }
            return ["ok": true, "window_id": sid, "reused": true]
        }

        // 2. Reuse any Chrome window already parked on the virtual display
        if let onVD = chromeWindows.first(where: { isOnVirtualDisplay($0.bounds, vdBounds: vdBounds) }) {
            lock.lock()
            state.standbyChromeWindowID = onVD.windowID
            saveLocked()
            lock.unlock()
            return ["ok": true, "window_id": onVD.windowID, "reused": true]
        }

        // 3. Create one dedicated standby Chrome window cleanly on the virtual display
        let x1 = Int(round(vdBounds.minX + 24))
        let y1 = Int(round(vdBounds.minY + 32))
        let x2 = Int(round(vdBounds.maxX - 24))
        let y2 = Int(round(vdBounds.maxY - 24))

        let script = """
        tell application "Google Chrome"
            set w to make new window
            set URL of active tab of w to "about:blank"
            set bounds of w to {\(x1), \(y1), \(x2), \(y2)}
            return id of w
        end tell
        """
        if let out = runAppleScript(script), let wid = Int(out) {
            lock.lock()
            state.standbyChromeWindowID = wid
            saveLocked()
            lock.unlock()
            return ["ok": true, "window_id": wid, "created": true]
        }
        return ["ok": false, "reason": "Failed to create standby Chrome window (check Automation permission)"]
    }
}

// MARK: - Data Models

enum LeaseMode: String, Codable {
    case foreground   // Main screen mouse/focus/scroll/capture
    case vdisplay     // Running on Agent Wing virtual display
    case background   // Background browser / CDP / AX read-only

    var displayLabel: String {
        switch self {
        case .foreground: return L("Main Screen", "主屏操控")
        case .vdisplay: return L("Virtual Wing", "虚拟副屏")
        case .background: return L("Background", "后台静默")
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

    private func reloadData() {
        let prevSelected = tableView?.selectedRow ?? -1
        rows = store.list(limit: 300)
        tableView?.reloadData()
        summaryLabel?.stringValue = L(
            "\(rows.count) recorded actions (select any row to inspect full command origin)",
            "共记录 \(rows.count) 条操控历史（点选任意行查看完整命令来源）"
        )
        if !rows.isEmpty {
            let idx = (prevSelected >= 0 && prevSelected < rows.count) ? prevSelected : 0
            tableView?.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            updateDetailInspector(for: rows[idx])
        } else {
            detailTextView?.string = L("No agent activity recorded yet.", "暂无 Agent 操控历史记录。")
        }
    }

    private func updateDetailInspector(for entry: HistoryEntry) {
        let modeEnum = LeaseMode(rawValue: entry.mode) ?? .foreground
        let startStr = fullDateFormatter.string(from: Date(timeIntervalSince1970: entry.startedAt))
        let endStr = fullDateFormatter.string(from: Date(timeIntervalSince1970: entry.endedAt))
        let stepInfo = (entry.step != nil && entry.totalSteps != nil)
            ? L(" (Step \(entry.step!)/\(entry.totalSteps!))", "（进度 \(entry.step!)/\(entry.totalSteps!)）")
            : ""
        let estInfo = entry.estSec > 0
            ? L(" / est. \(Int(round(entry.estSec)))s", " / 预计约 \(Int(round(entry.estSec))) 秒")
            : ""
        let statusInfo = entry.status == "expired"
            ? L(" [auto-expired]", " [超时自动清理]")
            : ""
        let text = L(
            """
            Target App: \(entry.resolvedApp)    |    Mode: \(modeEnum.displayLabel)\(statusInfo)
            Origin:     \(entry.resolvedOrigin)
            Action:     \(entry.title)\(stepInfo)\(entry.detail.isEmpty ? "" : " · " + entry.detail)
            Timeline:   \(startStr) → \(endStr) (\(String(format: "%.1f", entry.elapsedSec))s\(estInfo))
            """,
            """
            控制 App：\(entry.resolvedApp)    |    模式：\(modeEnum.displayLabel)\(statusInfo)
            命令来源：\(entry.resolvedOrigin)
            执行动作：\(entry.title)\(stepInfo)\(entry.detail.isEmpty ? "" : " · " + entry.detail)
            时间耗时：\(startStr) → \(endStr)（实耗 \(String(format: "%.1f", entry.elapsedSec)) 秒\(estInfo)）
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
        w.title = L("Agent Wing — Activity History & Origin Inspector", "Agent Wing 代理之翼 · 操控历史与来源追踪")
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
            ("app", L("Target App", "控制 App"), 122, 88),
            ("mode", L("Mode", "模式"), 92, 76),
            ("duration", L("Duration", "耗时 / 预计"), 102, 84),
            ("task", L("Task & Action", "具体任务与动作"), 230, 150),
            ("origin", L("Origin", "命令来源"), 190, 130),
        ]
        for (id, title, width, minW) in cols {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = minW
            tv.addTableColumn(col)
        }
        scroll.documentView = tv

        let detailTitle = NSTextField(labelWithString: L("Selected Action Details (Full Origin)", "选中记录详情（完整命令来源）"))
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
    private let accentBar: NSView
    private let dotView: NSView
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
    private var currentOpacity: Double = 0.25
    private let panelWidth: CGFloat = 408
    private let panelHeight: CGFloat = 132

    private func makeLegibleShadow() -> NSShadow {
        let s = NSShadow()
        s.shadowColor = NSColor.black.withAlphaComponent(0.72)
        s.shadowOffset = NSSize(width: 0, height: -1)
        s.shadowBlurRadius = 3.5
        return s
    }

    init(initialOpacity: Double = 0.25) {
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

        let fgAccent = NSColor(srgbRed: 0.98, green: 0.24, blue: 0.42, alpha: 1.0)
        accentBar = NSView()
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.wantsLayer = true
        accentBar.layer?.backgroundColor = fgAccent.cgColor

        dotView = NSView()
        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 5
        dotView.layer?.backgroundColor = fgAccent.cgColor

        badgeLabel = NSTextField(labelWithString: "")
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: 12, weight: .bold)
        badgeLabel.textColor = fgAccent
        badgeLabel.lineBreakMode = .byTruncatingTail

        timerLabel = NSTextField(labelWithString: "")
        timerLabel.translatesAutoresizingMaskIntoConstraints = false
        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .bold)
        timerLabel.textColor = NSColor.white
        timerLabel.alignment = .right

        titleLabel = NSTextField(labelWithString: "")
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = NSColor.white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        detailLabel = NSTextField(labelWithString: "")
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1

        durationLabel = NSTextField(labelWithString: "")
        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        durationLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        durationLabel.textColor = NSColor.white.withAlphaComponent(0.84)
        durationLabel.lineBreakMode = .byTruncatingTail
        durationLabel.maximumNumberOfLines = 1

        extraLabel = NSTextField(labelWithString: "")
        extraLabel.translatesAutoresizingMaskIntoConstraints = false
        extraLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        extraLabel.textColor = NSColor.white.withAlphaComponent(0.82)
        extraLabel.alignment = .right

        progressTrack = NSView()
        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.wantsLayer = true
        progressTrack.layer?.cornerRadius = 3
        progressTrack.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor

        progressFill = NSView()
        progressFill.translatesAutoresizingMaskIntoConstraints = false
        progressFill.wantsLayer = true
        progressFill.layer?.cornerRadius = 3
        progressFill.layer?.backgroundColor = fgAccent.cgColor

        super.init()

        if #available(macOS 26.0, *) {
            let gv = NSGlassEffectView(frame: rect)
            gv.autoresizingMask = [.width, .height]
            gv.cornerRadius = 16
            gv.style = .clear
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

        let textShadow = makeLegibleShadow()
        for lbl in [badgeLabel, timerLabel, titleLabel, detailLabel, durationLabel, extraLabel] {
            lbl.wantsLayer = true
            lbl.shadow = textShadow
        }

        rootView.addSubview(accentBar)
        rootView.addSubview(dotView)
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

            dotView.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 12),
            dotView.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 14),
            dotView.widthAnchor.constraint(equalToConstant: 10),
            dotView.heightAnchor.constraint(equalToConstant: 10),

            badgeLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 7),
            badgeLabel.centerYAnchor.constraint(equalTo: dotView.centerYAnchor),

            timerLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            timerLabel.centerYAnchor.constraint(equalTo: dotView.centerYAnchor),
            timerLabel.leadingAnchor.constraint(greaterThanOrEqualTo: badgeLabel.trailingAnchor, constant: 8),

            titleLabel.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            titleLabel.topAnchor.constraint(equalTo: badgeLabel.bottomAnchor, constant: 7),

            detailLabel.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 12),
            detailLabel.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 5),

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

    private var targetPanelAlpha: CGFloat {
        let norm = (currentOpacity - 0.15) / 0.85
        return CGFloat(0.74 + norm * 0.26)
    }

    private func applyGlassAppearance() {
        let op = min(1.0, max(0.15, currentOpacity))
        let norm = (op - 0.15) / 0.85
        let tintAlpha = CGFloat(norm * norm * 0.72)
        if #available(macOS 26.0, *), let gv = glassBackingView as? NSGlassEffectView {
            gv.style = op < 0.65 ? .clear : .regular
            gv.tintColor = tintAlpha < 0.005 ? nil : NSColor(srgbRed: 0.04, green: 0.05, blue: 0.08, alpha: tintAlpha)
        } else if let vev = fallbackVisualEffectView {
            vev.alphaValue = CGFloat(0.28 + norm * 0.72)
        }
        rootView.layer?.borderColor = NSColor.white.withAlphaComponent(CGFloat(0.18 + norm * 0.16)).cgColor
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

        let accent = NSColor.systemBlue
        accentBar.layer?.backgroundColor = accent.cgColor
        dotView.layer?.backgroundColor = accent.cgColor
        badgeLabel.textColor = accent
        progressFill.layer?.backgroundColor = accent.cgColor

        let pct = Int(round(currentOpacity * 100))
        badgeLabel.stringValue = L("Glass Preview · Click-Through Enabled", "毛玻璃预览 · 支持鼠标穿透点击")
        timerLabel.stringValue = "\(pct)%"
        timerLabel.textColor = .white
        titleLabel.stringValue = L("Frosted Glass Opacity: \(pct)%", "Apple 毛玻璃透明度：\(pct)%")
        detailLabel.stringValue = L(
            "Clicks pass right through to your apps underneath.",
            "鼠标可直接穿透点背后窗口，绝不遮挡操作。"
        )
        durationLabel.stringValue = L("Drag slider to preview · auto-hides on release", "拖动菜单栏滑块实时预览，松手后自动隐藏")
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
        if let anchor = anchorFrame, anchor.width > 0 {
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

        let overdue = primary.estSec > 0 && primary.remainingSec < 0
        let accent: NSColor
        let modeText = primary.mode.displayLabel
        if overdue {
            accent = NSColor(srgbRed: 0.82, green: 0.26, blue: 1.0, alpha: 1.0)
        } else {
            switch primary.mode {
            case .foreground: accent = NSColor(srgbRed: 0.98, green: 0.24, blue: 0.42, alpha: 1.0)
            case .vdisplay: accent = NSColor(srgbRed: 0.22, green: 0.72, blue: 1.0, alpha: 1.0)
            case .background: accent = NSColor(srgbRed: 0.18, green: 0.85, blue: 0.78, alpha: 1.0)
            }
        }

        accentBar.layer?.backgroundColor = accent.cgColor
        dotView.layer?.backgroundColor = accent.cgColor
        badgeLabel.textColor = accent
        progressFill.layer?.backgroundColor = accent.cgColor

        let appLabel = primary.targetApp.isEmpty ? L("Desktop", "目标应用") : primary.targetApp
        badgeLabel.stringValue = L("\(modeText) · App: \(appLabel)", "\(modeText) · 控制 App：\(appLabel)")

        if primary.estSec > 0 {
            if primary.remainingSec >= 0 {
                timerLabel.stringValue = L(
                    "\(Int(ceil(primary.remainingSec)))s left",
                    "还剩 \(Int(ceil(primary.remainingSec)))s"
                )
                timerLabel.textColor = NSColor.white
            } else {
                timerLabel.stringValue = L(
                    "+\(Int(ceil(-primary.remainingSec)))s over",
                    "超时 +\(Int(ceil(-primary.remainingSec)))s"
                )
                timerLabel.textColor = NSColor(srgbRed: 0.86, green: 0.42, blue: 1.0, alpha: 1.0)
            }
        } else {
            timerLabel.stringValue = L("\(Int(primary.elapsedSec))s", "已用 \(Int(primary.elapsedSec))s")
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
            stepParts.append(L("Running on isolated virtual wing · main screen untouched", "运行在独立虚拟副屏，不抢主屏鼠标与焦点"))
        } else if primary.mode == .background {
            stepParts.append(L("Running silently in background", "后台静默执行，不干扰主屏工作"))
        } else {
            stepParts.append(L("Operating \(appLabel) on main display", "正在主屏操作 \(appLabel)，请稍候片刻"))
        }
        detailLabel.stringValue = L("Active: ", "正在进行：") + stepParts.joined(separator: " · ")

        if primary.estSec > 0 {
            let estInt = Int(round(primary.estSec))
            let elapInt = Int(primary.elapsedSec)
            if primary.remainingSec >= 0 {
                let remInt = Int(ceil(primary.remainingSec))
                durationLabel.stringValue = L(
                    "Est. \(estInt)s (elapsed \(elapInt)s · ~\(remInt)s left)",
                    "预计需要：约 \(estInt) 秒（已用 \(elapInt)s，剩余约 \(remInt)s）"
                )
            } else {
                let overInt = Int(ceil(-primary.remainingSec))
                durationLabel.stringValue = L(
                    "Est. \(estInt)s (elapsed \(elapInt)s · +\(overInt)s over)",
                    "预计需要：约 \(estInt) 秒（已用 \(elapInt)s，超出 +\(overInt)s）"
                )
            }
        } else {
            durationLabel.stringValue = L("Elapsed: \(Int(primary.elapsedSec))s", "已运行：\(Int(primary.elapsedSec)) 秒")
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
    var interactiveEnabled: Bool = false

    private let videoLayer = CALayer()
    private var videoAspect: CGFloat = 16.0 / 10.0
    private var dragSavedPos: CGPoint?
    private var isDraggingVirtual: Bool = false

    override var acceptsFirstResponder: Bool { true }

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

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard interactiveEnabled else { super.mouseDown(with: event); return }
        let loc = convert(event.locationInWindow, from: nil)
        guard let targetPt = mapToVirtualDisplay(loc) else { return }
        let savedPos = CGEvent(source: nil)?.location ?? NSEvent.mouseLocation
        dragSavedPos = savedPos
        isDraggingVirtual = true
        let clickState = Int64(max(1, event.clickCount))
        let mods = cgModifiers(from: event.modifierFlags)
        CGWarpMouseCursorPosition(targetPt)
        if let mv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: targetPt, mouseButton: .left) {
            mv.post(tap: .cghidEventTap)
        }
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: targetPt, mouseButton: .left) {
            down.flags = mods
            down.setIntegerValueField(.mouseEventClickState, value: clickState)
            down.post(tap: .cghidEventTap)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard interactiveEnabled, isDraggingVirtual else { super.mouseDragged(with: event); return }
        let loc = convert(event.locationInWindow, from: nil)
        guard let targetPt = mapToVirtualDisplay(loc) else { return }
        if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: targetPt, mouseButton: .left) {
            drag.flags = cgModifiers(from: event.modifierFlags)
            drag.post(tap: .cghidEventTap)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard interactiveEnabled, isDraggingVirtual else { super.mouseUp(with: event); return }
        isDraggingVirtual = false
        let savedPos = dragSavedPos
        dragSavedPos = nil
        let loc = convert(event.locationInWindow, from: nil)
        if let pt = mapToVirtualDisplay(loc),
           let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
            up.flags = cgModifiers(from: event.modifierFlags)
            up.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, event.clickCount)))
            up.post(tap: .cghidEventTap)
        }
        if let sp = savedPos {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                CGWarpMouseCursorPosition(sp)
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard interactiveEnabled else { super.rightMouseDown(with: event); return }
        let loc = convert(event.locationInWindow, from: nil)
        guard let targetPt = mapToVirtualDisplay(loc) else { return }
        let savedPos = CGEvent(source: nil)?.location ?? NSEvent.mouseLocation
        CGWarpMouseCursorPosition(targetPt)
        if let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: targetPt, mouseButton: .right),
           let up = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: targetPt, mouseButton: .right) {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            CGWarpMouseCursorPosition(savedPos)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard interactiveEnabled else { super.scrollWheel(with: event); return }
        let loc = convert(event.locationInWindow, from: nil)
        guard let targetPt = mapToVirtualDisplay(loc) else { return }
        let savedPos = CGEvent(source: nil)?.location ?? NSEvent.mouseLocation
        CGWarpMouseCursorPosition(targetPt)
        if let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(event.scrollingDeltaY), wheel2: Int32(event.scrollingDeltaX), wheel3: 0) {
            scroll.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            CGWarpMouseCursorPosition(savedPos)
        }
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
            kd.post(tap: .cghidEventTap)
            ku.post(tap: .cghidEventTap)
        }
    }
}

final class PreviewWindow: NSWindow {
    var onEscapeClose: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { onEscapeClose?() }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscapeClose?()
            return
        }
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "w" {
            onEscapeClose?()
            return
        }
        super.keyDown(with: event)
    }
}

final class VirtualDisplayPreviewWindowController: NSObject, NSWindowDelegate, SCStreamOutput, SCStreamDelegate {
    private let vdisplayManager: HiDPIVirtualDisplayManager
    private let onRestoreAll: () -> Void

    private var window: PreviewWindow?
    private var canvasView: PreviewCanvasView?
    private var statusLabel: NSTextField?
    private var permOverlay: NSView?
    private var permMessageLabel: NSTextField?
    private var pinBtn: NSButton?
    private var interactBtn: NSButton?

    private var stream: SCStream?
    private let captureQueue = DispatchQueue(label: "com.agentwing.app.vdisplay-preview", qos: .userInteractive)
    private var previousApp: NSRunningApplication?
    private var isPinned: Bool = false
    private var isInteractive: Bool = false

    var isVisible: Bool { window?.isVisible ?? false }

    init(vdisplayManager: HiDPIVirtualDisplayManager, onRestoreAll: @escaping () -> Void) {
        self.vdisplayManager = vdisplayManager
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
        if let mainVis = primaryPhysicalScreen()?.visibleFrame, !mainVis.intersects(win.frame) {
            centerOnPrimaryScreen(win)
        }
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        startStream()
    }

    func closePreview() {
        stopStream()
        window?.orderOut(nil)
        if let prev = previousApp, !prev.isTerminated {
            prev.activate(options: [])
        }
        previousApp = nil
    }

    private func ensureWindow() {
        if window != nil { return }
        let mainVis = primaryPhysicalScreen()?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1352, height: 840)
        let w = min(960.0, mainVis.width * 0.70)
        let h = min(640.0, mainVis.height * 0.74)
        let frame = NSRect(x: mainVis.midX - w / 2.0, y: mainVis.midY - h / 2.0, width: w, height: h)
        let win = PreviewWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = L("Agent Wing — Live Virtual Display (Esc to return)", "Agent Wing 虚拟副屏实时预览（按 Esc 返回主屏）")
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

        let lbl = NSTextField(labelWithString: L("Connecting to Agent Wing virtual display…", "正在连接 Agent Wing 虚拟副屏实时画面…"))
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        lbl.textColor = .secondaryLabelColor
        lbl.lineBreakMode = .byTruncatingTail
        statusLabel = lbl

        let pin = NSButton(title: L("Always on Top", "置顶画中画"), target: self, action: #selector(togglePin))
        pin.translatesAutoresizingMaskIntoConstraints = false
        pin.setButtonType(.pushOnPushOff)
        pin.bezelStyle = .rounded
        pin.controlSize = .small
        pinBtn = pin

        let interact = NSButton(title: L("Interactive Control", "鼠标可点副屏"), target: self, action: #selector(toggleInteractive))
        interact.translatesAutoresizingMaskIntoConstraints = false
        interact.setButtonType(.pushOnPushOff)
        interact.bezelStyle = .rounded
        interact.controlSize = .small
        interact.toolTip = L(
            "Forward clicks, drag, scroll, and typing into the virtual display while snapping your cursor back.",
            "开启后可直接点击、拖拽、滚轮和键入操作副屏窗口，操作完自动归位主屏鼠标。"
        )
        interactBtn = interact

        let pullAll = NSButton(title: L("Pull All Back", "全部拉回主屏"), target: self, action: #selector(restoreAllClicked))
        pullAll.translatesAutoresizingMaskIntoConstraints = false
        pullAll.bezelStyle = .rounded
        pullAll.controlSize = .small

        let closeB = NSButton(title: L("Return (Esc)", "返回主屏 (Esc)"), target: self, action: #selector(closeClicked))
        closeB.translatesAutoresizingMaskIntoConstraints = false
        closeB.bezelStyle = .rounded
        closeB.controlSize = .small

        toolbar.addSubview(lbl)
        toolbar.addSubview(pin)
        toolbar.addSubview(interact)
        toolbar.addSubview(pullAll)
        toolbar.addSubview(closeB)

        let canvas = PreviewCanvasView(frame: .zero)
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.displayBoundsProvider = { [weak self] in self?.vdisplayManager.activeDisplayBounds() }
        canvasView = canvas

        let overlay = NSView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.92).cgColor
        overlay.isHidden = true

        let msg = NSTextField(wrappingLabelWithString: L(
            "Screen Recording permission is required to preview the virtual display.\nEnable Agent Wing in System Settings and click Retry.",
            "需要「屏幕录制」权限才能预览虚拟副屏画面。\n请在系统设置中勾选 Agent Wing，再点击重试连接。"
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

            interact.trailingAnchor.constraint(equalTo: pullAll.leadingAnchor, constant: -6),
            interact.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            pin.trailingAnchor.constraint(equalTo: interact.leadingAnchor, constant: -6),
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
            showOverlay(L("Virtual display is not active yet. Enable Agent Wing Stage first.", "虚拟副屏尚未开启，请先开启「Agent 副屏待命」。"))
            return
        }
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        permOverlay?.isHidden = true
        statusLabel?.stringValue = L("Connecting to Agent Wing (ID \(targetDID))…", "正在连接 Agent Wing (ID \(targetDID))…")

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
                        self.statusLabel?.stringValue = L(
                            "Live 2x Retina · Agent Wing (\(scDisp.width)×\(scDisp.height) → \(pixW)×\(pixH))",
                            "实时预览 · Agent Wing (\(scDisp.width)×\(scDisp.height) → \(pixW)×\(pixH) 2x HiDPI)"
                        )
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

    @objc private func toggleInteractive() {
        isInteractive.toggle()
        if isInteractive {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(opts) {
                isInteractive = false
                interactBtn?.state = .off
                canvasView?.interactiveEnabled = false
                statusLabel?.stringValue = L(
                    "Accessibility permission required: enable Agent Wing in System Settings.",
                    "需要「辅助功能」权限才可透传点击/输入：请在系统设置勾选 Agent Wing。"
                )
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
                return
            }
        }
        interactBtn?.state = isInteractive ? .on : .off
        canvasView?.interactiveEnabled = isInteractive
        if isInteractive {
            window?.makeFirstResponder(canvasView)
            statusLabel?.stringValue = L(
                "Interactive Mode ON: click, drag, scroll & type directly (Esc to exit)",
                "交互模式已开：支持点击/拖拽/滚轮/键入操控副屏（按 Esc 退出）"
            )
        } else {
            statusLabel?.stringValue = L("Live Preview · View-only (Esc to return)", "实时预览 · 只读监看（按 Esc 返回主屏）")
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
    private let queue = DispatchQueue(label: "com.agentwing.app.http", qos: .userInitiated, attributes: .concurrent)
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

// MARK: - App Delegate & State Orchestrator

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var hudController: HUDWindowController!
    private var historyStore: HistoryStore!
    private var historyWindowController: HistoryWindowController!
    private var vdisplayManager: HiDPIVirtualDisplayManager!
    private var windowManager: NativeWindowManager!
    private var previewController: VirtualDisplayPreviewWindowController!
    private var httpServer: LocalHTTPServer!
    private var refreshTimer: Timer?
    private var cachedFrontApp: NSRunningApplication?
    private var cachedVDisplayWindows: [VDisplayWindowInfo] = []

    private var leases: [String: TaskLease] = [:]
    private var appHolds: [String: [String: Double]] = [:]     // appName -> [holdID: expireAt]
    private var pendingReturns: [String: Double] = [:]         // appName -> returnAt
    private var autoParkEnabled: Bool = true
    private var muted: Bool = false
    private var popupAllModes: Bool = true
    private var excludeFromCapture: Bool = false
    private var hudOpacity: Double = 0.25
    private var opacityValueLabel: NSTextField?
    private var hideUntil: Double = 0.0
    private let stateLock = NSLock()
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
        NSApp.setActivationPolicy(.accessory)

        historyStore = HistoryStore()
        historyWindowController = HistoryWindowController(store: historyStore)
        vdisplayManager = HiDPIVirtualDisplayManager()
        windowManager = NativeWindowManager()
        previewController = VirtualDisplayPreviewWindowController(vdisplayManager: vdisplayManager) { [weak self] in
            self?.stageOffAll()
        }

        let savedOp = UserDefaults.standard.object(forKey: "hudOpacity") as? Double
        hudOpacity = min(1.0, max(0.15, savedOp ?? 0.25))
        if UserDefaults.standard.object(forKey: "autoParkEnabled") != nil {
            autoParkEnabled = UserDefaults.standard.bool(forKey: "autoParkEnabled")
        } else {
            autoParkEnabled = true
        }
        hudController = HUDWindowController(initialOpacity: hudOpacity)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusBarUI()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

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

        if windowManager.isStageActive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self else { return }
                _ = self.vdisplayManager.create()
                if let vdb = self.vdisplayManager.activeDisplayBounds() {
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = self.windowManager.ensureStandbyChromeWindow(vdBounds: vdb)
                    }
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = vdisplayManager?.remove()
        httpServer?.stop()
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
        let autoEnabled = autoParkEnabled
        stateLock.unlock()

        if autoEnabled && !appsToAutoReturn.isEmpty {
            let vdb = vdisplayManager.activeDisplayBounds()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                for app in appsToAutoReturn {
                    _ = self.windowManager.restoreAppFromVirtualDisplay(appName: app, vdBounds: vdb, forceUnpin: false)
                }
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
        let symbolName = (color == nil && muted) ? "sparkles.rectangle.stack" : "sparkles"
        guard let base = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Agent Wing") else { return nil }
        if let glowColor = color, !muted {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [glowColor, glowColor.withAlphaComponent(0.95)]))
            if let colored = base.withSymbolConfiguration(cfg) {
                colored.isTemplate = false
                return colored
            }
        }
        let idleCfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let img = base.withSymbolConfiguration(idleCfg) ?? base
        img.isTemplate = true
        return img
    }

    private func updateUI(snapshot: [TaskLease], muted: Bool, popupAll: Bool, tempHidden: Bool) {
        let sorted = snapshot.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.updatedAt > $1.updatedAt
        }
        let popupCandidates = popupAll ? sorted : sorted.filter { $0.mode == .foreground }

        let anchorFrame = statusItem.button?.window?.frame
        hudController.update(visibleLeases: popupCandidates, muted: muted, temporarilyHidden: tempHidden, anchorFrame: anchorFrame)

        guard let btn = statusItem.button else { return }
        if let primary = popupCandidates.first {
            let starColor: NSColor
            if primary.estSec > 0 && primary.remainingSec < 0 {
                starColor = NSColor(srgbRed: 0.82, green: 0.26, blue: 1.0, alpha: 1.0)
            } else {
                switch primary.mode {
                case .foreground: starColor = NSColor(srgbRed: 0.95, green: 0.16, blue: 0.34, alpha: 1.0)
                case .vdisplay: starColor = NSColor(srgbRed: 0.20, green: 0.68, blue: 1.0, alpha: 1.0)
                case .background: starColor = NSColor(srgbRed: 0.18, green: 0.85, blue: 0.78, alpha: 1.0)
                }
            }
            btn.image = makeStarIcon(color: starColor, muted: muted)
            btn.title = ""
            let appLabel = primary.targetApp.isEmpty ? L("Desktop", "电脑") : primary.targetApp
            btn.toolTip = "[\(primary.mode.displayLabel)] \(appLabel): \(primary.title)"
        } else {
            btn.image = makeStarIcon(color: nil, muted: muted)
            btn.title = ""
            btn.toolTip = muted
                ? L("Agent Wing (HUD Muted)", "Agent Wing 代理之翼（浮窗已静音）")
                : L("Agent Wing (Idle)", "Agent Wing 代理之翼（空闲）")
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
        let chromeRes = windowManager.ensureStandbyChromeWindow(vdBounds: bounds)
        return ["ok": true, "stage_active": true, "display": info, "standby_chrome": chromeRes]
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
            stateLock.unlock()
            return (200, jsonBytes([
                "ok": true,
                "app": "Agent Wing",
                "version": "1.0.0",
                "port": Int(listenPort),
                "pid": ProcessInfo.processInfo.processIdentifier,
                "active": count,
                "muted": isMuted,
                "popup_all": allModes,
                "remote_visible": !excl,
                "hud_opacity": op,
                "auto_park_enabled": autoOn,
                "stage_active": windowManager.isStageActive,
                "standby_chrome_window_id": windowManager.standbyChromeWindowID as Any,
                "accessibility_trusted": AXIsProcessTrusted(),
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

        if method == "POST" && path == "/history/clear" {
            historyStore.clear()
            DispatchQueue.main.async { [weak self] in self?.historyWindowController.reloadIfVisible() }
            return (200, jsonBytes(["ok": true]))
        }

        if method == "GET" && path == "/vdisplay/info" {
            var res: [String: Any]? = nil
            DispatchQueue.main.sync { [weak self] in res = self?.vdisplayManager.info() }
            if let info = res {
                return (200, jsonBytes([
                    "ok": true,
                    "active": true,
                    "stage_active": windowManager.isStageActive,
                    "standby_chrome_window_id": windowManager.standbyChromeWindowID as Any,
                    "display": info,
                ]))
            }
            return (200, jsonBytes(["ok": true, "active": false, "stage_active": windowManager.isStageActive]))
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
            var vdb: CGRect? = nil
            DispatchQueue.main.sync { [weak self] in
                if self?.vdisplayManager.activeDisplayID == nil {
                    _ = self?.vdisplayManager.create()
                }
                vdb = self?.vdisplayManager.activeDisplayBounds()
            }
            guard let bounds = vdb else {
                return (500, jsonBytes(["ok": false, "error": "Virtual display unavailable"]))
            }
            let res = windowManager.ensureStandbyChromeWindow(vdBounds: bounds)
            return (200, jsonBytes(res))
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
            var vdb: CGRect? = nil
            DispatchQueue.main.sync { [weak self] in
                if self?.vdisplayManager.activeDisplayID == nil {
                    _ = self?.vdisplayManager.create()
                }
                vdb = self?.vdisplayManager.activeDisplayBounds()
            }
            guard let bounds = vdb else {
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
            var vdb: CGRect? = nil
            DispatchQueue.main.sync { [weak self] in
                if self?.vdisplayManager.activeDisplayID == nil {
                    _ = self?.vdisplayManager.create()
                }
                vdb = self?.vdisplayManager.activeDisplayBounds()
            }
            guard let bounds = vdb else {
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
            let heldApps = Array(appHolds.keys)
            let pending = Array(pendingReturns.keys)
            stateLock.unlock()
            return (200, jsonBytes(["ok": true, "enabled": en, "held_apps": heldApps, "pending_returns": pending]))
        }

        if method == "POST" && path == "/vdisplay/auto-config" {
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let en = obj["enabled"] as? Bool {
                stateLock.lock()
                autoParkEnabled = en
                stateLock.unlock()
                DispatchQueue.main.async { UserDefaults.standard.set(en, forKey: "autoParkEnabled") }
                return (200, jsonBytes(["ok": true, "enabled": en]))
            }
            return (400, jsonBytes(["ok": false, "error": "missing enabled boolean"]))
        }

        if method == "POST" && path == "/vdisplay/app-hold" {
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let appName = obj["app"] as? String, !appName.isEmpty,
                  let holdId = obj["id"] as? String, !holdId.isEmpty else {
                return (400, jsonBytes(["ok": false, "error": "missing app or id"]))
            }
            let ttl = min(1800.0, max(5.0, (obj["ttl_sec"] as? NSNumber)?.doubleValue ?? 60.0))
            let autoMove = (obj["auto_move"] as? Bool) ?? true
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
            if en && autoMove && windowManager.isStageActive && appName.caseInsensitiveCompare("Google Chrome") != .orderedSame {
                var vdb: CGRect? = nil
                DispatchQueue.main.sync { [weak self] in vdb = self?.vdisplayManager.activeDisplayBounds() }
                if let bounds = vdb {
                    let r = windowManager.moveAppToVirtualDisplay(appName: appName, vdBounds: bounds, pin: false)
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
                        self.hudController.showOpacityPreview(anchorFrame: self.statusItem.button?.window?.frame)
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
            let estSec = (obj["est_sec"] as? NSNumber)?.doubleValue ?? 12.0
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
                if let m = obj["mode"] as? String, let lm = LeaseMode(rawValue: m) { existing.mode = lm }
                if let e = (obj["est_sec"] as? NSNumber)?.doubleValue { existing.estSec = e }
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
            statusLine = L("Status: Main Screen Active (\(fgCount))", "状态：主屏操控中（\(fgCount) 项）")
        } else if vdCount > 0 {
            statusLine = L("Status: Flying on Virtual Wing (\(vdCount))", "状态：虚拟副屏运行中（\(vdCount) 项）")
        } else if bgCount > 0 {
            statusLine = L("Status: Background Active (\(bgCount))", "状态：后台静默操控中（\(bgCount) 项）")
        } else {
            statusLine = L("Agent Wing · Idle", "Agent Wing 代理之翼 · 空闲")
        }
        let headerItem = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        if !list.isEmpty {
            menu.addItem(NSMenuItem.separator())
            for item in list {
                let appPart = item.targetApp.isEmpty ? "" : "[\(item.targetApp)] "
                let timeStr: String
                if item.estSec > 0 {
                    let rem = Int(ceil(item.remainingSec))
                    timeStr = rem >= 0 ? L("\(rem)s left", "剩 \(rem)s") : L("+\(-rem)s over", "超时 +\(-rem)s")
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
            title: L("Activity History & Inspector… (\(histCount))", "查看操控历史记录…（共 \(histCount) 条）"),
            action: #selector(openHistoryWindow),
            keyEquivalent: "h"
        )
        openHistItem.target = self
        menu.addItem(openHistItem)

        let recentItem = NSMenuItem(title: L("Recent Activity (Last 10)", "最近 10 条快速预览"), action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        let recentList = historyStore.list(limit: 10)
        if recentList.isEmpty {
            let emptyMi = NSMenuItem(title: L("No recent activity", "暂无历史记录"), action: nil, keyEquivalent: "")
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
            title: L("Show HUD for All Agent Modes", "每次操控电脑均显示浮窗（含后台/副屏）"),
            action: #selector(togglePopupAll),
            keyEquivalent: ""
        )
        allPopupItem.target = self
        allPopupItem.state = allModes ? .on : .off
        menu.addItem(allPopupItem)

        let muteItem = NSMenuItem(
            title: L("Mute Floating HUD (Menu Bar Glow Only)", "静音浮窗提示（仅保留菜单栏星标变色）"),
            action: #selector(toggleMute),
            keyEquivalent: ""
        )
        muteItem.target = self
        muteItem.state = isMuted ? .on : .off
        menu.addItem(muteItem)

        let sliderContainer = NSView(frame: NSRect(x: 0, y: 0, width: 282, height: 48))
        let opTitle = NSTextField(labelWithString: L(
            "Glass Opacity: \(Int(round(curOp * 100)))% (Click-Through)",
            "毛玻璃透明度：\(Int(round(curOp * 100)))%（支持点击穿透）"
        ))
        opTitle.frame = NSRect(x: 18, y: 26, width: 250, height: 16)
        opTitle.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        opTitle.textColor = .labelColor
        self.opacityValueLabel = opTitle

        let slider = NSSlider(value: curOp, minValue: 0.15, maxValue: 1.0, target: self, action: #selector(onOpacitySliderChanged(_:)))
        slider.frame = NSRect(x: 18, y: 4, width: 246, height: 20)
        slider.isContinuous = true
        sliderContainer.addSubview(opTitle)
        sliderContainer.addSubview(slider)
        let sliderItem = NSMenuItem()
        sliderItem.view = sliderContainer
        menu.addItem(sliderItem)

        let opPresetsItem = NSMenuItem(title: L("Glass Opacity Presets", "毛玻璃透明度快捷档位"), action: nil, keyEquivalent: "")
        let opPresetsMenu = NSMenu()
        let presets: [(String, Int)] = [
            (L("15% (Ultra-Clear Liquid Glass)", "15%（极透水波毛玻璃）"), 15),
            (L("25% (Clear Glass · Default)", "25%（最透毛玻璃 · 默认）"), 25),
            (L("45% (Soft Frosted)", "45%（轻透毛玻璃）"), 45),
            (L("70% (Balanced Frosted)", "70%（标准毛玻璃）"), 70),
            (L("95% (High-Contrast)", "95%（高对比磨砂）"), 95),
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
            title: L("Hide HUD from Screen Sharing", "录屏级隐身（远程桌面/共享屏幕下不可见）"),
            action: #selector(toggleExcludeCapture),
            keyEquivalent: ""
        )
        exclItem.target = self
        exclItem.state = excl ? .on : .off
        menu.addItem(exclItem)

        let clearItem = NSMenuItem(title: L("Clear Active HUD Cards", "清空当前活跃提示"), action: #selector(clearAll), keyEquivalent: "")
        clearItem.target = self
        clearItem.isEnabled = !list.isEmpty
        menu.addItem(clearItem)

        menu.addItem(NSMenuItem.separator())

        let previewOpen = previewController.isVisible
        let previewItem = NSMenuItem(
            title: previewOpen
                ? L("Close Live Virtual Display Preview", "关闭幕后副屏实时预览")
                : L("Live Virtual Display Preview… (Esc to return)", "查看幕后副屏实时预览…（按 Esc 返回主屏）"),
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
                title: L("Move \"\(appName)\" to Virtual Wing", "将当前应用「\(appName)」移入虚拟副屏"),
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
            title: L("Windows on Virtual Wing (\(cachedVDisplayWindows.count), click to pull back)", "副屏中的窗口（\(cachedVDisplayWindows.count) 个，点击拉回主屏）"),
            action: nil,
            keyEquivalent: ""
        )
        let vdWinsSub = NSMenu()
        if cachedVDisplayWindows.isEmpty {
            let emptyW = NSMenuItem(title: L("(No windows on virtual wing)", "（当前副屏无窗口）"), action: nil, keyEquivalent: "")
            emptyW.isEnabled = false
            vdWinsSub.addItem(emptyW)
        } else {
            for (idx, w) in cachedVDisplayWindows.enumerated() {
                let shortTitle = w.title.isEmpty ? L("Main Window", "主窗口") : (w.title.count > 34 ? String(w.title.prefix(34)) + "…" : w.title)
                let mi = NSMenuItem(title: "\(w.appName) — \(shortTitle)", action: #selector(pullBackVDisplayWindow(_:)), keyEquivalent: "")
                mi.target = self
                mi.tag = idx
                vdWinsSub.addItem(mi)
            }
            vdWinsSub.addItem(NSMenuItem.separator())
            let pullAllSub = NSMenuItem(
                title: L("Pull All Back to Main Screen (Keep Display)", "全部拉回主屏（保留虚拟副屏）"),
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
                ? L("Agent Wing Stage: ON (Standby Chrome Ready)", "Agent 副屏待命：已开启（专用 Chrome 常驻）")
                : L("Enable Agent Wing Stage (2x HiDPI + Standby Chrome)", "开启 Agent 副屏待命（2x HiDPI + 专用 Chrome）"),
            action: #selector(toggleBackstage),
            keyEquivalent: "v"
        )
        stageToggleItem.target = self
        stageToggleItem.state = stageActive ? .on : .off
        menu.addItem(stageToggleItem)

        let autoParkItem = NSMenuItem(
            title: L("Auto-Park App on Agent Control & Auto-Return", "操控时自动移入副屏，结束后自动移回主屏"),
            action: #selector(toggleAutoPark),
            keyEquivalent: ""
        )
        autoParkItem.target = self
        autoParkItem.state = autoParkOn ? .on : .off
        menu.addItem(autoParkItem)

        let ensureChromeItem = NSMenuItem(
            title: L("Ensure Standby Chrome Window on Virtual Wing", "确保专用 Chrome 窗口在副屏待命"),
            action: #selector(ensureChromeBackstage),
            keyEquivalent: ""
        )
        ensureChromeItem.target = self
        menu.addItem(ensureChromeItem)

        let restoreAllItem = NSMenuItem(
            title: L("Return All Windows & Disable Virtual Wing", "一键全部归回主屏并关闭虚拟副屏"),
            action: #selector(stageOffAll),
            keyEquivalent: ""
        )
        restoreAllItem.target = self
        menu.addItem(restoreAllItem)

        menu.addItem(NSMenuItem.separator())

        let demoItem = NSMenuItem(title: L("Run 8s Interactive HUD Demo", "演示悬浮窗与亮星（8 秒）"), action: #selector(runDemo), keyEquivalent: "")
        demoItem.target = self
        menu.addItem(demoItem)

        let quitItem = NSMenuItem(title: L("Quit Agent Wing", "退出 Agent Wing"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func openHistoryWindow() { historyWindowController.showWindow() }

    @objc private func togglePopupAll() {
        stateLock.lock(); popupAllModes.toggle(); stateLock.unlock()
        triggerUIRefresh()
    }

    @objc private func toggleMute() {
        stateLock.lock(); muted.toggle(); stateLock.unlock()
        triggerUIRefresh()
    }

    @objc private func onOpacitySliderChanged(_ sender: NSSlider) {
        let clamped = min(1.0, max(0.15, sender.doubleValue))
        stateLock.lock(); hudOpacity = clamped; stateLock.unlock()
        UserDefaults.standard.set(clamped, forKey: "hudOpacity")
        opacityValueLabel?.stringValue = L(
            "Glass Opacity: \(Int(round(clamped * 100)))% (Click-Through)",
            "毛玻璃透明度：\(Int(round(clamped * 100)))%（支持点击穿透）"
        )
        hudController.setOpacity(clamped)
        hudController.showOpacityPreview(anchorFrame: statusItem.button?.window?.frame)
    }

    @objc private func onSelectOpacityPreset(_ sender: NSMenuItem) {
        let clamped = min(1.0, max(0.15, Double(sender.tag) / 100.0))
        stateLock.lock(); hudOpacity = clamped; stateLock.unlock()
        UserDefaults.standard.set(clamped, forKey: "hudOpacity")
        hudController.setOpacity(clamped)
        hudController.showOpacityPreview(anchorFrame: statusItem.button?.window?.frame)
    }

    @objc private func toggleExcludeCapture() {
        stateLock.lock(); excludeFromCapture.toggle(); let val = excludeFromCapture; stateLock.unlock()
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
            _ = self?.windowManager.moveWindowToVirtualDisplay(pid: pid, windowID: nil, appName: name, vdBounds: bounds)
        }
    }

    @objc private func pullBackVDisplayWindow(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0 && idx < cachedVDisplayWindows.count else { return }
        let w = cachedVDisplayWindows[idx]
        let vdb = vdisplayManager.activeDisplayBounds()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = self?.windowManager.restoreWindowFromVirtualDisplay(pid: w.pid, windowID: w.windowID, appName: w.appName, vdBounds: vdb)
        }
    }

    @objc private func pullBackAllVDisplayWindows() {
        let wins = cachedVDisplayWindows
        let vdb = vdisplayManager.activeDisplayBounds()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for w in wins {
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
            title: L("Researching docs on Standby Chrome", "正在副屏专用 Chrome 整理技术文档"),
            detail: L("Extracting benchmark tables · your main screen stays untouched", "提取基准对比表 · 主屏鼠标与焦点完全不受干扰"),
            source: "Agent Wing Demo",
            targetApp: "Google Chrome",
            origin: "Agent Wing · Built-in Demo",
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
                cur.detail = L("Summarizing 12 tabs into Markdown report", "汇总 12 个标签页并生成 Markdown 报告")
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
                cur.detail = L("Saving report & releasing virtual wing", "保存报告并释放副屏资源")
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
