import RoveriOS
import Foundation
import React
import os.log

@objc(NativeRover)
class NativeRover: NSObject {
    private static var shared: NativeRover? = nil
    private static var pendingGlobalSend: [String] = []
    private static var pendingGlobalSendLock = NSLock()
    private static var pendingGlobalSendDidUpdate: () -> () = { }
    
    @objc(initBackgroundCollection:)
    static func initBackgroundCollection(timeInterval: TimeInterval) {
        Rover.shared.scheduleBackgroundCollections(interval: timeInterval,
                                                   collectionWillStart: { taskIdentifier in
            struct Args: Codable {
                var taskIdentifier: String
            }
            let args = Args(taskIdentifier: taskIdentifier)
            guard let argsJson = try? args.json() else { return }
            pendingGlobalSendLock.lock()
            NativeRover.pendingGlobalSend.append(argsJson)
            pendingGlobalSendLock.unlock()
            
            pendingGlobalSendDidUpdate()
        },
                                                   collectionWillFinish: { taskIdentifier, connections in
            struct Args: Codable {
                var taskIdentifier: String
                var connections: [RoveriOS.Connection]
            }
            let args = Args(taskIdentifier: taskIdentifier,
                            connections: connections)
            guard let argsJson = try? args.json() else { return }
            pendingGlobalSendLock.lock()
            NativeRover.pendingGlobalSend.append(argsJson)
            pendingGlobalSendLock.unlock()
            
            pendingGlobalSendDidUpdate()
        })
    }
        
    // Guards all mutable state below. Delegate callbacks arrive on the
    // main thread (via JSRoverDelegate) while sendResult/nextEvent arrive
    // on the RN module queue, so every read/write of these collections
    // must be performed while holding this lock.
    private let lock = NSLock()

    private var delegates: [String: JSRoverDelegate] = [:]

    private var nextEventResolveBlock: RCTPromiseResolveBlock?
    private var nextEventRejectBlock: RCTPromiseRejectBlock?

    private var pendingSend: [String] = []
    // Keyed by a unique per-event identifier (not delegateUUID) so that
    // multiple in-flight events for the same delegate cannot overwrite
    // each other's return callbacks.
    private var pendingResults: [String: (String?, String?) -> ()] = [:]
    private var eventIDToDelegate: [String: String] = [:]

    override init() {
      super.init()

      NativeRover.shared = self
    }

    func remove(delegateUUID: String) {
        lock.lock()
        delegates[delegateUUID] = nil
        for (eventID, delegate) in eventIDToDelegate where delegate == delegateUUID {
            pendingResults[eventID] = nil
            eventIDToDelegate[eventID] = nil
        }
        lock.unlock()
    }

    func send(_ delegateUUID: String,
              _ argsJson: String,
              _ returnCallback: @escaping (String?, String?) -> ()) {
        let eventID = UUID().uuidString
        guard let eventJson = injectingEventID(argsJson, eventID) else {
            return returnCallback(nil, "failed to encode event")
        }

        lock.lock()
        if delegates[delegateUUID] == nil {
            lock.unlock()
            return returnCallback(nil, "delegateUUID \(delegateUUID) does not exist")
        }

        pendingResults[eventID] = returnCallback
        eventIDToDelegate[eventID] = delegateUUID
        pendingSend.append(eventJson)
        lock.unlock()

        checkSendQueue()
    }

    func injectingEventID(_ argsJson: String, _ eventID: String) -> String? {
        guard let data = argsJson.data(using: .utf8),
              var event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        event["eventID"] = eventID

        guard let eventData = try? JSONSerialization.data(withJSONObject: event) else {
            return nil
        }
        return String(data: eventData, encoding: .utf8)
    }

    // MARK: - INTERNAL

    func checkSendQueue() {
        var eventToSend: String?
        var resolveBlock: RCTPromiseResolveBlock?

        lock.lock()
        if pendingSend.isEmpty == false, let resolve = nextEventResolveBlock {
            nextEventResolveBlock = nil
            nextEventRejectBlock = nil
            eventToSend = pendingSend.removeFirst()
            resolveBlock = resolve
        }
        lock.unlock()

        // Resolve the promise outside the lock so the RN bridge can freely
        // re-enter the module (e.g. sendResult) without deadlocking.
        if let eventToSend = eventToSend, let resolveBlock = resolveBlock {
            resolveBlock(eventToSend)
        }
    }
    
    @objc(uuidv4:)
    func uuidv4(response: @escaping RCTResponseSenderBlock) {
        response([UUID().uuidString])
    }
    
    @objc(sendResult:argsJson:error:)
    func sendResult(
        eventID: String,
        argsJson: String?,
        error: String?
    ) {
        lock.lock()
        let pendingResult = pendingResults.removeValue(forKey: eventID)
        eventIDToDelegate[eventID] = nil
        lock.unlock()

        // Invoke the callback outside the lock; it may re-enter the module
        // (e.g. roverDidFinish removes the delegate).
        if let pendingResult = pendingResult {
            pendingResult(argsJson, error)
        }
    }

    @objc(nextEvent:withRejecter:)
    func nextEvent(
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        lock.lock()
        nextEventResolveBlock = resolve
        nextEventRejectBlock = reject
        lock.unlock()

        checkSendQueue()
    }
        
    // MARK: - PUBLIC
    
    @objc(featureFlags:withRejecter:)
    func featureFlags(
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        guard let result = try? Rover.shared.featureFlags.json() else {
            return reject("ERROR", "Failed to serialize feature flags", nil)
        }
        return resolve(result)
    }
    
    @objc(coreVersion:withRejecter:)
    func coreVersion(
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        resolve(Rover.shared.coreVersion)
    }
    
    @objc(version:withRejecter:)
    func version(
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        resolve(Rover.shared.version)
    }
    
    @objc(syslog:withResolver:withRejecter:)
    func syslog(
        message: String,
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        os_log("ROVER: %{public}@", message)
        resolve(message)
    }

    @objc(didScheduleBackgroundCollections:withRejecter:)
    func didScheduleBackgroundCollections(
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        NativeRover.pendingGlobalSendDidUpdate = {
            // Drain the global queue into a local buffer while holding only
            // the global lock, then move it into the instance queue under
            // only the instance lock, so the two locks are never held at once.
            NativeRover.pendingGlobalSendLock.lock()
            let events = NativeRover.pendingGlobalSend
            NativeRover.pendingGlobalSend = []
            NativeRover.pendingGlobalSendLock.unlock()

            self.lock.lock()
            for event in events {
                self.pendingSend.append(event)
            }
            self.lock.unlock()

            self.checkSendQueue()
        }
        
        NativeRover.pendingGlobalSendDidUpdate()
        
        resolve("")
    }
    
    @objc(configure:withResolver:withRejecter:)
    func configure(
        argsJson: String,
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        struct Args: Codable {
            var licenseKey: String
            var environment: String
            var deviceId: String?
            var maxConcurrentCollections: Int?
        }
        guard let args: Args = try? argsJson.decoded() else {
            return reject("ERROR", argsJson.decodedError(Args.self), nil)
        }
        
        guard let roverEnvironment = Rover.Environment(rawValue: args.environment) else {
            return reject("ERROR", "Unknown environment: \(args.environment)", nil)
        }
        Rover.shared.configure(licenseKey: args.licenseKey,
                               environment: roverEnvironment,
                               deviceId: args.deviceId ?? "unknown",
                               maxConcurrentCollections: args.maxConcurrentCollections ?? 4,
                               suppressVersionNotice: false) { merchants, error in
            if let error = error {
                return reject("ERROR", error, nil)
            }
            guard let result = try? merchants.json() else {
                return reject("ERROR", "Failed to serialize merchants", nil)
            }
            return resolve(result)
        }
    }
    
    @objc(collect:delegateUUID:withResolver:withRejecter:)
    func collect(argsJson: String,
                 delegateUUID: String,
                 resolve: @escaping RCTPromiseResolveBlock,
                 reject: @escaping RCTPromiseRejectBlock
    ) {
        struct Args: Codable {
            var userId: String?
            var account: String?
            var password: String?
            var cookiesBase64: String?
            var merchantId: Int
            var javascript: Data?
            var javascriptUrl: String?
            var javascriptVersion: Int?
            var fromDate: Date
            var toDate: Date?
            var tier1BatchSize: Int?
            var tier2BatchSize: Int?
            var tier3BatchSize: Int?
            var receiptsBatchSize: Int?
            var collectItemInfo: Bool?
            var collectSourceData: Bool?
            var isEphemeral: Bool?
            var isConnectionOnly: Bool?
            var hasBackend: Bool?
            var allowUserInteractionRequired: Bool?
            var appInfo: String?
            var featureFlags: [String]?
            var overrideMimicDesktopIfPossible: Bool?
            var overrideWebviewBlockImageLoading: Bool?
        }
        guard let args: Args = try? argsJson.decoded() else {
            return reject("ERROR", argsJson.decodedError(Args.self), nil)
        }
        guard delegateUUID.isEmpty == false else {
            return reject("ERROR", "invalid delegate uuid", nil)
        }

        let delegate = JSRoverDelegate(uuid: delegateUUID,
                                       nativeRover: self)

        lock.lock()
        if delegates[delegateUUID] != nil {
            lock.unlock()
            return reject("ERROR", "delegateUUID \(delegateUUID) already exists", nil)
        }
        delegates[delegateUUID] = delegate
        lock.unlock()

        Rover.shared.collect(userId: args.userId,
                             account: args.account,
                             password: args.password,
                             cookiesBase64: args.cookiesBase64,
                             merchantId: args.merchantId,
                             javascript: args.javascript,
                             javascriptUrl: args.javascriptUrl,
                             javascriptVersion: args.javascriptVersion,
                             fromDate: args.fromDate,
                             toDate: args.toDate,
                             serviceGroupRequests: nil,
                             tier1BatchSize: args.tier1BatchSize ?? 16,
                             tier2BatchSize: args.tier2BatchSize ?? 16,
                             tier3BatchSize: args.tier3BatchSize ?? 16,
                             receiptsBatchSize: args.receiptsBatchSize ?? 8,
                             collectItemInfo: args.collectItemInfo ?? false,
                             collectSourceData: args.collectSourceData ?? false,
                             isEphemeral: args.isEphemeral ?? false,
                             isConnectionOnly: args.isConnectionOnly ?? false,
                             hasBackend: args.hasBackend ?? false,
                             allowUserInteractionRequired: args.allowUserInteractionRequired ?? true,
                             appInfo: args.appInfo,
                             featureFlags: args.featureFlags,
                             overrideMimicDesktopIfPossible: args.overrideMimicDesktopIfPossible,
                             overrideWebviewBlockImageLoading: args.overrideWebviewBlockImageLoading,
                             delegate: delegate)
        resolve(nil)
    }
    
    @objc(cancel:withResolver:withRejecter:)
    func cancel(
        argsJson: String,
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        struct Args: Codable {
            var sessionUUID: String
        }
        guard let args: Args = try? argsJson.decoded() else {
            return reject("ERROR", argsJson.decodedError(Args.self), nil)
        }
        Rover.shared.cancel(sessionUUID: args.sessionUUID) { (error) in
            if let error = error {
                return reject("ERROR", error, nil)
            }
            return resolve(nil)
        }
    }
    
    @objc(cancelAll:withRejecter:)
    func cancelAll(
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        Rover.shared.cancelAll() { (error) in
            if let error = error {
                return reject("ERROR", error, nil)
            }
            return resolve(nil)
        }
    }
    
    @objc(preconfig:delegateUUID:withResolver:withRejecter:)
    func preconfig(argsJson: String,
                   delegateUUID: String,
                   resolve: @escaping RCTPromiseResolveBlock,
                   reject: @escaping RCTPromiseRejectBlock
    ) {
        struct Args: Codable {
            var userId: String?
            var merchantId: Int?
            var javascript: Data?
            var javascriptUrl: String?
            var javascriptVersion: Int?
        }
        guard let args: Args = try? argsJson.decoded() else {
            return reject("ERROR", argsJson.decodedError(Args.self), nil)
        }
        guard delegateUUID.isEmpty == false else {
            return reject("ERROR", "invalid delegate uuid", nil)
        }

        lock.lock()
        let delegateExists = delegates[delegateUUID] != nil
        lock.unlock()
        if delegateExists {
            return reject("ERROR", "delegateUUID \(delegateUUID) already exists", nil)
        }

        let delegate = JSRoverDelegate(uuid: delegateUUID,
                                       nativeRover: self)

        Rover.shared.preconfig(userId: args.userId,
                               merchantId: args.merchantId,
                               javascript: args.javascript,
                               javascriptUrl: args.javascriptUrl,
                               javascriptVersion: args.javascriptVersion,
                               delegate: delegate) { result, error in
            if let error = error {
                return reject("ERROR", error, nil)
            }
            return resolve(result)
        }
    }
    
    @objc(connections:withRejecter:)
    func connections(
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        Rover.shared.connections { connections in
            guard let connectionsJson = try? connections.json() else {
                return reject("ERROR", "failed to serialize connections", nil)
            }
            return resolve(connectionsJson)
        }
    }
    
    @objc(remove:withResolver:withRejecter:)
    func remove(
        argsJson: String,
        resolve: @escaping RCTPromiseResolveBlock,
        reject: @escaping RCTPromiseRejectBlock
    ) {
        struct Args: Codable {
            var account: String
            var merchantId: Int
        }
        guard let args: Args = try? argsJson.decoded() else {
            return reject("ERROR", argsJson.decodedError(Args.self), nil)
        }

        Rover.shared.remove(account: args.account,
                            merchantId: args.merchantId) {
            return resolve(nil)
        }
    }
    
}
