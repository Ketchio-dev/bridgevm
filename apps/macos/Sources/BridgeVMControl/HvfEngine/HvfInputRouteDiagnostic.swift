extension HvfSessionInputRouter {
    /// Names why a display press did not take the ordered path, in the characters the T17 display
    /// diagnostic keeps (letters, digits, '-', '=', space): whether the router was owned, how far
    /// negotiation got and whether the session was an attachment.
    func routeDiagnostic(attached: Bool) -> String {
        [eligible ? "owned" : "unowned", "\(state)", activated ? "active" : "inactive", fallback ? "fallback" : nil,
         failed ? "failed" : nil, attached ? "attached" : nil].compactMap { $0 }.joined(separator: "-")
    }
}
