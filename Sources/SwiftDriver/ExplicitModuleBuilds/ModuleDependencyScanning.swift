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

import protocol TSCBasic.FileSystem
import struct TSCBasic.AbsolutePath
import struct TSCBasic.RelativePath
import struct TSCBasic.Diagnostic
import var TSCBasic.localFileSystem
import var TSCBasic.stdoutStream
import typealias TSCBasic.ProcessEnvironmentBlock

import SwiftOptions
import struct Foundation.Data
import class Foundation.JSONEncoder
import class Foundation.JSONDecoder
import var Foundation.EXIT_SUCCESS

extension Diagnostic.Message {
  static func warn_scan_dylib_not_found() -> Diagnostic.Message {
    .warning("Unable to locate libSwiftScan. Fallback to `swift-frontend` dependency scanner invocation.")
  }
  static func warn_scan_dylib_load_failed(_ libPath: String) -> Diagnostic.Message {
    .warning("In-process dependency scan query failed due to incompatible libSwiftScan (\(libPath)). Fallback to `swift-frontend` dependency scanner invocation. Specify '-nonlib-dependency-scanner' to silence this warning.")
  }
  static func warn_incremental_dependency_scan_non_incremental_no_cache_path() -> Diagnostic.Message {
    .warning("ignoring '-incremental-dependency-scan' in a non-incremental build without '-incremental-dependency-scan-cache-path'; the dependency scan cache will not be used")
  }
  static func error_caching_enabled_libswiftscan_load_failure(_ libPath: String) -> Diagnostic.Message {
    .error("Swift Caching enabled - libSwiftScan load failed (\(libPath)).")
  }
  static func scanner_diagnostic_error(_ message: String) -> Diagnostic.Message {
    return .error(message)
  }
  static func scanner_diagnostic_warn(_ message: String) -> Diagnostic.Message {
    .warning(message)
  }
  static func scanner_diagnostic_note(_ message: String) -> Diagnostic.Message {
    .note(message)
  }
  static func scanner_diagnostic_remark(_ message: String) -> Diagnostic.Message {
    .remark(message)
  }
}

@_spi(Testing) public extension Driver {
  /// Scan the current module's input source-files to compute its direct and transitive
  /// module dependencies.
  mutating func scanModuleDependencies(forVariantModule: Bool = false)
  throws -> InterModuleDependencyGraph {
    let dependencyGraph = try performDependencyScan(forVariantModule: forVariantModule)

    if parsedOptions.hasArgument(.printPreprocessedExplicitDependencyGraph) {
      try stdoutStream.send(dependencyGraph.toJSONString())
      stdoutStream.flush()
    }

    if parsedOptions.hasArgument(.printExplicitDependencyGraph) {
      let outputFormat = parsedOptions.getLastArgument(.explicitDependencyGraphFormat)?.asSingle
      if outputFormat == nil || outputFormat == "json" {
        try stdoutStream.send(dependencyGraph.toJSONString())
      } else if outputFormat == "dot" {
        var stream = stdoutStream
        DOTModuleDependencyGraphSerializer(dependencyGraph).writeDOT(to: &stream)
      }
      stdoutStream.flush()
    }

    // If we're only supposed to explain a dependency on a given module, do so now.
    if let explainModuleName = parsedOptions.getLastArgument(.explainModuleDependencyDetailed) {
      try explainModuleDependency(explainModuleName.asSingle, allPaths: true, moduleDependencyGraph: dependencyGraph)
    } else if let explainModuleNameDetailed = parsedOptions.getLastArgument(.explainModuleDependency) {
      try explainModuleDependency(explainModuleNameDetailed.asSingle, allPaths: false, moduleDependencyGraph: dependencyGraph)
    }

    return dependencyGraph
  }
}

public extension Driver {
  /// Precompute the dependencies for a given Swift compilation, producing a
  /// dependency graph including all Swift and C module files and
  /// source files.
  mutating func dependencyScanningJob(forVariantModule: Bool = false) throws -> Job {
    let (inputs, commandLine) = try dependencyScannerInvocationCommand(forVariantModule: forVariantModule)

    // Construct the scanning job.
    return Job(moduleName: moduleOutputInfo.name,
               kind: .scanDependencies,
               tool: try toolchain.resolvedTool(.swiftCompiler),
               commandLine: commandLine,
               displayInputs: inputs,
               inputs: inputs,
               primaryInputs: [],
               outputs: [TypedVirtualPath(file: .standardOutput, type: .jsonDependencies)])
  }

  /// Path to serialize/reuse the dependency-scan cache: an explicit caller-provided
  /// path when given, else the build-record location. A non-incremental build has no
  /// build record to anchor the cache, so it must supply an explicit path; without one
  /// the cache is disabled (and a warning is emitted).
  private var dependencyScanSerializedResultPath: VirtualPath? {
    mutating get {
      if let explicitPath = parsedOptions.getLastArgument(.incrementalDependencyScanCachePath)?.asSingle {
        return try? VirtualPath(path: explicitPath)
      }
      // The build record anchors the scan cache in incremental builds.
      if let path = buildRecordInfo?.dependencyScanSerializedResultPath {
        return path
      }
      // A non-incremental build has no build record to anchor the cache; the client
      // must provide an explicit path. Without one, warn and do not use a cache.
      diagnosticEngine.emit(.warn_incremental_dependency_scan_non_incremental_no_cache_path())
      return nil
    }
  }

  /// Generate a full command-line invocation to be used for the dependency scanning action
  /// on the target module.
  @_spi(Testing) mutating func dependencyScannerInvocationCommand(forVariantModule: Bool = false)
  throws -> ([TypedVirtualPath],[Job.ArgTemplate]) {
    // Aggregate the fast dependency scanner arguments
    var inputs: [TypedVirtualPath] = []
    var commandLine: [Job.ArgTemplate] = swiftCompilerPrefixArgs.map { Job.ArgTemplate.flag($0) }
    commandLine.appendFlag("-frontend")
    commandLine.appendFlag("-scan-dependencies")
    try addCommonFrontendOptions(commandLine: &commandLine, inputs: &inputs, kind: .scanDependencies,
                                 bridgingHeaderHandling: .parsed,
                                 explicitModulePlanner: nil,
                                 forVariantEmitModule: forVariantModule)
    try addRuntimeLibraryFlags(commandLine: &commandLine)

    if isFrontendArgSupported(.clangScannerModuleCachePath) {
      try commandLine.appendLast(.clangScannerModuleCachePath, from: &parsedOptions)
    }
    if isFrontendArgSupported(.sdkModuleCachePath) {
      try commandLine.appendLast(.sdkModuleCachePath, from: &parsedOptions)
    }

    if isFrontendArgSupported(.scannerModuleValidation) {
      commandLine.appendFlag(.scannerModuleValidation)
    }

    if isFrontendArgSupported(.scannerPrefixMapPaths) {
      // construct `-scanner-prefix-map-paths` for scanner.
      for (key, value) in prefixMapping {
        commandLine.appendFlag(.scannerPrefixMapPaths)
        commandLine.appendFlag(key.pathString)
        commandLine.appendFlag(value.pathString)
      }
    } else if isFrontendArgSupported(.scannerPrefixMap) {
      for (key, value) in prefixMapping {
        commandLine.appendFlag(.scannerPrefixMap)
        commandLine.appendFlag(key.pathString + "=" + value.pathString)
      }
    }

    if (parsedOptions.contains(.driverShowIncremental) ||
        parsedOptions.contains(.dependencyScanCacheRemarks)) &&
       isFrontendArgSupported(.dependencyScanCacheRemarks) {
      commandLine.appendFlag(.dependencyScanCacheRemarks)
    }

    // command-line flag registers a dependency with the dependency scanner
    // without causing it to be implicitly imported in compilation tasks
    for moduleNameArg in parsedOptions.arguments(for: .registerModuleDependency) {
      let moduleName = moduleNameArg.argument.asSingle
      if isFrontendArgSupported(.dependencyOnlyImport) {
        commandLine.appendFlag(.dependencyOnlyImport)
      } else {
        commandLine.appendFlag(.importModule)
      }
      commandLine.appendFlag(moduleName)
    }

    // The scan cache is independent of the compilation mode: enable it for any
    // -incremental-dependency-scan build, including whole-module ones with no
    // build record. -validate-prior-dependency-scan-cache implies support for
    // the other three cache flags.
    if parsedOptions.contains(.incrementalDependencyScan),
       isFrontendArgSupported(.validatePriorDependencyScanCache),
       let serializationPath = dependencyScanSerializedResultPath {
      commandLine.appendFlag(.dependencyScanCachePath)
      commandLine.appendPath(serializationPath)
      commandLine.appendFlag(.reuseDependencyScanCache)
      commandLine.appendFlag(.validatePriorDependencyScanCache)
      commandLine.appendFlag(.serializeDependencyScanCache)
    }

    if isFrontendArgSupported(.autoBridgingHeaderChaining) {
      if parsedOptions.hasFlag(positive: .autoBridgingHeaderChaining,
                               negative: .noAutoBridgingHeaderChaining,
                               default: false) || isCachingEnabled {
        if producePCHJob {
          commandLine.appendFlag(.autoBridgingHeaderChaining)
        } else {
          diagnosticEngine.emit(.warning("-auto-bridging-header-chaining requires generatePCH job, no chaining will be performed"))
          commandLine.appendFlag(.noAutoBridgingHeaderChaining)
        }
      } else {
        commandLine.appendFlag(.noAutoBridgingHeaderChaining)
      }
    }

    // Provide a directory to path to scanner for where the chained bridging header will be.
    // Prefer writing next to pch output, otherwise next to module output path before fallback to temp directory for non-caching build.
    if isFrontendArgSupported(.scannerOutputDir) {
      if let outputDir = try? computePrecompiledBridgingHeaderDir(&parsedOptions,
                                                                  compilerMode: compilerMode) {
        commandLine.appendFlag(.scannerOutputDir)
        commandLine.appendPath(outputDir)
      } else {
        commandLine.appendFlag(.scannerOutputDir)
        commandLine.appendPath(VirtualPath.temporary(try RelativePath(validating: "scanner")))
      }
    }

    if isFrontendArgSupported(.resolvedPluginVerification) {
      commandLine.appendFlag(.resolvedPluginVerification)
    }

    if let depScanSerializedDiagnosticsPath = dependencyScanSerializedDiagnosticsPath {
      commandLine.appendFlag("-serialize-diagnostics-path")
      commandLine.appendPath(VirtualPath.lookup(depScanSerializedDiagnosticsPath))
    }
    if let depScanSarifDiagnosticsPath = dependencyScanSarifDiagnosticsPath {
      commandLine.appendFlag("-serialize-diagnostics-sarif-path")
      commandLine.appendPath(VirtualPath.lookup(depScanSarifDiagnosticsPath))
    }

    // loadedModuleTrace file.
    if loadedModuleTraceEmittedByScanner, let tracePath = loadedModuleTracePath {
      commandLine.appendFlag(.emitLoadedModuleTracePath)
      commandLine.appendPath(VirtualPath.lookup(tracePath))
    }

    // Pass on the input files
    commandLine.append(contentsOf: inputFiles.filter { $0.type == .swift }.map { .path($0.file) })
    return (inputs, commandLine)
  }

  static func sanitizeCommandForLibScanInvocation(_ command: inout [String]) {
    // Remove the tool executable to only leave the arguments. When passing the
    // command line into libSwiftScan, the library is itself the tool and only
    // needs to parse the remaining arguments.
    command.removeFirst()
    // We generate full swiftc -frontend -scan-dependencies invocations in order to also be
    // able to launch them as standalone jobs. Frontend's argument parser won't recognize
    // -frontend when passed directly.
    if command.first == "-frontend" {
      command.removeFirst()
    }
  }

  mutating func performImportPrescan() throws -> InterModuleDependencyImports {
    let preScanJob = try importPreScanningJob()
    let forceResponseFiles = parsedOptions.hasArgument(.driverForceResponseFiles)
    let imports: InterModuleDependencyImports

    if supportInProcessSwiftScanQueries {
      var scanDiagnostics: [ScannerDiagnosticPayload] = []
      guard let cwd = workingDirectory ?? fileSystem.currentWorkingDirectory else {
        throw DependencyScanningError.dependencyScanFailed("cannot determine working directory")
      }
      var command = try Self.itemizedJobCommand(of: preScanJob,
                                                useResponseFiles: .disabled,
                                                using: executor.resolver)
      Self.sanitizeCommandForLibScanInvocation(&command)
      // The scan finds tools and libraries relative to the compiler that runs the jobs.
      let compilerExecutablePath = try toolchain.resolvedTool(.swiftCompiler).path
      do {
        imports = try interModuleDependencyOracle.getImports(workingDirectory: cwd,
                                                             compilerExecutablePath: compilerExecutablePath,
                                                             moduleAliases: moduleOutputInfo.aliases,
                                                             commandLine: command,
                                                             diagnostics: &scanDiagnostics)
      }
    } else {
      // Fallback to legacy invocation of the dependency scanner with
      // `swift-frontend -scan-dependencies -import-prescan`
      imports =
        try self.executor.execute(job: preScanJob,
                                  capturingJSONOutputAs: InterModuleDependencyImports.self,
                                  forceResponseFiles: forceResponseFiles,
                                  recordedInputMetadata: recordedInputMetadata)
    }
    return imports
  }

  internal func emitScannerDiagnostics(_ diagnostics: [ScannerDiagnosticPayload]) throws {
      for diagnostic in diagnostics {
        switch diagnostic.severity {
        case .error:
          diagnosticEngine.emit(.scanner_diagnostic_error(diagnostic.message),
                                location: diagnostic.sourceLocation)
        case .warning:
          diagnosticEngine.emit(.scanner_diagnostic_warn(diagnostic.message),
                                location: diagnostic.sourceLocation)
        case .note:
          diagnosticEngine.emit(.scanner_diagnostic_note(diagnostic.message),
                                location: diagnostic.sourceLocation)
        case .remark:
          diagnosticEngine.emit(.scanner_diagnostic_remark(diagnostic.message),
                                location: diagnostic.sourceLocation)
        case .ignored:
          diagnosticEngine.emit(.scanner_diagnostic_error(diagnostic.message),
                                location: diagnostic.sourceLocation)
        }
      }
  }

  mutating func performDependencyScan(forVariantModule: Bool = false) throws -> InterModuleDependencyGraph {
    let scannerJob = try dependencyScanningJob(forVariantModule: forVariantModule)
    let forceResponseFiles = parsedOptions.hasArgument(.driverForceResponseFiles)
    let dependencyGraph: InterModuleDependencyGraph

    if parsedOptions.contains(.v) {
      let arguments: [String] = try executor.resolver.resolveArgumentList(for: scannerJob,
                                                                          useResponseFiles: .disabled)
      stdoutStream.send("\(arguments.map { $0.spm_shellEscaped() }.joined(separator: " "))\n")
      stdoutStream.flush()
    }

    if supportInProcessSwiftScanQueries {
      var scanDiagnostics: [ScannerDiagnosticPayload] = []
      guard let cwd = workingDirectory ?? fileSystem.currentWorkingDirectory else {
        throw DependencyScanningError.dependencyScanFailed("cannot determine working directory")
      }
      var command = try Self.itemizedJobCommand(of: scannerJob,
                                                useResponseFiles: .disabled,
                                                using: executor.resolver)
      Self.sanitizeCommandForLibScanInvocation(&command)
      // The scan finds tools and libraries relative to the compiler that runs the jobs.
      let compilerExecutablePath = try toolchain.resolvedTool(.swiftCompiler).path
      do {
        dependencyGraph = try interModuleDependencyOracle.getDependencies(workingDirectory: cwd,
                                                                          compilerExecutablePath: compilerExecutablePath,
                                                                          moduleAliases: moduleOutputInfo.aliases,
                                                                          commandLine: command,
                                                                          diagnostics: &scanDiagnostics)
        try emitScannerDiagnostics(scanDiagnostics)
      }
    } else {
      // Fallback to legacy invocation of the dependency scanner with
      // `swift-frontend -scan-dependencies`
      do {
        dependencyGraph =
          try self.executor.execute(job: scannerJob,
                                    capturingJSONOutputAs: InterModuleDependencyGraph.self,
                                    forceResponseFiles: forceResponseFiles,
                                    recordedInputMetadata: recordedInputMetadata)
      } catch let JobExecutionError.jobFailedWithNonzeroExitCode(exitCode, stderr) {
        diagnosticEngine.emit(.error("dependency scan command failed with exit code \(exitCode)\n\(stderr)"))
        throw ErrorDiagnostics.emitted
      }
    }
    return dependencyGraph
  }

  /// Precompute the set of module names as imported by the current module
  mutating private func importPreScanningJob() throws -> Job {
    // Aggregate the fast dependency scanner arguments
    var inputs: [TypedVirtualPath] = []
    var commandLine: [Job.ArgTemplate] = swiftCompilerPrefixArgs.map { Job.ArgTemplate.flag($0) }
    commandLine.appendFlag("-frontend")
    commandLine.appendFlag("-scan-dependencies")
    commandLine.appendFlag("-import-prescan")
    try addCommonFrontendOptions(commandLine: &commandLine, inputs: &inputs, kind: .scanDependencies,
                                 bridgingHeaderHandling: .parsed,
                                 explicitModulePlanner: nil)
    try addRuntimeLibraryFlags(commandLine: &commandLine)

    // Pass on the input files
    commandLine.append(contentsOf: inputFiles.map { .path($0.file) })

    // Construct the scanning job.
    return Job(moduleName: moduleOutputInfo.name,
               kind: .scanDependencies,
               tool: try toolchain.resolvedTool(.swiftCompiler),
               commandLine: commandLine,
               displayInputs: inputs,
               inputs: inputs,
               primaryInputs: [],
               outputs: [TypedVirtualPath(file: .standardOutput, type: .jsonDependencies)])
  }

  static func itemizedJobCommand(of job: Job, useResponseFiles: ResponseFileHandling,
                                 using resolver: ArgsResolver) throws -> [String] {
    // Because the command-line passed to libSwiftScan does not go through the shell
    // we must ensure that we generate a shell-escaped string for all arguments/flags that may
    // potentially need it.
    return try resolver.resolveArgumentList(for: job,
                                            useResponseFiles: useResponseFiles).0.map { $0.spm_shellEscaped() }
  }

  static func getRootPath(of toolchain: Toolchain, env: ProcessEnvironmentBlock)
  throws -> AbsolutePath {
    return try toolchain.getToolPath(.swiftCompiler)
      .parentDirectory // bin
      .parentDirectory // toolchain root
  }
}

extension Driver {
  var supportInProcessSwiftScanQueries: Bool { return self.swiftScanLibInstance != nil }
}
