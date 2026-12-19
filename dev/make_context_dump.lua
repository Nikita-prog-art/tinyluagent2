-- Developer helper: dump the agent context with subagents and integrations enabled.
package.path = "./?.lua;./?/init.lua;" .. package.path

local context = require("lib.context")
local json = require("lib.json")
local util = require("lib.util")
local llm = require("lib.llm")
local prompts = require("lib.prompts")
local Agent = require("lib.agent")
local IntegrationManager = require("lib.integrations")

local workspace = util.cwd()
local state_dir = util.join(workspace, ".tmp/context-dump-state")
util.set_state_dir(state_dir)

local integration_manager = IntegrationManager.new({
  workspace = workspace,
  state_dir = util.join(state_dir, "integrations"),
})
local entry, err = integration_manager:load_path("tests/fixtures/test_integration.lua")
assert(entry, err)

local base_system_prompt = prompts.main({
  workspace = workspace,
  enable_subagents = true,
  integrations_enabled = true,
  integrations_description = integration_manager:describe(),
})
local agent = Agent.new({
  workspace = workspace,
  llm_config = llm.defaults(),
  config = {},
  max_iterations = 100,
  enable_subagents = true,
  integrations_enabled = true,
  integrations = integration_manager,
  subagents = {},
  system_prompt = base_system_prompt,
})
local system_prompt = agent.messages[1].content
local subagent_system_prompt = context.build_system_prompt(prompts.subagent(workspace), workspace, {})
local tools = agent:tool_definitions()
local dump = {
  workspace = workspace,
  enabled = { subagents = true, integrations = true, integration_loaded = "test" },
  system_prompt = system_prompt,
  messages = {
    { role = "system", content = system_prompt },
  },
  tools = tools,
  subagent_system_prompt = subagent_system_prompt,
}
local out_json = util.join(workspace, ".tmp/agent-context-dump.json")
local ok, werr = util.write_json_file(out_json, dump, true)
assert(ok, werr)

local lines = {
  "# Agent context dump (subagents + integrations enabled)",
  "",
  "## System prompt",
  "",
  system_prompt,
  "",
  "## Tools (" .. tostring(#tools) .. ")",
  "",
}
for _, tool in ipairs(tools) do
  local fn = tool["function"]
  lines[#lines + 1] = "### " .. fn.name
  lines[#lines + 1] = ""
  lines[#lines + 1] = fn.description or ""
  lines[#lines + 1] = ""
  local okenc, schema = pcall(json.encode, fn.parameters or {})
  if okenc then lines[#lines + 1] = "Parameters: " .. schema end
  lines[#lines + 1] = ""
end
lines[#lines + 1] = "## Subagent system prompt"
lines[#lines + 1] = ""
lines[#lines + 1] = subagent_system_prompt
local out_txt = util.join(workspace, ".tmp/agent-context-dump.txt")
local tok, terr = util.write_file(out_txt, table.concat(lines, "\n") .. "\n")
assert(tok, terr)

integration_manager:stop_all()
print(out_json)
print(out_txt)
