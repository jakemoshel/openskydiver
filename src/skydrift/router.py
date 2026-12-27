"""One-button utterance router: bystander filter (`addressed_to_agent`),
4-way intent routing (`dictate | shortcut | ax_click | vision_cua`), and
dictation filler/self-correction cleanup.
"""
from __future__ import annotations

import asyncio
import re
from dataclasses import dataclass

from .decide import base as dq
from .task_context import is_followup
from .decide.base import Decider
from .fastpath import WAKE_ADDRESS, FastPath, is_visual_guidance, strip_utterance
from .safety.request import ABOUT_THE_BOX_RE, is_ai_chat_app, message_for_here

# Explicit imperatives, commands, wake words, or direct computer actions.
IMPERATIVE_RE = re.compile(
    rf"^\s*(?:{WAKE_ADDRESS}|"
    r"please|can\s+you|could\s+you|would\s+you|help\s+me|don['’]?t|do\s+not|stop|cancel|"
    r"click|press|tap|focus|double\s*click|right\s*click|hover|move|drag|"
    r"scroll|open|launch|switch\s+to|close|reopen|bring\s+(?:it|that)\s+back|"
    r"new\s+tab|go\s+to|go\s+back|go\s+forward|navigate\s+to|visit|browse\s+to|"
    r"find|copy|paste|undo|redo|reload|refresh|"
    r"zoom|make\s+(?:the\s+)?(?:font|text)|font\s+(?:bigger|smaller)|"
    r"left\s+half|right\s+half|maximize|tile|snap|type|write|search|show|hide|"
    r"resume|continue|whenever\s+i\s+say|more|a\s+little\s+more|a\s+bit\s+more|"
    r"less|a\s+little\s+less|a\s+bit\s+less|too\s+much|again|keep\s+going|"
    r"read|summarize|explain|check|look\s+at|play|pause|delete|remove|send|submit|save|select|"
    r"(?:(?:write|leave|add|post)\s+(?:a\s+)?)?comment|reply|highlight|merge|approve|box|circle|label|"
    r"add|change|insert|attach|create|replace|rename|draw|sketch|make\s+(?:it|this|that|them|the|my)|"
    r"(?:give|tell)\s+me|i\s+(?:want|need)\s+you\s+to)\b",
    re.I,
)

QUESTION_START_RE = re.compile(
    r"^\s*(?:what|where|who|why|how|which|when|is\s+this|is\s+there|are\s+there|"
    r"does\s+this|do\s+i|can\s+this|tell\s+me)\b",
    re.I,
)

BYSTANDER_GREETING_RE = re.compile(
    r"^\s*(?:hey\s+guys|hi\s+guys|what'?s\s+up\s+(?:guys|everyone|chat|y'?all))\b",
    re.I,
)

BYSTANDER_RE = re.compile(
    r"(?:^\s*(?:hey\s+guys|hi\s+guys|what'?s\s+up\s+(?:guys|everyone|chat|y'?all)|"
    r"welcome\s+back|haha+|hehe+|lol|lmao|oh\s+(?:wow|man|no|yeah|really)|"
    r"yeah\s+i(?:'ll|'m|\s+will|\s+know)|sure\s+thing|one\s+sec(?:ond)?|hold\s+on|"
    r"be\s+right\s+there|i'?ll\s+be\s+right\s+there|call\s+you\s+back|talk\s+to\s+you\s+later|"
    r"thanks\s+(?:mom|dad|babe|bro|dude|man|guys)|sorry\s+(?:guys|about\s+that))\b|"
    r"\b(?:welcome\s+back\s+to\s+the\s+stream|on\s+a\s+call|for\s+dinner|see\s+you\s+guys)\b)",
    re.I,
)

# Said into a focused text field, these are still commands, never prose.
WAKE_RE = re.compile(rf"^\s*{WAKE_ADDRESS}", re.I)
DISCOURSE_LEADIN_RE = re.compile(
    r"^\s*(?:(?:first|now|then|okay|ok|hey|so)\b\s*,?\s*)+",
    re.I,
)
POLITE_LEADIN_RE = re.compile(
    r"^\s*(?:(?:please|can\s+you|could\s+you|would\s+you)\b\s*,?\s*)+",
    re.I,
)
ALL_LEADIN_RE = re.compile(
    r"^\s*(?:(?:first|now|then|okay|ok|hey|so|please|can\s+you|could\s+you|would\s+you)\b\s*,?\s*)+",
    re.I,
)
# "It is empty again. Can you write it once more?": the order comes last.
LATER_ORDER_RE = re.compile(r"[.!?]\s+(?:(?:now|then|so|and|okay|ok)\b\s*,?\s*)*(?:please|(?:can|could|would)\s+you|i\s+(?:want|need)\s+you\s+to)\b\s*", re.I)
LITERAL_SAY_RE = re.compile(r"^\s*say\s+(\S.*)$", re.I | re.S)
EXPLICIT_TYPE_RE = re.compile(
    r"^\s*(?:(?:first|now|then|okay|ok|hey|so|please|can\s+you|could\s+you|would\s+you)\b\s*,?\s*)*"
    r"(?:type|dictate)\b(?!\s+(?:of|is|was|in)\b)[\s,:]*(.+)$",
    re.I,
)
# "type hello and press enter", "type hi in the search bar": more than typing, so the planner does it.
TYPE_AND_MORE_RE = re.compile(
    r"\b(?:and|then)\s+(?:then\s+)?(?:press|hit|send|submit|search|click|enter|go)\b|"
    r"\b(?:in|into|inside)\s+(?:the|this|that|my)\s+(?:\w+\s+){0,2}?(?:box|field|bar|chat|thread|document|doc|editor)\b", re.I
)
# Many people read "@" as "at the rate". The speech model then writes "at the redgmail.com".
_MAIL_HOST = r"(?:gmail|yahoo|outlook|hotmail|icloud|proton(?:mail)?)\.[a-z]"
AT_SIGN_RE = re.compile(
    rf"\s*\bat\s+the\s*(?:rate\s+(?=(?:[\w-]+\.)+[a-z]{{2,}}\b)|(?:rate|red|reg|read|ready|right|re)\s*(?={_MAIL_HOST}))", re.I
)


def fix_at_sign(text: str) -> str:
    text = re.sub(r"\bat\s+the\s+regime\.com\b", "at the rate gmail.com", text, flags=re.I)
    return AT_SIGN_RE.sub("@", text)


_SCREEN_THING = r"(?:page|screen|window|tab|article|document|app|dialog|website|site)"
_DOMAIN_TLD = r"(?:com|org|net|io|ai|dev|app|co|edu|gov|gg|tv|xyz|me)"
# Unambiguous screen / browser / app / GitHub commands: valid even after polite prefixes
# ("can you", "could you", "please", "first", "now", "okay", ...).
FOCUSED_STRONG_COMMAND_RE = re.compile(
    r"^\s*(?:"
    r"say\s+\S|"
    rf"(?:summari[sz]e|explain|describe|translate|read)\s+(?:this|the|my)\s+(?:current\s+|whole\s+)?{_SCREEN_THING}\b|"
    rf"(?:close|minimi[sz]e|hide)\s+(?:this|the|my)\s+(?:current\s+)?{_SCREEN_THING}\b|"
    r"take\s+a\s+screenshot\b|"
    r"copy\s+(?:(?:a|this|that|the)\s+)?region\b|"
    r"draw\s+(?:a|the)\s+(?:box|rectangle)\b|"
    r"what(?:'s|\s+is)\s+on\s+(?:my|this|the)\s+screen\b|"
    rf"(?:go\s+to|navigate\s+to|visit|browse\s+to|open|launch)\s+(?:https?://\S+|www\.\S+|\S+\.{_DOMAIN_TLD}\b)|"
    r"(?:open|launch)\s+(?:the\s+)?(?:\S+\s+){0,2}(?:browser|app|application|tab|window|page|website|site|link|url|"
    r"settings|preferences|terminal|repo|repos|repository|repositories|prs?|pull\s+requests?)\b|"
    r"(?:open|launch)\s+(?:my\s+)?(?:github|youtube|gmail|chrome|google\s+chrome|dia|safari|arc|firefox|"
    r"brave(?:\s+browser)?|slack|notes|finder|vs\s*code|visual\s+studio\s+code)\b|"
    r"switch\s+to\s+\S|"
    r"quit\s+\S|"
    r"search\s+(?:the\s+web|google|youtube|github|online)\s+for\s+\S|"
    r"(?:check|show|view|list)\s+(?:the\s+(?:state|status)\s+of\s+)?(?:my|the|this)\s+(?:open\s+source\s+|github\s+)?"
    r"(?:prs?|pull\s+requests?|repos?|repositories|issues?|github|notifications?|tabs?|windows?|bookmarks?|downloads?|history|browser)\b|"
    r"(?:comment|reply)\s+on\s+(?:this|the)\s+(?:pr|pull\s+request|issue|post|video|thread|tweet|comment|doc|document)\b|"
    r"(?:write|leave|add|post)\s+(?:a\s+)?comment\s+on\s+(?:this|the|my)\s+(?:pr|pull\s+request|issue|post|thread)\b"
    r")",
    re.I,
)
# Looser command shapes: matched after discourse lead-ins ("first", "now", "then", "okay", "ok", "hey", "so"),
# but NOT after polite prose requests like "could you open the door for them".
FOCUSED_COMMAND_RE = re.compile(
    r"^\s*(?:"
    r"(?:summari[sz]e|explain|describe|translate)\s+(?:this|that|it)\s*[.!?]*$|"
    r"search\s+(?:(?:the\s+web|google|youtube|github|online)\s+)?for\s+\S|"
    r"(?:open|launch)\s+(?!to\b|for\b|until\b|till\b|source\b|questions?\b|issues?\b)\S|"
    r"(?:play|pause)(?:\s+\S|\s*[.!?]*$)|"
    r"label\s+\S|"
    r"go\s+to\s+(?:the\s+)?(?:next|previous|first|last|top|bottom|settings|home|homepage|tab|page|github|youtube|google)\b"
    r")",
    re.I,
)


_FOCUS_ON_RE = re.compile(r"^focus\s+on\b", re.I)
_FOCUSED_CLICK_CLAUSE_RE = re.compile(
    r"\b(?:are|is|was|were|because|when|that)\b",
    re.I,
)


def _is_focused_click_command(raw: str, target: str) -> bool:
    """Inside a focused text field, only route short, unambiguous UI clicks to `ax_click`."""
    if WAKE_RE.search(raw):
        return True
    norm = strip_utterance(raw)
    if _FOCUS_ON_RE.match(norm):
        return False
    if len(norm.split()) > 4:
        return False
    if _FOCUSED_CLICK_CLAUSE_RE.search(target):
        return False
    return True


def _is_focused_rule_command(text: str) -> bool:
    if WAKE_RE.search(text) or ABOUT_THE_BOX_RE.match(text):
        return True
    after_all = ALL_LEADIN_RE.sub("", text).strip()
    if after_all and FOCUSED_STRONG_COMMAND_RE.search(after_all):
        return True
    after_discourse = DISCOURSE_LEADIN_RE.sub("", text).strip()
    if after_discourse and FOCUSED_COMMAND_RE.search(after_discourse):
        return True
    return False

# Dictation cleanup patterns.
DISFLUENCY_RE = re.compile(r"\b(?:um+|uh+|er+|ah+|hmm+)\b(?:[,\s]+|$)", re.I)
LEADING_FILLER_RE = re.compile(r"^\s*(?:you\s+know|like)\s*,\s*", re.I)
SCRATCH_THAT_RE = re.compile(r"\bscratch\s+that\b[,.!?\s]*", re.I)
# These phrases are also ordinary prose ("I'm sorry for being late", "let's make that happen"), and a
# wrong match deletes the speaker's words. So a correction needs a pause on both sides ("5, sorry, 6"),
# or a pause and then a number ("5, make that 6"). After "sorry" and "I mean", the new words must also
# start with a number or be one last word: "Thanks Tom, sorry, I was late" corrects nothing.
SELF_CORRECTION_RE = re.compile(
    r"^(.*?)(\b[\w'-]+)\s*[,;—-]\s*(?:"
    r"(?:wait\s+no|no\s+wait|actually\s+no|(?:actually\s+)?make\s+that)(?:\s*[,;—-]\s*|\s+(?=\d))|"
    r"(?:i\s+mean|sorry)\s*[,;—-]\s*(?=\d|[\w'-]+[.!?]*$)"
    r")(.+)$",
    re.I,
)


@dataclass
class RouteDecision:
    addressed: bool
    mode: str  # "ignore" | "dictate" | "shortcut" | "ax_click" | "vision_cua"
    text: str
    reason: str = ""


def clean_dictation(text: str) -> str:
    """Remove speech fillers and apply simple spoken self-corrections cleanly."""
    s = (text or "").strip()
    if not s:
        return ""
    s = DISFLUENCY_RE.sub("", s)
    s = LEADING_FILLER_RE.sub("", s)

    # Handle "scratch that": drop the preceding clause before "scratch that".
    if SCRATCH_THAT_RE.search(s):
        parts = SCRATCH_THAT_RE.split(s)
        kept = []
        for idx, part in enumerate(parts):
            part = part.strip()
            if idx < len(parts) - 1:
                # Drop the last clause/sentence from `part`.
                clauses = re.split(r"(?<=[.!?])\s+|,\s+", part)
                if len(clauses) > 1:
                    kept.append(" ".join(clauses[:-1]).strip())
            else:
                if part:
                    kept.append(part)
        s = " ".join(p for p in kept if p).strip()

    # Handle single-token / short-phrase self-corrections like "meet at 5, wait no, 6"
    # or "go to lunch, I mean, dinner".
    m = SELF_CORRECTION_RE.match(s)
    if m:
        prefix, _old, replacement = m.group(1), m.group(2), m.group(3).strip()
        s = f"{prefix}{replacement}".strip()

    # Normalize spacing & punctuation.
    s = re.sub(r"\s+([,.;:!?])", r"\1", s)
    s = re.sub(r"\s{2,}", " ", s).strip()
    return s


# "Can you" and question marks alone are poor evidence on an open microphone.
_SCREEN_REFERENCE = re.compile(
    r"\b(?:screens?|windows?|tabs?|pages?|apps?|buttons?|menus?|settings|folders?|files?|"
    r"documents?|emails?|inbox|messages?|notifications?|links?|downloads?|browser|"
    r"chrome|safari|finder|notes|calendar|gmail|linkedin|youtube|github|google|netflix|spotify|"
    r"mirroring|text with|selected text|search field|slack|terminal|desktop|clipboard|icons?|search bar|"
    r"website|cursor|pdf|[\w-]+\.(?:com|org|net|io|dev))\b", re.I,
)
_DEVICE_ACTION = re.compile(
    r"^(?:click|double[- ]click|right[- ]click|scroll|zoom|reload|refresh|undo|redo|paste|"
    r"reopen|minimi[sz]e|maximi[sz]e|type|dictate|press|highlight|circle|select|"
    r"go back|go forward|cut this line|cancel the current task|launch|navigate to|switch to|"
    r"show (?:me )?the (?:other|previous|next|second|first) one|"
    r"search for|search online|look up|take a screenshot|"
    r"enter full screen|leave full screen|summari[sz]e|translate|draft|compose|"
    r"(?:explain|read|describe|copy|open|close|show|expand|move) (?:this|that|it))\b", re.I,
)
_SCREEN_REQUEST = re.compile(
    r"^(?:open|go to|pull up|bring|take me to|close|show|hide|check|find|search|"
    r"look at|read|explain|tell me|describe|move|put|copy|cut|save|change|edit|create|start|"
    r"reply|write|send|play|pause|what|where|which|how|why|who|when|is|are|can i|do i)\b", re.I,
)
_SOCIAL = re.compile(
    r"^(?:(?:text|send|write|call) me\b|(?:pass|hand|bring|give) me (?:the|a) |"
    r"(?:open|close) (?:the |a |this |that )?(?:door|gate|bottle)|"
    r"(?:what|how|where|why|when) (?:did|do|will|would|are|were) you\b|"
    r"(?:are|were|did|do|have|will) you\b|what(?:'s| is) for (?:lunch|dinner)|"
    r"(?:hey |hi )?[\w'-]+[, ]+\s*(?:can|could|would) you\b)", re.I,
)
_LITERAL = re.compile(r"^(?:type|dictate|say|write|send|text|reply|compose|draft|search)\b", re.I)


# Human-directed, reported or deferred speech can contain an exact device
# command. Evaluate these cues before matching shortcuts or resolving "it".
_CONVERSATION = re.compile(
    r"\b(?:your (?:phone|screen|computer|laptop|messages?|email|account|instagram)|"
    r"(?:when|once|after) (?:you|we|they) |(?:is|was) what (?:i|he|she|they) (?:said|told)|"
    r"(?:it['’]s|i['’]m|it is) (?:cold|hot|freezing)|(?:after (?:class|school)|later|tomorrow) for me)\b|"
    r"^(?:i (?:need|have|want|was|think|guess|told|love|like|saw|heard|went|feel|got)|i['’]ll|we (?:need|should|were)|"
    r"let['’]s|see you|thanks|by the way|you (?:should|said|can)|how do you)\b|"
    r"^(?:hey|hi|oh my|dude|bro|haha|wow|guess what|make it (?:home|to))\b|"
    r"^what(?:['’]s| is) the (?:website|site)(?: name)?(?: called)?[.?!]*$|"
    r"^(?:show me how|help me).*\blater[.!?]*$", re.I,
)
_REPORTED = re.compile(r'["“”]|\b(?:said|says|say|saying|asked|told|example(?!\.)|quote|pretend|imagine)\b', re.I)
_SHORT_ANSWER = re.compile(
    r"^(?:(?:the |my )?[\w@.-]+(?: [\w@.-]+){0,2}|(?:yes|no),? (?:the |my )?[\w.-]+)[.!]*$", re.I,
)
_NAVIGATION = re.compile(r"^(?:go to|open|show|switch to|navigate to)\b", re.I)


def hands_free_request(text: str, fastpath: FastPath, *, app: str = "", answering: bool = False,
                       dictating: bool = False, paused: bool = False, recent: bool = False) -> str | None:
    """Choose a complete addressed request before it can interrupt the current task."""
    raw = text.strip()
    if not raw:
        return None

    def action(sentence: str) -> str:
        lead = re.sub(r"^(?:all right|alright|actually|yeah|uh|um)\b[, ]*", "", sentence, flags=re.I)
        return re.sub(r"^help me (?:to )?", "", ALL_LEADIN_RE.sub("", lead), flags=re.I).strip()

    def social(sentence: str) -> bool:
        body = action(sentence)
        return bool(_SOCIAL.match(body) or _CONVERSATION.search(body) or BYSTANDER_GREETING_RE.match(sentence))

    def command(sentence: str) -> bool:
        if WAKE_RE.match(sentence):
            return True
        body = action(sentence)
        if not body or social(sentence):
            return False
        if recent and is_followup(sentence):
            return True
        return bool(
            _DEVICE_ACTION.match(body) or FOCUSED_STRONG_COMMAND_RE.match(body)
            or (_SCREEN_REQUEST.match(body) and _SCREEN_REFERENCE.search(body))
            or fastpath.is_shortcut_like(sentence, app=app, has_paused_task=paused)
            or is_visual_guidance(sentence)
        )

    parts = re.split(r"(?<=[.!?])\s+", raw)
    first = parts[0]
    body = action(strip_utterance(first) if WAKE_RE.match(first) else first)
    # Never cut up dictated prose, search terms or a message body.
    if _LITERAL.match(body):
        if WAKE_RE.match(first) or EXPLICIT_TYPE_RE.match(first):
            return raw
        return None if social(first) else raw

    if command(first):
        if len(parts) == 1 or fastpath.has_negation(raw):
            return raw
        # Preserve linked instructions. If a separate conversation follows,
        # do not append it to the task or store it in the next turn's context.
        for index, sentence in enumerate(parts[1:], 1):
            if WAKE_RE.match(sentence):
                continue
            if (social(sentence) or re.match(r"^(?:hey|hi)\b", sentence, re.I)
                    or (sentence.endswith("?") and not command(sentence))):
                return " ".join(parts[:index])
        return raw

    if len(parts) > 1:
        # Only a clear wake phrase or unambiguous navigation can follow
        # chatter. A repeated destination counts once. Never stitch together
        # competing commands or pull actions from quoted or negated speech.
        if fastpath.has_negation(raw) or _REPORTED.search(raw):
            return None
        candidate = None
        for sentence in parts[1:]:
            if WAKE_RE.match(sentence):
                candidate = sentence
            elif (_NAVIGATION.match(action(sentence)) and command(sentence)
                  and not re.match(r"^(?:hey|hi)\b", first, re.I)):
                if candidate and strip_utterance(candidate).casefold() != strip_utterance(sentence).casefold():
                    return None
                candidate = sentence
            elif candidate and not (social(sentence) or re.fullmatch(r"(?:yeah|okay|ok|thanks)[.!]*", sentence, re.I)):
                return None
        return candidate

    if social(first) or raw.endswith("?") or re.match(r"^(?:hey|hi)\b", first, re.I):
        return None
    if dictating or (answering and _SHORT_ANSWER.fullmatch(raw)):
        return raw
    return None


async def _judged_addressed(text: str, decider: Decider | None, timeout_s: float) -> bool | None:
    """What the decision model says; None when there is none or it does not answer."""
    # If FakeDecider has no explicit addressed_to_agent override, fall through to heuristic.
    if decider is None or (
        getattr(decider, "name", "") == "fake"
        and isinstance(getattr(decider, "answers", None), dict)
        and "addressed_to_agent" not in decider.answers
    ):
        return None
    try:
        answers = await asyncio.wait_for(decider.decide([dq.addressed_to_agent()], text=text), timeout=timeout_s)
    except Exception:
        return None
    if not answers or answers[0].probability is None:
        return None
    return float(answers[0].probability) >= 0.5


def is_order(text: str) -> bool:
    """"Open it" or "It is empty. Can you write it again?", but not "Great. Can you believe it?"."""
    return bool(IMPERATIVE_RE.search(text) or any(IMPERATIVE_RE.search(text[m.end():]) for m in LATER_ORDER_RE.finditer(text)))


async def is_addressed_to_agent(
    text: str,
    *,
    focused_is_text: bool = False,
    decider: Decider | None = None,
    timeout_s: float = 1.5,
    task_running: bool = False,
) -> bool:
    """Return True if `text` is addressed to the Mac assistant, False for ambient bystander talk.

    While a task runs, a wrong yes stops it. Then the decision model judges
    questions and requests too ("can you pass me the salt?"), and a focused
    field, often the task's own, proves nothing. Without a model the word
    rules below decide, as always.
    """
    s = (text or "").strip()
    if not s:
        return False
    if task_running:
        if WAKE_RE.search(s):
            return True
        # The built-in rules know only a few words: no better than those below.
        judged = None if getattr(decider, "name", "") == "local" else await _judged_addressed(s, decider, timeout_s)
        return judged is True
    elif focused_is_text:
        return True
    if is_visual_guidance(s) or is_order(s) or _is_focused_rule_command(s):
        return True
    after_discourse = DISCOURSE_LEADIN_RE.sub("", s).strip()
    if after_discourse and after_discourse != s and IMPERATIVE_RE.search(after_discourse):
        return True
    if BYSTANDER_GREETING_RE.search(s) or (after_discourse and BYSTANDER_GREETING_RE.search(after_discourse)):
        return False
    if s.endswith("?") or QUESTION_START_RE.search(s):
        return True
    if BYSTANDER_RE.search(s):
        return False

    # Built-in fallback heuristic: ambient statements with no imperative/question
    # and not inside a focused text box are treated as bystander commentary.
    return bool(await _judged_addressed(s, decider, timeout_s))


MIN_COMMAND_P = 0.6  # typed prose is easy to undo; a sentence run as a command is not


async def _is_focused_command(text: str, decider: Decider | None, timeout_s: float) -> bool:
    """Command or prose? Asked only for text no rule settles. Prose when unsure."""
    name = getattr(decider, "name", "")
    if decider is None or name == "local":  # the built-in rules cannot judge this
        return False
    if name == "fake" and isinstance(getattr(decider, "answers", None), dict) and "focused_intent" not in decider.answers:
        return False
    try:
        answers = await asyncio.wait_for(decider.decide([dq.focused_intent()], text=text), timeout=timeout_s)
    except Exception:
        return False
    if not answers or answers[0].choice != "command":
        return False
    return (answers[0].probabilities or {}).get("command", 1.0) >= MIN_COMMAND_P


async def route_utterance(
    text: str,
    *,
    focused_is_text: bool = False,
    focused_is_address_bar: bool = False,
    focused_role: str = "",
    app_name: str = "",
    decider: Decider | None = None,
    explicit: bool = False,
    answering: bool = False,
    fastpath: FastPath | None = None,
    has_paused_task: bool = False,
    timeout_s: float = 1.5,
    task_running: bool = False,
    dictating: bool = False,
) -> RouteDecision:
    """Bystander filter + 4-way intent router (`dictate | shortcut | ax_click | vision_cua`).

    Words said into a text box are an order or talk, like everywhere else. They are typed
    after "type ...", while that typing goes on (`dictating`), and in the prompt box of an
    AI app, where the words are the prompt. The decision model cannot tell prose from
    talk: it gives "Dear team, I am on leave" and "They cry." the same score.
    """
    raw = (text or "").strip()
    if not raw:
        return RouteDecision(addressed=False, mode="ignore", text="", reason="empty")

    if task_running and not explicit and not answering:
        if not await is_addressed_to_agent(raw, decider=decider, timeout_s=timeout_s, task_running=True):
            return RouteDecision(addressed=False, mode="ignore", text=raw, reason="bystander")
        explicit = True

    # Before the idle bystander filter, which would drop "keep scrolling" or "one more".
    # It matches whole phrases only and refuses negations, so talk does not pass.
    fp = fastpath or FastPath()
    if fp.is_shortcut_like(raw, has_paused_task=has_paused_task, app=app_name):
        return RouteDecision(addressed=True, mode="shortcut", text=raw, reason="tier0_shortcut")

    literal_say = LITERAL_SAY_RE.fullmatch(raw)
    if (literal_say and focused_is_text and focused_role != "AXSecureTextField"
            and not focused_is_address_bar and not answering):
        return RouteDecision(addressed=True, mode="dictate", text=literal_say.group(1), reason="explicit_say")

    takes_words = focused_is_text and (dictating or is_ai_chat_app(app_name))
    if focused_is_text and not focused_is_address_bar and not is_ai_chat_app(app_name) and not ABOUT_THE_BOX_RE.match(raw):
        m_type = EXPLICIT_TYPE_RE.match(raw)
        if m_type and not TYPE_AND_MORE_RE.search(raw):
            return RouteDecision(addressed=True, mode="dictate", text=clean_dictation(m_type.group(1)), reason="explicit_type")

    if not explicit and not answering:
        addressed = await is_addressed_to_agent(
            raw,
            focused_is_text=takes_words or focused_is_address_bar,
            decider=decider,
            timeout_s=timeout_s,
            task_running=task_running,
        )
        if not addressed:
            return RouteDecision(addressed=False, mode="ignore", text=raw, reason="bystander")

    if fp.extract_annotation_target(raw) is not None:
        return RouteDecision(addressed=True, mode="shortcut", text=raw, reason="local_annotation")

    if is_visual_guidance(raw):
        return RouteDecision(addressed=True, mode="vision_cua", text=raw, reason="visual_guidance")

    click_target = fp.extract_click_target(raw)
    if click_target is not None:
        if not (focused_is_text and not focused_is_address_bar) or _is_focused_click_command(raw, click_target):
            return RouteDecision(addressed=True, mode="ax_click", text=raw, reason="ax_click_target")

    if answering:
        return RouteDecision(addressed=True, mode="vision_cua", text=raw, reason="answer")

    # Browser address / URL bars are never auto-dictated: only explicit "type ..." dictates.
    if focused_is_address_bar:
        m_type = EXPLICIT_TYPE_RE.match(raw)
        if m_type:
            payload = m_type.group(1).strip().strip("\"'“”")
            cleaned = clean_dictation(payload)
            return RouteDecision(
                addressed=True,
                mode="dictate",
                text=cleaned,
                reason=f"explicit_type_address_bar:{focused_role or 'address_bar'}@{app_name or 'app'}",
            )
        return RouteDecision(
            addressed=True,
            mode="vision_cua",
            text=raw,
            reason=f"focused_address_bar:{focused_role or 'address_bar'}@{app_name or 'app'}",
        )

    # Explicit command verbs inside a focused text box shouldn't be dictated as literal prose.
    if takes_words:
        if _is_focused_rule_command(raw) or is_ai_chat_app(app_name) and message_for_here(raw):
            return RouteDecision(addressed=True, mode="vision_cua", text=raw, reason="focused_text_command")
        if await _is_focused_command(raw, decider, timeout_s):
            return RouteDecision(addressed=True, mode="vision_cua", text=raw, reason="focused_text_decider")
        cleaned = clean_dictation(raw)
        return RouteDecision(
            addressed=True,
            mode="dictate",
            text=cleaned,
            reason=f"focused_text:{focused_role or 'text'}@{app_name or 'app'}",
        )

    return RouteDecision(addressed=True, mode="vision_cua", text=raw, reason="vision_fallback")
