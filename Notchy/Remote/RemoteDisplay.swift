import CoreGraphics
import Foundation
import ObjectiveC

/// A virtual display while the phone needs to see the Mac and it has none: with the lid
/// closed and no external display, macOS has nothing to draw on once the lock screen is
/// gone, so Notchy's screen stream and Screen Sharing (Unlock Mac) show a frozen picture.
///
/// Uses CoreGraphics' private `CGVirtualDisplay` (as DeskPad and BetterDisplay do), looked
/// up at run time so a macOS without it just doesn't get the display. WindowServer doesn't
/// remove a virtual display while the screen is locked (it logs "not found" and the display
/// stays), so it's removed only when the Mac is unlocked and no phone needs it, and it always
/// has the same identity: a display left behind is found and used again, never a second one.
@MainActor
final class RemoteDisplay {
    static let shared = RemoteDisplay()

    static let width: UInt32 = 1920
    static let height: UInt32 = 1200
    // "NT" / "RD": identifies Notchy's display among the online ones.
    static let vendorID: UInt32 = 0x4E54
    static let productID: UInt32 = 0x5244
    static let serialNumber: UInt32 = 1

    private var display: NSObject?
    private var displayID: CGDirectDisplayID?
    private var createdAt: Date?
    private var wanted = false
    private var unlockObserver: NSObjectProtocol?
    private var retryTimer: Timer?

    private init() {}

    /// Whether a phone is watching the screen or using Unlock Mac.
    func setWanted(_ wanted: Bool) {
        guard wanted != self.wanted else { return }
        self.wanted = wanted
        if wanted {
            createIfNeeded()
        } else {
            removeIfPossible()
        }
    }

    /// How long to wait before capturing, when the display has only just been added.
    var settleDelay: TimeInterval {
        guard let createdAt else { return 0 }
        return max(0, 1.0 - Date().timeIntervalSince(createdAt))
    }

    // MARK: Adding

    private func createIfNeeded() {
        guard displayID == nil else { return }
        guard Self.otherActiveDisplays().isEmpty else { return }
        if let leftOver = Self.ourOnlineDisplay() {
            // An earlier one that couldn't be removed (the screen was locked): use it.
            displayID = leftOver
            Log.info("Using Notchy's virtual display \(leftOver) left from before", category: "remote")
            return
        }
        guard let created = Self.makeDisplay() else { return }
        display = created.display
        displayID = created.id
        createdAt = Date()
        Log.info("Added a virtual display (\(created.id), \(Self.width)×\(Self.height)): no other display is on", category: "remote")
    }

    // MARK: Removing

    private func removeIfPossible() {
        guard !wanted, let id = displayID else {
            stopWatchingForUnlock()
            return
        }
        guard !Self.screenLocked else {
            watchForUnlock()
            return
        }
        stopWatchingForUnlock()
        displayID = nil
        createdAt = nil
        if display != nil {
            display = nil // its dealloc asks WindowServer to remove it
            Log.info("Removed the virtual display \(id)", category: "remote")
        } else {
            // Left over from an earlier run: nothing here owns it, so it stays until a restart.
            Log.info("Notchy's virtual display \(id) is from an earlier run; a restart removes it", category: "remote")
        }
    }

    private func watchForUnlock() {
        if unlockObserver == nil {
            unlockObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.removeIfPossible() }
            }
        }
        // In case the notification is missed.
        if retryTimer == nil {
            retryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.removeIfPossible() }
            }
        }
    }

    private func stopWatchingForUnlock() {
        if let unlockObserver { DistributedNotificationCenter.default().removeObserver(unlockObserver) }
        unlockObserver = nil
        retryTimer?.invalidate()
        retryTimer = nil
    }

    // MARK: State

    static var screenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) == true || (session["CGSSessionScreenIsLocked"] as? Int) == 1
    }

    private static func displays(online: Bool) -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        let result = online ? CGGetOnlineDisplayList(32, &ids, &count) : CGGetActiveDisplayList(32, &ids, &count)
        guard result == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private static func isOurs(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == vendorID && CGDisplayModelNumber(id) == productID && CGDisplaySerialNumber(id) == serialNumber
    }

    /// Active displays other than Notchy's (with the lid open, the built-in one).
    private static func otherActiveDisplays() -> [CGDirectDisplayID] {
        displays(online: false).filter { !isOurs($0) }
    }

    private static func ourOnlineDisplay() -> CGDirectDisplayID? {
        displays(online: true).first(where: isOurs)
    }

    // MARK: CGVirtualDisplay

    private typealias AllocIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
    private typealias InitWithObjectIMP = @convention(c) (Unmanaged<AnyObject>, Selector, AnyObject) -> Unmanaged<AnyObject>?
    private typealias InitModeIMP = @convention(c) (Unmanaged<AnyObject>, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
    private typealias ApplySettingsIMP = @convention(c) (AnyObject, Selector, AnyObject) -> Bool

    private static func makeDisplay() -> (display: NSObject, id: CGDirectDisplayID)? {
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay"),
              let modeClass = NSClassFromString("CGVirtualDisplayMode"),
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type else {
            Log.warning("This macOS has no CGVirtualDisplay; no virtual display for the phone", category: "remote")
            return nil
        }
        let descriptor = descriptorClass.init()
        let descriptorValues: [(String, Any)] = [
            ("queue", DispatchQueue.main),
            ("name", "Notchy Remote Display"),
            ("maxPixelsWide", width),
            ("maxPixelsHigh", height),
            // A 24-inch 16:10 screen, so macOS picks a sensible scale.
            ("sizeInMillimeters", NSValue(size: NSSize(width: 518, height: 324))),
            ("vendorID", vendorID),
            ("productID", productID),
            ("serialNum", serialNumber),
        ]
        guard setValues(descriptorValues, on: descriptor) else { return nil }

        guard let allocated = alloc(displayClass),
              let (initDisplay, initSelector) = method(displayClass, "initWithDescriptor:", as: InitWithObjectIMP.self),
              let display = initDisplay(allocated, initSelector, descriptor)?.takeRetainedValue() as? NSObject else {
            Log.warning("Couldn't create a virtual display", category: "remote")
            return nil
        }
        guard let allocatedMode = alloc(modeClass),
              let (initMode, modeSelector) = method(modeClass, "initWithWidth:height:refreshRate:", as: InitModeIMP.self),
              let mode = initMode(allocatedMode, modeSelector, width, height, 60)?.takeRetainedValue() else {
            Log.warning("Couldn't describe the virtual display's mode", category: "remote")
            return nil
        }
        let settings = settingsClass.init()
        guard setValues([("hiDPI", UInt32(0)), ("modes", [mode])], on: settings),
              let (apply, applySelector) = method(type(of: display), "applySettings:", as: ApplySettingsIMP.self),
              apply(display, applySelector, settings) else {
            Log.warning("Couldn't apply the virtual display's settings", category: "remote")
            return nil
        }
        guard display.responds(to: NSSelectorFromString("displayID")),
              let id = (display.value(forKey: "displayID") as? NSNumber)?.uint32Value, id != 0 else {
            Log.warning("The virtual display has no display ID", category: "remote")
            return nil
        }
        return (display, id)
    }

    /// KVC on a private class: each setter is checked first, since a missing key would
    /// raise an Objective-C exception.
    private static func setValues(_ values: [(String, Any)], on object: NSObject) -> Bool {
        for (key, value) in values {
            let setter = "set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
            guard object.responds(to: NSSelectorFromString(setter)) else {
                Log.warning("CGVirtualDisplay changed: no \(key) on \(type(of: object))", category: "remote")
                return false
            }
            object.setValue(value, forKey: key)
        }
        return true
    }

    private static func alloc(_ cls: AnyClass) -> Unmanaged<AnyObject>? {
        let selector = NSSelectorFromString("alloc")
        guard let method = class_getClassMethod(cls, selector) else { return nil }
        return unsafeBitCast(method_getImplementation(method), to: AllocIMP.self)(cls, selector)
    }

    private static func method<T>(_ cls: AnyClass, _ name: String, as type: T.Type) -> (T, Selector)? {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, selector) else { return nil }
        return (unsafeBitCast(method_getImplementation(method), to: type), selector)
    }
}
