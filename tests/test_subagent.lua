return function(T)
  local Manager = require("lib.subagent")
  local util = T.util

  T.section("subagent")

  local function write_fake_sub(root, id, parent_id, ws)
    local dir = util.join(root, id)
    util.mkdir_p(util.join(dir, "inbox"))
    util.mkdir_p(util.join(dir, "responses"))
    util.mkdir_p(util.join(dir, "notify"))
    local config = {
      parent_id = parent_id,
      parent_pid = 999999,
      parent_workspace = ws,
      workspace = ws,
      notify_dir = util.join(dir, "notify"),
      session_id = parent_id .. ":" .. id,
      base_url = "http://127.0.0.1:1/v1",
      model = "mock",
      timeout_ms = 100,
      max_iterations = 1,
      idle_ms = 1,
    }
    assert(util.write_json_file(util.join(dir, "config.json"), config))
    return dir
  end

  T.test("corrupt notify and response files become notifications instead of crashes", function()
    local root = T.tmp_dir("subagent-corrupt-root")
    local ws = T.tmp_dir("subagent-corrupt-ws")
    local parent_id = "main_corrupt_test"
    local id = "sa_corrupt"
    local dir = write_fake_sub(root, id, parent_id, ws)
    local manager = Manager.new({
      state_dir = root,
      workspace = ws,
      llm_config = { session_id = parent_id },
      config = {},
      agent_script = T.agent_script,
    })
    T.assert_true(manager.subs[id] ~= nil)

    assert(util.write_file(util.join(dir, "notify/000001.json"), "123"))
    local notifications, ack = manager:collect_notifications()
    T.assert_eq(#notifications, 1)
    T.assert_contains(notifications[1].text, "cannot read subagent message")
    T.assert_eq(#ack, 1)
    manager:ack_notifications(ack)
    local state = util.read_json_file(util.join(dir, "parent_state.json"))
    T.assert_eq(state and state.parent_notify_seen, 1)

    local sub = manager.subs[id]
    sub.next_seq = 1
    sub.pending[1] = true
    assert(util.write_file(util.join(dir, "responses/000001.json"), "123"))
    notifications, ack = manager:collect_notifications()
    T.assert_eq(#notifications, 1)
    T.assert_eq(notifications[1].ok, false)
    T.assert_contains(notifications[1].error, "invalid subagent response")
    manager:ack_notifications(ack)
    T.assert_true(manager.subs[id].pending[1] == nil)
  end)

  T.test("worker archives corrupt history and starts fresh", function()
    local root = T.tmp_dir("subagent-worker-history-root")
    local ws = T.tmp_dir("subagent-worker-history-ws")
    local id = "sa_worker_history"
    local dir = write_fake_sub(root, id, "main_worker_history", ws)
    local bad = "{not valid json"
    assert(util.write_file(util.join(dir, "history.json"), bad))
    assert(util.write_file(util.join(dir, "inbox/000001.json"), "123"))
    local rc = Manager.worker_main(dir)
    T.assert_eq(rc, 0)
    local backup_name
    for _, name in ipairs(util.list_dir(dir) or {}) do
      if name:match("^history%.json%.corrupt%-") then backup_name = name end
    end
    T.assert_true(backup_name ~= nil, "corrupt history was not archived")
    T.assert_eq(util.read_file(util.join(dir, backup_name)), bad)
    T.assert_true(not util.file_exists(util.join(dir, "history.json")))
  end)

  T.test("worker turns a corrupt inbox JSON file into an error response", function()
    local root = T.tmp_dir("subagent-worker-corrupt-root")
    local ws = T.tmp_dir("subagent-worker-corrupt-ws")
    local id = "sa_worker_corrupt"
    local dir = write_fake_sub(root, id, "main_worker_corrupt", ws)
    assert(util.write_file(util.join(dir, "inbox/000001.json"), "123"))
    local rc = Manager.worker_main(dir)
    T.assert_eq(rc, 0)
    local response = util.read_json_file(util.join(dir, "responses/000001.json"))
    T.assert_true(type(response) == "table")
    T.assert_eq(response.ok, false)
    T.assert_contains(response.error, "invalid subagent inbox")
  end)
end
