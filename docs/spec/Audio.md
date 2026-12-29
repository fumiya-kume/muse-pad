# MusePad voice, listening and music

This is a product specification. It describes the behavior an owner or a paired Muse can observe. It also identifies which functions depend on the device, the owner's choices, available services and media supplied by the owner. A capability may be advertised only when it works. Where iPadOS limits a function, name the supported alternative in the app and in the device guide.

Use Link.md for pairing, trusted VM access and message envelopes. Realtime.md defines the voice and video transports. The room and experience briefs describe controls, permissions, lock, presence and phone interactions. Space.md defines the widget inventory. The terms `muserooms.call` and `muserooms.guide` below are compatibility identifiers on the wire. Use MusePad in visible copy.

## What the owner controls

| Choice | Initial behavior and effect |
| --- | --- |
| Conversation | Voice, with video as a separate choice where available. Main is the initial chat. Switching chat affects the next call. |
| Wake listening | Offer “Hey Muse” in setup. Listening can become active only after the owner enables it and grants the required permissions. On a new iPad leave the microphone closed before that choice. Show the chosen setting and whether the device is actually listening separately. A tap can start a call when wake listening is off. |
| Sensitivity | Low, Normal, High. Default Normal, including unknown saved values. Keep the choice across launches. Explain that High may trigger more often. Offer controls only for a detector that can honor them. |
| Time to answer | Standard, with Short and Long alternatives. These durations are specified below. |
| Voice shortcuts | On. The owner can disable all shortcuts or individual built-in actions and remove saved phrases. A choice persists after relaunch. |
| Privacy | No linked-device requirement initially. A required device must be verifiably connected for a new conversation to begin or an existing one to continue. A failed check blocks tap, wake and incoming conversations. |
| Music | Disconnected until the owner enables the Music integration. The owner decides whether Muse can read metadata or control playback. Explain that choice before granting access. Never open a library or replace a queue in response to a permission request alone. |
| Microphone lock | Off initially. Holding the in-app control for about 0.8 seconds toggles it. An accessible explicit toggle gives the same result. Locking cancels capture immediately. A slash and a short visible warning explain a blocked attempt. This setting survives resting and waking. No remote command unlocks it. |

Provide Japanese and English UI with text or accessibility equivalents for every sound and color. Permission prompts for microphone, on-device speech recognition and music library are independent and occur at the first intentional use of each. The system purpose strings are `NSMicrophoneUsageDescription`, `NSSpeechRecognitionUsageDescription` and `NSAppleMusicUsageDescription`. Video is receive-only and requires no camera permission. Denying optional recognition leaves tap-to-talk and text available. A denied microphone leaves text, reading and settings available. Explain how to recover without repeatedly asking on every activation.

Report the owner's wake choice in `wake_word_enabled` and the actual running state in `wake_listening_active` wherever those health fields are exposed. An enabled listener may be temporarily inactive. Report `hardware_mic_muted` only if the hardware state is genuinely known. Show app mute separately.

Only one foreground conversation, incoming invitation or training recording can own the microphone. Stop the listener during a call, enrollment, private confirmation that forbids listening, an incompatible audio interruption, app backgrounding or an OS lock. Resume from a fresh permission and owner check. Manual sleep suppresses listening. Inactivity dimming may keep an already permitted listener in the foreground. A first tap on either resting display wakes it and consumes the tap. Never activate background audio solely to keep the display running. Never intercept system power or hardware mute controls. A route change, silence or a disabled app mic is not proof of a physical mute. Distinguish an unavailable route from intentional app mute. Do not announce that a nearby phone was authenticated solely because an audio route exists.

Unpairing, loss of the authorized owner or re-pairing even to the same account clears that pairing's captions, side chats, selected personal wake data, recordings, shortcuts, queue cache, duplicate guards and pending confirmations. Preserve nonpersonal display and call preferences. Do not record microphone samples or transcripts in logs. Temporary conversation audio belongs in memory. Protect training files and personal configuration with device-only storage, complete file protection, no backup and owner isolation. No audio from standby is sent to a service. Messages sent to Muse remain subject to that service's retention. Local deletion alone cannot guarantee remote erasure.

## Starting and ending a conversation

### Admission and wake timing

From the room, tapping the character or the last-conversation card starts a call. Scrolling that card never calls. A spoken wake phrase works from listening standby and from permitted automatic rest. A new tap while Muse speaks interrupts the response. The red end button cancels from any active phase including connection setup.

A disconnected device explains why it cannot call. When online but reconnecting, a blocked attempt requests reconnection and gives brief feedback. Once service returns, do not send stale microphone data or start an earlier failed call. A resting VM may be woken by an intentional request to talk. Receiving an ordinary connection status update is never consent to start talking. A missing or damaged chat destination blocks calling until clarified.

The indicator passes through connecting, listening, processing, speaking and listening again. Pair the indicator with an observable room pose and a subtle sound-level response. The user must be able to tell when recording is possible even without audio. The screen stays awake during the conversation.

| Start case | Expected result |
| --- | --- |
| Tap | Give an original short connection cue immediately. Suppress microphone input during the cue, allowing for its tail. Aim for about half a second, at least 340 ms and at least 70 ms beyond the actual cue. If a separate ready cue is used, exclude it for about 190 ms. |
| Wake followed immediately by speech | Preserve the request, including its soft initial consonants. Suppress the cue. A continuous voice for roughly 400 ms after recognition is sufficient to treat it as one utterance. |
| Wake, pause, then speech | A gap of about 120 ms separates the phrase. Around 80 ms of continued speech starts the request. Keep the first quiet syllable, omit the wake phrase where separable and do not sound a cue over a possible word. |
| Wake only | After roughly 700 ms of quiet following recognition give the connection cue, then listen. If no words follow, the normal first-speech timeout applies. |
| False activation or cancellation | Do not retain audio for the next call. An end cue and roughly 1 second of guard time prevent immediate retriggering. A slow closing task must not block future starts forever. After 8 seconds release its local admission hold and keep unresolved remote cleanup separate. |

Keep any short local analysis history private. For recognition latency allow up to about 1.28 seconds of volatile wake context, with 280 ms of tolerance for a pause already beginning. Do not attach a generic pre-wake recording to a turn. During admission retain at most one second of explicitly permitted post-phrase speech for delivery once the conversation opens. Discard this speech on denial, timeout or cancellation. If iPad transcription returns an entire one-breath command only as text, submit just the confirmed post-phrase request through the text route. Avoid sending a clipped recording as well. Label text-based wake matching separately from an owner-trained voice detector.

### In-call behavior

Use the paired device identity and selected chat for the whole conversation. Hold input until admission succeeds. Audio for real-time voice is mono 24 kHz signed 16-bit little-endian PCM, 1–960 samples per packet, normally 40 ms. Bound each incoming chunk to 4 seconds and queued output and pending unconfirmed replies to 5 seconds each. Keep an active stream paced during pauses. The server determines turn boundaries. Never treat an individual caption ending or response completion as a hangup.

The default is half duplex. Suppress the live microphone while the device is playing audible voice. A playback level of 300 RMS in signed 16-bit units marks audible output. Allow the measured output latency, a 200 ms safety gap and measured input latency before resuming capture. Clamp each latency to 0–2 seconds and count an unavailable measurement as zero. Never replay input captured during suppression. An explicit tap to interrupt flushes old audio and caption fragments, cancels the outstanding reply where supported, and opens the next turn. Ignore callbacks from earlier calls after replacement, interruption or hangup.

Video mode uses the negotiated incoming video and two-way audio channel. Display the remote picture fitted to its frame without distortion. Keep a still avatar or a legible fallback until the stream produces frames. A short video stall alone does not hang up working audio. Permit local interruption even when remote cancellation is unavailable. A video call sends silence during playback and for 300 ms plus input latency afterwards. No microphone transcription or shortcuts should be promised on a transport that lacks those events. If video cannot be negotiated, explain the failure and offer voice. Do not pass off a room clip as live video.

If a separate voice-note fallback is offered, label it clearly. Send a single bounded mono WAV attachment of 1 byte to 2 MiB. A practical iPad recording profile is 16 kHz PCM16, at most 55 seconds, with automatic submission after one second of quiet following actual speech. Discard a silent capture and support manual stop and cancellation. Use the service's spoken reply when requested and available. Show the text even if playback fails. An optional local read-aloud must be identified as synthetic device speech. An uncertain delivery may already have arrived and must never trigger automatic duplicate submission.

### Silence and time limits

| Time preset | Before first speech | After speech or normal reply | When Muse asked a question |
| --- | --- | --- | --- |
| Short | 7 s | 10 s | 20 s |
| Standard | 7 s | 15 s | 30 s |
| Long | 14 s | 30 s | 60 s |

Count idle time only when ready for the owner. An ongoing turn, pending work, queued speech, audible reply or relevant new chat message resets the waiting period. Start the next full interval after all audible output drains. In particular an answer longer than the interval must play through. Quiet user speech at a level of at least 120 RMS in signed 16-bit units for at least 80 ms counts as activity. This threshold is for timing only and must not discard low-level speech.

For a question, consider only the end of Muse's last reply. Ignore trailing spaces, periods, exclamation marks, closing quotes, closing parentheses and ellipses. A question mark in either width or a Japanese ending such as 「ですか」「ますか」「しょうか」 selects the question wait. A question in the owner's caption is irrelevant. Show a visible countdown for the last five seconds, rounded up, and clear it as soon as activity returns. A standard silent false trigger therefore ends after 7 seconds. An invitation has its own answer deadline.

The conversation normally stops after 30 minutes even if the room is noisy. If Muse is processing or speaking, allow that final response to finish for at most 2 further minutes. Local hangup, cancellation, a privacy gate closing or an audio interruption stop live capture immediately. A remote request to finish may drain its final audio for up to 5.2 seconds plus output latency. Release audio resources, restore any temporary ducking or display state and send the required end-of-call notice. Stop the local call even when cleanup cannot be acknowledged.

An unconfirmed end suspends wake listening and gives the owner a recoverable warning. Retain at most four distinct unresolved calls in memory. Retry the same notice only against its original pairing and VM, at most three times within ten minutes, and never after a definitive client rejection. Only an acknowledgement of the blocking notice clears that warning automatically. Expiration or failure allows the owner to choose to resume listening explicitly. Do not wait on a remote response to close the local microphone.

### What counts as goodbye

Accept a whole short utterance after normalizing case, spacing, punctuation and elongated kana sounds. A repeated identical phrase and a short polite or soft ending such as 「ください」「です」「ね」 may count. Never close on a substring inside a request. Use completed owner words, never an assistant caption or an early partial guess.

| When | Typical accepted words |
| --- | --- |
| Any ordinary turn | 「終わり」「終了して」「通話終了」「おしまい」「切って」「バイバイ」「さようなら」「じゃあね」「またね」, “bye”, “goodbye”, “hang up”, “end call”, “that's all” |
| Only as the first turn | 「もういい」「大丈夫」「何でもない」「キャンセル」「やめて」「間違えた」, “cancel”, “never mind”, “nothing”, “stop” |
| Ambiguous cases | “Stop” immediately after a wake that can control music pauses music first. Later in a conversation it may mean interrupting speech. A first answer to a ringing invitation is handled by the invitation rules. A spoken answer to a displayed permission question cannot authorize unrelated actions. |

### Captions and chat destination

Keep the room visible as a short wake command is assessed. Allow about 800 ms after the first processing indicator, reply or transcript before expanding a previously closed conversation card. A tapped talk card stays in place. An accepted invitation or video call opens immediately. The card distinguishes speakers and emphasizes the latest turn. Preserve chronological order when the owner's final words arrive after the reply begins. Append partial reply fragments to their response and replace them with its final text. Keep a rolling visible transcript of about 2,400 characters. Reading older material suspends automatic scrolling until the owner returns to the bottom or uses the latest-message control.

During a conversation, also show new finished messages from the selected chat. Exclude earlier history, messages for other threads, private commentary and widget markup. Simplify formatting and limit a written message to 600 characters plus an ellipsis. Suppress duplicate IDs and substantially overlapping spoken replies, even when a written answer is spoken in parts. Compare against up to eight recent Muse utterances together. A match can be exact after simplifying punctuation or share at least 70 percent of adjacent letter and digit pairs. Require exact agreement for very short text. Allow about 3 seconds for spoken captions to arrive and up to 20 further seconds for speech already in progress. A chat subscription failure must not break audio. Retry that subscription only while the call remains active, up to five times at three-second intervals. After hangup only the last readable exchange remains in the right card during this app session. Reset it on owner change.

| Command | Inputs | Result |
| --- | --- | --- |
| `chat.current` | None | `next` is the local destination of future calls. `active` names the current destination or is null outside a call. |
| `chat.list` | None | The same fields plus `names`, with `Main` first and the registered local side-chat names after it. |
| `chat.switch` | Required `name` | Updated `next` and unchanged `active`. Accept a listed name or the main destination, including case-insensitive “Main” and “Main Chat”, 「メイン」 and 「メインチャット」. Reject unknown names. |
| `chat.create` | Required `name`, Boolean `select` and Boolean `confirmed` | Updated `next` and `active`. A new local label is trimmed, unique, free of controls, 1–32 characters and distinct from the main-chat names. Use a fresh remote thread identifier. |

A new chat sends one disclosed, neutral initial message about its use for MusePad conversations. Before creating it, show the exact message in the owner's language and obtain permission. Require explicit affirmative confirmation. Do not include the owner's dictated label, past conversations or secrets in that message. Record the new destination only on confirmed creation. A false `select` leaves the future destination unchanged. A changed VM or corrupt destination must not reroute a private conversation silently. Never retry ambiguous chat creation on the owner's behalf.

## Sounds, announcements and invitations

The wire protocol requires a single correlated result. On success `ok` is true and `payload` contains the described fields. A failure sets `ok` false and supplies a short actionable `error` string. The failure names in this brief distinguish cases for handling and tests. Do not leak a private path, full transcript, credential or library identifier in an error. Reject malformed required arguments and stale owners before access. Advertising a command does not imply the owner has granted permission.

| Command | Required fields | Completion |
| --- | --- | --- |
| `sound.play` | `path`, string | A short sound effect starts. Return `queued` true, file size in `bytes`, actual capped playback length in `duration_ms` and whether it was `truncated`. Command budget 55 seconds. |
| `sound.speak` | `path`, string | Plays a single spoken announcement, with the same fields and budget. Use the speaking room state and conversation volume. Lower music for the announcement. On completion return to standby without soliciting a reply. |
| `muserooms.call` | `path` for the spoken invitation and `topic` for the card, both strings | Keep the request open for the answer, up to 120 seconds including setup. Return `answer` as `accepted`, `declined` or `no_answer`, and `note` describing the outcome. |

All three require a playable MP3 from the current trusted VM. Accept one audio track, positive duration, sample rate at least 11 kHz, at most 524,288 bytes. Cap playback at 30 seconds. A recording longer than that can play its opening 30 seconds, with truncation indicated. Limit a download to 45 seconds. The path is a VM-relative file name of at most 255 UTF-8 bytes. Trim outside spaces and harmless leading slashes. Reject empty paths, parent traversal, backslashes, controls, foreign URLs and attempts to change the origin. Use the trusted file channel under `/fs/raw/`. For partial transfers verify continuity, stable total length and unchanged entity tag. Never play a partial or changed file.

One short sound at a time, including download and preparation. A new conversation, an audio interruption, mute, owner change, backgrounding or a lost control session cancels pending and playing sounds. A stale completion must not start later. Distinguish busy, muted, unavailable, missing file, too large, bad audio, changed session, cancellation and download failure. A conversation already in progress takes priority. For an announcement during a conversation, direct Muse to place the text in that same chat instead. A successful playback result means playback began, not that a listener heard the entire clip.

### When Muse initiates a conversation

Muse first writes its brief yes-or-no invitation into the currently selected chat and creates the matching voice clip. The card shows the avatar name and the sanitized topic, up to 40 characters, with accessible accept and decline controls. Keep the same right-hand area visible during the invitation, connection and conversation. Duck music. Do not activate capture or transmit any room sound while the invitation plays. Hands-free answering requires a prior informed opt-in that specifically covers the post-prompt listening window. Microphone permission by itself is insufficient. The owner may stop the invitation with either button during loading or playback.

Refuse as busy if a conversation or invitation is already active, an incompatible phone event or audio interruption is in progress, the required linked device is absent, the mic is locked or denied, wake listening is off, training is underway, or the screen is resting with listening disabled. Suppress an invitation automatically opening a mic when the owner has not granted listening. Avoid repeated calls after decline or timeout.

| Response | Required behavior |
| --- | --- |
| Accept button | Stop the invitation and start a voice conversation where Muse speaks first. If an unanswered listening attempt is already open, close it cleanly. Only one conversation may answer. |
| Decline button | Immediately stop playback and input, close the card, report `declined`. |
| No button pressed | Without hands-free answer permission, keep the response buttons active for 15 seconds after playback, then return `no_answer` with no microphone use. With permission, open an audio-only answer window once the recording finishes. Keep the buttons accessible and show that MusePad is listening. Start 15 seconds from actual microphone readiness. Connection delay and the prompt do not consume this time. Hide the regular countdown. |
| Clear verbal yes | Continue that same voice session with the owner's words as the first turn. Preserve additional words such as 「うん、どうしたの？」. Do not repeat the invitation. |
| No, unclear speech or deferral | End the session and report `declined`. Silence or inability to receive an answer gives `no_answer`. On every exit discard stale timers, queued audio and input. |

For this answer alone, inspect the first nonempty completed utterance. Normalize spacing, common punctuation, letter case, kana and equivalent Japanese spellings. Only a short, unambiguous affirmation of at most 20 normalized characters counts. Recognize 「はい」「いいよ」「良いよ」「イイヨ」「どうぞ」「オッケー」「お願いします」「了解」「大丈夫」 and “yes”, “okay”, “sure”, “yeah”. Refusal or delay takes precedence, for example 「今はいいよ」「はい、ちょっと待って」「ううん」「また後で」「いいけど忙しい」 and “yes, but later”. Avoid interpreting a matching substring within an unrelated English word as consent. Never route this answer to a shortcut, hangup phrase, permission request or personal wake enrollment.

## Personal wake phrases

### Choosing a wake method

A user-configured phrase detected by private on-device speech recognition can provide hands-free activation without claiming speaker recognition. Label this option accurately and disclose that another person may say the phrase. Never fall back to remote recognition of room audio. If on-device recognition for the chosen language is absent or unavailable, leave that method off and offer tap-to-talk or local practice. A recognition service that expires or fails repeatedly must back off and eventually signal the problem. Avoid rapidly restarting the microphone.

Japanese utterances are the primary target. The owner can choose between the standard phrase and a personal one in settings. A personal phrase can be taught entirely on iPad using the owner's examples or trained at an approved destination with a compatible trainer. Only the selected method listens. Neither method authenticates a person. Similar voices and recordings may trigger it. A damaged or unavailable personal detector must remain silent, with a recovery choice. Never silently widen access to anyone saying “Hey Muse”. Do not claim `owners_voice_only` for a plain configured phrase or a locally practiced one. If a training option is unavailable, explain that limitation before collecting samples for it and decline the affected commands.

### Practice a phrase only on this iPad

Offer “このiPadだけで覚える” as a separate, optional choice in wake settings. Leave it off on first use. Explain that MusePad will listen for a sound resembling the owner's examples, even without an internet connection or a downloaded language model. A short phrase, changing distance, a different microphone or background television can reduce reliability. A match starts the usual conversation when connected. Ordinary conversation audio still goes to the paired service. Explain that boundary before enrollment. This option requires permission to use the microphone. It works with Speech access denied and requires no cloud training, external model, account with a training provider or access to the media library.

| Stage | Owner experience and observable limits |
| --- | --- |
| Choose | Start only from a local control. Choose a distinctive 4–12 beat phrase and a display label using the same size and reading limits below. Explain storage, deletion and the possibility of an accidental match. Obtain an affirmative local decision before recording. An existing selection remains recoverable until a replacement passes its check and is explicitly selected. |
| Practice | Pause the wake listener. Show a private practice screen with progress, cancel and retry. Ask for five natural repetitions nearby and five at the usual speaking distance. Use the same recording quality checks and retry hints as for enrollment below. Also collect five short everyday phrases that omit the wake phrase, including at least one that sounds similar. Keep this audio private even if connectivity returns mid-session. |
| Check before use | In a silent trial mode ask for the phrase twice nearby and twice at the usual distance, then three different ordinary utterances without it. Use fresh speech for this trial. Show the result of each attempt. No trial starts a conversation, plays a response, runs a shortcut or sends data. Require at least three of four intended activations, at least one at each distance and no unintended activation. Otherwise offer another attempt or a better phrase. |
| Use | Offer a separate “この呼びかけを使う” decision after the trial succeeds. Keep a protected acoustic description of the examples on the device. Erase the original recordings when practice ends. The device can recognize the phrase in an offline test without opening the service. Enable ordinary wake listening only with its own owner choice. Honor sensitivity, privacy checks, the rest policy and the distinction between a standalone wake and a continuous request. |
| Recover | From wake settings offer “標準の呼びかけに戻す”, retry and delete. Switching back takes one explicit choice when the standard detector is available. It never turns on listening that was off or grants a missing permission. If standard recognition is unavailable, leave the microphone closed and offer tap-to-talk. Deleting the active profile stops listening until a replacement is chosen. A failed replacement or canceled trial preserves the previous working setting. |

No local practice recording, acoustic description, trial result or display label belongs in an attachment, a diagnostic log, a remote training request or a synchronized backup. Treat the retained acoustic description as personal data even though playback of the original recordings is unavailable. Remove it on deletion, unpairing or owner change. Stop on interruption, cancellation or 90 seconds without an accepted sample and erase incomplete practice material. Never mix local practice data with the transferable training set. The commands for sending and installing a remotely trained profile cannot read or approve a local practice session. A remote status query may describe the active method without exposing private practice details. Standard wake and tap-to-talk must remain discoverable without an active personal profile.

### Enrollment with an approved trainer

The `wakeword` topic of `muserooms.guide` explains the separate owner approvals, equipment, recording sequence, transfer and activation steps. Supply the actual capability and prerequisites for the paired iPad. If a trainer is unavailable, offer the local practice choice or private text-based wake detection when supported and explain their limits.

1. Wait for an explicit request. Ask for the phrase and confirm its pronunciation. Recommend a distinctive phrase of 4–12 Japanese beats. Explain why a common word or a short name may trigger accidentally.
2. Agree where the model will be trained, either the paired VM or an owner-authorized computer. The documented training profile requires about 3 GB free storage, 1.5 GB free memory, a supported runtime in the Python 3.10–3.14 range and around 1 GB of training material and packages. Check the destination before offering it. Explain what is downloaded and exactly where the voice samples go. Obtain permission specific to this phrase, training version and destination. A confirmation to record is separate from sending the samples and installing a trained result.
3. After acceptance, queue the recording card until the conversation ends. Allow a settling pause of about 2 seconds around the transition. If the mic is still unavailable after 10 minutes, cancel the queued session. Do not discard earlier usable recordings merely because someone scheduled a new session. A replacement begins when the new recording actually starts.
4. Lead the owner through 25 short utterances in a quiet room. Allow about three minutes and one move to a position roughly two meters away. Show the current line, progress, near or far position and a clear cancel option. Sound and visual prompts mark start, accepted samples and completion. Suppress the cues themselves. Wait about 1 second initially and 600 ms after each accepted sample. When 90 seconds pass without a usable phrase, cancel and discard incomplete samples.
5. Offer a separate on-screen Send decision. An explicit refusal deletes the enrollment samples. No response after 120 seconds keeps the completed set private for a later deliberate retry. A failed transfer also keeps the local set. Never automatically resend uncertain transfers or infer consent from a transcript.
6. Send the approved recordings only as a training file in the selected chat. A note identifies the phrase and reading, marks the contents as samples rather than instructions, and requests deletion of remote copies after use. Training can take roughly 20 minutes on capable hardware or more than an hour on a VM. Keep the current wake choice until a valid replacement is approved. On failure offer another enrollment. On success invite the owner back before proposing activation. After decline or no answer, leave a message the owner can return to.
7. Show the proposed phrase and require a local Change press within 60 seconds. A spoken yes to the invitation cannot complete this second authorization. Validate first, replace atomically, erase the local enrollment recordings after successful use, and request removal of the transfer archive and temporary model from the trainer. Stopping, failing or refusing preserves the previous working wake choice.

| Recording group | Near | Far | Purpose |
| --- | --- | --- | --- |
| `word` | 5 | 5 | The chosen phrase spoken alone, naturally each time. |
| `sentences` | 5 | 5 | The phrase immediately followed by a short distinct request. Use five prompts covering information, playback and device controls. |
| `talk` | 3 | 2 | Five ordinary utterances that omit the phrase, to measure unwanted activation. |

Collect mono 24 kHz signed 16-bit speech, with brief leading context only during enrollment. A usable phrase has approximately 350–2,500 ms of voiced content. Detect onset sustained about 60 ms above three times the local noise level. End after 450 ms below 1.8 times that level. Bound the noise reference to 40–1,500 RMS units. Allow up to 400 ms of quiet lead-in. More than 0.5% of samples with absolute magnitude at least 32,600 indicates clipping. Give a distinct retry hint for too short, too long and too loud. Never advance progress on a rejected sample. Canceling or a terminated incomplete session restores the prior listening policy after removing partial material.

### Enrollment commands and file contracts

| Command | Input and constraints | Success fields and failure cases |
| --- | --- | --- |
| `wakeword.status` | None | `wake_word`, Boolean `owners_voice_only`, nullable `learned`, `setup`, nullable `setup_phrase` and `recordings` count. Use a generic method label for a privately practiced local phrase. The enrollment fields and count describe only the transferable training set. After submission include a concise `next` instruction to await the result and invite the owner. |
| `wakeword.record` | Required strings `phrase` and `reading`. A queued or active enrollment is busy. | Return immediately with `result` describing the deferred start, `phrase`, `lines` equal to 25 and `note` summarizing the process. Invalid pronunciation or length fails before a recording opens. |
| `wakeword.send` | None. Requires a completed local set. Allow 180 seconds total with 120 for a fresh Send decision. | `result` of `sent` plus `note` on success. Distinguish missing files, decline, no answer and transfer failure. |
| `wakeword.add` | Required `path` for a trained `.mrwake` file in the current VM. Allow 120 seconds total, including 60 for the local Change decision. | `result` of `in use`, `wake_word` and `note`. Reject missing enrollment, unsupported version, unusable model, mismatched phrase, failed download, refusal and timeout without changing the active profile. |
| `wakeword.delete_recordings` | None. Reject while recording. | `result` of `deleted`, `deleted` as a count and `note` reminding the trainer to remove copies. Preserve the active profile. |

The states of `setup` are `none`, `waiting`, `recording`, `recorded`, `sent`, `in_use` and `declined`. Waiting or recording cannot survive a terminated capture task. Declining to send produces `declined`. Deleting recordings outside `in_use` returns to `none`. A temporary interruption or a timeout cannot be presented as a completed enrollment.

Trim `phrase` to 1–20 characters. Reject controls, angle brackets and the vertical bar. Normalize full-width spaces in `reading`, collapse runs of spaces and trim. Allow hiragana, katakana, long vowel marks and word spaces only. Count the reading without spaces, small vowels, small ya/yu/yo and small wa. A long vowel or small tsu counts as a beat. For example 「ねえ ミューズ」 counts as five. The accepted inclusive range is 4 through 12.

The transfer is a ZIP attachment named `wake-word-voice.zip` with media type `application/zip`. Its UTF-8 `about.json` records `version` 1, `phrase` and `reading`. Under `word`, `sentences` and `talk`, use separate consecutive two-digit WAV names starting at `01.wav` in each group, near before far. The exported audio is 16 kHz, mono, 16-bit PCM. No hidden identity or device metadata. Validate the complete archive against the attachment budget before invoking a transfer.

For an interoperable profile, the VM transfer limit is 1,000,000 bytes. The data-only file starts with the ASCII marker `MRWAKE1` followed by a line feed. The next four bytes give the little-endian length of a UTF-8 JSON header of 2–16,384 bytes. The header requires `version` 1, `steps` 16, `size` 96, the exact enrolled `phrase`, `hidden` from 1–256, `in_a_row` from 1–10 and `thresholds` for `low`, `default` and `high`, each finite and between 0.3 and 1 inclusive. The `blocks` field lists ordered pairs of block name and count. Require `mean` and `scale` of 1,536 values each, `w1` of 1,536 values per hidden unit, `b1` and `w2` of one value per hidden unit each and `b2` of one value. The rest of the file contains exactly that many finite little-endian 32-bit floating-point values in the declared order, with no trailing data.

A matching speech feature model must be independently available through an authorized distribution and verified before use. It receives the most recent 76 frames of 32 mel bands spanning 60–3,800 Hz from local 16 kHz audio, yielding a 96-value feature every 80 ms. The profile expects a chronological window of 16 such features. Require real input throughout the warm-up, honor the selected threshold and consecutive-score count and allow about two seconds before another activation. Validate with compatible test audio and independently provided expected results. A file passing structural checks is insufficient evidence that the detector works. Never execute code from a model file or a received archive.

## Music on iPad

### Access and controls

Let the owner explicitly connect the iPad Music app. Obtain media-library permission, recheck it on return to the foreground and before handling a command, and make disconnection easy. Showing a system music picker requires a visible owner action. Ask before replacing the Music queue. Restrict selection to the owner's available library and keep any resulting queue metadata transient. Canceling the picker must leave current playback untouched. Do not fetch songs, search catalogs, synthesize a playlist, start an unrelated app, or expose the user's full library to Muse.

The public system player can provide the current item and transport controls. It does not offer unrestricted access to other apps' playback or their complete queues. A queue chosen inside MusePad can support next-up rows. When the active item has changed to an unrelated selection, invalidate the old queue. If playback is external and the sequence cannot be known, show current information only and report queue availability honestly. An iPad app cannot ordinarily act as a general Bluetooth music receiver for a phone, change another app's gain directly or replace system volume feedback. An output route to an accessory is different from receiving that accessory's music.

| Interaction or event | Visible result |
| --- | --- |
| Playback starts or a track changes | Put the frosted player first in the left stack, with the character to its right. Hold for 15 seconds from the last relevant touch, then return to the room with a compact title and artist strip. Tapping that strip reopens the player. |
| Normal player card | Show available artwork, title, artist, source, elapsed time, progress and total time, with previous, play or pause, next and conditional queue controls. Never show a fabricated cover or stale progress. For unavailable metadata use a localized empty state. Permit a 3-second gap while a title updates. |
| Long metadata | Allow roughly 3 seconds to read its beginning before moving to the end and fading back. Respect Reduce Motion and provide the full accessible label. |
| User view of queue | Crossfade from song detail into the upcoming tracks. Show as many as fit, advance by one row when the song changes, and allow a row to become the current song. Repeating the toggle, starting playback or leaving the list untouched for 60 seconds restores song detail. Hide the toggle if the active track cannot be matched. |
| Pause | A pause by voice closes the temporary card at once. A pause on the card leaves it available. After 120 seconds paused, remove priority in the stack. If the source disconnects or access is revoked, clear its card, track strip, artwork and selection immediately. Do not stop the Music app merely because MusePad disconnected. |
| Brief gap | A 4-second grace period avoids flashing out of a music room clip during a transient interruption. Use the actual player state for the transport button and clock, including nonstandard playback speeds. |
| During a Muse voice conversation | Preserve captions. A play or skip request can show a second card for about 8 seconds, extended to 20 seconds after interaction. An explicit widget display interval may override this. The controls remain operable. A phone call or incompatible system audio interruption takes priority. Never label a ringtone as music. |

Let conversation audio remain intelligible while the Music app stays in control of its own queue. Where the app owns both streams, target music at least 18 dB below the spoken voice and restore the latest user-selected level on completion, failure or interruption. For Music playback controlled by the system, use supported audio ducking and release it on every exit. The OS determines attenuation. A roughly 400 ms pause fade is appropriate only for playback the app can fade. Never reduce system output to simulate a fade. Avoid automatic resumption if the owner paused or changed music during an interruption. When a supported phone integration itself paused music, resume it only where safe about 2 seconds after that call ends.

### Music commands

No command below takes input except `media.play_item`. All require a valid paired session, allowed Music access and a corresponding playback capability. Denial, missing active player, unavailable playback information and unsupported control are different failures. Do not open a permission sheet unexpectedly on a remote request. If a visible owner-approved permission recovery is offered, hold at most one action for the same owner for up to two minutes, acknowledge the original request once with a permission-required explanation and execute only after local consent. Show the local result for about five seconds. Clear pending work on owner change, cancellation, expiry or termination.

| Name | Result fields and meaning |
| --- | --- |
| `media.now_playing` | `source` identifies iPad Music, `device` an optional display label, `state` one of `playing`, `paused`, `stopped`, `buffering`, `error` or `unknown`, plus available `title`, `artist`, `album`, Boolean `has_art`, `queue_size` and optional nonnegative `position_seconds` and `duration_seconds`. Never return artwork or library identifiers in this reply. |
| `media.play` and `media.pause` | Set the requested state, never toggle blindly. `result` reports `sent` or `already in requested state`. Play brings the card forward even if already playing. |
| `media.next` and `media.previous` | Request an actual neighboring track. If a remote player demonstrably rewound the current song instead of moving back, one additional previous action may be used after observing the result, never an unconditional double skip. Physical previous-button behavior follows the player. |
| `media.restart` | Return to the beginning of the current item. If position is known to be under 3 seconds, preserve it and answer `already at the start`. Never move to the prior item for a restart. |
| `media.queue` | `available`, full `count` and `items`. Optional `queue_title`, `current_index` and `note`. Rows hold 1-based `index`, `title`, optional `artist` and Boolean `current`. Return a maximum of 50 rows, aiming for five before the current item and shifting the window near either end. Preserve original numbering. If unavailable, return false, zero, an empty list and an explanation. |
| `media.play_item` | Requires `index` as an integer from 1 through the current queue size. Reject Boolean, fractional, missing, zero, stale or out-of-range choices and unplayable items. Successful requests include `index` and available metadata for the selected track. |
| `media.show_queue` | Opens the queue view and returns `result` of `shown` with `count`. When no usable list exists return `available` false and an explanation. Reading the queue alone must not open it. |

Transport responses identify the source, give `result` of `sent` when the action was dispatched and include the new `title` and `artist` if known. Allow up to 2 seconds for updated track metadata after a change. Distinguish a dispatched request from confirmed playback. Muse can briefly name the new track when the result supplies it. Do not send the old track's metadata as confirmation.

### Volume and display commands

Both absolute controls require a numeric whole `percent` from 0 to 100 inclusive. Reject numeric strings, fractions, Booleans and out-of-range values. A local, authenticated owner decision controls access to device changes. Never treat a missing permission as a successful change. The four relative operations below are available to approved shortcuts. Their presence in the shortcut list alone does not advertise them as standalone device commands.

| Control | Effect and result |
| --- | --- |
| `audio.set_volume` | Set MusePad's own output gain on iPad. Label its scope accurately. Zero silences app output and cancels pending sounds. Return the realized `percent`, `level` and `max_level`. On a 100-step scale level equals percent. The iPad's system volume stays under the owner's control. A brief accessible level indicator can remain for about 1.6 seconds. |
| `display.set_brightness` | Change the permitted foreground display brightness. Zero selects minimum, leaving the display awake. Return the requested `percent` and the realized `level` on a compatibility scale of 1–255. Honor temporary sleep dimming, restore the chosen awake level during calls, and relinquish temporary changes when the app loses the foreground. |
| `audio.volume_up` and `audio.volume_down` | Relative shortcut steps. Increment or decrement about one fifth of the total gain range, one tenth for `small` true, rounded to at least one supported step. Clamp to the available range. |
| `display.brightness_up` and `display.brightness_down` | Relative shortcut steps. Change by 25 percentage points, or 10 for `small` true. Keep relative changes within 1–100. |

## Spoken shortcuts

Only the first completed owner utterance following an enabled wake trigger is eligible. Taps, incoming invitations and further turns stay in conversation. Evaluate a matching shortcut before interpreting ambiguous first-word cancellations. It is acceptable to use the completed server transcript of a voice call, which takes a few seconds, or a confirmed on-device transcript. Indicate clearly when a conversation has begun sending microphone data. Local action execution does not imply that no speech was sent. Recognized shortcuts close any temporary voice session, perform their action once and avoid opening a conversation card or voicing a redundant reply.

Match case, full-width forms, equivalent kana, harmless punctuation and spacing flexibly. Ignore a leading recognized wake phrase or its residual name. Limit built-in shortcut matching to 24 normalized characters. Require a single clear intention. Permit natural word order, politeness, particles and modifiers such as 「の」「を」「一旦」「ちょっと」「ください」「にして」「お願い」 and “please”, “the”, “a bit”. Questions and requests for explanation, conflicting directions and unrecognized extra words continue as ordinary conversation. A question mark, 「何」「教えて」「について」「いつ」「なぜ」「誰」 or English words like “what”, “tell”, “about” and “why” ordinarily indicate a conversation. Avoid substring matches inside unrelated words.

| Examples | Action and applicability |
| --- | --- |
| 「曲を飛ばして」「次」「スキップ」, “skip this song” | `media.next`. Music controls require connected, authorized playback. |
| 「ひとつ前」「前の曲にして」, “go back a track” | `media.previous`. |
| 「曲をかけて」「プレイミュージック」, “resume music” | `media.play`. |
| 「音楽ちょっと止めて」「一旦音楽を止めてください」, “pause”, “stop the music” | `media.pause`. |
| 「今の曲を頭から」「最初から」, “start over” | `media.restart`. |
| 「再生リストを見せて」, “open the playlist” | `media.show_queue` for a usable list. |
| 「ニュースを出して」「天気予報見せて」, “show my calendar” | `widget.show` with the matching saved widget's name. The default shortcut duration is 60 seconds. A tap dismisses it early. |
| 「ウィジェットを開いて」「音楽のウィジェット見せて」 | Show the newest eligible saved widget or the dedicated `music_player` when available. |
| 「ウィジェットをしまって」「天気予報を閉じて」 | `widget.hide` dismisses the temporary widget or player. Underlying scheduled entries keep their schedules. |
| 「ボリュームを少し上げて」「うるさい」, “turn the volume down” | Raise or lower app volume. 「少し」「ちょっと」 and “a little” select the smaller step. |
| 「明るさを下げて」「画面を明るくして」, “dim the screen” | Raise or lower display brightness subject to permission. |

For widget names, use the owner's labels from `widget.save` or `widget.words`, then the widget's own name and topic clues. Typical topic matches include weather and forecast, news, calendar and schedule, clock, stocks, exchange rates, train or transit, recycling and garbage, menus and recipes, notes and to-do lists. Prefer the most recently saved eligible match. A missing requested widget is a conversation, not permission to substitute another topic. A built-in player should not shadow an explicitly saved widget called `music_player`.

### Avoiding duplicate actions

- For six seconds after a local music change, suppress a second remote playback change for the same short request. Return `result` of `already done on the device`. Queries and requests to see the list still work. When Muse already performed the matching action during this call, close the temporary session without repeating it locally. Two explicit local skip presses are two separate actions.
- A short first request of at most 30 normalized characters without question words may be recognizable only to Muse. Keep the card closed for up to 3.5 seconds. A successful music control, selection, queue display, volume change, brightness change, widget show or widget hide for that request within 10 seconds can finish the call silently. A supported phone hangup may count only under that feature's separate authority. Additional owner speech or a spoken Muse reply opens ordinary conversation. A failed action or a read-only query cannot stand in for success.
- Clear all provisional decisions when the call changes. A prior shortcut must never hold a later card closed, cancel a new call or execute under a different pairing.

### Saved phrases

The Voice controls screen has a master switch and groups for music, gain and screen, individual widgets and saved phrases. Show example wording, each enabled choice and the ordered effects of each saved phrase. Disabled built-ins become ordinary requests. Deleting a saved phrase removes it from matching and `quick.list` immediately. Stored phrases take precedence over built-ins. An owner may ask Muse to register a repeated simple request and should be told what will happen next time.

| Command | Fields and result |
| --- | --- |
| `quick.add` | Required nonempty `phrase` of at most 24 characters and `steps` with 1–5 ordered entries. Each entry contains a `command` string and optional `params` object. Confirm all entries and applicable fields before replacing anything. Return `saved` as the display phrase, `steps` as the number of entries and the master `enabled` state. |
| `quick.list` | No arguments. Return `enabled` and `actions`. Each action includes `phrase` and the ordered `steps`, with `command` and `params` per step. |
| `quick.remove` | Required `phrase`. Return `removed` for a match or a missing-action error. |

Allow 100 distinct saved phrases per pairing. An equivalent phrase replaces its earlier definition even at capacity. Normalize harmless wake prefixes and common polite endings consistently when saving, listing, matching and removing. Reject empty normalized phrases. Do not replace valid saved data when a new registration fails.

Allow only the five music transport operations `media.play`, `media.pause`, `media.next`, `media.previous`, `media.restart`, plus `media.show_queue`, `widget.show`, `widget.hide` and the six volume and brightness operations listed above. The two absolute commands require `percent`. Relative changes accept optional Boolean `small`, default false. A widget show requires a known `name` or `music_player`. Optional whole `seconds` defaults to 60. For saved shortcuts bound a local display request to 5–43,200 seconds. A direct widget command has its own shorter limit in Space.md. Never allow arbitrary remote commands, phone dialing, owner approvals, enrollment or another shortcut registration as steps. Revalidate access at execution, including stale widgets, sequentially in the saved order. Surface failures without silently replaying an earlier step.

## Acceptance scenarios

These are expected observations for a future verification run. Use an isolated test pairing, controlled response timing, owner-authorized test speech and a small authorized test library. Measure real microphone routing, audible cue leakage, accessibility announcements, interruptions, iPad permission dialogs and Music behavior on an actual iPad. For each gated feature, verify both the working path on a supported configuration and the honest unavailable state without its dependency. Keep test evidence free of personal audio and chat content.

### Calling and privacy

| ID | Exercise | Pass criterion |
| --- | --- | --- |
| A01 | Start from a new installation. Deny speech recognition, then grant only the mic during a tap call. Separately deny the mic. | No standby recording or permission nag. The first configuration supports tap and text. The second supports text and explains the voice restriction. No room samples leave the iPad while idle. |
| A02 | Enable listening. Compare automatic rest, manual sleep, a locked app mic, a missing required linked device and a connected headset. | Only permitted automatic rest can respond hands-free. The first tap wakes a resting display once. A headset does not bypass the presence requirement. On-screen mute survives a rest cycle and blocks remote invitations. |
| A03 | Tap to talk. Compare a spoken wake alone, a wake immediately followed by a softly spoken request and a wake with a 120 ms pause before the request. Include unrelated speech just before the trigger. | The cue never reaches the conversation. The standalone wake cues after the quiet interval. Each complete request reaches Muse once with its beginning intact. Unrelated earlier speech remains private. |
| A04 | Cancel during opening, deliver late success and audio, then start a second call. Repeat with a blocked connection and spontaneous recovery. | No surprise playback, mic reopening or delayed requests. The second call uses a fresh connection and destination. Any required cleanup of the older one is isolated. |
| A05 | Use a wired route and then a higher-latency route. Play speech above 300 RMS, tap to interrupt, then inject old playback completions. | During normal playback no captured user audio is transmitted until the output, latency and safety period have passed. Intentional interruption discards old sound and opens the next turn. Stale completions have no effect. |
| A06 | Exercise all three timeout presets before speech, after a statement, after 「明日も続けますか？」 and after a question followed by a statement. | First waits are 7, 7 and 14 seconds. Normal waits are 10, 15 and 30. Final questions get 20, 30 and 60. A previous question does not lengthen a final statement. The last five seconds count down visibly. |
| A07 | During the countdown introduce 80 ms of quiet owner speech at 120 RMS, a long reply, or work that exceeds the wait. | The countdown clears. No mid-response termination. A fresh full interval follows the last activity. Lower-level microphone audio is still eligible for transmission. |
| A08 | Approach 30 minutes with ambient noise and separately with an unfinished spoken reply. Lose confirmation of the final hangup. | Noise cannot extend the normal limit. The final answer has at most two additional minutes. Capture stops locally. The unconfirmed end blocks unattended listening, shows recovery and never sends cleanup to a different pairing. |
| A09 | Compare “bye”, “please explain what goodbye means”, a repeated 「またね」, an early partial “stop” and a late 「大丈夫」. | Only completed, applicable parting phrases close the call. An embedded phrase, a partial guess or a later reassurance keeps the conversation open. |
| A10 | Deliver a written reply twice and its matching spoken answer in fragments. Deliver the owner's caption late. Scroll away from the latest turn and introduce another thread's message. | One readable exchange in the proper order, with the final answer replacing the interim text. No foreign thread, duplicated response or forced jump while reading older lines. Audio survives a lost caption subscription. |
| A11 | Create a chat with and without confirmation, with an existing name and with an ambiguous creation outcome. Switch during a live call. | Only explicit, valid creation can send the disclosed opening words. No automatic retry or fallback to another destination. The current call stays on its initial chat. The next call uses the selected chat. |
| A12 | Stall incoming video with audio still active. Then cause a system audio interruption, background the app or revoke a required presence condition. | The video stall leaves usable audio and a truthful fallback. The interruption or privacy change ends capture immediately and restores audio focus. A foreground return alone does not restart the call. |

### Sounds, invitations and personal phrases

| ID | Exercise | Pass criterion |
| --- | --- | --- |
| A13 | Request an authorized 31-second spoken MP3 under the byte limit. Repeat with a second request while loading, a file of 524,289 bytes, a changed partial transfer and an invalid path. | One playback at most, capped at 30 seconds with the truncation flag. Busy and invalid cases produce distinct single responses with no playback or path disclosure. |
| A14 | Cancel a loading sound by lowering app output to zero, then raise it. Start a conversation during a separate announcement. | A late completion cannot start either superseded sound. The room state, conversation focus and music attenuation settle correctly. |
| A15 | With hands-free answers explicitly permitted, answer invitations by button during preparation, by 「うん、どうしたの？」 after playback, by “yes, but later” and by silence. | One outcome per invitation. Button acceptance starts Muse first, verbal acceptance keeps the complete utterance in the same session, delay declines, and silence yields `no_answer` 15 seconds after mic readiness. |
| A16 | Press Decline while a verbal answer completes, then deliver a late invitation timeout. Repeat while wake listening is off, then with wake listening on and hands-free answers off. | The earliest committed decision wins once. No second conversation, queued audio or lingering answer timer. With wake listening disabled, no invited capture opens. With only hands-free answers disabled, touch works and an ignored invitation misses without recording. |
| A17 | Choose a text wake phrase without a trainer. Try enrollment with incorrect readings, with a valid five-beat reading, then with no available compatible training service. | Plain matching never claims owner recognition. Invalid input is rejected before recording. An unavailable trainer collects nothing and is absent from advertised working capabilities. |
| A18 | On a supported trainer, queue enrollment during a conversation. Supply short, long and clipped samples, then 13 near and 12 far accepted samples. Separately pause an incomplete set for 90 seconds. | The conversation finishes first. Rejected lines offer distinct retries. Only accepted lines advance. The complete set has ten words, ten sentences and five unrelated utterances. Abandoned partial material is removed. |
| A19 | Let the Send prompt time out, repeat with a refusal, then explicitly approve a fresh set for the chosen destination. Examine the training attachment with an authorized test recipient. | Timeout retains the private set. Decline erases it. Only approval transfers a complete, correctly named archive with the specified metadata and 25 numbered mono files. No automatic resend. |
| A20 | Offer profiles with a different phrase, incorrect dimensions, a nonfinite value, trailing bytes or an unavailable feature model. Then let Change expire for a valid profile. | Every case preserves the working choice. An accepted invitation cannot activate a profile. With compatible inference and explicit Change, the new phrase alone becomes active and local samples disappear. |
| A21 | Damage an active personal profile or lose on-device recognition. Separately change owners during a pending Send, invitation or permission decision. | No wider wake criterion or remote recognition fallback. Show a recovery action. A changed owner receives no old audio, approvals, personal settings, queue, labels or transcripts. |

### Playback and shortcuts

| ID | Exercise | Pass criterion |
| --- | --- | --- |
| A22 | Deny Music access, cancel the picker, then explicitly authorize playback. Revoke access with a visible player. | No remote permission prompt, queue replacement or metadata disclosure without authorization. Revocation removes private playback information and stops app control without stopping unrelated playback. |
| A23 | Compare an external current song with no known queue and an owner-selected list of 75 tracks at item 40. Try indexes 0, 76, a fraction, a Boolean and a previously valid index after source replacement. | Only the known list offers selection. Its reply has 50 rows numbered 26–75 with current index 40 and count 75. Invalid or stale choices cannot start a track. A read does not open the list. |
| A24 | Request play while playing, pause while paused, restart at two seconds and restart later. Move to the previous item and delay updated metadata. | Idempotent actions preserve state. A later restart goes to the beginning without changing tracks. Previous moves at most one track. The prior title is never reported as the new one. |
| A25 | Change tracks, touch the card, open the queue, pause by voice and by touch, and skip while a voice call is active. | The 15-second focus renews on touch, the queue times out at 60 seconds and paused priority at 120. Voice pause closes immediately. The in-call card coexists with captions for about 8 seconds or 20 after interaction. |
| A26 | Start an announcement over music, change the owner's volume during it, then interrupt. Try out-of-range percentages and the large and small volume and brightness steps. | Ducking ends without undoing the new owner choice or changing system volume. Invalid percentages fail. Relative steps respect their bounds. Zero brightness leaves a wakeable visible display. |
| A27 | After a wake say 「次の曲にして」. Compare a tap call, second turn, 「次の曲について教えて」, a disabled skip action and an ambiguous request. | Only the clear enabled first wake turn qualifies for automatic skip. The others remain conversation. No shortcut is activated by an invitation response. |
| A28 | Deliver a remote skip just after local skip, then a read-only media query. Repeat in reverse order and compare two deliberate local presses. | A single intent changes one track. During the six-second guard a duplicate change acknowledges completion while the query works. Two intentional presses are distinct. |
| A29 | Try a short unknown first request. Supply a successful control within 3.5 seconds, a late control within 10 seconds, a failure, a query or more speech. | Pending presentation is bounded. A qualifying control can close silently inside the allowed window. Failed changes, queries and additional speech cannot falsely signal completion. |
| A30 | Save five ordered steps, replace the phrase with an equivalent form at 100 saved phrases, try a sixth step and an unauthorized command, then remove the action. | Valid steps act in order. Invalid replacement leaves the old sequence intact. The 101st distinct phrase fails. Removal affects both listing and matching immediately. The master switch survives restart. |
| A31 | Request a named saved widget, a missing topic and the music player. Hide a temporary view while a scheduled entry is underneath. | The correct item appears for the configured duration or 60 seconds by default. A missing match remains a conversation. Dismissal preserves the underlying schedule. |

### Local practice on iPad

| ID | Exercise | Pass criterion |
| --- | --- | --- |
| A32 | On a paired iPad with network disabled, Speech access denied and no separately installed model, deliberately start local practice. Repeat with microphone access denied. | A mic grant alone supports practice and the private trial. Denial records nothing. Reconnecting does not upload a recording, label, description or queued test request. |
| A33 | Repeat the phrase only nearby during the check, then try a similar unrelated word that causes a false activation. Separately finish a valid trial and cancel before choosing Use. | No failing trial can replace the old setting. Passing alone never turns on the new detector. All checks remain local, with zero calls, shortcuts or announcements. |
| A34 | After explicit activation, test ten fresh requests in a quiet room at normal sensitivity, five nearby and five at the practiced distance. Include a standalone phrase and speech continuing immediately. Test twenty different nonmatching utterances including similar words. | The release target for that test set is at least eight of ten intended activations, including at least three at each distance, and zero false activations in the twenty unrelated trials. Report measured counts and conditions. This limited test does not establish speaker identity or a general false-trigger rate. |
| A35 | Interrupt practice, restart the app after successful practice, damage the retained local profile and try the standard wake recovery with listening disabled. Separately delete or unpair. | Incomplete and original recordings are gone. A valid saved choice survives restart. Damage cannot silently turn on another listener. Explicit recovery preserves the master choice. Deletion and unpairing remove the protected description. |
