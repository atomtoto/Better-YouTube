import AtomShared
import SwiftUI

enum AppFeedback {
    static let destination = FeedbackDestination(
        formspreeEndpoint: URL(string: "https://formspree.io/f/mnpdlqbj"),
        supportEmail: "atom.dejonghe@ecomail.fr",
        githubRepository: "atomtoto/Better-YouTube",
        emailSubject: "Better YouTube feedback",
        githubRepositoryIsPublic: true
    )
}

struct FeedbackView: View {
    var body: some View {
        AtomShared.FeedbackView(destination: AppFeedback.destination)
            .settingsFormStyle()
            .warmPage()
    }
}

/// The app isn't on the App Store, so its support page may link to Ko-fi.
struct SupportView: View {
    var body: some View {
        AtomShared.SupportView(app: .betterYouTube, acceptsDonations: true)
            .settingsFormStyle()
            .warmPage()
    }
}

struct AboutMeView: View {
    var body: some View {
        AtomShared.AboutMeView(app: .betterYouTube) {
            FeedbackView()
        }
            .settingsFormStyle()
            .warmPage()
    }
}
