import SwiftUI

extension VideoPlayerView {
    func pictureInPictureOverlay(stop: @escaping () -> Void) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "pip")
                .font(.system(size: 44))
                .accessibilityHidden(true)
            Text("Playing in Picture in Picture", comment: "Placeholder shown in the player while its video plays in a Picture in Picture window")
                .font(.headline)
                .multilineTextAlignment(.center)
            Button {
                stop()
            } label: {
                Label(String(localized: "Stop Picture in Picture", bundle: AppLocalization.bundle, locale: AppLocalization.locale, comment: "Button that closes the Picture in Picture window while the player stays open"), systemImage: "pip.exit")
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .accessibilityIdentifier("videoStopPictureInPicture")
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .overlay(alignment: .topLeading) {
            closeButton
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.top, 4)
        }
        .foregroundColor(.white)
    }
}
