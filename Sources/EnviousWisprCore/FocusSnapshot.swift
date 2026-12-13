/// Empty placeholder kept only because `PromptBuildInput.focusSnapshot` still names the type.
/// Nothing populates or reads it: that field is always nil. The planned AX context capture
/// never shipped (#4481 removed the unused fields). Removing this type and that field together
/// is a follow-up.
public struct FocusSnapshot: Sendable {}
