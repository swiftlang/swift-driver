//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2014 - 2025 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import SwiftOptions

import struct Foundation.Data
import class Foundation.JSONDecoder

import protocol TSCBasic.FileSystem
import protocol TSCBasic.DiagnosticData
import class TSCBasic.DiagnosticsEngine
import struct TSCBasic.AbsolutePath
import struct TSCBasic.Diagnostic
import var TSCBasic.localFileSystem
import typealias TSCBasic.ProcessEnvironmentBlock
import struct TSCBasic.ProcessEnvironmentKey

/// Toolchain for Darwin-based platforms, such as macOS and iOS.
///
/// FIXME: This class is not thread-safe.
public final class DarwinToolchain: Toolchain {
  public let env: ProcessEnvironmentBlock

  /// Doubles as path cache and point for overriding normal lookup
  private var toolPaths = [Tool: AbsolutePath]()

  /// The executor used to run processes used to find tools and retrieve target info.
  public let executor: DriverExecutor

  /// The file system to use for any file operations.
  public let fileSystem: FileSystem

  // An externally provided path from where we should find compiler
  public let compilerExecutableDir: AbsolutePath?

  // An externally provided path from where we should find tools like ld
  public let toolDirectory: AbsolutePath?

  public let dummyForTestingObjectFormat = Triple.ObjectFormat.macho

  public init(env: ProcessEnvironmentBlock, executor: DriverExecutor, fileSystem: FileSystem = localFileSystem,
              compilerExecutableDir: AbsolutePath? = nil, toolDirectory: AbsolutePath? = nil) {
    self.env = env
    self.executor = executor
    self.fileSystem = fileSystem
    self.compilerExecutableDir = compilerExecutableDir
    self.toolDirectory = toolDirectory
  }

  /// Retrieve the absolute path for a given tool.
  public func getToolPath(_ tool: Tool) throws -> AbsolutePath {
    // Check the cache
    if let toolPath = toolPaths[tool] {
      return toolPath
    }
    let path = try lookupToolPath(tool)
    // Cache the path
    toolPaths[tool] = path
    return path
  }

  private func lookupToolPath(_ tool: Tool) throws -> AbsolutePath {
    switch tool {
    case .swiftCompiler:
      return try lookup(executable: "swift-frontend")
    case .dynamicLinker:
      return try lookup(executable: "clang")
    case .staticLinker:
      return try lookup(executable: "libtool")
    case .dsymutil:
      return try lookup(executable: "dsymutil")
    case .clang:
      return try lookup(executable: "clang")
    case .clangxx:
      return try lookup(executable: "clang++")
    case .swiftAutolinkExtract:
      return try lookup(executable: "swift-autolink-extract")
    case .lldb:
      return try lookup(executable: "lldb")
    case .dwarfdump:
      return try lookup(executable: "dwarfdump")
    case .swiftHelp:
      return try lookup(executable: "swift-help")
    case .swiftAPIDigester:
      return try lookup(executable: "swift-api-digester")
    case .emcc:
      return try lookup(executable: "emcc")
    }
  }

  public func overrideToolPath(_ tool: Tool, path: AbsolutePath) {
    toolPaths[tool] = path
  }

  public func clearKnownToolPath(_ tool: Tool) {
    toolPaths.removeValue(forKey: tool)
  }

  /// Path to the StdLib inside the SDK.
  public func sdkStdlib(sdk: AbsolutePath) throws -> AbsolutePath {
    try AbsolutePath(validating: "usr/lib/swift", relativeTo: sdk)
  }

  public func makeLinkerOutputFilename(moduleName: String, type: LinkOutputType) -> String {
    switch type {
    case .executable: return moduleName
    case .dynamicLibrary: return "lib\(moduleName).dylib"
    case .staticLibrary: return "lib\(moduleName).a"
    }
  }

  public func addAutoLinkFlags(for linkLibraries: [LinkLibraryInfo], to commandLine: inout [Job.ArgTemplate]) {
    for linkLibrary in linkLibraries {
      if !linkLibrary.isFramework {
        commandLine.appendFlag(.Xlinker)
        commandLine.appendFlag("-possible-l\(linkLibrary.linkName)")
      } else {
        commandLine.appendFlag(.Xlinker)
        commandLine.appendFlag("-possible_framework")
        commandLine.appendFlag(.Xlinker)
        commandLine.appendFlag(linkLibrary.linkName)
      }
    }
  }

  public func defaultSDKPath(_ target: Triple?) throws -> AbsolutePath? {
    let hostIsMacOS: Bool
    #if os(macOS)
    hostIsMacOS = true
    #else
    hostIsMacOS = false
    #endif

    if target?.isMacOSX == true || hostIsMacOS {
      let result = try executor.checkNonZeroExit(
        args: "xcrun", "-sdk", "macosx", "--show-sdk-path",
        environment: env.legacyVars
      ).trimmingCharacters(in: .whitespacesAndNewlines)
      return try AbsolutePath(validating: result)
    }

    return nil
  }

  public var shouldStoreInvocationInDebugInfo: Bool {
    // This matches the behavior in Clang.
    !(env["RC_DEBUG_OPTIONS"]?.isEmpty ?? true)
  }

  public var globalDebugPathRemapping: String? {
    // This matches the behavior in Clang.
    if let map = env["RC_DEBUG_PREFIX_MAP"] {
      if map.contains("=") {
        return map
      }
    }
    return nil
  }

  public func runtimeLibraryName(
    for sanitizer: Sanitizer,
    targetTriple: Triple,
    isShared: Bool
  ) throws -> String? {
    guard let libraryName = sanitizer.runtimeLibraryName else {
      return nil
    }
    return """
    libclang_rt.\(libraryName)_\
    \(targetTriple.darwinPlatform!.libraryNameSuffix)\
    \(isShared ? "_dynamic.dylib" : ".a")
    """
  }

  public enum ToolchainValidationError: Error, DiagnosticData {
    case osVersionBelowMinimumDeploymentTarget(platform: DarwinPlatform, version: Triple.Version)
    case argumentNotSupported(String)
    case invalidDeploymentTargetForIR(platform: DarwinPlatform, version: Triple.Version, archName: String)
    case unsupportedTargetVariant(variant: Triple)

    public var description: String {
      switch self {
      case .osVersionBelowMinimumDeploymentTarget(let platform, let version):
        return "Swift requires a minimum deployment target of \(platform.platformDisplayName) \(version.description)"
      case .invalidDeploymentTargetForIR(let platform, let version, let archName):
        return "\(platform.platformDisplayName) \(version.description) and above does not support emitting binaries or IR for \(archName)"
      case .unsupportedTargetVariant(variant: let variant):
        return "unsupported '\(variant.isiOS ? "-target-variant" : "-target")' value '\(variant.triple)'; use 'ios-macabi' instead"
      case .argumentNotSupported(let argument):
        return "\(argument) is no longer supported for Apple platforms"
      }
    }
  }

  public func validateArgs(_ parsedOptions: inout ParsedOptions,
                           targetTriple: Triple,
                           targetVariantTriple: Triple?,
                           compilerOutputType: FileType?,
                           diagnosticsEngine: DiagnosticsEngine) throws {
    // On non-darwin hosts, libArcLite won't be found and a warning will be emitted
    // Guard for the sake of tests running on all platforms
    #if canImport(Darwin)
    // Validating arclite library path when link-objc-runtime.
    validateLinkObjcRuntimeARCLiteLib(&parsedOptions,
                                      targetTriple: targetTriple,
                                      diagnosticsEngine: diagnosticsEngine)
    #endif
    // Validating apple platforms deployment targets.
    try validateDeploymentTarget(&parsedOptions, targetTriple: targetTriple,
                                 compilerOutputType: compilerOutputType)
    if let targetVariantTriple = targetVariantTriple,
       !targetTriple.isValidForZipperingWithTriple(targetVariantTriple) {
      throw ToolchainValidationError.unsupportedTargetVariant(variant: targetVariantTriple)
    }
    // Validating darwin unsupported -static-stdlib argument.
    if parsedOptions.hasArgument(.staticStdlib) {
      throw ToolchainValidationError.argumentNotSupported("-static-stdlib")
    }
    // Validating darwin unsupported -static-executable argument.
    if parsedOptions.hasArgument(.staticExecutable) {
      throw ToolchainValidationError.argumentNotSupported("-static-executable")
    }
  }

  public func getDefaultDwarfVersion(targetTriple: Triple) -> UInt8 {
    // Default to DWARF 2 on OS X 10.10 / iOS 8 and lower.
    // Default to DWARF 4 on OS X 10.11 - macOS 14 / iOS - iOS 17.
    if (targetTriple.isMacOSX && targetTriple.version(for: .macOS) < Triple.Version(10, 11, 0)) ||
        (targetTriple.isiOS && targetTriple.version(
            for: .iOS(targetTriple._isSimulatorEnvironment ? .simulator : .device)) < Triple.Version(9, 0, 0)) {
      return 2
    }
    if (targetTriple.isMacOSX && targetTriple.version(for: .macOS) < Triple.Version(15, 0, 0)) ||
        (targetTriple.isiOS && targetTriple.version(
            for: .iOS(targetTriple._isSimulatorEnvironment ? .simulator : .device)) < Triple.Version(18, 0, 0)) ||
        (targetTriple.isTvOS && targetTriple.version(
            for: .tvOS(targetTriple._isSimulatorEnvironment ? .simulator : .device)) < Triple.Version(18, 0, 0)) ||
        (targetTriple.isWatchOS && targetTriple.version(
            for: .watchOS(targetTriple._isSimulatorEnvironment ? .simulator : .device)) < Triple.Version(11, 0, 0)) ||
        (targetTriple.isVisionOS && targetTriple.version(
            for: .visionOS(targetTriple._isSimulatorEnvironment ? .simulator : .device)) < Triple.Version(2, 0, 0)){
      return 4
    }
    return 5
  }

  func validateDeploymentTarget(_ parsedOptions: inout ParsedOptions,
                                targetTriple: Triple, compilerOutputType: FileType?) throws {
    guard let os = targetTriple.os else {
      return
    }

    // Embedded Swift should accept all target triples / OS versions / arch combinations
    guard !parsedOptions.isEmbeddedEnabled else {
      return
    }

    // Check minimum supported OS versions. Note that Mac Catalyst falls into the iOS device case. The driver automatically uplevels the deployment target to iOS >= 13.1.
    let minVersions: [Triple.OS: (DarwinPlatform, Triple.Version)] = [
      .macosx: (.macOS, Triple.Version(10, 9, 0)),
      .ios: (.iOS(targetTriple._isSimulatorEnvironment ? .simulator : .device), Triple.Version(7, 0, 0)),
      .tvos: (.tvOS(targetTriple._isSimulatorEnvironment ? .simulator : .device), Triple.Version(9, 0, 0)),
      .watchos: (.watchOS(targetTriple._isSimulatorEnvironment ? .simulator : .device), Triple.Version(2, 0, 0)),
      .visionos: (.visionOS(targetTriple._isSimulatorEnvironment ? .simulator : .device), Triple.Version(1, 0, 0))
    ]
    if let (platform, minVersion) = minVersions[os], targetTriple.version(for: platform) < minVersion {
      throw ToolchainValidationError.osVersionBelowMinimumDeploymentTarget(platform: platform, version: minVersion)
    }

    // Check 32-bit deprecation. Exclude watchOS's arm64_32, which is 32-bit but not deprecated.
    if targetTriple.arch?.is32Bit == true && compilerOutputType != .swiftModule && targetTriple.arch != .aarch64_32 {
      let minVersions: [Triple.OS: (DarwinPlatform, Triple.Version)] = [
        .ios: (.iOS(targetTriple._isSimulatorEnvironment ? .simulator : .device), Triple.Version(11, 0, 0)),
        .watchos: (.watchOS(targetTriple._isSimulatorEnvironment ? .simulator : .device), targetTriple._isSimulatorEnvironment ? Triple.Version(7, 0, 0) : Triple.Version(9, 0, 0)),
      ]
      if let (platform, minVersion) = minVersions[os], targetTriple.version(for: platform) >= minVersion {
        throw ToolchainValidationError.invalidDeploymentTargetForIR(platform: platform, version: minVersion, archName: targetTriple.archName)
      }
    }
  }

  func validateLinkObjcRuntimeARCLiteLib(_ parsedOptions: inout ParsedOptions,
                                           targetTriple: Triple,
                                           diagnosticsEngine: DiagnosticsEngine) {
    guard parsedOptions.hasFlag(positive: .linkObjcRuntime,
                                negative: .noLinkObjcRuntime,
                                default: !targetTriple.supports(.nativeARC))
    else {
      return
    }

    guard let _ = try? findARCLiteLibPath() else {
        diagnosticsEngine.emit(.warn_arclite_not_found_when_link_objc_runtime)
        return
    }
  }

  struct DarwinSDKInfo: Decodable {
    private enum CodingKeys: String, CodingKey {
      case version = "Version"
      case versionMap = "VersionMap"
      case canonicalName = "CanonicalName"
      case defaultDeploymentTarget = "DefaultDeploymentTarget"
    }

    public enum SDKPlatformKind: String, CaseIterable {
      case macosx
      case iphoneos
      case iphonesimulator
      case watchos
      case watchsimulator
      case appletvos
      case appletvsimulator
      case visionos = "xros"
      case visionsimulator = "xrsimulator"
      case unknown
    }

    struct VersionMap: Decodable {
      private enum CodingKeys: String, CodingKey {
        case macOSToCatalystMapping = "macOS_iOSMac"
      }

      var macOSToCatalystMapping: [Version: Version] = [:]

      init() {}
      init(from decoder: Decoder) throws {
        let keyedContainer = try decoder.container(keyedBy: CodingKeys.self)

        let mappingDict = try keyedContainer.decode([String: String].self, forKey: .macOSToCatalystMapping)
        self.macOSToCatalystMapping = [:]
        try mappingDict.forEach { key, value in
          guard let newKey = try? Version(string: key, lenient: true) else {
            throw DecodingError.dataCorruptedError(forKey: .macOSToCatalystMapping,
                                                   in: keyedContainer,
                                                   debugDescription: "Malformed version string")
          }
          guard let newValue = try? Version(string: value, lenient: true) else {
            throw DecodingError.dataCorruptedError(forKey: .macOSToCatalystMapping,
                                                   in: keyedContainer,
                                                   debugDescription: "Malformed version string")
          }
          self.macOSToCatalystMapping[newKey] = newValue
        }
      }
    }
    public let versionString: String
    public let platformKind: SDKPlatformKind
    private var version: Version
    private var versionMap: VersionMap
    let canonicalName: String
    let defaultDeploymentTarget: Version?
    init(from decoder: Decoder) throws {
      let keyedContainer = try decoder.container(keyedBy: CodingKeys.self)

      self.versionString = try keyedContainer.decode(String.self, forKey: .version)
      let canonicalName = try keyedContainer.decode(String.self, forKey: .canonicalName)
      self.platformKind = SDKPlatformKind.allCases.first { canonicalName.hasPrefix($0.rawValue) } ?? SDKPlatformKind.unknown
      self.canonicalName = canonicalName
      guard let version = try? Version(string: versionString, lenient: true) else {
        throw DecodingError.dataCorruptedError(forKey: .version,
                                               in: keyedContainer,
                                               debugDescription: "Malformed version string")
      }
      self.version = version
      if self.canonicalName.hasPrefix("macosx") {
        self.versionMap = try keyedContainer.decode(VersionMap.self, forKey: .versionMap)
      } else {
        self.versionMap = VersionMap()
      }
      self.defaultDeploymentTarget = try keyedContainer
        .decodeIfPresent(String.self, forKey: .defaultDeploymentTarget)
        .flatMap { try? Version(string: $0, lenient: true) }
    }


    func sdkVersion(for triple: Triple) -> Version {
      if triple.isMacCatalyst {
        // For the Mac Catalyst environment, we have a macOS SDK with a macOS
        // SDK version. Map that to the corresponding iOS version number to pass
        // down to the linker.
        return versionMap.macOSToCatalystMapping[version] ?? Version(0, 0, 0)
      }
      return version
    }

    // Version to embed in the -clang-target[-variant] triple: the SDK's
    // DefaultDeploymentTarget when available, else the SDK version. Mac Catalyst
    // always uses sdkVersion(for:) so its macOS->iOS remap is preserved.
    func clangTargetVersion(for triple: Triple) -> Version {
      if !triple.isMacCatalyst, let defaultDeploymentTarget {
        return defaultDeploymentTarget
      }
      return sdkVersion(for: triple)
    }
  }

  // SDK info is computed lazily. This should not generally be accessed directly.
  private var _sdkInfo: DarwinSDKInfo? = nil

  static func readSDKInfo(_ fileSystem: FileSystem, _ sdkPath: VirtualPath.Handle) -> DarwinSDKInfo? {
    let sdkSettingsPath = VirtualPath.lookup(sdkPath).appending(component: "SDKSettings.json")
    guard let contents = try? fileSystem.readFileContents(sdkSettingsPath) else { return nil }
    guard let sdkInfo = try? JSONDecoder().decode(DarwinSDKInfo.self,
                                                  from: Data(contents.contents)) else { return nil }
    return sdkInfo
  }

  func getTargetSDKInfo(sdkPath: VirtualPath.Handle) -> DarwinSDKInfo? {
    if let info = _sdkInfo {
      return info
    } else {
      self._sdkInfo = DarwinToolchain.readSDKInfo(fileSystem, sdkPath)
      return self._sdkInfo
    }
  }

  /// 32-bit iOS ends with iOS 10, so Clang rejects a 32-bit iOS triple that carries the version of a newer
  /// SDK. Such a target keeps the triple given by `-target` for its Clang dependencies.
  private static func is32BitiOS(_ triple: Triple) -> Bool {
    return triple.isiOS && !triple.isTvOS && triple.arch?.is32Bit == true
  }

  public func addPlatformSpecificCommonFrontendOptions(
    commandLine: inout [Job.ArgTemplate],
    inputs: inout [TypedVirtualPath],
    frontendTargetInfo: FrontendTargetInfo,
    driver: inout Driver,
    skipMacroOptions: Bool
  ) throws {
    let sdkPath = frontendTargetInfo.sdkPath?.path
    let sdkInfo: DarwinSDKInfo? = sdkPath != nil ? getTargetSDKInfo(sdkPath: sdkPath!) : nil

    // Pass down -clang-target.
    // If not specified otherwise, we should use the same triple as -target
    if !driver.parsedOptions.hasArgument(.disableClangTarget) &&
        driver.isFrontendArgSupported(.clangTarget) &&
        driver.isExplicitModuleBuildEnabled {
      // The common target triple for all Clang dependencies of this compilation,
      // both direct and transitive is computed as:
      // 1. An explicitly-specified `-clang-target` argument to this driver invocation
      // 2. (On Darwin) The target triple of the selected SDK
      var clangTargetTriple: String? = nil
      if let explicitClangTripleArg = driver.parsedOptions.getLastArgument(.clangTarget)?.asSingle {
        clangTargetTriple = explicitClangTripleArg
      } else if let sdkInfo = sdkInfo, !Self.is32BitiOS(frontendTargetInfo.target.triple) {
        let currentTriple = frontendTargetInfo.target.triple
        let sdkVersionedOSString = currentTriple.osNameUnversioned + sdkInfo.clangTargetVersion(for: currentTriple).sdkVersionString
        clangTargetTriple = currentTriple.triple.replacingOccurrences(of: currentTriple.osName, with: sdkVersionedOSString)
      }

      if let clangTargetTriple {
        commandLine.appendFlag(.clangTarget)
        commandLine.appendFlag(clangTargetTriple)
      }

      // Repeat the above for the '-target-variant' flag
      if driver.parsedOptions.contains(.targetVariant),
        driver.isFrontendArgSupported(.clangTargetVariant),
        let targetVariantTripleStr = frontendTargetInfo.targetVariant?.triple
      {
        var clangTargetVariantTriple: String? = nil
        if let explicitClangTargetVariantArg = driver.parsedOptions.getLastArgument(.clangTargetVariant)?.asSingle {
          clangTargetVariantTriple = explicitClangTargetVariantArg
        } else if let sdkInfo {
          let currentVariantTriple = targetVariantTripleStr
          let sdkVersionedOSSString =
            currentVariantTriple.osNameUnversioned
            + sdkInfo.clangTargetVersion(for: currentVariantTriple).sdkVersionString
          clangTargetVariantTriple = currentVariantTriple.triple.replacingOccurrences(
            of: currentVariantTriple.osName, with: sdkVersionedOSSString)
        }

        if let clangTargetVariantTriple {
          commandLine.appendFlag(.clangTargetVariant)
          commandLine.appendFlag(clangTargetVariantTriple)
        }
      }
    }

    guard let sdkPath, let sdkInfo else { return }

    commandLine.append(.flag("-target-sdk-version"))
    commandLine.append(.flag(sdkInfo.sdkVersion(for: frontendTargetInfo.target.triple).sdkVersionString))

    if let targetVariantTriple = frontendTargetInfo.targetVariant?.triple {
      commandLine.append(.flag("-target-variant-sdk-version"))
      commandLine.append(.flag(sdkInfo.sdkVersion(for: targetVariantTriple).sdkVersionString))
    }

    if driver.isFrontendArgSupported(.targetSdkName) {
      commandLine.append(.flag(Option.targetSdkName.spelling))
      commandLine.append(.flag(sdkInfo.canonicalName))
    }

    // We should be able to pass down prebuilt module dir for all other SDKs.
    // For macCatalyst, doing so is specifically necessary because -target-sdk-version
    // doesn't always match the macosx sdk version so the compiler may fail to find
    // the prebuilt module in the versioned sub-dir.
    if frontendTargetInfo.target.triple.isMacCatalyst {
      let resourceDirPath = VirtualPath.lookup(frontendTargetInfo.runtimeResourcePath.path)
      let basePrebuiltModulesPath = resourceDirPath.appending(components: "macosx", "prebuilt-modules")

      // Ensure we pass a path that exists. This matches logic used in the Swift frontend.
      let prebuiltModulesPath: VirtualPath = try {
        var versionString = sdkInfo.versionString
        repeat {
          let versionedPrebuiltModulesPath =
            basePrebuiltModulesPath.appending(component: versionString)
          if try fileSystem.exists(versionedPrebuiltModulesPath) {
            return versionedPrebuiltModulesPath
          } else if versionString.hasSuffix(".0") {
            versionString.removeLast(2)
          } else {
            return basePrebuiltModulesPath
          }
        } while true
      }()

      commandLine.appendFlag(.prebuiltModuleCachePath)
      commandLine.appendPath(prebuiltModulesPath)
    }

    if driver.isFrontendArgSupported(.externalPluginPath) && !skipMacroOptions {
      // If the PLATFORM_DIR environment variable is set, also add plugin
      // paths into it. Since this is a user override, it comes beore the
      // default platform path that's based on the SDK.
      if let platformDir = env["PLATFORM_DIR"],
         let platformPath = try? VirtualPath(path: platformDir) {
        addPluginPaths(
          forPlatform: platformPath,
          commandLine: &commandLine
        )
      }

      // Determine the platform path based on the SDK path.
      addPluginPaths(
        forPlatform: VirtualPath.lookup(sdkPath)
          .parentDirectory
          .parentDirectory
          .parentDirectory,
        commandLine: &commandLine
      )
    }
  }

  /// Given the platform path (e.g., a path into something like iPhoneOS.platform),
  /// add external plugin path arguments for compiler plugins that are distributed
  /// within that path.
  func addPluginPaths(
    forPlatform origPlatformPath: VirtualPath,
    commandLine: inout [Job.ArgTemplate]
  ) {
    // For simulator platforms, look into the corresponding device platform instance,
    // because they share compiler plugins.
    let platformPath: VirtualPath
    if let simulatorRange = origPlatformPath.basename.range(of: "Simulator.platform") {
      let devicePlatform = origPlatformPath.basename.replacingCharacters(in: simulatorRange, with: "OS.platform")
      platformPath = origPlatformPath.parentDirectory.appending(component: devicePlatform)
    } else {
      platformPath = origPlatformPath
    }

    // Default paths for compiler plugins within the platform (accessed via that
    // platform's plugin server).
    let platformPathRoot = platformPath.appending(components: "Developer", "usr")
    commandLine.appendFlag(.externalPluginPath)
    commandLine.appendFlag("\(platformPathRoot.pluginPath.name)#\(platformPathRoot.pluginServerPath.name)")

    commandLine.appendFlag(.externalPluginPath)
    commandLine.appendFlag("\(platformPathRoot.localPluginPath.name)#\(platformPathRoot.pluginServerPath.name)")
  }
}

extension Diagnostic.Message {
    static var warn_arclite_not_found_when_link_objc_runtime: Diagnostic.Message {
      .warning(
        "unable to find Objective-C runtime support library 'arclite'; " +
        "pass '-no-link-objc-runtime' to silence this warning"
      )
    }
}

private extension Version {
  var sdkVersionString: String {
    if patch == 0 && prerelease.isEmpty && metadata.isEmpty {
      return "\(major).\(minor)"
    }
    return self.description
  }
}

extension VirtualPath {
  // Given a virtual path pointing into a toolchain/SDK/platform, produce the
  // path to `swift-plugin-server`.
  fileprivate var pluginServerPath: VirtualPath {
#if os(Windows)
    self.appending(components: "bin", "swift-plugin-server.exe")
#else
    self.appending(components: "bin", "swift-plugin-server")
#endif
  }

  // Given a virtual path pointing into a toolchain/SDK/platform, produce the
  // path to the plugins.
  var pluginPath: VirtualPath {
#if os(Windows)
    self.appending(components: "bin")
#else
    self.appending(components: "lib", "swift", "host", "plugins")
#endif
  }

  // Given a virtual path pointing into a toolchain/SDK/platform, produce the
  // path to the plugins.
  var localPluginPath: VirtualPath {
    self.appending(component: "local").pluginPath
  }
}
