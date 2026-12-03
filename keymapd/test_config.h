/* Config used only by `make test`. */
static const struct rule base_rules[] = {
	{ CTRL | ALT, KEY_H, 0, KEY_LEFT  },
	{ CTRL | ALT, KEY_J, 0, KEY_DOWN  },
	{ CTRL | ALT, KEY_K, 0, KEY_UP    },
	{ CTRL | ALT, KEY_L, 0, KEY_RIGHT },
	{ 0 }
};

static const char *const term_apps[] = { "testapp", NULL };
static const struct rule term_rules[] = {
	{ CTRL | ALT, KEY_H, CTRL, KEY_PAGEUP },
	{ CTRL | ALT, KEY_J, 0, 0 },            /* pass through */
	{ 0 }
};

static const struct keymap keymaps[] = {
	{ "base", NULL, base_rules },
	{ "term", term_apps, term_rules },
};
