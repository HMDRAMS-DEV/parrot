import Foundation
import Testing
@testable import Parrot

@MainActor struct PhraseModeTests {
    @Test func displayWakingDoesNotResumeAUserWhoIsStillLockedOrAway() {
        var screen = ParrotStore.ScreenState()
        screen.sleeping = true
        screen.locked = true
        screen.sleeping = false
        #expect(screen.away)
        screen.inactive = true
        screen.locked = false
        #expect(screen.away)
        screen.inactive = false
        #expect(!screen.away)
    }

    @Test func modePreferencesAreMutuallyExclusive() {
        let suite = "PhraseModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ParrotStore(defaults: defaults)
        #expect(!store.lastPhraseOn)
        #expect(!store.handsFreeOn)

        store.lastPhraseOn = true
        #expect(store.lastPhraseOn)
        #expect(!store.handsFreeOn)
        #expect(defaults.bool(forKey: Keys.lastPhrase))
        #expect(!defaults.bool(forKey: Keys.handsFree))

        let afterRestart = ParrotStore(defaults: defaults)
        #expect(afterRestart.lastPhraseOn)
        afterRestart.lastPhraseOn = false
        let afterDisabling = ParrotStore(defaults: defaults)
        #expect(!afterDisabling.lastPhraseOn && !afterDisabling.handsFreeOn)

        store.handsFreeOn = true
        #expect(store.handsFreeOn)
        #expect(!store.lastPhraseOn)
        #expect(defaults.bool(forKey: Keys.handsFree))
        #expect(!defaults.bool(forKey: Keys.lastPhrase))
    }

    @Test func lastPhrasePreferenceOverridesLegacyHandsFreeOnLoad() {
        let suite = "PhraseModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: Keys.handsFree)
        defaults.set(true, forKey: Keys.lastPhrase)
        let store = ParrotStore(defaults: defaults)
        #expect(store.lastPhraseOn)
        #expect(!store.handsFreeOn)
    }

    @Test func phrasePauseLoadsDefaultsAndPersistsIndependentlyOfListeningMode() {
        let suite = "PhraseModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let defaultStore = ParrotStore(defaults: defaults)
        #expect(defaultStore.phrasePause == .default)

        defaults.set(42, forKey: Keys.phrasePause)
        let invalidValueStore = ParrotStore(defaults: defaults)
        #expect(invalidValueStore.phrasePause == .default)

        invalidValueStore.phrasePause = .three
        #expect(defaults.integer(forKey: Keys.phrasePause) == PhrasePause.three.rawValue)
        #expect(ParrotStore(defaults: defaults).phrasePause == .three)
        #expect(!invalidValueStore.lastPhraseOn && !invalidValueStore.handsFreeOn)

        invalidValueStore.lastPhraseOn = true
        invalidValueStore.phrasePause = .eight
        #expect(invalidValueStore.lastPhraseOn && !invalidValueStore.handsFreeOn)
        #expect(defaults.bool(forKey: Keys.lastPhrase))
        #expect(!defaults.bool(forKey: Keys.handsFree))
        #expect(ParrotStore(defaults: defaults).phrasePause == .eight)

        invalidValueStore.handsFreeOn = true
        #expect(invalidValueStore.handsFreeOn && !invalidValueStore.lastPhraseOn)
        #expect(invalidValueStore.phrasePause == .eight)
    }
}
