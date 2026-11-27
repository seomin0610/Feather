//
//  CSAPPlatformState.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation

final class CSAPPlatformState {

    private var _nextCFHandle: UInt64 = 0x4000_0000

    private var _cfStringStore: [UInt64: String] = [:]
    private var _cfDataStore: [UInt64: [UInt8]] = [:]
    private var _cfDictionaryStore: [UInt64: [UInt64: UInt64]] = [:]

    func createCFString(_ value: String) -> UInt64 {
        let handle = _nextCFHandle
        _nextCFHandle += 1
        _cfStringStore[handle] = value
        return handle
    }

    func getCFString(_ handle: UInt64) -> String? {
        _cfStringStore[handle]
    }

    func createCFData(_ value: [UInt8]) -> UInt64 {
        let handle = _nextCFHandle
        _nextCFHandle += 1
        _cfDataStore[handle] = value
        return handle
    }

    func getCFData(_ handle: UInt64) -> [UInt8]? {
        _cfDataStore[handle]
    }

    func releaseCFObject(_ handle: UInt64) {
        _cfStringStore.removeValue(forKey: handle)
        _cfDataStore.removeValue(forKey: handle)
        _cfDictionaryStore.removeValue(forKey: handle)
    }

    struct SysctlIdentity {
        var hwModel: String = "Mac14,2"
        var osProductVersion: String = "14.5"
        var osBuildVersion: String = "23F79"
        var kernOSType: String = "Darwin"
        var kernOSRelease: String = "23.5.0"
        var hwMachine: String = "arm64"
        var hwMemSize: UInt64 = 17_179_869_184
    }

    var sysctlIdentity = SysctlIdentity()

    private var _onceControls: Set<UInt64> = []

    func pthreadOnceCheck(_ control: UInt64) -> Bool {
        _onceControls.insert(control).inserted
    }

    private var _dlopenHandles: [String: UInt64] = [:]
    private var _nextDlopenHandle: UInt64 = 0x8000_0000

    func dlopenHandle(for name: String) -> UInt64 {
        if let existing = _dlopenHandles[name] { return existing }
        let handle = _nextDlopenHandle
        _nextDlopenHandle += 1
        _dlopenHandles[name] = handle
        return handle
    }

    var resolvedSymbols: [String: UInt64] = [:]

    private var _dispatchOncePredicates: Set<UInt64> = []

    func dispatchOnceCheck(_ predicate: UInt64) -> Bool {
        _dispatchOncePredicates.insert(predicate).inserted
    }
}
