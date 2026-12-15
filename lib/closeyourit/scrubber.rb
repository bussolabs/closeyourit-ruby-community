# frozen_string_literal: true

module CloseYourIt
  # PII removal from payloads: sensitive key filter, SQL normalization, message scrubbing.
  # Privacy-by-default — see PDR §9.
  class Scrubber
    FILTERED = "[FILTERED]"
    # What a Hash/Array becomes below MAX_DEPTH nested containers (CYRB-39). The walk is recursive:
    # a chain of thousands of containers exhausted the stack before any repetition was reached, and
    # a SystemStackError escapes every `rescue StandardError`. 32 levels keep the event well below
    # JSON.generate's own nesting limit (100), which would otherwise drop the whole event.
    TRUNCATED = "[TRUNCATED]"
    MAX_DEPTH = 32

    # Keep these shapes and their order aligned with the pinned Rails corpus in contracts/scrubbing.
    SECRET_SCAN_MAX_BYTES = 64 * 1024
    SCAN_LIMIT_REDACTED = "[FILTERED:scan_limit]"
    SECRET_SHAPES = {
      "private_key" => /-----BEGIN ((?:[A-Z0-9]+ )*)PRIVATE KEY-----.*?(?:-----END \1PRIVATE KEY-----|\z)/m,
      "github_token" => /\b(?:gh[pousr]_[A-Za-z0-9]{36,255}|github_pat_[A-Za-z0-9_]{22,255})\b/,
      "slack_token" => /\bxox[abposr]-[A-Za-z0-9][A-Za-z0-9-]{8,}[A-Za-z0-9]/,
      "slack_webhook" => %r{\bhttps://hooks\.slack\.com/services/[A-Za-z0-9]+/[A-Za-z0-9]+/[A-Za-z0-9]+},
      "aws_access_key" => /\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/,
      "google_api_key" => /\bAIza[A-Za-z0-9_\-]{35}(?![A-Za-z0-9_\-])/,
      "anthropic_key" => /\bsk-ant-[A-Za-z0-9_\-]{20,}/,
      "openai_key" => /\bsk-(?:(?:proj|svcacct|admin)-[A-Za-z0-9_\-]{20,}|[A-Za-z0-9]{32,}\b)/,
      "closeyourit_token" => /\bcyi_(?:[a-z]{1,2}_)?[A-Za-z0-9]{40}\b/,
      "jwt" => /\beyJ[A-Za-z0-9_\-]{8,}\.eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}/
    }.freeze
    URL_PASSWORD = %r{\b([a-z][a-z0-9+.\-]*://[^\s/:@]*:)[^\s/@]+(?=@)}i
    HOME_PATH = %r{(?:(?<=file://)|(?<![\w.~/\-]))/(?:Users|home)/(?!Shared/)[^/\s"'<>:()\[\]{},;]+(?=/)}
    TYPED_PLACEHOLDER = /\A\[FILTERED:[a-z0-9_]+\]\z/
    TYPED_HEADER_VALUE = /\G(?:(?i:Bearer|Token|Basic|Bot)[ \t]+)?\[FILTERED:[a-z0-9_]+\][ \t]*(?=\r|\n|\z)/

    # Key tokens that are always redacted (substring match, normalized). Aligned with the
    # SENSITIVE_KEY regex of the backend and the Dart client (client-side parity) — see
    # Errors/Logs::Ingest::Normalize::SENSITIVE_KEY. Covers credentials/secrets and PII:
    #   /pass|secret|token|api[_-]?key|apikey|authorization|cookie|csrf|credit|card|cvv|ssn|iban|
    #    email|phone|telephone|mobile|dob|birth|passport|bearer|session|pin|pan/i
    # `pass` covers password/passwd/pass_code/passkey/passphrase; `cookie` covers set-cookie;
    # `credit`+`card` cover credit_card; `phone` covers telephone/smartphone; `birth` covers
    # date_of_birth. Substring match → favors over-redaction (privacy-by-default):
    # e.g. `company_name` (contains `pan`) or `shipping` (contains `pin`) get redacted — that is
    # acceptable, better to redact too much than to leak PII.
    # CYRB-3: the list omitted email/phone/dob → slow query binds leaked them into the panel.
    DENYLIST = %w[
      pass secret token api_key apikey authorization
      cookie csrf credit card cvv ssn iban
      email phone telephone mobile dob birth passport bearer session pin pan
    ].freeze

    # CYRB-23 — BUILT-IN redaction of authentication credentials in free text.
    # `filter_params`/`filter_value` cover STRUCTURED headers (the `authorization` key is in
    # DENYLIST); an `Authorization: Bearer <token>` pasted into `exception.message` or into a log
    # line is text, not a key, and before this ticket it was sent in clear because `scrub_message`
    # applied only the user-configured patterns (default `[]`).
    #
    # Shape of the redacted text: key and scheme stay readable, ONLY the credential disappears →
    # `Bearer [FILTERED]`. This existing format is preserved even where other SDKs remove the
    # scheme. Authorization headers are excluded from HEADER_IN_TEXT for that reason.
    AUTH_SCHEME = /(?i:Bearer|Basic|Token)/

    # `token68` (RFC 7235) with trailing `=` padding: the shape of a real credential. Minimum 4
    # characters — a `Basic` with short credentials is short (`dTpw` = `u:p`); filtering out prose
    # is NOT_PROSE's job, not the length's.
    CREDENTIAL_TOKEN = %r{[A-Za-z0-9\-._~+/]{4,}={0,2}}

    # False-positive guard for the BARE scheme: what follows is NOT a credential if it has the shape
    # of a human-written word, i.e. letters only in ONE of three forms — `lowercase`, `Capitalized`,
    # `UPPERCASE` — and shorter than 20 characters. It spares "the bearer of bad news",
    # "invalid bearer credentials", "Basic HTTP authentication", "Bearer Token expired".
    # Everything else is a credential: entropy (digits, `_`, `-`, `.`), mixed inner capitals
    # (`dTpw`, base64) or length ≥ 20 (no word is that long, while an opaque lowercase-only token is).
    # Accepted trade-off: a CamelCase word right after the scheme (`Token MyAppName`) gets redacted.
    PROSE_WORD = /(?:[a-z]{1,19}|[A-Z][a-z]{0,18}|[A-Z]{1,19})/
    NOT_PROSE = %r{(?!\[FILTERED\])(?!#{PROSE_WORD}(?![A-Za-z0-9\-._~+/=]))}

    # Value of a header pasted into text: a sequence of non-delimiter pieces, where a quoted string
    # counts as ONE piece. NOT `\S+`, which would eat the `)` of "(Authorization: Bearer <token>)";
    # but not a plain class either, which would stop at the first quote leaving in clear the secret
    # of `Token token="<token>"` (RFC 7235 syntax and Rails' `authenticate_with_http_token`) and of a
    # JSON fragment pasted into the message.
    QUOTED = /"[^"\n]*"|'[^'\n]*'/
    PLACEHOLDER = /\[FILTERED(?::[a-z0-9_]+)?\]/
    HEADER_VALUE = /(?:#{PLACEHOLDER}|#{QUOTED}|[^\s,;)\]}"'<>])+/

    # `Authorization:`/`authorization=` (also `Proxy-Authorization`, also `authorization_header`)
    # followed by the value: here the key is explicit, so it is redacted without prose heuristics —
    # intentional over-redaction, consistent with the DENYLIST. `[ \t]` not `\s`: never past newline.
    # The lookahead covers the OPTIONAL scheme: without it, on already redacted text the engine would
    # backtrack onto the "no scheme" branch and redact the word `Bearer` itself (not idempotent).
    # It also covers the quoted placeholder (`"authorization": "[FILTERED]"`, left by
    # #scrub_quoted_values), which must keep the backend's shape (CYRB-42).
    AUTH_HEADER = /((?i:(?:proxy[_-]?)?authorization)[\w-]*["']?[ \t]*[:=][ \t]*)(?!(?:#{AUTH_SCHEME}[ \t]+)?["']?#{PLACEHOLDER}(?=[\s,;)\]}"'<>]|\z))(#{AUTH_SCHEME}[ \t]+)?#{HEADER_VALUE}/

    # Bare scheme (`Bearer <token>` without the header name) followed by something shaped like a
    # credential: here the prose guard is needed, the word "bearer" shows up in messages.
    AUTH_CREDENTIAL = /(\b#{AUTH_SCHEME}[ \t]+)#{NOT_PROSE}#{CREDENTIAL_TOKEN}/

    # CYRB-42 — the four forms in which personal data ends up in free text, copied from the backend
    # PII authority (`Ingest::PiiScrubbing#scrub_message`) and checked against the shared examples
    # in `contracts/scrubbing/v1`. Each one redacts only the value: the sentence stays readable.
    # The CYRB-23 rules above run after them and can only redact more.

    # Headers redacted by NAME, excluding authorization handled by the existing AUTH_HEADER.
    SENSITIVE_HEADER_NAMES = %w[
      cookie set-cookie x-api-key x-auth-token
      x-forwarded-for x-real-ip true-client-ip forwarded
    ].freeze

    # 1. `Cookie: a=1; sid=…`: the value runs to END OF LINE because cookies contain several pairs.
    # Authorization instead retains the existing scheme-preserving AUTH_HEADER behavior.
    HEADER_IN_TEXT = /\b(#{Regexp.union(SENSITIVE_HEADER_NAMES).source}):([ \t]*)([^\r\n]*)/i

    # 2. Structured data quoted in the text (`"password": "hunter2"`, also escaped one level down:
    # `{\"password\":\"hunter2\"}`). Only the key is recognized here; #quoted_value_end reads the
    # value, which can be a nested block or a list a regex cannot close. The name may carry Unicode
    # escapes, decoded by #quoted_key_name before the denylist sees it.
    # The backend writes `(\\*)"…\1"`: the opening quote must carry as many backslashes as the
    # closing one. A backreference turns off Ruby's regex memoization and makes a long run of
    # backslashes quadratic, so here the pattern starts at the opening quote and captures the
    # closing backslashes; #scrub_quoted_values checks that the same count precedes the opening
    # quote. The match is the backend's: a name never ends with a backslash, so for one opening
    # quote the closing count is fixed, and the key starts that many bytes before the quote.
    QUOTED_KEY = /"((?:[\w.\-]|\\+u\h{4})+)(\\*)"(\s*:\s*)/
    UNICODE_ESCAPES = /(?:\\+u\h{4})+/

    # 2b. Ruby SDK only, on top of the backend: the Hash#inspect forms, the structured data a Ruby
    # message carries most often (`{password: "…"}` since Ruby 3.4, `{"password" => "…"}`,
    # `{:password=>"…"}` before 3.4). The value is read like form 2 at level 0, so only a string,
    # block or list is redacted; numbers, symbols and nil stay. A key starts only at the beginning
    # of a word, and a quoted key is capped, so the search stays linear.
    RUBY_HASH_KEY = /(?<![\w:"\\])(?:([A-Za-z_]\w*[?!]?):[ \t]+|:?(?:([A-Za-z_]\w*[?!]?)|"((?:[^"\\\n]|\\.){1,256})")[ \t]*=>[ \t]*)/
    # Cap on the reading of a quoted value: past it the value counts as open and is redacted up to
    # the end of the text. Keeps the cost linear on a huge message.
    QUOTED_VALUE_SCAN_MAX_BYTES = 64 * 1024
    # Bytes the reading recognizes: block and list brackets (+1 opens, -1 closes), the quote and the
    # backslash that may precede it.
    QUOTED_BLOCK_DEPTH = { "{".ord => 1, "[".ord => 1, "}".ord => -1, "]".ord => -1 }.freeze
    QUOTE_BYTE = '"'.ord
    BACKSLASH_BYTE = "\\".ord

    # 3. `key=value`: the value stops at `?` too, besides space, `&` and `#` — `url=https://x/a?token=…`
    # is a harmless key carrying a sensitive query.
    # Match keys once per word, then read values only for sensitive keys. Quoted values can
    # contain spaces and escaped quotes; incomplete values are hidden through the end.
    MESSAGE_KEY = /(?<![\w.\-\\:])["']?([\w.\-]+)["']?[ \t]*(?:=(?!>)|:(?!:))[ \t]*/
    MESSAGE_VALUE = /\G(?:"(?:[^"\\]|\\.?)*(?:"|\z)|'(?:[^'\\]|\\.?)*(?:'|\z)|\[FILTERED\]|[^\s&#?]+)/m

    # In prose, match whole name components instead of substrings such as pan in Company.
    # Structured quoted keys keep the backend denylist; custom filters remain additive.
    MESSAGE_KEY_NAMES = (DENYLIST + %w[password passwd passcode passkey passphrase cards]).freeze

    # 4. A full email address. The TLD cannot be a systemd unit suffix (`getty@tty1.service` is a
    # service, not a person) and must be alphabetic (`root@10.0.0.9` is a machine).
    SYSTEMD_UNIT_SUFFIX = /(?:service|socket|mount|timer|target|device|swap|path|slice|scope|automount)/
    EMAIL_IN_TEXT = /\b[\w.+\-]+@[\w\-]+(?:\.[\w\-]+)*\.(?!#{SYSTEMD_UNIT_SUFFIX}\b)[a-z]{2,24}\b/i

    # The NUL character (U+0000) is removed before any rule, like the Python and JavaScript SDKs:
    # `pass\u0000word=…` is still recognized as a password.
    NUL = "\u0000"

    DOLLAR_LITERAL = /\$([A-Za-z_][A-Za-z0-9_]*|)\$.*?(?:\$\1\$|\z)/m
    # CYRB-33 — a backslash protects the next character (`'O\'Brien'`, MySQL's default escaping),
    # so an escaped quote no longer closes the value halfway. A value never closed (truncated SQL)
    # is hidden up to the end, like DOLLAR_LITERAL.
    STRING_LITERAL = /'(?:[^'\\]|\\.?|'')*(?:'|\z)/m
    # The same value where the backslash is an ordinary character: PostgreSQL
    # (standard_conforming_strings, the default) and SQLite. Outside the MySQL family BOTH readings
    # are applied and their redactions merged (see #redact_ranges): with `'C:\'` followed by another
    # value the backslash reading alone would leave every next value readable, with `E'O\'Brien'`
    # the standard reading alone would leave `Brien`. The union hides more, never less — at worst
    # the rest of the query (risk accepted by the plan).
    STANDARD_STRING_LITERAL = /'(?:[^']|'')*(?:'|\z)/m
    # On MySQL (default sql_mode) `"…"` is a string value, not an identifier: redacted ONLY there.
    # On PostgreSQL/SQLite it quotes column and table names, which must stay readable.
    DOUBLE_QUOTED_LITERAL = /"(?:[^"\\]|\\.?|"")*(?:"|\z)/m
    # One pass, the leftmost quote wins: `"O'Brien"` must not open a single-quoted value.
    MYSQL_STRING_LITERAL = /#{STRING_LITERAL}|#{DOUBLE_QUOTED_LITERAL}/
    NUMERIC_LITERAL = /(?<![\w$])\d+(?:\.\d+)?\b/
    # Downcased `adapter_name` of the MySQL family: Mysql2, Trilogy, MySQL, MariaDB (and variants).
    MYSQL_FAMILY = /mysql|mariadb|trilogy/

    # CYRB-32 — what an invalid byte becomes: U+FFFD, the Unicode replacement character.
    REPLACEMENT = "\uFFFD"
    # Encodings whose bytes are read AS UTF-8 (binary is how IO, sockets and Marshal hand them over);
    # any other one (Latin-1, Shift_JIS…) is transcoded.
    RAW_ENCODINGS = [ Encoding::UTF_8, Encoding::BINARY, Encoding::US_ASCII ].freeze

    # CYRB-43 — what a reference back to a container still being visited becomes. Same placeholder
    # as the JavaScript and Python SDKs, so the panel shows the same thing whatever the SDK.
    CIRCULAR = "[Circular]"

    # Database that ran a query, as the downcased `adapter_name` of its connection (`postgresql`,
    # `mysql2`, `trilogy`…); nil when the connection does not declare it.
    def self.db_system(connection)
      return nil unless connection.respond_to?(:adapter_name)

      connection.adapter_name.to_s.downcase
    end

    def initialize(configuration)
      @configuration = configuration
    end

    # Recursively filters Hash/Array replacing the values of sensitive keys. Every string (keys too)
    # comes out as valid UTF-8 (see #utf8): a binary attribute or tag no longer makes JSON.generate
    # raise on the whole batch it travels with (CYRB-32).
    # A container that holds itself (directly or further down) becomes CIRCULAR instead of recursing
    # until SystemStackError, which no `rescue StandardError` net catches (CYRB-43).
    def filter_params(value)
      copy(value, redact: true)
    end

    # Log keys are strings, including nested keys; normalize and redact in the same copy.
    def filter_log_attributes(value)
      copy(value, redact: true, stringify_keys: true)
    end

    # The same copy WITHOUT redaction: valid UTF-8 and no cycles. For data that is sent as is (the
    # user with `send_pii`). Log attributes use filter_log_attributes in one pass.
    def sanitize(value)
      copy(value, redact: false)
    end

    # Array#to_s and Hash#to_s call inspect recursively in native code. Limit depth first:
    # an overflowing native stack can terminate the process before any rescue runs.
    def self.text(value)
      return value.to_s unless Hash === value || Array === value

      new(CloseYourIt.configuration).filter_params(value).to_s
    end

    # Runs the block on a Hash/Array with `container` marked as open in `visiting`, or returns
    # CIRCULAR when it is already open, i.e. we are inside it: a cycle. `visiting` compares by
    # IDENTITY (two equal but distinct hashes are not a cycle) and holds only the current path: the
    # container leaves it once visited, so the same object repeated in two places comes out whole
    # both times.
    def self.walk(container, visiting)
      return CIRCULAR if visiting.key?(container)

      return TRUNCATED if visiting.size >= MAX_DEPTH

      visiting[container] = true
      begin
        yield
      ensure
        visiting.delete(container)
      end
    end

    # Brings a String back to valid UTF-8, replacing ONLY the invalid bytes with U+FFFD: a valid
    # UTF-8 string (also when tagged as binary, e.g. read from a socket) comes out with the same text.
    # Non-String values are returned untouched. CYRB-32.
    def utf8(value)
      return value unless value.is_a?(String)
      return value if value.encoding == Encoding::UTF_8 && value.valid_encoding?

      if RAW_ENCODINGS.include?(value.encoding)
        value.dup.force_encoding(Encoding::UTF_8).scrub(REPLACEMENT)
      else
        value.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: REPLACEMENT)
      end
    end

    # Masks the (string/numeric) literals in SQL, preserving the structure. `db_system` (see
    # .db_system) decides what double quotes and backslashes are: a value and an escape on the
    # MySQL family; elsewhere and when unknown an identifier, and a backslash read both ways
    # (CYRB-33).
    def obfuscate_sql(sql, db_system: nil)
      return sql if sql.nil? || !@configuration.obfuscate_sql

      masked = sql.to_s.gsub(DOLLAR_LITERAL, "?")
      masked = if MYSQL_FAMILY.match?(db_system.to_s)
        masked.gsub(MYSQL_STRING_LITERAL, "?")
      else
        redact_ranges(masked, [ STRING_LITERAL, STANDARD_STRING_LITERAL ])
      end
      masked.gsub(NUMERIC_LITERAL, "?")
    end

    # Built-in rules and user patterns add up; the built-in ones cannot be disabled —
    # privacy-by-default (CYRB-23). The text is brought back to valid UTF-8 first: `gsub` raises on
    # an invalid byte, and so would JSON.generate later (CYRB-32); then it loses the NUL character.
    # The user patterns see the text as written, so a pattern that includes the key
    # (`/token=\w+/`) keeps matching now that the built-in rules redact `token=…` too (CYRB-42).
    # Then the backend's four forms, in its order (the header takes the whole line, so it goes
    # before the narrower forms). The authentication schemes of CYRB-23 run before `key=value`:
    # on `authorization=Bearer <token>` the backend form alone would hide `Bearer` and leave the
    # token in clear.
    def scrub_message(message)
      return message if message.nil?

      text = message.to_s
      return SCAN_LIMIT_REDACTED if text.bytesize > SECRET_SCAN_MAX_BYTES

      text = utf8(text)
      text = text.delete(NUL) if text.include?(NUL)
      text = @configuration.scrub_message_patterns.reduce(text) do |acc, pattern|
        acc.gsub(pattern, FILTERED)
      end

      text = scrub_recognizable_secrets(text)
      text = text.gsub(HEADER_IN_TEXT) do |header|
        name, space, value = Regexp.last_match.captures
        TYPED_HEADER_VALUE.match?(value) ? header : "#{name}:#{space}#{FILTERED}"
      end
      text = scrub_ruby_hash_values(scrub_quoted_values(text))
                 .gsub(AUTH_HEADER, "\\1\\2#{FILTERED}")
                 .gsub(AUTH_CREDENTIAL, "\\1#{FILTERED}")
      text = scrub_message_pairs(text)
      text.gsub(EMAIL_IN_TEXT, FILTERED)
    end

    # Value of a single bind/argument: redacted when the name (column/parameter) is sensitive.
    def filter_value(key, value)
      sensitive_key?(key) ? FILTERED : value
    end

    private

    def scrub_recognizable_secrets(text)
      return SCAN_LIMIT_REDACTED if text.bytesize > SECRET_SCAN_MAX_BYTES

      redacted = SECRET_SHAPES.reduce(text) do |current, (kind, shape)|
        current.gsub(shape, "[FILTERED:#{kind}]")
      end
      redacted.gsub(URL_PASSWORD) { "#{Regexp.last_match(1)}[FILTERED:url_password]" }.gsub(HOME_PATH, "~")
    end

    def typed_value?(value, quote)
      return TYPED_PLACEHOLDER.match?(value) if quote.empty?

      value.start_with?(quote) && value.end_with?(quote) &&
        TYPED_PLACEHOLDER.match?(value.delete_prefix(quote).delete_suffix(quote))
    end

    def scrub_message_pairs(text)
      out = String.new(capacity: text.bytesize, encoding: text.encoding)
      position = 0
      while (start = text.byteindex(MESSAGE_KEY, position))
        match = Regexp.last_match
        name = match[1]
        finish = start + match[0].bytesize
        out << text.byteslice(position, finish - position)
        position = finish
        # Authentication has already been scrubbed with its original scheme-preserving rule.
        next if name.match?(/authorization/i) || !sensitive_message_key?(name)

        next if text.byteindex(TYPED_HEADER_VALUE, position)
        next unless text.byteindex(MESSAGE_VALUE, position)

        value = Regexp.last_match[0]

        quote = value.start_with?('"', "'") ? value[0] : ""
        next if typed_value?(value, quote)

        out << quote << FILTERED << quote
        position += value.bytesize
      end
      out << text.byteslice(position, text.bytesize - position)
    end

    # Replaces with ONE `?` every stretch of text matched by at least one of the patterns:
    # overlapping or touching matches of different patterns become a single placeholder.
    def redact_ranges(text, patterns)
      ranges = patterns.flat_map { |pattern| match_ranges(text, pattern) }.sort
      merged = ranges.each_with_object([]) do |(from, to), acc|
        if acc.any? && from <= acc.last[1]
          acc.last[1] = [ acc.last[1], to ].max
        else
          acc << [ from, to ]
        end
      end

      cursor = 0
      out = +""
      merged.each do |from, to|
        out << text[cursor...from] << "?"
        cursor = to
      end
      out << text[cursor..]
    end

    def match_ranges(text, pattern)
      ranges = []
      text.scan(pattern) { ranges << Regexp.last_match.offset(0) }
      ranges
    end

    # Form 2 (CYRB-42): under a sensitive key the quoted value — string, block or list — becomes ONE
    # placeholder. Under a harmless key the reading resumes right after the key, so the secrets in
    # its block fall one by one and the rest stays readable. Numbers, booleans and null stay as they
    # are. Works on bytes: the delimiters are all ASCII, and a character index on non-ASCII text
    # would make the reading quadratic. Same algorithm as the backend.
    def scrub_quoted_values(text)
      redact_values_after_keys(text) do |from|
        search = from
        while (quote_start = text.byteindex(QUOTED_KEY, search))
          match = Regexp.last_match
          level = match[2].bytesize
          key_start = quote_start - level
          # Fewer backslashes before the opening quote than before the closing one: not a key of
          # this level. The search moves on by one byte, as the backend's leftmost match does.
          if key_start >= from && text.byteslice(key_start, level) == "\\" * level
            break [ quote_start + match[0].bytesize, quoted_key_name(match[1]), level ]
          end

          search = quote_start + 1
        end
      end
    end

    # Form 2b: the Hash#inspect keys, read at level 0 (see RUBY_HASH_KEY).
    def scrub_ruby_hash_values(text)
      redact_values_after_keys(text) do |from|
        next unless (key_start = text.byteindex(RUBY_HASH_KEY, from))

        match = Regexp.last_match
        key_end = key_start + match[0].bytesize
        # `Authorization: [FILTERED]` (left by form 1) is not a list: no name, nothing to redact.
        name = match[1] || match[2] || match[3] unless text.byteslice(key_end, FILTERED.bytesize) == FILTERED
        [ key_end, name && sensitive_message_key?(name) ? name : nil, 0 ]
      end
    end

    # The loop shared by forms 2 and 2b. The block returns the first key at or after a byte offset,
    # as `[key_end, name, level]`, or nil. Under a sensitive key the value becomes ONE
    # quoted placeholder; under a harmless key the reading resumes right after the key.
    def redact_values_after_keys(text)
      out = String.new(capacity: text.bytesize, encoding: text.encoding)
      position = 0
      while (key = yield(position))
        key_end, name, level = key
        out << text.byteslice(position, key_end - position)
        position = key_end
        next unless name && sensitive_key?(name)

        value_end = quoted_value_end(text, position, level)
        next unless value_end

        quote = %(#{"\\" * level}")
        value = text.byteslice(position, value_end - position)
        next if TYPED_PLACEHOLDER.match?(value) || typed_value?(value, quote)

        out << quote << FILTERED << quote
        position = value_end
      end
      out << text.byteslice(position, text.bytesize - position)
    end

    # The key name as whoever decodes the data reads it. A run of escapes is decoded at once, as
    # UTF-16 (a character outside the basic plane is a pair of escapes); a malformed escape becomes
    # a replacement character, never an error.
    def quoted_key_name(raw)
      raw.gsub(UNICODE_ESCAPES) do |escapes|
        units = escapes.scan(/u(\h{4})/).map { |(hex)| hex.to_i(16) }
        units.pack("n*").force_encoding(Encoding::UTF_16BE)
             .encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: REPLACEMENT)
      end
    end

    # End (in bytes) of the quoted value starting at `start`, or nil when there is no string, block
    # or list there. A value that never closes (the text was truncated) or exceeds the cap ends at
    # the end of the text: a secret never leaves halfway.
    #
    # The quotes of this level carry `level` backslashes (0 in bare data, 1 when quoted inside a
    # string, 3 one level further): at each level every backslash doubles and one is added.
    def quoted_value_end(text, start, level)
      return if text.byteslice(start, FILTERED.bytesize) == FILTERED

      quote = %(#{"\\" * level}")
      in_string = text.byteslice(start, quote.bytesize) == quote
      return unless in_string || QUOTED_BLOCK_DEPTH[text.getbyte(start)] == 1

      from = in_string ? start + quote.bytesize : start
      scan_quoted_value(text, from, level, in_string) || text.bytesize
    end

    # Brackets are counted outside strings only, because a brace inside a string closes nothing. A
    # delimiter quote has `level` backslashes plus a multiple of the doubling period in front of it;
    # with another count it is a quote of the content.
    def scan_quoted_value(text, from, level, in_string)
      period = 2 * (level + 1)
      depth = 0
      backslashes = 0
      text.byteslice(from, QUOTED_VALUE_SCAN_MAX_BYTES).each_byte.with_index(from) do |byte, index|
        if byte == BACKSLASH_BYTE
          backslashes += 1
          next
        end

        if byte == QUOTE_BYTE && backslashes % period == level
          in_string = !in_string
          return index + 1 if !in_string && depth.zero?
        elsif !in_string
          depth += QUOTED_BLOCK_DEPTH.fetch(byte, 0)
          return index + 1 if depth.zero?
        end
        backslashes = 0
      end
      nil
    end

    # Walks Hash/Array keeping the containers on the CURRENT path (by identity): a container that
    # contains itself recursed forever and ended in a SystemStackError, which no `rescue
    # StandardError` catches (CYRB-39). The repetition becomes CIRCULAR; the same object reached
    # twice through different branches is not a cycle and is copied both times. A container deeper
    # than MAX_DEPTH becomes TRUNCATED, so a long chain (closed in a ring or not) stops there too.
    def copy(value, redact:, stringify_keys: false, path: {}.compare_by_identity)
      return utf8(value) unless value.is_a?(Hash) || value.is_a?(Array)
      Scrubber.walk(value, path) do
        if value.is_a?(Hash)
          value.each_with_object({}) do |(key, val), acc|
            next if Hash === key || Array === key

            key = utf8(stringify_keys ? key.to_s : key)
            acc[key] = redact && sensitive_key?(key) ? FILTERED : copy(val, redact: redact, stringify_keys: stringify_keys, path: path)
          end
        else
          value.map { |item| copy(item, redact: redact, stringify_keys: stringify_keys, path: path) }
        end
      end
    end

    # The DENYLIST already normalized: a message with thousands of keys asks for each one, and
    # normalizing the 23 tokens every time made the text scrubbing slow (CYRB-42).
    NORMALIZED_DENYLIST = DENYLIST.map { |token| token.downcase.gsub(/[^a-z0-9]/, "") }.freeze

    def sensitive_message_key?(key)
      parts = key.gsub(/([a-z])([A-Z])/, '\1_\2').downcase.split(/[^a-z0-9]+/)
      parts += parts.each_cons(2).map(&:join)
      MESSAGE_KEY_NAMES.any? { |name| parts.include?(name) } || custom_sensitive_key?(key)
    end

    def sensitive_key?(key)
      normalized = normalize(key)
      return true if NORMALIZED_DENYLIST.any? { |token| normalized.include?(token) }

      custom_sensitive_key?(key)
    end

    def custom_sensitive_key?(key)
      normalized = normalize(key)
      @configuration.filter_parameters.any? do |param|
        param.is_a?(Regexp) ? param.match?(key.to_s) : normalized.include?(normalize(param))
      end
    end

    def normalize(value)
      value.to_s.downcase.gsub(/[^a-z0-9]/, "")
    end
  end
end
