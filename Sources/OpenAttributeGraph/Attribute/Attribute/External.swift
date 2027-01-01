//
//  External.swift
//  OpenAttributeGraph
//
//  Audited for 3.2.1
//  Status: Complete

@frozen
public struct External<Value> {
    public init() {}
}

// MARK: - _AttributeBody

extension External: _AttributeBody {
    public static var comparisonMode: ComparisonMode { .equatableAlways }

    public static var flags: Flags { [] }

    public static func _update(_: UnsafeMutableRawPointer, attribute _: AnyAttribute) {}
}

// MARK: CustomStringConvertible

extension External: CustomStringConvertible {
    public var description: String { Metadata(Value.self).description }
}

// MARK: - _External

/// The body type that Apple gives its external attributes. Attributes made here have ``External`` instead.
public struct _External {}

extension _External: _AttributeBody {
    @_alwaysEmitIntoClient
    public static var comparisonMode: ComparisonMode { .equatableAlways }

    @_alwaysEmitIntoClient
    public static var flags: Flags { [] }
}

extension _External: CustomStringConvertible {
    public var description: String { "Set from outside" }
}
