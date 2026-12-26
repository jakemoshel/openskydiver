"""Any server that speaks `/v1/systemone`: `opendecider serve`, SGLang with
Cloudflare Clef, or a custom checkpoint behind the same protocol.

Specs (docs/decision-models.md):
  systemone:http://127.0.0.1:8000                         text only, no key
  systemone:https://host?model=Cloudflare/clef&images=1   multimodal server
"""

from math import exp, log
from time import perf_counter
from urllib.parse import parse_qs, urlsplit

from ..providers._http import client
from .structured import answers, levels, validate


# OpenDecider nano puts risky steps above harmless ones, but is timid about it:
# its own dividing line is a score near 0.2. This log-odds shift moves that line
# to the gate's default threshold of 0.6. It keeps the order of the scores.
# Measured in docs/decision-models.md; other models are read as they answer.
RISK_SHIFT = {"opendecider-nano": 1.8}


def calibrate_risk(score, levels, model):
    """A risk score from `model` on the scale the safety gate expects."""
    shift, top = RISK_SHIFT.get(model), levels - 1
    p = score / top
    if shift is None or not 0 < p < 1:
        return score
    return top / (1 + exp(-shift - log(p / (1 - p))))


def wire_questions(questions):
    """Typed questions as /v1/systemone writes them."""
    items = {}
    for q in questions:
        item = {"instructions": q.instructions, "type": q.kind}
        if q.kind == "predicate":
            item["type"] = "noul"
            if q.criteria:
                item["criteria"] = dict(zip(("false", "true"), q.criteria))
        elif q.kind == "choice":
            item["criteria"] = dict(zip(q.options, q.criteria or q.options))
        else:
            item["criteria"] = levels(q)
        items[q.name] = item
    return items


def wire_answers(payload):
    """The `answers` object of a /v1/systemone reply as rows for `answers()`."""
    rows = []
    for name, row in payload["answers"].items():
        if row["type"] == "noul":
            row = {"type": "predicate", "probability": row["noul"]}
        rows.append(dict(row, name=name))
    return rows


class SystemOneDecider:
    def __init__(self, base_url="http://127.0.0.1:8000", *, api_key=None, model="", supports_images=False):
        parts = urlsplit(base_url)
        if parts.scheme not in ("http", "https") or not parts.hostname:
            raise ValueError("systemone needs a server URL, e.g. systemone:http://127.0.0.1:8000")
        if parts.username or parts.password:
            raise ValueError("Put the systemone key in SYSTEMONE_API_KEY, not in the URL")
        path = parts.path.rstrip("/").removesuffix("/systemone").removesuffix("/v1")
        self.base_url = f"{parts.scheme}://{parts.netloc}{path}"
        self.api_key = api_key
        self.model = model
        self.supports_images = supports_images
        self.name = f"systemone:{self.base_url}"

    def wire_image(self, frame):
        return frame.data_url()  # SGLang reads bare base64 as a file path

    async def send(self, body):
        headers = {"Authorization": f"Bearer {self.api_key}"} if self.api_key else {}
        # Pooled per base URL, so a local model's few milliseconds are not
        # spent on a new connection per question.
        return await client(self.base_url).post(
            f"{self.base_url}/v1/systemone", json=body, headers=headers, timeout=30
        )

    async def decide(self, questions, *, text="", images=(), state=None):
        if not questions:
            return []
        validate(questions)
        start = perf_counter()
        body = {
            "state": {"text": text, "context": state or {}},
            "questions": wire_questions(questions),
        }
        if self.model:
            body["model"] = self.model
        if images and self.supports_images:
            body["images"] = [self.wire_image(frame) for frame in images]
        response = await self.send(body)
        response.raise_for_status()
        reply = response.json()
        self.reported_model = reply.get("model")
        result = answers(questions, wire_answers(reply), self.name, start)
        for question, answer in zip(questions, result):
            if question.name == "risk":
                answer.score = calibrate_risk(answer.score, question.levels or 5, reply.get("model"))
        return result


def create(spec_rest, config):
    url, _, query = (spec_rest or config.base_url("systemone")).partition("?")
    options = parse_qs(query)
    return SystemOneDecider(
        url,
        api_key=config.api_key("systemone"),
        model=options.get("model", [""])[0],
        supports_images=options.get("images", ["0"])[0].lower() in ("1", "true", "yes"),
    )
