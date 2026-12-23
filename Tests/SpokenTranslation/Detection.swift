@main struct Detection {
    @MainActor static func main() async throws {
        try await MicrophoneDetectionTests.run()
    }
}
