import SwiftUI

/// `@State`, by a name the macOS 27 SDK does not turn into a macro.
///
/// From that SDK on, `@State` expands through a compiler plugin, `SwiftUIMacros`, which Apple ships
/// inside Xcode and not in the Command Line Tools. With `swiftly` alone every `@State` stopped
/// compiling: "external macro implementation type 'SwiftUIMacros.StateMacro' could not be found".
/// The property wrapper underneath is still there and still public, and this names it directly.
///
/// What is lost is what the macro adds: a default value is evaluated every time the view struct is
/// made, as it always was. Nothing expensive goes in a default; see `AppState.updater`.
typealias LocalState<Value> = SwiftUI.State<Value>
