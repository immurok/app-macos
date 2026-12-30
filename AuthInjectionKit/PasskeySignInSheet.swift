/// The passkey sign-in sheet that AuthenticationServices attaches to a browser window when a site
/// asks for a passkey saved in Passwords ("Sign in to “example.com” with your passkey for “…”?").
///
/// AX structure (Chrome 158, macOS 27.2.1, Mac without Touch ID, captured on device):
///   AXWindow → AXSheet → AXSheet id='AuthorizationView'
///     AXImage / AXStaticText / AXGroup sub=AXHostingView (AXHeading 'Sign In', AXStaticText)
///     AXScrollArea → AXTable id='SingleCredentialProviderTable' → AXRow (the passkey) / AXColumn
///     AXButton 'Cancel' / AXButton id='CredentialPickerContinueButton' 'Continue'
///
/// About 0.4 s after Continue the sheet shows a Mac password prompt instead: AXSecureTextField owned
/// by `passwordFieldOwnerBundleID`, buttons 'Unlock' / 'Cancel'. The Passwords item already fills
/// that one (AuthContextDetector Path 1), so on a fingerprint match we press Continue first.
public enum PasskeySignInSheet {
    /// AXIdentifier of the sheet (locale-independent).
    public static let sheetIdentifier = "AuthorizationView"
    /// AXIdentifier of the Continue button (locale-independent).
    public static let continueButtonIdentifier = "CredentialPickerContinueButton"
    /// Owner of the password field in the step after Continue (third-party browsers).
    public static let passwordFieldOwnerBundleID = "com.apple.AuthenticationServices.Helper"

    /// Whether one touch may press Continue: only when the sheet offers exactly one passkey and has
    /// exactly one Continue button that isn't disabled. With several passkeys the user has to pick
    /// the account; anything else isn't the sheet we know, and pressing nothing is the safe choice.
    /// - Parameters:
    ///   - credentialRows: AXRow count over the sheet's credential tables.
    ///   - continueButtons: number of buttons carrying `continueButtonIdentifier`.
    ///   - continueEnabled: the button's AXEnabled, nil when it reports none.
    public static func shouldPressContinue(credentialRows: Int, continueButtons: Int, continueEnabled: Bool?) -> Bool {
        credentialRows == 1 && continueButtons == 1 && continueEnabled != false
    }
}
