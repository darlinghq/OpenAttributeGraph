//
//  _AttributeBody.swift
//  OpenAttributeGraph
//
//  Audited for 3.2.1
//  Status: Complete

public import OpenAttributeGraphCxx

/// A protocol for defining computed attributes that automatically update when dependencies change.
///
/// Rules provide a way to create derived attributes that compute their values based on other attributes.
/// When any dependency changes, the rule will automatically recompute its value.
///
///     struct DoubledRule: Rule {
///         typealias Value = Int
///         let source: Attribute<Int>
///
///         var value: Int {
///             source.wrappedValue * 2
///         }
///     }
///
///     @Attribute var count: Int = 5
///     let doubled = Attribute(DoubledRule(source: $count))
///     // doubled.wrappedValue == 10
///
///     count = 10
///     // doubled.wrappedValue automatically becomes 20
///
/// ## Key Features
///
/// - Automatic dependency tracking: Dependencies are discovered automatically when accessed
/// - Lazy evaluation: Values are only computed when needed
/// - Caching: Results are cached until dependencies change
/// - Efficient updates: Only recomputes when dependencies actually change
///
/// ## Implementation Requirements
///
/// Types conforming to `Rule` must provide:
/// - `Value`: The type of value produced by the rule
/// - `value`: A computed property that returns the current value
/// - `initialValue`: An optional initial value (defaults to `nil`)
///
/// ## Advanced Usage
///
/// For rules that need to maintain state between evaluations, see ``StatefulRule``.
/// For rules that can be cached based on their content, make your rule type conform to `Hashable`.
public protocol Rule: _AttributeBody {
    /// The type of value produced by this rule.
    associatedtype Value

    /// An optional initial value to use before the rule is first evaluated.
    static var initialValue: Value? { get }

    /// Computes and returns the current value of the rule.
    var value: Value { get }
}

// MARK: - Rule Protocol default implementation

extension Rule {
    public static var initialValue: Value? { nil }

    public static func _update(_ pointer: UnsafeMutableRawPointer, attribute _: AnyAttribute) {
        let rule = pointer.assumingMemoryBound(to: Self.self)
        let value = rule.pointee.value
        // Verified for 5.0.77
        withUnsafePointer(to: value) { value in
            Graph.setOutputValue(value)
        }
    }

    public static func _updateDefault(_: UnsafeMutableRawPointer) {
        guard let initialValue else {
            return
        }
        // Verified for 5.0.77
        withUnsafePointer(to: initialValue) { value in
            Graph.setOutputValue(value)
        }
    }
}

// MARK: - Rule extension

extension Rule {
    public var attribute: Attribute<Value> {
        Attribute<Value>(identifier: AnyAttribute.current!)
    }

    public var context: RuleContext<Value> {
        RuleContext<Value>(attribute: attribute)
    }

    // GUESS: what Apple compiles into its clients here is not measured, only the bit that the mutation sets.
    @_alwaysEmitIntoClient
    public var bodyChanged: Bool { AnyAttribute.current!.valueState.contains(.selfModified) }
}

// MARK: - Rule extension for Hashable Value

extension Rule where Self: Hashable {
    public func cachedValue(
        options: OAGCachedValueOptions = [],
        owner: AnyAttribute?
    ) -> Value {
        withUnsafePointer(to: self) { bodyPointer in
            Self._cachedValue(options: options, owner: owner, hashValue: hashValue, bodyPtr: bodyPointer) {
                { Self._update($0, attribute: $1) }
            }.pointee
        }
    }

    public func cachedValueIfExists(
        options: OAGCachedValueOptions = [],
        owner: AnyAttribute?
    ) -> Value? {
        withUnsafePointer(to: self) { bodyPointer in
            var flags = OAGChangedValueFlags()
            let value = __OAGGraphReadCachedAttributeIfExists(
                hashValue,
                Metadata(Self.self),
                bodyPointer,
                Metadata(Value.self),
                options,
                owner ?? .nil,
                &flags
            )
            guard let value else { return nil }
            return value.assumingMemoryBound(to: Value.self).pointee
        }
    }

    public static func _cachedValue(
        options: OAGCachedValueOptions = [],
        owner: AnyAttribute?,
        hashValue: Int,
        bodyPtr: UnsafeRawPointer,
        update: AttributeUpdateBlock
    ) -> UnsafePointer<Value> {
        var flags = OAGChangedValueFlags()
        return OAGGraphReadCachedAttribute(
            hashValue,
            Metadata(Self.self),
            bodyPtr,
            Metadata(Value.self),
            options,
            owner ?? .nil,
            &flags
        ) { _ in
            // Only called when no attribute exists for an equal body yet.
            Graph.retainedTypeIndex(
                body: Self.self,
                valueType: Metadata(Value.self),
                flags: Self.flags,
                update: update
            )
        }
        .assumingMemoryBound(to: Value.self)
    }
}

@_silgen_name("OAGGraphReadCachedAttribute")
private func OAGGraphReadCachedAttribute(
    _ hashValue: Int,
    _ bodyType: Metadata,
    _ bodyPointer: UnsafeRawPointer,
    _ valueType: Metadata,
    _ options: OAGCachedValueOptions,
    _ owner: AnyAttribute,
    _ changedValueFlags: UnsafeMutablePointer<OAGChangedValueFlags>,
    _ makeIndex: (GraphContext?) -> Int
) -> UnsafeRawPointer
