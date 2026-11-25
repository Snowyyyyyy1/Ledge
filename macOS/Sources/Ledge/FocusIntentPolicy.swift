import Foundation

/// Guards the final focus write of an expand transaction against a newer user
/// choice of frontmost application.
///
/// The animation token/generation only says that Ledge's operation is still
/// internally current. It does not say that the user stayed with the target
/// app while the window was moving. A different frontmost PID therefore
/// cancels the final window-level focus write; the geometry may still finish.
enum FocusIntentPolicy {
    static func shouldWriteExpandFocus(expectedPID: pid_t, frontmostPID: pid_t?) -> Bool {
        frontmostPID == expectedPID
    }
}
