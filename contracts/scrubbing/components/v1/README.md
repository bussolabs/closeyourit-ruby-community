# Scrubbing examples v1

Shared examples of what personal and secret data look like after scrubbing. The server is the
authority on personal data, so every `expected` value is the output of the server scrubber
(`Ingest::PiiScrubbing` in `bussolabs/closeyourit-rails`, `app/services/ingest/pii_scrubbing.rb`):
`scrub_value` for a `field` example, `scrub_message` for a `message` example. The placeholder is
`[FILTERED]`.

Each example in `manifest.json` lists the components it applies to in `applies_to`. A component
that applies an example must produce `expected` exactly. An example that leaves out a component
carries, under `exceptions.<component>`, the known difference (`difference`), one sentence that
explains it (`reason`) and the output that component produces today (`observed`). A consumer
runs every example: the applicable ones must match `expected`; the excluded ones must still
produce `observed` and still differ from `expected`. When an excluded example starts matching,
the component is added to `applies_to` and its exception is removed.

Consumers compare against their default configuration, without rules added by the application.
Consumer bundles follow the existing `LOCK.json` and checksum convention.
