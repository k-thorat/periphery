import Foundation
import SystemPackage

/// A minimal reader for the `project.xcproj` format, the JSON-like textual project format that replaces
/// `project.pbxproj` inside an `.xcodeproj` bundle. Unlike a pbxproj, it has no object graph. Files list their
/// target membership inline (e.g. `"MyApp/compile-sources"`) and build settings live in xcconfig files.
struct XcprojDocument {
    struct Target {
        let name: String
        let productType: String?
        let configurationFiles: [String]
    }

    enum LoadError: Error, CustomStringConvertible {
        case invalidFormat(String)

        var description: String {
            switch self {
            case let .invalidFormat(path):
                "The project at '\(path)' is not a valid xcproj file."
            }
        }
    }

    static let fileName = "project.xcproj"

    /// Returns true if the `.xcodeproj` bundle uses the xcproj format rather than a pbxproj.
    static func isXcproj(bundlePath: FilePath) -> Bool {
        !bundlePath.appending("project.pbxproj").exists && bundlePath.appending(fileName).exists
    }

    let targets: [Target]
    let projectConfigurationFiles: [String]

    private let files: [[String: Any]]

    init(bundlePath: FilePath) throws {
        let filePath = bundlePath.appending(Self.fileName)

        guard let data = FileManager.default.contents(atPath: filePath.string),
              let json = try? JSONSerialization.jsonObject(with: Self.removingTrailingCommas(from: data)),
              let root = json as? [String: Any]
        else {
            throw LoadError.invalidFormat(filePath.string)
        }

        files = root["files"] as? [[String: Any]] ?? []
        projectConfigurationFiles = Self.configurationFiles(in: root)
        targets = (root["targets"] as? [[String: Any]] ?? []).compactMap {
            // Aggregate targets have no product and nothing to index.
            guard let name = $0["name"] as? String, $0["kind"] as? String != "aggregate" else { return nil }

            return Target(
                name: name,
                productType: $0["product-type"] as? String,
                configurationFiles: Self.configurationFiles(in: $0)
            )
        }
    }

    /// Absolute paths of every file reference in the project, paired with the memberships declared on them.
    func fileReferences(sourceRoot: FilePath) -> [(path: FilePath, memberships: [String])] {
        var result: [(FilePath, [String])] = []
        collect(files, parent: sourceRoot, sourceRoot: sourceRoot, memberships: [], into: &result)
        return result
    }

    /// Paths of the files that belong to the given build phase (e.g. `compile-sources`) of a target.
    func filePaths(inPhase phase: String, of target: Target, sourceRoot: FilePath) -> [FilePath] {
        let membership = "\(target.name)/\(phase)"
        return fileReferences(sourceRoot: sourceRoot).compactMap { $0.memberships.contains(membership) ? $0.path : nil }
    }

    // MARK: - Private

    private static func configurationFiles(in dictionary: [String: Any]) -> [String] {
        let configurations = (dictionary["specialized-configurations"] as? [[String: Any]])
            ?? (dictionary["configurations"] as? [[String: Any]])
            ?? []
        return configurations.compactMap { $0["file"] as? String }
    }

    private func collect(
        _ entries: [[String: Any]],
        parent: FilePath,
        sourceRoot: FilePath,
        memberships inherited: [String],
        into result: inout [(FilePath, [String])]
    ) {
        for entry in entries {
            let memberships = inherited + (entry["target-membership"] as? [Any] ?? []).compactMap { $0 as? String }
            let children = entry["children"] as? [[String: Any]]
            let path = entry["path"] as? String

            let resolved: FilePath? = path.flatMap { resolve($0, parent: parent, sourceRoot: sourceRoot) }

            if let children {
                // Groups without a path (including variant groups) don't contribute a directory component.
                collect(children, parent: resolved ?? parent, sourceRoot: sourceRoot, memberships: memberships, into: &result)
            } else if let resolved {
                result.append((resolved, memberships))
            }
        }
    }

    private func resolve(_ path: String, parent: FilePath, sourceRoot: FilePath) -> FilePath? {
        // <SDK>, <PRODUCTS>, <DEVELOPER> etc. refer to locations outside the project.
        if path.hasPrefix("<PROJECT>") {
            return sourceRoot.pushing(FilePath(String(path.dropFirst("<PROJECT>".count)))).lexicallyNormalized()
        }

        if path.hasPrefix("<") {
            return nil
        }

        return parent.pushing(FilePath(path)).lexicallyNormalized()
    }

    /// The format permits trailing commas, which `JSONSerialization` rejects.
    private static func removingTrailingCommas(from data: Data) -> Data {
        let bytes = [UInt8](data)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var inString = false
        var escaped = false
        var index = 0

        while index < bytes.count {
            let byte = bytes[index]

            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == UInt8(ascii: ",") {
                var lookahead = index + 1

                while lookahead < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[lookahead]) {
                    lookahead += 1
                }

                if lookahead < bytes.count, bytes[lookahead] == UInt8(ascii: "]") || bytes[lookahead] == UInt8(ascii: "}") {
                    index += 1
                    continue
                }
            }

            output.append(byte)
            index += 1
        }

        return Data(output)
    }
}

enum XcconfigReader {
    /// Returns the `INFOPLIST_FILE` values declared by the xcconfig files, following `#include` directives.
    static func infoPlistSettings(in paths: [FilePath]) -> [String] {
        var visited: Set<FilePath> = []
        return paths.flatMap { infoPlistSettings(in: $0, visited: &visited) }
    }

    private static func infoPlistSettings(in path: FilePath, visited: inout Set<FilePath>) -> [String] {
        guard visited.insert(path).inserted,
              let contents = try? String(contentsOfFile: path.string, encoding: .utf8)
        else { return [] }

        var values: [String] = []

        for rawLine in contents.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)

            if let comment = line.range(of: "//") {
                line = String(line[..<comment.lowerBound]).trimmingCharacters(in: .whitespaces)
            }

            if line.hasPrefix("#include") {
                let parts = line.split(separator: "\"", omittingEmptySubsequences: true)

                if parts.count >= 2 {
                    let included = path.removingLastComponent().pushing(FilePath(String(parts[1])))
                    values += infoPlistSettings(in: included.lexicallyNormalized(), visited: &visited)
                }
            } else if line.hasPrefix("INFOPLIST_FILE"),
                      let equals = line.firstIndex(of: "=")
            {
                let key = line[..<equals].split(separator: "[").first?.trimmingCharacters(in: .whitespaces)

                if key == "INFOPLIST_FILE" {
                    values.append(line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces))
                }
            }
        }

        return values
    }
}
