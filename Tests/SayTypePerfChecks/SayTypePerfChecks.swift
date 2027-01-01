@main
struct SayTypePerfChecks {
    static func main() {
        LogWriterPerf.run()
        GuardPerf.run()
        CapturePerf.run()
        print("SayTypePerfChecks: all checks passed")
    }
}
