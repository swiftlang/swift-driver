# This source file is part of the Swift open source project
#
# Copyright (c) 2014 - 2019 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0
#
# See http://swift.org/LICENSE.txt for license information
# See http://swift.org/CONTRIBUTORS.txt for Swift project authors

add_executable(swift-help
  main.swift)
set_target_properties(swift-help PROPERTIES
  Swift_MODULE_NAME swift_help)
target_link_libraries(swift-help PUBLIC
  SwiftOptions
  ArgumentParser
  TSCBasic)

install(TARGETS swift-help
  DESTINATION bin)
