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

import struct TSCBasic.AbsolutePath
import struct TSCBasic.RelativePath

extension Driver {
  /// Merge the given SARIF inputs.
  mutating func sarifMergeJob(inputs: [TypedVirtualPath]) throws -> Job? {
    guard let sarifPath = mergedSarifDiagnosticsFilePath else { return nil }

    var commandLine: [Job.ArgTemplate] = []

    // Compute the final output file
    let outputFile = VirtualPath.lookup(sarifPath)

    commandLine.appendFlag("link")
    commandLine.appendFlag("--output")
    commandLine.appendPath(outputFile)

    for input in inputs {
      commandLine.appendPath(input.file)
    }

    return Job(
      moduleName: moduleOutputInfo.name,
      kind: .sarifMerge,
      tool: try toolchain.resolvedTool(.ratchet),
      commandLine: commandLine,
      displayInputs: inputs,
      inputs: inputs,
      primaryInputs: [],
      outputs: [.init(file: outputFile.intern(), type: .sarifDiagnostics)]
    )
  }
}

extension Job {
  public var sarifOutputs: [TypedVirtualPath] {
    outputs.filter { $0.type.isSARIF }
  }
}
