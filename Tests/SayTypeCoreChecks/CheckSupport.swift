import Foundation

func expect(_ condition: @autoclosure () -> Bool, file: StaticString = #file, line: UInt = #line) {
    guard condition() else {
        fputs("Check failed at \(file):\(line)\n", stderr)
        exit(1)
    }
}
