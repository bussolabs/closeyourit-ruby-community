# Scrubbing v1

The Rails revision in `../LOCK.json` defines the expected output. The shared
`fixtures/keys.json` and `fixtures/messages.json` contain exactly 106 field names
and 36 free-text examples. The contract test compares every case directly with
`Ingest::PiiScrubbing` when a Rails checkout is available in the sibling directory
or via `CLOSEYOURIT_RAILS_PATH`. It always checks the SDK and checksums locally.

Each key is tested in structured fields, bindings, assignments and quoted JSON.
Short names such as `pan`, `pin` and `auth` count as complete words. This keeps
`span_id`, `mapping`, `shipping` and `company_name` readable. Longer tokens such
as `password` match within a name. Application filters are additive.

Every message is tested twice. One case has an explicitly stricter Ruby result.
For `quoted-scalars-untouched`, Rails keeps JSON numbers, booleans and nulls.
Ruby also masks these under sensitive names to avoid exposing numeric PINs.
The test requires the exact redacted string, including the surrounding JSON.

## Recognizable secrets (CYRA-1142)

The additional `secret_scrubbing_cases.json` and `secret_scrubbing_manifest.json`
come byte-for-byte from `spec/fixtures/ingest/` at the Rails revision in `../LOCK.json`.
The SDK checks their digest and case count, then compares every result and its second
pass with the exact expected bytes. No SDK-specific overrides apply to this corpus.
The scan replaces a whole message over 65,536 bytes with `[FILTERED:scan_limit]`.
Within the limit, user patterns run before shape recognition and the rules below.

## Ruby extensions and historical examples

`fixtures/legacy_messages.json` preserves the earlier Rails examples from 934af109.
The legacy test records the newer server behavior for company names and lists
of cards. Ruby still protects the full cards list and sensitive scalar values.

Standard authentication headers lose their value through the end of the line.
Ruby also removes NULs, hides standalone credentials, filters Hash#inspect and
recognizes alternative assignments such as `authorization=Bearer …`. These
additional rules are tested in `spec/closeyourit/scrubber_spec.rb`.
