import Foundation
import NotchGateKit
import Testing
@testable import NotchGate

@Suite("Feature models")
@MainActor
struct FeatureModelTests {
    private func prompt(multiSelect: Bool) -> QuestionPrompt {
        QuestionPrompt(
            questions: [Question(
                header: nil,
                text: "Which?",
                options: [.init(label: "A", detail: nil), .init(label: "B", detail: nil), .init(label: "C", detail: nil)],
                multiSelect: multiSelect
            )],
            originalInput: .object(["questions": .array([])])
        )
    }

    @Test func singleSelectReplacesChoice() {
        let form = QuestionFormModel(prompt: prompt(multiSelect: false))
        #expect(form.answers == nil)
        form.toggle(.init(label: "A", detail: nil))
        form.toggle(.init(label: "B", detail: nil))
        #expect(form.answers == ["Which?": "B"])
    }

    @Test func multiSelectJoinsInPresentedOrderWithOther() {
        let form = QuestionFormModel(prompt: prompt(multiSelect: true))
        form.toggle(.init(label: "C", detail: nil))
        form.toggle(.init(label: "A", detail: nil))
        form.toggleOther()
        form.otherText["Which?"] = "  D  "
        #expect(form.answers == ["Which?": "A, C, D"])
    }

    @Test func answersAreMergedIntoToolInput() {
        let input = prompt(multiSelect: false).input(withAnswers: ["Which?": "A"])
        #expect(input["answers"] == .object(["Which?": .string("A")]))
        #expect(input["questions"] != nil)
    }

    @Test func elicitationValidatesAndTypesValues() {
        let form = ElicitationFormModel(prompt: ElicitationPrompt(
            server: "srv", message: "", url: nil,
            fields: [
                ElicitationField(id: "name", title: "Name", detail: nil, kind: .text, isRequired: true, defaultValue: nil),
                ElicitationField(id: "count", title: "Count", detail: nil, kind: .integer, isRequired: false, defaultValue: .number(2)),
                ElicitationField(id: "ok", title: "OK", detail: nil, kind: .boolean, isRequired: false, defaultValue: .bool(true)),
            ]
        ))
        #expect(!form.isValid)
        form.text["name"] = "alice"
        #expect(form.isValid)
        #expect(form.content == .object(["name": .string("alice"), "count": .number(2), "ok": .bool(true)]))
        form.text["count"] = "two"
        #expect(!form.isValid)
    }

    private func numberForm(_ kind: ElicitationField.Kind, default value: JSONValue?) -> ElicitationFormModel {
        ElicitationFormModel(prompt: ElicitationPrompt(
            server: "srv", message: "", url: nil,
            fields: [ElicitationField(id: "n", title: "N", detail: nil, kind: kind, isRequired: true, defaultValue: value)]
        ))
    }

    @Test func integerDefaultOutsideIntRangeDoesNotCrash() {
        // 1e19 is past Int.max; an MCP server is free to send it.
        for huge in [1e19, -1e19, .greatestFiniteMagnitude] {
            let form = numberForm(.integer, default: .number(huge))
            #expect(form.text["n"] == "")
            #expect(!form.isValid)
        }
        #expect(numberForm(.integer, default: .number(-7)).content == .object(["n": .number(-7)]))
        #expect(numberForm(.integer, default: .number(2.9)).text["n"] == "2")
    }

    @Test func nonFiniteNumbersAreInvalidInput() throws {
        let form = numberForm(.number, default: .number(1.5))
        #expect(form.content == .object(["n": .number(1.5)]))
        // Double("nan") succeeds, but JSON can't carry it: the reply would never be sent.
        for raw in ["nan", "NaN", "inf", "-inf", "infinity", "1e999"] {
            form.text["n"] = raw
            #expect(!form.isValid, "\(raw)")
            #expect(form.content == .object([:]), "\(raw)")
            _ = try JSONEncoder.bridge.encode(BridgeDecision.elicitation(action: .accept, content: form.content))
        }
        form.text["n"] = "-2.5e3"
        #expect(form.isValid)
        #expect(form.content == .object(["n": .number(-2500)]))
    }

    @Test func mcpToolNamesSplitOnDoubleUnderscore() {
        let descriptor = ToolDescriptor.describe(ToolPermission(
            toolName: "mcp__claude_ai_Gmail__send_message", input: .object([:]), suggestions: []
        ))
        #expect(descriptor.title == "Use send_message?")
        #expect(descriptor.subtitle == "from the claude_ai_Gmail MCP server")
    }

    @Test func markdownBlocksParse() {
        let blocks = MarkdownBlock.parse("## Title\n1. First\n- Bullet\n```\ncode\n```\nText")
        #expect(blocks == [
            .heading(level: 2, text: "Title"),
            .bullet(marker: "1.", text: "First"),
            .bullet(marker: "•", text: "Bullet"),
            .code("code"),
            .paragraph("Text"),
        ])
    }
}
