import XCTest
import TalosToolParser

final class ToolParserTests: XCTestCase {
    func testIncompleteKeyboardRequestRejectsWholeBatchBeforeApproval() throws {
        let reply = """
        ```tool
        {"name":"computer","arguments":{"action":"activate_app","app":"Blender"}}
        ```
        ```tool
        {"name":"computer","arguments":{"action":"key","expected_app":"Blender"}}
        ```
        """
        let parsed = ToolParser.extractAll(from: reply)
        XCTAssertEqual(parsed.calls.count, 2)
        XCTAssertTrue(try XCTUnwrap(parsed.batchFeedback(limit: 8)).contains("arguments.key"))
        let fixed = reply.replacingOccurrences(of: #""expected_app""#, with: #""key":"escape","expected_app""#)
        XCTAssertNil(ToolParser.extractAll(from: fixed).batchFeedback(limit: 8))
    }

    func testKeyboardRetryCannotDropTheTarget() throws {
        for args in [#"{"action":"key","key":"escape"}"#,
                     #"{"action":"type","text":"Hello","expected_app":"  "}"#] {
            let reply = """
            ```tool
            {"name":"computer","arguments":\(args)}
            ```
            """
            let parsed = ToolParser.extractAll(from: reply)
            XCTAssertTrue(try XCTUnwrap(parsed.batchFeedback(limit: 8)).contains("expected_app"))
        }
    }

    func testInputPreviewUsesGuardedTargetAndHidesTypedText() throws {
        let reply = """
        ```tool
        {"name":"computer","arguments":{"action":"type","text":"  ","app":"Other","expected_app":"Editor"}}
        ```
        """
        let parsed = ToolParser.extractAll(from: reply)
        XCTAssertNil(parsed.batchFeedback(limit: 8))
        XCTAssertEqual(try XCTUnwrap(parsed.calls.first).summary, "type 2 characters Editor")
    }

    func testChatOnlyTreatsEvenValidCallsAsLiteralText() {
        let reply = "Example\n```tool\n{\"name\":\"shell\",\"arguments\":{\"command\":\"echo example\"}}\n```"
        XCTAssertEqual(ToolParser.extractAll(from: reply).calls.count, 1)
        let chat = ToolParser.extractAll(from: reply, toolsEnabled: false)
        XCTAssertEqual(chat.cleaned, reply)
        XCTAssertTrue(chat.calls.isEmpty)
        XCTAssertNil(chat.batchFeedback(limit: 8))
    }

    func testMCPApprovalSummaryShowsArgumentsWithBoundedLength() {
        let call = ToolCall(name: "mcp__docs__lookup", arguments: [
            "query": .string("cleanup"), "library": .string("/react/react"),
        ])
        XCTAssertEqual(call.summary, #"{"library":"/react/react","query":"cleanup"}"#)
        let longCall = ToolCall(name: call.name, arguments: ["query": .string(String(repeating: "x", count: 900))])
        XCTAssertEqual(longCall.summary.count, 801)
    }

    func testDeepSeekDSMLTags() {
        let text = """
        Let me inspect the file.

        <｜DSML｜tool_calls>
        <｜DSML｜invoke name="read_file">
        <｜DSML｜parameter name="path" string="true">/tmp/a&amp;b.swift</｜DSML｜parameter>
        <｜DSML｜parameter name="start_line" string="false">42</｜DSML｜parameter>
        <｜DSML｜parameter name="fuzzy" string="false">true</｜DSML｜parameter>
        </｜DSML｜invoke>
        </｜DSML｜tool_calls>
        """

        let parsed = ToolParser.extractAll(from: text)
        XCTAssertEqual(parsed.calls.count, 1)
        let call = try? XCTUnwrap(parsed.calls.first)
        XCTAssertEqual(call?.name, "read_file")
        XCTAssertEqual(call?.string("path"), "/tmp/a&b.swift")
        XCTAssertEqual(call?.int("start_line"), 42)
        XCTAssertTrue(call?.bool("fuzzy") ?? false)
        XCTAssertFalse(parsed.cleaned.contains("DSML"))
        XCTAssertTrue(parsed.cleaned.contains("Let me inspect the file."))
    }

    func testDSMLMultipleInvokes() {
        let text = """
        <｜DSML｜calls>
        <｜DSML｜invoke name="read_file">
        <｜DSML｜parameter name="path" string="true">a.swift</｜DSML｜parameter>
        </｜DSML｜invoke>
        <｜DSML｜invoke name="shell">
        <｜DSML｜parameter name="command" string="true">ls</｜DSML｜parameter>
        </｜DSML｜invoke>
        </｜DSML｜calls>
        """

        let parsed = ToolParser.extractAll(from: text)
        XCTAssertEqual(parsed.calls.map(\.name), ["read_file", "shell"])
        XCTAssertEqual(parsed.calls.last?.string("command"), "ls")
        XCTAssertTrue(parsed.cleaned.isEmpty)
    }

    func testXMLToolWrappers() {
        let text = """
        First read it.
        <tool>{"name":"read_file","path":"a.swift","start_line":3}</tool>
        Then run it.
        <tool_call name="shell">{"command":"ls -la"}</tool_call>
        """

        let parsed = ToolParser.extractAll(from: text)
        XCTAssertEqual(parsed.calls.map(\.name), ["read_file", "shell"])
        XCTAssertEqual(parsed.calls.first?.string("path"), "a.swift")
        XCTAssertEqual(parsed.calls.first?.int("start_line"), 3)
        XCTAssertEqual(parsed.calls.last?.string("command"), "ls -la")
        XCTAssertTrue(parsed.cleaned.contains("First read it."))
        XCTAssertTrue(parsed.cleaned.contains("Then run it."))
        XCTAssertFalse(parsed.cleaned.contains("<tool"))
    }

    func testMultipleCallsKeepTextualOrder() {
        let text = """
        One.
        ```tool
        {"name":"shell","command":"pwd"}
        ```
        Two.
        <｜DSML｜tool_calls>
        <｜DSML｜invoke name="read_file">
        <｜DSML｜parameter name="path" string="true">b.swift</｜DSML｜parameter>
        </｜DSML｜invoke>
        </｜DSML｜tool_calls>
        Three.
        <tool>{"query":"needle","glob":"*.swift"}</tool>
        """

        let parsed = ToolParser.extractAll(from: text)
        XCTAssertEqual(parsed.calls.map(\.name), ["shell", "read_file", "search_files"])
        XCTAssertEqual(parsed.calls.last?.string("query"), "needle")
        XCTAssertTrue(parsed.cleaned.contains("One."))
        XCTAssertTrue(parsed.cleaned.contains("Two."))
        XCTAssertTrue(parsed.cleaned.contains("Three."))
    }

    func testInfersMissingNamesFromSchema() {
        let cases: [(String, String)] = [
            (#"{"path":"a.swift","start_line":2}"#, "read_file"),
            (#"{"query":"needle","glob":"*.swift"}"#, "search_files"),
            (#"{"command":"ls"}"#, "shell"),
            (#"{"patch":"--- a"}"#, "apply_patch"),
            (#"{"path":"src","action":"list"}"#, "list_files"),
            (#"{"path":"a.txt","content":"x"}"#, "write_file"),
            (#"{"steps":[{"title":"x"}]}"#, "update_plan"),
        ]

        for (body, expected) in cases {
            let text = "```tool\n\(body)\n```"
            let parsed = ToolParser.extractAll(from: text)
            XCTAssertEqual(parsed.calls.first?.name, expected, "body: \(body)")
            XCTAssertEqual(parsed.calls.count, 1, "body: \(body)")
        }
    }

    func testMalformedToolFenceIsRemoved() {
        let text = """
        I will retry.
        ```tool
        {"name":"read_file", this is not json}
        ```
        """

        let parsed = ToolParser.extractAll(from: text)
        XCTAssertTrue(parsed.calls.isEmpty)
        XCTAssertFalse(parsed.cleaned.contains("```"))
        XCTAssertFalse(parsed.cleaned.contains("this is not json"))
        XCTAssertTrue(parsed.cleaned.contains("I will retry."))
    }

    func testIllustrativeJSONBlocksArePreserved() {
        let text = """
        Here is the shape:
        ```json
        {"example": true}
        ```
        """

        let parsed = ToolParser.extractAll(from: text)
        XCTAssertTrue(parsed.calls.isEmpty)
        XCTAssertTrue(parsed.cleaned.contains("```json"))
        XCTAssertTrue(parsed.cleaned.contains(#"{"example": true}"#))
    }

    func testJSONBlockWithoutNameIsNotExecuted() {
        let text = """
        Example only:
        ```json
        {"command":"rm -rf /tmp/nothing"}
        ```
        """

        let parsed = ToolParser.extractAll(from: text)
        XCTAssertTrue(parsed.calls.isEmpty)
        XCTAssertTrue(parsed.cleaned.contains("Example only:"))
        XCTAssertTrue(parsed.cleaned.contains("rm -rf"))
    }

    func testNestedToolMarkupIsTreatedAsLiteralContent() {
        let text = #"""
        ```tool
        {"name":"write_file","arguments":{"path":"example.txt","content":"A ``` snippet and <tool>{\"name\":\"shell\",\"command\":\"pwd\"}</tool>"}}
        ```
        ```swift
        <tool>{"name":"shell","command":"pwd"}</tool>
        ```
        """#
        let parsed = ToolParser.extractAll(from: text)
        XCTAssertEqual(parsed.calls.map(\.name), ["write_file"])
        XCTAssertEqual(parsed.rejectedCallCount, 0)
        XCTAssertTrue(parsed.calls.first?.string("content")?.contains("<tool>") == true)
        XCTAssertTrue(parsed.cleaned.contains("```swift"))
    }

    func testUnfinishedToolFenceRequestsRepair() {
        let parsed = ToolParser.extractAll(from: "Working…\n```tool\n{\"name\":")
        XCTAssertTrue(parsed.calls.isEmpty)
        XCTAssertEqual(parsed.rejectedCallCount, 1)
        XCTAssertNotNil(parsed.batchFeedback(limit: 8))
        XCTAssertEqual(parsed.cleaned, "Working…")
    }

    func testDesktopInferenceRequiresDeliberateToolFenceAndApprovalShowsTarget() throws {
        let activation = #"{"action":"activate_app","app":"Blender"}"#
        let example = ToolParser.extractAll(from: "```json\n\(activation)\n```")
        XCTAssertTrue(example.calls.isEmpty)
        let call = try XCTUnwrap(ToolParser.extractAll(from: "```tool\n\(activation)\n```").calls.first)
        XCTAssertEqual(call.name, "computer")
        XCTAssertEqual(call.summary, "activate_app Blender")

        let input = #"{"action":"type","index":3,"snapshot_id":"sample","text":"Fixture"}"#
        let browser = try XCTUnwrap(ToolParser.extractAll(from: "```tool\n\(input)\n```").calls.first)
        XCTAssertEqual(browser.name, "browser")
        XCTAssertEqual(browser.summary, "type element [3] 7 characters")
    }

    func testPlainTextIsUnchanged() {
        let text = "No tools here. Just an answer."
        let parsed = ToolParser.extractAll(from: text)
        XCTAssertTrue(parsed.calls.isEmpty)
        XCTAssertEqual(parsed.cleaned, text)
        XCTAssertNil(ToolParser.extract(from: text))
    }
}

extension ToolParserTests {
    func testMalformedStandaloneJSONRequestsRepairWithoutExecutingIt() {
        let body = #"{"name":"write_file","arguments":{"path":"Counter.swift","content":"new"}"#
        let reply = "```json\n" + body + "\n```"
        for text in [reply, "```json\n" + body] {
            let parsed = ToolParser.extractAll(from: text)
            XCTAssertTrue(parsed.calls.isEmpty)
            XCTAssertEqual(parsed.rejectedCallCount, 1)
            XCTAssertTrue(parsed.batchFeedback(limit: 8)?.contains("Retry only write_file") == true)
            XCTAssertNil(ToolParser.extractAll(from: text, toolsEnabled: false).batchFeedback(limit: 8))
        }
        let example = "Example of invalid JSON:\n" + reply
        XCTAssertEqual(ToolParser.extractAll(from: example).cleaned, example)
        XCTAssertNil(ToolParser.extractAll(from: example).batchFeedback(limit: 8))
    }
}

extension ToolParserTests {
    func testWindowsLineEndingsAndScopedSearchInference() {
        let reply = "```tool\r\n{\"path\":\"Sources\",\"query\":\"needle\"}\r\n```"
        let parsed = ToolParser.extractAll(from: reply)
        XCTAssertEqual(parsed.calls.map(\.name), ["search_files"])
        XCTAssertEqual(parsed.calls.first?.string("path"), "Sources")
        XCTAssertTrue(parsed.cleaned.isEmpty)
    }

    func testInvalidNestedArgumentsCannotFallBackToAnUnintendedFlatCall() {
        let body = #"{"name":"write_file","arguments":"invalid","path":"a","content":"b"}"#
        for reply in ["```tool\n\(body)\n```", "<tool>\(body)</tool>"] {
            let parsed = ToolParser.extractAll(from: reply)
            XCTAssertTrue(parsed.calls.isEmpty)
            XCTAssertEqual(parsed.rejectedCallCount, 1)
        }
    }
}
