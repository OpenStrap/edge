// GUIDE #9: connect the AI coach to a model.
//
//   any tab: the avatar ("Profile and settings")  ->  Profile: Settings ->
//   "App settings"  ->  "Connected apps"  ->  "AI coach"  ->  AI settings: pick where the model runs  ->  the
//   provider's own step  ->  "List models"  ->  pick a model  ->  "Save".
//
// The settings door, not Today's chip: the chip opens setup only while the
// coach is NOT set up (home_screen.dart coachChip), and the chat's own menu has
// no door to the form on purpose (coach.dart _menu). The chip is footer 0.
//
// One screen whatever the provider: the AI settings form keeps "List models",
// "Model" and "Save" for every choice and changes only its middle. Each middle
// gets a step of its own that applies only while that middle is on screen
// (onlyWhen / unlessShown); the others are passed over:
//   Ollama / LM Studio: the Base URL (the key field reads "not needed locally")
//   OpenAI / Anthropic: the API key field
//   OpenRouter:         "Sign in with OpenRouter", or the key field
//   ChatGPT:            "Continue with ChatGPT" (choosing ChatGPT opens its
//                       sign-in at once; the button stays until plan usage is
//                       allowed, and so does the step: doneWhenGone)
// Each points at its own field, so the card is placed clear of where the user
// pastes or types, and the later steps keep those fields clear too (alsoKeep).
//
// Every step on the form waits for the previous step's tap (requiresPreviousTap)
// instead of jumping ahead on its anchor: all its controls are built at once.
//
// Apple's on-device switch (iPhone only) hides the choices; footer 1 says so.
// The overlay and form never branch on band generation: ONE 'any' variant.

import 'guide.dart';
import 'guide_content.dart';
import 'guide_copy.dart';
import 'guide_labels.dart';
import 'guide_navigation.dart';
import 'guide_target.dart';
import '../screens/coach.dart' show CoachSetup;

final _avatar = GuideTarget.label(ScreenLabel.homeProfileSettings);
final _appSettings = GuideTarget.label(ScreenLabel.profileSettingsApp);
final _connectedApps = GuideTarget.label(ScreenLabel.profileConnectedApps);
final _aiCoach = GuideTarget.label(ScreenLabel.connectedAppsAiCoach);
// The form's title sits above its list, so it is built at any scroll and text
// size; "List models" and "Model" can start below the fold.
final _aiSettings = GuideTarget.label(ScreenLabel.coachSetupNavTitle);
final _ollama = GuideTarget.label(ScreenLabel.coachOllama);
final _listModels = GuideTarget.label(ScreenLabel.coachListModels);
final _save = GuideTarget.label(ScreenLabel.actionSave);
final _baseUrl = GuideTarget.key(CoachSetup.baseUrlKey);
final _apiKey = GuideTarget.key(CoachSetup.apiKeyKey);
final _model = GuideTarget.key(CoachSetup.modelKey);
// The note the local-address step points to: kept readable, not dimmed.
final _serveNote = GuideTarget.key(CoachSetup.localServeNoteKey);
// The key field's label tells the branches apart (it prints as a Text and a
// field's Semantics, so the first of the two).
final _localKeyLabel = GuideTarget.firstLabel(ScreenLabel.coachApiKeyLocalLabel);
final _keyLabel = GuideTarget.firstLabel(ScreenLabel.coachApiKeyLabel);
final _openRouter = GuideTarget.label(ScreenLabel.coachSignInOpenRouter);
// Keyed, not labelled: the button reads "Cancel sign-in" while the browser is
// up, and the step must hold through that (it goes once plan usage is allowed).
final _chatgpt = GuideTarget.key(CoachSetup.chatgptSignInKey);

/// The fields the user has typed into on the way; later steps keep them clear of the card.
final _typed = [_baseUrl, _apiKey];

/// Every provider the form offers, in the order it lists them.
const _providers = LabelledContent([
  ScreenLabel.coachOllama,
  ScreenLabel.coachLmStudio,
  ScreenLabel.coachChatGpt,
  ScreenLabel.coachOpenAi,
  ScreenLabel.coachAnthropic,
  ScreenLabel.coachOpenRouter,
]);

Guide get coachSetupGuide => Guide(
      id: 'coach-setup',
      title: GuideCopy.coachTitle,
      intro: GuideCopy.coachIntro,
      start: GuideStart.today,
      variants: [
        GuideVariant(steps: [
          GuideStep(
            id: 'coach-open-profile',
            node: GuideNode.today,
            target: _avatar,
            anchor: _avatar,
            action: GuideAction.tap,
            caption: GuideCopy.coachCaptionOpenProfile,
          ),
          GuideStep(
            id: 'coach-open-app-settings',
            node: GuideNode.profileHome,
            target: _appSettings,
            anchor: _appSettings,
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.coachCaptionOpenAppSettings,
          ),
          GuideStep(
            id: 'coach-open-connected-apps',
            node: GuideNode.appSettings,
            target: _connectedApps,
            anchor: _connectedApps,
            action: GuideAction.tap,
            caption: GuideCopy.coachCaptionOpenConnectedApps,
          ),
          GuideStep(
            id: 'coach-open-ai-coach',
            node: GuideNode.connectedApps,
            target: _aiCoach,
            anchor: _aiCoach,
            action: GuideAction.tap,
            caption: GuideCopy.coachCaptionOpenAiCoach,
          ),
          GuideStep(
            id: 'coach-pick-provider',
            node: GuideNode.coachSetup,
            target: _ollama,
            anchor: _aiSettings,
            alsoTap: [_providers], // any provider does the step
            multi: GuideMultiTarget(
              targets: _providers,
              label: GuideCopy.tapOneOfLabel,
              visit: GuideVisit.list,
            ),
            action: GuideAction.tap,
            caption: GuideCopy.coachCaptionPickProvider,
          ),
          GuideStep(
            id: 'coach-local-address',
            node: GuideNode.coachSetup,
            target: _baseUrl,
            anchor: _aiSettings,
            requiresPreviousTap: true,
            onlyWhen: _localKeyLabel,
            alsoKeep: [_apiKey, _serveNote],
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.coachCaptionLocalAddress,
          ),
          GuideStep(
            id: 'coach-paste-key',
            node: GuideNode.coachSetup,
            target: _apiKey,
            anchor: _aiSettings,
            requiresPreviousTap: true,
            onlyWhen: _keyLabel,
            unlessShown: _openRouter,
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.coachCaptionPasteKey,
          ),
          GuideStep(
            id: 'coach-openrouter',
            node: GuideNode.coachSetup,
            target: _openRouter,
            anchor: _aiSettings,
            requiresPreviousTap: true,
            onlyWhen: _openRouter,
            alsoTap: [TargetContent(_apiKey)], // pasting a key does the step too
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.coachCaptionOpenRouter,
          ),
          GuideStep(
            id: 'coach-chatgpt',
            node: GuideNode.coachSetup,
            target: _chatgpt,
            anchor: _aiSettings,
            requiresPreviousTap: true,
            onlyWhen: _chatgpt,
            doneWhenGone: true,
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.coachCaptionChatgpt,
          ),
          GuideStep(
            id: 'coach-list-models',
            node: GuideNode.coachSetup,
            target: _listModels,
            anchor: _aiSettings,
            requiresPreviousTap: true,
            alsoKeep: _typed,
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.coachCaptionListModels,
          ),
          GuideStep(
            id: 'coach-pick-model',
            node: GuideNode.coachSetup,
            target: _model,
            anchor: _aiSettings,
            requiresPreviousTap: true,
            // Tapping a listed model does the step, as does typing a name.
            alsoTap: [KeyedContent([CoachSetup.modelListKey])],
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.coachCaptionPickModel,
          ),
          GuideStep(
            id: 'coach-save',
            node: GuideNode.coachSetup,
            target: _save,
            anchor: _aiSettings,
            requiresPreviousTap: true,
            alsoKeep: [_model],
            // Save closes the form only when it went through: an empty model or
            // a refused keychain keeps the form, and this step, up.
            finishOnLeave: true,
            action: GuideAction.scrollThenTap,
            caption: GuideCopy.coachCaptionSave,
          ),
        ]),
      ],
      footers: [
        GuideFooter(
          kind: GuideFooterKind.anotherWay,
          title: GuideCopy.coachFooter0Title,
          body: GuideCopy.coachFooter0Body,
        ),
        GuideFooter(
          kind: GuideFooterKind.missingTarget,
          title: GuideCopy.coachFooter1Title,
          body: GuideCopy.coachFooter1Body,
        ),
        GuideFooter(
          kind: GuideFooterKind.note,
          title: GuideCopy.coachFooter2Title,
          body: GuideCopy.coachFooter2Body,
        ),
      ],
    );
