import SwiftUI

/// SwiftUI's `State` property wrapper, reached through an alias. In this SDK `@State` also
/// names a macro, and the macro plugin ships only with full Xcode: with the Command Line
/// Tools alone `@State` does not compile, the property wrapper itself works fine.
typealias ViewState = SwiftUI.State
