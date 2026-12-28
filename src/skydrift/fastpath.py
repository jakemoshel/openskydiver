"""Tier 0 local fast-path: zero-LLM shortcuts, tiling, micro-repeat, resume,
live preference rules, safe app opening, and strict exact-equality AX clicks.

Runs before Codex, Gemini, or Ollama, and is disabled whenever Gemini Live is
active so Live and Tier 0 never double-act.
"""
from __future__ import annotations

import json
import re
import time
from dataclasses import dataclass, field
from typing import Any, Callable
from urllib.parse import quote, quote_plus, urlsplit

from .commands import Command, validate_app_name, validate_url
from .live.resolve import exact_click_command
from .safety.gate import is_browser_app
from .safety.request import spoken_return

REPEAT_WINDOW_S = 60.0  # people read for a while between scrolls
CUSTOM_WORDS_MAX = 50
CUSTOM_WORD_MAX_LEN = 80

NEGATION_RE = re.compile(
    r"\b(?:don['’]?t|do\s+not|not|never|actually|cancel|wait|instead|stop)\b",
    re.I,
)

# One address grammar for both fast-path normalization and voice routing.
# Bare Open Sky Drive is also an app name ("open Sky Drive"), so only treat
# it as a direct address with punctuation or an unmistakable next command.
_BRAND_NAME = r"open\s*sky\s*(?:diver|drive)"
_LEGACY_NAMES = r"(?:skydive|skydrift)"
_FOLLOWING_COMMAND = (
    r"(?:can|could|would)\s+you|please|open|launch|switch|go|click|press|tap|scroll|zoom|"
    r"find|copy|paste|undo|redo|reload|refresh|close|reopen|stop|cancel|read|show|summari[sz]e"
)
WAKE_ADDRESS = (
    rf"(?:hey(?:\s*,\s*|\s+)(?:mac|{_LEGACY_NAMES}|{_BRAND_NAME})\b|{_LEGACY_NAMES}\b|"
    rf"{_BRAND_NAME}\b(?=\s*[,:—]|\s+(?:{_FOLLOWING_COMMAND})\b))"
)
POLITE_PREFIX_RE = re.compile(
    rf"^\s*(?:{WAKE_ADDRESS}\s*[,:—]?\s*)?"
    r"(?:(?:can\s+you|could\s+you|would\s+you|please)\s+(?:or\s+(?=can\s+you|could\s+you))?)*",
    re.I,
)
POLITE_SUFFIX_RE = re.compile(r"(?:\s*,?\s*please)?\s*[.!?]*\s*$", re.I)

PREFERENCE_RE = re.compile(
    r"^\s*(?:from\s+now\s+on\s*,?\s*)?whenever\s+i\s+say\s+['\"“]?(.+?)['\"”]?\s*,?\s*"
    r"(?:please\s+)?(?:it\s+means?|mean|do|use)\s+['\"“]?(.+?)['\"”]?\s*[.!?]*\s*$",
    re.I,
)

RESUME_RE = re.compile(
    r"^(?:go\s+back\s+and\s+continue|go\s+back\s+to\s+(?:what\s+you\s+were\s+doing|that)|"
    r"resume(?:\s+(?:the\s+)?task)?|continue(?:\s+(?:the\s+)?task)?)$",
    re.I,
)

# Dropped only in front of a scroll or a repeat. In POLITE_PREFIX_RE these would
# turn dictated prose such as "just copy that" into cmd+c.
SCROLL_FILLER_RE = re.compile(r"^\s*(?:(?:hey|ok|okay|now|and|so|just)\b\s*,?\s*)+", re.I)
_SMALL = r"(?:just\s+)?(?:a\s+(?:little|tiny)\s+bit|a\s+bit|a\s+little|slightly)"
_LARGE = r"a\s+lot|way\s+(?:down|up)|far"
SCROLL_RE = re.compile(
    r"^(?P<verb>scroll|(?:keep|continue)\s+scrolling)"
    r"(?:\s+(?P<dir>down|up))?"
    rf"(?:\s+(?:(?P<small>{_SMALL})|(?P<large>{_LARGE})|some))?"
    r"(?:\s+(?P<more>more|again|further|farther))?$",
    re.I,
)

REPEAT_MORE_RE = re.compile(
    r"^(?:(a\s+little\s+bit|little\s+bit|a\s+little|a\s+bit|little|bit)\s+more|more|keep\s+going|again|one\s+more|even\s+more)$",
    re.I,
)
REPEAT_LESS_RE = re.compile(
    r"^(?:(a\s+little\s+bit|little\s+bit|a\s+little|a\s+bit|little|bit)\s+less|less|too\s+much|"
    r"back\s+(?:a\s+little\s+bit|a\s+bit|a\s+little|up))$",
    re.I,
)

OPEN_APP_RE = re.compile(
    r"^(?:open(?:\s+up)?|launch|switch\s+(?:over\s+)?to|focus\s+app)\s+(.+?)$",
    re.I,
)
GO_TO_APP_RE = re.compile(r"^go\s+to\s+(.+)$", re.I)
APP_SUFFIX_RE = re.compile(r"\s+(?:app|browser|application)$", re.I)
NAV_LEADIN_RE = re.compile(r"^\s*(?:(?:first|now|then|okay|ok|hey|hello|so)\b\s*,?\s*)+", re.I)
CLICK_TARGET_RE = re.compile(
    r"^(?:click|press|tap|focus)(?:\s+on)?\s+(?:the\s+)?(.+)$",
    re.I,
)
SHOW_CONTROL_RE = re.compile(
    r"^(?:show me|point me to|mark|where is) (?:the )?"
    r"([^,;.!?]+ (?:button|link|tab|field|checkbox|menu))$", re.I,
)
VISUAL_GUIDANCE_RE = re.compile(
    r"^(?:show me (?:where|what) to (?:click|press|tap)|where (?:do|should) i (?:click|press|tap)|"
    r"which (?:button|link|tab) (?:do|should) i (?:click|press|tap|use)|point me to .+|"
    r"draw (?:an? )?(?:curved )?(?:arrow|connector|line) from .+ to .+)\b", re.I,
)
ANNOTATION_TARGETS = (
    ("circle", SHOW_CONTROL_RE),
    ("circle", re.compile(r"^(?:circle|draw\s+(?:a\s+)?circle\s+around)\s+(?:the\s+)?([^,;.!?]+)$", re.I)),
    ("box", re.compile(r"^(?:box|draw\s+(?:a\s+)?(?:box|rectangle)\s+around)\s+(?:the\s+)?([^,;.!?]+)$", re.I)),
)
ROLE_SUFFIX_RE = re.compile(
    r"\s+(?:button|link|tab|field|box|checkbox|item|menu)$",
    re.I,
)
URL_OR_SENTENCE_RE = re.compile(
    r"(?:^[a-z][a-z0-9+.-]*:|\.(?:com|org|net|io|ai|dev|gov|edu|co|app|gg|tv|xyz|me)\b|^www\.|"
    r"\b(?:and|then|for|with|from|into|that|this|my|your)\b)",
    re.I,
)
OPEN_DETERMINER_RE = re.compile(r"^(?:a|an|the|my|this|that|some)(?:\s+|$)", re.I)
APP_CONNECTOR_RE = re.compile(r"\b(?:in|on|of|to|a|an|the)\b", re.I)

VALID_TLDS = frozenset({
    "com", "org", "net", "io", "ai", "dev", "app", "co", "edu", "gov", "gg", "tv", "xyz", "me",
})
BROWSER_ALIASES: dict[str, str] = {
    "chrome": "Google Chrome",
    "google chrome": "Google Chrome",
    "dia": "Dia",
    "safari": "Safari",
    "arc": "Arc",
    "firefox": "Firefox",
    "brave": "Brave Browser",
    "brave browser": "Brave Browser",
    "edge": "Microsoft Edge",
    "microsoft edge": "Microsoft Edge",
    "opera": "Opera",
    "vivaldi": "Vivaldi",
    "zen": "Zen Browser",
    "zen browser": "Zen Browser",
    "comet": "Comet",
    "orion": "Orion",
    "chromium": "Chromium",
}
APP_ALIASES: dict[str, str] = {
    **BROWSER_ALIASES,
    "vscode": "Visual Studio Code",
    "vs code": "Visual Studio Code",
    "imessage": "Messages",
    "i message": "Messages",
    "imessages": "Messages",
    "messages": "Messages",
    "my imessages": "Messages",
    "my messages": "Messages",
    "my text": "Messages",
    "my texts": "Messages",
    "chat gpt": "ChatGPT",
    "settings": "System Settings",
    "system preferences": "System Settings",
    **{name.casefold(): name for name in (
        "Calculator", "Calendar", "ChatGPT", "Discord", "Finder", "Mail", "Notes", "Notion", "Photos",
        "Slack", "Spotify", "System Settings", "Terminal", "TextEdit", "Visual Studio Code",
        "WhatsApp", "Xcode", "Zoom",
    )},
}
# Speech recognition outputs observed on full app-navigation requests.
SPOKEN_APP_ALIASES = {
    "crome": "Google Chrome",
    "groan": "Google Chrome",
    "chrysoft dadge": "Microsoft Edge",
    "spotter fire": "Spotify",
    "versus code": "Visual Studio Code",
    "excode": "Xcode",
    "next code": "Xcode",
    "shat gpt": "ChatGPT",
    "oom": "Zoom",
}

WELL_KNOWN_SITES: dict[str, str] = {
    "github": "https://github.com",
    "my github": "https://github.com",
    "youtube": "https://www.youtube.com",
    "twitter": "https://x.com",
    "x": "https://x.com",
    "x dot com": "https://x.com",
    "excalidraw": "https://excalidraw.com",
    "excalibur": "https://excalidraw.com",  # how the voice model hears it
}

IN_BROWSER_RE = re.compile(r"^(?P<head>.+?)\s+(?:in|on|using)\s+(?P<browser>.+)$", re.I)
OPEN_URL_VERB_RE = re.compile(
    r"^(?:open|go\s+to|navigate\s+to|visit|browse\s+to|launch)\s+(?P<target>.+)$",
    re.I,
)
# How people ask for a site. Used for sites only: the rest must be a known site
# or a real domain, so "pull up a chair" and "just open it" stay what they are.
SITE_LEADIN_RE = re.compile(r"^\s*(?:(?:just|uh+|um+|yeah|yes)\b\s*,?\s*)+", re.I)
SITE_VERB_RE = re.compile(r"^(?:(?:open|pull|bring)\s+up|take\s+me\s+to)\s+", re.I)
SITE_TAIL_RE = re.compile(r"(?:\s+(?:for\s+me|in\s+(?:a\s+)?new\s+tab|in\s+(?:my|the)\s+browser))+$", re.I)
SITE_NOUN_RE = re.compile(r"^(?:(?:the|my)\s+)?(?:website|site)\s+|^(?:the|my)\s+|\s+(?:website|site|homepage)$", re.I)
# Without "me" and "app", which are words: "open settings dot app".
SPOKEN_DOT_RE = re.compile(rf"\s+dot\s+({'|'.join(sorted(VALID_TLDS - {'me', 'app'}))})\b", re.I)
_MID_BROWSER = r"(?:\s+(?:in|on|using)\s+(?P<mid_browser>[^,.;]+?))?"
YOUTUBE_SEARCH_RE = re.compile(
    r"^(?:"
    rf"(?:open|go\s+to|navigate\s+to|visit|launch)\s+(?:https?://)?(?:www\.)?youtube(?:\.com)?{_MID_BROWSER}(?:\s*[,.;]?\s*(?:and|then))+\s+search(?:\s+(?:on\s+)?youtube)?\s+(?:for\s+)?|"
    r"search(?:\s+on)?\s+youtube(?:\.com)?\s+(?:for\s+)?|"
    r"youtube\s+search(?:\s+for)?\s+"
    r")(?P<query>.+)$",
    re.I,
)
GOOGLE_SEARCH_RE = re.compile(
    r"^(?:"
    rf"(?:open|go\s+to|navigate\s+to|visit|launch)\s+(?:https?://)?(?:www\.)?google(?:\.com)?{_MID_BROWSER}(?:\s*[,.;]?\s*(?:and|then))+\s+search(?:\s+(?:on\s+)?google)?\s+(?:for\s+)?|"
    r"search(?:\s+on)?\s+(?:google(?:\.com)?|the\s+web|online)\s+(?:for\s+)?|"
    r"google\s+search(?:\s+for)?\s+"
    r")(?P<query>.+)$",
    re.I,
)
GITHUB_SEARCH_RE = re.compile(
    r"^(?:"
    rf"(?:open|go\s+to|navigate\s+to|visit|launch)\s+(?:https?://)?(?:www\.)?github(?:\.com)?{_MID_BROWSER}(?:\s*[,.;]?\s*(?:and|then))+\s+search(?:\s+(?:on\s+)?github)?\s+(?:for\s+)?|"
    r"search(?:\s+on)?\s+github(?:\.com)?\s+(?:for\s+)?"
    r")(?P<query>.+)$",
    re.I,
)
SEARCH_FOLLOWUP_RE = re.compile(
    r"\b(?:and|then)\s+(?:click|open|play|select|press|scroll|type|download|copy|comment|subscribe)\b",
    re.I,
)
# arXiv is said like "archive", and the voice model writes it that way. The
# Internet Archive keeps its own name.
_ARXIV = (
    r"(?:(?:the\s+)?cornell(?:\s+university)?(?:['’]?s)?\s+)?(?:arxiv|ar\s?xiv|archive|archives)(?:(?:\.|\s+dot\s+)org)?"
    r"(?:\s+(?:from|by|at|of)\s+(?:the\s+)?cornell(?:\s+university)?)?"
)
_OPEN = r"(?:open(?:\s+up)?|go\s+to|navigate\s+to|visit|launch|pull\s+up|bring\s+up)"
_PAPERS = r"(?:(?:some|the|latest|recent|new|newest|research|best|good|a)\s+)*papers?\s+(?:on|about|for|regarding|(?<=research\spapers\s)in)\s+"
ARXIV_RE = re.compile(rf"^{_OPEN}\s+(?:the\s+)?{_ARXIV}(?:\s+for\s+(?:my\s+)?(?:research\s+)?papers?)?$", re.I)
ARXIV_SEARCH_RE = re.compile(
    rf"^(?:{_OPEN}\s+{_ARXIV}{_MID_BROWSER}(?:\s*[,.;]?\s*(?:and|then))+\s+(?:search|look|find)(?:\s+(?:it|there))?\s+(?:for\s+)?(?:{_PAPERS})?|"
    rf"search(?:\s+on|\s+in)?\s+{_ARXIV}\s+(?:for\s+)?(?:{_PAPERS})?|"
    rf"(?:search|find|look\s+up|look\s+for|show|get)(?:\s+me)?(?:\s+for)?\s+{_PAPERS}(?!(?:my|this|that|it|here|sale|finder|downloads|documents|slack|notion|zotero|mail|gmail|dropbox|"
    r"(?:the|a)\s+(?:\w+\s+)?(?:folder|drive|tab|window|browser|library|repo|inbox))\b))"
    rf"(?P<query>.+?)(?:\s+papers?)?(?:\s+(?:on|in|from)\s+{_ARXIV})?$",
    re.I,
)
ARXIV_ID_RE = re.compile(r"\barXiv:(\d{4}\.\d{4,5})")
_NTH = {"first": 0, "1st": 0, "top": 0, "second": 1, "2nd": 1, "third": 2, "3rd": 2, "fourth": 3, "4th": 3, "fifth": 4, "5th": 4, "sixth": 5, "6th": 5}
PAPER_PICK_RE = re.compile(
    rf"^(?:{_OPEN}|show(?:\s+me)?|read|click(?:\s+on)?)\s+(?:me\s+)?(?:the\s+|that\s+)?(?P<n>{'|'.join(_NTH)})\s+(?:paper|result|one|article)"
    r"(?:\s+(?:in|as)\s+(?:an?\s+)?html(?:\s+(?:form|format|version|page))?)?$",
    re.I,
)
# Only words given word for word. "Tweet about my launch" needs the planner to write them.
TWEET_RE = re.compile(
    rf"^(?:{_OPEN}\s+(?:twitter|x)(?:\s+dot\s+com|\.com)?(?:\s*[,.;]?\s*(?:and|then))+\s+)?"
    r"(?:(?:make|write|send|post|create|compose)\s+a\s+(?:new\s+)?(?:tweet|post\s+on\s+(?:twitter|x))(?:\s+(?:that\s+says|saying|that|with))?|"
    r"(?:tweet|post\s+on\s+(?:twitter|x))(?:\s+(?:that\s+says|that|saying|out))?)\s*[:,]?\s+(?P<text>.+)$",
    re.I | re.S,
)
NOT_VERBATIM_RE = re.compile(r"^(?:about|on|for|regarding|this|that|it|these|something|a|an|the|my|to|from|in|with|of)\b", re.I)
POST_IT_RE = re.compile(r"^(?:post|send|publish|tweet)\s+(?:it|this|that|(?:the|this|that)\s+(?:tweet|post))$", re.I)
TWEET_DRAFT_S = 180.0  # "post it" this soon after the words were filled in means that post
_IN_BROWSER = r"(?:\s+(?:in|on)\s+(?:my\s+|the\s+)?(?:arc|dia)(?:\s+browser)?)?"
_SPLIT_VIEW = r"split[\s-]+(?:tab|view|screen|window|pane)"
SPLIT_RE = re.compile(
    r"^(?:split\s+(?:the\s+|this\s+|my\s+)?(?:current\s+|browser\s+)?(?:window|screen|view|tab|page)s?|(?:open|make|create|add)\s+(?:up\s+)?a\s+(?:new\s+)?"
    + _SPLIT_VIEW + r")" + _IN_BROWSER + r"(?:\s+(?:in|into)\s+(?:half|two|2))?"
    r"(?:\s+(?:from|with|using|in|on)\s+the\s+(?:top\s+right\s+)?(?:corner\s+|add\s+|plus\s+)*(?:button|corner))?(?:\s*[,.;]?\s*(?:and|then|with))*\s+"
    r"(?:open(?:\s+up)?\s+)?(?P<target>.+?)(?:\s+(?:on|in|to)\s+(?:the\s+)?(?:right|other)(?:\s+(?:side|half|one))?|\s+next\s+to\s+it|\s+beside\s+it)?$",
    re.I,
)
# "open Excalidraw in a split view", "open Excalidraw beside this page"
BESIDE_RE = re.compile(
    r"^open\s+(?:up\s+)?(?P<target>.+?)\s+(?:(?:in|on|as)\s+(?:a\s+|the\s+)?(?:new\s+)?" + _SPLIT_VIEW + r"|(?:beside|next\s+to)\s+(?:this|it)(?:\s+(?:page|tab|paper|one))?|"
    r"side\s+by\s+side)$", re.I,
)
SPLIT_BROWSERS = {"dia", "arc"}  # open_beside uses their own split view
# Apps where cmd+n starts a new chat and Return sends it.
_CHAT_APP = r"(?P<app>(?:t3\s+code|claude|chatgpt)(?:\s+\(beta\))?)"
_NEW_CHAT = r"(?:open|start|create|make)\s+(?:up\s+)?a\s+new\s+(?:thread|chat|conversation)"
_AND = r"(?:\s*[,.;]?\s*(?:and|then))*[\s,]+"
_ASK = rf"(?:{_AND}(?:ask|type|say|write)(?:\s+it)?[\s,:]+(?P<text>.+))?$"
NEW_CHAT_RES = (
    re.compile(rf"^{_NEW_CHAT}\s+(?:in|on|with)\s+{_CHAT_APP}{_ASK}", re.I | re.S),
    re.compile(rf"^{_OPEN}\s+{_CHAT_APP}{_AND}{_NEW_CHAT}{_ASK}", re.I | re.S),
)
APP_OPEN_MS, NEW_CHAT_MS = 700, 500
# Projects people name without their owner.
MY_PRS_RE = re.compile(
    rf"^(?:{_OPEN}|show(?:\s+me)?|find|check|see)\s+(?:all\s+)?my\s+(?:(?:new|newest|latest|recent|open)\s+)*(?:prs|p\s?rs|pull\s+requests)\s+"
    r"(?:in|on|for|from|at)\s+(?:the\s+)?(?P<repo>\S+?)(?:\s+(?:repo|repository|project))?$",
    re.I,
)
REPOS = {"vllm": "vllm-project/vllm", "sglang": "sgl-project/sglang"}
NEW_WINDOW_MS = 500  # a browser needs this long before a page opens in its new window
EXPLICIT_SCHEME_RE = re.compile(r"^([a-z][a-z0-9+.-]*):", re.I)

STATIC_SHORTCUTS: list[tuple[re.Pattern[str], list[str]]] = [
    (re.compile(r"^select all(?: text)?$", re.I), ["cmd", "a"]),
    (re.compile(r"^redo(?: that| it)?$", re.I), ["cmd", "shift", "z"]),
    (re.compile(r"^(?:focus|select) (?:the )?address bar$", re.I), ["cmd", "l"]),
    (re.compile(r"^(?:go to |switch to )?(?:the )?next tab$", re.I), ["ctrl", "tab"]),
    (re.compile(r"^(?:go to |switch to )?(?:the )?previous tab$", re.I), ["ctrl", "shift", "tab"]),
    (re.compile(r"^(?:go to |switch to )?(?:the )?next (?:desktop|space)$", re.I), ["control", "right"]),
    (re.compile(r"^(?:go to |switch to )?(?:the )?previous (?:desktop|space)$", re.I), ["control", "left"]),
    (re.compile(r"^(?:switch|move) (?:one )?(?:desktop|space) right$", re.I), ["control", "right"]),
    (re.compile(r"^(?:switch|move) (?:one )?(?:desktop|space) left$", re.I), ["control", "left"]),
    (re.compile(r"^(?:open\s+(?:a\s+)?)?new\s+tab$", re.I), ["cmd", "t"]),
    (re.compile(r"^close\s+(?:this\s+|the\s+)?tab$", re.I), ["cmd", "w"]),
    (
        re.compile(r"^(?:reopen(?:\s+(?:the\s+)?(?:last\s+|closed\s+)?tab)?|bring\s+(?:it|that)\s+back|bring\s+back\s+(?:the\s+)?tab)$", re.I),
        ["cmd", "shift", "t"],
    ),
    (re.compile(r"^go\s+back$", re.I), ["cmd", "["]),
    (re.compile(r"^go\s+forward$", re.I), ["cmd", "]"]),
    (re.compile(r"^(?:open\s+)?find(?:\s+(?:on|in)\s+(?:the\s+)?page)?$", re.I), ["cmd", "f"]),
    (re.compile(r"^copy(?:\s+(?:that|this|it))?$", re.I), ["cmd", "c"]),
    (re.compile(r"^reset\s+(?:the\s+)?zoom$", re.I), ["cmd", "0"]),
    (re.compile(r"^undo(?:\s+(?:that|it))?$", re.I), ["cmd", "z"]),
    (re.compile(r"^(?:reload|refresh)(?:\s+(?:the\s+)?page)?$", re.I), ["cmd", "r"]),
]

BROWSER_SHORTCUTS = [
    (re.compile(r"^(?:scroll|go|jump) (?:all the way )?to (?:the )?top(?: of (?:the|this) page)?$", re.I), ["home"]),
    (re.compile(r"^(?:scroll|go|jump) (?:all the way )?to (?:the )?bottom(?: of (?:the|this) page)?$", re.I), ["end"]),
    (re.compile(r"^scroll (?:up (?:a|one) page|(?:a|one) page up)$", re.I), ["pageup"]),
    (re.compile(r"^scroll (?:down (?:a|one) page|(?:a|one) page down)$", re.I), ["pagedown"]),
    (re.compile(r"^go back (?:a|one) page$", re.I), ["cmd", "["]),
    (re.compile(r"^go forward (?:a|one) page$", re.I), ["cmd", "]"]),
    (re.compile(r"^(?:reopen|restore|open) (?:the )?(?:last |most recently )?closed tab$", re.I), ["cmd", "shift", "t"]),
    (re.compile(r"^open (?:a )?new browser tab$", re.I), ["cmd", "t"]),
    (re.compile(r"^(?:open up|create) (?:a )?new (?:browser )?tab$", re.I), ["cmd", "t"]),
    (re.compile(r"^switch (?:over )?to (?:the )?next (?:browser )?tab$", re.I), ["ctrl", "tab"]),
    (re.compile(r"^switch (?:over )?to (?:the )?previous (?:browser )?tab$", re.I), ["ctrl", "shift", "tab"]),
    (re.compile(r"^(?:go to |switch to )?(?:the )?tab (?:on|to) (?:the )?right$", re.I), ["ctrl", "tab"]),
    (re.compile(r"^(?:go to |switch to )?(?:the )?tab (?:on|to) (?:the )?left$", re.I), ["ctrl", "shift", "tab"]),
    (re.compile(r"^(?:focus|select|go to) (?:the )?(?:url|location|address) bar$", re.I), ["cmd", "l"]),
    (re.compile(r"^(?:reload|refresh) (?:this|the|(?:the )?current) (?:page|tab)$", re.I), ["cmd", "r"]),
    (re.compile(r"^find (?:on|in) (?:this|the current) page$", re.I), ["cmd", "f"]),
    (re.compile(r"^(?:open |create )?(?:a )?new (?:browser )?window$", re.I), ["cmd", "n"]),
]
# Cmd-9 selects the last tab in some browsers, regardless of position.
for index, (number, ordinal) in enumerate(zip(
    "one two three four five six seven eight".split(),
    "first second third fourth fifth sixth seventh eighth".split(),
), start=1):
    BROWSER_SHORTCUTS.append((
        re.compile(rf"^(?:go to|switch (?:over )?to|select) (?:the )?(?:tab (?:number )?(?:{number}|{index})|{ordinal} tab)$", re.I),
        ["cmd", str(index)],
    ))


def _shortcut_keys(norm: str, app: str) -> list[str] | None:
    for pattern, keys in STATIC_SHORTCUTS:
        if pattern.match(norm):
            return keys
    if is_browser_app(app):
        for pattern, keys in BROWSER_SHORTCUTS:
            if pattern.match(norm):
                return keys
    return None


ZOOM_IN_RE = re.compile(
    r"^(?:zoom\s+in|(?:make\s+(?:the\s+)?)?(?:font|text)\s+bigger|bigger\s+(?:font|text)|increase\s+(?:font|text)(?:\s+size)?)$",
    re.I,
)
# "zoom in on this paper": one step is hard to see, so it takes three.
ZOOM_PAGE_RE = re.compile(
    r"^zoom\s+in(?:\s+on|to)\s+(?:this|the|that)\s+(?:research\s+)?"
    r"(?:paper|page|pdf|article|document|website|site|text)$",
    re.I,
)
ZOOM_PAGE_STEPS = 3
ZOOM_OUT_RE = re.compile(
    r"^(?:zoom\s+out|(?:make\s+(?:the\s+)?)?(?:font|text)\s+smaller|smaller\s+(?:font|text)|decrease\s+(?:font|text)(?:\s+size)?)$",
    re.I,
)

TILE_PATTERNS: list[tuple[re.Pattern[str], str]] = [
    (re.compile(r"^(?:(?:snap|tile|move|put)\s+(?:to\s+|on\s+)?(?:the\s+)?)?left\s+half$|^tile\s+left$|^snap\s+left$", re.I), "left"),
    (re.compile(r"^(?:(?:snap|tile|move|put)\s+(?:to\s+|on\s+)?(?:the\s+)?)?right\s+half$|^tile\s+right$|^snap\s+right$", re.I), "right"),
    (re.compile(r"^(?:maximize(?:\s+(?:this\s+|the\s+)?window)?|tile\s+max)$", re.I), "max"),
    (
        re.compile(
            r"^(?:move\s+(?:(?:this\s+|the\s+)?window\s+)?to\s+(?:this|the\s+main|main|primary)\s+screen|tile\s+main)$",
            re.I,
        ),
        "main",
    ),
]


@dataclass
class FastPathResult:
    kind: str  # "command" | "resume" | "preference"
    commands: list[Command] = field(default_factory=list)
    meta: dict[str, Any] = field(default_factory=dict)


def strip_utterance(text: str) -> str:
    s = POLITE_PREFIX_RE.sub("", text.strip())
    s = POLITE_SUFFIX_RE.sub("", s)
    return " ".join(s.split())


def is_visual_guidance(text: str) -> bool:
    norm = strip_utterance(text)
    # A correction invalidates a local match but still cannot authorize a click.
    original = re.split(r"\s*,?\s+actually\b", norm, maxsplit=1, flags=re.I)[0]
    return bool(SHOW_CONTROL_RE.fullmatch(original) or VISUAL_GUIDANCE_RE.match(norm))


def scroll_text(norm: str) -> str:
    """`norm` without leading fillers. For scroll and repeat matching only."""
    return strip_utterance(SCROLL_FILLER_RE.sub("", norm))


def parse_scroll(norm: str) -> tuple[str, int] | None:
    """(direction or "", pixels) for a spoken scroll. A bare "scroll" is None."""
    m = SCROLL_RE.match(scroll_text(norm))
    if not m:
        return None
    large = (m["large"] or "").lower()
    direction = (m["dir"] or "").lower()
    if not direction and large.startswith("way"):
        direction = large.split()[-1]  # "scroll way up"
    if not (direction or m["more"] or m["verb"].lower() != "scroll"):
        return None
    return direction, 160 if m["small"] else 720 if large else 360


def _press_cmd(keys: list[str], *, app: str = "") -> Command:
    return Command("press", {"keys": list(keys)}, raw=f"press {'+'.join(keys)}", app=app)


def _scroll_cmd(x: int, y: int, dy: int, *, app: str = "") -> Command:
    return Command(
        "scroll", {"x": x, "y": y, "dx": 0, "dy": dy}, raw=f"scroll {x} {y} 0 {dy}", app=app, anchor="window"
    )


def arxiv_search_url(query: str) -> str | None:
    """Most relevant first. Two or three words are one name ("always-on agents"):
    without quotes arXiv finds every paper that has each word somewhere."""
    words = query.split()
    q = f'"{query}"' if 2 <= len(words) <= 3 and '"' not in query else query
    return validate_url(f"https://arxiv.org/search/?query={quote_plus(q)}&searchtype=all&order=")


def paper_pick(text: str) -> int | None:
    """Which result "open the second paper" means, counted from 0."""
    m = PAPER_PICK_RE.match(strip_utterance(text or ""))
    return _NTH[m["n"].lower()] if m else None


def tweet_text(norm: str) -> str | None:
    m = TWEET_RE.match(norm)
    if not m:
        return None
    text = m["text"].strip().strip("\"“”").strip()
    if not text or NOT_VERBATIM_RE.match(text) or len(text.split()) < 2:
        return None
    return text[0].upper() + text[1:]


def new_chat(norm: str) -> tuple[str, str] | None:
    """The app, and the words to ask there ("" for none). None when the planner has to write them."""
    m = next((m for r in NEW_CHAT_RES if (m := r.match(norm))), None)
    if not m:
        return None
    text = (m["text"] or "").strip().strip("\"“”").strip()
    return None if NOT_VERBATIM_RE.match(text) else (m["app"], text[:1].upper() + text[1:])


def my_prs_url(norm: str) -> str | None:
    m = MY_PRS_RE.match(norm)
    repo = REPOS.get(m["repo"].lower()) if m else None
    return f"https://github.com/{repo}/pulls/@me" if repo else None


def open_url_command(url: str, browser: str | None = None) -> Command:
    args = {"url": url, **({"app": browser} if browser else {})}
    return Command("open_url", args, raw=f'open_url "{url}"' + (f' "{browser}"' if browser else ""), app=browser or "")


class FastPath:
    """Stateful Tier 0 local fast-path for one session."""

    def __init__(self, *, clock: Callable[[], float] | None = None):
        self._clock = clock or time.monotonic
        # (monotonic_ts, kind: "scroll"|"zoom"|"font", params: dict)
        self.last_repeatable: tuple[float, str, dict[str, Any]] | None = None
        # normalized trigger -> meaning
        self.preferences: dict[str, str] = {}
        self._preferences_cache: (
            tuple[
                tuple[tuple[str, str], ...],
                re.Pattern[str] | None,
                dict[str, str],
                tuple[tuple[re.Pattern[str], str], ...],
            ]
            | None
        ) = None
        # user custom vocabulary: spoken phrase -> replacement
        self.custom_words: dict[str, str] = {}
        self._custom_words_cache: tuple[tuple[tuple[str, str], ...], re.Pattern[str] | None, dict[str, str]] | None = None
        self._tweet_t: float | None = None  # when the words of a post were filled in

    def set_custom_words(self, words: dict[str, str]) -> dict[str, str]:
        """Store sanitized custom vocabulary replacements (max 50 entries, non-empty keys <= 80 chars, values <= 80 chars)."""
        cleaned: dict[str, str] = {}
        for raw_k, raw_v in words.items():
            if not isinstance(raw_k, str) or not isinstance(raw_v, str):
                continue
            k = raw_k.strip()
            v = raw_v.strip()
            if not k or len(k) > CUSTOM_WORD_MAX_LEN or len(v) > CUSTOM_WORD_MAX_LEN:
                continue
            cleaned[k] = v
            if len(cleaned) >= CUSTOM_WORDS_MAX:
                break
        self.custom_words = cleaned
        self._custom_words_cache = None
        return dict(cleaned)

    def apply_custom_words(self, text: str) -> str:
        """Apply custom word replacements (longest-key-first, case-insensitive, word-boundary safe)."""
        if not text or not self.custom_words:
            return text
        items = tuple(self.custom_words.items())
        if self._custom_words_cache is None or self._custom_words_cache[0] != items:
            lookup: dict[str, str] = {}
            for raw_k, raw_v in items:
                if not isinstance(raw_k, str) or not isinstance(raw_v, str):
                    continue
                k = raw_k.strip()
                v = raw_v.strip()
                if not k or len(k) > CUSTOM_WORD_MAX_LEN or len(v) > CUSTOM_WORD_MAX_LEN:
                    continue
                lookup[k.lower()] = v
                if len(lookup) >= CUSTOM_WORDS_MAX:
                    break
            if not lookup:
                self._custom_words_cache = (items, None, {})
                return text
            alts = "|".join(re.escape(k) for k in sorted(lookup, key=len, reverse=True))
            pattern = re.compile(rf"(?<!\w)(?:{alts})(?!\w)", re.I)
            self._custom_words_cache = (items, pattern, lookup)
        _, pattern, lookup = self._custom_words_cache
        if pattern is None:
            return text
        return pattern.sub(lambda m: lookup[m.group(0).lower()], text)

    def has_negation(self, text: str) -> bool:
        return bool(NEGATION_RE.search(text or ""))

    def is_preference(self, text: str) -> bool:
        return bool(PREFERENCE_RE.match((text or "").strip()))

    def is_resume(self, text: str) -> bool:
        norm = strip_utterance(text or "")
        return bool(RESUME_RE.match(norm))

    def _build_preferences_cache(
        self, items: tuple[tuple[str, str], ...]
    ) -> tuple[
        tuple[tuple[str, str], ...],
        re.Pattern[str] | None,
        dict[str, str],
        tuple[tuple[re.Pattern[str], str], ...],
    ]:
        can_combine = all(trigger.isascii() and meaning.isascii() for trigger, meaning in items)
        lowers = [trigger.lower() for trigger, _ in items] if can_combine else []
        word_lists: list[list[str]] = []
        if can_combine:
            for low in lowers:
                if not low or not (low[0].isalnum() or low[0] == "_") or not (low[-1].isalnum() or low[-1] == "_"):
                    can_combine = False
                    break
                word_lists.append(re.findall(r"\w+", low))

        if can_combine and len(set(lowers)) != len(lowers):
            can_combine = False

        if can_combine and len(lowers) > 1 and any(len(wl) > 1 for wl in word_lists):
            # Check for proper prefix/suffix word overlap or substring inclusion across multi-word triggers.
            prefixes: set[tuple[str, ...]] = set()
            suffixes: set[tuple[str, ...]] = set()
            for wl in word_lists:
                for k in range(1, len(wl)):
                    prefixes.add(tuple(wl[:k]))
                    suffixes.add(tuple(wl[-k:]))
            if prefixes & suffixes:
                can_combine = False
            else:
                sorted_lows = sorted(lowers, key=len)
                for i, short in enumerate(sorted_lows):
                    for longer in sorted_lows[i + 1 :]:
                        if short in longer:
                            can_combine = False
                            break
                    if not can_combine:
                        break

        if can_combine:
            trigger_words = {w for wl in word_lists for w in wl}
            alts = "|".join(re.escape(trigger) for trigger, _ in items)
            combined = re.compile(rf"(?<!\w)(?:{alts})(?!\w)", re.I)
            # Ensure no replacement text can match or combine with neighboring words to complete another trigger.
            if any(
                combined.search(meaning) or bool(trigger_words.intersection(re.findall(r"\w+", meaning.lower())))
                for _, meaning in items
            ):
                can_combine = False
            else:
                lookup = {trigger.lower(): meaning for trigger, meaning in items}
                return (items, combined, lookup, ())

        compiled = tuple(
            (re.compile(rf"(?<!\w){re.escape(trigger)}(?!\w)", re.I), meaning)
            for trigger, meaning in items
        )
        return (items, None, {}, compiled)

    def apply_preferences(self, text: str) -> str:
        """Apply live session preference rules without rewriting a rule definition itself."""
        if not self.preferences or self.is_preference(text):
            return text
        items = tuple(self.preferences.items())
        if self._preferences_cache is None or self._preferences_cache[0] != items:
            self._preferences_cache = self._build_preferences_cache(items)
        _, combined, lookup, compiled = self._preferences_cache
        if combined is not None:
            def _replace(m: re.Match[str]) -> str:
                matched = m.group(0)
                if matched.isascii():
                    return lookup[matched.lower()]
                for trigger, meaning in items:
                    if re.fullmatch(re.escape(trigger), matched, re.I):
                        return meaning
                return matched

            return combined.sub(_replace, text)
        out = text
        for pattern, meaning in compiled:
            out = pattern.sub(lambda _, m=meaning: m, out)  # as written: a backslash is no regex escape
        return out

    def preference_instructions(self) -> list[str]:
        return [
            f"User preference: whenever the user says {trigger!r}, mean {meaning!r}."
            for trigger, meaning in self.preferences.items()
        ]

    def extract_click_target(self, text: str) -> str | None:
        if not text or self.has_negation(text):
            return None
        norm = strip_utterance(text)
        m = CLICK_TARGET_RE.match(norm)
        if not m:
            return None
        target = m.group(1).strip().strip("\"'“”")
        return target or None

    def extract_annotation_target(self, text: str) -> tuple[str, str] | None:
        if self.has_negation(text):
            return None
        norm = strip_utterance(text)
        for verb, pattern in ANNOTATION_TARGETS:
            match = pattern.fullmatch(norm)
            if match:
                target = match[1].strip().strip("\"'“”")
                if target and not re.search(r"\b(?:and|then|while|after|before|this|that|it|there|here)\b", target, re.I):
                    return verb, target
        return None

    def extract_circle_target(self, text: str) -> str | None:
        annotation = self.extract_annotation_target(text)
        return annotation[1] if annotation and annotation[0] == "circle" else None

    def is_shortcut_like(self, text: str, *, has_paused_task: bool = False, app: str = "") -> bool:
        """True if `text` matches any non-AX Tier 0 pattern (without mutating state)."""
        if not text or self.has_negation(text):
            return False
        if self.is_preference(text):
            return True
        norm = strip_utterance(text)
        if not norm:
            return False
        if has_paused_task and RESUME_RE.match(norm):
            return True
        if spoken_return(norm, app):
            return True
        if self._has_active_repeatable():
            repeat = scroll_text(norm)
            if REPEAT_MORE_RE.match(repeat) or REPEAT_LESS_RE.match(repeat):
                return True
        if parse_scroll(norm) is not None or ZOOM_IN_RE.match(norm) or ZOOM_OUT_RE.match(norm):
            return True
        if _shortcut_keys(norm, app):
            return True
        if any(p.match(norm) for p, _ in TILE_PATTERNS):
            return True
        if paper_pick(norm) is not None or tweet_text(norm) or self._posts_draft(norm) or self._parse_split(norm):
            return True
        if new_chat(norm) or my_prs_url(norm):
            return True
        if self._parse_open_url(norm) is not None:
            return True
        if self._parse_open_app(norm) is not None:
            return True
        return False

    def _posts_draft(self, norm: str) -> bool:
        return self._tweet_t is not None and self._clock() - self._tweet_t <= TWEET_DRAFT_S and bool(POST_IT_RE.match(norm))

    def _parse_split(self, norm: str) -> tuple[str, str | None] | None:
        """The site "split the window and open Excalidraw" puts beside this one."""
        said = self._strip_nav_leadin(norm)
        m = SPLIT_RE.match(said) or BESIDE_RE.match(said)
        return self._parse_open_url(f"open {m['target']}") if m else None

    def _has_active_repeatable(self) -> bool:
        if self.last_repeatable is None:
            return False
        ts, _, _ = self.last_repeatable
        return (self._clock() - ts) <= REPEAT_WINDOW_S

    def _last_scroll_direction(self) -> str:
        if self._has_active_repeatable():
            _, kind, params = self.last_repeatable  # type: ignore[misc]
            if kind == "scroll" and int(params["dy"]) < 0:
                return "up"
        return "down"

    def _strip_nav_leadin(self, norm: str) -> str:
        s = norm
        while True:
            nxt = strip_utterance(NAV_LEADIN_RE.sub("", s))
            if nxt == s:
                return s
            s = nxt

    def _norm_alias(self, text: str) -> str:
        return " ".join(re.sub(r",+", " ", text.strip().strip("\"'“”")).lower().split())

    def _resolve_browser_alias(self, text: str) -> str | None:
        raw = self._norm_alias(text)
        if not raw:
            return None
        if raw in BROWSER_ALIASES:
            return BROWSER_ALIASES[raw]
        stripped = APP_SUFFIX_RE.sub("", raw).strip()
        if stripped in BROWSER_ALIASES:
            return BROWSER_ALIASES[stripped]
        if stripped.startswith(("the ", "my ")):
            inner = stripped.partition(" ")[2].strip()
            if inner in BROWSER_ALIASES:
                return BROWSER_ALIASES[inner]
        return None

    def _extract_browser_suffix(self, text: str) -> tuple[str, str | None]:
        m = IN_BROWSER_RE.match(text)
        if not m:
            return text, None
        browser = self._resolve_browser_alias(m.group("browser"))
        if browser is None:
            return text, None
        return m.group("head").strip(), browser

    def browser_navigation(self, text: str) -> Command | None:
        """Resolve a named browser and a known site or explicit URL before planning."""
        norm = self._strip_nav_leadin(strip_utterance(text))
        if self.has_negation(norm):
            return None
        browser = None
        if chain := re.fullmatch(
            r"(?:open|launch)\s+(.+?)[,;]?\s+(?:and(?:\s+then)?|then)\s+(.+)", norm, re.I,
        ):
            browser = self._resolve_browser_alias(chain[1])
            if browser is None:
                return None
            norm = chain[2]
        if not re.match(r"^(?:go\s+to|navigate\s+to|visit)\s+", norm, re.I):
            return None
        destination = self._parse_open_url(norm)
        if destination is None:
            return None
        url, requested_browser = destination
        if browser and requested_browser and browser != requested_browser:
            return None
        return open_url_command(url, browser or requested_browser)

    def _parse_open_url(self, norm: str) -> tuple[str, str | None] | None:
        s = self._strip_nav_leadin(SITE_LEADIN_RE.sub("", self._strip_nav_leadin(norm)))
        s = SITE_VERB_RE.sub("open ", s)
        if not s:
            return None
        head, browser = self._extract_browser_suffix(s)

        # 1. Direct web-search URLs (arXiv, YouTube, Google/web, GitHub)
        if ARXIV_RE.match(head):
            return "https://arxiv.org", browser
        if m := ARXIV_SEARCH_RE.match(head):
            query = m["query"].strip().strip("\"'“”")
            if not query or SEARCH_FOLLOWUP_RE.search(query):
                return None
            if m["mid_browser"]:
                browser = browser or self._resolve_browser_alias(m["mid_browser"])
                if browser is None:
                    return None
            url = arxiv_search_url(query)
            return (url, browser) if url is not None else None
        for pattern, template in (
            (YOUTUBE_SEARCH_RE, "https://www.youtube.com/results?search_query={}"),
            (GOOGLE_SEARCH_RE, "https://www.google.com/search?q={}"),
            (GITHUB_SEARCH_RE, "https://github.com/search?q={}"),
        ):
            m = pattern.match(head)
            if m:
                mid_browser = m.groupdict().get("mid_browser")
                resolved_browser = browser
                if mid_browser:
                    resolved_mid = self._resolve_browser_alias(mid_browser)
                    if resolved_mid is None:
                        continue
                    resolved_browser = resolved_browser or resolved_mid
                query = m.group("query").strip().strip("\"'“”")
                if not query or SEARCH_FOLLOWUP_RE.search(query):
                    return None
                url = validate_url(template.format(quote_plus(query)))
                return (url, resolved_browser) if url is not None else None

        # 2. Direct URL / domain navigation (and generic well-known sites)
        if browser is None:
            head, browser = self._extract_browser_suffix(SITE_TAIL_RE.sub("", s))
        m = OPEN_URL_VERB_RE.match(SITE_TAIL_RE.sub("", head))
        if not m:
            return None
        target = SITE_NOUN_RE.sub("", m.group("target").strip().strip("\"'“”"))
        target = re.sub(r"^you\s+tube\b", "youtube", SPOKEN_DOT_RE.sub(r".\1", target), flags=re.I)
        if re.match(r"^[\w.-]+\.[a-z]{2,}\s+slash\s+", target, re.I):
            target = re.sub(r"\s+slash\s+", "/", target, flags=re.I)
        if not target:
            return None
        low_target = " ".join(target.lower().split())
        if low_target in WELL_KNOWN_SITES:
            return WELL_KNOWN_SITES[low_target], browser
        if any(ch.isspace() for ch in target):
            return None

        m_scheme = EXPLICIT_SCHEME_RE.match(target)
        if m_scheme:
            if m_scheme.group(1).lower() not in {"http", "https"}:
                return None
            url = validate_url(target)
            return (url, browser) if url is not None else None

        if target.lower().startswith("www."):
            url = validate_url("https://" + target)
            return (url, browser) if url is not None else None

        # Bare domain with optional :port and /path?query#fragment: require a real TLD
        # so prose like "version 2.0" or "dr. smith" is never treated as a URL.
        candidate = "https://" + target
        url = validate_url(candidate)
        if url is None:
            return None
        host = (urlsplit(url).hostname or "").lower()
        if "." not in host:
            return None
        tld = host.rsplit(".", 1)[-1]
        if tld not in VALID_TLDS:
            return None
        return url, browser

    def app_navigation(self, text: str, *, spoken: bool) -> Command | None:
        """Route a complete, recognized app request to the native launcher."""
        norm = strip_utterance(text)
        if self.has_negation(norm):
            return None
        name = self._parse_open_app(norm, known_only=True, spoken=spoken)
        if name is None:
            return None
        return Command("open_app", {"app": name}, raw=f'open_app "{name}"', app=name)

    def _parse_open_app(self, norm: str, *, known_only: bool = False, spoken: bool = False) -> str | None:
        s = self._strip_nav_leadin(norm)
        opening = OPEN_APP_RE.match(s)
        match = opening or GO_TO_APP_RE.match(s)
        if match is None:
            return None
        raw = match[1].strip().strip("\"'“”")
        candidate = APP_SUFFIX_RE.sub("", raw).strip()
        # "Open a Chrome browser" is a launch, while "open a Chrome
        # window" and "open a browser" need more than activating an app.
        if opening and raw.casefold().endswith(" browser"):
            browser = self._norm_alias(candidate)
            if browser.startswith(("a ", "an ")) and (name := BROWSER_ALIASES.get(browser.partition(" ")[2])):
                return name
        for label in (raw, candidate):
            raw_key = self._norm_alias(label)
            key = re.sub(r"^(?:the|my)\s+", "", raw_key)
            if app := APP_ALIASES.get(raw_key) or APP_ALIASES.get(key):
                return app
            if spoken and key in SPOKEN_APP_ALIASES:
                return SPOKEN_APP_ALIASES[key]

        if known_only or opening is None or not candidate:
            return None
        if APP_SUFFIX_RE.search(raw) and re.match(r"^(?:the|my)\s+", candidate, re.I):
            candidate = re.sub(r"^(?:the|my)\s+", "", candidate, count=1, flags=re.I).strip()
            if not candidate or APP_CONNECTOR_RE.search(candidate):
                return None

        if re.search(r"\btab\b", candidate, re.I) and not APP_SUFFIX_RE.search(raw):
            return None
        if OPEN_DETERMINER_RE.match(candidate):
            return None
        if URL_OR_SENTENCE_RE.search(candidate):
            return None
        if len(candidate.split()) > 4:
            return None
        return validate_app_name(candidate)

    def match(
        self,
        text: str,
        *,
        app: str = "",
        center: tuple[int, int] = (640, 400),
        live_active: bool = False,
        has_paused_task: bool = False,
    ) -> FastPathResult | None:
        """Match non-AX Tier 0 intents (shortcuts, tiling, micro-repeat, resume,
        live preference rule, and safe `open_app`)."""
        if live_active or not text or not text.strip():
            return None
        if self.has_negation(text):
            return None

        # 1. Live preference rule: "whenever I say X, mean Y"
        m_pref = PREFERENCE_RE.match(text.strip())
        if m_pref:
            trigger = " ".join(m_pref.group(1).strip().lower().split())
            meaning = " ".join(m_pref.group(2).strip().split())
            if trigger and meaning:
                self.preferences[trigger] = meaning
                return FastPathResult(
                    kind="preference",
                    meta={
                        "trigger": trigger,
                        "meaning": meaning,
                        "instruction": f"User preference: whenever the user says {trigger!r}, mean {meaning!r}.",
                    },
                )
            return None

        norm = strip_utterance(text)
        if not norm:
            return None

        # 2. 1-slot task resume (only when a paused task actually exists)
        if has_paused_task and RESUME_RE.match(norm):
            return FastPathResult(kind="resume")

        now = self._clock()
        cx, cy = center

        # 3. Micro-repeat steering (60 s memory)
        if self._has_active_repeatable():
            _, rkind, rparams = self.last_repeatable  # type: ignore[misc]
            repeat = scroll_text(norm)
            m_more = REPEAT_MORE_RE.match(repeat)
            m_less = REPEAT_LESS_RE.match(repeat)
            if m_more or m_less:
                reverse = bool(m_less)
                small = bool((m_more and m_more.group(1)) or (m_less and m_less.group(1)))
                if rkind == "scroll":
                    base_dy = int(rparams["dy"])
                    sign = -1 if base_dy < 0 else 1
                    if reverse:
                        sign = -sign
                    mag = 160 if small else abs(base_dy)
                    dy = sign * mag
                    self.last_repeatable = (now, "scroll", {"dy": dy})
                    return FastPathResult(
                        kind="command",
                        commands=[_scroll_cmd(cx, cy, dy, app=app)],
                        meta={"rule": "micro_repeat", "action": "scroll", "reverse": reverse},
                    )
                if rkind in {"zoom", "font"}:
                    direction = int(rparams["dir"])
                    if reverse:
                        direction = -direction
                    keys = ["cmd", "="] if direction > 0 else ["cmd", "-"]
                    self.last_repeatable = (now, rkind, {"dir": direction})
                    return FastPathResult(
                        kind="command",
                        commands=[_press_cmd(keys, app=app)],
                        meta={"rule": "micro_repeat", "action": rkind, "reverse": reverse},
                    )

        # 4. Scroll shortcut
        scroll = parse_scroll(norm)
        if scroll is not None:
            direction, amount = scroll
            direction = direction or self._last_scroll_direction()
            dy = amount if direction == "down" else -amount
            self.last_repeatable = (now, "scroll", {"dy": dy})
            return FastPathResult(
                kind="command",
                commands=[_scroll_cmd(cx, cy, dy, app=app)],
                meta={"rule": "shortcut", "action": f"scroll_{direction}"},
            )

        # 5. Zoom / font size shortcuts
        if ZOOM_PAGE_RE.match(norm):
            self.last_repeatable = (now, "zoom", {"dir": 1})
            return FastPathResult(
                kind="command",
                commands=[_press_cmd(["cmd", "="], app=app) for _ in range(ZOOM_PAGE_STEPS)],
                meta={"rule": "shortcut", "action": "zoom_in"},
            )
        if ZOOM_IN_RE.match(norm):
            rkind = "zoom" if "zoom" in norm.lower() else "font"
            self.last_repeatable = (now, rkind, {"dir": 1})
            return FastPathResult(
                kind="command",
                commands=[_press_cmd(["cmd", "="], app=app)],
                meta={"rule": "shortcut", "action": f"{rkind}_in"},
            )
        if ZOOM_OUT_RE.match(norm):
            rkind = "zoom" if "zoom" in norm.lower() else "font"
            self.last_repeatable = (now, rkind, {"dir": -1})
            return FastPathResult(
                kind="command",
                commands=[_press_cmd(["cmd", "-"], app=app)],
                meta={"rule": "shortcut", "action": f"{rkind}_out"},
            )

        # 6. Static essential shortcuts
        if keys := _shortcut_keys(norm, app):
            return FastPathResult(
                kind="command",
                commands=[_press_cmd(keys, app=app)],
                meta={"rule": "shortcut", "keys": keys},
            )

        if spoken_return(norm, app):
            return FastPathResult(kind="command", commands=[_press_cmd(["return"], app=app)], meta={"rule": "shortcut", "keys": ["return"]})

        # 7. Window tiling
        for pattern, pos in TILE_PATTERNS:
            if pattern.match(norm):
                return FastPathResult(
                    kind="command",
                    commands=[Command("tile", {"position": pos}, raw=f"tile {pos}", app=app)],
                    meta={"rule": "tile", "position": pos},
                )

        # 8. A post on X, filled in and left for the user to send
        if self._posts_draft(norm):
            self._tweet_t = None
            return FastPathResult(kind="command", commands=[_press_cmd(["cmd", "return"], app=app)], meta={"rule": "post_draft"})
        if text_of_post := tweet_text(norm):
            url = validate_url("https://x.com/intent/post?text=" + quote(text_of_post, safe=""))
            if url is not None:
                self._tweet_t = now
                return FastPathResult(kind="command", commands=[open_url_command(url)], meta={"rule": "tweet", "url": url})

        # 9. This window on the left, a site in a new one on the right
        if beside := self._parse_split(norm):
            url, browser = beside
            here = (app or "").strip().lower()
            if here in SPLIT_BROWSERS and (browser or here).lower() == here:
                return FastPathResult(kind="command", commands=[Command("open_beside", {"url": url}, raw=f'open_beside "{url}"')], meta={"rule": "split", "url": url})
            new_window = [_press_cmd(["cmd", "n"], app=app)] if is_browser_app(app) and browser in (None, app) else []
            pause = Command("wait", {"ms": NEW_WINDOW_MS}, raw=f"wait {NEW_WINDOW_MS}")
            return FastPathResult(
                kind="command",
                commands=[
                    Command("tile", {"position": "left"}, raw="tile left", app=app), *new_window, pause,
                    open_url_command(url, browser), pause, Command("tile", {"position": "right"}, raw="tile right"),
                ],
                meta={"rule": "split", "url": url},
            )

        # 10. A new thread in an AI app, and your own pull requests in a known project
        if chat := new_chat(norm):
            name, ask = chat
            commands = [
                Command("open_app", {"app": name}, raw=f'open_app "{name}"', app=name),
                Command("wait", {"ms": APP_OPEN_MS}, raw=f"wait {APP_OPEN_MS}"), _press_cmd(["cmd", "n"], app=name),
            ]
            if ask:
                commands += [
                    Command("wait", {"ms": NEW_CHAT_MS}, raw=f"wait {NEW_CHAT_MS}"),
                    Command("type", {"text": ask}, raw=f"type {json.dumps(ask, ensure_ascii=False)}", app=name), _press_cmd(["return"], app=name),
                ]
            return FastPathResult(kind="command", commands=commands, meta={"rule": "new_chat", "app": name})
        if prs := my_prs_url(norm):
            return FastPathResult(kind="command", commands=[open_url_command(prs)], meta={"rule": "open_url", "url": prs})

        # 11. Instant Tier 0 URL & web search (`open_url`)
        parsed_url = self._parse_open_url(norm)
        if parsed_url is not None:
            url, browser = parsed_url
            return FastPathResult(
                kind="command",
                commands=[open_url_command(url, browser)],
                meta={"rule": "open_url", "url": url, **({"app": browser} if browser else {})},
            )

        # 12. Safe open_app
        # A bare name in a browser may be a site. Leave ambiguous destinations to the planner.
        browser_open = (is_browser_app(app) and re.match(r"^open\s+", self._strip_nav_leadin(norm), re.I)
                        and not APP_SUFFIX_RE.search(norm))
        app_name = self._parse_open_app(norm, known_only=bool(browser_open))
        if app_name is not None:
            return FastPathResult(
                kind="command",
                commands=[Command("open_app", {"app": app_name}, raw=f'open_app "{app_name}"', app=app_name)],
                meta={"rule": "open_app", "app": app_name},
            )

        return None

    def match_click(
        self,
        text: str,
        ax_result: dict[str, Any] | list[dict[str, Any]] | None,
        *,
        app: str = "",
        live_active: bool = False,
    ) -> FastPathResult | None:
        """Strict `match_exact` direct voice -> AX click (Tier 0)."""
        if live_active or ax_result is None or not text or self.has_negation(text):
            return None
        target = self.extract_click_target(text)
        if not target:
            return None
        cmd = exact_click_command(target, ax_result, app=app)
        if cmd is None:
            stripped = ROLE_SUFFIX_RE.sub("", target).strip()
            if stripped and stripped != target:
                cmd = exact_click_command(stripped, ax_result, app=app)
        if cmd is None:
            return None
        return FastPathResult(
            kind="command",
            commands=[cmd],
            meta={"rule": "ax_exact", "target_label": cmd.target_label, "role": cmd.role},
        )
