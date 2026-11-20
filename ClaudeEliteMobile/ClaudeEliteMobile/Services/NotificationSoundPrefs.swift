import Foundation
import AVFoundation

/// User's push-notification sound preference, mirrored to the Mac so it can set
/// (or omit) the `sound` field on every APNs payload. Persisted in
/// `UserDefaults.standard` via @AppStorage so the AppDelegate's foreground
/// handler and MacLink's sync can both read it without an app group.
///
/// Disabled by default: a reply must never blast a sound into AirPods while the
/// phone is on silent unless the user explicitly turned it on here.
enum NotificationSoundPrefs {
    static let enabledKey = "cel.notif.soundEnabled"   // Bool, default false
    static let nameKey    = "cel.notif.soundName"      // String, default "default"

    /// The wire value the Mac stores per device token. "off" (or absent) means
    /// send no sound; anything else is used verbatim as the APNs `sound`.
    static var wireValue: String {
        let d = UserDefaults.standard
        guard d.bool(forKey: enabledKey) else { return "off" }
        let name = d.string(forKey: nameKey) ?? SoundChoice.defaultChoice.wire
        return name.isEmpty ? "off" : name
    }
}

/// A pickable notification sound. `wire` is what APNs plays: "default" for the
/// system tri-tone, or a bundled filename for the custom tones.
struct SoundChoice: Identifiable, Hashable {
    let label: String
    let wire: String          // APNs `sound` value
    let previewFile: String?  // bundled file to preview locally (nil → system sound)

    var id: String { wire }

    static let defaultChoice = SoundChoice(label: "Default", wire: "default", previewFile: nil)

    static let all: [SoundChoice] = [
        .defaultChoice,
        SoundChoice(label: "Chime", wire: "chime.wav", previewFile: "chime.wav"),
        SoundChoice(label: "Ding",  wire: "ding.wav",  previewFile: "ding.wav"),
        SoundChoice(label: "Pop",   wire: "pop.wav",   previewFile: "pop.wav"),
    ]

    static func forWire(_ wire: String) -> SoundChoice {
        all.first { $0.wire == wire } ?? .defaultChoice
    }
}

/// Plays a bundled tone through the current output (e.g. AirPods) so the user can
/// hear a choice before committing to it. Retained statically so it doesn't
/// deallocate mid-playback.
enum SoundPreview {
    private static var player: AVAudioPlayer?

    static func play(_ choice: SoundChoice) {
        guard let file = choice.previewFile else { return }   // "Default" has no bundled file
        let base = (file as NSString).deletingPathExtension
        let ext = (file as NSString).pathExtension
        guard let url = Bundle.main.url(forResource: base, withExtension: ext) else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            player = p
            p.play()
        } catch {
            NSLog("CEL_DIAG sound preview failed: \(error.localizedDescription)")
        }
    }
}
