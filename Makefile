.PHONY: check
# Also works with Apple's standalone Command Line Tools, without XCTest.
check:
	mkdir -p .build
	swiftc -parse-as-library -D STANDALONE Sources/OpenReFrame/*.swift Tests/OpenReFrameTests/Checks.swift -o .build/reframe-check
	.build/reframe-check
