import runpy
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
CHECK = runpy.run_path(str(SCRIPTS / "lint-haptics"))["violations"]
GLASS_CHECK = runpy.run_path(str(SCRIPTS / "lint-glass"))["violations"]


class HapticLintTests(unittest.TestCase):
    def test_raw_menus_and_haptic_apis_are_rejected_outside_their_owner(self):
        for source in (
            'Menu { Button("Go") {} }',
            'SwiftUI.Menu\n{ Text("Go") }',
            'typealias Silent = Menu<Text, Text>',
            'UIImpactFeedbackGenerator()',
            'view.sensoryFeedback(.impact, trigger: value)',
            'CHHapticEngine()',
            'let effect: SensoryFeedback = .success',
            'extension HapticService { view.sensoryFeedback(.selection, trigger: value) }',
            'final class ViewHapticPlayer { view.sensoryFeedback(.selection, trigger: value) }',
            'struct AppPressFeedback { view.sensoryFeedback(.selection, trigger: value) }',
            'struct FeatureTests { let engine = CHHapticEngine() }',
        ):
            with self.subTest(source=source):
                self.assertTrue(CHECK(Path("RemoteCoder/UI/NewFeature.swift"), source))

    def test_shared_component_and_semantic_feedback_are_allowed(self):
        self.assertEqual([], CHECK(Path("RemoteCoder/UI/NewFeature.swift"), 'AppMenu { Text("Go") }; HapticService.shared.play(.commit)'))
        self.assertEqual([], CHECK(Path("Moved/Menu.swift"), 'struct AppMenu<Label: View, Content: View> { let menu = Menu { Text("Go") } }'))
        self.assertEqual([], CHECK(Path("Moved/Player.swift"), 'final class PreparedHapticPlayer { let engine = CHHapticEngine() }'))
        self.assertEqual([], CHECK(Path("Moved/HapticService+Shared.swift"), 'extension HapticService { let supports = CHHapticEngine.capabilitiesForHardware() }'))
        self.assertEqual([], CHECK(Path("Moved/Native.swift"), 'final class ViewHapticPlayer { let impact = UIImpactFeedbackGenerator(view: view) }'))
        self.assertEqual([], CHECK(Path("Tests/Feedback.swift"), "struct HapticServiceTests { let key = CHHapticPattern.Key.pattern }"))
        self.assertTrue(CHECK(Path("RemoteCoder/UI/DesignSystem/AppMenu.swift"), 'let menu = Menu { Text("Go") }'))
        self.assertTrue(CHECK(Path("RemoteCoder/Platform/iOS/Haptics/Player.swift"), 'UIImpactFeedbackGenerator()'))

    def test_comments_and_strings_do_not_trigger_the_guard_and_lines_are_preserved(self):
        source = '// Menu { }\nlet label = "Menu UIImpactFeedbackGenerator"\n/* Menu\nCHHapticEngine */\nMenu { }'
        errors = CHECK(Path("RemoteCoder/UI/NewFeature.swift"), source)
        self.assertEqual(1, len(errors))
        self.assertIn('NewFeature.swift:5:', errors[0])

    def test_glass_owner_follows_content_across_moves(self):
        source = 'struct AppGlassModifier {}\nlet style = view.buttonStyle(.glassProminent)'
        self.assertEqual([], GLASS_CHECK(Path("Moved/AppGlass.swift"), source))
        self.assertTrue(GLASS_CHECK(Path("RemoteCoder/UI/DesignSystem/AppGlass.swift"), 'let style = view.buttonStyle(.glassProminent)'))


if __name__ == "__main__":
    unittest.main()
