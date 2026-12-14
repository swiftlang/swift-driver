//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2014 - 2019 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

@_spi(Testing) import SwiftDriver
import Foundation
import SwiftOptions
import TSCBasic
import TestUtilities
import Testing

@Suite(.enabled(if: sdkArgumentsAvailable)) struct CrossModuleIncrementalBuildTests {
  func makeOutputFileMap(
    in workingDirectory: AbsolutePath,
    module: String,
    for files: [AbsolutePath],
    outputTransform transform: (String) -> String = { $0 }
  ) -> String {
    """
    {
      "": {
        "swift-dependencies": "\(workingDirectory.appending(component: "\(module).swiftdeps").nativePathString(escaped: true))"
      }
    """.appending(
      files.map { file in
        """
        ,
        "\(file.nativePathString(escaped: true))": {
          "dependencies": "\(transform(file.basenameWithoutExt) + ".d")",
          "object": "\(transform(file.nativePathString(escaped: true)) + ".o")",
          "swiftmodule": "\(transform(file.basenameWithoutExt) + "~partial.swiftmodule")",
          "swift-dependencies": "\(transform(file.basenameWithoutExt) + ".swiftdeps")"
          }
        """
      }.joined(separator: "\n").appending("\n}")
    )
  }

  @Test func changingOutputFileMap() async throws {
    let sdkArguments = try #require(try Driver.sdkArgumentsForTesting())
    try await withTemporaryDirectory { path in
      let magic = path.appending(component: "magic.swift")
      try localFileSystem.writeFileContents(magic) {
        $0.send("public func castASpell() {}")
      }

      let ofm = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofm) {
        $0.send(
          self.makeOutputFileMap(in: path, module: "MagicKit", for: [magic]) {
            $0 + "-some_suffix"
          }
        )
      }

      let driverArgs =
        [
          "swiftc",
          "-incremental",
          "-emit-module",
          "-output-file-map", ofm.pathString,
          "-module-name", "MagicKit",
          "-working-directory", path.pathString,
          "-c",
          magic.pathString,
        ] + sdkArguments
      do {
        var driver = try TestDriver(args: driverArgs)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      try localFileSystem.writeFileContents(ofm) {
        $0.send(
          self.makeOutputFileMap(in: path, module: "MagicKit", for: [magic]) {
            $0 + "-some_other_suffix"
          }
        )
      }

      do {
        var driver = try TestDriver(args: driverArgs)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }
    }
  }

  @Test func embeddedModuleDependencies() async throws {
    let sdkArguments = try #require(try Driver.sdkArgumentsForTesting())
    try await withTemporaryDirectory { path in
      do {
        let magic = path.appending(component: "magic.swift")
        try localFileSystem.writeFileContents(magic) {
          $0.send("public func castASpell() {}")
        }

        let ofm = path.appending(component: "ofm.json")
        try localFileSystem.writeFileContents(ofm) {
          $0.send(self.makeOutputFileMap(in: path, module: "MagicKit", for: [magic]))
        }

        var driver = try TestDriver(
          args: [
            "swiftc",
            "-incremental",
            "-emit-module",
            "-output-file-map", ofm.pathString,
            "-module-name", "MagicKit",
            "-working-directory", path.pathString,
            "-c",
            magic.pathString,
          ] + sdkArguments
        )
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      let main = path.appending(component: "main.swift")
      try localFileSystem.writeFileContents(main) {
        $0.send("import MagicKit\n")
        $0.send("castASpell()")
      }

      let ofm = path.appending(component: "ofm2.json")
      try localFileSystem.writeFileContents(ofm) {
        $0.send(self.makeOutputFileMap(in: path, module: "theModule", for: [main]))
      }

      var driver = try TestDriver(
        args: [
          "swiftc",
          "-incremental",
          "-emit-module",
          "-output-file-map", ofm.pathString,
          "-module-name", "theModule",
          "-I", path.pathString,
          "-working-directory", path.pathString,
          "-c",
          main.pathString,
        ] + sdkArguments
      )

      let jobs = try await driver.planBuild()
      try await driver.run(jobs: jobs)

      let sourcePath = path.appending(component: "main.swiftdeps")
      let data = try localFileSystem.readFileContents(sourcePath)
      try driver.withModuleDependencyGraph { host in
        let testGraph = try #require(
          try SourceFileDependencyGraph(
            internedStringTable: host.internedStringTable,
            data: data,
            fromSwiftModule: false
          )
        )
        #expect(testGraph.majorVersion == 1)
        #expect(testGraph.minorVersion == 0)
        testGraph.verify()

        var foundNode = false
        let swiftmodulePath = ExternalDependency(
          fileName: path.appending(component: "MagicKit.swiftmodule")
            .pathString.intern(in: host),
          host.internedStringTable
        )
        testGraph.forEachNode { node in
          if case .externalDepend(swiftmodulePath) = node.key.designator {
            #expect(!foundNode)
            foundNode = true
            #expect(node.key.aspect == .interface)
            #expect(node.defsIDependUpon.isEmpty)
            #expect(node.definitionVsUse == .use)
          }
        }
        #expect(foundNode)
      }
    }
  }

  /// A breaking change to an
  /// imported module's interface must still be detected even when the rebuilt
  /// `.swiftmodule`'s modification time, once truncated to whole-second
  /// granularity, no longer looks newer than the importing module's own
  /// recorded build-start time.
  @Test func interfaceChangeSurvivesTimestampTruncation() async throws {
    let sdkArguments = try #require(try Driver.sdkArgumentsForTesting())
    try await withTemporaryDirectory { path in
      let a = path.appending(component: "a.swift")
      try localFileSystem.writeFileContents(a) {
        $0.send("public func callA() -> Int { 32 }")
      }
      let ofmA = path.appending(component: "ofmA.json")
      try localFileSystem.writeFileContents(ofmA) {
        $0.send(self.makeOutputFileMap(in: path, module: "A", for: [a]))
      }
      let aArgs = [
        "swiftc",
        "-incremental",
        "-emit-module",
        "-output-file-map", ofmA.pathString,
        "-module-name", "A",
        "-working-directory", path.pathString,
        "-c",
        a.pathString,
      ] + sdkArguments

      do {
        var driver = try TestDriver(args: aArgs)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      let b = path.appending(component: "b.swift")
      try localFileSystem.writeFileContents(b) {
        $0.send("import A\n")
        $0.send("public func callB() -> Int { callA() + 1 }")
      }
      let ofmB = path.appending(component: "ofmB.json")
      try localFileSystem.writeFileContents(ofmB) {
        $0.send(self.makeOutputFileMap(in: path, module: "B", for: [b]))
      }
      let bArgs = [
        "swiftc",
        "-incremental",
        "-emit-module",
        "-output-file-map", ofmB.pathString,
        "-module-name", "B",
        "-I", path.pathString,
        "-working-directory", path.pathString,
        "-c",
        b.pathString,
      ] + sdkArguments

      // B's build-start time is captured while its driver is created.
      let bDriverCreationTime: TimePoint
      do {
        var driver = try TestDriver(args: bArgs)
        bDriverCreationTime = .now()
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      // Peek at the build-start time B just persisted, without re-running its
      // jobs (which would rewrite it). `planBuild()` alone only reads priors.
      var buildStartTime: TimePoint!
      do {
        var driver = try TestDriver(args: bArgs)
        _ = try await driver.planBuild()
        try driver.withModuleDependencyGraph { graph in
          buildStartTime = graph.buildRecord.buildStartTime
        }
      }
      // A recorded start time later than the actual start would let a
      // dependency rewritten in between look older than B's build.
      #expect(buildStartTime <= bDriverCreationTime)

      // Break A's interface: `callA` no longer returns a value.
      try localFileSystem.writeFileContents(a) {
        $0.send("public func callA() {}")
      }
      do {
        var driver = try TestDriver(args: aArgs)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      // Simulate a coarse, whole-second-granularity filesystem: give A's
      // freshly rewritten swiftmodule the truncated mod time it would report
      // had it been written in the same second that B's build started.
      let aModule = path.appending(component: "A.swiftmodule")
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: TimeInterval(buildStartTime.seconds))],
        ofItemAtPath: aModule.pathString)

      // Rebuilding B must detect the now-mismatched signature and fail, not
      // silently skip recompilation because the dependency's mod time looked
      // stale.
      var driver = try TestDriver(args: bArgs)
      let jobs = try await driver.planBuild()
      await #expect(throws: (any Error).self) {
        try await driver.run(jobs: jobs)
      }
    }
  }

  /// Adding an unrelated `private` function in module `A` must not cascade
  /// into recompiling downstream files in module `B`.
  /// rdar://188355949.
  @Test func addingPrivateFuncDoesNotCascadeCrossModule() async throws {
    let sdkArguments = try #require(try Driver.sdkArgumentsForTesting())
    try await withTemporaryDirectory { path in
      let dirA = path.appending(component: "A")
      let dirB = path.appending(component: "B")
      try makeDirectories(dirA)
      try makeDirectories(dirB)

      let aFile = dirA.appending(component: "Lib.swift")
      try localFileSystem.writeFileContents(aFile) {
        $0.send("public struct S { public init() {} }\n")
      }
      let ofmA = dirA.appending(component: "ofmA.json")
      try localFileSystem.writeFileContents(ofmA) {
        $0.send(self.makeOutputFileMap(in: dirA, module: "A", for: [aFile]))
      }
      let aArgs = [
        "swiftc", "-incremental", "-emit-module",
        "-output-file-map", ofmA.pathString,
        "-module-name", "A", "-working-directory", dirA.pathString,
        "-c", aFile.pathString,
      ] + sdkArguments

      let bFile = dirB.appending(component: "Use.swift")
      try localFileSystem.writeFileContents(bFile) {
        $0.send("import A\npublic func use(_ s: S) -> S { s }\n")
      }
      let ofmB = dirB.appending(component: "ofmB.json")
      try localFileSystem.writeFileContents(ofmB) {
        $0.send(self.makeOutputFileMap(in: dirB, module: "B", for: [bFile]))
      }
      let bArgs = [
        "swiftc", "-incremental", "-emit-module",
        "-output-file-map", ofmB.pathString,
        "-module-name", "B", "-I", dirA.pathString,
        "-working-directory", dirB.pathString,
        "-c", bFile.pathString,
      ] + sdkArguments

      for args in [aArgs, bArgs] {
        var driver = try TestDriver(args: args)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      try await Task.sleep(nanoseconds: 1_100_000_000)
      try localFileSystem.writeFileContents(aFile) {
        $0.send("public struct S { public init() {} }\nprivate func helper() -> Int { 1 }\n")
      }
      do {
        var driver = try TestDriver(args: aArgs)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      var driverB = try TestDriver(args: bArgs)
      let jobsB = try await driverB.planBuild()
      let compileJobs = jobsB.filter { $0.kind == .compile }
      withKnownIssue(
        "rdar://188355949: adding a private func in module A currently cascades into unrelated module B files via Node 0"
      ) {
        #expect(compileJobs.isEmpty)
      }
    }
  }

  /// Editing the initializer closure of an explicitly typed top-level `private`
  /// global in module `A` must not cascade into module `B`.
  /// rdar://183343273.
  @Test func privateClosureInitializerDoesNotCascadeCrossModule() async throws {
    let sdkArguments = try #require(try Driver.sdkArgumentsForTesting())
    try await withTemporaryDirectory { path in
      let dirA = path.appending(component: "A")
      let dirB = path.appending(component: "B")
      try makeDirectories(dirA)
      try makeDirectories(dirB)

      let aFile = dirA.appending(component: "Flags.swift")
      try localFileSystem.writeFileContents(aFile) {
        $0.send("private let flag: Bool = { true }()\npublic func useFlag() -> Bool { flag }\n")
      }
      let ofmA = dirA.appending(component: "ofmA.json")
      try localFileSystem.writeFileContents(ofmA) {
        $0.send(self.makeOutputFileMap(in: dirA, module: "A", for: [aFile]))
      }
      let aArgs = [
        "swiftc", "-incremental", "-emit-module",
        "-output-file-map", ofmA.pathString,
        "-module-name", "A", "-working-directory", dirA.pathString,
        "-c", aFile.pathString,
      ] + sdkArguments

      let bFile = dirB.appending(component: "Use.swift")
      try localFileSystem.writeFileContents(bFile) {
        $0.send("import A\npublic func check() -> Bool { useFlag() }\n")
      }
      let ofmB = dirB.appending(component: "ofmB.json")
      try localFileSystem.writeFileContents(ofmB) {
        $0.send(self.makeOutputFileMap(in: dirB, module: "B", for: [bFile]))
      }
      let bArgs = [
        "swiftc", "-incremental", "-emit-module",
        "-output-file-map", ofmB.pathString,
        "-module-name", "B", "-I", dirA.pathString,
        "-working-directory", dirB.pathString,
        "-c", bFile.pathString,
      ] + sdkArguments

      for args in [aArgs, bArgs] {
        var driver = try TestDriver(args: args)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      try await Task.sleep(nanoseconds: 1_100_000_000)
      try localFileSystem.writeFileContents(aFile) {
        $0.send("private let flag: Bool = { false }()\npublic func useFlag() -> Bool { flag }\n")
      }
      do {
        var driver = try TestDriver(args: aArgs)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      var driverB = try TestDriver(args: bArgs)
      let jobsB = try await driverB.planBuild()
      let compileJobs = jobsB.filter { $0.kind == .compile }
      withKnownIssue(
        "rdar://183343273: editing a private global initializer closure currently changes Node 0 and recompiles module B"
      ) {
        #expect(compileJobs.isEmpty)
      }
    }
  }

  /// Changing a protocol-extension `makeIterator()` method in module `A` to
  /// `consuming` must recompile a downstream caller in module `B` using a
  /// `for-in` loop, or the stale caller links with an ABI mismatch.
  /// rdar://190894514.
  @Test func consumingMakeIteratorRecompilesCrossModuleCaller() async throws {
    let sdkArguments = try #require(try Driver.sdkArgumentsForTesting())
    try await withTemporaryDirectory { path in
      let dirA = path.appending(component: "A")
      let dirB = path.appending(component: "B")
      try makeDirectories(dirA)
      try makeDirectories(dirB)

      let seqFile = dirA.appending(component: "Seq.swift")
      let extFile = dirA.appending(component: "Ext.swift")
      try localFileSystem.writeFileContents(seqFile) {
        $0.send("""
        public struct MyIter: IteratorProtocol {
          var n = 0
          public mutating func next() -> Int? { n < 2 ? { n += 1; return n }() : nil }
        }
        public protocol MySeq: Sequence where Iterator == MyIter {}
        public final class BoxSeq: MySeq { public init() {} }
        """)
      }
      try localFileSystem.writeFileContents(extFile) {
        $0.send("extension MySeq { public func makeIterator() -> MyIter { MyIter() } }\n")
      }
      let ofmA = dirA.appending(component: "ofmA.json")
      try localFileSystem.writeFileContents(ofmA) {
        $0.send(self.makeOutputFileMap(in: dirA, module: "A", for: [seqFile, extFile]))
      }
      let aArgs = [
        "swiftc", "-incremental", "-emit-module",
        "-output-file-map", ofmA.pathString,
        "-module-name", "A", "-working-directory", dirA.pathString,
        "-c", seqFile.pathString, extFile.pathString,
      ] + sdkArguments

      let bFile = dirB.appending(component: "main.swift")
      try localFileSystem.writeFileContents(bFile) {
        $0.send("import A\nvar total = 0\nfor x in BoxSeq() { total += x }\nprint(total)\n")
      }
      let ofmB = dirB.appending(component: "ofmB.json")
      try localFileSystem.writeFileContents(ofmB) {
        $0.send(self.makeOutputFileMap(in: dirB, module: "B", for: [bFile]))
      }
      let bArgs = [
        "swiftc", "-incremental",
        "-output-file-map", ofmB.pathString,
        "-module-name", "B", "-I", dirA.pathString,
        "-working-directory", dirB.pathString,
        "-c", bFile.pathString,
      ] + sdkArguments

      for args in [aArgs, bArgs] {
        var driver = try TestDriver(args: args)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      let mainObj = dirB.appending(component: "main.swift.o")
      let mainMtimeBefore = try #require(
        try FileManager.default.attributesOfItem(atPath: mainObj.pathString)[.modificationDate] as? Date
      )

      try await Task.sleep(nanoseconds: 1_100_000_000)
      try localFileSystem.writeFileContents(extFile) {
        $0.send("extension MySeq { public consuming func makeIterator() -> MyIter { MyIter() } }\n")
      }
      do {
        var driver = try TestDriver(args: aArgs)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }
      do {
        var driver = try TestDriver(args: bArgs)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }

      let mainMtimeAfter = try #require(
        try FileManager.default.attributesOfItem(atPath: mainObj.pathString)[.modificationDate] as? Date
      )
      withKnownIssue(
        "rdar://190894514: protocol-extension makeIterator becoming consuming skips cross-module for-in caller"
      ) {
        #expect(mainMtimeAfter > mainMtimeBefore)
      }
    }
  }

  /// Changing the concrete underlying type returned by a cross-file `some P`
  /// extension property must recompile a forwarding `some P` caller so the
  /// rebuilt executable observes the new layout rather than stale metadata.
  /// rdar://193673603.
  @Test func opaqueReturnTypeForwardingRecompilesAndRuns() async throws {
    let sdkArguments = try #require(try Driver.sdkArgumentsForTesting())
    try await withTemporaryDirectory { path in
      let decls = path.appending(component: "Decls.swift")
      let rendered = path.appending(component: "Rendered.swift")
      let mainFile = path.appending(component: "main.swift")

      try localFileSystem.writeFileContents(decls) {
        $0.send("""
        public protocol P { var tag: Int { get } }
        public struct Impl1: P { public var tag: Int { 1 } }
        public struct Impl2: P { public var a = 1; public var b = 2; public var tag: Int { 2 } }
        public struct Outer {
          public init() {}
          public var body: some P { rendered }
        }
        """)
      }
      try localFileSystem.writeFileContents(rendered) {
        $0.send("extension Outer { public var rendered: some P { Impl1() } }\n")
      }
      try localFileSystem.writeFileContents(mainFile) {
        $0.send("func sizeOf<T>(_ x: T) -> Int { MemoryLayout<T>.size }\nprint(sizeOf(Outer().body))\n")
      }
      let ofm = path.appending(component: "ofm.json")
      try localFileSystem.writeFileContents(ofm) {
        $0.send(self.makeOutputFileMap(in: path, module: "App", for: [decls, rendered, mainFile]))
      }
      let exe = path.appending(component: "App")
      let args = [
        "swiftc", "-incremental",
        "-output-file-map", ofm.pathString,
        "-module-name", "App", "-working-directory", path.pathString,
        "-o", exe.pathString,
        decls.pathString, rendered.pathString, mainFile.pathString,
      ] + sdkArguments

      do {
        var driver = try TestDriver(args: args)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }
      let declsObj = path.appending(component: "Decls.swift.o")
      let declsMtimeBefore = try #require(
        try FileManager.default.attributesOfItem(atPath: declsObj.pathString)[.modificationDate] as? Date
      )

      try await Task.sleep(nanoseconds: 1_100_000_000)
      try localFileSystem.writeFileContents(rendered) {
        $0.send("extension Outer { public var rendered: some P { Impl2() } }\n")
      }
      do {
        var driver = try TestDriver(args: args)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }
      let declsMtimeAfter = try #require(
        try FileManager.default.attributesOfItem(atPath: declsObj.pathString)[.modificationDate] as? Date
      )
      withKnownIssue(
        "rdar://193673603: cross-file some P underlying type change skips forwarding Decls.swift"
      ) {
        #expect(declsMtimeAfter > declsMtimeBefore)
      }
    }
  }

  /// 3-module `@_exported import` chain (`App` -> `Mid` -> `Lib`): adding a
  /// private stored property to `Lib.Settings` grows `Mid.StoresSettings`, so
  /// rebuilding incrementally must recompile `App` and print the updated size
  /// (`16`) instead of stale `8`.
  /// rdar://178535430.
  @Test func reexportedThreeModuleLayoutRecompilesAndRuns() async throws {
    let sdkArguments = try #require(try Driver.sdkArgumentsForTesting())
    try await withTemporaryDirectory { path in
      let dirLib = path.appending(component: "Lib")
      let dirMid = path.appending(component: "Mid")
      let dirApp = path.appending(component: "App")
      try makeDirectories(dirLib)
      try makeDirectories(dirMid)
      try makeDirectories(dirApp)

      let libFile = dirLib.appending(component: "Settings.swift")
      try localFileSystem.writeFileContents(libFile) {
        $0.send("public struct Settings { public var a: Int = 1; public init() {} }\n")
      }
      let ofmLib = dirLib.appending(component: "ofmLib.json")
      try localFileSystem.writeFileContents(ofmLib) {
        $0.send(self.makeOutputFileMap(in: dirLib, module: "Lib", for: [libFile]))
      }
      let libArgs = [
        "swiftc", "-incremental", "-emit-module", "-emit-library",
        "-output-file-map", ofmLib.pathString,
        "-module-name", "Lib", "-working-directory", dirLib.pathString,
        "-o", dirLib.appending(component: "libLib.dylib").pathString,
        libFile.pathString,
      ] + sdkArguments

      let midFile = dirMid.appending(component: "Stores.swift")
      try localFileSystem.writeFileContents(midFile) {
        $0.send("@_exported import Lib\npublic struct StoresSettings { public var s = Settings(); public init() {} }\n")
      }
      let ofmMid = dirMid.appending(component: "ofmMid.json")
      try localFileSystem.writeFileContents(ofmMid) {
        $0.send(self.makeOutputFileMap(in: dirMid, module: "Mid", for: [midFile]))
      }
      let midArgs = [
        "swiftc", "-incremental", "-emit-module", "-emit-library",
        "-output-file-map", ofmMid.pathString,
        "-module-name", "Mid", "-I", dirLib.pathString, "-L", dirLib.pathString, "-lLib",
        "-working-directory", dirMid.pathString,
        "-o", dirMid.appending(component: "libMid.dylib").pathString,
        midFile.pathString,
      ] + sdkArguments

      let appFile = dirApp.appending(component: "main.swift")
      try localFileSystem.writeFileContents(appFile) {
        $0.send("import Mid\nprint(MemoryLayout<StoresSettings>.size)\n")
      }
      let ofmApp = dirApp.appending(component: "ofmApp.json")
      try localFileSystem.writeFileContents(ofmApp) {
        $0.send(self.makeOutputFileMap(in: dirApp, module: "App", for: [appFile]))
      }
      let appExe = dirApp.appending(component: "App")
      let appArgs = [
        "swiftc", "-incremental",
        "-output-file-map", ofmApp.pathString,
        "-module-name", "App",
        "-I", dirLib.pathString, "-I", dirMid.pathString,
        "-L", dirLib.pathString, "-L", dirMid.pathString,
        "-Xlinker", "-rpath", "-Xlinker", dirLib.pathString,
        "-Xlinker", "-rpath", "-Xlinker", dirMid.pathString,
        "-lLib", "-lMid",
        "-working-directory", dirApp.pathString,
        "-o", appExe.pathString,
        appFile.pathString,
      ] + sdkArguments

      for args in [libArgs, midArgs, appArgs] {
        var driver = try TestDriver(args: args)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }
      let beforeOut = try await Process.checkNonZeroExit(args: appExe.pathString).trimmingCharacters(in: .whitespacesAndNewlines)
      #expect(beforeOut == "8")

      try await Task.sleep(nanoseconds: 1_100_000_000)
      try localFileSystem.writeFileContents(libFile) {
        $0.send("public struct Settings { public var a: Int = 1; private var b: Int = 2; public init() {} }\n")
      }
      for args in [libArgs, midArgs, appArgs] {
        var driver = try TestDriver(args: args)
        let jobs = try await driver.planBuild()
        try await driver.run(jobs: jobs)
      }
      let afterOut = try await Process.checkNonZeroExit(args: appExe.pathString).trimmingCharacters(in: .whitespacesAndNewlines)
      withKnownIssue(
        "rdar://178535430: adding a private stored property in Lib skips App across Mid @_exported chain"
      ) {
        #expect(afterOut == "16")
      }
    }
  }
}
