import Foundation

// MARK: Fields by name

/// How a value's field is read by name, set by the host for the length of a
/// call that takes a key path: the host knows what a record, a struct or an
/// object has.
///
/// It belongs to the thread that set it, because a call runs on one thread
/// from start to finish and interpreters run on threads of their own: a
/// reader shared by all would be another interpreter's.
enum FieldAccess {
    private final class Box {
        let reader: (Value, Expr.KeyPathComponent) -> Value
        init(_ reader: @escaping (Value, Expr.KeyPathComponent) -> Value) { self.reader = reader }
    }

    private static let key = "SwiitKit.FieldAccess.reader"

    static var reader: ((Value, Expr.KeyPathComponent) -> Value)? {
        get { (Thread.current.threadDictionary[key] as? Box)?.reader }
        set { Thread.current.threadDictionary[key] = newValue.map(Box.init) }
    }
}

extension Value {
    /// A field by name, nil as `.nothing`: what a key path over values
    /// (`\Value.[field: "size"]`) reads, so a Swift function taking a
    /// `KeyPath<Element, V>` works on Swiit's values as on Swift's.
    subscript(field component: Expr.KeyPathComponent) -> Value {
        FieldAccess.reader?(self, component) ?? .nothing
    }
}
