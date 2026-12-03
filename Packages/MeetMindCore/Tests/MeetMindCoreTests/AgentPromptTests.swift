import Foundation
import Testing
@testable import MeetMindCore

@Suite("Operator instructions take precedence")
struct AgentPromptPrecedenceTests {
    @Test func operatorInstructionsComeLastAndLabelsAreRemoved() {
        // Uses whatever instructions are current (other tests may change them) — only the order matters.
        let prompt = AgentPrompt.compose("Put [D1] after a sentence that uses that evidence.")
        let guidance = prompt.range(of: "Put [D1]")!.lowerBound
        let operatorPart = prompt.range(of: "Instructions from the operator")!.lowerBound
        #expect(guidance < operatorPart)
        #expect(prompt.range(of: "Non-negotiable rules")!.lowerBound < operatorPart)
        #expect(prompt.hasSuffix(AgentPrompt.currentInstructions))
        #expect(MeetingIntelligence.stripCitations("Home finance is Shariah compliant [D1][D2]. Timeouts rose [K3, K4].")
                == "Home finance is Shariah compliant. Timeouts rose.")
    }
}
