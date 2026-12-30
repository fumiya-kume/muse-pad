"""Offline MusePad enrollment trainer. Only data from the agreed ZIP is read."""
import argparse
import hashlib
import io
import json
import math
import os
from pathlib import Path
import shutil
import struct
import sys
import time
import unicodedata
import zipfile

TRAINER = "musepad-1"
EXTRACTOR = "musepad-mel-1"
DESTINATIONS = ("paired-vm", "owner-computer")
ARCHIVE_NAME = "wake-word-voice.zip"
ARCHIVE_LIMIT = 2 * 1024 * 1024
PROFILE_LIMIT = 1_000_000
HEADER_START = b"MRWAKE1\n"
STEPS, WIDTH, BANDS = 16, 96, 32
DIMENSION = STEPS * WIDTH
SPEC = [(group, i) for far in (False, True)
        for group in ("word", "sentences", "talk")
        for i in (range(1, 4) if group == "talk" and not far else
                  range(4, 6) if group == "talk" else
                  range(6, 11) if far else range(1, 6))]
NAMES = [f"{group}/{i:02}.wav" for group, i in SPEC]


class TrainingError(Exception):
    """Fixed safe messages only. Never include paths, samples or labels."""


BAD_ARCHIVE = "Invalid sample archive. Re-export all 25 lines. / 25件すべてを書き出してください。"
BAD_MODEL = "Unsupported or damaged profile. / 学習結果の形式を確認してください。"
BAD_FIT = ("The examples did not separate reliably. Record a distinctive phrase again. / "
           "似た音との区別が不十分です。特徴のある言葉で再録音してください。")
BAD_TEST = "Feature check failed. Use the matching MusePad trainer. / 特徴量の検査に失敗しました。"


def require(condition, message=BAD_ARCHIVE):
    if not condition:
        raise TrainingError(message)


def unique_pairs(pairs):
    result = dict(pairs)
    require(len(pairs) == len(result))
    return result


def json_object(raw):
    parsed = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_pairs)
    require(type(parsed) is dict)
    return parsed


def valid_label(phrase, reading):
    if not (type(phrase) is str and type(reading) is str):
        return False
    if not (phrase and phrase.strip() == phrase and len(phrase.encode("utf-8")) <= 512):
        return False
    if any(c in "<>|" or unicodedata.category(c) in ("Cc", "Cf") for c in phrase):
        return False
    # The iPad applies its native extended grapheme-count limit at both ends.
    # Keep composed kana and combining accents together on the computer.
    if sum(not unicodedata.combining(c) for c in unicodedata.normalize("NFC", phrase)) > 20:
        return False
    if " ".join(reading.split()) != reading:
        return False
    kana = reading.replace(" ", "")
    if len(kana) > 48 or not all("ぁ" <= c <= "ゖ" or "ァ" <= c <= "ヺ" or c == "ー" for c in kana):
        return False
    return 4 <= sum(c not in "ぁぃぅぇぉゃゅょゎァィゥェォャュョヮ" for c in kana) <= 12


def samples_from_wave(wav):
    require(44 + 11_200 <= len(wav) <= 44 + 80_000 and len(wav) % 2 == 0)
    header = struct.unpack_from("<4sI8sIHHIIHH4sI", wav)
    require(header == (b"RIFF", len(wav) - 8, b"WAVEfmt ", 16, 1, 1,
                       16_000, 32_000, 2, 16, b"data", len(wav) - 44))
    pcm = struct.unpack_from(f"<{(len(wav) - 44) // 2}h", wav, 44)
    require(sum(x * x for x in pcm) >= 40 * 40 * len(pcm))
    return pcm


def read_archive(raw):
    """Accept the iPad's bounded stored ZIP. Never extract to a filesystem."""
    require(22 <= len(raw) <= ARCHIVE_LIMIT)
    end = struct.unpack_from("<4s4H2IH", raw, len(raw) - 22)
    require(end[:5] == (b"PK\x05\x06", 0, 0, 26, 26) and not end[7])
    require(end[5] + end[6] == len(raw) - 22 and end[5] <= 4096)
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        entries = archive.infolist()
        require(len(entries) == 26)
        require({e.orig_filename for e in entries} == {"about.json", *NAMES})
        offset = 0
        for entry in entries:
            require(entry.compress_type == zipfile.ZIP_STORED and not entry.flag_bits)
            require(not entry.extra and not entry.comment)
            require(entry.file_size == entry.compress_size <= 80_044)
            require(entry.header_offset == offset)
            offset += 30 + len(entry.filename) + entry.file_size
        require(offset == end[6] and archive.getinfo("about.json").file_size <= 4096)
        about = json_object(archive.read("about.json"))
        require(set(about) == {"version", "phrase", "reading"})
        require(type(about["version"]) is int and about["version"] == 1)
        require(valid_label(about["phrase"], about["reading"]))
        digest = hashlib.sha256()
        recordings = []
        for name in NAMES:
            wav = archive.read(name)  # also checks the CRC
            digest.update(wav)
            recordings.append(samples_from_wave(wav))
        return about, digest.hexdigest(), recordings


# Fixed feature model. Fifty non-overlapping 20 ms frames per second.
# The 320-point transform uses only the bins covered by the mel triangles.
WINDOW = [0.5 - 0.5 * math.cos(math.tau * i / 319) for i in range(320)]
COEFFICIENTS = [2 * math.cos(math.tau * k / 320) for k in range(2, 76)]
EDGES = [760 * (4500 / 760) ** (k / 33) - 700 for k in range(34)]


def filters():
    result = []
    for left, center, right in zip(EDGES, EDGES[1:], EDGES[2:]):
        taps = [(index, min((hz - left) / (center - left), (right - hz) / (right - center)))
                for index, hz in enumerate(range(100, 3800, 50)) if left < hz < right]
        total = sum(weight for _, weight in taps)
        result.append([(i, w / total) for i, w in taps])
    return result


FILTERS = filters()


def mel(frame):
    require(len(frame) == 320 and all(type(x) is int and -32768 <= x <= 32767 for x in frame))
    energy = sum(x * x for x in frame)
    if energy <= 320 * 50 * 50:
        return [0.0] * BANDS
    x = [(value - 0.94 * frame[max(0, i - 1)]) * WINDOW[i] for i, value in enumerate(frame)]
    powers = []
    for coefficient in COEFFICIENTS:
        old = recent = 0.0
        for sample in x:
            old, recent = recent, sample + coefficient * recent - old
        powers.append(max(0.0, old * old + recent * recent - coefficient * old * recent))
    bands = [sum(powers[index] * weight for index, weight in row) for row in FILTERS]
    floor = max(100_000, max(bands) * 0.0003)
    logged = [math.log(p + floor) for p in bands]
    average = sum(logged) / BANDS
    centered = [x - average for x in logged]
    strength = min(1.0, (math.sqrt(energy / 320) - 50) / 140)
    factor = strength / math.sqrt(4.0 + sum(x * x for x in centered))
    return [x * factor for x in centered]


def embeddings(frames, tail=0):
    """Three time scales over the last 76 rows. Index t is the endpoint in frames.
    In training and offline replay only, zero spectra simulate known quiet context.
    The streaming device requires the full window of real microphone input.
    """
    sums = [[0.0] * BANDS]
    for row in frames:
        sums.append([v + x for v, x in zip(sums[-1], row)])
    sums.extend([sums[-1]] * tail)
    output = [[0.0] * WIDTH]
    for t in range(1, len(sums)):
        vector = []
        for start, stop in ((0, 4), (4, 16), (16, 76)):
            a, b = sums[max(0, t - start)], sums[max(0, t - stop)]
            vector.extend((x - y) / (stop - start) for x, y in zip(a, b))
        output.append(vector)
    return output


def probe():
    result = []
    for t in range(76):
        block = []
        for i in range(t * 320, (t + 1) * 320):
            a = (i * (17 + (t // 4) * 5)) % 251 - 125
            b = (i * (31 + (t % 7) * 19)) % 4093 - 2046
            block.append(a * 40 + b)
        result.append(block)
    return result


# Rounded independent complex-DFT reference, reproduced in test_trainer.py.
REFERENCE = (
    -0.333216140, -0.328856294, -0.193261732, -0.047893764, -0.056176651, -0.062980110,
    -0.058790251, -0.002503692, -0.038503283, -0.116273493, -0.168290252, -0.048136424,
    -0.055983181, -0.075286519, 0.028846121, -0.025344022, -0.135775096, -0.009188005,
    -0.003297881, 0.011246453, 0.036531928, 0.067366981, 0.079402117, 0.242668861,
    0.298066080, 0.408588692, 0.182356414, 0.118366629, 0.096262027, 0.084502131,
    0.031363921, 0.074188438, -0.254387297, -0.204325189, -0.179508266, -0.169562733,
    -0.188429242, -0.098353287, -0.032368285, -0.008448750, 0.002557154, -0.055196677,
    -0.155433495, -0.105429898, -0.103496683, -0.059312105, 0.059500027, 0.084502705,
    -0.056830689, -0.084965226, 0.015392469, 0.123143959, 0.077425774, -0.030584666,
    0.002146036, 0.082773212, 0.041016907, 0.082827547, 0.233770204, 0.113732897,
    0.173002170, 0.217181117, 0.179352696, 0.298307613, -0.266520626, -0.188863759,
    -0.168718241, -0.125908909, -0.110368799, -0.068592528, -0.072786787, -0.068304990,
    -0.027532886, -0.028059436, -0.110509340, -0.076188651, -0.068805130, -0.059795853,
    0.015551806, 0.021997027, -0.003480658, 0.029749689, 0.008708177, -0.013169977,
    0.032968487, 0.025868162, 0.062725170, 0.118778441, 0.145678654, 0.122604101,
    0.106900849, 0.125905243, 0.145794577, 0.144450204, 0.169570158, 0.180355822,
)


def self_test():
    actual = embeddings([mel(frame) for frame in probe()])[-1]
    require(len(actual) == len(REFERENCE) == WIDTH and
            all(abs(a - b) <= 1e-6 for a, b in zip(actual, REFERENCE)), BAD_TEST)


class Track:
    def __init__(self, pcm):
        self.rows = [mel(pcm[i:i + 320]) for i in range(0, len(pcm) - 319, 320)]
        require(17 <= len(self.rows) <= 125 and sum(any(row) for row in self.rows) >= 10)
        self.steps = embeddings(self.rows, tail=16)
        self.end = len(self.rows)

    def window(self, t):
        return window_at(self.steps, t)


def window_at(steps, t):
    return [value for i in range(15, -1, -1) for value in steps[max(0, t - 4 * i)]]


def dot(a, b):
    if hasattr(math, "sumprod"):  # Python 3.12+
        return math.sumprod(a, b)
    return sum(x * y for x, y in zip(a, b))


def landmarks(track, endpoint):
    """Eight equal-time slices for locating the wake prefix within a request."""
    result = []
    for j in range(8):
        start, stop = endpoint * j // 8, endpoint * (j + 1) // 8
        segment = [sum(column) for column in zip(*track.rows[start:stop])]
        norm = max(0.1, math.sqrt(dot(segment, segment)))
        result.extend(x / norm for x in segment)
    return result


def align_sentences(tracks):
    words = [track for (group, _), track in zip(SPEC, tracks) if group == "word"]
    centers = [landmarks(track, track.end) for track in words]
    typical = sorted(len(track.rows) for track in words)[5]
    for (group, _), track in zip(SPEC, tracks):
        if group == "sentences":
            upper = min(len(track.rows) - 3, round(typical * 1.3))
            lower = min(upper, max(14, round(typical * 0.6)))

            def similarity(endpoint):
                observed = landmarks(track, endpoint)
                best = sorted(dot(reference, observed) / 8 for reference in centers)[-3:]
                return sum(best) / 3 - 0.15 * abs(1 - endpoint / typical)

            track.end = max(range(lower, upper + 1), key=similarity)
    return typical


def fit(tracks):
    """Learn three regularized maximum-margin projections in normalized space.
    A pooled detector and two distance-specific detectors share the contrasts.
    """
    typical = align_sentences(tracks)
    mean = [0.0] * DIMENSION  # each mel row is already centered
    scale = []
    for step in range(STEPS):
        age = (STEPS - 1 - step) * 4
        focus = max(0.20, min(1.0, (typical + 16 - age) / 16))
        for weight in (1.0, 0.85, 0.45):
            scale.extend([1 / (weight * focus)] * BANDS)
    labels, vectors = [], []

    def add(steps, t, label):
        vectors.append([x / s for x, s in zip(window_at(steps, t), scale)])
        labels.append(label)

    add(tracks[0].steps, 0, -1)  # silence
    for (group, i), track in zip(SPEC, tracks):
        if group == "talk":
            for t in range(4, len(track.rows) + 10, 6):
                add(track.steps, t, -1)
            continue
        label = 1 if i <= 5 else 2
        for shift in (-4, 0, 4):
            add(track.steps, track.end + shift, label)
        # Broaden the positive evidence to cover small shifts in spectral peaks.
        for direction in (-1, 1):
            varied = [[x * 0.7 + 0.3 * row[max(0, min(BANDS - 1, k + direction))]
                       for k, x in enumerate(row)] for row in track.rows]
            add(embeddings(varied), track.end, label)
        # A partial phrase should not trigger before the characteristic ending.
        add(track.steps, max(0, track.end - min(16, max(10, track.end // 3))), -1)
        if group == "word":
            # A rearranged internal interval can sound like the phrase while
            # changing its order. Contrast it at neighboring score positions.
            count = len(track.rows)
            span = max(4, round(count * 0.22))
            for part in range(5):
                begin = round((count - span) * part / 4)
                source = (begin + count // 2) % (count - span + 1)
                altered = track.rows.copy()
                altered[begin:begin + span] = track.rows[source:source + span]
                steps = embeddings(altered, tail=6)
                for shift in (-4, 1):
                    add(steps, count + shift, -2)
    size = len(vectors)
    gram = [[0.0] * size for _ in vectors]
    for i in range(size):
        for j in range(i + 1):
            gram[i][j] = gram[j][i] = 1.0 + dot(vectors[i], vectors[j])

    def projection(distance):
        # Dual coordinate ascent with a bounded soft margin and regularized bias.
        active = [i for i, label in enumerate(labels) if label < 0 or not distance or label == distance]
        alpha = [0.0] * size
        predicted = [0.0] * size
        for _ in range(60):
            change = 0.0
            for i in active:
                target = 1 if labels[i] > 0 else -1
                step = (1 - target * predicted[i]) / gram[i][i]
                # Synthetic near-misses carry less weight than observed speech.
                cap = 0.1 if labels[i] == -2 else 0.85
                update = min(cap, max(0.0, alpha[i] + step)) - alpha[i]
                if abs(update) <= 1e-9:
                    continue
                alpha[i] += update
                change = max(change, abs(update))
                row = gram[i]
                for j in active:
                    predicted[j] += target * update * row[j]
            if change < 1e-5:
                break
        signed = [a if label > 0 else -a for a, label in zip(alpha, labels)]
        return [dot(signed, column) for column in zip(*vectors)], sum(signed) + 0.5

    neurons = [projection(distance) for distance in (0, 1, 2)]
    weights = dict(mean=mean, scale=scale, w1=[v for row, _ in neurons for v in row],
                   b1=[b for _, b in neurons], w2=[0.5, 0.25, 0.25], b2=[0.0])

    # Calibrate on neighboring 80 ms decisions, allowing all four possible
    # positions of a 20 ms onset within one scoring cycle.
    project = predictor(weights)
    matched, contrasts = [], [project([0.0] * DIMENSION)]
    for (group, _), track in zip(SPEC, tracks):
        ordinary = group == "talk"
        first = 0 if ordinary else max(0, track.end - 12)
        last = len(track.rows) + 16 if ordinary else track.end + 12
        values = [project(track.window(t)) for t in range(first, last + 1)]
        pairs = [min(a, b) for a, b in zip(values, values[4:])]
        if ordinary:
            contrasts.append(max(pairs))
        else:
            matched.append(min(max(pairs[p::4]) for p in range(4)))
    negative = max(contrasts)
    positive = sorted(matched)[4]
    require(positive - negative >= 0.25 and positive > 0.6, BAD_FIT)
    center = negative + 0.62 * (positive - negative)
    gain = 7.0 / (positive - negative)
    weights["w2"] = [gain * w for w in weights["w2"]]
    weights["b2"] = [-center * gain]
    return weights


def predictor(weights):
    base, scale = weights["mean"], weights["scale"]
    rows = [weights["w1"][i:i + DIMENSION] for i in range(0, len(weights["w1"]), DIMENSION)]

    def evaluate(window):
        require(len(window) == DIMENSION and all(map(math.isfinite, window)), BAD_MODEL)
        normalized = [(x - m) / s for x, m, s in zip(window, base, scale)]
        values = [max(0.0, b + dot(row, normalized)) for row, b in zip(rows, weights["b1"])]
        result = dot(values, weights["w2"]) + weights["b2"][0]
        require(math.isfinite(result), BAD_MODEL)
        return result
    return evaluate


def counts(hidden):
    return {"mean": DIMENSION, "scale": DIMENSION, "w1": DIMENSION * hidden,
            "b1": hidden, "w2": hidden, "b2": 1}


def serialize(about, digest, weights):
    hidden = len(weights["b1"])
    header = dict(version=1, steps=STEPS, size=WIDTH, hidden=hidden, in_a_row=2,
                  phrase=about["phrase"], reading=about["reading"], sample_sha256=digest,
                  trainer=TRAINER, extractor=EXTRACTOR,
                  thresholds={"low": 0.82, "default": 0.68, "high": 0.52},
                  blocks=list(counts(hidden).items()))
    raw = json.dumps(header, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")
    require(2 <= len(raw) <= 16_384, BAD_MODEL)
    model = bytearray(HEADER_START + struct.pack("<I", len(raw)) + raw)
    for name, count in header["blocks"]:
        model.extend(struct.pack(f"<{count}f", *weights[name]))
    require(len(model) <= PROFILE_LIMIT, BAD_MODEL)
    return bytes(model)


def parse_profile(data, about, digest):
    """Read back the *serialized* floating point values, including rounding."""
    require(14 <= len(data) <= PROFILE_LIMIT and data[:8] == HEADER_START, BAD_MODEL)
    length, = struct.unpack_from("<I", data, 8)
    offset = 12 + length
    require(2 <= length <= 16_384 and offset <= len(data), BAD_MODEL)
    header = json_object(data[12:offset])
    require(set(header) == {"version", "steps", "size", "hidden", "in_a_row", "trainer", "extractor",
                            "phrase", "reading", "sample_sha256", "thresholds", "blocks"}, BAD_MODEL)
    for name in ("version", "steps", "size", "hidden", "in_a_row"):
        require(type(header.get(name)) is int, BAD_MODEL)
    require(header["version"] == 1 and header["steps"] == STEPS and header["size"] == WIDTH, BAD_MODEL)
    require(1 <= header["hidden"] <= 256 and 1 <= header["in_a_row"] <= 10, BAD_MODEL)
    require(header.get("trainer") == TRAINER and header.get("extractor") == EXTRACTOR, BAD_MODEL)
    require(header.get("phrase") == about["phrase"] and header.get("reading") == about["reading"]
            and header.get("sample_sha256") == digest, BAD_MODEL)
    thresholds = header.get("thresholds")
    require(type(thresholds) is dict and set(thresholds) == {"low", "default", "high"}, BAD_MODEL)
    for value in thresholds.values():
        require(type(value) in (int, float) and 0.3 <= value <= 1.0, BAD_MODEL)
    require(thresholds["high"] <= thresholds["default"] <= thresholds["low"], BAD_MODEL)
    layout = counts(header["hidden"])
    blocks = header.get("blocks")
    require(type(blocks) is list and len(blocks) == len(layout), BAD_MODEL)
    require(offset + sum(layout.values()) * 4 == len(data), BAD_MODEL)
    result = {}
    for pair in blocks:
        require(type(pair) is list and len(pair) == 2, BAD_MODEL)
        key, count = pair
        require(type(key) is str and type(count) is int and layout.get(key) == count, BAD_MODEL)
        require(key not in result, BAD_MODEL)
        values = struct.unpack_from(f"<{count}f", data, offset)
        require(all(math.isfinite(x) for x in values), BAD_MODEL)
        result[key] = values
        offset += 4 * count
    require(all(s > 0 for s in result["scale"]), BAD_MODEL)
    return header, result


def replay(tracks, header, weights):
    project = predictor(weights)
    hits = [0, 0, 0, 0]
    for (group, i), track in zip(SPEC, tracks):
        threshold = header["thresholds"]["high" if group == "talk" else "default"]
        streak = 0
        for t in range(0, len(track.rows) + 17, 4):
            score = 1 / (1 + math.exp(-max(-50.0, min(50.0, project(track.window(t))))))
            require(t > 0 or score < header["thresholds"]["high"], BAD_FIT)
            streak = streak + 1 if score >= threshold else 0
            if streak >= header["in_a_row"]:
                require(group != "talk", BAD_FIT)
                if t >= (len(track.rows) * 0.60 if group == "word" else 12):
                    hits[2 * (group == "sentences") + (i > 5)] += 1
                break
    require(min(hits) >= 3 and sum(hits[:2]) >= 7 and sum(hits[2:]) >= 7, BAD_FIT)
    return hits


def train(raw):
    self_test()
    about, digest, pcm = read_archive(raw)
    tracks = [Track(clip) for clip in pcm]
    data = serialize(about, digest, fit(tracks))
    header, weights = parse_profile(data, about, digest)
    return data, replay(tracks, header, weights)


def available_memory():
    """A conservative OS reading in bytes. Failure never reports readiness."""
    try:
        if sys.platform == "darwin":
            import ctypes
            system = ctypes.CDLL(None)
            info = (ctypes.c_uint32 * 64)()
            count = ctypes.c_uint32(len(info))
            # HOST_VM_INFO reports free, active, inactive and wired pages first.
            status = system.host_statistics(system.mach_host_self(), 2, info, ctypes.byref(count))
            if status or count.value < 4:
                return 0
            return info[0] * os.sysconf("SC_PAGE_SIZE")
        if sys.platform == "win32":
            import ctypes

            class Status(ctypes.Structure):
                _fields_ = [("length", ctypes.c_uint32), ("load", ctypes.c_uint32),
                            ("total", ctypes.c_uint64), ("available", ctypes.c_uint64),
                            ("other", ctypes.c_uint64 * 5)]
            status = Status()
            status.length = ctypes.sizeof(status)
            if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
                return 0
            return status.available
        return max(0, os.sysconf("SC_AVPHYS_PAGES")) * max(0, os.sysconf("SC_PAGE_SIZE"))
    except (AttributeError, ImportError, OSError, ValueError):
        return 0


def preflight(destination, directory):
    require(destination in DESTINATIONS, "Select the approved destination. / 承認した学習先を選んでください。")
    runtime = tuple(sys.version_info[:2])
    require((3, 10) <= runtime <= (3, 14), "Use Python 3.10–3.14. / Python 3.10〜3.14 が必要です。")
    disk = shutil.disk_usage(directory).free // 1_000_000
    memory = available_memory() // 1_000_000
    require(disk >= 3000, "Free at least 3 GB of storage. / 3 GB 以上の空き容量が必要です。")
    require(memory >= 1500, "Cannot confirm 1.5 GB of free RAM. / 1.5 GB の空きメモリを確認できません。")
    require(os.access(directory, os.W_OK), "Choose writable storage. / 書き込み可能な場所を選んでください。")
    self_test()
    return dict(version=TRAINER, extractor=EXTRACTOR, destination=destination,
                python=list(runtime), disk_mb=disk, memory_mb=memory,
                self_test=True, checked_at=int(time.time()))


class Command(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Check the command with --help. / --help で使い方を確認してください。\n")


def main():
    parser = Command(description="MusePad offline phrase trainer / オフライン呼びかけ学習")
    tasks = parser.add_subparsers(dest="action", required=True)
    for name in ("preflight", "train"):
        task = tasks.add_parser(name)
        task.add_argument("--destination", choices=DESTINATIONS, required=True)
        if name == "train":
            task.add_argument("archive", type=Path)
            task.add_argument("result", type=Path)
    args = parser.parse_args()
    if args.action == "preflight":
        print(json.dumps(preflight(args.destination, Path.cwd()), separators=(",", ":")))
        return 0

    require(args.archive.name == ARCHIVE_NAME and not args.archive.is_symlink()
            and args.archive.is_file(), BAD_ARCHIVE)
    require(args.result.suffix == ".mrwake" and not args.result.exists() and not args.result.is_symlink(),
            "Choose a new .mrwake filename. / 新しい .mrwake 名を選んでください。")
    preflight(args.destination, args.result.parent)
    with args.archive.open("rb") as source:
        raw = source.read(ARCHIVE_LIMIT + 1)
    model, hits = train(raw)
    # An exclusive create protects any previous model. No extracted recordings
    # or training intermediates are written to disk.
    with open(args.result, "xb", opener=lambda name, flags: os.open(name, flags, 0o600)) as out:
        out.write(model)
    print(f"Saved / 保存済み ({len(model)} bytes). Enrollment replay only / 登録音声での確認のみ")
    print(f"Word / 単独 {sum(hits[:2])}/10, request / 依頼 {sum(hits[2:])}/10, talk / 日常の誤反応 0/5.")
    print("Not authentication. Delete remote copies after use. / 本人認証はできません。使用後は転送先のコピーを削除してください。")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except TrainingError as problem:
        sys.exit(str(problem))
    except (OSError, ValueError, struct.error, EOFError, RuntimeError,
            zipfile.BadZipFile, zipfile.LargeZipFile, OverflowError, MemoryError):
        sys.exit("Check the sample file, memory and write access. / ファイル、メモリ、書き込み権限を確認してください。")
