import colorsys
import unittest
import theme
import ui_layout
import live_ui

def lightness(value):
    rgb, _ = theme.parse(value)
    return colorsys.rgb_to_hls(*rgb)[1]

class ThemeTests(unittest.TestCase):
    def test_roles(self):
        self.assertLess(lightness(theme.surface('#f4f7fc')), 0.25)       # light tint -> dark surface
        self.assertEqual(theme.surface('#15803d'), '#15803d')             # saturated fill kept
        self.assertEqual(theme.surface('#fff'), '#1b2336')                # cards use the fixed surface
        self.assertGreater(lightness(theme.text('#1d2939')), 0.8)         # dark ink -> light ink
        self.assertEqual(theme.text('#fff'), '#fff')                      # white on coloured fill stays
        self.assertGreater(lightness(theme.text('#2463cf')), 0.6)         # accent text brightened
        self.assertTrue(theme.shadow('#21345b03').startswith('#000000'))  # neutral shadow -> black
        self.assertFalse(theme.shadow('#20a27415').startswith('#000000')) # coloured glow keeps hue
        self.assertEqual(theme.surface('#f8fafcef'), '#0f172aef')         # translucent top bar

    def test_dark_css_structure(self):
        css = 'a{color:#1d2939;padding:4px}@media(max-width:500px){b{background:white;margin:0}}@keyframes k{0%{color:#000}}c{--x:#fff;width:1px}'
        dark = theme.dark_css(css)
        self.assertTrue(dark.startswith('@media (prefers-color-scheme:dark){'))
        self.assertIn('a{color:', dark); self.assertNotIn('padding', dark)
        self.assertIn('@media(max-width:500px){b{background:#1b2336}}', dark)
        self.assertNotIn('keyframes', dark); self.assertNotIn('c{', dark)
        self.assertEqual(dark.count('{'), dark.count('}'))

    def test_pages_use_fixed_light_neubrutalism(self):
        # The console follows the NAS portal: one light Neubrutalism theme, no derived dark stylesheet.
        self.assertNotIn('prefers-color-scheme:dark', ui_layout.CSS)
        self.assertIn('color-scheme:light', ui_layout.CSS)
        self.assertIn('box-shadow:6px 6px 0 #000', ui_layout.CSS)
        html = ui_layout.page_shell('錄音與備份', '<p>x</p>', '', {})
        self.assertIn('<meta name="color-scheme" content="light">', html)
        self.assertNotIn('prefers-color-scheme:dark', live_ui.render_live('nonce'))

if __name__ == '__main__': unittest.main()
