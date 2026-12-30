# MusePad の外部学習ツール

このツールは希望した方だけが使う、呼びかけの学習用です。すべての計算は所有者が選んだ学習先で行います。声の似ている人や録音でも反応する可能性があります。本人確認には使えません。端末だけで練習した音声、ラベル、特徴量を渡さないでください。

1. 所有者と、ペアリング中の VM または所有者のコンピュータのどちらで学習するかを決めます。MusePad と一緒に入手した信頼できる `musepad_trainer.py` を、本人だけが読める同期対象外の作業フォルダに置きます。録音の添付ファイルに含まれているプログラムは実行しないでください。
2. 録音する前に、次の「事前確認」を選んだ学習先で実行します。必要なものは Python 3.10〜3.14、3 GB 以上の空き容量と 1.5 GB 以上の空きメモリです。学習用の追加ファイルやパッケージのダウンロードはありません。出力の JSON を自分で iPad に入力します。有効期限は1時間です。学習先の本人確認や送信への同意は別に必要です。
3. 呼びかけと読み方、学習先、バージョン、選んだチャットを確認し、録音に同意してください。近くで13回、約2 m 離れて12回録音します。送信前に添付先をもう一度確認してください。送信の許可は録音の許可とは別です。選択したチャットに音声25件が届きます。自分のコンピュータを使う場合も、選んだチャットにはファイルが残り得ます。所有者がそのチャットから承認済みのコンピュータに移してください。
4. 受け取った `wake-word-voice.zip` は展開せずに「学習」を実行します。表示されるのは同じ録音での再判定結果です。失敗した場合は、静かな場所で区別しやすい言葉を録音し直してください。未確認の送信を自動的に繰り返さないでください。
5. 承認された方法で、`result.mrwake` を現在のペアリング先 VM から iPad に渡せる場所に置きます。既存の設定は、端末での検証後に所有者が「変更」を押すまで維持してください。使用後は受け渡し先の ZIP、録音、モデルの一時コピーの削除を依頼してください。iPad での削除だけでは送信済みのデータの消去は保証されません。

## 事前確認 / Preflight

Run in a private working directory on the owner-approved destination. Use the same destination argument for both commands. For a personal computer substitute `owner-computer` for `paired-vm`.

```sh
python3 -I -B musepad_trainer.py preflight --destination paired-vm
```

Use the trusted script distributed with MusePad and a standard Python 3.10–3.14 runtime. Reserve 3 GB of storage and 1.5 GB of free memory. The program checks writable storage and OS-reported free resources. A VM or container quota can be lower than the host reading. No model weights, training corpus or packages are fetched. The new fixed extractor ships in both this script and the app.

A successful check prints one short JSON object. Paste it locally on the iPad before offering recording. It expires after one hour and allows at most one minute of forward clock skew. Check again before sending if it expired. The report describes prerequisites. The owner must separately confirm the actual destination, trainer version, phrase and chat. The report has no credentials, signature or proof of host identity.

## 学習 / Training

Use only the owner-approved attachment from the selected chat. Recording and transfer require separate decisions. For the personal computer route the owner manually retrieves the attachment from that chat. Keep it out of backups and shared folders. The script has no network or microphone functions. Keep the ZIP closed and never execute anything delivered with it.

```sh
python3 -I -B musepad_trainer.py train --destination paired-vm wake-word-voice.zip result.mrwake
```

The trainer checks available resources again. It reads the 25 bounded WAVs in memory, learns a profile and checks the serialized result against the original samples before writing a new file. An existing result is never overwritten. The reported counts describe enrollment replay. New speech, distance and room noise can change results. Similar voices or a recording may trigger a call. This feature cannot establish identity. Keep private on-iPad practice entirely separate.

Make the resulting file available through the paired VM using the owner's authorized file exchange. Invite the owner to review the proposed phrase. The iPad checks it against the retained samples before a separate local Change decision. Keep the previous working choice if anything fails. After use, request removal of the remote archive, sample copies and temporary model. A service may retain messages under its own policy.

## Format and validation

- Trainer `musepad-1` uses the fixed feature model `musepad-mel-1`. Profiles for another feature model are unsupported. No executable graph, plug-in, model deserializer or external dependency is required.
- The attachment is a stored ZIP32 of at most 2 MiB. It contains UTF-8 `about.json` and 25 numbered mono 16 kHz PCM16LE WAVs. The sample binding is the lowercase SHA-256 of concatenated complete WAV bytes in capture order. The order is word 01–05, sentences 01–05, talk 01–03, word 06–10, sentences 06–10, talk 04–05. This binds the enrollment and detects accidental changes. It cannot authenticate a trainer.
- The acoustic model uses a 20 ms Hann analysis, 32 triangular mel bands from 60 to 3,800 Hz and centered log powers. Each 80 ms it pools the most recent 4 frames, preceding 12 frames and remaining 60 frames into 96 values. Sixteen chronological steps provide 1,536 inputs. A fresh live stream requires 2.72 seconds of actual input. Only training and offline replay simulate quiet context around trimmed clips.
- The helper locates the phrase prefix in each request by comparing time-normalized spectral landmarks. Three maximum-margin projections use all examples, nearby positives and distant positives respectively. They share ordinary speech and incomplete phrases as contrasts. It calibrates the output from adjacent scores at four input alignments. The result uses a ReLU hidden layer and logistic output. The thresholds are 0.82, 0.68 and 0.52 for low, normal and high sensitivity, with two consecutive scores and a two-second guard.
- A data-only `.mrwake` has the `MRWAKE1` marker, line feed, little-endian JSON length, UTF-8 header and exactly the declared finite Float32LE blocks. The header also requires `trainer`, `extractor`, `reading` and `sample_sha256`. Use the declared order and row-major weights. Standardization is `(x - mean) / scale`, with strictly positive scale.
- The app independently checks its compiled extractor against 96 reference values. For installation it checks the exact label and sample binding, then replays all groups. It requires at least three of five activations in each positive group at each distance, seven of ten in each positive group overall, and no high-sensitivity activation on silence or the five contrasts. Passing enrollment replay does not establish performance on independent human speech.

## Synthetic verification

Run `python3 -I -B test_trainer.py -v` from this folder. Tests use generated signals only. The reference calculation uses a separate direct complex DFT. For the optional macOS Swift package cross-check, run the following from the parent product folder using a fresh temporary directory. The Swift test reads the freshly trained file, checks time-series scores and generates its own ZIP. The final Python check compares every WAV byte and replays the result. The directory contains synthetic test data only and can be discarded afterward.

```sh
set -e
export MUSEPAD_TRAINER_DIRECTORY="$(mktemp -d)"
python3 -I -B Trainer/test_trainer.py prepare "$MUSEPAD_TRAINER_DIRECTORY"
swift test
python3 -I -B Trainer/test_trainer.py verify "$MUSEPAD_TRAINER_DIRECTORY"
```
