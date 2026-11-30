# This source file is part of the Swift open source project
#
# Copyright (c) 2014 - 2021 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0
#
# See http://swift.org/LICENSE.txt for license information
# See http://swift.org/CONTRIBUTORS.txt for Swift project authors

add_executable(swift-build-sdk-interfaces
  main.swift)
set_target_properties(swift-build-sdk-interfaces PROPERTIES
  Swift_MODULE_NAME swift_build_sdk_interfaces)
target_link_libraries(swift-build-sdk-interfaces PUBLIC
  SwiftDriver
  SwiftDriverExecution)

install(TARGETS swift-build-sdk-interfaces
  DESTINATION bin)
