require_relative "db"
require_relative "jobs"

# Every box a person has, torn down in one go from the sessions page: boxes
# outlive their reviews and each keeps its disk, so they pile up by the dozen,
# and one button beats twenty.
#
# The page only asks. The worker does it, one box a tick, so the minutes twenty
# teardowns take never hold a request open, the other jobs keep being polled
# in between, and a restart picks up where it stopped. What is torn down is
# what the box had when the worker first looked: a review started after the
# button was pressed is left alone. Last, what older boxes left in Docker
# without bay knowing is cleared too (Runner.sweep).
#
# Or only the boxes whose pull request has merged: the page lists those when
# it asks (merged), since that takes the person's own GitHub token, and the
# worker tears down that list and nothing else.
module Wipe
  module_function

  def request(login, merged: nil)
    DB.exec(<<~SQL, [login, merged&.join("\n"), !merged.nil?])
      UPDATE bayboxes
      SET wipe_requested_at = now(), wipe_todo = $2, wipe_merged = $3, wipe_done = 0, wipe_failed = NULL, wipe_note = NULL
      WHERE login = $1
    SQL
  end

  # {running:, merged:, left:, done:, note:} for the sessions page; nil with no baybox.
  def status(login)
    box = DB.row("SELECT wipe_requested_at, wipe_merged, wipe_todo, wipe_done, wipe_note FROM bayboxes WHERE login = $1", [login])
    return nil unless box
    {running: !box["wipe_requested_at"].nil?, merged: box["wipe_merged"],
     left: box["wipe_todo"] && box["wipe_todo"].split("\n").size, done: box["wipe_done"].to_i, note: box["wipe_note"]}
  end

  PULL_URL = %r{\Ahttps://github\.com/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)/pull/([0-9]+)\z}

  # Of the boxes named, those whose pull request has merged, in one GraphQL
  # query. A box for an issue counts by the pull request opened from it; one
  # with no pull request, or not started from here, is never named.
  #
  # Through post rather than graphql: a repository or pull request since
  # deleted answers with an error for its own field and data for the rest,
  # and graphql would raise on the lot.
  def merged(login, names, gh)
    prs = DB.rows(<<~SQL, [login]).filter_map do |j|
      SELECT DISTINCT ON (box_name) box_name, repo, pr_number, kind, pr_url
      FROM review_jobs WHERE login = $1
      ORDER BY box_name, pr_url IS NULL, created_at DESC
    SQL
      next unless names.include?(j["box_name"])
      owner, repo, number = j["kind"] == "work" ? j["pr_url"].to_s.match(PULL_URL)&.captures : [*j["repo"].split("/", 2), j["pr_number"]]
      [j["box_name"], owner, repo, number.to_i] if number
    end
    return [] if prs.empty?

    vars = {}
    fields = prs.each_with_index.map do |(_, owner, repo, number), i|
      vars.merge!("o#{i}" => owner, "r#{i}" => repo, "n#{i}" => number)
      "p#{i}: repository(owner: $o#{i}, name: $r#{i}) { pullRequest(number: $n#{i}) { merged } }"
    end
    decls = prs.each_index.map { |i| "$o#{i}: String!, $r#{i}: String!, $n#{i}: Int!" }.join(", ")
    res = gh.post("/graphql", {query: "query(#{decls}) { #{fields.join(" ")} }", variables: vars})
    data = res && res["data"]
    raise "GitHub GraphQL: #{Array(res && res["errors"]).map { |e| e["message"] }.join("; ")[0, 300]}" unless data
    prs.each_with_index.filter_map { |(name, *), i| name if data.dig("p#{i}", "pullRequest", "merged") }
  end

  def names(list_output) = list_output.to_s.lines.map { |l| l.split("\t").first.to_s.strip }.reject(&:empty?)

  # One box for each person who asked. runner answers list, teardown and
  # forget_box_list the way Runner does.
  def tick(runner:, log: ->(_) {})
    DB.rows("SELECT * FROM bayboxes WHERE wipe_requested_at IS NOT NULL").each do |box|
      step(box, runner, log)
    rescue StandardError => e
      log.call("wipe: #{box["login"]}: #{e.class}: #{e.message[0, 200]}")
    end
  end

  def step(box, runner, log)
    login = box["login"]
    if box["wipe_todo"].nil?
      res = runner.list(box)
      unless res[:ok]
        return finish(box, "Could not tear down your boxes: the baybox could not be listed " \
                           "(#{(res[:error] || res[:output]).to_s.strip.lines.last.to_s.strip[0, 200]}).")
      end
      todo = names(res[:output])
      DB.exec("UPDATE bayboxes SET wipe_todo = $1 WHERE id = $2", [todo.join("\n"), box["id"]])
      log.call("wipe: #{login}: #{todo.size} boxes to tear down")
      box = box.merge("wipe_todo" => todo.join("\n"))
    end

    todo = box["wipe_todo"].split("\n")
    if todo.empty?
      failed = box["wipe_failed"].to_s.lines.map(&:strip).reject(&:empty?)
      done = box["wipe_done"].to_i
      note = if failed.empty? && box["wipe_merged"]
               done == 1 ? "Tore down the one box whose pull request has merged." : "Tore down all #{done} boxes whose pull requests have merged."
             elsif failed.empty?
               {0 => "There were no boxes to tear down.", 1 => "Tore down your one box."}.fetch(done, "Tore down all #{done} boxes.")
             else
               "Tore down #{done} of #{done + failed.size} boxes. These would not go: #{failed.join("; ")[0, 600]}"
             end
      return finish(box, "#{note}#{sweep(box, runner, log)}")
    end

    name, *rest = todo
    res = runner.teardown(box, name)
    runner.forget_box_list(box)
    if res[:ok]
      Jobs.mark_torn_down(login, name)
      DB.exec("UPDATE bayboxes SET wipe_todo = $1, wipe_done = wipe_done + 1 WHERE id = $2", [rest.join("\n"), box["id"]])
      log.call("wipe: #{login}: tore down #{name}, #{rest.size} left")
    else
      why = (res[:error] || res[:output]).to_s.strip.lines.last.to_s.strip[0, 200]
      DB.exec("UPDATE bayboxes SET wipe_todo = $1, wipe_failed = concat(wipe_failed, $2::text) WHERE id = $3",
              [rest.join("\n"), "#{name}: #{why}\n", box["id"]])
      log.call("wipe: #{login}: could not tear down #{name}: #{why}")
    end
  end

  # Then what older boxes left in Docker that bay no longer lists (see
  # Runner.sweep), sparing whatever is still listed or still has a job: a
  # review started since the button. What to add to the note, if anything.
  def sweep(box, runner, log)
    listed = runner.list(box)
    return " Could not look for what older boxes left behind: the baybox could not be listed." unless listed[:ok]
    live = DB.rows("SELECT box_name FROM review_jobs WHERE login = $1 AND state IN ('queued', 'running')",
                   [box["login"]]).map { |r| r["box_name"] }
    res = runner.sweep(box, keep: names(listed[:output]) + live)
    if !res[:ok]
      why = (res[:error] || res[:output]).to_s.strip.lines.last.to_s.strip[0, 200]
      log.call("wipe: #{box["login"]}: sweep failed: #{why}")
      " Could not clear what older boxes left behind: #{why}"
    elsif res[:boxes].to_a.any?
      log.call("wipe: #{box["login"]}: cleared leftovers of #{res[:boxes].join(", ")}")
      " Also cleared what #{res[:boxes].size == 1 ? "an older box" : "#{res[:boxes].size} older boxes"} " \
        "left behind in Docker: #{res[:boxes].join(", ")}."
    else
      ""
    end
  end

  def finish(box, note)
    DB.exec("UPDATE bayboxes SET wipe_requested_at = NULL, wipe_todo = NULL, wipe_note = $1 WHERE id = $2",
            [note, box["id"]])
  end

  # The last result has been shown; the page does not repeat it.
  def seen(login) = DB.exec("UPDATE bayboxes SET wipe_note = NULL WHERE login = $1 AND wipe_requested_at IS NULL", [login])
end
