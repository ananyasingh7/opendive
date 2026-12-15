"""Closed English grammar for a single explicit, local desktop command."""

import re
from dataclasses import dataclass
from time import monotonic

from .tools import MODIFIERS, Focus, Keys, Scroll

REPEAT_WINDOW_S = 15
_PREFIX = re.compile(r"^(?:(?:hey\s+opendive|please|can you)(?:,? +))+", re.IGNORECASE)
_COMPLEX_TASK_RE = re.compile(
    r"\b(?:and|then|or|also|but|before|after|in|to|on|at|from|with|for|about|into|"
    r"search|find|create|send|show|check|tell|what|how|when|where|why|who|which|"
    r"click|type|write|read|select|save|draft|make|delete|run|play|look|"
    r"close|quit|hide|minimize|again|now|if|while|until|please)\b",
    re.IGNORECASE,
)
_SHORTCUTS = {
    "page up": ["pageup"],
    "page down": ["pagedown"],
    "scroll to top": ["cmd", "up"],
    "scroll to bottom": ["cmd", "down"],
    "next tab": ["ctrl", "tab"],
    "previous tab": ["ctrl", "shift", "tab"],
    "zoom in": ["cmd", "="],
    "zoom out": ["cmd", "-"],
    "zoom reset": ["cmd", "0"],
}
_KEY = re.compile(
    r"[a-z0-9=\-]|escape|return|space|tab|up|down|left|right|backspace|delete|home|end|pageup|pagedown|f(?:[1-9]|1[0-2])"
)
_AMBIGUOUS = re.compile(
    r"a|an|the|my|it|this|that|app|files?|folders?|tabs?|windows?|documents?|link|browser|"
    r"url|menu|website|open|new|all|press|scroll|recent|last|one|something|downloads|"
    r"desktop|trash|home|page|here|there|everything"
)
_APPS = {
    s.casefold(): s
    for s in (
        "Google Chrome",
        "System Settings",
        "System Preferences",
        "App Store",
        "Activity Monitor",
        "Visual Studio Code",
        "Microsoft Word",
        "Microsoft Teams",
        "Microsoft Excel",
        "Microsoft Outlook",
        "Apple Music",
        "QuickTime Player",
        "Disk Utility",
        "TextEdit",
        "FaceTime",
        "iTerm2",
        "Xcode",
        "ChatGPT",
    )
}


@dataclass(frozen=True)
class Command:
    tool: str
    args: Keys | Focus | Scroll
    ack: str


def parse(
    text: str, last_scroll: tuple[float, Command] | None = None
) -> Command | None:
    if len(text) > 160 or any(c in text for c in "\r\n\0"):
        return None
    clean = _PREFIX.sub("", " ".join(text.split()), count=1)
    clean = re.sub(r"[.!?]$", "", clean)
    cmd = clean.casefold()
    if cmd in ("again", "a little more"):
        if last_scroll and 0 <= monotonic() - last_scroll[0] <= REPEAT_WINDOW_S:
            return last_scroll[1]
        return None
    if cmd in _SHORTCUTS:
        keys = _SHORTCUTS[cmd]
    elif _COMPLEX_TASK_RE.search(cmd):
        return None
    elif m := re.fullmatch(r"scroll (up|down)(?: ([1-9]|1[0-9]|20))?", cmd):
        delta = int(m[2] or 5) * (100 if m[1] == "down" else -100)
        return Command(
            "scroll", Scroll(dx=0, dy=delta, reason="Explicit scroll"), "Scrolled."
        )
    elif cmd.startswith("press "):
        keys = re.split(r" *\+ *| +", cmd[6:])
        keys[-1] = {"esc": "escape", "enter": "return"}.get(keys[-1], keys[-1])
        mods = [MODIFIERS.get(k) for k in keys[:-1]]
        if None in mods or len(set(mods)) != len(mods) or not _KEY.fullmatch(keys[-1]):
            return None
    elif cmd.startswith("open "):
        name = re.sub(r"^the | app$", "", clean[5:], flags=re.IGNORECASE).strip()
        if not name or _AMBIGUOUS.fullmatch(name.casefold()):
            return None
        app = _APPS.get(name.casefold())
        if not app:
            if not re.fullmatch(r"[A-Za-z][A-Za-z0-9-]{0,39}", name):
                return None
            app = name[0].upper() + name[1:]
        return Command(
            "focus_app",
            Focus(app_name=app, reason="Explicit app launch"),
            "Launch requested.",
        )
    else:
        return None
    return Command("key_press", Keys(keys=keys, reason="Explicit shortcut"), "Done.")
