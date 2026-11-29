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

struct AboutMeView: View {
    var body: some View {
        AtomShared.AboutMeView(app: .betterYouTube) {
            FeedbackView()
        }
            .settingsFormStyle()
            .warmPage()
    }
}
