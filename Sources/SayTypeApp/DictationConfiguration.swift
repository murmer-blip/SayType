import Speech

enum DictationConfiguration {
    static var preset: DictationTranscriber.Preset {
        var preset = DictationTranscriber.Preset.progressiveLongDictation
        preset.transcriptionOptions.insert(.emoji)
        return preset
    }
}
