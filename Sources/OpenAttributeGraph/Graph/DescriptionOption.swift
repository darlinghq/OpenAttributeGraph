//
//  DescriptionOption.swift
//  OpenAttributeGraph

#if canImport(Darwin)
public import CoreFoundation
public import OpenAttributeGraphCxx

// Swift gives a wrapper of a CFString no bridging of its own: without this an option used as the key of an
// NSDictionary is an opaque box, which Graph.description does not find.
extension DescriptionOption: @retroactive _ObjectiveCBridgeable {
    public typealias _ObjectiveCType = CFString

    public static func _forceBridgeFromObjectiveC(_ source: CFString, result: inout DescriptionOption?) {
        let isString = _conditionallyBridgeFromObjectiveC(source, result: &result)
        precondition(isString, "not a string")
    }

    // A cast to a Core Foundation type is not checked, so any object can arrive here.
    public static func _conditionallyBridgeFromObjectiveC(_ source: CFString, result: inout DescriptionOption?) -> Bool {
        guard CFGetTypeID(source) == CFStringGetTypeID() else {
            result = nil
            return false
        }
        result = DescriptionOption(rawValue: source)
        return true
    }
}
#endif
