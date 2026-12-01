# Rica in Anvil: sign-in and model API

Anvil (the Mac app and the `anvil` CLI) can use **Rica**, Heurica's model, with a Rica account.
Requests count against the account's normal daily limit and speed limits, the same as chat.

Production base URL: `https://chat.heurica.dev`. Anvil reads `ANVIL_RICA_URL` to point at another
server (local development: `http://localhost:3000`).

All paths are under `/api/anvil/`. Errors are JSON `{ "error": code, "message": text, ... }`.

## 1. Device key

At sign-in Anvil creates a P-256 key pair and keeps the private key in its credential store
(Keychain in the app, the CLI's own credentials file elsewhere). The public key is sent as a JWK:
`{ "kty": "EC", "crv": "P-256", "x": b64url, "y": b64url }`. The token issued at sign-in only works
with requests signed by that key.

## 2. Sign-in (device authorization, like RFC 8628)

`POST /api/anvil/device` with `{ "jwk": {...}, "client": "Anvil CLI on my-laptop" }` (client ≤ 80 chars)

```json
{ "device_code": "…", "user_code": "WDJB-MJHT", "verification_uri": "https://chat.heurica.dev/anvil/link",
  "verification_uri_complete": "https://chat.heurica.dev/anvil/link?code=WDJB-MJHT", "interval": 5, "expires_in": 600 }
```

The user opens the link in a browser signed in to Rica, checks the code and the client name, and
approves or denies.

`POST /api/anvil/token` with `{ "device_code": "…" }`, polled every `interval` seconds:

| status | body | meaning |
|---|---|---|
| 200 | `{ "token", "email", "name" }` | approved; the device code is used up |
| 400 | `{ "error": "authorization_pending" }` | keep polling |
| 400 | `{ "error": "slow_down" }` | add 5 s to the interval |
| 400 | `{ "error": "access_denied" }` | the user denied it |
| 400 | `{ "error": "expired_token" }` | start again |

## 3. Signed requests

Every other call carries:

- `Authorization: Bearer <token>`
- `X-Anvil-Ts: <ms since epoch>` (within 5 minutes of the server's clock)
- `X-Anvil-Sig: <b64url ECDSA P-256 SHA-256 signature, raw r||s (64 bytes)>`

over the UTF-8 string

```
anvil-v1\n<METHOD>\n<path + query>\n<ts>\n<b64url(SHA-256(body bytes))>
```

(the body hash of an empty body is the hash of zero bytes). A 401 has `error` set to
`signed_out` (token revoked, expired, or the account signed out everywhere: sign in again),
`signature` (bad or missing signature) or `clock` (with `now`, the server's time in ms).

## 4. Endpoints

- `GET /api/anvil/me` → `{ "email", "name" }`
- `GET /api/anvil/usage` → `{ "percent", "resetsAt", "exempt", "approxMessagesLeft" }` (never money)
- `GET /api/anvil/models` → `{ "object": "list", "data": [{ "id": "rica", "object": "model" }] }`
- `POST /api/anvil/logout` → `{ "ok": true }` (revokes this token)
- `POST /api/anvil/chat/completions`: OpenAI-compatible chat. `model` must be `"rica"`. Accepts
  `messages` (system, user, assistant; content a string or text and `image_url` data-URL parts),
  `stream`, `stop` (≤ 4), `max_tokens`. Streams Server-Sent Events like OpenAI, ending with `data: [DONE]`;
  the last chunk before it carries `usage` (token counts only).

Limit errors on chat:

| status | error | |
|---|---|---|
| 429 | `daily_limit` | with `resetsAt`; `Retry-After` set |
| 429 | `rate_limited` | with `retryAfter` seconds |
| 429 | `too_many_streams` | too many answers at once |
| 403 | `suspended` / `unavailable` (503) | account suspended / Anvil switched off |
| 413 | `too_long` | the conversation is over the size cap |

Signed-in Rica users can see and revoke their Anvil sign-ins in Rica's settings.
