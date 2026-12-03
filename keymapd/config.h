/*
 * keymapd configuration. After editing:  make && sudo make install && sudo systemctl restart keymapd
 *
 * A rule is  { modifiers held, key, extra output modifiers, output key }.
 *   - The held modifiers must all be down. Any others are fine and are kept,
 *     so ctrl+alt+shift+h gives shift+Left.
 *   - The rule's own modifiers are released while its key is held, so the app
 *     sees a plain output key (plus any extra output modifiers).
 *   - An output key of 0 means "pass through unchanged". Use it in an app
 *     keymap to turn off a base rule for that app.
 *   - Within a list, the first match wins. App rules are checked before base rules.
 *   - End every rule list with { 0 }.
 * Modifiers: CTRL ALT SHIFT META (either side matches). Key names come from
 * <linux/input-event-codes.h>.
 */

static const struct rule base_rules[] = {
	{ CTRL | ALT, KEY_H, 0, KEY_LEFT  },
	{ CTRL | ALT, KEY_J, 0, KEY_DOWN  },
	{ CTRL | ALT, KEY_K, 0, KEY_UP    },
	{ CTRL | ALT, KEY_L, 0, KEY_RIGHT },
	{ 0 }
};

/*
 * Per-app keymaps: app ids come from `niri msg focused-window` ("App ID").
 * Example: in Firefox, make ctrl+alt+h / ctrl+alt+l switch tabs.
 *
 * static const char *const firefox_apps[] = { "firefox", "org.mozilla.firefox", NULL };
 * static const struct rule firefox_rules[] = {
 *	{ CTRL | ALT, KEY_H, CTRL, KEY_PAGEUP   },
 *	{ CTRL | ALT, KEY_L, CTRL, KEY_PAGEDOWN },
 *	{ 0 }
 * };
 *
 * ...then add  { "firefox", firefox_apps, firefox_rules },  to keymaps[] below.
 */

static const struct keymap keymaps[] = {
	{ "base", NULL, base_rules },   /* must be first: used for every other app */
};
