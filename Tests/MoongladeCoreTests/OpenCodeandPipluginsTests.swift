import Foundation

import MoongladeCore

private let sharedBlockBegin = "// BEGIN moonglade-shared: "
private let sharedBlockEnd = "// END moonglade-shared: "

/// The OpenCode plugin and the Pi extension are each installed as one
/// standalone file, so the code they share is copied rather than imported.
/// Every copy is fenced by `moonglade-shared` markers and must match its twin
/// byte for byte, or one integration silently keeps a bug the other lost.
func testOpenCodePluginAndPiExtensionKeepTheirSharedBlocksIdentical() throws {
    let openCodeBlocks = try integrationSharedBlocks(
        in: String(contentsOf: BundledResources.opencodePluginURL, encoding: .utf8)
    )
    let piBlocks = try integrationSharedBlocks(
        in: String(contentsOf: BundledResources.piExtensionURL, encoding: .utf8)
    )
    let expectedNames = ["host-term-program", "state-writer"]
    try expect(openCodeBlocks.keys.sorted(), equals: expectedNames, "OpenCode shared blocks")
    try expect(piBlocks.keys.sorted(), equals: expectedNames, "Pi shared blocks")
    for name in expectedNames {
        try expect(piBlocks[name], equals: openCodeBlocks[name], "shared block \(name) differs between OpenCode and Pi")
    }
}

/// The fenced shared blocks of one integration source, keyed by name.
func integrationSharedBlocks(in source: String) throws -> [String: String] {
    var blocks: [String: String] = [:]
    var openBlock: (name: String, lines: [Substring])?
    for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix(sharedBlockBegin) {
            guard openBlock == nil else {
                throw TestFailure.expectation("shared block opened inside another: \(line)")
            }
            openBlock = (String(line.dropFirst(sharedBlockBegin.count)), [])
        } else if line.hasPrefix(sharedBlockEnd) {
            let name = String(line.dropFirst(sharedBlockEnd.count))
            guard let block = openBlock, block.name == name, blocks[name] == nil else {
                throw TestFailure.expectation("unmatched or repeated shared block end: \(line)")
            }
            blocks[name] = block.lines.joined(separator: "\n")
            openBlock = nil
        } else {
            openBlock?.lines.append(line)
        }
    }
    if let openBlock {
        throw TestFailure.expectation("shared block \(openBlock.name) is never closed")
    }
    return blocks
}
