import Foundation
import SourceGraph
import SystemPackage
import XcodeProj

public final class XcodeTarget {
    let project: XcodeProject

    private enum Backing {
        case pbxproj(PBXTarget)
        case xcproj(XcprojDocument.Target)
    }

    private let backing: Backing
    private var files: [ProjectFileKind: Set<FilePath>] = [:]

    required init(project: XcodeProject, target: PBXTarget) {
        self.project = project
        backing = .pbxproj(target)
    }

    init(project: XcodeProject, xcprojTarget: XcprojDocument.Target) {
        self.project = project
        backing = .xcproj(xcprojTarget)
    }

    public var isTestTarget: Bool {
        switch backing {
        case let .pbxproj(target):
            target.productType?.rawValue.contains("test") ?? false
        case let .xcproj(target):
            target.productType?.contains("test") ?? false
        }
    }

    public var name: String {
        switch backing {
        case let .pbxproj(target):
            target.name
        case let .xcproj(target):
            target.name
        }
    }

    public func identifyFiles() throws {
        switch backing {
        case let .pbxproj(target):
            try identifyPbxprojFiles(of: target)
        case let .xcproj(target):
            try identifyXcprojFiles(of: target)
        }
    }

    public func files(kind: ProjectFileKind) -> Set<FilePath> {
        files[kind, default: []]
    }

    // MARK: - Private

    private func identifyXcprojFiles(of target: XcprojDocument.Target) throws {
        guard let document = project.xcprojDocument else { return }

        let sourceRoot = project.sourceRoot.lexicallyNormalized()
        let resources = document.filePaths(inPhase: "resources", of: target, sourceRoot: sourceRoot)
        let sources = document.filePaths(inPhase: "compile-sources", of: target, sourceRoot: sourceRoot)

        for path in resources + sources {
            guard let ext = path.extension?.lowercased() else { continue }

            for kind in [ProjectFileKind.interfaceBuilder, .xcDataModel, .xcMappingModel] where kind.extensions.contains(ext) {
                files[kind, default: []].insert(path)
            }
        }

        let configurationFiles = (document.projectConfigurationFiles + target.configurationFiles)
            .map { sourceRoot.pushing(FilePath($0)).lexicallyNormalized() }
        files[.infoPlist] = XcconfigReader.infoPlistSettings(in: configurationFiles).mapSet { parseInfoPlistSetting($0) }
    }

    private func identifyPbxprojFiles(of target: PBXTarget) throws {
        let sourceRoot = project.sourceRoot.lexicallyNormalized()
        let rootFileSystemFiles = try project.xcodeProject!.pbxproj.fileSystemSynchronizedRootGroups.flatMapSet {
            if let stringPath = try $0.fullPath(sourceRoot: sourceRoot.string) {
                let path = FilePath(stringPath)
                return FilePath.glob(path.appending("**/*").string)
            }

            return []
        }

        try identifyFiles(in: rootFileSystemFiles)
        try identifyFiles(in: rootFileSystemFiles)
        try identifyFiles(in: rootFileSystemFiles)

        let sourcesBuildPhases = project.xcodeProject!.pbxproj.sourcesBuildPhases
        let resourcesBuildPhases = project.xcodeProject!.pbxproj.resourcesBuildPhases

        try identifyFiles(kind: .xcDataModel, in: sourcesBuildPhases, target: target)
        try identifyFiles(kind: .xcMappingModel, in: sourcesBuildPhases, target: target)
        try identifyFiles(kind: .interfaceBuilder, in: resourcesBuildPhases, target: target)
        try identifyInfoPlistFiles(of: target)
    }

    private func identifyFiles(kind: ProjectFileKind, in buildPhases: [PBXBuildPhase], target: PBXTarget) throws {
        let targetPhases = buildPhases.filter { target.buildPhases.contains($0) }
        let sourceRoot = project.sourceRoot.lexicallyNormalized()

        let foundFiles = try targetPhases.flatMapSet {
            try ($0.files ?? []).compactMapSet {
                if let stringPath = try $0.file?.fullPath(sourceRoot: sourceRoot.string) {
                    let path = FilePath(stringPath)
                    if let ext = path.extension, kind.extensions.contains(ext.lowercased()) {
                        return path
                    }
                }

                return nil
            }
        }
        files[kind, default: []].formUnion(foundFiles)
    }

    private func identifyFiles(in paths: Set<FilePath>) throws {
        for path in paths {
            for kind in ProjectFileKind.allCases {
                if let ext = path.extension, kind.extensions.contains(ext.lowercased()) {
                    files[kind, default: []].insert(path)
                }
            }
        }
    }

    private func identifyInfoPlistFiles(of target: PBXTarget) throws {
        let plistFiles = target.buildConfigurationList?.buildConfigurations.flatMap {
            if let setting = $0.buildSettings["INFOPLIST_FILE"] {
                switch setting {
                case let .string(value):
                    return [value]
                case let .array(values):
                    return values
                }
            }

            return []
        } ?? []
        files[.infoPlist] = plistFiles.mapSet { parseInfoPlistSetting($0) }
    }

    private func parseInfoPlistSetting(_ setting: String) -> FilePath {
        var setting = setting.replacingOccurrences(of: "$(SRCROOT)", with: "")

        if setting.hasPrefix("/") {
            setting.removeFirst()
        }

        return project.sourceRoot.lexicallyNormalized().appending(setting)
    }
}

extension XcodeTarget: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
    }
}

extension XcodeTarget: Equatable {
    public static func == (lhs: XcodeTarget, rhs: XcodeTarget) -> Bool {
        lhs.name == rhs.name
    }
}
