require "roda"
require "json"
require "securerandom"
require_relative "queue_service"
require_relative "auth"
require_relative "snooze"
require_relative "logo"
require_relative "e2e"

# The review feature needs Postgres and a baybox. Without DATABASE_URL the
# dashboard still runs and simply does not offer it, so this branch can deploy
# before the database exists.
REVIEWS_ENABLED = !ENV["DATABASE_URL"].to_s.empty?
if REVIEWS_ENABLED
  require_relative "db"
  require_relative "queue_store"
  require_relative "diff_view"
  require_relative "review_note"
  require_relative "github_draft"
  require_relative "prereview"
  require_relative "snooze_store"
  require_relative "voice"
  require_relative "health"
  require_relative "jobs"
  require_relative "baybox"
require_relative "runner"
require_relative "wipe"
require_relative "stream_render"
require_relative "transcript"
require_relative "markdown"
  warn "[review-queue] #{DB.describe}"
  DB.setup!
end

def env_required(key)
  ENV[key] || abort("missing required env var #{key}")
end

# The shared colour tokens, inlined into the <style> of every page that is not
# the queue. Read once at boot: it used to be a File.read inside the template,
# so every render of every page went to the filesystem for a constant.
PALETTE = File.read(File.expand_path("views/_palette.erb", __dir__)).freeze

# Global defaults: every signed-in user watches the same scope and label.
# Named, because the people page has to say how long "signed in" lasts before
# the registry forgets someone.
# How long someone's queue is kept after their last page load. It was an
# hour, and past it the next visit started from nothing and waited out a
# whole rebuild -- coming back from lunch was a cold start. A day's gap is the
# normal one, and what is kept is a snapshot of a few dozen rows.
REGISTRY_IDLE_TTL = ENV.fetch("RQ_IDLE_TTL", "43200").to_i

REGISTRY = ServiceRegistry.new(
  idle_ttl: REGISTRY_IDLE_TTL,
  # With a database, each person's last queue is kept there, so a deploy or a
  # new sign-in shows it at once instead of waiting out a rebuild.
  store: (REVIEWS_ENABLED ? QueueStore : nil),
  max_users: ENV.fetch("RQ_MAX_USERS", "25").to_i,
  scope: ENV.fetch("RQ_SCOPE", "repo:ubicloud/ubicloud"),
  warn_days: ENV.fetch("RQ_WARN_DAYS", "2").to_i,
  hot_days: ENV.fetch("RQ_HOT_DAYS", "4").to_i,
  stale_days: ENV.fetch("RQ_STALE_DAYS", "7").to_i,
  ttl: ENV.fetch("RQ_CACHE_TTL", "300").to_i,
  # How many pull requests are fetched at once. Each one then fans out again
  # for its own timeline, so the real number of requests in flight is a few
  # times this. Raise it to make a rebuild faster, at the cost of asking
  # GitHub harder -- past a point that earns a secondary rate limit, which
  # GitHub sets at 100 concurrent requests. 10 puts about 40 in flight.
  # Measured against the real queue: 5 took 7.0s, 10 took 3.8-4.3s.
  concurrency: ENV.fetch("RQ_CONCURRENCY", "10").to_i,
  quick_lines: ENV.fetch("RQ_QUICK_LINES", "50").to_i,
  lines_per_min: ENV.fetch("RQ_LINES_PER_MIN", "20").to_i,
  # How many of your merged pull requests the Merged tab lists. Each one costs
  # a single extra call, for its size. The list itself is one search.
  merged_limit: ENV.fetch("RQ_MERGED_LIMIT", "10").to_i
)

SNOOZE_SECONDS = ENV.fetch("RQ_SNOOZE_DAYS", "7").to_i * 86_400

# The repositories this dashboard watches, read out of RQ_SCOPE so the baybox
# page can name them when it asks for a token that must read them. Naming the
# wrong repository is worse than naming none, so an org-wide or unparseable
# scope yields nothing and the page says "the repositories you review".
SCOPE_REPOS = ENV.fetch("RQ_SCOPE", "repo:ubicloud/ubicloud")
  .scan(%r{repo:([\w.\-]+/[\w.\-]+)}i).flatten.freeze

# Live log limits. Puma serves on RQ_PUMA_THREADS threads and a stream occupies
# one for its whole life, so this must leave enough to serve pages. A stream
# ends itself after RQ_STREAM_SECONDS; the browser's EventSource reconnects on
# its own, which also frees the slot for anyone who was refused.
MAX_STREAMS = ENV.fetch("RQ_MAX_STREAMS", "6").to_i
STREAM_SECONDS = ENV.fetch("RQ_STREAM_SECONDS", "110").to_i
STREAMS = {n: 0, lock: Mutex.new}

def stream_slot
  STREAMS[:lock].synchronize do
    return false if STREAMS[:n] >= MAX_STREAMS
    STREAMS[:n] += 1
  end
  true
end

def release_stream_slot
  STREAMS[:lock].synchronize { STREAMS[:n] -= 1 if STREAMS[:n].positive? }
end

# How recently signed in a user has to be for the page to stop trying to fix a
# 401 by signing them in again. Long enough to cover the redirect back from
# GitHub, short enough that a genuinely expired token still refreshes itself.
REAUTH_GRACE = ENV.fetch("RQ_REAUTH_GRACE", "30").to_i

# Only a hint in the settings box. It is deliberately NOT applied as a default:
# a shared default is what made every user inherit one person's topic feed.
SUGGESTED_LABEL = ENV.fetch("RQ_LABEL", "")

# Fails closed: with no allowlist nobody gets in, rather than everybody.
# Required at boot alongside the other secrets. It was not, so a fresh deploy
# booted green and then 500'd on every page that touches a stored key.
env_required("RQ_ENCRYPTION_KEY") if REVIEWS_ENABLED

ALLOWED_LOGINS = env_required("RQ_ALLOWED_LOGINS")
  .split(",").map { |s| s.strip.downcase }.reject(&:empty?).freeze
abort("RQ_ALLOWED_LOGINS is empty") if ALLOWED_LOGINS.empty?

BASE_URL = env_required("RQ_BASE_URL").chomp("/")

OAUTH = GitHubOAuth.new(
  client_id: env_required("RQ_GITHUB_CLIENT_ID"),
  client_secret: env_required("RQ_GITHUB_CLIENT_SECRET"),
  redirect_uri: BASE_URL + "/auth/callback"
)

# Earlier names of this app, forwarded to RQ_BASE_URL so old links and
# bookmarks keep working. Only a forward: a GitHub OAuth app has one callback
# URL, so signing in can happen on one name alone. Named one by one, rather
# than "any host but the main one", because the health check reaches the app
# by the container's own address. The main name is never on the list, so a
# slip in the config cannot loop.
REDIRECT_HOSTS = (ENV.fetch("RQ_REDIRECT_HOSTS", "").split(",").map { |h| h.strip.downcase }.reject(&:empty?) -
                  [URI(BASE_URL).host.to_s.downcase]).freeze

class ReviewQueue < Roda
  plugin :render, engine: "erb", views: File.expand_path("views", __dir__), escape: true
  plugin :sessions, secret: env_required("RQ_SESSION_SECRET"), key: "_review_queue",
    cookie_options: {same_site: :lax, http_only: true, secure: ENV["RQ_INSECURE_COOKIES"] != "1"}
  # Default is :raise, which would surface a stack trace on a stale form.
  plugin :route_csrf, csrf_failure: :empty_403
  # For the live log. A streaming response holds its Puma thread for as long as
  # it runs, so /sessions/stream bounds both how many may run at once and how
  # long each one lives.
  plugin :streaming
  # Defence in depth: an unhandled exception should not reach a user as a bare
  # 500 with nothing to act on, and should leave something in the log.
  plugin :error_handler do |e|
    warn "[review-queue] #{e.class}: #{e.message}"
    warn e.backtrace.take(8).join("\n") if e.backtrace

    # A session that will not fit in its cookie locks a person out completely:
    # the queue rewrites the session on every load, so every load fails, the
    # cookie never changes, and the only way back is clearing cookies -- which
    # the site cannot ask for and which costs them their snooze list anyway.
    #
    # So shed the parts that are allowed to be lost and carry on. The sign-in
    # is kept; the snooze list and any pending message are not worth a lockout.
    if defined?(Roda::RodaPlugins::Sessions::CookieTooLarge) &&
       e.is_a?(Roda::RodaPlugins::Sessions::CookieTooLarge)
      session.delete("snoozed")
      %w[sessions_error sessions_notice baybox_error baybox_notice review_error e2e_notice e2e_error e2e_run
         draft_notice draft_error]
        .each { |k| session.delete(k) }
      # The handler gets the exception, not the routing block's r.
      response.status = 302
      response["Location"] = "/"
      next ""
    end

    response.status = 500
    if request.path.start_with?("/sessions/tail")
      response["Content-Type"] = "application/json"
      '{"error":"server error"}'
    else
      response["Content-Type"] = "text/html; charset=utf-8"
      "<p style=\"font:14px system-ui;padding:24px\">Something went wrong: " \
        "#{Rack::Utils.escape_html(e.class.to_s)}. It is in the server log. " \
        "<a href=\"/sessions\">Back to sessions</a></p>"
    end
  end
  plugin :default_headers,
    "Content-Type" => "text/html; charset=utf-8",
    "X-Frame-Options" => "DENY",
    "X-Content-Type-Options" => "nosniff",
    "Referrer-Policy" => "no-referrer"

  # An id from a form goes into a bigint column. Anything that is not a positive
  # integer must never reach the database: "" and "abc" both raise
  # PG::InvalidTextRepresentation, which surfaced as a bare 500.
  def param_id(value)
    v = value.to_s.strip
    v.match?(/\A[0-9]{1,18}\z/) && v.to_i.positive? ? v.to_i : nil
  end

  # A message shown once, on the next page. It lives in the session, which is a
  # 4 KB cookie carrying the sign-in, the watch label and the snooze list too,
  # so a flash is bounded here rather than at each call site. One long one was
  # enough to make the cookie unwritable, and a user who hit that could not use
  # the site at all until they cleared their cookies -- which is not something
  # the site can ask for, and it loses their snooze list on the way.
  FLASH_MAX = 200

  # No message means no banner. to_s turned a nil "nothing went wrong" into "",
  # and "" is truthy, so every page's `if error` drew an empty red box -- on
  # every successful save of the baybox form, which reads as the save failing.
  def flash!(key, message)
    text = message.to_s.strip.gsub(/\s+/, " ")
    return session.delete(key) if text.empty?
    session[key] = text.length > FLASH_MAX ? "#{text[0, FLASH_MAX - 1]}…" : text
  end

  # Puts a finished job back to work on a follow-up: a question from the box
  # under a card, or a review from the changes page. nil when it started,
  # otherwise why not, in words for the page.
  def start_followup(job, box, prompt)
    return "that session is still working; wait for it to finish" unless %w[done failed].include?(job["state"])
    # Reopen FIRST. reopen re-enters review_jobs_live_idx, so it can lose to
    # another live job for the same pull request; firing the ask before knowing
    # that left the box answering into a row that was never reopened, and
    # raised a 500 on the way out.
    reopened = begin
      Jobs.reopen(job["id"], current_login)
    rescue PG::UniqueViolation
      nil
    end
    return "another session is already running for that pull request; wait for it to finish" if reopened.nil?
    # A review answers in the person's voice as it is now, not as it was when
    # the review began. Best effort: a follow-up is never held up by it.
    if job["kind"] != "work"
      begin
        Runner.run(box, "voice #{job["box_name"]}", stdin: Voice.compose(job["login"]).to_s)
      rescue StandardError => e
        warn "[review-queue] could not refresh the voice in #{job["box_name"]}: #{e.class}: #{e.message}"
      end
    end
    # The text goes over stdin, so it is never part of a command line.
    res = Runner.run(box, "ask #{job["box_name"]}", stdin: prompt)
    if res[:ok]
      # Only now can the worker trust what it reads about this box.
      Jobs.started(job["id"])
      nil
    else
      detail = (res[:error] || res[:output]).to_s.strip
      Jobs.finish(job["id"], "failed", error: "could not ask: #{detail[0, 400]}")
      "could not ask: #{detail[0, 400]}"
    end
  end

  # The label you watch. Kept against your login when there is a database, so
  # it survives cleared cookies and follows you to another browser. It used to
  # live in the session cookie alone, where clearing cookies -- which a bug here
  # once made necessary -- turned it off without a word.
  #
  # Without a database it stays in the cookie, as it always did.
  def watch_label
    return QueueService.clean_label(session["label"]) unless REVIEWS_ENABLED
    row = DB.row("SELECT watch_label FROM user_settings WHERE login = $1", [current_login])
    return row["watch_label"].to_s if row
    # A label chosen before this existed is still in the cookie. Adopt it once.
    legacy = QueueService.clean_label(session.delete("label"))
    save_watch_label(legacy) unless legacy.empty?
    legacy
  end

  # The snooze list: against the login when there is a database, so the
  # morning preparation can leave snoozed pull requests out and the list
  # follows you between browsers; in the cookie when there is not. A list
  # made before this is still in the cookie, and is adopted once.
  def snooze_list
    return session["snoozed"].to_h unless REVIEWS_ENABLED
    saved = SnoozeStore.load(current_login)
    return saved if saved
    legacy = session.delete("snoozed").to_h
    SnoozeStore.save(current_login, legacy)
    legacy
  end

  # Writes the list back, and only when it changed: the queue sweeps it on
  # every load, and most loads change nothing.
  def save_snooze_list(list, before = nil)
    return session["snoozed"] = list unless REVIEWS_ENABLED
    SnoozeStore.save(current_login, list) unless list == before
  end

  def save_watch_label(value)
    label = QueueService.clean_label(value)
    if REVIEWS_ENABLED
      DB.exec(<<~SQL, [current_login, label])
        INSERT INTO user_settings (login, watch_label) VALUES ($1, $2)
        ON CONFLICT (login) DO UPDATE SET watch_label = EXCLUDED.watch_label, updated_at = now()
      SQL
      session.delete("label")
    else
      session["label"] = label
    end
    label
  end

  # The first part of the branches made for you for E2E: yours if you set
  # one, else the first word of your GitHub name -- asked of GitHub only then.
  def branch_prefix
    saved = DB.row("SELECT branch_prefix FROM user_settings WHERE login = $1", [current_login])
    saved = saved && saved["branch_prefix"].to_s
    return saved unless saved.nil? || saved.empty?
    E2E.prefix(GitHubClient.new(current_token).get("/user"))
  end

  # The part of a run's output that says what happened.
  def last_line(detail)
    detail.to_s.lines.map(&:strip).reject(&:empty?).last.to_s
  end

  def current_login = session["login"]

  def current_token = session["token"]

  def allowed?(login) = ALLOWED_LOGINS.include?(login.to_s.downcase)

  # How full the drop in the logo is on pages other than the queue: what the
  # queue last showed, in whole percent; nil, the mark as drawn, before it has.
  def last_fill = (v = session["fill"]).is_a?(Integer) ? v.clamp(0, 100) : nil

  def human_size(n)
    if n < 1024 then "#{n} bytes"
    elsif n < 1_048_576 then "#{(n / 1024.0).round} KB"
    else "#{(n / 1_048_576.0).round(1)} MB"
    end
  end

  route do |r|
    if REDIRECT_HOSTS.include?(r.host.to_s.downcase)
      # 308 for anything but a read, so a browser does not turn a form's POST
      # into a GET on the way.
      next r.redirect(BASE_URL + r.fullpath, r.get? || r.head? ? 301 : 308)
    end

    r.get "healthz" do
      response["Content-Type"] = "text/plain"
      "ok"
    end

    # Every page asks for it, the sign-in page too, so it is served before
    # anything asks who you are. ?fill= is how full the drop is; the page
    # names it, so the answer depends on the address alone and caches.
    r.get "favicon.svg" do
      response["Content-Type"] = "image/svg+xml"
      response["Cache-Control"] = "public, max-age=86400"
      pct = Integer(r.params["fill"].to_s, 10, exception: false)
      Logo.favicon(pct&.clamp(0, 100))
    end

    r.get "logo.png" do
      response["Content-Type"] = "image/png"
      response["Cache-Control"] = "public, max-age=86400"
      Logo::PNG
    end

    r.on "auth" do
      # One-shot nonce tying the callback to the browser that started the flow.
      r.get "start" do
        state = SecureRandom.urlsafe_base64(24)
        session["oauth_state"] = state
        r.redirect OAUTH.authorize_url(state)
      end

      r.get "callback" do
        expected = session.delete("oauth_state")
        code = r.params["code"].to_s
        if expected.nil? || expected.empty? || !r.params["state"].to_s.eql?(expected)
          next view("login", locals: {error: "Sign-in expired or was tampered with. Try again."},
            layout: false)
        end
        next r.redirect "/login" if code.empty?

        begin
          token = OAUTH.exchange(code)
          login = GitHubClient.new(token).get("/user").fetch("login")
        rescue StandardError => e
          next view("login", locals: {error: "GitHub sign-in failed: #{e.message}"}, layout: false)
        end

        unless allowed?(login)
          next view("login", locals: {error: "@#{login} is not on this dashboard's allowlist."},
            layout: false)
        end

        # Clear first. Without this, switching GitHub accounts -- or a second
        # person on a shared browser -- inherits the previous user's watch
        # label and snooze list, which is the same inheritance bug the watch
        # label was moved per-user to fix. It also rotates the session across
        # an authentication boundary.
        #
        # Signing in again as the SAME person is not that boundary, though.
        # The watch label and the snooze list live only in the session, so
        # clearing them on a token refresh would quietly throw away everything
        # the user had put out of sight. Carry them over, and only them.
        same_user = current_login == login
        carried = same_user ? session.to_hash.slice("label", "snoozed") : {}
        REGISTRY.forget(login)
        session.clear
        carried.each { |k, v| session[k] = v }
        session["login"] = login
        session["token"] = token
        # When this stamp is recent, the page will not send the user back here:
        # a token minted seconds ago that is already refused is not something
        # another round trip fixes.
        session["authed_at"] = Time.now.to_i
        r.redirect "/"
      end
    end

    r.get "login" do
      # Both, and for the same reason the queue below wants both: a session
      # holding a login without a token is not signed in, it is half way
      # through signing in. Bouncing it to the queue, which bounces it back
      # here for the missing token, is a loop the browser gives up on --
      # ERR_TOO_MANY_REDIRECTS, and no way out but deleting cookies.
      #
      # The re-sign-in path makes exactly that state: it drops a dead token on
      # the way to GitHub, so any round trip that does not finish lands here.
      next r.redirect "/" if current_login && current_token
      view("login", locals: {error: nil}, layout: false)
    end

    r.post "logout" do
      check_csrf!
      REGISTRY.forget(current_login) if current_login
      session.clear
      r.redirect "/login"
    end

    # The allowlist is checked at sign-in, and again here. A session outlives
    # removal from the list, and until the queue was saved it was a working
    # token that stopped a removed person seeing anything, because every page
    # needed GitHub. A saved queue is shown before GitHub is asked anything,
    # so the list has to be the gate itself.
    if current_login && !allowed?(current_login)
      REGISTRY.forget(current_login)
      session.clear
      next r.redirect "/login"
    end

    next r.redirect "/login" unless current_login && current_token

    service = REGISTRY.for(current_login, current_token, label: watch_label)

    r.post "refresh" do
      check_csrf!
      service.snapshot(force: true)
      r.redirect "/?#{r.query_string}"
    end

    # Who is using this dashboard.
    #
    # Two different questions, and the page keeps them apart because only one
    # of them has a reliable answer. The registry knows who has loaded the
    # queue recently, in this one web process, since it last restarted -- that
    # is a real answer to "signed in now" and a poor one to anything else. The
    # database knows who has ever registered a box or run a review, which
    # survives a deploy.
    r.get "users" do
      people = ALLOWED_LOGINS.to_h { |l| [l, {login: l}] }

      REGISTRY.active.each do |u|
        entry = people[u[:login].downcase] ||= {login: u[:login]}
        entry.merge!(u.slice(:label, :idle_for, :signed_in_for), signed_in: true)
      end

      if REVIEWS_ENABLED
        DB.rows(<<~SQL).each do |row|
          SELECT b.login,
                 b.host,
                 b.last_ok_at,
                 (b.claude_token_enc IS NOT NULL) AS has_claude,
                 (SELECT count(*) FROM review_jobs j WHERE j.login = b.login) AS reviews,
                 (SELECT max(created_at) FROM review_jobs j WHERE j.login = b.login) AS last_review
          FROM bayboxes b
        SQL
          entry = people[row["login"].to_s.downcase] ||= {login: row["login"]}
          # The type map hands back real booleans and Integers, so no parsing.
          entry.merge!(baybox: row["host"], reviews: row["reviews"].to_i,
                       last_review: row["last_review"], has_claude: row["has_claude"],
                       last_ok_at: row["last_ok_at"])
        end
      end

      # Signed in first, then whoever has run the most reviews. Someone on the
      # allowlist who has never appeared is still listed: an empty row is the
      # useful part of the answer when you are wondering who has not started.
      ordered = people.values.sort_by { |u| [u[:signed_in] ? 0 : 1, -u[:reviews].to_i, u[:login].to_s] }
      view("users", locals: {people: ordered, login: current_login,
                             idle_ttl: REGISTRY_IDLE_TTL, reviews_enabled: REVIEWS_ENABLED},
        layout: false)
    end

    r.on "baybox" do
      next r.redirect "/" unless REVIEWS_ENABLED

      current = -> { DB.row("SELECT * FROM bayboxes WHERE login = $1", [current_login]) }

      # A blank box means keep what is stored, "-" means clear it. The page
      # never shows a token back, so blank cannot mean "set it to empty".
      token_update = lambda do |typed, row, column|
        v = typed.to_s.strip
        next row && row[column] if v.empty?
        next nil if v == "-"
        Crypto.encrypt(v)
      end

      r.post "save" do
        check_csrf!
        error = nil
        begin
          t = BayBox.check_target!(host: r.params["host"], ssh_user: r.params["ssh_user"],
                                   port: r.params["port"].to_s.empty? ? 22 : r.params["port"])
          skills = BayBox.check_skills_repo!(r.params["skills_repo"])
          repo_path = BayBox.check_repo_path!(r.params["repo_path"])
          # A blank field means "leave what is stored". Otherwise a user who
          # only wants to change the host would have to retype both tokens,
          # and the page never shows them back.
          stored = current.call
          claude = token_update.call(r.params["claude_token"], stored, "claude_token_enc")
          github = token_update.call(r.params["github_token"], stored, "github_token_enc")
          writer = token_update.call(r.params["github_write_token"], stored, "github_write_token_enc")
          if (row = current.call)
            # Keep the existing keypair: changing the address must not force the
            # user to reinstall the key.
            DB.exec(<<~SQL, [t[:host], t[:ssh_user], t[:port], skills, repo_path, claude, github, writer, row["id"]])
              UPDATE bayboxes SET host=$1, ssh_user=$2, port=$3, skills_repo=$4,
                                   repo_path=$5, claude_token_enc=$6, github_token_enc=$7,
                                   github_write_token_enc=$8
              WHERE id=$9
            SQL
            # A token saved is a token to look at again now, not in six hours:
            # the warning about the old one should not outlive it.
            # A new Claude token is untried, not refused.
            if claude != row["claude_token_enc"]
              DB.exec("UPDATE bayboxes SET claude_token_state = NULL, claude_token_error = NULL WHERE id = $1", [row["id"]])
            end
            if github != row["github_token_enc"] || writer != row["github_write_token_enc"]
              DB.exec(<<~SQL, [row["id"]])
                UPDATE bayboxes SET health_checked_at = NULL, read_token_state = NULL, read_token_expires_at = NULL,
                                    write_token_state = NULL, write_token_expires_at = NULL
                WHERE id = $1
              SQL
            end
          else
            priv, pub = BayBox.generate_keypair(comment: "review-queue:#{current_login}")
            # The array is built first: a heredoc body starts on the next line,
            # so a continuation inside the argument list lands inside the SQL.
            values = [current_login, t[:host], t[:ssh_user], t[:port],
                      Crypto.encrypt(priv), pub, skills, repo_path, claude, github, writer]
            DB.exec(<<~SQL, values)
              INSERT INTO bayboxes (login, host, ssh_user, port, private_key_enc, public_key,
                                     skills_repo, repo_path, claude_token_enc, github_token_enc,
                                     github_write_token_enc)
              VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
            SQL
          end
          # The box is where this has to take effect, so tell it now. A box that
          # cannot be reached keeps the stored value: Test connection pushes it
          # again, and so does the next save.
          if (row = current.call)
            res = Runner.run(row, "skills #{skills}")
            if res[:ok]
              session["baybox_notice"] = nil
            else
              flash!("baybox_notice",
                     "saved, but the box did not take the skills repository yet: " \
                     "#{(res[:error] || res[:output])}")
            end
          end
        rescue BayBox::Error => e
          error = e.message
        end
        flash!("baybox_error", error)
        r.redirect "/baybox"
      end

      # Everything a box needs except the key that grants access to do it.
      r.post "prepare" do
        check_csrf!
        if (row = current.call)
          res = Runner.prepare_box(row)
          detail = (res[:output].to_s.empty? ? res[:error].to_s : res[:output]).strip
          # The output goes in the database, not the session. It ran to over a
          # thousand bytes, and the session is a 4 KB cookie that also carries
          # the sign-in, the watch label and the snooze list -- so a full snooze
          # list plus this took the cookie past the limit, Roda refused to write
          # it, and the only way back was clearing cookies.
          #
          # last_error is already printed on this page, so it is the right home
          # for it, and it survives the redirect either way.
          if res[:ok]
            # base_image is recorded only when the box actually has it, because
            # naming an image the machine lacks makes bay look for it on Docker
            # Hub and fail every build.
            DB.exec("UPDATE bayboxes SET last_ok_at = now(), last_error = NULL, base_image = $1 WHERE id = $2",
                    [res[:base_image], row["id"]])
            flash!("baybox_notice", "Prepared the box. #{last_line(detail)}")
          else
            DB.exec("UPDATE bayboxes SET last_error = $1 WHERE id = $2",
                    [detail.length > 4000 ? detail[(detail.length - 4000)..] : detail, row["id"]])
            flash!("baybox_error", "Could not finish preparing the box. #{last_line(detail)}")
          end
        end
        r.redirect "/baybox"
      end

      r.post "test" do
        check_csrf!
        if (row = current.call)
          res = Runner.check(row)
          if res[:ok]
            DB.exec("UPDATE bayboxes SET last_ok_at = now(), last_error = NULL WHERE id = $1", [row["id"]])
            # A reachable box is the moment to make the stored value true again,
            # for a box that was down when it was saved, or was rebuilt since.
            Runner.run(row, "skills #{row["skills_repo"]}")
          else
            detail = (res[:error] || res[:output].to_s)[0, 500]
            DB.exec("UPDATE bayboxes SET last_error = $1 WHERE id = $2", [detail, row["id"]])
          end
        end
        r.redirect "/baybox"
      end

      # A new keypair revokes the old one, which is the point.
      r.post "rotate" do
        check_csrf!
        if (row = current.call)
          priv, pub = BayBox.generate_keypair(comment: "review-queue:#{current_login}")
          DB.exec("UPDATE bayboxes SET private_key_enc=$1, public_key=$2, last_ok_at=NULL, last_error=NULL WHERE id=$3",
                  [Crypto.encrypt(priv), pub, row["id"]])
        end
        r.redirect "/baybox"
      end

      r.post "delete" do
        check_csrf!
        DB.exec("DELETE FROM bayboxes WHERE login = $1", [current_login])
        r.redirect "/baybox"
      end

      # How you write review comments, as the review boxes are given it.
      r.post "voice" do
        check_csrf!
        problem = Voice.save_notes(current_login, r.params["notes"])
        flash!(problem ? "baybox_error" : "baybox_notice", problem || "saved your notes on how you write reviews")
        r.redirect "/baybox#voice"
      end

      r.post "voice/forget" do
        check_csrf!
        Voice.forget(current_login)
        flash!("baybox_notice", "forgot what was learned from your reviews; your own notes are kept")
        r.redirect "/baybox#voice"
      end

      # The worker reads your recent comments once a day; this asks for it now.
      r.post "voice/read" do
        check_csrf!
        DB.exec("UPDATE user_settings SET voice_own_at = NULL WHERE login = $1", [current_login])
        flash!("baybox_notice", "reading your recent review comments; give it a minute")
        r.redirect "/baybox#voice"
      end

      r.post "prereview" do
        check_csrf!
        problem = Prereview.save(current_login, on: r.params["on"] == "1", hour: r.params["hour"],
                                 count: r.params["count"], tz: r.params["tz"])
        flash!(problem ? "baybox_error" : "baybox_notice", problem || "saved your mornings")
        r.redirect "/baybox"
      end

      r.get true do
        box = current.call
        view("baybox", locals: {box: box, login: current_login, scope_repos: SCOPE_REPOS,
                                error: session.delete("baybox_error"),
                                notice: session.delete("baybox_notice"),
                                authorized_line: box && BayBox.authorized_keys_line(box["public_key"]),
                                csrf_save: csrf_tag("/baybox/save"),
                                csrf_test: csrf_tag("/baybox/test"),
                                csrf_prepare: csrf_tag("/baybox/prepare"),
                                csrf_rotate: csrf_tag("/baybox/rotate"),
                                csrf_delete: csrf_tag("/baybox/delete"),
                                csrf_prereview: csrf_tag("/baybox/prereview"),
                                prereview: Prereview.settings(current_login),
                                voice: Voice.compose(current_login), voice_notes: Voice.notes(current_login),
                                voice_counts: Voice.counts(current_login),
                                csrf_voice: csrf_tag("/baybox/voice"), csrf_voice_forget: csrf_tag("/baybox/voice/forget"),
                                csrf_voice_read: csrf_tag("/baybox/voice/read")},
          layout: false)
      end
    end

    r.on "sessions" do
      next r.redirect "/" unless REVIEWS_ENABLED

      # Tears down by box name, so a box the dashboard did not start can be
      # removed too. The name is validated before it is sent.
      r.post "teardown" do
        check_csrf!
        name = r.params["box"].to_s
        if name.empty?
          id = param_id(r.params["id"])
          row = id && DB.row("SELECT box_name FROM review_jobs WHERE login = $1 AND id = $2",
                             [current_login, id])
          name = row ? row["box_name"].to_s : ""
        end
        box = DB.row("SELECT * FROM bayboxes WHERE login = $1", [current_login])

        if name.empty? || box.nil?
          flash!("sessions_error", "no such box, or no baybox registered")
        elsif !name.match?(BayBox::BOX_RE)
          flash!("sessions_error", "bad box name")
        else
          res = Runner.run(box, "teardown #{name}")
          # Whether or not it worked, what we remember about this box's list is
          # no longer trustworthy.
          Runner.forget_box_list(box)
          if res[:ok]
            # Say so. A teardown that works and one that silently does nothing
            # looked identical before.
            Jobs.mark_torn_down(current_login, name)
            flash!("sessions_notice", "tore down #{name}. That pull request can be reviewed again.")
          else
            detail = (res[:error] || res[:output]).to_s.strip
            flash!("sessions_error", "could not tear down #{name}: #{detail[0, 400]}")
          end
        end
        r.redirect "/sessions"
      end

      # Every box at once. Only asked for here: the worker tears them down one
      # a tick (wipe.rb), and this page shows how far it has got.
      r.post "teardown-all" do
        check_csrf!
        if DB.row("SELECT 1 FROM bayboxes WHERE login = $1", [current_login]).nil?
          flash!("sessions_error", "no baybox registered")
        else
          Wipe.request(current_login)
          flash!("sessions_notice", "Tearing down all your boxes, one at a time. This page shows how far it has got.")
        end
        r.redirect "/sessions"
      end

      # Only the boxes whose pull request has merged. Which those are is asked
      # here, with the person's own token, which the worker does not have.
      r.post "teardown-merged" do
        check_csrf!
        box = DB.row("SELECT * FROM bayboxes WHERE login = $1", [current_login])
        if box.nil?
          flash!("sessions_error", "no baybox registered")
        else
          begin
            names = Wipe.merged(current_login, Runner.box_list(box).map(&:first), GitHubClient.new(current_token))
            if names.empty?
              flash!("sessions_notice", "None of your boxes is for a pull request that has merged.")
            else
              Wipe.request(current_login, merged: names)
              flash!("sessions_notice", "Tearing down #{names.size == 1 ? "the one box" : "#{names.size} boxes"} " \
                                        "whose pull #{names.size == 1 ? "request has" : "requests have"} merged, one at a time. " \
                                        "This page shows how far it has got.")
            end
          rescue StandardError => e
            flash!("sessions_error", "could not ask GitHub which pull requests have merged: #{e.message[0, 300]}")
          end
        end
        r.redirect "/sessions"
      end

      # A follow-up question in the box that already ran the review.
      r.post "ask" do
        check_csrf!
        prompt = r.params["prompt"].to_s.strip
        id = param_id(r.params["id"])
        job = id && DB.row("SELECT * FROM review_jobs WHERE login = $1 AND id = $2",
                           [current_login, id])
        box = job && Jobs.baybox(job)

        if prompt.empty?
          flash!("sessions_error", "type a question first")
        elsif prompt.bytesize > 8192
          flash!("sessions_error", "that question is too long (8 KB limit)")
        elsif job.nil? || box.nil?
          flash!("sessions_error", "no such review, or no baybox registered")
        elsif !%w[done failed].include?(job["state"])
          flash!("sessions_error", "wait for the review to finish first")
        elsif (problem = start_followup(job, box, prompt))
          flash!("sessions_error", problem)
        end
        r.redirect "/sessions"
      end

      # The changes page: what a work session built, as a diff to read and
      # comment on, with its commits, its description and the button that
      # opens the pull request. Work sessions only -- a review's diff is the
      # pull request's, and GitHub already shows that.
      # A review as a pending review on GitHub: a page showing what would be
      # drafted, read from the box's .rq/review.json, then -- confirmed -- the
      # draft, made with the write token. Pending: only you see it, until you
      # submit it on GitHub.
      r.on "draft" do
        id = param_id(r.params["id"])
        job = id && DB.row(<<~SQL, [current_login, id])
          SELECT #{Jobs::LIST_COLUMNS} FROM review_jobs WHERE login = $1 AND id = $2 AND kind = 'review'
        SQL
        next r.redirect("/sessions") unless job
        box = Jobs.baybox(job)
        here = "/sessions/draft?id=#{job["id"]}"
        write = box && !box["github_write_token_enc"].to_s.empty? ? box["github_write_token_enc"] : nil
        # Fresh each time: a follow-up may have rewritten the file.
        read_plan = lambda do |gh|
          next {error: "this review's box has been torn down, and its findings with it"} if job["torn_down_at"]
          next {error: "no baybox registered"} unless box
          seen = Runner.run(box, "findings #{job["box_name"]}")
          next {error: "could not read the box: #{(seen[:error] || seen[:output]).to_s.strip[0, 200]}"} unless seen[:ok]
          next {missing: true} if seen[:json].nil?
          GitHubDraft.plan(gh, job["repo"], job["pr_number"].to_i, commit: seen[:head],
                           findings: GitHubDraft.parse(seen[:json]), login: current_login)
        rescue StandardError => e
          {error: "could not read ##{job["pr_number"]} from GitHub: #{e.message[0, 200]}"}
        end

        writer = -> { write && GitHubClient.new(Crypto.decrypt(write)) }
        # The pending review drafted from this page, if one was: the only kind
        # this page will discard.
        drafted_id = begin
          job["draft_url"] && JSON.parse(DB.row("SELECT draft_json FROM review_jobs WHERE id = $1", [job["id"]])["draft_json"].to_s)["review_id"]
        rescue JSON::ParserError
          nil
        end
        pr = job["pr_number"].to_i

        # Submits the pending review already on GitHub -- drafted here, or begun
        # there -- with a verdict and the summary as the page holds it.
        r.post "submit" do
          check_csrf!
          review_id = Integer(r.params["review"].to_s, 10, exception: false)
          res = if write.nil? then {error: "add a write token on the Baybox page first"}
                elsif review_id.nil? then {error: "no pending review to submit"}
                else GitHubDraft.submit_pending(writer.call, job["repo"], pr, review_id,
                                                event: r.params["event"].to_s, body: r.params["summary"].to_s)
                end
          if res[:ok]
            DB.exec("UPDATE review_jobs SET draft_url = $1 WHERE id = $2 AND login = $3",
                    [res[:url].to_s.empty? ? job["draft_url"] : res[:url], job["id"], current_login])
            flash!("draft_notice", "posted your review on ##{pr} as #{GitHubDraft::EVENTS[res[:event]]}")
          else
            flash!("draft_error", res[:error])
          end
          r.redirect here
        end

        # Throws away the pending review drafted from this page, to post afresh.
        r.post "discard" do
          check_csrf!
          review_id = Integer(r.params["review"].to_s, 10, exception: false)
          res = if write.nil? then {error: "add a write token on the Baybox page first"}
                elsif review_id.nil? || review_id != drafted_id then {error: "only a review drafted from this page is discarded here"}
                else GitHubDraft.discard_pending(writer.call, job["repo"], pr, review_id)
                end
          if res[:ok]
            DB.exec("UPDATE review_jobs SET draft_url = NULL, draft_json = NULL WHERE id = $1 AND login = $2", [job["id"], current_login])
            flash!("draft_notice", "discarded the pending review on GitHub")
          else
            flash!("draft_error", res[:error])
          end
          r.redirect here
        end

        # A review from before the box wrote its findings down: ask it to.
        r.post "ask" do
          check_csrf!
          prompt = "Write your findings from this review to .rq/review.json, as section 6 of your " \
                   "instructions in .rq/review-prompt.md describes. Read that section first. Reply with " \
                   "how many comments you wrote."
          problem = box ? start_followup(job, box, prompt) : "no baybox registered"
          flash!(problem ? "draft_error" : "draft_notice",
                 problem || "asked the box to write its findings down; this page is ready when it has answered")
          r.redirect here
        end

        r.is do
          r.get do
            plan = %w[done failed].include?(job["state"]) ? read_plan.call(GitHubClient.new(current_token)) : {running: true}
            view("draft", locals: {job: job, plan: plan, can_write: !write.nil?, drafted_id: drafted_id,
                                   notice: session.delete("draft_notice"), error: session.delete("draft_error"),
                                   csrf: csrf_tag("/sessions/draft"), csrf_ask: csrf_tag("/sessions/draft/ask"),
                                   csrf_submit: csrf_tag("/sessions/draft/submit"),
                                   csrf_discard: csrf_tag("/sessions/draft/discard"),
                                   login: current_login},
              layout: false)
          end

          r.post do
            check_csrf!
            res = if write.nil?
              {error: "add a write token on the Baybox page first"}
            elsif !%w[done failed].include?(job["state"])
              {error: "the box is still working on this review; wait for it to finish"}
            else
              begin
                gh = GitHubClient.new(Crypto.decrypt(write))
                plan = read_plan.call(gh)
                if plan[:missing]
                  {error: "the box has not written its findings down yet"}
                elsif plan[:digest] && plan[:digest] != r.params["digest"].to_s
                  {error: "the box's findings changed since this page loaded; look again first"}
                else
                  # The page's ticks and the page's words: what is not ticked
                  # is not sent, and what was edited is sent as edited.
                  kept = GitHubDraft.keep(plan, r.params["keep"], bodies: r.params["body"],
                                          summary: r.params["summary"])
                  # A verdict posts it; none leaves it pending on GitHub.
                  event = r.params["event"].to_s
                  made = GitHubDraft.create(gh, kept, event: event.empty? ? nil : event).merge(dropped: kept[:dropped].to_i)
                  # Kept, so what you submit can be set against it and learned
                  # from: what the box wrote -- the summary, each line comment,
                  # the unticked -- with your edits on the page as the first
                  # rewrite of it.
                  if made[:ok] && made[:id]
                    Voice.record_draft(job["id"], review_id: made[:id], at: Time.now,
                                       summary: GitHubDraft.body(GitHubDraft.original(kept)).strip,
                                       sent: kept[:placed], unticked: kept[:unticked])
                  end
                  made
                end
              rescue StandardError => e
                {error: "could not reach GitHub: #{e.message[0, 200]}"}
              end
            end
            if res[:ok]
              DB.exec("UPDATE review_jobs SET draft_url = $1 WHERE id = $2 AND login = $3", [res[:url], job["id"], current_login])
              left = res[:dropped].to_i.positive? ? ", leaving out the #{res[:dropped]} you unticked" : ""
              lines = "#{res[:comments]} line comment#{res[:comments] == 1 ? "" : "s"}#{left}"
              flash!("draft_notice", res[:event] ? "posted your review on ##{pr} as #{GitHubDraft::EVENTS[res[:event]]}, with #{lines}"
                                                 : "left a pending review on ##{pr} with #{lines}: finish it on GitHub, or submit it here")
            else
              flash!("draft_error", res[:error])
            end
            r.redirect here
          end
        end
      end

      r.get "changes" do
        id = param_id(r.params["id"])
        job = id && DB.row(<<~SQL, [current_login, id])
          SELECT #{Jobs::LIST_COLUMNS} FROM review_jobs WHERE login = $1 AND id = $2 AND kind = 'work'
        SQL
        next r.redirect("/sessions") unless job
        diff = Jobs.diff(current_login, job["id"])
        # A session from before diffs were recorded: ask the box once, and keep
        # the answer, so the next load does not.
        if diff.nil? && job["state"] == "done" && job["torn_down_at"].nil? && (box = Jobs.baybox(job))
          seen = Runner.run(box, "inspect #{job["box_name"]}")
          if seen[:ok]
            Jobs.set_summary(job["id"], seen[:output])
            Jobs.set_diff(job["id"], seen[:diff])
            diff = seen[:diff] && JSON.parse(JSON.generate(seen[:diff]), symbolize_names: true)
            job["summary"] = seen[:output]
          end
        end
        baybox = DB.row("SELECT * FROM bayboxes WHERE login = $1", [current_login])
        view("changes", locals: {job: job, diff: diff, baybox: baybox, login: current_login,
                                 error: session.delete("sessions_error"),
                                 notice: session.delete("sessions_notice"),
                                 csrf_publish: csrf_tag("/sessions/publish"),
                                 csrf_refresh: csrf_tag("/sessions/changes/refresh"),
                                 review_token: csrf_token("/sessions/review-send")},
          layout: false)
      end

      # Reads the branch from the box again -- after work done in it by hand,
      # say. Everything else records it when a run stops.
      r.post "changes/refresh" do
        check_csrf!
        id = param_id(r.params["id"])
        job = id && DB.row("SELECT * FROM review_jobs WHERE login = $1 AND id = $2 AND kind = 'work'",
                           [current_login, id])
        box = job && Jobs.baybox(job)
        if job.nil? || box.nil?
          flash!("sessions_error", "no such session, or no baybox registered")
          next r.redirect "/sessions"
        end
        seen = Runner.run(box, "inspect #{job["box_name"]}")
        if seen[:ok]
          Jobs.set_summary(job["id"], seen[:output])
          Jobs.set_diff(job["id"], seen[:diff])
          flash!("sessions_notice", "read the branch again from the box")
        else
          flash!("sessions_error", "could not read the branch: #{(seen[:error] || seen[:output]).to_s.strip[0, 300]}")
        end
        r.redirect "/sessions/changes?id=#{job["id"]}"
      end

      # A review from the changes page, sent to the box as one follow-up. The
      # page posts it with fetch and gets JSON back, so a refused send leaves
      # the comments where they were instead of navigating away from them.
      r.post "review-send" do
        check_csrf!
        response["Content-Type"] = "application/json"
        id = param_id(r.params["id"])
        job = id && DB.row("SELECT * FROM review_jobs WHERE login = $1 AND id = $2 AND kind = 'work'",
                           [current_login, id])
        box = job && Jobs.baybox(job)
        next JSON.generate(ok: false, error: "no such session, or no baybox registered") if job.nil? || box.nil?
        comments = begin
          JSON.parse(r.params["comments"].to_s)
        rescue JSON::ParserError
          nil
        end
        # The commit the page showed, quoted to the box as what was reviewed --
        # so a commit id, and nothing else.
        head = r.params["head"].to_s[/\A\h{7,40}\z/].to_s
        prompt = ReviewNote.compose(Jobs.diff(current_login, job["id"]), comments, r.params["overall"].to_s, head: head)
        next JSON.generate(ok: false, error: prompt[:error]) if prompt[:error]
        problem = start_followup(job, box, prompt[:text])
        next JSON.generate(ok: false, error: problem) if problem
        flash!("sessions_notice", "sent your review: #{prompt[:count]} comment#{prompt[:count] == 1 ? "" : "s"}")
        JSON.generate(ok: true, to: "/sessions#job-#{job["id"]}")
      end

      # Deletes the record and its review text. Only offered once the box is
      # gone, so nothing live can be forgotten by accident.
      r.post "forget" do
        check_csrf!
        if (id = param_id(r.params["id"]))
          DB.exec(<<~SQL, [current_login, id])
            DELETE FROM review_jobs
            WHERE login = $1 AND id = $2 AND torn_down_at IS NOT NULL
          SQL
        end
        r.redirect "/sessions"
      end

      # The whole torn-down list at once. Kept: a review whose draft is still
      # pending on GitHub, since what you change in it before submitting is
      # learned from (Voice.tick) and that needs the record.
      r.post "forget-all" do
        check_csrf!
        gone = DB.rows(<<~SQL, [current_login, Voice::WATCH_DAYS]).size
          DELETE FROM review_jobs
          WHERE login = $1 AND torn_down_at IS NOT NULL
            AND NOT (draft_json IS NOT NULL AND learned_at IS NULL
                     AND (draft_json::jsonb ->> 'at')::timestamptz > now() - $2::int * interval '1 day')
          RETURNING id
        SQL
        kept = DB.row("SELECT count(*) AS n FROM review_jobs WHERE login = $1 AND torn_down_at IS NOT NULL",
                      [current_login])["n"].to_i
        flash!("sessions_notice", "Forgot #{gone} torn-down #{gone == 1 ? "review" : "reviews"}." +
          (kept.zero? ? "" : " Kept #{kept}: #{kept == 1 ? "its draft is" : "their drafts are"} still pending on GitHub, " \
                             "and what you change before submitting is learned from."))
        r.redirect "/sessions"
      end

      # Pushes an issue's branch and opens a draft pull request from it.
      #
      # Only from here, and only on a press: this is the one thing the app does
      # that other people see, and a branch pushed to the repository runs its
      # CI with its secrets. The card this is pressed on shows what the branch
      # holds, and Runner.publish looks again before it pushes, because a
      # follow-up may have changed it since the page was drawn.
      r.post "publish" do
        check_csrf!
        id = param_id(r.params["id"])
        job = id && DB.row("SELECT * FROM review_jobs WHERE login = $1 AND id = $2", [current_login, id])
        box = job && Jobs.baybox(job)

        if job.nil? || box.nil?
          flash!("sessions_error", "no such session, or no baybox registered")
        elsif job["kind"] != "work"
          flash!("sessions_error", "only work on an issue can open a pull request")
        elsif job["state"] != "done"
          flash!("sessions_error", "wait for the work to finish first")
        elsif job["torn_down_at"]
          flash!("sessions_error", "that box has been torn down")
        elsif job["branch"].to_s.empty?
          flash!("sessions_error", "this session has no branch recorded")
        else
          res = Runner.run(box, "publish #{job["repo"]} #{job["pr_number"]} #{job["box_name"]} #{job["branch"]}",
                           timeout: 300)
          Jobs.set_summary(job["id"], JSON.generate(res[:summary])) if res[:summary]
          if res[:ok]
            Jobs.set_pr(current_login, job["id"], res[:pr_url])
            left = Array(res[:left_out])
            note = left.empty? ? "" : " Not included, because uncommitted: #{left.first(3).join(", ")}" \
                                      "#{left.size > 3 ? " and #{left.size - 3} more" : ""}."
            flash!("sessions_notice", (res[:updated] ? "pushed the branch; #{res[:pr_url]} is up to date."
                                                     : "opened a draft pull request: #{res[:pr_url]}") + note)
          else
            flash!("sessions_error", (res[:error] || res[:output]).to_s.strip[0, 500])
          end
        end
        r.redirect "/sessions"
      end

      r.post "cancel" do
        check_csrf!
        if (id = param_id(r.params["id"]))
          Jobs.cancel(login: current_login, id: id)
        end
        r.redirect "/sessions"
      end

      # Byte-offset tail. Returns only what is new, so a browser can follow a
      # running review with short requests instead of holding a thread open for
      # the five minutes a box takes.
      #
      # The slice is taken in Postgres rather than here. This runs every two
      # seconds for as long as a review is open in a browser, and a review is
      # capped at 200 KB, so selecting the column and cutting it in Ruby shipped
      # the whole log across the network on every poll -- usually to answer
      # "nothing new yet".
      # The live log, streamed.
      #
      # bay runs here now, so a review writes its output to a file on this host.
      # The page reads that file as it grows, instead of waiting for the worker
      # to notice (up to 3s) and then the browser to poll (2s). Text arrives as
      # claude writes it.
      #
      # Bounded on both axes: MAX_STREAMS at once, and each ends after
      # STREAM_SECONDS. EventSource reconnects on its own, so an ending stream
      # is invisible to the reader and a refused browser simply retries.
      r.get "stream" do
        id = param_id(r.params["id"])
        job = id && DB.row("SELECT box_name FROM review_jobs WHERE login = $1 AND id = $2",
                           [current_login, id])
        # 204 means "not available": the client falls back to polling rather
        # than retrying a stream that will never exist. The body must be a
        # string -- returning the status number makes Roda answer 500.
        nothing = lambda do |code|
          response.status = code
          ""
        end
        next nothing.call(204) unless job && Runner.respond_to?(:log_path)
        path = Runner.log_path(current_login, job["box_name"])
        next nothing.call(204) unless path
        # 503 means "busy, try again": every stream slot is taken.
        next nothing.call(503) unless stream_slot

        response["Content-Type"] = "text/event-stream"
        response["Cache-Control"] = "no-store"
        # nginx buffers a proxied response by default, which would hold every
        # line back until the stream ended -- the opposite of the point.
        response["X-Accel-Buffering"] = "no"
        # "end": from where the log is now. The page holds the rendered text,
        # and has no idea how far into the raw log that reaches.
        from_end = r.params["offset"] == "end"
        offset = r.params["offset"].to_s.to_i
        offset = 0 if offset.negative?
        box_name = job["box_name"]
        login = current_login

        stream(loop: false) do |out|
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STREAM_SECONDS
          # The log holds claude's raw events, one JSON object per line. The
          # cursor renders whole lines and keeps a partial one, because the
          # file is read wherever it happens to have got to.
          cursor = StreamRender::Cursor.new
          begin
            File.open(path, "rb") do |f|
              # An offset past the end means the log was replaced by a shorter
              # one, so send it whole rather than sending nothing for ever.
              offset = 0 if offset > f.size
              # From the end, but from the start of the line being written:
              # the cursor renders whole lines, and half a JSON event is noise.
              offset = StreamRender.line_start(f) if from_end
              f.seek(offset)
              loop do
                chunk = f.read
                if chunk && !chunk.empty?
                  offset += chunk.bytesize
                  raw = chunk.force_encoding(Encoding::UTF_8).scrub("")
                  text = cursor.push(raw)
                  unless text.empty?
                    out << "event: log\ndata: #{JSON.generate(offset: offset, text: text)}\n\n"
                  end
                end
                state = Runner.state_word(login, box_name)
                if %w[done failed].include?(state)
                  rest = cursor.finish
                  out << "event: log\ndata: #{JSON.generate(offset: offset, text: rest)}\n\n" unless rest.empty?
                  out << "event: end\ndata: #{JSON.generate(state: state, offset: offset)}\n\n"
                  break
                end
                break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
                sleep 0.4
              end
            end
          rescue IOError, Errno::EPIPE, Errno::ECONNRESET
            # The reader navigated away. Not an error.
          ensure
            release_stream_slot
          end
        end
      end

      # Whether a job is finished as far as this server's record goes. A live
      # page asks after its stream ends: the stream follows the run's own
      # state file, which says done a few seconds before the worker writes the
      # finished review into the database, and the finished card can only be
      # drawn from the database.
      r.get "state" do
        response["Content-Type"] = "application/json"
        response["Cache-Control"] = "no-store"
        id = param_id(r.params["id"])
        job = id && DB.row("SELECT state FROM review_jobs WHERE login = $1 AND id = $2", [current_login, id])
        next JSON.generate(found: false) unless job
        JSON.generate(found: true, state: job["state"], done: !%w[queued running].include?(job["state"]))
      end

      r.get "tail" do
        response["Content-Type"] = "application/json"
        response["Cache-Control"] = "no-store"
        id = param_id(r.params["id"])
        offset = r.params["offset"].to_s.to_i
        offset = 0 if offset.negative?
        # An offset past the end means the log was replaced by a shorter one, and
        # the answer is to send it again from the start -- not to send nothing,
        # which left the client frozen on stale text forever. An offset equal to
        # the length is simply caught up, and sends nothing.
        job = id && DB.row(<<~SQL, [current_login, id, offset])
          SELECT state, phase, octet_length(output) AS length,
                 substring(convert_to(output, 'UTF8')
                           FROM (CASE WHEN $3::bigint > octet_length(output) THEN 0
                                      ELSE $3::bigint END)::int + 1) AS chunk
          FROM review_jobs WHERE login = $1 AND id = $2
        SQL
        next '{"error":"not found"}' unless job

        # substring() on the bytea cuts at a byte offset, and the browser's
        # offset is a byte count, so they agree -- but a hand-typed offset can
        # still land inside a multibyte character. JSON.generate raises on
        # invalid UTF-8, and the client retries the same offset every two
        # seconds, so that became a permanent 500 loop. scrub drops the partial
        # sequence instead.
        chunk = job["chunk"].to_s.dup.force_encoding(Encoding::UTF_8)
        chunk = chunk.scrub("") unless chunk.valid_encoding?
        # reset: the text was replaced, and this chunk is all of it, not more.
        JSON.generate(state: job["state"], phase: job["phase"], length: job["length"].to_i,
                      chunk: chunk, done: !%w[queued running].include?(job["state"]),
                      reset: offset > job["length"].to_i)
      end

      # One stored review, for a panel that was not printed with the page.
      # Answers JSON to the script and a plain page to a browser without one,
      # so the same link works either way.
      r.get "review" do
        id = param_id(r.params["id"])
        text = id && Jobs.output(current_login, id)
        noise, review = Jobs.split_output(text)
        if r.params["format"] == "json"
          response["Content-Type"] = "application/json"
          response["Cache-Control"] = "no-store"
          # html: the panels a printed card has, review rendered and open.
          html = if text
                   job = DB.row("SELECT id, kind FROM review_jobs WHERE login = $1 AND id = $2", [current_login, id])
                   render("_sections", locals: {j: job, human: method(:human_size),
                                                sections: Transcript.sections(text, review: Jobs.first_answers(current_login, [id])[id])})
                 end
          next JSON.generate(found: !text.nil?, review: review, noise: noise, html: html)
        end
        view("review", locals: {id: id, found: !text.nil?, review: review, noise: noise},
          layout: false)
      end

      r.get true do
        jobs = Jobs.for_user(current_login)
        # Only the reviews this page is going to print. The rest carry their
        # size and load from /sessions/review when their panel is opened.
        inline = Jobs.inline_ids(jobs)
        outputs = Jobs.outputs(current_login, inline)
        reviews = Jobs.first_answers(current_login, inline)
        box = DB.row("SELECT * FROM bayboxes WHERE login = $1", [current_login])
        # Boxes outlive their reviews, so ask the baybox what actually exists
        # rather than trusting our own rows.
        boxes = box ? Runner.box_list(box) : []
        wipe = Wipe.status(current_login)
        Wipe.seen(current_login) if wipe && !wipe[:running] && wipe[:note]
        view("sessions", locals: {jobs: jobs, outputs: outputs, reviews: reviews, boxes: boxes, baybox: box, wipe: wipe,
                                  login: current_login,
                                  error: session.delete("sessions_error"),
                                  notice: session.delete("sessions_notice"),
                                  csrf_teardown: csrf_tag("/sessions/teardown"),
                                  csrf_teardown_all: csrf_tag("/sessions/teardown-all"),
                                  csrf_teardown_merged: csrf_tag("/sessions/teardown-merged"),
                                  csrf_cancel: csrf_tag("/sessions/cancel"),
                                  csrf_ask: csrf_tag("/sessions/ask"),
                                  csrf_publish: csrf_tag("/sessions/publish"),
                                  csrf_forget: csrf_tag("/sessions/forget"),
                                  csrf_forget_all: csrf_tag("/sessions/forget-all")},
          layout: false)
      end
    end

    r.post "review" do
      check_csrf!
      if REVIEWS_ENABLED
        pr = param_id(r.params["pr"])
        if pr.nil?
          flash!("review_error", "that pull request number is not valid")
        else
          res = Jobs.enqueue(login: current_login, repo: r.params["repo"].to_s, pr_number: pr)
          # Never swallow this: pressing Review and seeing nothing happen is
          # worse than seeing an error.
          flash!("review_error", res[:error]) unless res[:ok]
        end
      end
      r.redirect "/?#{r.query_string}"
    end

    # Work on an issue. Same queue as a review; the worker tells them apart.
    r.post "work" do
      check_csrf!
      if REVIEWS_ENABLED
        n = param_id(r.params["issue"])
        if n.nil?
          flash!("review_error", "that issue number is not valid")
        else
          res = Jobs.enqueue(login: current_login, repo: r.params["repo"].to_s, pr_number: n, kind: "work")
          flash!("review_error", res[:error]) unless res[:ok]
        end
      end
      r.redirect "/?#{r.query_string}"
    end

    # E2E on a pull request from a fork: a page saying which commit becomes
    # which branch, then, confirmed, the push and the dispatch. Both read the
    # pull request from GitHub afresh. The form carries only the commit the
    # page showed, so a push to the fork in between is refused, not run.
    r.on "e2e" do
      next r.redirect "/" unless REVIEWS_ENABLED
      repo = r.params["repo"].to_s.downcase
      number = param_id(r.params["pr"])
      next r.redirect "/" unless number && repo.match?(%r{\A[\w.-]+/[\w.-]+\z}) && service.names_repo?(repo)
      box = DB.row("SELECT github_write_token_enc FROM bayboxes WHERE login = $1", [current_login])
      write = box && !box["github_write_token_enc"].to_s.empty? ? box["github_write_token_enc"] : nil
      here = "/e2e?repo=#{repo}&pr=#{number}"

      # Your own prefix, remembered: a first name is not always the one a
      # person's branches carry. Empty goes back to it.
      r.post "prefix" do
        check_csrf!
        given = r.params["prefix"].to_s.strip
        prefix = given.empty? ? "" : E2E.clean_prefix(given)
        if prefix.nil?
          flash!("e2e_error", "#{given[0, 40]} cannot start a branch name: use letters, digits and . _ -")
        else
          DB.exec(<<~SQL, [current_login, prefix])
            INSERT INTO user_settings (login, branch_prefix) VALUES ($1, $2)
            ON CONFLICT (login) DO UPDATE SET branch_prefix = EXCLUDED.branch_prefix, updated_at = now()
          SQL
        end
        r.redirect here
      end

      r.is do
        r.get do
          reader = GitHubClient.new(current_token)
          plan = begin
            E2E.plan(reader, repo, number, branch_prefix)
          rescue StandardError => e
            {error: "could not read ##{number} from GitHub: #{e.message[0, 200]}"}
          end
          view("e2e", locals: {plan: plan, repo: repo, number: number, can_write: !write.nil?,
                               notice: session.delete("e2e_notice"), error: session.delete("e2e_error"),
                               run_url: session.delete("e2e_run"), csrf: csrf_tag("/e2e"),
                               csrf_prefix: csrf_tag("/e2e/prefix")},
            layout: false)
        end
  
        r.post do
          check_csrf!
          res = if write.nil?
            {error: "add a write token on the Baybox page first"}
          else
            begin
              # The branch is named for who is signed in; the push and the
              # dispatch go with their write token, which this read-only
              # session token cannot do.
              gh = GitHubClient.new(Crypto.decrypt(write))
              plan = E2E.plan(gh, repo, number, branch_prefix)
              E2E.run(gh, plan, sha: r.params["sha"].to_s, providers: r.params["providers"])
            rescue StandardError => e
              {error: "could not reach GitHub: #{e.message[0, 200]}"}
            end
          end
          if res[:ok]
            flash!("e2e_notice", "pushed #{res[:branch]} and started E2E on it")
            session["e2e_run"] = res[:run_url]
          else
            flash!("e2e_error", res[:error])
          end
          r.redirect here
        end
        end
    end

    r.post "settings" do
      check_csrf!
      save_watch_label(r.params["label"])
      r.redirect "/?#{r.query_string}"
    end

    r.post "snooze" do
      check_csrf!
      key = r.params["key"].to_s
      unless key.empty?
        save_snooze_list(Snooze.new(snooze_list).add(key, SNOOZE_SECONDS).to_h)
      end
      r.redirect "/?#{r.query_string}"
    end

    r.root do
      snap = service.snapshot

      # A dead token is the one error a user can actually clear, and the banner
      # left them to work out how. GitHub already knows this browser, so the
      # round trip is usually invisible: back here, signed in, queue drawn.
      #
      # Guarded by when the token was issued. One minted seconds ago that is
      # already refused will be refused again, and without the guard the page
      # would bounce through GitHub forever. Past that window the banner
      # stands, because that failure is not a stale session.
      if snap[:unauthorized] && Time.now.to_i - session["authed_at"].to_i > REAUTH_GRACE
        REGISTRY.forget(current_login)
        session.delete("token")
        next r.redirect "/auth/start"
      end

      # .to_sym on a raw param raises NoMethodError for ?tab[]=all, and every
      # redirect re-appends the query string, so the 500 followed the user
      # around. Coerce, then accept only a tab that exists.
      known = service.tabs.map { |t| t[:key] }
      asked = r.params["tab"].to_s.to_sym
      tab = known.include?(asked) ? asked : :all
      hide = r.params["hide"] == "1"

      # sweep first: it wakes every row that expired or that has new activity.
      kept = snooze_list
      snooze = Snooze.new(kept).sweep(snap[:rows], fetched_at: snap[:fetched_at])
      save_snooze_list(snooze.to_h, kept)

      awake = snap[:rows].reject { |row| snooze.hidden?(row) }

      # Merged rows are a separate list on the snapshot, not part of the queue,
      # so snoozing and Hide settled do not apply to them. They are all settled
      # by definition, and there is nothing left to hide.
      merged = snap[:merged] || []

      # Issues are their own list too, and nil means they could not be read --
      # which the tab says, rather than claiming nothing is assigned to you.
      issues = snap[:issues] || []

      if tab == :merged
        rows = merged
      elsif tab == :issues
        rows = hide ? issues.reject { |row| row[:settled] } : issues
      else
        # Drafts are not the queue: listed under Drafts, and in no other tab.
        rows = if tab == :drafts
          awake.select { |row| row[:draft] }
        else
          awake.select { |row| !row[:draft] && (tab == :all || row[:buckets].include?(tab)) }
        end
        rows = rows.reject { |row| row[:settled] } if hide
      end

      # The drop in the logo holds what is still waiting on you: the progress
      # bar's "to go" out of everything, drafts left out, snoozed rows too, over
      # the whole queue whichever tab is open. Not while GitHub is failing: an
      # empty list then is not a clear queue, so the last level stands.
      waiting = awake.count { |row| !row[:settled] && !row[:draft] }
      counted = waiting + awake.count { |row| row[:settled] && !row[:draft] }
      before = last_fill
      drop = if snap[:error]
        {pct: before, from: nil, waiting: nil, total: nil}
      else
        # Anything waiting shows, however little.
        pct = waiting.zero? ? 0 : (waiting * 100.0 / counted).round.clamp(1, 100)
        session["fill"] = pct
        {pct: pct, from: before, waiting: waiting, total: counted}
      end

      # Counts come from the awake rows only, or the tab badges show work that
      # the user cannot see.
      counts = service.counts(awake)
      # No open count: nothing merged is open, and "0/10" reads as a warning.
      counts[:merged] = {open: nil, total: merged.size}
      # "Open" is what is still yours to start: no pull request on it yet.
      counts[:issues] = {open: issues.count { |i| !i[:settled] }, total: issues.size}
      snap = snap.merge(counts: counts)

      # What needs the person, before anything else on the page: a token about
      # to run out, a morning that did not run, approvals that could not be read.
      health = begin
        REVIEWS_ENABLED ? Health.problems(current_login, snap: snap) : []
      rescue StandardError => e
        warn "[review-queue] health: #{e.class}: #{e.message}"
        []
      end

      view("queue", locals: {snap: snap, rows: rows, tab: tab, hide: hide, service: service, drop: drop, health: health,
                             login: current_login, csrf: csrf_tag("/refresh"),
                             csrf_logout: csrf_tag("/logout"),
                             csrf_snooze: csrf_tag("/snooze"),
                             csrf_settings: csrf_tag("/settings"),
                             suggested_label: SUGGESTED_LABEL,
                             reviews_enabled: REVIEWS_ENABLED,
                             review_error: session.delete("review_error"),
                             has_baybox: (REVIEWS_ENABLED &&
                               !DB.row("SELECT 1 FROM bayboxes WHERE login = $1", [current_login]).nil?),
                             csrf_review: csrf_tag("/review"),
                             jobs_by_key: (REVIEWS_ENABLED ? Jobs.by_key(current_login) : {}),
                             csrf_work: csrf_tag("/work"),
                             work_by_key: (REVIEWS_ENABLED && tab == :issues ? Jobs.by_key(current_login, "work") : {})},
        layout: false)
    end
  end
end
