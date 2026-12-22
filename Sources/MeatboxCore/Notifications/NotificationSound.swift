#if canImport(AudioToolbox)
    import AudioToolbox
    import Foundation
#endif

public enum NotificationSound {
    #if os(macOS)
        public static let alert = "paper.aiff"
    #else
        public static let alert = "paper.caf"
    #endif
    public static let submit = "stamp"
    public static let submitExtension = "caf"
}

@MainActor
public enum SoundFeedback {
    #if canImport(AudioToolbox)
        private static let submitSound: SystemSoundID? = {
            guard let url = Bundle.main.url(forResource: NotificationSound.submit,
                                            withExtension: NotificationSound.submitExtension)
            else { return nil }
            var sound = SystemSoundID()
            guard AudioServicesCreateSystemSoundID(url as CFURL, &sound) == noErr else {
                return nil
            }
            return sound
        }()
    #endif

    public static func playSubmit(enabled: Bool) {
        #if canImport(AudioToolbox)
            guard enabled, let submitSound else { return }
            AudioServicesPlaySystemSound(submitSound)
        #endif
    }
}
