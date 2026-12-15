# frozen_string_literal: true

RSpec.describe CloseYourIt::Scrubber do
  def scrubber(**over)
    config = CloseYourIt::Configuration.new
    over.each { |k, v| config.public_send("#{k}=", v) }
    described_class.new(config)
  end

  describe "PostgreSQL dollar quoted SQL" do
    it "redacts tagged and untagged values while preserving parameter positions" do
      sql = 'SELECT $$PrivateMarker$$, $audit$OtherMarker$audit$, $1'
      expect(scrubber.obfuscate_sql(sql)).to eq('SELECT ?, ?, $1')
    end

    it "redacts multiline and unterminated dollar quoted values" do
      expect(scrubber.obfuscate_sql("SELECT $$private\nvalue$$")).to eq('SELECT ?')
      expect(scrubber.obfuscate_sql('SELECT $tag$PrivateMarker')).to eq('SELECT ?')
    end

    it "respects the explicit obfuscation opt-out" do
      sql = 'SELECT $$visible$$'
      expect(scrubber(obfuscate_sql: false).obfuscate_sql(sql)).to eq(sql)
    end
  end

  describe "#filter_params" do
    it "redacts sensitive keys (denylist) even when nested" do
      out = scrubber.filter_params(
        "name" => "Mario",
        "password" => "p",
        "nested" => { "api_key" => "x", "ok" => 1 }
      )
      expect(out).to eq(
        "name" => "Mario",
        "password" => "[FILTERED]",
        "nested" => { "api_key" => "[FILTERED]", "ok" => 1 }
      )
    end

    it "redacts Authorization and Cookie" do
      out = scrubber.filter_params("Authorization" => "Bearer x", "Cookie" => "a=b")
      expect(out.values).to all(eq("[FILTERED]"))
    end

    # NB: we use `badge` as the custom parameter example because it is NOT in the DENYLIST
    # (unlike `pin`, now built in via CYRB-3): so the test really exercises
    # `filter_parameters`, not the denylist.
    it "honors custom filter_parameters (string and regexp)" do
      out = scrubber(filter_parameters: [ "badge", /\Ahidden/ ]).filter_params(
        "user_badge" => "1234", "hidden_x" => "y", "other" => "z"
      )
      expect(out).to eq("user_badge" => "[FILTERED]", "hidden_x" => "[FILTERED]", "other" => "z")
    end

    it "filters inside arrays" do
      out = scrubber.filter_params([ { "token" => "t" }, { "ok" => 1 } ])
      expect(out).to eq([ { "token" => "[FILTERED]" }, { "ok" => 1 } ])
    end
  end

  # CYRB-43 — a container that holds itself used to recurse until SystemStackError, which escapes
  # every `rescue StandardError` net and reached the host app instead of its original error.
  describe "#filter_params on self-referencing data (CYRB-43)" do
    it "replaces the reference back to a hash being visited with [Circular]" do
      data = { "name" => "order" }
      data["self"] = data

      expect(scrubber.filter_params(data)).to eq("name" => "order", "self" => "[Circular]")
    end

    it "detects a cycle further down and through arrays" do
      parent = { "id" => 1 }
      list = [ parent ]
      parent["children"] = [ { "parent" => parent } ]
      list << list

      expect(scrubber.filter_params(list)).to eq(
        [ { "id" => 1, "children" => [ { "parent" => "[Circular]" } ] }, "[Circular]" ]
      )
    end

    it "keeps an object repeated twice without a cycle whole both times" do
      shared = { "city" => "Rome", "tags" => [ "a" ] }
      out = scrubber.filter_params("billing" => shared, "delivery" => shared, "list" => [ shared, shared ])

      expect(out).to eq(
        "billing" => shared, "delivery" => shared, "list" => [ shared, shared ]
      )
      expect(out.to_s).not_to include("[Circular]")
    end

    it "still redacts sensitive keys next to the cycle" do
      data = { "password" => "hunter2", "user" => "mario" }
      data["self"] = data

      out = scrubber.filter_params(data)

      expect(out).to eq("password" => "[FILTERED]", "user" => "mario", "self" => "[Circular]")
      expect { JSON.generate(out) }.not_to raise_error
    end
  end

  # R1 — the denylist must cover the same tokens as the backend and Dart client regex:
  #   /pass|secret|token|api[_-]?key|apikey|authorization|cookie|csrf|credit|card|cvv|ssn|iban/i
  # In particular the `pass*` ones (pass, pass_code, passkey, passphrase) the literal list omitted.
  describe "denylist parity (R1) — backend/Dart regex tokens" do
    sensitive = %w[
      pass pass_code passkey passphrase password passwd
      secret token api_key apiKey x-api-key
      authorization cookie set-cookie csrf
      credit credit_card card cvv ssn iban
    ]

    sensitive.each do |key|
      it "redacts the sensitive key #{key.inspect}" do
        expect(scrubber.filter_params(key => "v")).to eq(key => "[FILTERED]")
      end
    end

    %w[message user_id name].each do |key|
      it "does NOT redact the benign key #{key.inspect}" do
        expect(scrubber.filter_params(key => "v")).to eq(key => "v")
      end
    end

    it "redacts `pass*` keys even nested and inside arrays" do
      out = scrubber.filter_params(
        "passphrase" => "p",
        "nested" => { "passkey" => "k", "ok" => 1 },
        "list" => [ { "pass" => "x" } ]
      )
      expect(out).to eq(
        "passphrase" => "[FILTERED]",
        "nested" => { "passkey" => "[FILTERED]", "ok" => 1 },
        "list" => [ { "pass" => "[FILTERED]" } ]
      )
    end
  end

  # CYRB-3 — the SDK DENYLIST was narrower than the backend PII denylist (SENSITIVE_KEY):
  # slow query/method binds on email/phone/dob (and similar) columns were NOT redacted and ended up
  # in the "Parameters" panel of the metric-group show page, visible to every viewer.
  # Alignment: added email phone telephone mobile dob birth passport bearer session pin pan.
  describe "denylist PII backend parity (CYRB-3)" do
    pii = %w[
      email phone telephone mobile
      dob birth passport bearer session pin pan
    ]

    pii.each do |key|
      it "redacts the PII key #{key.inspect}" do
        expect(scrubber.filter_params(key => "v")).to eq(key => "[FILTERED]")
      end
    end

    # Realistic column/parameter names: they fall by substring match (like the backend regex).
    {
      "user_email"      => "email",
      "email_address"   => "email",
      "phone_number"    => "phone",
      "telephone"       => "telephone",
      "mobile_number"   => "mobile",
      "date_of_birth"   => "birth",
      "passport_number" => "passport",
      "bearer_token"    => "bearer",
      "session_id"      => "session",
      "pin_code"        => "pin",
      "card_pan"        => "pan"
    }.each do |column, token|
      it "redacts the column #{column.inspect} (token #{token.inspect})" do
        expect(scrubber.filter_value(column, "x")).to eq("[FILTERED]")
      end
    end

    %w[message user_id name order_id created_at].each do |key|
      it "does NOT redact the benign key #{key.inspect}" do
        expect(scrubber.filter_params(key => "v")).to eq(key => "v")
      end
    end
  end

  # CYRB-3 Scenario 1 — slow query bind on a PII column with capture_query_bindings on:
  # filter_value must redact the value so it never reaches the backend/panel.
  describe "#filter_value — slow query PII bind (CYRB-3 Scenario 1)" do
    it "redacts the email/phone/dob bind value" do
      expect(scrubber.filter_value("email", "a@b.com")).to eq("[FILTERED]")
      expect(scrubber.filter_value("phone", "+390123456789")).to eq("[FILTERED]")
      expect(scrubber.filter_value("dob", "1990-01-01")).to eq("[FILTERED]")
    end

    it "keeps the value of a non-PII column" do
      expect(scrubber.filter_value("total_amount", 1299)).to eq(1299)
    end
  end

  describe "#obfuscate_sql" do
    it "masks string and numeric literals when enabled" do
      sql = "SELECT * FROM users WHERE email = 'a@b.com' AND age = 42"
      out = scrubber(obfuscate_sql: true).obfuscate_sql(sql)
      expect(out).not_to include("a@b.com")
      expect(out).not_to include("42")
      expect(out).to include("SELECT", "FROM users", "WHERE email =")
    end

    it "passes through when disabled" do
      expect(scrubber(obfuscate_sql: false).obfuscate_sql("SELECT 1")).to eq("SELECT 1")
    end

    # CYRB-33 — a backslash-escaped quote used to close the value halfway, leaving `Brien` readable.
    describe "backslash-escaped quotes" do
      it "redacts every piece of a value with a backslash-escaped quote" do
        sql = "SELECT * FROM customers WHERE name = 'O\\'Brien' AND city = 'Rimini'"
        out = scrubber.obfuscate_sql(sql, db_system: "mysql2")
        expect(out).to eq("SELECT * FROM customers WHERE name = ? AND city = ?")
      end

      it "leaves no piece of an escaped value readable on the other databases, the unknown one included" do
        sql = "SELECT * FROM customers WHERE name = E'O\\'Brien' AND city = 'Rimini'"
        [ "postgresql", "sqlite", nil ].each do |db_system|
          out = scrubber.obfuscate_sql(sql, db_system: db_system)
          expect(out).to start_with("SELECT * FROM customers WHERE name = E?")
          expect(out).not_to include("O\\", "Brien", "Rimini")
        end
      end

      it "treats an escaped backslash as a single character on MySQL" do
        sql = "SELECT * FROM paths WHERE dir = 'C:\\\\' AND name = 'Secret'"
        expect(scrubber.obfuscate_sql(sql, db_system: "mysql2")).to eq("SELECT * FROM paths WHERE dir = ? AND name = ?")
        expect(scrubber.obfuscate_sql(sql)).to eq("SELECT * FROM paths WHERE dir = ? AND name = ?")
      end

      # Review finding on CYRB-33: on PostgreSQL/SQLite `\` is an ordinary character, so `'C:\'` is a
      # whole value; reading the backslash as an escape alone left `Mario` and `Rossi` readable.
      it "does not expose the next values when a value ends with a backslash on PostgreSQL and SQLite" do
        sql = "SELECT * FROM paths WHERE dir = 'C:\\' AND name = 'Mario' AND city = 'Rossi'"
        [ "postgresql", "sqlite", nil ].each do |db_system|
          out = scrubber.obfuscate_sql(sql, db_system: db_system)
          expect(out).to start_with("SELECT * FROM paths WHERE dir = ?")
          expect(out).not_to include("C:", "Mario", "Rossi")
        end
      end

      it "keeps the query shape on PostgreSQL when no value holds a backslash" do
        sql = "SELECT * FROM paths WHERE dir = 'C:/tmp' AND name = 'Mario' AND id = 3"
        expect(scrubber.obfuscate_sql(sql, db_system: "postgresql"))
          .to eq("SELECT * FROM paths WHERE dir = ? AND name = ? AND id = ?")
      end

      it "keeps the doubled quote escaping working" do
        sql = "SELECT * FROM customers WHERE name = 'O''Brien' AND id = 7"
        expect(scrubber.obfuscate_sql(sql)).to eq("SELECT * FROM customers WHERE name = ? AND id = ?")
      end

      it "keeps an empty string as a single placeholder" do
        expect(scrubber.obfuscate_sql("SELECT * FROM t WHERE a = '' AND b = 'x'")).to eq("SELECT * FROM t WHERE a = ? AND b = ?")
      end
    end

    describe "unterminated quoted values" do
      it "hides everything after a quote never closed" do
        sql = "SELECT * FROM customers WHERE name = 'O\\'Brien Mar"
        expect(scrubber.obfuscate_sql(sql)).to eq("SELECT * FROM customers WHERE name = ?")
      end

      it "hides a trailing backslash of a value never closed" do
        expect(scrubber.obfuscate_sql("SELECT * FROM t WHERE a = 'secret\\")).to eq("SELECT * FROM t WHERE a = ?")
      end

      it "hides an unterminated double-quoted value on MySQL" do
        sql = 'SELECT * FROM customers WHERE code = "ACME-'
        expect(scrubber.obfuscate_sql(sql, db_system: "mysql2")).to eq("SELECT * FROM customers WHERE code = ?")
      end
    end

    describe "double-quoted text depends on the database" do
      let(:sql) { 'SELECT * FROM orders WHERE code = "ACME-SECRET" AND "status" = \'paid\'' }

      it "redacts it as a value on the MySQL family" do
        %w[mysql2 trilogy mysql mariadb].each do |db_system|
          out = scrubber.obfuscate_sql(sql, db_system: db_system)
          expect(out).to eq("SELECT * FROM orders WHERE code = ? AND ? = ?")
          expect(out).not_to include("ACME", "SECRET", "paid")
        end
      end

      it "keeps it readable as an identifier on PostgreSQL" do
        pg = 'SELECT "users"."email" FROM "users" WHERE "users"."name" = \'Mario\''
        expect(scrubber.obfuscate_sql(pg, db_system: "postgresql"))
          .to eq('SELECT "users"."email" FROM "users" WHERE "users"."name" = ?')
      end

      it "keeps it as it was when the database is unknown" do
        expect(scrubber.obfuscate_sql(sql)).to eq('SELECT * FROM orders WHERE code = "ACME-SECRET" AND "status" = ?')
      end

      it "on MySQL does not let a quote inside a double-quoted value open another one" do
        out = scrubber.obfuscate_sql('SELECT * FROM t WHERE a = "O\'Brien" AND b = 3', db_system: "mysql2")
        expect(out).to eq("SELECT * FROM t WHERE a = ? AND b = ?")
      end

      it "on MySQL handles a backslash-escaped double quote" do
        out = scrubber.obfuscate_sql('SELECT * FROM t WHERE a = "say \"hi\" Mario" LIMIT 1', db_system: "mysql2")
        expect(out).to eq("SELECT * FROM t WHERE a = ? LIMIT ?")
      end
    end
  end

  describe ".db_system" do
    it "returns the downcased adapter name" do
      expect(described_class.db_system(double("connection", adapter_name: "Mysql2"))).to eq("mysql2")
    end

    it "returns nil when the connection does not declare it" do
      expect(described_class.db_system(nil)).to be_nil
      expect(described_class.db_system(Object.new)).to be_nil
    end
  end

  describe "#scrub_message" do
    it "applies scrub_message_patterns" do
      out = scrubber(scrub_message_patterns: [ /secret-\d+/ ]).scrub_message("leaked secret-123 here")
      expect(out).to eq("leaked [FILTERED] here")
    end

    it "returns the message unchanged without patterns" do
      expect(scrubber.scrub_message("hello")).to eq("hello")
    end

    # CYRB-23: BUILT-IN redaction rule for authentication schemes. Before this ticket
    # `scrub_message` applied only the user-configured patterns (default `[]`) → an
    # `Authorization: Bearer <token>` ending up in an exception message was sent in clear.
    # Standard authorization headers lose their entire value, including any scheme.
    # The tokens below are placeholders: no real credentials in tests.
    describe "built-in redaction of authentication schemes (CYRB-23)" do
      it "redacts an Authorization line while preserving the preceding message" do
        out = scrubber.scrub_message("401 on GET /me (Authorization: Bearer cyi_placeholder_0123456789)")
        expect(out).to eq("401 on GET /me (Authorization: [FILTERED]")
      end

      it "removes every part of an authentication header on the same line" do
        message = "error Authorization: Digest a=first, b=second\nOK"
        expect(scrubber.scrub_message(message)).to eq("error Authorization: [FILTERED]\nOK")
      end

      it "redacts the bare scheme, without the header name" do
        out = scrubber.scrub_message("retry with Bearer cyi_placeholder_0123456789 failed")
        expect(out).to eq("retry with Bearer [FILTERED] failed")
      end

      it "redacts a JWT (dots and dashes in the token68)" do
        out = scrubber.scrub_message("Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJwbGFjZWhvbGRlciJ9.sig-0123")
        expect(out).to eq("Bearer [FILTERED:jwt]")
      end

      it "redacts Basic (padded base64) and Token" do
        expect(scrubber.scrub_message("Basic cGxhY2Vob2xkZXI6cGxhY2Vob2xkZXI=")).to eq("Basic [FILTERED]")
        expect(scrubber.scrub_message("Token cyi_placeholder_0123")).to eq("Token [FILTERED]")
      end

      it "ignores the case of header and scheme" do
        out = scrubber.scrub_message("AUTHORIZATION: BEARER CYI_PLACEHOLDER_0123456789")
        expect(out).to eq("AUTHORIZATION: [FILTERED]")
      end

      it "redacts Proxy-Authorization and the `key=value` form" do
        expect(scrubber.scrub_message("Proxy-Authorization: Basic cGxhY2Vob2xkZXI=")).to eq("Proxy-Authorization: [FILTERED]")
        expect(scrubber.scrub_message("authorization=cyi_placeholder_0123")).to eq("authorization=[FILTERED]")
      end

      it "redacts every line of a multiline message without crossing the newline" do
        out = scrubber.scrub_message(
          "POST /events\nAuthorization: Bearer cyi_placeholder_0123456789\nContent-Type: application/json\nBearer cyi_placeholder_9876543210\nend"
        )
        expect(out).to eq(
          "POST /events\nAuthorization: [FILTERED]\nContent-Type: application/json\nBearer [FILTERED]\nend"
        )
      end

      it "does NOT touch prose containing the word bearer/basic/token" do
        [
          "the bearer of bad news arrived",
          "invalid bearer credentials provided",
          "Basic authentication failed for user",
          "Token expired, please reauthenticate"
        ].each do |prose|
          expect(scrubber.scrub_message(prose)).to eq(prose)
        end
      end

      it "is idempotent: running it again does not erode already redacted text" do
        once = scrubber.scrub_message("Authorization: Bearer cyi_placeholder_0123456789")
        expect(scrubber.scrub_message(once)).to eq(once)
      end

      # Findings of the independent review on the first round (CYRB-23).
      it "redacts the quoted credential (`Token token=\"…\"`)" do
        out = scrubber.scrub_message('Authorization: Token token="cyi_placeholder_0123456789"')
        expect(out).to eq("Authorization: [FILTERED]")
        expect(out).not_to include("cyi_placeholder_0123456789")
      end

      it "redacts the value inside a JSON fragment pasted into the message too" do
        out = scrubber.scrub_message('request rejected: {"authorization": "Bearer cyi_placeholder_0123"}')
        expect(out).to eq('request rejected: {"authorization": "[FILTERED]"}')
      end

      it "redacts a long lowercase-only token (not prose: no word is that long)" do
        out = scrubber.scrub_message("Bearer abcdefabcdefabcdefabcdefabcdefab")
        expect(out).to eq("Bearer [FILTERED]")
      end

      it "redacts a short base64 with inner capitals (Basic with short credentials)" do
        expect(scrubber.scrub_message("Basic dTpw")).to eq("Basic [FILTERED]")
      end

      it "does NOT touch acronyms and capitalized words following the scheme" do
        [
          "Basic HTTP authentication is disabled",
          "Bearer Token expired",
          "Basic Authentication required"
        ].each { |prose| expect(scrubber.scrub_message(prose)).to eq(prose) }
      end

      it "adds up with the user's scrub_message_patterns (Scenario 2)" do
        out = scrubber(scrub_message_patterns: [ /secret-\d+/ ])
              .scrub_message("Authorization: Bearer cyi_placeholder_0123456789\nretry with Bearer cyi_placeholder_9876 and secret-123")
        expect(out).to eq("Authorization: [FILTERED]\nretry with Bearer [FILTERED] and [FILTERED]")
      end
    end

    # CYRB-42 — the backend's four forms (header, quoted value, key=value, email), in its order.
    # The shared examples in contracts/scrubbing/v1 are checked by scrubbing_contract_spec.rb;
    # these cover the acceptance criteria and what the Ruby SDK keeps on top of the backend.
    describe "backend rules for free text (CYRB-42)" do
      it "redacts mixed separators, quoted names and complete escaped values repeatedly" do
        cases = {
          'PASSWORD: fake-secret order_id: 42' => 'PASSWORD: [FILTERED] order_id: 42',
          %q('password'='two words' "api_key" = "say \"hello\" now" order_id=42) =>
            %q('password'='[FILTERED]' "api_key" = "[FILTERED]" order_id=42),
          %q(password="unfinished private words) => 'password="[FILTERED]"',
          %q(password='unfinished private words) => "password='[FILTERED]'",
          "password=\"private words\\" => 'password="[FILTERED]"',
          '"pin": [FILTERED]' => '"pin": [FILTERED]',
          "pass\0word: fake-secret token=second-secret mail a@example.test" =>
            "password: [FILTERED] token=[FILTERED] mail [FILTERED]"
        }
        cases.each do |input, expected|
          expect(scrubber.scrub_message(input)).to eq(expected)
          expect(scrubber.scrub_message(expected)).to eq(expected)
        end
      end

      it "repairs encoding and removes NUL before custom and built-in rules" do
        input = "\xFF pass\0word=private-value token=other-value".b
        expect(scrubber(scrub_message_patterns: [ /password=private-value/ ]).scrub_message(input))
          .to eq("\uFFFD [FILTERED] token=[FILTERED]")
      end

      it "redacts the value of a sensitive key=value pair, keeping the key (AC-2)" do
        expect(scrubber.scrub_message("login failed password=hunter2 for mario"))
          .to eq("login failed password=[FILTERED] for mario")
        expect(scrubber.scrub_message("GET /cb?api_key=abc123&page=2")).to eq("GET /cb?api_key=[FILTERED]&page=2")
        expect(scrubber.scrub_message("user_email=mario@example.com")).to eq("user_email=[FILTERED]")
      end

      it "redacts a sensitive query carried by a harmless key" do
        expect(scrubber.scrub_message("redirect url=https://shop.test/a?token=abc123"))
          .to eq("redirect url=https://shop.test/a?token=[FILTERED]")
      end

      it "keeps the value of a harmless key, like an order number (AC-8)" do
        message = "order_id=12345 status=shipped total=19.90"
        expect(scrubber.scrub_message(message)).to eq(message)
      end

      it "redacts the value under a quoted sensitive key: string, block and list (AC-3)" do
        out = scrubber.scrub_message(
          'payload {"password": "hunter2", "token": {"value": "abc"}, "cards": ["4111"], "name": "Mario"}'
        )
        expect(out).to eq(
          'payload {"password": "[FILTERED]", "token": "[FILTERED]", "cards": "[FILTERED]", "name": "Mario"}'
        )
      end

      it "redacts quoted data escaped inside another string, and keys written with Unicode escapes (AC-3)" do
        expect(scrubber.scrub_message('raw="{\"password\":\"hunter2\"}"')).to eq('raw="{\"password\":\"[FILTERED]\"}"')
        expect(scrubber.scrub_message('{"password": "hunter2"}')).to eq('{"password": "[FILTERED]"}')
      end

      it "redacts scalar values under sensitive keys too" do
        message = '{"pin": 1234, "secret": null, "session": false}'
        expect(scrubber.scrub_message(message)).to eq('{"pin": "[FILTERED]", "secret": "[FILTERED]", "session": "[FILTERED]"}')
      end

      it "redacts a quoted value that never closes up to the end of the text" do
        expect(scrubber.scrub_message('{"password": "hunter2 cut')).to eq('{"password": "[FILTERED]"')
      end

      it "redacts the whole line of a cookie or forwarded-for header" do
        expect(scrubber.scrub_message("Cookie: sid=abc; theme=dark\nnext")).to eq("Cookie: [FILTERED]\nnext")
        expect(scrubber.scrub_message("X-Forwarded-For: 10.0.0.1, 10.0.0.2")).to eq("X-Forwarded-For: [FILTERED]")
      end

      it "redacts a full email address (AC-5)" do
        out = scrubber.scrub_message("mail to mario.rossi+shop@example.co.uk bounced")
        expect(out).to eq("mail to [FILTERED] bounced")
        expect(out).not_to include("example.co.uk")
      end

      it "keeps systemd units and machine addresses that look like an email" do
        [ "Started getty@tty1.service", "ssh root@10.0.0.9 refused" ].each do |message|
          expect(scrubber.scrub_message(message)).to eq(message)
        end
      end

      it "removes the NUL character, so a key split by it is still recognized (AC-6)" do
        out = scrubber.scrub_message("pass\u0000word=hunter2 ok\u0000")
        expect(out).to eq("password=[FILTERED] ok")
        expect(out).not_to include("\u0000")
      end

      it "preserves ordinary words and exception namespaces in prose (R-1)" do
        [ "Passed: 42 tests", "Spinner: x", "Company: Acme", "discard: true", "company=Acme",
          "Password::Invalid", "MyApp::Password::Invalid", 'Passed: "42 tests"',
          'Spinner: ["x"]', 'Company => "Acme"' ].each do |message|
          expect(scrubber.scrub_message(message)).to eq(message)
        end
      end

      it "recognizes sensitive name components and common password aliases" do
        %w[password passwd pass_code passkey passphrase user_password userPassword api-key user.e-mail].each do |key|
          expect(scrubber.scrub_message("#{key}=fake-value")).to eq("#{key}=[FILTERED]")
        end
      end

      it "redacts complete unquoted secrets containing punctuation (R-3)" do
        [ "hun;ter2", "ab,cd", 'ab"cd', "ab'cd", "ab)cd", "ab]cd", "ab}cd" ].each do |secret|
          [ "password=", "password: ", '"password"=', "'password'=" ].each do |prefix|
            expected = "#{prefix}[FILTERED] order_id=42"
            expect(scrubber.scrub_message("#{prefix}#{secret} order_id=42")).to eq(expected)
            expect(scrubber.scrub_message(expected)).to eq(expected)
          end
        end
      end

      it "honors custom filter_parameters in key=value and quoted keys" do
        out = scrubber(filter_parameters: [ "badge" ]).scrub_message('badge=1234 {"user_badge": "77"}')
        expect(out).to eq('badge=[FILTERED] {"user_badge": "[FILTERED]"}')
      end

      # Compatibility: the CYRB-23 rules stay on top of the backend's and can only hide more.
      it "keeps redacting the token after the scheme of authorization=Bearer" do
        out = scrubber.scrub_message("authorization=Bearer cyi_placeholder_0123456789")
        expect(out).not_to include("cyi_placeholder_0123456789")
        expect(out).to eq("authorization=Bearer [FILTERED]")
      end

      it "keeps redacting a non-canonical authorization key and the bare scheme" do
        expect(scrubber.scrub_message("authorization_header: Bearer cyi_placeholder_0123456789"))
          .to eq("authorization_header: Bearer [FILTERED]")
        expect(scrubber.scrub_message("retry with Bearer cyi_placeholder_0123456789"))
          .to eq("retry with Bearer [FILTERED]")
      end

      it "lets a user pattern that includes the key keep matching" do
        expect(scrubber(scrub_message_patterns: [ /token=\w+/ ]).scrub_message("auth failed token=abc123"))
          .to eq("auth failed [FILTERED]")
      end

      it "scrubs a 100000 character message without separators in less than a second (AC-7)" do
        [ "a" * 100_000, "a." * 50_000, "#{'a+' * 50_000}@b", %("#{'a' * 99_999}), %({"password": "#{'a' * 99_980}) ]
          .each do |message|
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            scrubber.scrub_message(message)
            expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
          end
      end

      # A long run of backslashes before a quoted key: with a backreference in the key pattern each
      # start inside the run backtracked across the whole run (quadratic).
      it "scrubs a long run of backslashes before a quoted key in less than a second (R-3)" do
        [ %(#{'\\' * 100_000}"a": ), %(#{'\\' * 100_000}"password": "x"), %(#{'\\"a' * 33_000}), %("a#{'\\' * 100_000}") ]
          .each do |message|
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            scrubber.scrub_message(message)
            expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
          end
      end

      it "matches a quoted key only with as many backslashes as its closing quote, like the backend" do
        expect(scrubber.scrub_message('x\\\\\\"password\\": \\"v\\"')).to eq('x\\\\\\"password\\": \\"[FILTERED]\\"')
        expect(scrubber.scrub_message('\\\\"password\\\\": \\\\"v\\\\"')).to eq('\\\\"password\\\\": \\\\"[FILTERED]\\\\"')
        expect(scrubber.scrub_message('"password\\": "v"')).to eq('"password\\": "v"')
      end

      # Ruby SDK on top of the backend: the Hash#inspect forms, the structured data a Ruby message
      # carries most often (slow-method arguments, `raise "bad params #{params.inspect}"`).
      it "redacts the value under a sensitive key of Hash#inspect, in every Ruby form (AC-3)" do
        expect(scrubber.scrub_message('bad params {password: "hunter2", name: "Mario"}'))
          .to eq('bad params {password: "[FILTERED]", name: "Mario"}')
        expect(scrubber.scrub_message('{"password" => "hunter2", "api_key" => ["a", "b"], "order_id" => 7}'))
          .to eq('{"password" => "[FILTERED]", "api_key" => "[FILTERED]", "order_id" => 7}')
        expect(scrubber.scrub_message('{:token=>{value: "abc"}, :name=>"Mario"}'))
          .to eq('{:token=>"[FILTERED]", :name=>"Mario"}')
        expect(scrubber.scrub_message('{password: "say \\"hi\\" now", pin: 1234}'))
          .to eq('{password: "[FILTERED]", pin: [FILTERED]')
      end

      it "keeps a harmless Hash#inspect untouched and redacts it idempotently" do
        message = '{order_id: 12345, status: "shipped"}'
        expect(scrubber.scrub_message(message)).to eq(message)
        redacted = scrubber.scrub_message('{password: "hunter2"}')
        expect(scrubber.scrub_message(redacted)).to eq(redacted)
      end

      it "scrubs a long message made of keys in less than a second (R-3)" do
        [ "a: " * 33_000, ":a=>" * 25_000, '"a" => ' * 14_000, %(password: "#{'a' * 99_980}), '"a": 1, ' * 12_500 ].each do |message|
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          scrubber.scrub_message(message)
          expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
        end
      end
    end
  end

  describe "#filter_value (single bind by column name)" do
    it "redacts the value of a sensitive column" do
      expect(scrubber.filter_value("password", "secret")).to eq("[FILTERED]")
      expect(scrubber.filter_value("api_token", "abc")).to eq("[FILTERED]")
    end

    it "keeps the value of a non-sensitive column" do
      expect(scrubber.filter_value("order_id", 42)).to eq(42)
    end

    # `badge` (not in the DENYLIST) really exercises the custom filter_parameters — see note above.
    it "honors custom filter_parameters" do
      expect(scrubber(filter_parameters: [ "badge" ]).filter_value("user_badge", "1234")).to eq("[FILTERED]")
    end
  end

  # CYRB-32 — a string with invalid bytes made JSON.generate raise on the WHOLE batch it travelled
  # with. The Scrubber now brings every string back to valid UTF-8, replacing only the invalid bytes.
  describe "invalid UTF-8 (CYRB-32)" do
    let(:broken) { "abc\xFF\xFEdef".b }

    it "replaces only the invalid bytes of an attribute value with U+FFFD" do
      out = scrubber.filter_params("payload" => broken)

      expect(out).to eq("payload" => "abc\uFFFD\uFFFDdef")
      expect(out["payload"].encoding).to eq(Encoding::UTF_8)
    end

    it "repairs an invalid string tagged as UTF-8" do
      out = scrubber.filter_params("label" => "caf\xC3".dup.force_encoding(Encoding::UTF_8))
      expect(out).to eq("label" => "caf\uFFFD")
    end

    it "leaves a binary-tagged string that is valid UTF-8 with the same text" do
      out = scrubber.filter_params("city" => "Forlì".b)

      expect(out["city"]).to eq("Forlì")
      expect(out["city"].encoding).to eq(Encoding::UTF_8)
    end

    it "returns a valid UTF-8 string as the same object" do
      value = "untouched"
      expect(scrubber.filter_params("note" => value)["note"]).to equal(value)
    end

    it "transcodes a valid string in another encoding instead of mangling it" do
      out = scrubber.filter_params("name" => "Forlì".encode(Encoding::ISO_8859_1))
      expect(out).to eq("name" => "Forlì")
    end

    it "repairs a US-ASCII string carrying a high byte" do
      out = scrubber.filter_params("raw" => "a\xFFb".dup.force_encoding(Encoding::US_ASCII))
      expect(out).to eq("raw" => "a\uFFFDb")
    end

    it "repairs keys, nested values and array items, keeping the denylist working" do
      out = scrubber.filter_params(
        "k\xFF".b => { "items" => [ broken, 7 ] }, "password\xFF".b => "secret"
      )

      expect(out).to eq("k\uFFFD" => { "items" => [ "abc\uFFFD\uFFFDdef", 7 ] }, "password\uFFFD" => "[FILTERED]")
      expect { JSON.generate(out) }.not_to raise_error
    end

    it "leaves non-string values untouched" do
      expect(scrubber.filter_params("n" => 1, "f" => 1.5, "b" => true, "s" => :sym, "z" => nil))
        .to eq("n" => 1, "f" => 1.5, "b" => true, "s" => :sym, "z" => nil)
    end

    it "scrubs a message with invalid bytes instead of raising, still redacting credentials" do
      message = "upload failed \xFF (Authorization: Bearer cyi_placeholder_0123456789)".b

      out = scrubber.scrub_message(message)

      expect(out).to eq("upload failed \uFFFD (Authorization: [FILTERED]")
      expect { JSON.generate(out) }.not_to raise_error
    end

    it "applies the user patterns to a repaired message" do
      out = scrubber(scrub_message_patterns: [ /id=\d+/ ]).scrub_message("id=42 \xFF".b)
      expect(out).to eq("[FILTERED] \uFFFD")
    end
  end
end
