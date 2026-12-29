"""Only synthetic, integer-defined test signals. Run with python3 -I -B."""
import cmath
import hashlib
import importlib.util
import io
import json
import math
from pathlib import Path
import struct
import sys
import tempfile
import unittest
import zipfile

SCRIPT = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("musepad_trainer", SCRIPT / "musepad_trainer.py")
trainer = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(trainer)


def dft_reference():
    """Independent full complex DFT, HTK-mel mapping and direct pooling."""
    edge_low, edge_high = (2595 * math.log10(1 + hz / 700) for hz in (60, 3800))
    edge = [700 * (10 ** ((edge_low + i * (edge_high - edge_low) / 33) / 2595) - 1)
            for i in range(34)]
    coefficients = [[cmath.exp(-2j * math.pi * k * n / 320) for n in range(320)] for k in range(77)]
    outputs = []
    for row in range(76):
        def sample(index):
            code = index * (31 + 19 * (row % 7)) % 4093
            code += 40 * (index * (17 + 5 * (row >> 2)) % 251)
            return code - 7046
        audio = [sample(n + 320 * row) for n in range(320)]
        framed = [(audio[n] - .94 * audio[max(n - 1, 0)]) * math.sin(n * math.pi / 319) ** 2
                  for n in range(320)]
        power = [abs(sum(value * basis for value, basis in zip(framed, freq))) ** 2
                 for freq in coefficients]
        bands = []
        for i in range(32):
            weights = []
            for k in range(77):
                if k * 50 <= edge[i + 1]:
                    w = (k * 50 - edge[i]) / (edge[i + 1] - edge[i])
                else:
                    w = (edge[i + 2] - k * 50) / (edge[i + 2] - edge[i + 1])
                weights.append(max(0, w))
            bands.append(sum(x * w for x, w in zip(power, weights)) / sum(weights))
        log = [math.log(p + max(1e5, max(bands) * .0003)) for p in bands]
        residual = [value - sum(log) / 32 for value in log]
        outputs.append([v / math.hypot(2, *residual) for v in residual])
    return [sum(column) / len(column)
            for group in (outputs[72:], outputs[60:72], outputs[:60])
            for column in zip(*group)]


ABOUT = {"version": 1, "phrase": "そらのこえ", "reading": "そらの こえ"}
PHASE_0 = (-6, 61, -5, -291, 237, 657, -1090, -1004, 4964, 9338, 4964, -1004, -1090, 657, 237, -291, -5, 61, -6, 0)
PHASE_1 = (-3, 16, 77, -175, -165, 656, -17, -1731, 1446, 8088, 8088, 1446, -1731, -17, 656, -165, -175, 77, 16, -3)
BANDS = ((380, 1350, 2440), (590, 2110, 2820), (330, 1090, 2280),
         (775, 1670, 2650), (415, 2470, 3160), (815, 1210, 2340),
         (260, 1810, 2210), (530, 1020, 3080), (640, 1890, 2390))


def synthetic(group, index, detune=0, extra=0):
    """Deterministic changing spectral peaks, no speech or music samples."""
    far = index > (3 if group == "talk" else 5)
    word = 32 + 2 * ((index - 1) % 5) + extra
    count = word + (20 + index if group == "sentences" else 0)
    offset = (index * 13) % 23 + detune
    result = []
    for row in range(count):
        segment = row * 5 // word
        if group == "talk":
            segment = (segment * 2 + index + 3) % 9
        elif row >= word:
            segment = 5 + (index + (row - word) // 6) % 4
        frequencies = BANDS[segment]
        for sample in range(row * 480, (row + 1) * 480):
            value = (sample * 37 + index * 113) % 173 - 86
            for strength, freq in zip((4, 3, 2), frequencies):
                phase = sample * (freq + offset) * 4096 // 24000 % 4096
                value += strength * (abs(phase - 2048) - 1024)
            result.append(value // 2 if far else value)
    return result


def export_wave(samples):
    result = []
    for start in range(0, len(samples), 480):
        block = samples[start:start + 480]
        extended = [block[0]] * 9 + block + [block[-1]] * 10
        for i in range(len(block) * 2 // 3):
            middle = i * 3 // 2
            mask = PHASE_1 if i & 1 else PHASE_0
            value = sum(a * b for a, b in zip(mask, extended[middle:middle + 20]))
            result.append(max(-32768, min(32767, (value + 8192) // 16384)))
    size = len(result) * 2
    header = struct.pack("<4sI8sIHHIIHH4sI", b"RIFF", size + 36, b"WAVEfmt ", 16,
                         1, 1, 16000, 32000, 2, 16, b"data", size)
    return header + struct.pack(f"<{len(result)}h", *result)


def fixtures():
    return dict(zip(trainer.NAMES, (export_wave(synthetic(*item)) for item in trainer.SPEC)))


def archive(waves, about=ABOUT):
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as stored:
        stored.writestr(zipfile.ZipInfo("about.json"), json.dumps(about, ensure_ascii=False))
        for name, wave in waves.items():
            stored.writestr(zipfile.ZipInfo(name), wave)
    return buffer.getvalue()


def expected_scores(track, weights):
    project = trainer.predictor(weights)
    return [1 / (1 + math.exp(-project(track.window(t))))
            for t in range(0, len(track.rows) + 17, 4)]


def prepare(directory):
    """Generate the inputs for the optional macOS SwiftPM interop test."""
    raw = archive(fixtures())
    model, hits = trainer.train(raw)
    about, digest, pcm = trainer.read_archive(raw)
    _, weights = trainer.parse_profile(model, about, digest)
    predictions = {name: expected_scores(trainer.Track(clip), weights)
                   for name, clip in zip(trainer.NAMES, pcm) if name in
                   {"word/01.wav", "sentences/08.wav", "talk/04.wav"}}
    with (directory / "reference.mrwake").open("xb") as out:
        out.write(model)
    with (directory / "expected.json").open("x") as out:
        json.dump(predictions, out, separators=(",", ":"))
    print(f"Generated synthetic MusePad fixture. Bytes {len(model)}, replay {hits}, false positives 0/5.")


def verify(directory):
    """The iPad test wrote the outgoing ZIP from its independent 24 kHz signals."""
    with (directory / trainer.ARCHIVE_NAME).open("rb") as source:
        raw = source.read(trainer.ARCHIVE_LIMIT + 1)
    about, digest, recordings = trainer.read_archive(raw)
    trainer.require(about == ABOUT)
    with zipfile.ZipFile(io.BytesIO(raw)) as stored:
        trainer.require(stored.namelist() == ["about.json", *trainer.NAMES])
        for name, wave in fixtures().items():
            trainer.require(stored.read(name) == wave)
    model = (directory / "reference.mrwake").read_bytes()
    header, weights = trainer.parse_profile(model, about, digest)
    hits = trainer.replay([trainer.Track(clip) for clip in recordings], header, weights)
    trainer.require(hits == [5, 5, 5, 5])
    print("Swift ZIP verified. All 25 exported WAVs match byte for byte. Profile replay 20/20, false positives 0/5.")


def stress(tracks, weights, threshold=0.68):
    """Time shifts and synthetic confusables. Counts have no human interpretation."""
    project = trainer.predictor(weights)
    limit = math.log(threshold / (1 - threshold))

    def times(rows):
        steps = trainer.embeddings(rows, tail=16)
        # Two adjacent 80 ms scores, each possible alignment of the onset.
        scores = [project(trainer.window_at(steps, t)) for t in range(len(steps))]
        return [next((i for i in range(4 + phase, len(steps), 4)
                      if min(scores[i - 4], scores[i]) >= limit), None)
                for phase in range(4)]

    latencies = []
    substitutions = []
    permutations = []
    for (kind, index), track in zip(trainer.SPEC, tracks):
        if kind != "talk":
            true_end = 32 + 2 * ((index - 1) % 5)
            latencies.extend((hit - true_end) * 20 for hit in times(track.rows) if hit is not None)
        if kind != "word":
            continue
        n = len(track.rows)
        parts = [track.rows[n * i // 5:n * (i + 1) // 5] for i in range(5)]
        for i in range(5):
            changed = parts.copy()
            changed[i] = parts[(i + 2) % 5]
            substitutions.extend(times(sum(changed, [])))
        for order in ((4, 3, 0, 2, 1), (1, 3, 2, 4, 0), (0, 4, 1, 3, 2),
                      (2, 4, 3, 0, 1), (0, 2, 4, 1, 3)):
            permutations.extend(times(sum([parts[i] for i in order], [])))
    return (latencies, sum(x is not None for x in substitutions), sum(x is not None for x in permutations))


class FeatureTests(unittest.TestCase):
    def test_independent_reference(self):
        values = dft_reference()
        actual = trainer.embeddings([trainer.mel(frame) for frame in trainer.probe()])[-1]
        self.assertEqual(len(values), 96)
        self.assertEqual(len(actual), 96)
        for direct, optimized, rounded in zip(values, actual, trainer.REFERENCE):
            self.assertAlmostEqual(direct, optimized, places=10)
            self.assertAlmostEqual(direct, rounded, places=8)

    def test_timing_direction(self):
        rows = [[float(i)] * 32 for i in range(1, 77)]
        feature = trainer.embeddings(rows)[76]
        self.assertEqual(feature, [74.5] * 32 + [66.5] * 32 + [30.5] * 32)
        self.assertEqual(trainer.mel([0] * 320), [0] * 32)
        for bad in ([0] * 319, [math.nan] * 320, [32768] * 320):
            with self.assertRaises(trainer.TrainingError):
                trainer.mel(bad)

    def test_label(self):
        self.assertTrue(trainer.valid_label("ねえ ミューズ", "ねえ ミューズ"))
        self.assertTrue(trainer.valid_label("あ" * 20, "あっきー"))
        for label in ("", "呼び|かけ", " ここ", "あ" * 21, "x\nb"):
            self.assertFalse(trainer.valid_label(label, "ねえ ミューズ"))
        for reading in ("あい", "ぁゃぃぇ", "あ" * 13, "abc", "あい　うえ", "あ  いうえ"):
            self.assertFalse(trainer.valid_label("呼びかけ", reading))

    def test_preflight(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        with (patch.object(trainer, "available_memory", return_value=1_500_000_000) as memory,
              patch.object(trainer.shutil, "disk_usage", return_value=SimpleNamespace(free=3_000_000_000)) as disk,
              patch.object(trainer.sys, "version_info", (3, 10)),
              patch.object(trainer.time, "time", return_value=1_800_000_010)):
            receipt = trainer.preflight("paired-vm", SCRIPT)
            self.assertEqual(receipt["checked_at"], 1_800_000_010)
            self.assertEqual(receipt["destination"], "paired-vm")
            self.assertEqual(receipt["python"], [3, 10])
            self.assertEqual(receipt["disk_mb"], 3000)
            self.assertEqual(receipt["memory_mb"], 1500)
            self.assertEqual(receipt["extractor"], "musepad-mel-1")
            self.assertTrue(receipt["self_test"])
            for runtime in ((3, 9), (3, 15), (4, 10)):
                with patch.object(trainer.sys, "version_info", runtime), self.assertRaises(trainer.TrainingError):
                    trainer.preflight("owner-computer", SCRIPT)
            with patch.object(trainer.sys, "version_info", (3, 14)):
                self.assertTrue(trainer.preflight("owner-computer", SCRIPT)["self_test"])
            with self.assertRaises(trainer.TrainingError):
                trainer.preflight("other", SCRIPT)
            with patch.object(trainer, "REFERENCE", [0] * 96), self.assertRaises(trainer.TrainingError):
                trainer.preflight("owner-computer", SCRIPT)
            memory.return_value = 1_499_999_999
            with self.assertRaises(trainer.TrainingError):
                trainer.preflight("paired-vm", SCRIPT)
            memory.return_value = 1_500_000_000
            disk.return_value = SimpleNamespace(free=2_999_999_999)
            with self.assertRaises(trainer.TrainingError):
                trainer.preflight("paired-vm", SCRIPT)


class EnrollmentTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.waves = fixtures()
        cls.raw = archive(cls.waves)
        cls.model, cls.hits = trainer.train(cls.raw)
        cls.about, cls.digest, cls.pcm = trainer.read_archive(cls.raw)
        cls.header, cls.weights = trainer.parse_profile(cls.model, cls.about, cls.digest)

    def test_end_to_end(self):
        self.assertEqual(self.about, ABOUT)
        self.assertEqual(self.hits, [5, 5, 5, 5])
        self.assertEqual(len(self.pcm), 25)
        self.assertLess(len(self.model), trainer.PROFILE_LIMIT)
        self.assertEqual(self.header["in_a_row"], 2)
        self.assertEqual(self.header["size"], 96)
        self.assertEqual(self.header["steps"], 16)
        self.assertEqual(self.header["hidden"], 3)
        self.assertEqual(self.header["sample_sha256"], hashlib.sha256(b"".join(self.waves.values())).hexdigest())

    def test_score_input_shape(self):
        predict = trainer.predictor(self.weights)
        for bad in ([0] * 1535, [0] * 1537, [math.nan] * 1536, [math.inf] * 1536):
            with self.assertRaises(trainer.TrainingError):
                predict(bad)

    def test_order_and_onset_stress(self):
        tracks = [trainer.Track(clip) for clip in self.pcm]
        latency, substitutions, reorderings = stress(tracks, self.weights)
        self.assertEqual(len(latency), 80)
        self.assertEqual(reorderings, 0)
        self.assertLess(substitutions, 60)
        self.assertGreaterEqual(min(latency), -120)
        self.assertLessEqual(max(latency), 160)

    def test_unseen_perturbations(self):
        # Different speed and spectral peaks, kept out of training.
        tracks = [trainer.Track(trainer.samples_from_wave(export_wave(synthetic(g, i, 35, 3))))
                  for g, i in trainer.SPEC]
        self.assertEqual(trainer.replay(tracks, self.header, self.weights), [5, 5, 5, 5])
        other = trainer.fit(tracks)
        self.assertGreater(sum(abs(a - b) for a, b in zip(self.weights["w1"], other["w1"])), 0.1)

    def test_overlapping_contrasts_are_rejected(self):
        tracks = [trainer.Track(clip) for clip in self.pcm]
        for n, (group, _) in enumerate(trainer.SPEC):
            if group == "talk":
                tracks[n] = tracks[0]
        with self.assertRaises(trainer.TrainingError):
            trainer.replay(tracks, self.header, self.weights)

    def test_data_only_validation(self):
        wave = self.waves["word/01.wav"]
        for bad in (wave[:-1], wave + b"xx", wave[:24] + struct.pack("<I", 24000) + wave[28:],
                    wave[:22] + b"\x02\x00" + wave[24:], wave[:44] + bytes(len(wave) - 44)):
            with self.assertRaises(trainer.TrainingError):
                trainer.samples_from_wave(bad)
        entries = self.waves.copy()
        entries["../01.wav"] = entries.pop("word/01.wav")
        for bad in (archive(entries), archive(self.waves, dict(ABOUT, version=True)),
                    archive(self.waves, dict(ABOUT, other=True)),
                    self.raw + b"\0", self.raw[:-4], bytes(trainer.ARCHIVE_LIMIT + 1)):
            with self.assertRaises(trainer.TrainingError):
                trainer.read_archive(bad)
        with self.assertRaises(trainer.TrainingError):
            trainer.json_object(b'{"version":1,"version":2}')

    def test_bad_profile_fields(self):
        length, = struct.unpack_from("<I", self.model, 8)
        payload = self.model[12 + length:]
        def changed(**fields):
            raw = json.dumps(dict(self.header, **fields), ensure_ascii=False).encode()
            return b"MRWAKE1\n" + struct.pack("<I", len(raw)) + raw + payload
        invalid = [
            self.model[1:], self.model[:-1], self.model + b"\0",
            self.model[:-4] + struct.pack("<f", math.nan),
            self.model[:-4] + struct.pack("<f", math.inf),
            self.model[:8] + struct.pack("<I", 16_385) + self.model[12:],
            changed(trainer="other"), changed(extractor="other"), changed(phrase="違う"),
            changed(sample_sha256="0" * 64), changed(size=95), changed(steps=15),
            changed(version=True), changed(version=2), changed(hidden=257), changed(hidden=0),
            changed(in_a_row=11), changed(in_a_row=0), changed(blocks=[["b2", 1]] * 6),
            changed(thresholds={"low": 1, "default": 0.5, "high": 0.29}),
            changed(thresholds={"low": 1, "default": math.nan, "high": 0.3}),
        ]
        for bad in invalid:
            with self.assertRaises(trainer.TrainingError):
                trainer.parse_profile(bad, self.about, self.digest)

    def test_explicit_files_only(self):
        from contextlib import redirect_stdout
        from unittest.mock import patch
        with tempfile.TemporaryDirectory(dir=SCRIPT) as folder:
            directory = Path(folder)
            recording = directory / trainer.ARCHIVE_NAME
            target = directory / "result.mrwake"
            recording.write_bytes(self.raw)
            command = ["musepad_trainer.py", "train", "--destination", "paired-vm", str(recording), str(target)]
            with (patch.object(trainer.sys, "argv", command),
                  patch.object(trainer, "preflight", return_value=None) as checked,
                  redirect_stdout(io.StringIO()) as output):
                self.assertEqual(trainer.main(), 0)
                checked.assert_called_once_with("paired-vm", directory)
                self.assertEqual(target.read_bytes(), self.model)
                with self.assertRaises(trainer.TrainingError):
                    trainer.main()
            self.assertNotIn(ABOUT["phrase"], output.getvalue())
            self.assertNotIn(folder, output.getvalue())
            self.assertEqual(set(directory.iterdir()), {recording, target})


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] in ("prepare", "verify"):
        operation = prepare if sys.argv[1] == "prepare" else verify
        operation(Path(sys.argv[2]))
    else:
        unittest.main()
