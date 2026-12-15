# Message scrubbing v1

Shared examples for the redaction of personal data inside free text (exception messages, log
lines). The authority is the backend, `Ingest::PiiScrubbing#scrub_message` in `closeyourit-rails`:
`expected` records the backend output. Ruby preserves its existing authentication formatting and
also redacts scalar sensitive values; `ruby_expected` in the contract spec names these differences.

`fixtures/messages.json` lists the cases. Each one has a `name`, the `rule` it exercises, the
`input` text and the `expected` text. The placeholder is `[FILTERED]`.

## Recognizable secrets (CYRA-1142)

The additional `secret_scrubbing_cases.json` and `secret_scrubbing_manifest.json`
come byte-for-byte from `spec/fixtures/ingest/` at the Rails revision in `../LOCK.json`.
The SDK checks their digest and case count, then compares every result and its second
pass with the exact expected bytes. No SDK-specific overrides apply to this corpus.
The scan replaces a whole message over 65,536 bytes with `[FILTERED:scan_limit]`.
Within the limit, user patterns run before shape recognition and the rules below.

## The four original rules, in order

1. `header_in_text` — a sensitive header written with a colon (`Authorization`, `Cookie`,
   `X-Forwarded-For`, …) loses its whole value up to the end of the line, scheme included.
2. `quoted_value` — under a quoted sensitive key (`"password": …`, also escaped inside another
   string) the string, block or list value becomes one quoted placeholder. Numbers, booleans and
   `null` stay. A value that never closes is redacted up to the end of the text.
3. `inline_assignment` — `key=value` with a sensitive key keeps the key and loses the value; the
   value stops at a space, `&`, `#` or `?`.
4. `email_in_text` — a full email address becomes the placeholder; systemd units
   (`getty@tty1.service`) and machine addresses (`root@10.0.0.9`) stay.

In the original Rails fixtures a key is sensitive when it contains one of the denylist tokens (`pass`, `secret`, `token`,
`email`, `pan`, …), so `company` is redacted too: over-redaction is the accepted trade-off.

## What the examples do not cover

The approved plan preserves Ruby's existing credential handling when implementations differ.
The Ruby SDK also removes the NUL character
before the rules, redacts a bare `Bearer`/`Basic`/`Token` credential and the value under a
sensitive key of `Hash#inspect` (`{password: "…"}`, `{"password" => "…"}`): those cases are tested
in `spec/closeyourit/scrubber_spec.rb`, not here, because the backend output differs.

`SHA256SUMS` holds the checksum of every file of this folder; the spec
`spec/closeyourit/scrubbing_contract_spec.rb` fails when a file changes without its checksum.

## Where the expected texts come from

The previous attempt sought a byte-identical copy of the Dart SDK's folder. That folder lives in the private
`closeyourit-dart` repository, which this repository's automation cannot read; the public
`closeyourit-dart-community` copy has no `contracts/scrubbing` yet. So this folder was written for
the Ruby SDK, and its authority is the backend itself, not the Dart copy: every `expected` text is
the output of `Ingest::PiiScrubbing#scrub_message`, checked by the same spec ("against the backend")
with `app/services/ingest/pii_scrubbing.rb` of `closeyourit-rails` main `934af109`
(sha256 `5692e92d…d6c191fa3`). That check runs wherever the backend source is available
(`CLOSEYOURIT_RAILS_PATH`, or `closeyourit-rails` next to this repository) and is skipped elsewhere.
Rails at the pinned revision leaves the company assignment and quoted cards list unchanged.
The legacy comparison records both differences explicitly. Ruby still filters the cards list.
