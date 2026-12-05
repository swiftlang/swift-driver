# This source file is part of the Swift open source project
#
# Copyright (c) 2014 - 2019 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0
#
# See http://swift.org/LICENSE.txt for license information
# See http://swift.org/CONTRIBUTORS.txt for Swift project authors

add_executable(swift-driver
  entrypoint.swift
  CacheLauncherMode.swift
  empty.swift)
set_target_properties(swift-driver PROPERTIES
  Swift_MODULE_NAME swift_driver)
target_link_libraries(swift-driver PUBLIC
  SwiftDriver
  SwiftDriverExecution)

install(TARGETS swift-driver
  DESTINATION bin)
