//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import Foundation
@_spi(Testing) import SwiftDriver
import SwiftOptions
import TSCBasic
import TestUtilities
import Testing

@Suite struct SarifDiagnosticsTests {
  /// The diagnostics log types a job produces, in order.
  func diagnosticsTypes(_ job: Job) -> [FileType] {
    job.outputs.map(\.type).filter {
      [.diagnostics, .sarifDiagnostics, .emitModuleDiagnostics, .emitModuleSarifDiagnostics].contains($0)
    }
  }

  /// Each path flag is present exactly when the job has a log of its type, and
  /// is followed by that log's path.
  func expectPathFlags(_ job: Job, _ flagTypes: [String: FileType], _ comment: String) throws {
    for (flag, type) in flagTypes {
      let log = job.outputs.first { $0.type == type }
      #expect(job.commandLine.contains(.flag(flag)) == (log != nil), "\(comment) \(flag)")
      if let log {
        #expect(job.commandLine.contains(subsequence: [.flag(flag), .path(log.file)]), "\(comment) \(flag)")
      }
    }
  }

  /// The flags requesting each format, and the logs they produce.
  static let formatCases: [(flags: [String], types: [FileType])] = [
    (["-serialize-diagnostics-sarif"], [.sarifDiagnostics])
  ]

  /// Each compile job writes a log for each requested format, passing each
  /// with its own path flag.
  @Test func compileJobsWriteEachRequestedFormat() async throws {
    for (flags, types) in Self.formatCases {
      var driver = try TestDriver(args: ["swiftc", "-typecheck", "foo.swift", "bar.swift"] + flags)
      let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
      let compileJobs = plannedJobs.filter { $0.kind == .compile }
      #expect(compileJobs.count == 2, "\(flags)")

      for job in compileJobs {
        #expect(diagnosticsTypes(job) == types, "\(flags)")
        try expectPathFlags(job, ["-serialize-diagnostics-sarif-path": .sarifDiagnostics], "\(flags)")
        // The path flags carry the format, so the on/off flags are not passed.
        #expect(!job.commandLine.contains(.flag("-serialize-diagnostics-sarif")), "\(flags)")
      }
    }
  }

  /// Each log is named after the primary output it accompanies.
  @Test func logsSitBesideObjectFile() async throws {
    var driver = try TestDriver(args: [
      "swiftc", "-c", "foo.swift", "bar.swift", "-serialize-diagnostics-sarif",
    ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let compileJobs = plannedJobs.filter { $0.kind == .compile }
    #expect(compileJobs.count == 2)

    for job in compileJobs {
      let object = try #require(job.outputs.first { $0.type == .object })
      let log = try #require(job.outputs.first { $0.type == .sarifDiagnostics })
      #expect(!log.file.isTemporary)
      #expect(log.file.basenameWithoutExt == object.file.basenameWithoutExt)
      #expect(log.file.extension == "sarif")
      #expect(job.commandLine.contains(.path(log.file)))
    }
  }

  /// A batch job carries one log per primary in each format, with one path
  /// flag per primary.
  @Test func batchModeJobWritesEachFormatPerPrimary() async throws {
    var driver = try TestDriver(args: [
      "swiftc", "-c", "foo.swift", "bar.swift", "-enable-batch-mode", "-driver-batch-count", "1",
      "-serialize-diagnostics-sarif",
    ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let compileJobs = plannedJobs.filter { $0.kind == .compile }
    #expect(compileJobs.count == 1)

    for job in compileJobs {
      #expect(job.outputs.filter { $0.type == .sarifDiagnostics }.count == 2)
      #expect(job.commandLine.filter { $0 == .flag("-serialize-diagnostics-sarif-path") }.count == 2)
    }
  }

  /// The supplementary output file map a job passes to the frontend.
  func supplementaryOutputFileMap(_ commandLine: [Job.ArgTemplate]) throws -> OutputFileMap {
    let index = try #require(commandLine.firstIndex(of: .flag("-supplementary-output-file-map")))
    guard case let .path(path) = commandLine[index + 1],
      case let .fileList(_, fileList) = path,
      case let .outputFileMap(map) = fileList
    else {
      throw StringError("Unexpected argument for supplementary output file map")
    }
    return map
  }

  /// When paths go in a supplementary output file map, each primary's entry
  /// names a log in each format.
  @Test func supplementaryOutputFileMapNamesEachFormat() async throws {
    var driver = try TestDriver(args: [
      "swiftc", "-c", "foo.swift", "bar.swift", "-driver-filelist-threshold=0",
      "-serialize-diagnostics-sarif",
    ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let compileJobs = plannedJobs.filter { $0.kind == .compile }
    #expect(compileJobs.count == 2)

    for job in compileJobs {
      #expect(!job.commandLine.contains(.flag("-serialize-diagnostics-sarif-path")))
      let primary = try #require(job.primaryInputs.first)
      let entry = try #require(try supplementaryOutputFileMap(job.commandLine).entries[primary.fileHandle])
      let sarif = try #require(job.outputs.first { $0.type == .sarifDiagnostics })
      #expect(entry[.sarifDiagnostics] == sarif.fileHandle)
    }
  }

  /// An output file map's 'sarif-diagnostics' entry names the SARIF log, and
  /// its 'diagnostics' entry names the binary one; each is used only when its
  /// format is requested.
  @Test func outputFileMapNamesEachFormat() async throws {
    try await withTemporaryDirectory { path in
      let foo = path.appending(component: "foo.swift")
      let ofmPath = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofmPath) {
        $0.send(
          """
          {
            "\(foo.nativePathString(escaped: true))": {
              "sarif-diagnostics": "/out/foo-from-map.sarif"
            }
          }
          """
        )
      }

      var driver = try TestDriver(
        args: ["swiftc", "-typecheck", foo.pathString, "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString])
      let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
      let compileJob = try #require(plannedJobs.first { $0.kind == .compile })
      #expect(diagnosticsTypes(compileJob) == [.sarifDiagnostics])
      let expected = VirtualPath.absolute(try .init(validating: "/out/foo-from-map.sarif"))
      #expect(compileJob.outputs.first { $0.type == .sarifDiagnostics }?.file == expected)
      #expect(compileJob.commandLine.contains(.path(expected)))
    }
  }

  /// In whole-module mode the single compile job takes each log path from the
  /// output file map's module-wide entry.
  @Test func wholeModuleUsesModuleEntryForEachFormat() async throws {
    try await withTemporaryDirectory { path in
      let ofmPath = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofmPath) {
        $0.send(
          """
          {
            "": {
              "sarif-diagnostics": "/out/module-from-map.sarif"
            }
          }
          """
        )
      }
      var driver = try TestDriver(args: [
        "swiftc", "-typecheck", "-wmo", "-module-name", "Test", "foo.swift", "bar.swift",
        "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString,
      ])
      let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
      let compileJobs = plannedJobs.filter { $0.kind == .compile }
      #expect(compileJobs.count == 1)
      let compileJob = try #require(compileJobs.first)
      #expect(
        compileJob.outputs.first { $0.type == .sarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/module-from-map.sarif")))
    }
  }

  /// In whole-module mode without an output file map, the single compile job
  /// derives a module-level path for each log.
  @Test func wholeModuleDerivesEachLog() async throws {
    var driver = try TestDriver(args: [
      "swiftc", "-typecheck", "-wmo", "-module-name", "Test", "foo.swift", "bar.swift",
      "-serialize-diagnostics-sarif",
    ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let compileJobs = plannedJobs.filter { $0.kind == .compile }
    #expect(compileJobs.count == 1)
    let compileJob = try #require(compileJobs.first)
    #expect(diagnosticsTypes(compileJob) == [.sarifDiagnostics])
    // The compile job should output a temporary SARIF file.
    #expect(compileJob.outputs.first { $0.type == FileType.sarifDiagnostics }?.file == .temporary(try .init(validating: "Test-1.sarif")))
    try expectPathFlags(compileJob, ["-serialize-diagnostics-sarif-path": .sarifDiagnostics], "wmo")

    // The SARIF merge job outputs the log to a path based on the module name.
    let sarifMergeJobs = plannedJobs.filter { $0.kind == .sarifMerge }
    #expect(sarifMergeJobs.count == 1)
    let sarifMergeJob = try #require(sarifMergeJobs.first)
    #expect(diagnosticsTypes(sarifMergeJob) == [.sarifDiagnostics])
    #expect(sarifMergeJob.outputs.first { $0.type == FileType.sarifDiagnostics }?.file.basename == "Test.sarif")
  }

  /// The diagnostics flags add no logs to jobs that do not produce them.
  @Test func otherJobsGetNoLogs() async throws {
    var driver = try TestDriver(args: [
      "swiftc", "-emit-library", "-emit-module", "-module-name", "Test",
      "foo.swift", "bar.swift", "-serialize-diagnostics-sarif",
    ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    #expect(plannedJobs.contains { $0.kind == .link })

    for job in plannedJobs where job.kind != .compile && job.kind != .emitModule && job.kind != .sarifMerge {
      #expect(diagnosticsTypes(job).isEmpty, "\(job.kind)")
      #expect(!job.commandLine.contains(.flag("-serialize-diagnostics-sarif-path")), "\(job.kind)")
    }
  }

  /// The emit-module job writes a log for each requested format, as the
  /// compile jobs do.
  @Test func emitModuleJobWritesEachRequestedFormat() async throws {
    var driver = try TestDriver(
      args: ["swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift", "-serialize-diagnostics-sarif"])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
    #expect(diagnosticsTypes(emitModuleJob) == [.emitModuleSarifDiagnostics])
    let log = try #require(emitModuleJob.outputs.first { $0.type == .emitModuleSarifDiagnostics })
    #expect(log.file.name.hasSuffix(".\(FileType.emitModuleSarifDiagnostics.rawValue)"))
    try expectPathFlags(emitModuleJob, ["-serialize-diagnostics-sarif-path": .emitModuleSarifDiagnostics], "-serialize-diagnostics-sarif")
  }

  /// The emit-module job takes each log path from the output file map's
  /// single-output entry for its type.
  @Test func emitModuleUsesOutputFileMapEntries() async throws {
    try await withTemporaryDirectory { path in
      let ofmPath = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofmPath) {
        $0.send(
          """
          {
            "": {
              "emit-module-sarif-diagnostics": "/out/module-from-map.emit-module.sarif"
            }
          }
          """
        )
      }
      var driver = try TestDriver(args: [
        "swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
        "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString,
      ])
      let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
      let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
      #expect(
        emitModuleJob.outputs.first { $0.type == .emitModuleSarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/module-from-map.emit-module.sarif")))
    }
  }

  /// With a compile output as well, the emit-module job still takes each log
  /// path from the output file map's single-output entry.
  @Test func emitModuleBesideCompileUsesOutputFileMapEntries() async throws {
    try await withTemporaryDirectory { path in
      let ofmPath = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofmPath) {
        $0.send(
          """
          {
            "": {
              "emit-module-sarif-diagnostics": "/out/module-from-map.emit-module.sarif"
            }
          }
          """
        )
      }
      var driver = try TestDriver(args: [
        "swiftc", "-c", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
        "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString,
      ])
      let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
      #expect(plannedJobs.contains { $0.kind == .compile })
      let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
      #expect(
        emitModuleJob.outputs.first { $0.type == .emitModuleSarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/module-from-map.emit-module.sarif")))
    }
  }

  /// Each explicit emit-module path names the log of its own format.
  @Test func emitModuleExplicitPathsNameEachLog() async throws {
    var driver = try TestDriver(args: [
      "swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-serialize-diagnostics-sarif",
      "-emit-module-serialize-diagnostics-sarif-path", "/out/explicit.sarif",
    ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
    let sarif = VirtualPath.absolute(try .init(validating: "/out/explicit.sarif"))
    #expect(emitModuleJob.outputs.first { $0.type == .emitModuleSarifDiagnostics }?.file == sarif)
    #expect(emitModuleJob.commandLine.contains(subsequence: [.flag("-serialize-diagnostics-sarif-path"), .path(sarif)]))
  }

  /// An explicit emit-module SARIF path requests that log by itself, as the
  /// binary path does.
  @Test func emitModuleExplicitSarifPathAloneWritesSarif() async throws {
    var driver = try TestDriver(args: [
      "swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-emit-module-serialize-diagnostics-sarif-path", "/out/explicit.sarif",
    ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
    #expect(diagnosticsTypes(emitModuleJob) == [.emitModuleSarifDiagnostics])
    #expect(
      emitModuleJob.outputs.first { $0.type == .emitModuleSarifDiagnostics }?.file
        == .absolute(try .init(validating: "/out/explicit.sarif")))
  }

  /// A PCH job writes a log for each requested format.
  @Test func pchWritesEachRequestedFormat() async throws {
    var driver = try TestDriver(
      args: [
        "swiftc", "-typecheck", "foo.swift",
        "-import-objc-header", "header.h", "-pch-output-dir", "/tmp/pch",
        "-emit-module-path", "/tmp/main.swiftmodule",
        "-serialize-diagnostics-sarif"
      ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let pchJob = try #require(plannedJobs.first { $0.kind == .generatePCH })
    #expect(diagnosticsTypes(pchJob) == [.sarifDiagnostics])
    let log = try #require(pchJob.outputs.first { $0.type == .sarifDiagnostics })
    #expect(log.file.parentDirectory == .absolute(try .init(validating: "/tmp/pch")))
    #expect(log.file.basename.hasPrefix("header-"))
    #expect(log.file.extension == "sarif")
    try expectPathFlags(pchJob, ["-serialize-diagnostics-sarif-path": .sarifDiagnostics], "-serialize-diagnostics-sarif")
  }

  /// A PCH job takes each log path from the output file map.
  @Test func pchUsesOutputFileMapEntries() async throws {
    try await withTemporaryDirectory { path in
      let header = path.appending(component: "header.h")
      let ofmPath = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofmPath) {
        $0.send(
          """
          {
            "\(header.nativePathString(escaped: true))": {
              "sarif-diagnostics": "/out/header-from-map.sarif"
            }
          }
          """
        )
      }
      var driver = try TestDriver(args: [
        "swiftc", "-typecheck", "foo.swift",
        "-import-objc-header", header.pathString, "-pch-output-dir", "/tmp/pch",
        "-output-file-map", ofmPath.pathString,
        "-serialize-diagnostics-sarif",
      ])
      let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
      let pchJob = try #require(plannedJobs.first { $0.kind == .generatePCH })
      #expect(
        pchJob.outputs.first { $0.type == .sarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/header-from-map.sarif")))
    }
  }

  /// Without a module path to derive a name from, a persistent PCH's logs are
  /// temporary files.
  @Test func pchWithoutModulePathUsesTemporaryFiles() async throws {
    var driver = try TestDriver(args: [
      "swiftc", "-typecheck", "foo.swift",
      "-import-objc-header", "header.h", "-pch-output-dir", "/tmp/pch",
      "-serialize-diagnostics-sarif",
    ])
    let plannedJobs = try await driver.planBuild().removingAutolinkExtractJobs()
    let pchJob = try #require(plannedJobs.first { $0.kind == .generatePCH })
    let log = try #require(pchJob.outputs.first { $0.type == .sarifDiagnostics })
    #expect(log.file.isTemporary)
    #expect(log.file.extension == "sarif")
  }

  /// The dependency scan writes a log for each requested format.
  @Test func dependencyScanWritesEachRequestedFormat() throws {
    var driver = try TestDriver(
      args: ["swiftc", "-explicit-module-build", "-module-name", "Test", "foo.swift", "-serialize-diagnostics-sarif"])
    let resolver = try ArgsResolver(fileSystem: localFileSystem)
    let scannerCommand = try driver.dependencyScannerInvocationCommand().1.map { try resolver.resolve($0) }
    let index = try #require(scannerCommand.firstIndex(of: "-serialize-diagnostics-sarif-path"))
    #expect(scannerCommand[index + 1].hasSuffix("Test.dependency-scan.sarif"))
  }

  /// Each explicit dependency-scan path names the log of its own format.
  @Test func dependencyScanExplicitPathsNameEachLog() throws {
    var driver = try TestDriver(args: [
      "swiftc", "-explicit-module-build", "-module-name", "Test", "foo.swift",
      "-serialize-diagnostics-sarif",
      "-dependency-scan-serialize-diagnostics-sarif-path", "/out/scan.sarif",
    ])
    let resolver = try ArgsResolver(fileSystem: localFileSystem)
    let scannerCommand = try driver.dependencyScannerInvocationCommand().1.map { try resolver.resolve($0) }
    #expect(
      scannerCommand.contains(
        subsequence: ["-serialize-diagnostics-sarif-path", try AbsolutePath(validating: "/out/scan.sarif").pathString]))
  }

  /// In whole-module mode the dependency scan takes each log path from the
  /// output file map's module-wide entry.
  @Test func dependencyScanUsesModuleEntryForEachFormat() throws {
    try withTemporaryDirectory { path in
      let ofmPath = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofmPath) {
        $0.send(
          """
          {
            "": {
              "dependency-scan-sarif-diagnostics": "/out/scan-from-map.sarif"
            }
          }
          """
        )
      }
      var driver = try TestDriver(args: [
        "swiftc", "-explicit-module-build", "-wmo", "-module-name", "Test", "foo.swift",
        "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString,
      ])
      let resolver = try ArgsResolver(fileSystem: localFileSystem)
      let scannerCommand = try driver.dependencyScannerInvocationCommand().1.map { try resolver.resolve($0) }
      #expect(
        scannerCommand.contains(
          subsequence: [
            "-serialize-diagnostics-sarif-path", try AbsolutePath(validating: "/out/scan-from-map.sarif").pathString,
          ]))
    }
  }

  /// An explicit dependency-scan SARIF path requests that log by itself.
  @Test func dependencyScanExplicitSarifPathAloneWritesSarif() throws {
    var driver = try TestDriver(args: [
      "swiftc", "-explicit-module-build", "-module-name", "Test", "foo.swift",
      "-dependency-scan-serialize-diagnostics-sarif-path", "/out/scan.sarif",
    ])
    let resolver = try ArgsResolver(fileSystem: localFileSystem)
    let scannerCommand = try driver.dependencyScannerInvocationCommand().1.map { try resolver.resolve($0) }
    #expect(
      scannerCommand.contains(
        subsequence: ["-serialize-diagnostics-sarif-path", try AbsolutePath(validating: "/out/scan.sarif").pathString]))
    #expect(!scannerCommand.contains("-serialize-diagnostics-path"))
  }

  /// The interface-verification job lists each log its output file map entry
  /// names.
  @Test func verifyInterfaceJobListsEachLogFromOutputFileMap() async throws {
    try await withTemporaryDirectory { path in
      let interface = path.appending(component: "foo.swiftinterface")
      let ofmPath = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofmPath) {
        $0.send(
          """
          {
            "\(interface.nativePathString(escaped: true))": {
              "sarif-diagnostics": "/out/verify.sarif"
            }
          }
          """
        )
      }
      var driver = try TestDriver(args: [
        "swiftc", "foo.swift", "-emit-module", "-module-name", "foo",
        "-emit-module-interface-path", interface.pathString, "-verify-emitted-module-interface",
        "-enable-library-evolution", "-output-file-map", ofmPath.pathString,
      ])
      let plannedJobs = try await driver.planBuild()
      let verifyJob = try #require(plannedJobs.first { $0.kind == .verifyModuleInterface })
      #expect(
        verifyJob.outputs.first { $0.type == .sarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/verify.sarif")))
    }
  }
}
