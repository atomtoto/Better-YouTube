import Testing
@testable import BetterYouTube

@Test("Feedback uses the app's support destinations")
@MainActor
func feedbackDestination() {
    let destination = AppFeedback.destination
    #expect(destination.formspreeEndpoint?.absoluteString == "https://formspree.io/f/mnpdlqbj")
    #expect(destination.supportEmail != nil)
    #expect(destination.githubRepository == "atomtoto/Better-YouTube")
    #expect(destination.emailSubject == "Better YouTube feedback")
    #expect(destination.githubRepositoryIsPublic == true)
}
