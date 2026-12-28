import IkesuFeatures

extension Live { @MainActor static func speech() -> any SpeechRecognizing { SpeechAnalyzerAdapter(platform: OSAnalyzerPlatform()) } }
