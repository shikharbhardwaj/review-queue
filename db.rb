require "pg"
require "uri"

# A small connection pool over DATABASE_URL. Puma serves requests on several
# threads and the worker runs in its own process, so every caller must get its
# own connection while it works.
module DB
  class Error < StandardError; end

  # Puma serves on up to RQ_PUMA_THREADS threads (see Procfile) and each one
  # holds a connection for as long as it is working, so the default matches the
  # thread count instead of sitting at 5. A pool smaller than that makes the
  # extra threads queue in checkout, which waits in five-second steps -- a
  # stall nobody would think to blame on the database. Connections are still
  # opened lazily, so the worker, which uses one, opens one.
  POOL_SIZE = Integer(ENV.fetch("RQ_DB_POOL", ENV.fetch("RQ_PUMA_THREADS", "16")))

  # USERTrust ECC Certification Authority -- the trust anchor for the managed
  # Postgres certificate:
  #   leaf  *.<cluster>.pg.ubicloud.app
  #   inter ZeroSSL ECC DV SSL CA 2
  #   cross Sectigo Public Server Authentication Root E46
  #   root  USERTrust ECC Certification Authority
  #
  # A public root, not a secret. It is embedded rather than shipped as a file
  # because the pg gem carries its own libpq and OpenSSL, whose built-in
  # OPENSSLDIR need not be the container's /etc/ssl/certs -- so sslrootcert=system
  # finds no store at all, which is why psql verifies the same URL from a laptop
  # and the container does not. Verified against the live database with the
  # system store disabled: this root alone gives "Verify return code: 0 (ok)".
  #
  # RQ_DB_CA_CERT overrides it if the issuer ever changes.
  DEFAULT_CA_PEM = <<~PEM
    -----BEGIN CERTIFICATE-----
    MIICjzCCAhWgAwIBAgIQXIuZxVqUxdJxVt7NiYDMJjAKBggqhkjOPQQDAzCBiDEL
    MAkGA1UEBhMCVVMxEzARBgNVBAgTCk5ldyBKZXJzZXkxFDASBgNVBAcTC0plcnNl
    eSBDaXR5MR4wHAYDVQQKExVUaGUgVVNFUlRSVVNUIE5ldHdvcmsxLjAsBgNVBAMT
    JVVTRVJUcnVzdCBFQ0MgQ2VydGlmaWNhdGlvbiBBdXRob3JpdHkwHhcNMTAwMjAx
    MDAwMDAwWhcNMzgwMTE4MjM1OTU5WjCBiDELMAkGA1UEBhMCVVMxEzARBgNVBAgT
    Ck5ldyBKZXJzZXkxFDASBgNVBAcTC0plcnNleSBDaXR5MR4wHAYDVQQKExVUaGUg
    VVNFUlRSVVNUIE5ldHdvcmsxLjAsBgNVBAMTJVVTRVJUcnVzdCBFQ0MgQ2VydGlm
    aWNhdGlvbiBBdXRob3JpdHkwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAAQarFRaqflo
    I+d61SRvU8Za2EurxtW20eZzca7dnNYMYf3boIkDuAUU7FfO7l0/4iGzzvfUinng
    o4N+LZfQYcTxmdwlkWOrfzCjtHDix6EznPO/LlxTsV+zfTJ/ijTjeXmjQjBAMB0G
    A1UdDgQWBBQ64QmG1M8ZwpZ2dEl23OA1xmNjmjAOBgNVHQ8BAf8EBAMCAQYwDwYD
    VR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAwNoADBlAjA2Z6EWCNzklwBBHU6+4WMB
    zzuqQhFkoJ2UOQIReVx7Hfpkue4WQrO/isIJxOzksU0CMQDpKmFHjFJKS04YcPbW
    RNZu9YO6bVi9JNlWSOrvxKJGgYhqOkbRqZtNyWHa0V1Xahg=
    -----END CERTIFICATE-----
  PEM


  @pool = []
  @lock = Mutex.new
  @created = 0
  @cv = ConditionVariable.new

  module_function

  # libpq does NOT fall back to the operating system trust store. With a
  # verifying sslmode and no sslrootcert it reads only ~/.postgresql/root.crt,
  # which exists on a laptop and does not exist in the container -- so an
  # ordinary Let's Encrypt certificate verifies with psql locally and fails
  # here with "certificate verify failed".
  #
  # sslrootcert=system (PostgreSQL 16+; the bundled libpq is 18) points it at
  # the OS roots. It is added unconditionally when absent: with a non-verifying
  # sslmode libpq simply ignores it, so there is nothing to guard against, and
  # guarding on the sslmode text missed libpq's keyword/value form.
  #
  # DATABASE_URL may be either form:
  #   postgres://user:pw@host:5432/db?sslmode=verify-full
  #   host=... port=5432 dbname=... sslmode=verify-full
  #
  # RQ_DB_CA_CERT overrides with a PEM, for a database issued by a private CA.
  def url
    raw = ENV["DATABASE_URL"].to_s.strip
    raise Error, "DATABASE_URL is not set" if raw.empty?

    # A real path is the operator's own choice, so leave it alone. "system" is
    # NOT such a choice here: Ubicloud's connection string ships it, and it is
    # exactly the value that cannot work, because the pg gem carries its own
    # libpq/OpenSSL whose OPENSSLDIR is not the container's /etc/ssl/certs.
    existing = raw[/(?:\A|[?&\s])sslrootcert=([^&\s]+)/, 1]
    return raw if existing && existing != "system"

    ca = ENV["RQ_DB_CA_CERT"].to_s.strip
    root = ca_path(ca.empty? ? DEFAULT_CA_PEM : ca)
    # libpq has no connect timeout by default. One database that you cannot
    # reach then stops the whole application. A limit fails the request instead.
    connect_timeout = ENV.fetch("RQ_DB_CONNECT_TIMEOUT", "10")

    if raw.match?(%r{\Apostgres(?:ql)?://})
      uri = URI.parse(raw)
      query = URI.decode_www_form(uri.query.to_s).reject { |k, _| k == "sslrootcert" }
      query << ["sslrootcert", root]
      query << ["connect_timeout", connect_timeout] unless raw.include?("connect_timeout=")
      uri.query = URI.encode_www_form(query)
      uri.to_s
    else
      out = raw.gsub(/(?:\A|\s)sslrootcert=\S+/, "").strip + " sslrootcert=#{root}"
      out += " connect_timeout=#{connect_timeout}" unless raw.include?("connect_timeout=")
      out
    end
  end

  # What we actually decided, with no credentials in it. Printed once at boot so
  # a TLS failure says which knobs were in play.
  def describe
    raw = ENV["DATABASE_URL"].to_s
    form = raw.match?(%r{\Apostgres(?:ql)?://}) ? "uri" : "keyword/value"
    host = raw[%r{//[^/@]*@([^/:?\s]+)}, 1] || raw[/(?:\A|\s)host=(\S+)/, 1] || "?"
    mode = url[/(?:\A|[?&\s])sslmode=([^&\s]+)/, 1] || "(unset, libpq default)"
    root = url[/(?:\A|[?&\s])sslrootcert=([^&\s]+)/, 1] || "(none)"
    "database: form=#{form} host=#{host} sslmode=#{mode} sslrootcert=#{root}"
  end

  def ca_path(pem)
    require "tmpdir"
    path = File.join(Dir.tmpdir, "rq-db-ca.pem")
    body = pem.end_with?("\n") ? pem : pem + "\n"
    File.write(path, body) unless File.exist?(path) && File.read(path) == body
    File.chmod(0o600, path)
    path
  end

  def new_connection
    conn = PG.connect(url)
    conn.type_map_for_results = PG::BasicTypeMapForResults.new(conn)
    conn
  end

  # Hands a connection to the block and always returns it to the pool.
  def with
    conn = checkout
    begin
      yield conn
    ensure
      checkin(conn)
    end
  end

  # Do not call PG.connect while you hold @lock. If the database accepts the TCP
  # connection but sends no answer, PG.connect stops. Every Puma thread then
  # waits for the same lock. /healthz uses no database, so /healthz continues to
  # answer ok, and Dokku does not restart the application. Keep the slot under
  # the lock. Make the connection outside the lock.
  def checkout
    @lock.synchronize do
      loop do
        return @pool.pop unless @pool.empty?
        if @created < POOL_SIZE
          @created += 1
          break
        end
        @cv.wait(@lock, 5)
      end
    end

    begin
      new_connection
    rescue StandardError
      # Give the slot back and also send a signal. The old code decreased the
      # count but sent no signal. A thread in @cv.wait then waited for the full
      # timeout, although a slot was free.
      @lock.synchronize do
        @created -= 1
        @cv.signal
      end
      raise
    end
  end

  def checkin(conn)
    @lock.synchronize do
      # A connection that died is dropped, so the next caller opens a fresh one.
      if conn.nil? || conn.finished? || conn.status != PG::CONNECTION_OK
        @created -= 1
        conn&.close rescue nil
      else
        @pool.push(conn)
      end
      @cv.signal
    end
  end

  def exec(sql, params = [])
    with { |c| c.exec_params(sql, params) }
  end

  # Returns rows as an array of hashes with string keys.
  def rows(sql, params = []) = exec(sql, params).to_a

  def row(sql, params = []) = rows(sql, params).first

  def reset_pool!
    @lock.synchronize do
      @pool.each { |c| c.close rescue nil }
      @pool = []
      @created = 0
    end
  end

  SCHEMA = <<~SQL
    -- Renames first, and before any CREATE. A CREATE IF NOT EXISTS of the new
    -- name would otherwise make an empty table, the rename would then find the
    -- new name taken and skip, and every row would still be under the old one.
    --
    -- The old names are spelled with a break in them so that a search and
    -- replace over this repository cannot rewrite the very migration that
    -- moves away from them. One did, and turned this into a tautology that
    -- never ran: "if bayboxes exists and bayboxes does not exist".
    DO $$
    DECLARE
      old_table CONSTANT text := 'dev' || '_boxes';
      old_index CONSTANT text := 'dev' || '_boxes_login_idx';
      old_column CONSTANT text := 'dev' || '_box_id';
    BEGIN
      IF to_regclass('public.' || old_table) IS NOT NULL
         AND to_regclass('public.bayboxes') IS NULL THEN
        EXECUTE format('ALTER TABLE %I RENAME TO bayboxes', old_table);
      END IF;
      IF to_regclass('public.' || old_index) IS NOT NULL THEN
        EXECUTE format('ALTER INDEX %I RENAME TO bayboxes_login_idx', old_index);
      END IF;
      IF EXISTS (SELECT 1 FROM information_schema.columns
                 WHERE table_name = 'review_jobs' AND column_name = old_column) THEN
        EXECUTE format('ALTER TABLE review_jobs RENAME COLUMN %I TO baybox_id', old_column);
      END IF;
    END
    $$;

    CREATE TABLE IF NOT EXISTS user_settings (
      login       text PRIMARY KEY,
      updated_at  timestamptz NOT NULL DEFAULT now()
    );

    -- One baybox per user: the machine their reviews run on. The dashboard
    -- reaches it over ssh, so the row holds a private key -- generated here,
    -- never uploaded by the user, encrypted at rest. Deleting the row is a
    -- real revocation, because the key exists nowhere else.
    --
    -- It also holds that user's Claude and GitHub tokens, encrypted the same
    -- way. bay runs on the dashboard now and hands them to each box it builds,
    -- so they have to live here rather than on the machine.
    CREATE TABLE IF NOT EXISTS bayboxes (
      id              bigserial PRIMARY KEY,
      login           text        NOT NULL,
      host            text        NOT NULL,
      ssh_user        text        NOT NULL DEFAULT 'ubi',
      port            integer     NOT NULL DEFAULT 22,
      private_key_enc text        NOT NULL,
      public_key      text        NOT NULL,
      last_ok_at      timestamptz,
      last_error      text,
      skills_repo     text,
      repo_path       text,
      claude_token_enc text,
      github_token_enc text,
      created_at      timestamptz NOT NULL DEFAULT now()
    );

    CREATE UNIQUE INDEX IF NOT EXISTS bayboxes_login_idx ON bayboxes (login);

    CREATE TABLE IF NOT EXISTS review_jobs (
      id          bigserial   PRIMARY KEY,
      login       text        NOT NULL,
      baybox_id  bigint      REFERENCES bayboxes (id) ON DELETE SET NULL,
      repo        text        NOT NULL,
      pr_number   integer     NOT NULL,
      box_name    text        NOT NULL,
      state       text        NOT NULL DEFAULT 'queued',
      output      text,
      phase        text,
      torn_down_at timestamptz,
      error       text,
      created_at  timestamptz NOT NULL DEFAULT now(),
      started_at  timestamptz,
      finished_at timestamptz
    );

    CREATE INDEX IF NOT EXISTS review_jobs_login_idx ON review_jobs (login, created_at DESC);
    CREATE INDEX IF NOT EXISTS review_jobs_state_idx ON review_jobs (state);
    -- one live job per pull request per user, so a double click cannot start
    -- two bay boxes for the same review
    CREATE UNIQUE INDEX IF NOT EXISTS review_jobs_live_idx
      ON review_jobs (login, repo, pr_number)
      WHERE state IN ('queued', 'running');

    -- Columns added after the first deploy. CREATE TABLE IF NOT EXISTS does
    -- nothing to a table that already exists, so without these an existing
    -- database never gains them and the code that uses them fails with
    -- PG::UndefinedColumn. Every column added from now on belongs here too.
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS phase        text;
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS torn_down_at timestamptz;
    ALTER TABLE bayboxes   ADD COLUMN IF NOT EXISTS last_ok_at   timestamptz;
    ALTER TABLE bayboxes   ADD COLUMN IF NOT EXISTS last_error   text;
    ALTER TABLE bayboxes   ADD COLUMN IF NOT EXISTS skills_repo  text;
    -- bay runs here now, so it needs the tokens it used to read from the
    -- user's own ~/.bay/env. Encrypted with the same key as the ssh key.
    ALTER TABLE bayboxes   ADD COLUMN IF NOT EXISTS repo_path        text;
    ALTER TABLE bayboxes   ADD COLUMN IF NOT EXISTS claude_token_enc text;
    ALTER TABLE bayboxes   ADD COLUMN IF NOT EXISTS github_token_enc text;
    -- The prebaked box image, recorded only once this baybox is known to have
    -- it. bay resolves a base image by tag, and a tag that is not on the
    -- machine is looked for on Docker Hub, where it fails with "pull access
    -- denied" and takes every build with it. So this is a per-box fact, not a
    -- setting: no image, no line, cold builds that work.
    ALTER TABLE bayboxes   ADD COLUMN IF NOT EXISTS base_image       text;

    -- Working on an issue, as well as reviewing a pull request. They share this
    -- table because everything about running one is the same -- the box, the
    -- worker, the live trace, follow-ups -- and only the prompt and what
    -- happens after differ. pr_number holds the issue's number for kind
    -- 'work': GitHub numbers issues and pull requests from one sequence, so
    -- the live index still cannot confuse the two.
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS kind    text NOT NULL DEFAULT 'review';
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS branch  text;
    -- What the branch holds when the work stopped: commits, files, whether it
    -- touches CI. Read by the page before anyone presses Open PR, so it is
    -- stored rather than fetched over ssh on every page load.
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS summary text;
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS pr_url  text;
    -- The pending review drafted on GitHub from a review job, once there is one.
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS draft_url text;
    -- Started by the morning preparation rather than by a click.
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS prepared boolean NOT NULL DEFAULT false;
    -- What was sent to GitHub as a pending review, as JSON, so what the person
    -- submitted can be set against it; and when that was learned from.
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS draft_json       text;
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS learned_at       timestamptz;
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS learn_checked_at timestamptz;
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS learn_note       text;

    -- What the worker last learned about each baybox's tokens and machine:
    -- whether GitHub takes each token and when it expires, and when it last
    -- looked. NULL until it has; reset when a token is saved, so a new one is
    -- looked at within the minute.
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS read_token_state       text;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS read_token_expires_at  timestamptz;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS write_token_state      text;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS write_token_expires_at timestamptz;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS health_checked_at      timestamptz;
    -- Whether Claude took the box's token on its last run: 'ok', 'refused'
    -- with what it said, or NULL before any run or after a new one is saved.
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS claude_token_state     text;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS claude_token_error     text;
    -- Tearing down every box at once (wipe.rb): when it was asked for, NULL
    -- when nothing is under way; the boxes still to go, one per line, NULL
    -- until the worker has listed them; how many went; the ones that would
    -- not, with why; and what to say when it is over.
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS wipe_requested_at      timestamptz;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS wipe_todo              text;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS wipe_done              integer NOT NULL DEFAULT 0;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS wipe_failed            text;
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS wipe_note              text;
    -- Only the boxes whose pull request has merged, listed when it was asked for.
    ALTER TABLE bayboxes ADD COLUMN IF NOT EXISTS wipe_merged            boolean NOT NULL DEFAULT false;

    -- How each person writes review comments, from what they post: a drafted
    -- comment and what they posted instead (rewritten), unchanged (kept), not
    -- posted (dropped), theirs alone (added), the summary, and their recent
    -- comments (own). Only their own words.
    CREATE TABLE IF NOT EXISTS voice_examples (
      id         bigserial PRIMARY KEY,
      login      text        NOT NULL,
      job_id     bigint      REFERENCES review_jobs(id) ON DELETE SET NULL,
      repo       text        NOT NULL,
      pr_number  integer     NOT NULL,
      path       text        NOT NULL DEFAULT '',
      line       integer     NOT NULL DEFAULT 0,
      kind       text        NOT NULL,
      drafted    text,
      posted     text,
      at         timestamptz NOT NULL DEFAULT now()
    );
    CREATE INDEX IF NOT EXISTS voice_examples_login_idx ON voice_examples (login, at DESC);
    -- What was learned outlives the run it was learned from: forgetting a
    -- torn-down review deleted its examples with it while this cascaded.
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'voice_examples_job_id_fkey' AND confdeltype = 'c') THEN
        ALTER TABLE voice_examples DROP CONSTRAINT voice_examples_job_id_fkey;
        ALTER TABLE voice_examples ADD CONSTRAINT voice_examples_job_id_fkey
          FOREIGN KEY (job_id) REFERENCES review_jobs(id) ON DELETE SET NULL;
      END IF;
    END $$;
    -- The branch's diff and each commit's patch, as JSON, recorded with the
    -- summary when a run stops, so the changes page reads it from here rather
    -- than asking the box on every load. Kept out of the list queries: it
    -- runs to a megabyte on a big branch.
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS diff    text;
    -- The first answer a box gave, the review itself, kept apart from output:
    -- output is the rendered end of the log, and a follow-up or two pushes the
    -- review out of it -- the very thing the questions refer back to.
    ALTER TABLE review_jobs ADD COLUMN IF NOT EXISTS first_answer text;
    -- A second GitHub token, kept apart from github_token_enc on purpose. That
    -- one is written into the box, where claude runs unattended over issue text
    -- anyone can comment on. This one can push, so it never goes in: the
    -- dashboard uses it itself, after a person has looked at what the branch
    -- holds.
    ALTER TABLE bayboxes   ADD COLUMN IF NOT EXISTS github_write_token_enc text;

    -- The watched label, kept against the login: in the session cookie alone,
    -- clearing cookies turned it off without a word.
    --
    -- An ALTER on the user_settings created above, not a table of its own.
    -- That one dates from the per-user dev boxes, was never written to, and is
    -- in production -- so a second CREATE TABLE IF NOT EXISTS for the same name
    -- did nothing there, and the first request to read the label failed with
    -- "column watch_label does not exist".
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS watch_label text NOT NULL DEFAULT '';
    -- The first part of the branches the app makes for you, for E2E on a
    -- fork's pull request. Empty: the first word of your GitHub name.
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS branch_prefix text NOT NULL DEFAULT '';
    -- Reviews prepared on weekday mornings: whether, at what hour of the
    -- person's own time zone, how many, which morning was last done, and
    -- what happened then.
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS prereview_on    boolean  NOT NULL DEFAULT false;
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS prereview_hour  smallint NOT NULL DEFAULT 7;
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS prereview_count smallint NOT NULL DEFAULT 3;
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS prereview_tz    text     NOT NULL DEFAULT 'Europe/Amsterdam';
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS prereview_last_on date;
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS prereview_note  text;
    -- The snooze list, as JSON: { "owner/repo#n": [wake_at, snoozed_at] }.
    -- NULL until it moves here from the cookie, the first time the queue loads.
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS snoozed text;
    -- What the person says about how they write reviews, and when their
    -- recent comments were last read.
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS voice_notes  text NOT NULL DEFAULT '';
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS voice_own_at timestamptz;
    -- The last failure learning the review voice, cleared by the next success.
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS voice_error    text;
    ALTER TABLE user_settings ADD COLUMN IF NOT EXISTS voice_error_at timestamptz;

    -- The last queue each person saw, so a restart shows it at once instead of
    -- making them wait out a rebuild. One row per person, replaced by every
    -- clean rebuild. key says which question it answers; see
    -- QueueService#saved_key. The queue is SnapshotCodec's JSON, as text:
    -- jsonb would decode an escaped NUL in a title and refuse the row.
    CREATE TABLE IF NOT EXISTS saved_queues (
      login    text        PRIMARY KEY,
      key      text        NOT NULL,
      queue    text        NOT NULL,
      saved_at timestamptz NOT NULL DEFAULT now()
    );
  SQL

  def setup!
    with { |c| c.exec(SCHEMA) }
    true
  end
end
