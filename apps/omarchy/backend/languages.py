"""Supported subtitle languages and system language detection."""

import os

SUPPORTED = (
    ("zh-Hans", "简体中文"),
    ("zh-Hant", "繁體中文"),
    ("en", "English"),
    ("ja", "日本語"),
    ("ko", "한국어"),
    ("fr", "Français"),
    ("de", "Deutsch"),
    ("es", "Español"),
    ("pt", "Português"),
    ("ru", "Русский"),
)

NAMES = dict(SUPPORTED)
DEFAULT = "en"

UI_SUPPORTED = (
    ("zh-Hans", "简体中文"),
    ("en", "English"),
)
UI_NAMES = dict(UI_SUPPORTED)


def _strip_locale(raw):
    """Drop encoding (.UTF-8) and modifier (@euro) from a POSIX locale."""
    return raw.strip().split("@", 1)[0].split(".", 1)[0]


def _is_posix_c(raw):
    return _strip_locale(raw) in ("C", "POSIX")


def parse(raw):
    """Map a POSIX or BCP-47 locale tag to a supported language code, or None."""
    if not isinstance(raw, str):
        return None
    base = _strip_locale(raw)
    if not base or base in ("C", "POSIX"):
        return None
    parts = [part.lower() for part in base.replace("_", "-").split("-") if part]
    if not parts:
        return None
    primary = parts[0]
    if primary == "zh":
        subtags = set(parts[1:])
        if "hant" in subtags:
            return "zh-Hant"
        if "hans" in subtags:
            return "zh-Hans"
        if subtags & {"tw", "hk", "mo"}:
            return "zh-Hant"
        return "zh-Hans"
    return primary if primary in NAMES else None


def system_language(env=None):
    """Resolve the message language from Linux locale variables.

    Follows LC_ALL > LC_MESSAGES > LANG, with LANGUAGE taking precedence unless
    the effective locale is explicitly C or POSIX. Unsupported or unset locales
    fall back to English.
    """
    env = os.environ if env is None else env
    base = (env.get("LC_ALL") or env.get("LC_MESSAGES") or env.get("LANG") or "").strip()
    if base and _is_posix_c(base):
        return DEFAULT
    entries = [entry.strip() for entry in (env.get("LANGUAGE") or "").split(":") if entry.strip()]
    if entries:
        for entry in entries:
            if _is_posix_c(entry):
                return DEFAULT
            parsed = parse(entry)
            if parsed:
                return parsed
        return DEFAULT
    return parse(base) or DEFAULT


def is_supported(code):
    return isinstance(code, str) and code in NAMES


def name(code):
    if not is_supported(code):
        raise ValueError("unsupported language: %r" % (code,))
    return NAMES[code]


def resolve(saved, env=None):
    """Resolve a saved language setting (empty for system) to a supported code."""
    if is_supported(saved):
        return saved
    return system_language(env)


def choices():
    return [{"code": code, "name": label} for code, label in SUPPORTED]


def is_ui_supported(code):
    return isinstance(code, str) and code in UI_NAMES


def system_ui_language(env=None):
    """Resolve the interface language using system_language(): Chinese maps to zh-Hans, everything else to en."""
    return "zh-Hans" if system_language(env).startswith("zh") else DEFAULT


def resolve_ui(saved, env=None):
    """Resolve a saved interface language setting (empty for system) to zh-Hans or en."""
    if is_ui_supported(saved):
        return saved
    return system_ui_language(env)


def ui_choices():
    return [{"code": code, "name": label} for code, label in UI_SUPPORTED]
