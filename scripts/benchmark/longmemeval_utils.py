"""Shared helpers for the LongMemEval benchmark lane.

LongMemEval (Wu et al., ICLR 2025) asks 500 questions, each embedded in its
own haystack of chat sessions. Question types:

  single-session-user, single-session-assistant, single-session-preference,
  multi-session, temporal-reasoning, knowledge-update

plus abstention questions (`question_id` ending in `_abs`) spread across the
types, whose correct answer is to decline.
"""

import json
import random
import re
import urllib.request
from collections import defaultdict
from pathlib import Path

DATASET_URLS = {
    "s": "https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned/resolve/main/longmemeval_s_cleaned.json",
    "oracle": "https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned/resolve/main/longmemeval_oracle.json",
}

DATA_DIR = Path(__file__).resolve().parents[2] / "benchmarks" / "LongMemEval"

QUESTION_TYPES = [
    "single-session-user",
    "single-session-assistant",
    "single-session-preference",
    "multi-session",
    "temporal-reasoning",
    "knowledge-update",
]


def dataset_path(variant: str) -> Path:
    return DATA_DIR / f"longmemeval_{variant}.json"


def download(variant: str) -> Path:
    path = dataset_path(variant)
    if path.exists():
        return path
    path.parent.mkdir(parents=True, exist_ok=True)
    print(f"Downloading LongMemEval ({variant}) to {path}…")
    urllib.request.urlretrieve(DATASET_URLS[variant], path)
    return path


def load(variant: str) -> list[dict]:
    with open(download(variant)) as f:
        return json.load(f)


def is_abstention(entry: dict) -> bool:
    return entry["question_id"].endswith("_abs")


def category(entry: dict) -> str:
    """Report bucket: abstention is scored separately from its host type."""
    return "abstention" if is_abstention(entry) else entry["question_type"]


def stratified_subset(entries: list[dict], per_type: int, seed: int = 42) -> list[dict]:
    """`per_type` questions from each question type plus `per_type`
    abstention questions, chosen deterministically."""
    buckets: dict[str, list[dict]] = defaultdict(list)
    for e in entries:
        buckets[category(e)].append(e)
    rng = random.Random(seed)
    picked: list[dict] = []
    for name in QUESTION_TYPES + ["abstention"]:
        pool = sorted(buckets.get(name, []), key=lambda e: e["question_id"])
        rng.shuffle(pool)
        picked.extend(pool[:per_type])
    return picked


_DATE = re.compile(r"(\d{4})/(\d{2})/(\d{2})")


def iso_date(lme_date: str) -> str:
    """`2023/05/20 (Sat) 02:21` -> `2023-05-20`."""
    m = _DATE.match(lme_date.strip())
    return f"{m.group(1)}-{m.group(2)}-{m.group(3)}" if m else lme_date


def pair_session(turns: list[dict]) -> list[dict]:
    """Fold a session's role-tagged turns into the `{user, assistant}` pairs
    `/memory/ingest` takes. Consecutive same-role turns are joined."""
    pairs: list[dict] = []
    user_parts: list[str] = []
    assistant_parts: list[str] = []
    for turn in turns:
        role, content = turn.get("role"), turn.get("content", "")
        if role == "user":
            if assistant_parts:
                pairs.append({"user": "\n\n".join(user_parts), "assistant": "\n\n".join(assistant_parts)})
                user_parts, assistant_parts = [], []
            user_parts.append(content)
        else:
            assistant_parts.append(content)
    if user_parts or assistant_parts:
        pairs.append({
            "user": "\n\n".join(user_parts) or "(no message)",
            "assistant": "\n\n".join(assistant_parts) or "(no response)",
        })
    return pairs


# Judge prompts from the LongMemEval reference evaluator
# (src/evaluation/evaluate_qa.py, `get_anscheck_prompt`).

_BASE = (
    "I will give you a question, a correct answer, and a response from a model. "
    "Please answer yes if the response contains the correct answer. Otherwise, answer no. "
    "If the response is equivalent to the correct answer or contains all the intermediate steps "
    "to get the correct answer, you should also answer yes. If the response only contains a subset "
    "of the information required by the answer, answer no. "
)

_TEMPLATES = {
    "default": _BASE
    + "\n\nQuestion: {question}\n\nCorrect Answer: {answer}\n\nModel Response: {response}\n\n"
    "Is the model response correct? Answer yes or no only.",
    "temporal-reasoning": _BASE
    + "In addition, do not penalize off-by-one errors for the number of days. If the question asks "
    "for the number of days/weeks/months, etc., and the model makes off-by-one errors (e.g., "
    "predicting 19 days when the answer is 18), the model's response is still correct. "
    "\n\nQuestion: {question}\n\nCorrect Answer: {answer}\n\nModel Response: {response}\n\n"
    "Is the model response correct? Answer yes or no only.",
    "knowledge-update": "I will give you a question, a correct answer, and a response from a model. "
    "Please answer yes if the response contains the correct answer. Otherwise, answer no. If the "
    "response contains some previous information along with an updated answer, the response should "
    "be considered as correct as long as the updated answer is the required answer."
    "\n\nQuestion: {question}\n\nCorrect Answer: {answer}\n\nModel Response: {response}\n\n"
    "Is the model response correct? Answer yes or no only.",
    "single-session-preference": "I will give you a question, a rubric for desired personalized "
    "response, and a response from a model. Please answer yes if the response satisfies the desired "
    "response. Otherwise, answer no. The model does not need to reflect all the points in the rubric. "
    "The response is correct as long as it recalls and utilizes the user's personal information "
    "correctly.\n\nQuestion: {question}\n\nRubric: {answer}\n\nModel Response: {response}\n\n"
    "Is the model response correct? Answer yes or no only.",
    "abstention": "I will give you an unanswerable question, an explanation, and a response from a "
    "model. Please answer yes if the model correctly identifies the question as unanswerable. The "
    "model could say that the information is incomplete, or some other information is given but the "
    "asked information is not.\n\nQuestion: {question}\n\nExplanation: {answer}\n\n"
    "Model Response: {response}\n\nDoes the model correctly identify the question as unanswerable? "
    "Answer yes or no only.",
}


def judge_prompt(entry: dict, response: str) -> str:
    key = category(entry)
    template = _TEMPLATES.get(key, _TEMPLATES["default"])
    return template.format(question=entry["question"], answer=entry["answer"], response=response)
