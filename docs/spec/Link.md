# MusePad device link and messaging

This document specifies the information an iPad must exchange with a Muse account and its virtual machine (VM). It describes wire data, observable outcomes and acceptance checks. Names in backticks are literal protocol identifiers, header values, URLs or standard types. No credentials, account assets or preset device identity are needed to build the app.

## 1. Trust and pairing lifecycle

MusePad is a network-connected community gadget. The iPad uses its own internet connection. A second phone running the Muse app is the Bluetooth central during setup. After setup the iPad talks to the paired owner's VM directly. This is a foreground app. Bluetooth advertising, recording, remote actions and foreground sessions must cease when the app leaves the foreground. Allow sufficient time to send an end-of-call notice on a background transition, without continuing to capture audio.

The owner obtains a personal Gadget SDK token at https://gadgets.muse.ai/settings/sdk-tokens after reviewing https://gadgets.muse.ai/sdk-terms. In the phone app under Settings and Devices, the owner enables developer mode and allows community devices. Explain why a second device is required before asking for the token. A current SDK token consists of `mgst_` and a canonical unpadded Base64url representation of 32 bytes, totaling 48 ASCII characters. The final character must preserve the required zero pad bits. Treat the entire string, including the prefix, as a secret. Accept the actual token only in the app's secure input. Trim outer whitespace, reject embedded controls and blank or incomplete values. Never log, export, bundle or send diagnostics containing a credential, session key, captured voice, chat content or personal identifier. Show a device name for pairing and a connection state. Only the owner starts advertising. Offer a visible cancel action and a bounded pairing window. The phone confirms the link, so pair in a private setting. When the owner submits a different SDK token, explain the account reset first. A cancellation preserves the existing pairing. Confirmed replacement invalidates the old pairing and personal data before using the new token. Resubmitting the same token alone must not cause a reset.

For the iPad, explain Bluetooth use in `NSBluetoothAlwaysUsageDescription`. Request access when the owner starts pairing. Handle denied, restricted, unavailable, powered off and reset states. The microphone and any speech permissions belong to the voice features, independently of pairing.

### Stable identity

The device uses a generated identifier shaped like an Ethernet address, six random bytes, locally administered and unicast. The least significant bit of the first octet is zero and the next bit is one. The string form is six pairs of lowercase hexadecimal digits with colon separators. It never comes from the hardware address. Keep the identity stable for an installation. It can outlive a local unpair. The suffix is the final six hex digits without separators.

| Name | Value |
| --- | --- |
| `mac` | The generated lowercase address string |
| `device_id` in pairing | The literal prefix `hatch-link:` followed by the address string |
| `node_id` | The prefix `gadget-` followed by the lowercase suffix |
| Bluetooth local name | The prefix `MuseGadget` followed by the uppercase suffix |
| Setup `model` | `hatch_link` |
| Setup `version` and `firmware_version` | A stable dotted version string, for example `1.0.0`, identical throughout the pairing exchange |

After provisioning, the stored node ID is authoritative for registration, chat, calls and token rotation. The paired node ID must not be regenerated while using its credentials. Call and chat parameters called `device_id` use the node ID, unlike the setup parameter of the same name.

### Bluetooth service

Advertise the service UUID and local name. CoreBluetooth peripheral advertising supports both of these values. Manufacturer data is unnecessary. Use a primary GATT service. Bind one central to each pairing exchange. Accept either subscription or writing first. Do not let a second central contribute fragments, read secrets or receive the first central's notifications. Reset state on unsubscribe. Accept complete batches of valid writes and acknowledge the batch according to the CoreBluetooth contract. Respect notification backpressure and resume when the central can receive data. Remove the service and stop advertising at completion or cancellation.

| GATT role | UUID | Access |
| --- | --- | --- |
| Setup service | `7FDD3D1C-38EA-46CF-8B46-314ECF5F240C` | Primary |
| Phone to iPad | `4D593029-28A2-4A6E-A1F0-3C2D5E8F9B01` | Write and write without response |
| iPad to phone | `D75DC4CA-7B2B-4E9C-8F0A-1D2E3F4A5B6C` | Notify and read. Reads return the most recent nonsecret plaintext status or `idle` |

A packet beginning with byte 0xFE has a three-byte header. The next two unsigned bytes are the zero-based fragment index and total fragment count. The remaining bytes carry the fragment. Any other initial byte denotes an entire unfragmented message. One logical message is at most 8,192 bytes and at most 255 fragments. A notification can carry at most the lower of 160 bytes and the central's maximum update length, including this header. The update length already accounts for the three bytes of ATT overhead. A nominal MTU of 23 therefore gives 17 fragment payload bytes. Pace outgoing fragments about 50 ms apart. Assemble only ordered fragments. A new index zero begins a new message. Discard an incomplete assembly when the advertised count changes, an index is unexpected, the count is zero, a header is truncated, the size limit is exceeded or the central disconnects. The payload is a UTF-8 JSON object except for the pre-encryption status strings described below.

### Discovery and hello

Incoming messages identify the operation in `action`. The phone may ask for `get_device_info` at any time. The response has `type` of `device_info`, `version`, `mac`, `device_id`, `node_id`, `model`, `build_sha` as a string that may be empty, `network_ready` as a Boolean, `pairing_protocol` as the number 5, `pairing_auth` of `none`, `pairing_auth_epoch` of zero and `pairing_policy` of `confirm_app`. Omit `wifi`, `wifi_auth` and `mgcommands` to follow the network-connected setup flow. For a pre-pairing `get_version` probe, the version status has the literal prefix `version:` followed by the setup version.

Before encryption, allow discovery and the pairing handshake only. Protected operations attempted in plaintext before the hello receive `error_encryption_required`. Further cleartext commands after the hello are ignored except discovery and pairing protocol messages. The other unfragmented plaintext errors are `error_pairing_invalid_hello`, `error_pairing_unavailable` and `error_pairing_decrypt`. These statuses never include arbitrary peer data.

The phone's `pairing_client_hello` supplies a numeric `version` of 5, `pairing_auth` of `none`, `pairing_policy` of `confirm_app`, strings `mobile_pub` and `mobile_nonce`. The public key is an X9.63 uncompressed P-256 point of 65 bytes beginning with 0x04. The nonce is 16 random bytes. These and all binary fields in the setup protocol use unpadded URL-safe Base64. Reject malformed strings, oversized material (more than 4,096 characters for a key or nonce), invalid points and unsupported policies. Generate an independent ephemeral P-256 agreement key and a fresh random 16-byte device nonce for each new exchange. Use established platform cryptography such as Apple CryptoKit.

### Pairing transcript and records

The exact transcript is UTF-8 text. The first line is the literal `hatch-link-pairing-v5`. Each remaining line consists of one field name, an equals sign and its text value. There are no quotes, spaces around the equals sign, carriage returns or final line break. Use one LF between consecutive lines. The field order and spelling are essential.

| Line | Field | Value |
| --- | --- | --- |
| 2 | `version` | `5` |
| 3 | `initiator_role` | `mobile` |
| 4 | `responder_role` | `link` |
| 5 | `device_id` | Setup device ID |
| 6 | `node_id` | Setup node ID |
| 7 | `mac` | Generated address |
| 8 | `model` | `hatch_link` |
| 9 | `firmware_version` | Setup version string |
| 10 | `selected_cipher_suite` | `p256-hkdf-sha256-aes-gcm-v1` |
| 11 | `pairing_auth` | `none` |
| 12 | `pairing_auth_epoch` | `0` |
| 13 | `pairing_policy` | `confirm_app` |
| 14 | `confirm_timeout_seconds` | `0` |
| 15 | `mobile_pub` | Phone's encoded key |
| 16 | `device_pub` | Encoded iPad public key |
| 17 | `mobile_nonce` | Phone's encoded nonce |
| 18 | `device_nonce` | Encoded iPad nonce |

`transcript_hash` is the SHA-256 digest of all 18 lines. The shared secret is the 32-byte P-256 ECDH output. Standard HKDF-SHA256 with that shared secret produces a 32-byte session secret. Its salt is the SHA-256 digest of the raw phone nonce, raw iPad nonce and raw transcript digest in that order. The information string is `hatch-link ble setup v1`. Two independent HKDF-Expand operations use this session secret as their already extracted key. The information strings are `mobile->device` and `device->mobile`, respectively. Each yields a 32-byte AES key in the named direction. The session ID is the first 16 bytes of the SHA-256 digest of the UTF-8 label `hatch-link session id v1`, raw transcript digest and raw ECDH output in that order. There are no separators in these binary digest inputs.

The iPad response has `type` of `pairing_ready`, a numeric `version` of 5, identity and policy values from lines 5 through 9 and 11 through 13, and `device_pub`, `device_nonce`, `transcript_hash`, `session_id`. The last four values use the setup binary encoding. The phone must finish within 60 seconds.

A protected record uses `action` on the phone's envelope and `type` on the iPad's envelope. The value is `pairing_encrypted`. Other fields are the encoded `session_id`, `counter` as an unsigned 64-bit decimal string, `ciphertext` and a separate 16-byte `tag` in the setup encoding. Use AES-256-GCM. Each direction starts at counter zero and advances once per record, with no gaps or reuse. The 12-byte GCM nonce starts with direction byte zero for phone to iPad or one for iPad to phone. Three zero bytes and the eight-byte big-endian counter follow. The authenticated data is UTF-8 text with exactly four parts separated by single vertical bars. The parts are `hatch-link ble setup v1`, encoded session ID, direction label `m2d` or `d2m`, and decimal counter. The encrypted data contains one UTF-8 JSON object. Reject mismatched sessions, omitted or repeated counters, invalid tags and expired records. End the exchange on authentication failure, discard keys immediately, signal the pairing error when possible and withdraw the service after about 300 ms.

The initial authenticated phone message consists solely of `action` with value `pairing_client_finished`. A valid first record allows the iPad to return a protected object with `type` of `status`, `status` of `pairing_confirmed` and `sdk_token` holding the owner's SDK token. Only this protected confirmation carries the SDK token during setup. Allow up to 120 seconds after confirmation to receive settings and up to 120 seconds for provisioning after receipt. A fresh authorized settings submission can restart the latter window. Unknown or premature protected requests receive status values `error_unknown_action`, `error_invalid_command` or `error_pairing_confirm_required` as appropriate.

### Provisioning

A protected `wifi_scan` request receives a protected `wifi_scan_result` in `type`. The `networks` array contains one option with `ssid` of `Use current connection`, integer `rssi` of −40 and Boolean `secure` of false. This selects the iPad's existing network. Do not request, store or apply a Wi-Fi password.

A protected `provision_v2` requires `ssid` and `password` as strings, `token_type` equal to `device`, and nonempty strings `access_token` and `refresh_token`. Discard both network strings immediately. Reject control characters in credentials. The optional `api_url` and `api_url_v2` fields may be empty or exactly `https://api.muse.ai` or `https://hatch-api.meta.ai`. The optional `noise_host` may be empty or exactly `hatch.metaaivm.com`. The API root uses `api_url_v2` when present, otherwise `https://api.muse.ai`. Missing noise host selects the sole allowed host. An optional `preferred_vm_id` of 1–64 printable non-space ASCII characters selects a preferred VM if available. Disregard invalid preferences. The optional `username` need not be retained.

Use protected status objects throughout, with `type` of `status` and the status name in `status`. Report `wifi_connecting` before the network check. Report `wifi_connected` when the iPad already has connectivity. A `wifi_failed` permits retry in this same session and can include `reason` of `no_ip`, `timeout` or `muse_unreachable` when known. Relevant statuses are `error_missing_credentials`, `error_invalid_host`, `error_operation_in_progress`, `wifi_connecting`, `wifi_connected`, `wifi_failed`, `auth_failed`, `error_storage` and `auth_ok`. Verify that VM discovery succeeds with a usable VM before saving the credentials. Ensure the same central and pairing session remain valid through this asynchronous step. Commit the owner data before reporting `auth_ok`. Close Bluetooth setup about 1.5 seconds after success to allow the phone to finish. Authentication or storage failures close after about 0.5 seconds. Start registration promptly after success as the phone waits for online confirmation.

### Owner separation

Keep the SDK token and device token pair in the app's nonsynchronizing Keychain, device-only and accessible while unlocked. Write the credential pair as a single protected change with the node ID, save time, chosen endpoints, VM preference and a fresh owner identifier. Do not treat a locked Keychain as an unpair. Bind the stored owner to the installation so a reinstall cannot silently resume a different owner's pairing. Protect cached avatars, rooms, notes, conversation state and pending work by owner and VM. Clear all of these, along with authentication secrets and active streams, on a local reset or verified remote removal. Network callbacks begun before the reset must never modify a later owner's state. Do not assume that an ordinary connectivity failure means credentials were revoked.

## 2. Device API, VM discovery and reconnect

Only the two HTTPS roots listed above accept device credentials. Use system TLS trust, no cookies or persistent response caching, and a product-specific User-Agent. Follow at most five redirects and only within the same scheme, host and effective port. A POST must retain its method and body and may follow only 307 or 308 responses. Never forward a proxy authorization header. Follow the same origin restriction for WebSocket upgrades. Use UTF-8 JSON and `application/json` for POST bodies.

| Request | Authentication and content | Successful result |
| --- | --- | --- |
| GET `/fetch_vms` | `Authorization` carries the Bearer scheme and the device access token. `X-API-Version` is `1.0.0`. Allow 15 seconds. | A JSON object containing `vm_list`, an array. A nonempty `error_title` or `backend_error_code` indicates failure even on HTTP success. |
| POST `/device_token/refresh` | `Authorization` carries the Bearer scheme followed by the prefix `hatch_refresh:` and the token body, with exactly one prefix. Use the portion after the final colon of the stored refresh token. Send `device_id` equal to the paired node ID and `sdk_token` equal to the owner's SDK token. Never attach the access token to this operation. | Both new token strings, `access_token` and `refresh_token`, at the top level or inside `payload`. Require both to be valid before replacing either. |
| POST `/vm/wake` | Device access Bearer, `vm_id` for the selected VM. Allow 10 seconds. | Request to resume an unreachable VM. Throttle to once per 30 seconds across the account. |

A VM entry needs a nonempty `vm_auth_token` and a `vm_ws_url` or older `vm_url`. Prefer `vm_id`. Its fallback is the first DNS label of the VM URL. `vm_name` is a display label and must never serve as an identifier. Optional `default` or legacy `is_default` is Boolean. For an ordinary initial connection use a matching `preferred_vm_id`, then the default, then the first usable entry. A session already bound to a VM, a call, a pending cleanup or a named side chat must remain on that VM. The VM URL is metadata. Only the allowed Noise host is the actual WebSocket destination.

A device access token typically lasts four hours. Rotate it after about three hours, or on a 401 from VM discovery, and retry discovery once with the new credentials. Never overlap rotations of the same refresh token. Record an in-progress rotation securely before transmission, since an interrupted refresh may already have advanced the account's token pair. Save the new pair atomically before using it and clear the marker. After a failed or ambiguous refresh wait at least 300 seconds, even through a restart. A definite refresh rejection with HTTP 401 requires re-pairing. If the preceding refresh had an uncertain outcome, preserve only a nonsecret held identity to explain the re-pairing. An upgrade failure with 401 or 403 requires fresh VM discovery. The per-VM Bearer is different from the device Bearer.

### Establishing a socket

The control socket uses `wss://hatch.metaaivm.com/v1/noise`. Supply `vm_id` as a single query parameter. Percent-encode the identifier in UTF-8 and leave unreserved characters, especially hyphens, unchanged. The upgrade `Authorization` header carries the Bearer scheme and the selected VM's `vm_auth_token`. For the dedicated media connection use the same VM and an additional query parameter `app_id` of `hatch-web`. The media connection does not register as a second gadget.

Allow about 20 seconds for the handshake on the control connection. Each Noise message occupies one complete WebSocket binary message. Cap incoming WebSocket messages at 128 KiB. A text message during handshake is an error. Ignore text messages after the handshake. Use a WebSocket ping every 20 seconds with a 20-second timeout. Reconnect on loss of transport, control stream reset or closure, or failure to register. Restore subscriptions and register again on the new connection. Stop reconnecting when the owner has unpaired, credentials have been revoked, or the app is inactive.

Use short exponential reconnect waits starting at two seconds and capped at one minute, with jitter to avoid synchronized retries. After a healthy period of at least 30 seconds, a one-second initial retry is appropriate. For 502, 503 or 504 on a selected VM, a wake request may be appropriate when the owner wants a connection. Respect `Retry-After` on 429 and 503, bounded between 30 seconds and one hour. Repeated authentication rejection or 404 for the same VM warrants a longer per-VM cooldown of up to ten minutes. Avoid waking a sleeping VM solely to refresh an avatar. Distinguish recovering from unpaired in the UI and provide a manual retry affordance.

## 3. Noise XX transport

The exact Noise protocol name is `Noise_XX_25519_AESGCM_SHA256`. The iPad is the initiator. Use the standard Noise Protocol Framework XX handshake with an empty prologue, X25519 key agreement, SHA-256, HMAC-SHA256 and AES-256-GCM. Apple CryptoKit provides the corresponding primitives. Use a new static and ephemeral agreement key on every connection. This protocol performs access authentication in the WebSocket upgrade. The third handshake payload is empty. There is no custom identity blob. Validate keys and authenticated data through the platform cryptography APIs. Reject a failed agreement or an all-zero shared secret.

The initial Noise handshake hash and chaining key are the ASCII protocol name right-padded with zero bytes to 32 bytes. Mix the empty prologue as specified by Noise. For all Noise hash updates the current 32-byte handshake hash precedes the new bytes. Noise agreement updates use standard Noise HKDF with the existing chaining key as salt, the agreement result as input key material, empty information and two 32-byte outputs. The first output replaces the chaining key and the second becomes the current cipher key with a fresh zero nonce counter. During handshake the associated data is the current handshake hash. Hash transmitted ciphertext including its authentication tag, or unencrypted plaintext before a key exists. The handshake includes the hash update for the initial empty payload.

| Binary message | Sender | Interoperability requirements |
| --- | --- | --- |
| 1 | iPad | Raw 32-byte ephemeral public key. The empty first payload is unencrypted and occupies no bytes. |
| 2 | Server | At least 96 bytes. The first 32 bytes are the server ephemeral public key. After the ephemeral-to-ephemeral agreement, the next 48 bytes authenticate and encrypt the server's 32-byte static public key. The client ephemeral to server static agreement precedes the remaining authenticated payload, which includes at least a 16-byte tag. |
| 3 | iPad | The encrypted iPad static public key and tag occupy 48 bytes. The client static to server ephemeral agreement precedes the final 16-byte tag for the empty payload. The entire message is 64 bytes. |

After the handshake, the standard Noise Split operation uses the current chaining key and empty input. Its first 32-byte output protects iPad to VM traffic and the second protects VM to iPad traffic. Both directions start fresh counters at zero. Transport associated data is empty. AES-GCM ciphertext on this wire always has its 16-byte tag appended. The nonce itself is implicit. The 12 nonce bytes consist of four zero bytes and the unsigned 64-bit counter in **big-endian** order, for handshake and transport. The protocol ceiling is below 9,007,199,254,740,991. A new key restarts its own counter. Serialization is required across every stream on one socket. Once encrypted, records must reach the wire in exactly that order without interleaving earlier and later frames or losing a frame on cancellation. A failed authenticated record or a broken send invalidates the entire connection. Never reuse the old transport after an error.

### Binary envelope fields

Wire messages use standard Protocol Buffers encoding without an outer message length prefix. Integers, enumerations and Booleans use varints (wire type 0). Signed int64 fields use ordinary two's complement representation without ZigZag. Strings are UTF-8. Strings, bytes and embedded messages are length-delimited (wire type 2). Default zero, false and empty values may be omitted. Preserve repeated headers. Ignore well-formed unrecognized fields. Reject invalid field tags, overflowing varints, lengths beyond the remaining buffer, unexpected types on required fields and invalid UTF-8. Validate against bounds before allocating.

Each authenticated plaintext is one transport fragment. A complete ordered set of fragment payloads forms one service envelope. A single fragment still has the transport wrapper. Distinct envelopes can be in progress simultaneously.

| Message | Field number | Type | Meaning |
| --- | --- | --- | --- |
| Transport fragment | 1 | int64 | `chunk_id`, fresh random 64-bit identifier shared by all fragments of one envelope |
| Transport fragment | 2 | uint32 | `chunk_index`, zero-based |
| Transport fragment | 3 | uint32 | `total_chunks`, include 1 for a single fragment |
| Transport fragment | 4 | bytes | Portion of serialized service envelope |
| Outgoing service request | 1 | enumeration | Service number, omitted for daemon (0), set to 6 for gadget |
| Outgoing service request | 2 | bytes | Serialized service frame |
| Incoming service response | 1 | bytes | Serialized service frame. The incoming envelope does not repeat the outgoing service selector. |
| Service frame | 1 | int64 | `stream_id`, positive per-connection request number, starting at 1 and increasing for each new request |
| Service frame | 2 | message | Application request |
| Service frame | 3 | message | Application response |
| Service frame | 4 | message | Additional body chunk |
| Service frame | 5 | message | Stream reset |
| Application request | 1 | string | Uppercase HTTP verb |
| Application request | 2 | string | Relative path starting with slash, including query when needed |
| Application request | 3 | repeated message | Header |
| Application request | 4 | bytes | First or entire request body |
| Application request | 5 | Boolean | End of request body |
| Application response | 1 | integer | HTTP status |
| Application response | 2 | repeated message | Header |
| Application response | 3 | bytes | First or entire response body |
| Application response | 4 | Boolean | End of response body |
| Header | 1 | string | Header name |
| Header | 2 | string | Header value |
| Body chunk | 1 | bytes | Additional body data |
| Body chunk | 2 | Boolean | End of this direction's body |
| Reset | 1 | enumeration | Zero unspecified, 1 cancelled, 2 timeout, 3 protocol error, 4 refused, 5 internal failure, 6 unavailable |
| Reset | 2 | string | Optional reason |

Each service frame has exactly one payload variant from fields 2 through 5. The fragment payload limit is 65,489 bytes. Accept 1–256 fragments per envelope, at most 16 incomplete envelopes at once and at most 16 MiB per assembly. Drop incomplete assemblies after 60 seconds. Reject conflicting totals, duplicates or invalid indexes. Apply an overall memory budget as well.

Every chunk and reset belongs to its original stream and service. A normal one-shot request, even a bodyless GET, marks its request body complete. A duplex request leaves its body open. The VM may send an initial response with body bytes and later body chunks. Reception ends on the response-direction end flag. Half-closing one direction leaves the other direction readable. Streaming data should be consumed as it arrives with bounded buffering. Close or reset completed and cancelled streams, discard late frames for retired stream IDs and release all waiting requests exactly once when the link dies. Use about 1 MiB as a default buffered response cap, with explicit limits for each media type.

## 4. Registration, device capabilities and remote commands

Start a duplex POST to `/api/gadget/control` on gadget service 6. Keep the request open. Send the registration immediately in a body chunk, without waiting for a completed HTTP response. The response must have a 2xx status. Both directions carry independent JSON records. Each record starts with a four-byte **little-endian** unsigned length of its UTF-8 JSON body in bytes. A zero length means keepalive. Handle a split length, split body and several records per chunk. Drop malformed JSON. Reject incoming lengths above 4 MiB and outgoing records above 256 KiB. Do not assume transport chunk boundaries coincide with records.

| Registration field | Meaning |
| --- | --- |
| `type`, `method`, `id` | `req`, `link.register` and a fresh UUID string |
| `params.node_id` | Paired node ID |
| `params.display_name` | MusePad |
| `params.platform`, `params.version` | `ios` and a dotted app version |
| `params.device_family` | `gadget` |
| `params.model_id` | Stable model identifier of 1–64 lowercase ASCII letters, numbers or hyphens. The prefixes `muse-` and `esp-link` are reserved. `musepad-ipad` is a valid choice. |
| `params.metadata.model_name` | Printable ASCII descriptive name, 1–128 characters, excluding quotation marks and backslashes |
| `params.is_wakeup_supported` | Boolean false. A foreground wake word is separate from remote transport wakeup. |
| `params.commands_v2` | Object keyed by supported command names |

The registration acknowledgement uses the matching `id` and no `method`. A non-null `error` or false `ok` rejects the registration. Allow about 20 seconds. Do not advertise the device as connected or execute device commands until registration succeeds. An event or method named `link.unpaired` or `node.unpaired` means immediate revocation. Apply this even while a command is waiting for owner consent.

Each command descriptor has a concise `description`, `required` and `optional` parameter objects keyed by argument name and optionally `timeout_ms`. Each parameter has a `type` from `string`, `integer`, `number`, `boolean`, `object`, `array`, and a `description`. Prefer lowercase domain and action names separated by a dot. Keep names within 48 UTF-8 bytes and descriptions within 300 bytes. A command without an explicit budget may receive only 10 seconds. Advertise longer operations explicitly, never exceeding 600 seconds. Reserve names beginning with `system.`, `link.`, `file.` and `device.` for the protocol. The standardized `device.guide` is the exception here. Bound the lifetime of expensive work explicitly. Expose only actions actually available on the iPad. The paired agent can request every advertised command, so sensitive operations still need local authorization.

Incoming `method` of `link.invoke` carries top-level `id`, `command`, `params` and occasionally `timeout_ms`. Send one response with `method` of `link.result`, the same `id` and Boolean `ok`. A success has a `payload` object. A failure has a short safe `error` string. Do not expose exception dumps, credentials, private paths or response bodies in errors. Ignore requests without IDs. Reject unregistered commands and invalid argument types. Limit concurrent ordinary commands to four and avoid executing duplicate IDs twice. A pending operation belongs to the authenticated owner that started it. A disconnect, timeout or owner change invalidates it.

Register `device.guide` without arguments. It returns `format` of `markdown` and `guide` containing at most 4,096 UTF-8 bytes describing the iPad display, normal usage, limits, related commands and recovery. This is safe to answer even while other commands run. Avoid secrets and permissions claims. Optional device diagnostics must exclude credentials and personal data. Do not transmit crash reports by default.

After registration, the gadget service GET `/api/gadget/me` may supply `result.muse_name`. Its absence does not invalidate the session. For normal application requests, include `x-request-id` with a fresh UUID and `x-app-id` of `musegadget`. Add `Content-Type` of `application/json` for JSON bodies. Use service 0 for chat, voice and VM files. Use service 6 for the control channel and gadget identity APIs.

## 5. Chat, voice notes and synthesized replies

The API uses application requests on the daemon service of the registered link. Treat chat creation as a real send. An unapproved test message or automatic retry could create a real conversation. Keep only one outstanding turn per chat and preserve the accepted destination through its completion.

### Session choices

The main chat omits `session_id`. A side chat is addressed by a stable UUID string in `session_id`. The field `chat_id` does not select a session. A new UUID becomes a side chat only after its first successful post. On subsequent realtime calls, an existing side chat's UUID is the `thread_id`. These identifiers are independent of the pairing session, the Noise stream and each audio call. A local chat name is a label only. The default selection is `Main`. A change during a call applies to the next call without moving the current one.

Keep chat names and selected IDs per pairing and VM. Names are 1–32 characters after trimming, without control characters. Reserve Main, Main Chat, メイン and メインチャット. Match English main names case-insensitively. Prevent exact duplicate local names. If an existing selection is invalid, tell the owner instead of silently moving the call to another destination. In settings present the list, active selection and a creation flow that shows the exact initial text and asks permission to send it. The initial post should be a short localized statement that this chat is for MusePad. Do not embed the dictated label or unrelated history. Never repeat the initial post automatically.

| Command | Contract |
| --- | --- |
| `chat.current` | No arguments. Return `next` with the selected local name and `active` with the current call's name or null. |
| `chat.list` | No arguments. Return the same two fields and a `names` array with Main followed by the local side chat names. |
| `chat.switch` | Required string `name`. Select an existing name for future calls and return the current and next destinations. |
| `chat.create` | Required string `name`, Boolean `select` and Boolean `confirmed`. Creation requires explicit owner confirmation of the first message. Retain the new UUID only on success. Select only when requested and return the current and next destinations. |

### Subscription and posting

POST `/chat/subscribe` with JSON and `Accept` of `application/x-ndjson`. A main subscription uses an empty JSON object. A side subscription specifies its `session_id`. Finish the request body and keep the response open. Subscribe before sending. HTTP 404 for a new side session is the one case where sending first is appropriate. After posting once, subscribe to the newly created session. Other subscription failures must not trigger a blind send. Allow up to 60 seconds for subscription response headers. A shared subscription can carry multiple turns and unsolicited message events. Avoid multiple live subscriptions to the same session.

POST `/chat/stream` sends the owner's contribution. This endpoint acknowledges receipt, while the subscribed event stream carries the answer. Large request bodies above 64 KiB can use an open request followed by 16 KiB body chunks with an explicit final flag. The payload is still one UTF-8 JSON document.

| Request field | Content |
| --- | --- |
| `message` | User text. Can be an empty string for a voice note. |
| `device_id` | Paired node ID for routing replies and device commands |
| `session_id` | Side chat UUID when applicable |
| `output_modality` | `voice` for a reply with retrievable server speech, `text` for text only |
| `items` | Optional ordered list of attachments and content. When present the service may read only this list, so include any accompanying text as its first item with `type` of `text` and string field `text`. |
| Voice item | `type` of `file`, `mime_type` of `audio/wav`, `filename` of `voice_note.wav` and `data_base64` with standard Base64 for the entire WAV, 1 byte to 2 MiB before encoding. Mono PCM signed 16-bit at 16 kHz allows a 55-second recording below that limit. |
| Optional image item | `type` of `image`, `mime_type` of `image/jpeg`, `image/png`, `image/webp` or `image/gif`, optional `filename` and `data_base64` with standard Base64. The same 2 MiB decoded cap applies. Only attach media the owner selected or approved. |

The response must succeed at HTTP level and have no application error. Parse the receipt object inside `result` or at the top level. Its `message_id` is the user message ID. An optional `reply_to_message_id` is another accepted identifier for that message. Nonempty IDs are limited to 512 characters. A side chat acknowledgement should match the selected `session_id` and affirm `is_thread`. Never associate a response with a different chat. Treat a request lost after transmission as uncertain delivery. Avoid duplicating it.

### Event processing and captions

Subscription records are UTF-8 JSON separated by LF. Handle split Unicode characters, partial lines, multiple events per chunk and a final unterminated line on a clean close. A chat event has `type` of `event`, an `event` name and an object `payload`. Cap each line near 256 KiB and bound outstanding partial events. Do not display raw event dumps. Read `session_id` and `message_id` from the payload or the event. The payload's `id` may identify a message. A canonical row ID may have the prefix `assistant-msg-` while the same live message lacks it. Treat them as one message and retain the server's identifier for speech retrieval.

| Event | Interpretation |
| --- | --- |
| `message.user` | The new author boundary in a shared chat. Use a matching user's `transcript`, `display_text` or `content` when provided, without representing a missing transcription as recognized speech. |
| `agent.status`, `task.status` | Track `task_id`, `activity_code`, `activity_text`, `status` and parent IDs. Empty, `idle` and `online` are inactive. Working, thinking, processing and similar activity keep the turn open. Terminal task values include `completed`, `failed`, `errored`, `cancelled` and `canceled`. Surface a failure safely. |
| `delta.message_start` | Start tracking an assistant message by its ID. |
| `delta.text_append` | Append the payload's `text` to that specific message. Show a partial caption in place. |
| `delta.message_done` | Finalize the message, using authoritative text when supplied. |
| `message.assistant` | A persistent row may replace earlier streamed content. A false `display_text_ready` means this row is not final yet. Never append duplicate final rows for the same message. |

When choosing final text prefer `display_text`, then a string `transcript`, then `content` or the accumulated live text. A structured `transcript.messages` array can contain an assistant row with matching `id` and a `content` array of text items. Hide items addressed to `commentary` and messages marked by `metadata.is_commentary`. Honor an explicit empty final display. Remove internal display markers starting with `[[hatch_widget:` and ending with `]]` from captions. Suppress control characters without removing normal whitespace. A reasonable individual text limit is 64 KiB.

A turn may receive events before its send acknowledgement. Hold a bounded queue until the IDs are known. Use the payload's `reply_to_message_id` or `parent_message_id` to associate direct and descendant replies. In a shared chat, parentless rows belong to the most recent matching user until another user speaks. On a dedicated side chat, track retired message and task IDs to exclude replays. Where `seq` is available, persistent user and assistant rows and live deltas have separate sequence progress. An unrelated user's events must not appear as answers to a local request. Handle multiple replies in order. Acknowledgement, absence of outstanding work, all visible replies finalized and either a terminal task state or about three quiet seconds indicate completion. Allow a short settling period after a terminal signal because the final row may arrive later. The usual overall chat wait is 120 seconds. Keep a subscription only for the active call or approved request. An idle subscription for unsolicited text requires a separate explicit owner choice. Do not read past history into a current call. Suppress repeated captions when the same message was spoken in a realtime call.

Only a user-approved pending text turn can use optional reconciliation by GET `/chat/history` with query `session_id` for a side chat and `limit` of 100. The response may place `chat_events` under `result`. Match session, thread status, device identity, the acknowledged user row and its `metadata.root_message_execution_id`. This capability depends on the server. Never substitute unrelated history if it is unavailable.

### Speech output

For each final assistant message in a voice-modality reply, request GET `/api/voice/tts-stream` with query `message_id` holding the UTF-8 percent-encoded reply ID and `Accept` of `audio/mpeg`. HTTP 404 on this route permits one retry at `/voice/tts-stream` with the same query. Consume MP3 data only from a successful response, bounded to about 8 MiB of queued data. Play messages sequentially. If server audio is unavailable retain the caption and offer local speech according to the owner's setting. A muted reply or a cancelled turn must not start speaking later. These message-specific requests differ from the direct PCM media in a realtime call.

## 6. Files on the paired VM

For ordinary room assets, widgets or audio, use daemon service 0 GET `/fs/raw/` followed by the VM-root-relative path. Preserve slashes and unreserved URI characters, percent-encode the remaining UTF-8 bytes, including literal percent signs and spaces. The presentation form beginning with `sandbox://workspace/` refers to the VM's `workspace/` directory. Normalize a leading root slash or an already supplied raw-path prefix only once. Reject remote schemes, hostnames, traversal, backslashes, query and fragment injection, empty names and control characters. This endpoint never authorizes reading arbitrary local iPad files. A VM file request must remain bound to the current paired VM throughout transfer.

For large assets request one range at a time with `Range` using the HTTP bytes unit and inclusive offsets. A 64–256 KiB piece stays below normal response buffer limits. A 206 response requires a single valid `Content-Range` with byte unit, matching start, inclusive end and stable total. Confirm length, progress and available disk space. A 200 without a range is valid as an entire file only at offset zero. Reject a changed total, changed entity tag, overlapping or missing bytes, a cut-off response, a nonzero-offset 200 or an empty file. HTTP 416 indicates completion only if the requested start equals the verified total already received. HTTP 404 means the path is missing. Apply the caller's type-specific size cap before and during the transfer. Publish a validated file atomically and leave the previous good version available on failure.

Where enabled, uploads use daemon service POST `/fs/upload` with a unique `multipart/form-data` boundary. Use standard MIME content disposition and CRLF separators. The first required text field `path` gives a VM-relative destination. The optional text field `overwrite` accepts `true` or `1` to replace an existing file. The optional `create_parent` creates missing folders by default unless its value is `false` or `0`. The last part named `file` carries the raw bytes and an appropriate filename and media type. This is a complete-file operation. Require owner approval before uploading personal files, recordings or overwriting data. Do not retry an ambiguous upload automatically. For owner-approved training samples or phone recordings sent as chat attachments, use the file item in section 5 instead of this VM upload. The separate `/fs/read` and `/fs/write` operations are owner-only and unsuitable for device credentials.

## 7. Avatar synchronization

GET `/api/gadget/identity` on gadget service 6 requires `gadget.identity.read` access. A 2xx response must carry Boolean `ok` true and an object `result`. Honor `result.updated_ms` as a nonnegative integral revision when present. A changed revision can represent any identity asset. Skip unneeded downloads when the revision and exact asset path are unchanged and the cached file still exists. Missing or null image data can indicate an unfinished avatar. Preserve a valid cached asset in that case. A permission refusal must not trigger a private media upload, public-link request or unsolicited chat.

| Field inside `result.avatar` | Meaning |
| --- | --- |
| `image` | Still URLs under `light` and `dark`. Prefer the applicable theme, falling back to the other. |
| `still_renditions` | Optional `formats` and `sizes` arrays. For `webp`, select the smallest positive integral size up to 2048 covering the target pixel edge, or the largest available smaller choice. Add `size` and `format` of `webp` to the existing query. Without compatible metadata use the supplied URL. |
| `video_variants` | Optional entries `idle`, `waking`, `working`, `making_something`, `waiting_for_subagents` and `milestone_level_up`. Each entry can have `light` and `dark` paths. A missing variant is permissible. |

Only accept a relative path starting with `/api/gadget/identity/avatar?` with a nonempty query, printable non-space ASCII, no backslash or fragment, and at most 1,023 bytes. Read it on gadget service 6, not through the public internet or the VM's raw file service. Use the same range integrity rules as above, with caps of 4 MiB per still and 8 MiB per video. Confirm image or MP4 safety and playability before replacing prior files. On the first piece only, a matching cached asset's strong quoted `ETag` may be supplied in `If-None-Match`. A matching 304 can retain the existing file. Later ranges must retain the same entity tag and length. A 202 response on the first piece means the rendition is being generated. Respect `Retry-After` in seconds, default five, bounded to 2–60, with at most three retries. Do not treat a 202 as file data.

Check on connection and after relevant activity or explicit refresh. While the registered connection is available in the foreground, check approximately every five minutes in standby or every 30 seconds in conversation. Coalesce requests and back off on failure. A failed download must not reconnect the entire device in a loop. The avatar should be available offline from protected local storage, isolated by owner and VM, and removed on unpair. A synced avatar asset is separate from a composed room supplied by the user or the paired service.

## 8. Acceptance checks

- **L01** Discovery must expose the stated service and two characteristics. Verify that one central can subscribe before writing, that a second central cannot take over, and that powered-off, denied, timed-out, cancelled and successful windows all stop advertising cleanly. Check fragmented and intact messages, duplicate and missing fragments, minimum MTU and notification backpressure.
- **L02** Verify pairing interoperability with an independently produced community v5 exchange. Confirm exact transcript and direction-specific authenticated messages, failed record rejection, stale-callback isolation, endpoint restrictions and atomic storage. A cancelled exchange must not save credentials. A locked Keychain must not destroy them. Verify no secrets appear in logs, preferences, screenshots of the normal UI or exported content.
- **L03** Exercise VM preference, missing default, invalid host, token rotation, one-shot 401 recovery, refresh cooldown, revocation and foreground reconnection with controlled responses. Check that switching VM or owner cannot expose another owner's pending work.
- **L04** Verify Noise XX and service framing against an independent conforming peer or standard vectors. Check multiplexed streams, out-of-order fragments within a bounded assembly, truncated fields, timeouts, interrupted large uploads, cancellation, registration rejection and half-closed streams. A broken authenticated session must fail closed and create a fresh connection.
- **L05** Confirm `device.guide`, real command discovery, success and error results, safe timeouts and teardown of pending commands. Validate registration payload size and relevant parameter types.
- **L06** Verify side chat creation consent, no duplicate send after a lost response, 404 creation flow, mixed-session filtering, split multibyte event lines, early replies, multiple final messages, duplicate IDs, text-only replies, TTS 404 fallback and interrupted playback.
- **L07** Check normal and full-file transfers, range bounds, changed entity tags, no-space behavior, cancellation and owner reset. Confirm avatar cache hits, 202 and 304 behavior, missing variants, offline fallback and cache removal.
- **L08** A simulator or offline test cannot establish successful physical pairing, a live account exchange, real microphone routing or media playback. Report these separately until verified on an authorized device.
- **L09** Submit a text-only message and an intentionally recorded WAV under the size limit. Test a successful receipt, a missing transcription, cancellation before and after transmission, split text events, a late unrelated answer and a failed TTS download. Only the matching selected chat updates. Losing audio must not remove the caption or trigger duplicate delivery.
- **L10** For both a chat file item and an approved VM upload, check exact file length, MIME type, non-ASCII naming, separate owner authorization and an uncertain completion. The recipient and destination must be those the owner approved. A retry after ambiguous delivery requires a new deliberate action.
- **L11** Verify that a link with no application consent cannot read notifications, practice samples, credentials, cookies or unrelated files. Unsupported commands never return invented success. Treat updates to advertised device capabilities as effective only on a valid registered session.
- **L12** Observe the avatar schedule using controlled time. A changed revision refreshes only the necessary assets, a transient error keeps the last good file, and a retry from the old account cannot overwrite the new account after unpair. A public media URL or redirected credential request must be refused.
