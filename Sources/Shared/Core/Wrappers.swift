import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Newer macOS SDKs declare a SwiftUI *macro* named `State` next to the
// property-wrapper type. A plain `@State` then resolves to the macro, whose
// implementation (SwiftUIMacros) ships only with full Xcode — so building
// with the Command Line Tools' `swift build` fails. A type alias can only
// name the wrapper type, never the macro, so these build with either
// toolchain and behave exactly like the originals.
typealias ViewState<Value> = SwiftUI.State<Value>
typealias ViewEnvironment<Value> = SwiftUI.Environment<Value>
typealias ViewBinding<Value> = SwiftUI.Binding<Value>
typealias ViewBindable<Value: AnyObject & Observable> = SwiftUI.Bindable<Value>
typealias ViewAppStorage<Value> = SwiftUI.AppStorage<Value>
#if os(macOS)
typealias AppDelegateAdaptor<Delegate: NSObject & NSApplicationDelegate> = SwiftUI.NSApplicationDelegateAdaptor<Delegate>
#else
typealias AppDelegateAdaptor<Delegate: NSObject & UIApplicationDelegate> = SwiftUI.UIApplicationDelegateAdaptor<Delegate>
#endif
