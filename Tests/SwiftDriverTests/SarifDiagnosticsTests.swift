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

/// Creates a driver with the given arguments and plans its jobs, excluding
/// any autolink-extract jobs.
private func testPlan(_ args: [String]) async throws -> [Job] {
  var env = ProcessEnv.block
  // Prevent the driver from trying to find ratchet in the toolchain,
  // since it's not available in all toolchains yet.
  env["SWIFT_DRIVER_RATCHET_EXEC"] = "/mock/ratchet"
  var driver = try TestDriver(args: args, env: env)
  return try await driver.planBuild().removingAutolinkExtractJobs()
}

@Suite struct SarifDiagnosticsTests {
  /// The diagnostics log types a job produces, in order.
  func diagnosticsTypes(_ job: Job) -> [FileType] {
    job.outputs.map(\.type).filter {
      [.diagnostics, .sarifDiagnostics, .compileSarifDiagnostics, .emitModuleDiagnostics, .emitModuleSarifDiagnostics].contains($0)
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
    (["-serialize-diagnostics"], [.diagnostics]),
    (["-serialize-diagnostics-sarif"], [.compileSarifDiagnostics]),
    (["-serialize-diagnostics", "-serialize-diagnostics-sarif"], [.diagnostics, .compileSarifDiagnostics]),
  ]

  /// Each compile job writes a log for each requested format, passing each
  /// with its own path flag.
  @Test func compileJobsWriteEachRequestedFormat() async throws {
    for (flags, types) in Self.formatCases {
      let plannedJobs = try await testPlan(["swiftc", "-typecheck", "foo.swift", "bar.swift"] + flags)
      let compileJobs = plannedJobs.filter { $0.kind == .compile }
      #expect(compileJobs.count == 2, "\(flags)")

      for job in compileJobs {
        #expect(diagnosticsTypes(job) == types, "\(flags)")
        try expectPathFlags(job, ["-serialize-diagnostics-path": .diagnostics,
                                  "-serialize-diagnostics-sarif-path": .compileSarifDiagnostics], "\(flags)")
        // The path flags carry the format, so the on/off flags are not passed.
        #expect(!job.commandLine.contains(.flag("-serialize-diagnostics")), "\(flags)")
        #expect(!job.commandLine.contains(.flag("-serialize-diagnostics-sarif")), "\(flags)")
      }
    }
  }

  /// Each log is named after the primary output it accompanies.
  @Test func logsSitBesideObjectFile() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "foo.swift", "bar.swift", "-serialize-diagnostics", "-serialize-diagnostics-sarif",
    ])
    let compileJobs = plannedJobs.filter { $0.kind == .compile }
    #expect(compileJobs.count == 2)

    for job in compileJobs {
      let object = try #require(job.outputs.first { $0.type == .object })
      for (type, ext) in [(FileType.diagnostics, ".dia"), (.compileSarifDiagnostics, ".compile.sarif")] {
        let log = try #require(job.outputs.first { $0.type == type })
        #expect(!log.file.isTemporary)
        #expect(log.file.basename == "\(object.file.basenameWithoutExt)\(ext)")
        #expect(job.commandLine.contains(.path(log.file)))
      }
    }
  }

  /// A batch job carries one log per primary in each format, with one path
  /// flag per primary.
  @Test func batchModeJobWritesEachFormatPerPrimary() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "foo.swift", "bar.swift", "-enable-batch-mode", "-driver-batch-count", "1",
      "-serialize-diagnostics", "-serialize-diagnostics-sarif",
    ])
    let compileJobs = plannedJobs.filter { $0.kind == .compile }
    #expect(compileJobs.count == 1)

    for job in compileJobs {
      #expect(job.outputs.filter { $0.type == .diagnostics }.count == 2)
      #expect(job.outputs.filter { $0.type == .compileSarifDiagnostics }.count == 2)
      #expect(job.commandLine.filter { $0 == .flag("-serialize-diagnostics-path") }.count == 2)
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
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "foo.swift", "bar.swift", "-driver-filelist-threshold=0",
      "-serialize-diagnostics", "-serialize-diagnostics-sarif",
    ])
    let compileJobs = plannedJobs.filter { $0.kind == .compile }
    #expect(compileJobs.count == 2)

    for job in compileJobs {
      #expect(!job.commandLine.contains(.flag("-serialize-diagnostics-path")))
      #expect(!job.commandLine.contains(.flag("-serialize-diagnostics-sarif-path")))
      let primary = try #require(job.primaryInputs.first)
      let entry = try #require(try supplementaryOutputFileMap(job.commandLine).entries[primary.fileHandle])
      let dia = try #require(job.outputs.first { $0.type == .diagnostics })
      let sarif = try #require(job.outputs.first { $0.type == .compileSarifDiagnostics })
      #expect(entry[.diagnostics] == dia.fileHandle)
      #expect(entry[.compileSarifDiagnostics] == sarif.fileHandle)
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
              "compile-sarif-diagnostics": "/out/foo-from-map.sarif",
              "diagnostics": "/out/foo-from-map.dia"
            }
          }
          """
        )
      }
      let pathFor: [FileType: String] = [
        .diagnostics: "/out/foo-from-map.dia", .compileSarifDiagnostics: "/out/foo-from-map.sarif",
      ]

      for (flags, types) in Self.formatCases {
        let plannedJobs = try await testPlan(["swiftc", "-typecheck", foo.pathString, "-output-file-map", ofmPath.pathString] + flags)
        let compileJob = try #require(plannedJobs.first { $0.kind == .compile })
        #expect(diagnosticsTypes(compileJob) == types, "\(flags)")
        for type in types {
          let expected = VirtualPath.absolute(try .init(validating: pathFor[type]!))
          #expect(compileJob.outputs.first { $0.type == type }?.file == expected, "\(flags)")
          #expect(compileJob.commandLine.contains(.path(expected)), "\(flags)")
        }
      }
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
              "compile-sarif-diagnostics": "/out/module-from-map.sarif",
              "diagnostics": "/out/module-from-map.dia"
            }
          }
          """
        )
      }
      let plannedJobs = try await testPlan([
        "swiftc", "-typecheck", "-wmo", "-module-name", "Test", "foo.swift", "bar.swift",
        "-serialize-diagnostics", "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString,
      ])
      let compileJobs = plannedJobs.filter { $0.kind == .compile }
      #expect(compileJobs.count == 1)
      let compileJob = try #require(compileJobs.first)
      #expect(
        compileJob.outputs.first { $0.type == .diagnostics }?.file
          == .absolute(try .init(validating: "/out/module-from-map.dia")))
      #expect(
        compileJob.outputs.first { $0.type == .compileSarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/module-from-map.sarif")))
    }
  }

  /// In whole-module mode without an output file map, the single compile job
  /// derives a module-level path for each log.
  @Test func wholeModuleDerivesEachLog() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-typecheck", "-wmo", "-module-name", "Test", "foo.swift", "bar.swift",
      "-serialize-diagnostics", "-serialize-diagnostics-sarif",
    ])
    let compileJobs = plannedJobs.filter { $0.kind == .compile }
    #expect(compileJobs.count == 1)
    let compileJob = try #require(compileJobs.first)
    #expect(diagnosticsTypes(compileJob) == [.diagnostics, .compileSarifDiagnostics])
    for type in [FileType.diagnostics, .compileSarifDiagnostics] {
      #expect(compileJob.outputs.first { $0.type == type }?.file.basename == "Test.\(type.rawValue)")
    }
    try expectPathFlags(compileJob, ["-serialize-diagnostics-path": .diagnostics,
                                     "-serialize-diagnostics-sarif-path": .compileSarifDiagnostics], "wmo")
  }

  /// The diagnostics flags add no logs to jobs that do not produce them.
  @Test func otherJobsGetNoLogs() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-emit-library", "-emit-module", "-module-name", "Test",
      "foo.swift", "bar.swift", "-serialize-diagnostics", "-serialize-diagnostics-sarif",
    ])
    #expect(plannedJobs.contains { $0.kind == .link })

    for job in plannedJobs where job.kind != .compile && job.kind != .emitModule {
      #expect(diagnosticsTypes(job).isEmpty, "\(job.kind)")
      #expect(!job.commandLine.contains(.flag("-serialize-diagnostics-path")), "\(job.kind)")
      #expect(!job.commandLine.contains(.flag("-serialize-diagnostics-sarif-path")), "\(job.kind)")
    }
  }

  /// The emit-module job writes a log for each requested format, as the
  /// compile jobs do.
  @Test func emitModuleJobWritesEachRequestedFormat() async throws {
    for (flags, types) in Self.formatCases {
      let plannedJobs = try await testPlan(["swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift"] + flags)
      let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule }, "\(flags)")
      let expected = types.map { $0 == .diagnostics ? FileType.emitModuleDiagnostics : .emitModuleSarifDiagnostics }
      #expect(diagnosticsTypes(emitModuleJob) == expected, "\(flags)")
      for type in expected {
        let log = try #require(emitModuleJob.outputs.first { $0.type == type })
        #expect(log.file.name.hasSuffix(".\(type.rawValue)"), "\(flags)")
      }
      try expectPathFlags(emitModuleJob, ["-serialize-diagnostics-path": .emitModuleDiagnostics,
                                          "-serialize-diagnostics-sarif-path": .emitModuleSarifDiagnostics],
                          "\(flags)")
    }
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
              "emit-module-sarif-diagnostics": "/out/module-from-map.emit-module.sarif",
              "emit-module-diagnostics": "/out/module-from-map.emit-module.dia"
            }
          }
          """
        )
      }
      let plannedJobs = try await testPlan([
        "swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
        "-serialize-diagnostics", "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString,
      ])
      let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
      #expect(
        emitModuleJob.outputs.first { $0.type == .emitModuleDiagnostics }?.file
          == .absolute(try .init(validating: "/out/module-from-map.emit-module.dia")))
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
              "emit-module-sarif-diagnostics": "/out/module-from-map.emit-module.sarif",
              "emit-module-diagnostics": "/out/module-from-map.emit-module.dia"
            }
          }
          """
        )
      }
      let plannedJobs = try await testPlan([
        "swiftc", "-c", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
        "-serialize-diagnostics", "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString,
      ])
      #expect(plannedJobs.contains { $0.kind == .compile })
      let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
      #expect(
        emitModuleJob.outputs.first { $0.type == .emitModuleDiagnostics }?.file
          == .absolute(try .init(validating: "/out/module-from-map.emit-module.dia")))
      #expect(
        emitModuleJob.outputs.first { $0.type == .emitModuleSarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/module-from-map.emit-module.sarif")))
    }
  }

  /// Each explicit emit-module path names the log of its own format.
  @Test func emitModuleExplicitPathsNameEachLog() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-serialize-diagnostics", "-serialize-diagnostics-sarif",
      "-emit-module-serialize-diagnostics-path", "/out/explicit.dia",
      "-emit-module-serialize-diagnostics-sarif-path", "/out/explicit.sarif",
    ])
    let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
    let dia = VirtualPath.absolute(try .init(validating: "/out/explicit.dia"))
    let sarif = VirtualPath.absolute(try .init(validating: "/out/explicit.sarif"))
    #expect(emitModuleJob.outputs.first { $0.type == .emitModuleDiagnostics }?.file == dia)
    #expect(emitModuleJob.outputs.first { $0.type == .emitModuleSarifDiagnostics }?.file == sarif)
    #expect(emitModuleJob.commandLine.contains(subsequence: [.flag("-serialize-diagnostics-path"), .path(dia)]))
    #expect(emitModuleJob.commandLine.contains(subsequence: [.flag("-serialize-diagnostics-sarif-path"), .path(sarif)]))
  }

  /// An explicit emit-module SARIF path requests that log by itself, as the
  /// binary path does.
  @Test func emitModuleExplicitSarifPathAloneWritesSarif() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-emit-module-serialize-diagnostics-sarif-path", "/out/explicit.sarif",
    ])
    let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
    #expect(diagnosticsTypes(emitModuleJob) == [.emitModuleSarifDiagnostics])
    #expect(
      emitModuleJob.outputs.first { $0.type == .emitModuleSarifDiagnostics }?.file
        == .absolute(try .init(validating: "/out/explicit.sarif")))
  }

  /// An explicit emit-module binary path requests only that log.
  @Test func emitModuleExplicitBinaryPathAloneWritesNoSarif() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-emit-module-serialize-diagnostics-path", "/out/explicit.dia",
    ])
    let emitModuleJob = try #require(plannedJobs.first { $0.kind == .emitModule })
    #expect(diagnosticsTypes(emitModuleJob) == [.emitModuleDiagnostics])
    #expect(!emitModuleJob.commandLine.contains(.flag("-serialize-diagnostics-sarif-path")))
  }

  /// A PCH job writes a log for each requested format.
  @Test func pchWritesEachRequestedFormat() async throws {
    for (flags, types) in Self.formatCases {
      let plannedJobs = try await testPlan([
        "swiftc", "-typecheck", "foo.swift",
        "-import-objc-header", "header.h", "-pch-output-dir", "/tmp/pch",
        "-emit-module-path", "/tmp/main.swiftmodule",
      ] + flags)
      let pchJob = try #require(plannedJobs.first { $0.kind == .generatePCH }, "\(flags)")
      #expect(diagnosticsTypes(pchJob) == types, "\(flags)")
      for type in types {
        let log = try #require(pchJob.outputs.first { $0.type == type })
        #expect(log.file.parentDirectory == .absolute(try .init(validating: "/tmp/pch")), "\(flags)")
        #expect(log.file.basename.hasPrefix("header-"), "\(flags)")
        #expect(log.file.basename.hasSuffix(".\(type.rawValue)"), "\(flags)")
      }
      try expectPathFlags(pchJob, ["-serialize-diagnostics-path": .diagnostics,
                                   "-serialize-diagnostics-sarif-path": .compileSarifDiagnostics], "\(flags)")
    }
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
              "compile-sarif-diagnostics": "/out/header-from-map.sarif",
              "diagnostics": "/out/header-from-map.dia"
            }
          }
          """
        )
      }
      let plannedJobs = try await testPlan([
        "swiftc", "-typecheck", "foo.swift",
        "-import-objc-header", header.pathString, "-pch-output-dir", "/tmp/pch",
        "-output-file-map", ofmPath.pathString,
        "-serialize-diagnostics", "-serialize-diagnostics-sarif",
      ])
      let pchJob = try #require(plannedJobs.first { $0.kind == .generatePCH })
      #expect(
        pchJob.outputs.first { $0.type == .diagnostics }?.file
          == .absolute(try .init(validating: "/out/header-from-map.dia")))
      #expect(
        pchJob.outputs.first { $0.type == .compileSarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/header-from-map.sarif")))
    }
  }

  /// Without a module path to derive a name from, a persistent PCH's logs are
  /// temporary files.
  @Test func pchWithoutModulePathUsesTemporaryFiles() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-typecheck", "foo.swift",
      "-import-objc-header", "header.h", "-pch-output-dir", "/tmp/pch",
      "-serialize-diagnostics", "-serialize-diagnostics-sarif",
    ])
    let pchJob = try #require(plannedJobs.first { $0.kind == .generatePCH })
    for type in [FileType.diagnostics, .compileSarifDiagnostics] {
      let log = try #require(pchJob.outputs.first { $0.type == type })
      #expect(log.file.isTemporary)
      // For SARIF, the "extension" is ".compile.sarif", but the temporary file
      // machinery inserts its unique ID before the last ".". So, we strip off
      // the unique ID ("-1") before comparing with the type's extension.
      #expect(log.file.basename.replacingOccurrences(of: "-1", with: "").hasSuffix(".\(type.rawValue)"))
    }
  }

  /// The dependency scan writes a log for each requested format.
  @Test func dependencyScanWritesEachRequestedFormat() throws {
    let flagFor: [FileType: (flag: String, type: FileType)] = [
      .diagnostics: ("-serialize-diagnostics-path", .dependencyScanDiagnostics),
      .compileSarifDiagnostics: ("-serialize-diagnostics-sarif-path", .dependencyScanSarifDiagnostics),
    ]
    for (flags, types) in Self.formatCases {
      var driver = try TestDriver(
        args: ["swiftc", "-explicit-module-build", "-module-name", "Test", "foo.swift"] + flags)
      let resolver = try ArgsResolver(fileSystem: localFileSystem)
      let scannerCommand = try driver.dependencyScannerInvocationCommand().1.map { try resolver.resolve($0) }
      for (format, expected) in flagFor {
        let index = scannerCommand.firstIndex(of: expected.flag)
        #expect((index != nil) == types.contains(format), "\(flags) \(expected.flag)")
        if let index {
          #expect(scannerCommand[index + 1].hasSuffix("Test.\(expected.type.rawValue)"), "\(flags)")
        }
      }
    }
  }

  /// Each explicit dependency-scan path names the log of its own format.
  @Test func dependencyScanExplicitPathsNameEachLog() throws {
    var driver = try TestDriver(args: [
      "swiftc", "-explicit-module-build", "-module-name", "Test", "foo.swift",
      "-serialize-diagnostics", "-serialize-diagnostics-sarif",
      "-dependency-scan-serialize-diagnostics-path", "/out/scan.dia",
      "-dependency-scan-serialize-diagnostics-sarif-path", "/out/scan.sarif",
    ])
    let resolver = try ArgsResolver(fileSystem: localFileSystem)
    let scannerCommand = try driver.dependencyScannerInvocationCommand().1.map { try resolver.resolve($0) }
    #expect(
      scannerCommand.contains(
        subsequence: ["-serialize-diagnostics-path", try AbsolutePath(validating: "/out/scan.dia").pathString]))
    #expect(
      scannerCommand.contains(
        subsequence: ["-serialize-diagnostics-sarif-path", try AbsolutePath(validating: "/out/scan.sarif").pathString]))
  }

  /// An explicit dependency-scan binary path requests only that log.
  @Test func dependencyScanExplicitBinaryPathAloneWritesNoSarif() throws {
    var driver = try TestDriver(args: [
      "swiftc", "-explicit-module-build", "-module-name", "Test", "foo.swift",
      "-dependency-scan-serialize-diagnostics-path", "/out/scan.dia",
    ])
    let resolver = try ArgsResolver(fileSystem: localFileSystem)
    let scannerCommand = try driver.dependencyScannerInvocationCommand().1.map { try resolver.resolve($0) }
    #expect(
      scannerCommand.contains(
        subsequence: ["-serialize-diagnostics-path", try AbsolutePath(validating: "/out/scan.dia").pathString]))
    #expect(!scannerCommand.contains("-serialize-diagnostics-sarif-path"))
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
              "dependency-scan-sarif-diagnostics": "/out/scan-from-map.sarif",
              "dependency-scan-diagnostics": "/out/scan-from-map.dia"
            }
          }
          """
        )
      }
      var driver = try TestDriver(args: [
        "swiftc", "-explicit-module-build", "-wmo", "-module-name", "Test", "foo.swift",
        "-serialize-diagnostics", "-serialize-diagnostics-sarif", "-output-file-map", ofmPath.pathString,
      ])
      let resolver = try ArgsResolver(fileSystem: localFileSystem)
      let scannerCommand = try driver.dependencyScannerInvocationCommand().1.map { try resolver.resolve($0) }
      #expect(
        scannerCommand.contains(
          subsequence: ["-serialize-diagnostics-path", try AbsolutePath(validating: "/out/scan-from-map.dia").pathString]))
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

  /// The interactive driver passes each explicit path through to the frontend
  /// rather than to the script.
  @Test func interpretJobPassesExplicitPaths() async throws {
    let plannedJobs = try await testPlan([
      "swift",
      "-serialize-diagnostics-path", "/out/interpret.dia",
      "-serialize-diagnostics-sarif-path", "/out/interpret.sarif",
      "foo.swift", "script-arg",
    ])
    let interpretJob = try #require(plannedJobs.first { $0.kind == .interpret })
    let resolver = try ArgsResolver(fileSystem: localFileSystem)
    let commandLine = try interpretJob.commandLine.map { try resolver.resolve($0) }
    let scriptArgs = try #require(commandLine.firstIndex(of: "--"))
    #expect(commandLine[scriptArgs...].contains("script-arg"))
    for (flag, path) in [("-serialize-diagnostics-path", "/out/interpret.dia"),
                         ("-serialize-diagnostics-sarif-path", "/out/interpret.sarif")] {
      let index = try #require(commandLine.firstIndex(of: flag), "\(flag)")
      #expect(index < scriptArgs, "\(flag)")
      #expect(commandLine[index + 1] == (try AbsolutePath(validating: path).pathString), "\(flag)")
      #expect(commandLine.filter { $0 == flag }.count == 1, "\(flag)")
    }
  }

  /// The REPL passes an explicit SARIF path through to the frontend.
  @Test func replJobPassesExplicitSarifPath() async throws {
    var driver = try TestDriver(args: ["swift", "-repl", "-serialize-diagnostics-sarif-path", "/out/repl.sarif"])
    let plannedJobs = try await driver.planBuild()
    let replJob = try #require(plannedJobs.first { $0.kind == .repl })
    let frontendArgs = replJob.commandLine.compactMap { arg -> [Job.ArgTemplate]? in
      guard case let .squashedArgumentList(option: "--repl=", args: args) = arg else { return nil }
      return args
    }.first
    let args = try #require(frontendArgs)
    #expect(
      args.contains(
        subsequence: [
          .flag("-serialize-diagnostics-sarif-path"), .path(.absolute(try .init(validating: "/out/repl.sarif"))),
        ]))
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
              "sarif-diagnostics": "/out/verify.sarif",
              "diagnostics": "/out/verify.dia"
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
        verifyJob.outputs.first { $0.type == .diagnostics }?.file
          == .absolute(try .init(validating: "/out/verify.dia")))
      #expect(
        verifyJob.outputs.first { $0.type == .sarifDiagnostics }?.file
          == .absolute(try .init(validating: "/out/verify.sarif")))
    }
  }

  /// swiftc chooses log paths itself, so it rejects the frontend's explicit
  /// path options.
  @Test func frontendPathOptionsAreRejected() throws {
    for option in [
      "-serialize-diagnostics-path", "-serialize-diagnostics-sarif-path",
    ] {
      #expect(throws: OptionParseError.self, "\(option)") {
        _ = try TestDriver(args: ["swiftc", "-typecheck", "foo.swift", option, "/tmp/explicit.out"])
      }
    }
    #expect(throws: OptionParseError.self) {
      _ = try TestDriver(args: ["swiftc", "-typecheck", "foo.swift", "-serialize-diagnostics-sarif-path=/tmp/x"])
    }
  }

  // MARK: SARIF merge job inputs

  /// The merge job's inputs, as the paths on its command line after the
  /// output path.
  func mergeInputPaths(_ job: Job) throws -> [VirtualPath] {
    let index = try #require(job.commandLine.firstIndex(of: .flag("--output")))
    return job.commandLine[(index + 2)...].compactMap { arg -> VirtualPath? in
      guard case let .path(path) = arg else { return nil }
      return path
    }
  }

  /// The SARIF logs of the given type that jobs of the given kinds produce.
  func sarifOutputs(_ jobs: [Job], kinds: Set<Job.Kind>, types: Set<FileType>) -> [TypedVirtualPath] {
    jobs.filter { kinds.contains($0.kind) }.flatMap { $0.outputs.filter { types.contains($0.type) } }
  }

  /// Without a merged-output request, no merge job is planned, even though
  /// per-job SARIF logs are written.
  @Test func noMergeJobWithoutMergedOutputRequest() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-serialize-diagnostics-sarif",
    ])
    #expect(!plannedJobs.contains { $0.kind == .sarifMerge })
  }

  /// The merge job takes the SARIF log of every compile job and of the
  /// emit-module job, and nothing else.
  @Test func mergeJobTakesCompileAndEmitModuleLogs() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-emit-sarif-diagnostics-path", "/out/merged.sarif",
    ])
    let mergeJobs = plannedJobs.filter { $0.kind == .sarifMerge }
    #expect(mergeJobs.count == 1)
    let mergeJob = try #require(mergeJobs.first)

    let compileLogs = sarifOutputs(plannedJobs, kinds: [.compile], types: [.compileSarifDiagnostics])
    let emitModuleLogs = sarifOutputs(plannedJobs, kinds: [.emitModule], types: [.emitModuleSarifDiagnostics])
    #expect(compileLogs.count == 2)
    #expect(emitModuleLogs.count == 1)

    // The emit-module job is planned before the compile jobs.
    let expected = (emitModuleLogs + compileLogs).map(\.file)
    #expect(mergeJob.inputs.map(\.file) == expected)
    #expect(mergeJob.inputs.allSatisfy { $0.type == .compileSarifDiagnostics || $0.type == .emitModuleSarifDiagnostics })
    #expect(try mergeInputPaths(mergeJob) == expected)

    let output = VirtualPath.absolute(try .init(validating: "/out/merged.sarif"))
    #expect(mergeJob.outputs.map(\.file) == [output])
    #expect(mergeJob.commandLine.contains(subsequence: [.flag("--output"), .path(output)]))
  }

  /// Without an emit-module job, only the compile logs are merged.
  @Test func mergeJobTakesOnlyCompileLogsWithoutEmitModule() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "-module-name", "Test", "foo.swift", "bar.swift",
      "-emit-sarif-diagnostics-path", "/out/merged.sarif",
    ])
    let mergeJob = try #require(plannedJobs.first { $0.kind == .sarifMerge })
    let compileLogs = sarifOutputs(plannedJobs, kinds: [.compile], types: [.compileSarifDiagnostics])
    #expect(compileLogs.count == 2)
    #expect(mergeJob.inputs.map(\.file) == compileLogs.map(\.file))
  }

  /// In whole-module mode the single compile job's log is merged.
  @Test func mergeJobTakesWholeModuleLogs() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "-wmo", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-emit-sarif-diagnostics-path", "/out/merged.sarif",
    ])
    let mergeJob = try #require(plannedJobs.first { $0.kind == .sarifMerge })
    let compileLogs = sarifOutputs(plannedJobs, kinds: [.compile], types: [.compileSarifDiagnostics])
    let emitModuleLogs = sarifOutputs(plannedJobs, kinds: [.emitModule], types: [.emitModuleSarifDiagnostics])
    #expect(compileLogs.count == 1)
    #expect(emitModuleLogs.count == 1)
    #expect(mergeJob.inputs.map(\.file) == (compileLogs + emitModuleLogs).map(\.file))
  }

  /// A batch job contributes one log per primary input.
  @Test func mergeJobTakesEachBatchPrimaryLog() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "foo.swift", "bar.swift", "-enable-batch-mode", "-driver-batch-count", "1",
      "-emit-sarif-diagnostics-path", "/out/merged.sarif",
    ])
    let mergeJob = try #require(plannedJobs.first { $0.kind == .sarifMerge })
    let compileLogs = sarifOutputs(plannedJobs, kinds: [.compile], types: [.compileSarifDiagnostics])
    #expect(plannedJobs.filter { $0.kind == .compile }.count == 1)
    #expect(compileLogs.count == 2)
    #expect(mergeJob.inputs.map(\.file) == compileLogs.map(\.file))
  }

  /// Binary diagnostics, and logs from jobs other than compile and
  /// emit-module (such as the PCH job), are not merge inputs.
  @Test func mergeJobExcludesOtherLogs() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "-emit-module", "-module-name", "Test", "foo.swift",
      "-import-objc-header", "header.h", "-pch-output-dir", "/tmp/pch",
      "-emit-module-path", "/tmp/main.swiftmodule",
      "-serialize-diagnostics", "-serialize-diagnostics-sarif", "-emit-sarif-diagnostics-path", "/out/merged.sarif",
    ])
    let mergeJob = try #require(plannedJobs.first { $0.kind == .sarifMerge })
    let pchJob = try #require(plannedJobs.first { $0.kind == .generatePCH })
    let pchLogs = pchJob.outputs.filter { $0.type == .compileSarifDiagnostics }.map(\.file)
    #expect(!pchLogs.isEmpty)
    for input in mergeJob.inputs {
      #expect(input.type != .diagnostics)
      #expect(input.type != .sarifDiagnostics)
    }
    let expected = sarifOutputs(
      plannedJobs, kinds: [.compile, .emitModule, .generatePCH], types: [.compileSarifDiagnostics, .emitModuleSarifDiagnostics]
    ).map(\.file)
    #expect(Set(mergeJob.inputs.map(\.file)) == Set(expected))
    #expect(mergeJob.inputs.count == expected.count)
  }

  /// The merge job runs after every job that produces one of its inputs.
  @Test func mergeJobRunsAfterItsInputProducers() async throws {
    let plannedJobs = try await testPlan([
      "swiftc", "-c", "-emit-module", "-module-name", "Test", "foo.swift", "bar.swift",
      "-emit-sarif-diagnostics-path", "/out/merged.sarif",
    ])
    let mergeIndex = try #require(plannedJobs.firstIndex { $0.kind == .sarifMerge })
    for (index, job) in plannedJobs.enumerated() where job.kind == .compile || job.kind == .emitModule {
      #expect(index < mergeIndex, "\(job.kind)")
    }
  }
}
