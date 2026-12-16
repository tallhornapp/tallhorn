import Darwin
import Foundation
import Testing

@testable import SuiteCore

@Test("the home folder comes from the password database, the same as getpwuid says")
func homeFromThePasswordDatabase() throws {
    let path = try #require(UserHomeDirectory.path)
    let entry = try #require(getpwuid(getuid()))
    #expect(path == String(cString: try #require(entry.pointee.pw_dir)))
    // Tests aren't sandboxed, so Foundation's home agrees here (in a sandboxed app it's the container).
    #expect(path == NSHomeDirectory())
    #expect(UserHomeDirectory.lookUp(uid: getuid()) == path)
}

@Test("an entry that doesn't fit the buffer is read again with more room")
func homeWithATinyBuffer() {
    #expect(UserHomeDirectory.lookUp(uid: getuid(), bufferSize: 1) == UserHomeDirectory.path)
}

@Test("a user the password database doesn't know has no home folder")
func unknownUserHasNoHome() {
    #expect(UserHomeDirectory.lookUp(uid: uid_t(Int32.max - 7)) == nil)
}
