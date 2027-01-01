//
//  UniqueIDCompatibilityTests.swift
//  OpenAttributeGraphCompatibilityTests

import Testing

struct UniqueIDCompatibilityTests {
    @Test
    func uniqueID() throws {
        let initialID = makeUniqueID()
        // Not the next one: a graph made on another thread can take that.
        #expect(makeUniqueID() > initialID)
    }
}
