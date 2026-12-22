import SwiftUI

/// `@State` without the macro. In the macOS 27 SDK, `@State` is a macro
/// whose plugin ships only with Xcode, so a Command Line Tools build fails on
/// it. Wrapping `State` itself keeps SwiftUI's storage and invalidation:
/// SwiftUI finds the inner `State` through this `DynamicProperty`.
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    private let storage: State<Value>

    init(wrappedValue: Value) {
        storage = State(initialValue: wrappedValue)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> { storage.projectedValue }
}
