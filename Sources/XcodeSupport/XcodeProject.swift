import Foundation
import Logger
import Shared
import SystemPackage
import XcodeProj

public final class XcodeProject: XcodeProjectlike {
    public let type: String = "project"
    public let path: FilePath
    public let sourceRoot: FilePath
    public let name: String
    public private(set) var targets: Set<XcodeTarget> = []

    let xcodeProject: XcodeProj?
    let xcprojDocument: XcprojDocument?

    private let xcodebuild: Xcodebuild

    convenience init?(
        path: FilePath,
        loadedProjectPaths: inout Set<FilePath>,
        referencedBy refPath:
        FilePath,
        shell: Shell,
        logger: Logger
    ) throws {
        if !path.exists {
            logger.warn("No such project exists at '\(path.lexicallyNormalized())', referenced by '\(refPath)'.")
            return nil
        }

        let xcodebuild = Xcodebuild(shell: shell, logger: logger)
        try self.init(
            path: path,
            loadedProjectPaths: &loadedProjectPaths,
            xcodebuild: xcodebuild,
            shell: shell,
            logger: logger
        )
    }

    public required init(
        path: FilePath,
        loadedProjectPaths: inout Set<FilePath>,
        xcodebuild: Xcodebuild,
        shell: Shell,
        logger: Logger
    ) throws {
        logger.contextualized(with: "xcode:project").debug("Loading \(path)")

        self.path = path
        self.xcodebuild = xcodebuild
        name = self.path.lastComponent?.stem ?? ""
        sourceRoot = self.path.removingLastComponent()

        let normalizedPath = self.path.lexicallyNormalized()

        do {
            if XcprojDocument.isXcproj(bundlePath: normalizedPath) {
                xcprojDocument = try XcprojDocument(bundlePath: normalizedPath)
                xcodeProject = nil
            } else {
                xcodeProject = try XcodeProj(pathString: normalizedPath.string)
                xcprojDocument = nil
            }
        } catch {
            throw PeripheryError.underlyingError(error)
        }

        var subProjects: [XcodeProject] = []
        loadedProjectPaths.insert(path)

        // Don't search for sub projects within CocoaPods.
        if !path.components.contains("Pods.xcodeproj") {
            let subProjectPaths: [String] = if let xcodeProject {
                try xcodeProject.pbxproj.fileReferences
                    .filter { $0.path?.hasSuffix(".xcodeproj") ?? false }
                    .compactMap { try $0.fullPath(sourceRoot: sourceRoot.string) }
            } else if let xcprojDocument {
                xcprojDocument.fileReferences(sourceRoot: sourceRoot)
                    .filter { $0.path.extension == "xcodeproj" }
                    .map(\.path.string)
            } else {
                []
            }

            subProjects = try subProjectPaths
                .compactMap {
                    let projectPath = FilePath($0)

                    // Prevent infinite loading of circular references.
                    guard !loadedProjectPaths.contains(projectPath) else { return nil }

                    return try XcodeProject(
                        path: projectPath,
                        loadedProjectPaths: &loadedProjectPaths,
                        referencedBy: path,
                        shell: shell,
                        logger: logger
                    )
                }
        }

        let ownTargets: Set<XcodeTarget> = if let xcodeProject {
            xcodeProject.pbxproj.nativeTargets.mapSet { XcodeTarget(project: self, target: $0) }
        } else if let xcprojDocument {
            xcprojDocument.targets.mapSet { XcodeTarget(project: self, xcprojTarget: $0) }
        } else {
            []
        }

        targets = ownTargets
            .union(subProjects.flatMapSet { $0.targets })
    }

    public func schemes(additionalArguments: [String]) throws -> Set<String> {
        try xcodebuild.schemes(project: self, additionalArguments: additionalArguments)
    }
}

extension XcodeProject: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(path.lexicallyNormalized().string)
    }
}

extension XcodeProject: Equatable {
    public static func == (lhs: XcodeProject, rhs: XcodeProject) -> Bool {
        lhs.path == rhs.path
    }
}
