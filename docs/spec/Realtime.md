# MusePad realtime conversation protocol

This document complements the device-link specification. It describes the messages exchanged with an authorized Muse account and gives acceptance criteria for the two media modes. Names in backticks are wire identifiers, URLs and standard protocol terminology.

## 1. Authorization, routing and ownership

An owner tap, a recognized enabled wake trigger or explicit acceptance of an incoming invitation can begin a call. An invitation alone never authorizes recording. If the owner has previously enabled hands-free answers, the end of the prompt may start a clearly indicated, time-limited voice answer window under that permission. Without that permission the answer window is touch-only. Explain microphone use with `NSMicrophoneUsageDescription` and obtain permission before recording. A separate speech permission is necessary only when the app actually uses local speech recognition through the system service. No camera is required. Video mode receives the remote picture and sends audio. It has no upstream camera stream.

Keep the registered gadget control connection available for device commands. Media uses a separate Noise socket for the same owner and selected VM. Retrieve fresh VM credentials, require the same VM ID, include the `app_id` query value `hatch-web` and do not register a gadget on this media socket. The daemon service is numbered 0. Allow 15 seconds for discovery, approximately 35 seconds for the media link and another 35 seconds for call readiness. Use the same negotiated transport, message ordering and origin restrictions as in Link.md.

Generate a new locally owned UUID version 4 for each call. Use the canonical lowercase UUID string. Capture its wall-clock start once. Calls also have a paired node ID, a VM, an optional named chat's thread UUID, a server session ID, possible user item IDs, submission IDs, response IDs and control IDs. These have distinct meanings. Keep each call's owner, VM and chat selection fixed. A later settings change affects the next call. An incoming invitation requiring a spoken answer, or a server-first greeting, uses audio mode.

A prewarmed authenticated media link can avoid setup delay while the app is active. It must still match the current owner and VM, be unused for any previous admission and close promptly on loss of eligibility. A retry before admission is safe with fresh authorization when appropriate. Never start a duplicate call in response to an ambiguous admission. Once a start or join message may have been sent, the explicit end procedure in section 4 is mandatory on every exit. Only one active call or admission may use the microphone at a time.

## 2. Audio mode

Open a duplex POST on `/voice/realtime` with the query parameter `call_id` containing the local call UUID. The exact content type is `application/x-ndjson; charset=utf-8`. Each event is one UTF-8 JSON object followed by LF. The first two events travel while the request body is still open, before waiting for the HTTP response. Keep the body open for subsequent audio. Split transport chunks may contain incomplete lines or several lines. Bound line and audio size before decoding. Unknown auxiliary events do not end the call.

### Admission

| First event field | Required value |
| --- | --- |
| `type` | `hatch.voice.call.start` |
| `call_id` | Same local UUID as in the query |
| `device_id` | Paired node ID |
| `call_media_type` | `audio` |
| `proactive_greeting_enabled` | Boolean false for a normal owner-initiated call. True requests that Muse speak first. |
| `thread_id` | Existing side chat's UUID only for a selected side chat. Omit for Main. |
| `timezone` | Optional recognized time-zone identifier, such as an IANA zone name |

The iPad has a screen. Omit the `screen` field. Omit the `device` class hint, which can cause speech at the beginning of a turn to be dropped. The second event contains `type` of `hatch.voice.capability.offer` and integer `end_call_stop` of 1. Do not add unsupported capabilities.

Readiness requires both a successful HTTP response status and exactly one event of type `hatch.voice.session`. Its `call_id` must match the locally generated admission ID. Its `session_id` must be a nonempty string. If a specific `thread_id` was requested, the response must echo it exactly. An optional returned thread must be a valid nonempty string and is the accepted thread for cleanup. A duplicate session event, missing identity, mismatch, early stream end or an error before readiness aborts admission. Before readiness, allow only initial silent media padding. No microphone bytes may be transmitted before admission succeeds.

### Input and output formats

Each outbound frame is one event of type `input_audio_buffer.append`. Its `audio` field is standard Base64 for raw mono, signed 16-bit little-endian PCM at 24,000 samples per second, without a WAV header. Each event contains 1–960 whole samples, at most 1,920 bytes or 40 ms. The integer `send_timestamp_ms` is Unix time in milliseconds at transmission. Send at real time with bounded queues. Live silence is valid PCM. If a finite authorized source ends while awaiting a reply, continue silent 40 ms frames while the input is open. The server determines speech boundaries. Do not synthesize local speech boundary messages. A held input or active half-duplex gate suspends transmission and discards newly captured microphone samples for that interval.

A local wake feature is opt-in. For a wake-triggered call, up to one second of permitted post-phrase speech may preserve a contiguous utterance. Exclude unrelated background speech. Keep this short buffer local until readiness. Catch up at no more than three times real time, then return to normal pacing. Bound setup buffering, avoid writing speech to disk and discard the buffer if admission fails or is cancelled. For a tap-triggered call, avoid uploading the device's own connect cue. Do not omit the start of an utterance immediately following a wake word.

| Received event `type` | Media data |
| --- | --- |
| `continuous_audio_video.delta` | Optional `audio_delta` object. `audio_delta.audio_frames` is standard Base64 PCM. If present, `audio_delta.format` has rate 24000 and type `audio/pcm` or an omitted type. Optional `audio_delta.num_channels` must be 1. A top-level `response_id` identifies the media provider's output stream. |
| `response.output_audio.delta`, `response.audio.delta` | Legacy form. The top-level `delta` string contains standard Base64 PCM in the same format. |

The decoded data must contain whole 16-bit samples. Reject an event over 192,000 decoded bytes (four seconds). The standard Base64 field is at most 256,000 characters. A video-only delta has no audio. Hold at most five seconds (240,000 bytes) each of pending and scheduled audio and at most 64 KiB of pending transcript text. Do not enqueue a burst of catch-up data without regard to output capacity.

### Conversation events

| Event `type` | Contract |
| --- | --- |
| `error` | The `error` object can have `code` of `session_dead`, fatal at any time. Other errors after readiness are advisory. Do not log their bodies. |
| `hatch.voice.switch_input_hold` | `held` must be a Boolean. While true, suppress input and discard queued captured frames that would otherwise leak through a hold transition. |
| `input_audio_buffer.speech_started` | A new user utterance begins. Track its `item_id` if present. Stop superseded playback and suppress its late output. Repeated IDs do not count as new utterances. |
| `conversation.item.input_audio_transcription.completed` | `item_id` and `transcript` identify the owner's final utterance. Trim whitespace and ignore empty text. Use this event for owner captions, affirmative and negative invitation responses, end phrases and eligible local actions. |
| `hatch.voice.input_suppressed` | The input with matching `item_id` was suppressed. Discard any waiting response and return to listening as appropriate. |
| `hatch.voice.turn_started` | Fresh `submission_message_id` and `item_id` signal that Muse accepted this utterance for processing. Associate them. Repeated pairs are idempotent. A conflicting pair is an error. |
| `hatch.voice.turn_settled` | `response_message_id` identifies a corresponding submission. `async_handoffs_pending` is an optional nonnegative count that distinguishes work handed off from an immediate local response. Avoid retiring unrelated or newer utterances. |
| `response.created` | `response.id` identifies the current output for cancellation, with optional `response.submission_message_id` for attribution. |
| `response.done`, `response.completed` | `response.id` identifies the completed response and `response.status` may describe its outcome. These events do not terminate the call. |
| `response.output_audio_transcript.delta` | Append the `delta` string to the active reply's caption. |
| `response.output_audio_transcript.done` | The full `transcript` replaces the partial caption. This is the end of one caption, not the end of the audio session. |
| `conversation.item.added` | A nested `item` with `type` equal to `session_control`, `name` of `stop` and nonempty `call_id` up to 128 characters signals remote stop. This ID is a control identifier. It is distinct from the admission ID and must never replace that ID in cleanup. |

Treat item and response identifiers as nonempty UTF-8 strings of at most 128 bytes without NUL. Keep a bounded set of recent IDs. Separate the lifetime of the visible thinking state from pending work. A settled task can leave audio in the queue. A handoff can release the visible thinking state until the next user input. Do not allow replayed events or late packets from an interrupted response to restart a caption or playback.

### Interruption and playback

The owner can interrupt playback. Flush the player promptly and stop output from the superseded response. When its active response ID is known, send one event with `type` of `response.cancel` and that `response_id`. Allow at most one second for this best effort. The microphone can resume after accounting for audio that has already reached the output hardware. On a new speech event, protect the fresh turn against late packets. A new response tied to the latest user item can be held briefly until a matching accepted turn arrives. Release that pending audio and text together, or discard them when the input was suppressed or superseded.

Default to half duplex. Include audible audio still queued in the system. A useful output threshold is an RMS of 300 on signed 16-bit samples. Wait through measured output latency, 200 ms of settling and input latency after the last audible output before reopening the input gate. Cap each reported device latency at two seconds. A long stream of zeros must not keep a call alive indefinitely. Weak speech can still be intelligible. Use activity estimates for timers rather than discarding all quiet PCM. A short sustained activity threshold of 120 RMS for 80 ms is appropriate for the silence countdown. An optional microphone noise gate should preserve a 400 ms low-level tail.

## 3. Call timing and supplemental captions

Silence timing begins only after readiness and pauses during recognized speech, server processing, a hold, outstanding replies and actual audible playback. Reset the waiting interval when speech or a reply finishes. The owner should see a final countdown during the last five seconds of idle time. The invitation answer window has its own timer. A natural question, including a Japanese question ending, merits more response time.

| User setting | Initial wait | After ordinary speech or reply | After a question |
| --- | --- | --- | --- |
| Short | 7 seconds | 10 seconds | 20 seconds |
| Standard | 7 seconds | 15 seconds | 30 seconds |
| Long | 14 seconds | 30 seconds | 60 seconds |

Use a 30-minute app call ceiling. An ongoing Muse reply or its processing may finish within up to two additional minutes. Normal idle timeouts and explicit hangup remain independent of that ceiling. A remote stop or clean end can drain authorized pending audio for up to about 5.2 seconds plus output latency. An explicit owner stop, revocation or app deactivation must stop local capture promptly.

The independent registered link can subscribe to the selected chat during a call. This allows text that Muse wrote without speaking to appear alongside other captions, including during video calls. Filter by the correct session and current call period, suppress duplicates of speech and delay briefly while the current spoken response completes. A failed caption subscription must never tear down working media.

## 4. Mandatory cleanup for either media mode

After an admission has been sent, every normal, cancelled, failed, timed-out or remotely terminated call requires a daemon-service POST to `/voice/end-call` with a JSON body. Do not let cancelled audio workers or a failing player prevent this request. Keep cleanup bounded to about ten seconds. Stop microphone input, stop accepting stale media and release the session resources even if cleanup fails. The media stream can half-close after sending the end request. There is no new call admission just to send an old cleanup.

| End request field | Meaning |
| --- | --- |
| `call_id` | Original local admission UUID |
| `call_started_at` | Original UTC start instant, ISO 8601 including exactly three fractional digits |
| `call_ended_at` | UTC end instant in the same format, at least one millisecond later than the start |
| `thread_id` | Accepted side chat ID when present. Omit for a main chat without an accepted thread. |

Require HTTP 2xx, top-level Boolean `ok` true and nested `result.ok` true for confirmed cleanup. A missing response, malformed acknowledgement or transport failure leaves cleanup unconfirmed. Pause automatic wake listening and show a useful recoverable warning. Retain the original request body for retry only with the same pairing and VM. Never regenerate the end times or change the call ID for a retry. Bound the pending queue to four distinct calls and a ten-minute lifetime. Attempt at most three resends, no retries after a 4xx rejection. Retry over a re-established authorized link before starting another call. A successful acknowledgement for the exact pending item can lift its automatic listening pause. Expiry and retry exhaustion alone do not establish success. The owner can re-enable listening explicitly. Remove old pending requests on unpair.

## 5. Video admission and signaling

**RT5.1** Video mode adds the remote avatar's live image to a full audio conversation. An iPad does not transmit pictures or supply a camera track. Confirm local support for Opus input and output and H.264 decoding before asking for admission. Give an understandable choice to use voice when unavailable. An ordinary video session has no guaranteed first greeting or transcript channel. Use the independent matching chat subscription for supplemental captions.

**RT5.2** On the authenticated media link's daemon service, GET `/voice/calls/media-endpoint`. The result requires a 2xx status, one UTF-8 JSON object with Boolean `ok` true and a `result` object. The result's `host` is a nonblank media hostname, `port` an integer from 1 through 65535, `vip_type` a case-sensitive enum and `enable_media_to_cosmos` an optional Boolean defaulting to false. Recognized endpoint names and their numeric identifiers are `META_AI` (2) and `HATCH` (8). Stop on unknown types or unusable endpoints. Do not contact services specified by arbitrary device commands.

**RT5.3** The admission is a daemon POST to `/voice/calls/join` with `Content-Type` of `application/json`. Once this request may have left the iPad, the cleanup obligation in section 4 applies even when the reply is lost or invalid.

| JSON member | Meaning |
| --- | --- |
| `payload_b64` | The standard Base64 encoding of the complete binary offer described below, without line breaks |
| `call_id` | Original local admission UUID |
| `call_media_type` | `video` |
| `device_id` | Paired device node ID |
| `proactive_greeting_enabled` | Boolean false |
| `enable_media_to_cosmos` | The Boolean from the endpoint response, or its default |
| `thread_id` | Selected side thread, omitted for Main |

No device class, local camera or screen declaration is needed. Success requires a 2xx result with `ok` true and a nonempty string in `result.payload_b64`. Decode it as standard Base64 with a hard limit of 16 KiB on the answer bytes.

### Binary offer

**RT5.4** The payload uses Apache Thrift Compact protocol data structures. It consists of two consecutive unnamed structures, header first and body second. There is no Thrift RPC message envelope or intervening length prefix. Each structure has its own field numbering and STOP byte. Numbers here are decimal field IDs. Compact wire types relevant to sending are binary (8), signed i32 (5), Boolean false (2) and nested structure (12). Use standard Compact field deltas, signed ZigZag integer values and unsigned lengths. Text in binary fields is UTF-8. Random identifiers and secrets are fresh for a single call. None are account credentials or derived from the Bluetooth or Noise identities.

| Structure | Field | Type | Content |
| --- | --- | --- | --- |
| Header | 1 | Binary text | Random nonzero-leading 10-digit decimal client session identifier |
| Header | 3 | i32 | Random transaction number in the range 1 through 2147483646 |
| Body | 1 | Structure | Join request |
| Join request | 1 | Binary text | Client ICE username fragment, 4 characters |
| Join request | 2 | Binary text | Offered server ICE username fragment, 16 characters |
| Join request | 3 | Structure | Media secrets |
| Join request | 4 | Binary text | Client certificate fingerprint |
| Join request | 5 | Binary text | Server certificate in PEM |
| Join request | 6 | Binary text | Endpoint hostname immediately followed by a colon and the decimal port |
| Join request | 8 | i32 | Active identity role, 1 |
| Join request | 11 | i32 | Assistant audio, 1 |
| Join request | 12 | i32 | Assistant video, 2 |
| Join request | 13 | i32 | Numeric endpoint identifier from RT5.2 |
| Join request | 14 | Boolean | False |
| Join request | 16 | Binary | Separately serialized Compact session parameters, including their own STOP |
| Media secrets | 1 | Binary text | Standard Base64 of 30 independently random bytes for this SRTP session |
| Media secrets | 2 | Binary text | Client ICE password, 24 characters |
| Media secrets | 3 | Binary text | Server ICE password, 24 characters |
| Media secrets | 4 | Binary text | Ephemeral server identity private key in PKCS #8 PEM |
| Session parameters | 1 | i32 | 0 |
| Session parameters | 2, 3 | Binary | Two present, zero-length values |
| Session parameters | 4 | Binary text | Same side-thread UUID as the JSON member, absent for Main |

**RT5.5** Both username fragments and passwords use independently selected characters from upper- and lowercase ASCII letters, decimal digits, plus and slash. For the identity fields, each call has two fresh, separate P-256 identities with self-signed X.509 v3 certificates using ECDSA with SHA-256. Use ordinary positive random serials, equal subject and issuer and a validity range that includes the call. A one-day allowance before the current day and a 30-day validity window after it accommodate clock differences. The client fingerprint is the literal lowercase algorithm name `sha-256`, a single space, then the SHA-256 digest of the DER certificate as 32 pairs of uppercase hexadecimal digits separated by colons. The client private key is never sent. The server certificate and corresponding one-call private key belong together. PEM uses the labels `CERTIFICATE` and `PRIVATE KEY`, 64-column standard Base64, LF separators and a final LF. The one-call server key travels only in this encrypted, authorized admission. No DTLS handshake takes place on the media sockets. Keep all offer secrets, payloads, session descriptions and identity material out of logs, persistence, analytics, diagnostics and user-facing errors.

### Binary answer

**RT5.6** The answer also contains a Compact header and body. Optional header field 4 is a numeric status and must be 200 if present. Body field 2 must be a structure. Its field 1 is the nonempty UTF-8 server ICE username fragment for connectivity checks. Use the returned value even when it differs from the offered value. Fields 2 and 3 are optional UTF-8 IPv4 and IPv6 address strings respectively. Missing addresses permit DNS resolution. Missing required fields, invalid known field types, truncated data, unsupported encodings, impossible lengths, overlong integers, more than eight levels of nesting or a refused status are admission failures. Standard unknown fields, including lists, sets and maps, may be skipped only within the valid input bounds. No nested count may cause an unbounded allocation.

## 6. Video media paths and consent

**RT6.1** This service is an ICE-lite peer. The iPad is controlling. Try the distinct valid announced IPv4 and IPv6 addresses promptly, adding DNS results for the original endpoint as they arrive. Use the original port on all paths. Allow UDP and TCP to compete. Each UDP datagram contains one packet. TCP uses RFC 4571 framing for both STUN and media, with a two-byte unsigned network-order length followed by that many bytes. A read may contain partial frames or several frames. A TCP connection attempt has a five-second limit. The overall readiness deadline covers all paths and must still expire if a DNS lookup stalls.

**RT6.2** Connectivity checks use STUN Binding requests per RFC 5389 and ICE per RFC 8445. The header has message type 0x0001, network-order body length, the standard magic cookie 0x2112A442 and a fresh unpredictable 96-bit transaction ID. Use the following attributes in order with standard 32-bit alignment. The length of each attribute excludes its alignment padding.

| Attribute | Type | Content |
| --- | --- | --- |
| USERNAME | 0x0006 | The returned server fragment, a literal colon and the client fragment |
| PRIORITY | 0x0024 | Unsigned 32-bit priority 0x6EFFFFFF for UDP and 0x5AFFFFFF for TCP |
| ICE-CONTROLLING | 0x802A | One random 64-bit tie-breaker shared by this session's checks |
| USE-CANDIDATE | 0x0025 | Empty, only for nomination and subsequent nominated checks |
| MESSAGE-INTEGRITY | 0x0008 | Standard 20-byte STUN HMAC-SHA1 integrity using the offered server ICE password as the short-term credential |
| FINGERPRINT | 0x8028 | Standard four-byte STUN CRC fingerprint |

The integrity calculation uses the STUN header length through MESSAGE-INTEGRITY and covers the header and preceding attributes. The fingerprint uses the final header length. A fingerprint alone cannot authorize a path.

**RT6.3** Check immediately on each connected path and approximately every 200 ms while undecided, without USE-CANDIDATE. A valid check reply is a Binding success (0x0101) with matching cookie, bounds, current unconsumed transaction ID on that same path, no more than five seconds old and verified MESSAGE-INTEGRITY under the server ICE password. Bound outstanding checks to 64. Reject unmatched, duplicate, malformed or unauthenticated replies. The first validated path wins. Close all others, including pending TCP connections. Nominate the winner immediately. Accept media only over that path. Send nominated freshness checks approximately every four seconds. Thirty seconds without a valid consent reply, or loss of the selected connection, ends the media session. Fresh media and consent are separately required. STUN packets, RTCP reports including BYE, invalid authentication, stale replays and traffic on losing sockets never count as incoming RTP activity.

## 7. Video codecs and media protection

**RT7.1** The negotiated secure media profile is RFC 3711 `AES_CM_128_HMAC_SHA1_80`. The first 16 raw bytes of the offered key material are the master key and the remaining 14 bytes are the master salt. Both directions use the same offered master material, separate per-source state and the standard distinct RTP and RTCP derivations. Key derivation rate is zero, authentication tags are 80 bits and there is no MKI. Standard RTP rollover and authenticated SRTCP indices apply. Outbound encrypted SRTCP starts at index 1. Require authentication and a 64-packet replay window per source and protocol before accepting content. Never allow rejected traffic to advance playback, counters used for cryptographic acceptance or liveness. Use established platform cryptographic facilities. Never send clear RTP or RTCP as fallback.

**RT7.2** Media uses multiplexed RTP version 2 and RTCP over the selected path. Use the network byte order and standard CSRC, extension, padding, marker and timestamp handling. For RTCP demultiplexing the complete second byte is in 192–223. A report alone neither authorizes a session nor requests hangup.

| Direction | SSRC | RTP payload type | Meaning |
| --- | --- | --- | --- |
| iPad to service | 100 | 111 | Opus voice |
| Service to iPad | 200 | 111 | Opus reply |
| Service to iPad | 201 | 127 | H.264 video |
| iPad to service | 101 | RTCP picture feedback | Local feedback sender, no local video |

**RT7.3** Opus uses a 48,000 Hz clock, mono, 20 ms per packet, voice mode and a 32 kbit/s send target. A 20 ms interval is 960 samples. The initial sequence number and timestamp are random. Each transmitted packet advances the 16-bit sequence by one. Time advances 960 ticks per interval even if the encoder has withheld output during startup. Do not send an empty Opus packet. Outgoing voice uses an ordinary 12-byte RTP header without marker. Playback rejects late or repeated audio across sequence wrap. Local audio capture and output may use different hardware rates. Preserve speech speed, apply proper sample rate conversion, and keep bounded delay. In half duplex, continue sending encoded silence through the audible reply and for 300 ms plus capture latency after playback finishes. This differs from the audio-only stream's input hold. A local interruption promptly flushes pending audio.

**RT7.4** Video uses H.264 per RFC 6184 with a 90 kHz clock. Accept single NAL units of types 1–23, STAP-A aggregates of type 24 with network-order 16-bit NAL lengths, and FU-A fragments of type 28. A complete marked access unit may contain several NAL units. Keep each unit within 2 MiB and 256 NAL units. Discard incomplete, malformed or discontinuous access units and wait for a usable IDR picture after a loss. Respect sequence wrap, access unit boundaries, SPS and PPS updates, coded size, cropping and orientation. A standard decoder may require conversion between Annex B and length-delimited H.264 samples. Avoid presenting partial pictures or decoding a fresh stream starting from a dependent picture.

**RT7.5** Send a protected picture loss indication at connection, after a broken sequence or decoder recovery request and about one second after first usable video. Limit requests to one per second. The RTCP payload-specific feedback packet has version 2, FMT 1, packet type 206, length field 2, sender SSRC 101 and media SSRC 201. A stalled renderer may drop pictures and request a new IDR without blocking audio, signaling, consent or hangup. Display the remote picture at its actual aspect ratio. Keep voice going when only the picture freezes or the local decoder stops. Return to a useful room or still image when necessary. Ten seconds without accepted incoming media after connection ends the call with reason `media_lost`, even if STUN is healthy. The app's ordinary silence and overall timers remain active. Release decoder buffers, sockets, audio and feedback timers on every exit.

## 8. Realtime acceptance

| Requirement | Observable check |
| --- | --- |
| RT1 | Reject mismatched ownership, permission denial, stale prewarming and concurrent admissions. Verify that the prompt itself never opens a microphone, that unauthorized automatic recording remains blocked, and that a permitted answer timer starts only after the prompt. Changing the next chat must not redirect a call in progress. |
| RT2A | Verify audio startup with a peer that waits for both initial lines before sending the status. Exercise multiple lines per chunk, split multibyte UTF-8, refusal and missing, repeated or mismatched session identity. No captured speech precedes readiness. |
| RT2B | Confirm 24 kHz framing, duration, timestamps, conservative buffering, half duplex, hold and release, and valid legacy audio. Detect malformed Base64, odd PCM lengths, foreign rates and oversized deltas. No held audio escapes later. |
| RT2C | Check captions, duplicate utterances, suppressed turns, delayed acceptance, pending handoffs, overlapping response IDs, barge-in, remote stop, late packets and advisory versus fatal errors. Never substitute a response or control ID for the admission ID. |
| RT3 | Simulate initial silence, an ordinary answer, a question, thinking, held input, audible playback, disconnection, an extended reply at the call ceiling and an unrelated chat. Verify each timing preset and subtitle isolation. |
| RT4 | Check end acknowledgement after normal exit, cancellation, lost admission reply, timeout, media failure and permission withdrawal. Verify bounded retry with exactly the original identity and timing, account isolation, 4xx handling and wake-listener pause. |
| RT5 | Verify each endpoint type, both chat destinations, the two Compact structures, fresh media credentials, matching ephemeral certificate and private key, answer validation and immediate cleanup after a malformed admission response. Do not record actual secrets as test artifacts. |
| RT6 | Verify UDP over both address families, TCP when UDP is unavailable, framing across fragmented reads, delayed DNS, competing candidates, wrong-path replies, expired consent, cancellation and loss while receiving control traffic. |
| RT7 | Confirm interoperable protected Opus and H.264 in both normal and loss conditions. Include audio rollover, packet rejection, interrupted aggregates, fragmented IDR, changing parameter sets, slow rendering, PLI rate, picture-only loss, silence substitution and total media timeout. Verify absence of local camera traffic. |

Local format and state checks can run without a live account. Actual route changes, microphones, speakers, service admission, protected media and usable end-to-end latency require an authorized device session. Record those outcomes separately and never imply that simulated traffic established a live connection.
