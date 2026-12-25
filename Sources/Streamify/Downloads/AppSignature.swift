import Foundation
import ObjectiveC

// Part of Security.framework on iOS, but missing from its Swift module.
@_silgen_name("SecTaskCreateFromSelf") private func SecTaskCreateFromSelf(_ allocator: CFAllocator?) -> Unmanaged<AnyObject>?
@_silgen_name("SecTaskCopyValueForEntitlement") private func SecTaskCopyValueForEntitlement(
    _ task: AnyObject, _ name: CFString, _ error: UnsafeMutableRawPointer?
) -> Unmanaged<AnyObject>?

enum AppSignature {
    /// The app ID that the app was signed with, without the team in front. Sideloading tools often use another one
    /// than the bundle ID, and iOS goes by this one.
    static let appID: String? = {
        guard let task = SecTaskCreateFromSelf(nil)?.takeRetainedValue(),
              let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil)?.takeRetainedValue() as? String,
              let dot = value.firstIndex(of: ".") else { return nil }
        let id = String(value[value.index(after: dot)...])
        return id.isEmpty || id.contains("*") ? nil : id
    }()
}

/// The names that background tasks may have. The list in Info.plist is written before the app is signed,
/// so it can't know the ID that the app ends up with. Names under that ID are added while the app runs.
@MainActor
enum PermittedTasks {
    private static let key = "BGTaskSchedulerPermittedIdentifiers"
    private static let written = Bundle.main.object(forInfoDictionaryKey: key) as? [String] ?? []
    nonisolated private static let added = Locked<[String]>([])
    private static var isExtended = false

    /// What a name can start with, the most promising first.
    static let prefixes: [String] = {
        let own = [AppSignature.appID, Bundle.main.bundleIdentifier].compactMap { $0.map { $0 + ".downloads." } }
        var result: [String] = []
        for prefix in own + written.filter({ $0.hasSuffix(".*") }).map({ String($0.dropLast()) }) where !result.contains(prefix) { result.append(prefix) }
        return result
    }()

    static func allow(_ name: String, prefix: String) {
        if !isExtended { extend() }
        added.value = [prefix + "*", name]
    }

    /// The scheduler reads the list through these two methods.
    private static func extend() {
        isExtended = true
        let key = key, written = written
        let list: @Sendable () -> [String] = { written + added.value.filter { !written.contains($0) } }

        let dictionary = #selector(getter: Bundle.infoDictionary)
        if let method = class_getInstanceMethod(Bundle.self, dictionary) {
            typealias Function = @convention(c) (AnyObject, Selector) -> NSDictionary?
            let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
            let replacement: @convention(block) (Bundle) -> NSDictionary? = { bundle in
                guard let info = original(bundle, dictionary) else { return nil }
                guard bundle === Bundle.main, let copy = info.mutableCopy() as? NSMutableDictionary else { return info }
                copy[key] = list()
                return copy
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }

        let object = #selector(Bundle.object(forInfoDictionaryKey:))
        if let method = class_getInstanceMethod(Bundle.self, object) {
            typealias Function = @convention(c) (AnyObject, Selector, NSString) -> AnyObject?
            let original = unsafeBitCast(method_getImplementation(method), to: Function.self)
            let replacement: @convention(block) (Bundle, NSString) -> AnyObject? = { bundle, name in
                if bundle === Bundle.main, name as String == key { return list() as NSArray }
                return original(bundle, object, name)
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
    }
}
