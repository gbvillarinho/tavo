// Generates internal/jsonfile/testdata/swift-encoder.json: what Swift's JSONEncoder wrote for the
// edge cases the Go writer must reproduce. Run: swiftc golden.swift -o golden && ./golden > swift-encoder.json
import Foundation
struct Edge: Encodable {
    var string: String
    var emptyArray: [Int] = []
    var emptyObject: [String: Int] = [:]
    var nested: [String: [Int]] = ["x": [], "a": [1, 2]]
    var keys: [String: Int] = ["b": 1, "B": 2, "a10": 3, "a9": 4, "_x": 5, "Z": 6, "ação": 7, "ab": 8, "aB": 9, "10AB": 10, "9F": 11]
    var flag = true
    var negative = -42
    var objects: [[String: String]] = [[:], ["k": "v"]]
}
var chars = ""
for c in 0..<0x20 { chars.unicodeScalars.append(Unicode.Scalar(UInt8(c))) }
chars += "\"\\/<>&'\u{7f}\u{80}\u{a0}é😀\u{2028}\u{2029}\u{feff}"
let enc = JSONEncoder()
enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
var data = try enc.encode(Edge(string: chars))
data.append(0x0A)
FileHandle.standardOutput.write(data)
