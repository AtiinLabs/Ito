import SwiftUI

/// The large play/pause control in the middle of the player while its controls are visible.
struct VideoCenterPlaybackButton: View {
    let isPlaying: Bool
    let isWaiting: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(.black.opacity(0.45))
                if isWaiting {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.4)
                } else {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 34, weight: .semibold))
                        // The play triangle's visual centre sits left of its frame's centre.
                        .offset(x: isPlaying ? 0 : 3)
                }
            }
            .frame(width: 76, height: 76)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .accessibilityLabel(isPlaying
            ? Text("Pause", comment: "Pauses video playback")
            : Text("Play", comment: "Starts or resumes video playback"))
        .accessibilityIdentifier("videoPlayPause")
        .keyboardShortcut(.space, modifiers: [])
    }
}
