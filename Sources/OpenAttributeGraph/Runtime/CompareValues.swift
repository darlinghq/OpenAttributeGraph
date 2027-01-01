//
//  CompareValues.swift
//  OpenAttributeGraph
//
//  Audited for 3.2.1
//  Status: Complete

public import OpenAttributeGraphCxx

@_silgen_name("OAGCompareValues")
private func OAGCompareValues(
    lhs: UnsafeRawPointer,
    rhs: UnsafeRawPointer,
    type: Any.Type,
    options: ComparisonOptions
) -> Bool

/// Compares two values using the specified comparison mode.
public func compareValues<Value>(_ lhs: Value, _ rhs: Value, mode: ComparisonMode = .equatableAlways) -> Bool {
    compareValues(lhs, rhs, options: [.init(mode: mode), .copyOnWrite])
}

/// Compares two values using the specified comparison options.
public func compareValues<Value>(_ lhs: Value, _ rhs: Value, options: ComparisonOptions) -> Bool {
    withUnsafePointer(to: lhs) { p1 in
        withUnsafePointer(to: rhs) { p2 in
            OAGCompareValues(lhs: p1, rhs: p2, type: Value.self, options: options)
        }
    }
}

extension ComparisonOptions {
    public init(mode: ComparisonMode) {
        self.init(rawValue: numericCast(mode.rawValue))
    }
}

// GUESS: Apple's values are compiled into its clients and are not measured. Only their order is assumed.
extension ComparisonPriority {
    @_alwaysEmitIntoClient
    public static var low: ComparisonPriority { ComparisonPriority(rawValue: 0) }

    @_alwaysEmitIntoClient
    public static var `default`: ComparisonPriority { ComparisonPriority(rawValue: 1) }

    @_alwaysEmitIntoClient
    public static var high: ComparisonPriority { ComparisonPriority(rawValue: 2) }
}
