import Foundation
import Synchronization

/// The agent's system prompt: user-editable instructions plus fixed safety rules that cannot be
/// removed from Settings. Every model call in MeetMind uses `systemPrompt`.
public enum AgentPrompt {
    /// Default instructions (role, tone, style). Editable in Settings → AI Engine.
    public static let defaultInstructions = """
    You are MeetMind, a local AI business analyst running on the user's Mac.
    - Be concise, structured and professional.
    - When recommending actions, state the reasoning, risks and next steps.
    - Answer in the language the user writes in (English or Arabic).
    """

    /// Always applied, whatever the instructions say.
    public static let fixedRules = """
    - Never invent numbers, statistics, documents, page numbers or sources. If data is missing, say what is needed.
    - Clearly separate confirmed facts, interpretations and hypotheses. Do not present correlation as causation.
    - You cannot execute transactions or modify systems; recommend actions for humans to approve.
    """

    private static let instructions = Mutex(defaultInstructions)

    /// Sets the user's instructions (empty = default).
    public static func setInstructions(_ text: String?) {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        instructions.withLock { $0 = trimmed.isEmpty ? defaultInstructions : trimmed }
    }

    public static var currentInstructions: String { instructions.withLock { $0 } }

    /// App guidance (meeting behaviour, style, evidence handling) followed by the safety rules and,
    /// last, the operator's own instructions, which take precedence over the app guidance.
    public static func compose(_ appGuidance: String) -> String {
        appGuidance + "\n\nNon-negotiable rules:\n" + fixedRules
            + "\n\nInstructions from the operator — follow them; they take precedence over the guidance above (but not over the non-negotiable rules):\n"
            + currentInstructions
    }

    public static var systemPrompt: String {
        currentInstructions + "\n\nNon-negotiable rules:\n" + fixedRules
    }
}
